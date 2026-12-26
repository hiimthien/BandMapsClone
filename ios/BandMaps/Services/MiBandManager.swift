import Foundation
import CoreBluetooth
import UserNotifications
import UIKit

enum BandConnectionState: String {
    case bluetoothOff = "Bluetooth đang tắt"
    case disconnected = "Chưa kết nối"
    case scanning = "Đang tìm Mi Band 10..."
    case connecting = "Đang kết nối BLE..."
    case handshaking = "Đang xác thực AuthKey..."
    case connected = "Đã kết nối Mi Band 10"
    case ancsOnly = "Chế độ ANCS (Mi Fitness)"
}

struct DiscoveredBandPeripheral: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isAlreadyPairedWithSystem: Bool
    let peripheral: CBPeripheral

    static func == (lhs: DiscoveredBandPeripheral, rhs: DiscoveredBandPeripheral) -> Bool {
        lhs.id == rhs.id && lhs.rssi == rhs.rssi
    }
}

@MainActor
final class MiBandManager: NSObject, ObservableObject {
    @Published var config: BandDeviceConfig {
        didSet { saveConfig() }
    }
    @Published var connectionState: BandConnectionState = .disconnected
    @Published var discoveredDevices: [DiscoveredBandPeripheral] = []
    @Published var latestPayload: BandNavigationPayload = .idle
    @Published var liveMapSnapshotImage: UIImage?
    @Published var packetsSentCount: Int = 0
    @Published var lastSyncTimestamp: Date?
    @Published var logs: [BLELogEntry] = []

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private let bleProtocol = XiaomiBLEProtocol()
    private var rxBuffer: [UInt8] = []
    private var writeQueue: [(Data, CBCharacteristic)] = []
    private var sessionOpened = false
    private var liveMapImageId: Int = 0
    private var lastLiveMapPushDate: Date = .distantPast

    private var sequenceNumber: Int = 0
    private var lastBlePushDate: Date = .distantPast
    private var lastAncsSignature: String = ""
    private var lastAncsDate: Date = .distantPast
    private var lastAlertLevel: BandAlertLevel = .normal

    private let configStorageKey = "com.bandmaps.deviceConfig.v1"

    override init() {
        if let saved = UserDefaults.standard.data(forKey: configStorageKey),
           let decoded = try? JSONDecoder().decode(BandDeviceConfig.self, from: saved) {
            self.config = decoded
        } else {
            self.config = BandDeviceConfig()
        }
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
        requestNotificationPermissionIfNeeded()
        if config.syncMode == .ancsFallback {
            connectionState = .ancsOnly
        }
    }

    private func saveConfig() {
        if let encoded = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(encoded, forKey: configStorageKey)
        }
        if config.syncMode == .ancsFallback && connectedPeripheral == nil {
            connectionState = .ancsOnly
        }
    }

    // MARK: - Scanning & Connecting Mi Band 10 on iOS

    func startScan() {
        guard centralManager.state == .poweredOn else {
            connectionState = .bluetoothOff
            log(.warning, "Vui lòng bật Bluetooth trên iPhone 12 Pro.")
            return
        }

        discoveredDevices.removeAll()
        connectionState = .scanning
        log(.info, "Bắt đầu quét Xiaomi Smart Band 10...")

        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: [
            XiaomiBLEConstants.xiaomiServiceUUID,
            XiaomiBLEConstants.wearableServiceUUID
        ])

        for p in systemConnected {
            upsertDiscovered(peripheral: p, rssi: -45, alreadyPaired: true)
            log(.info, "Phát hiện thiết bị đã ghép hệ thống: \(p.name ?? p.identifier.uuidString)")
        }

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        Task {
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if self.connectionState == .scanning {
                self.stopScan()
            }
        }
    }

    func stopScan() {
        centralManager.stopScan()
        if connectionState == .scanning {
            connectionState = config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
        }
    }

    func connect(to device: DiscoveredBandPeripheral) {
        stopScan()
        bleProtocol.resetSession()
        rxBuffer.removeAll()
        writeQueue.removeAll()
        sessionOpened = false

        connectedPeripheral = device.peripheral
        connectedPeripheral?.delegate = self
        config.savedPeripheralUUID = device.id.uuidString
        config.savedPeripheralName = device.name
        connectionState = .connecting
        log(.info, "Đang kết nối tới \(device.name)...")
        centralManager.connect(device.peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    func disconnect() {
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        rxBuffer.removeAll()
        writeQueue.removeAll()
        sessionOpened = false
        bleProtocol.resetSession()
        connectionState = config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
        log(.info, "Đã ngắt kết nối Mi Band 10.")
    }

    // MARK: - Streaming Navigation Payload to Mi Band 10

    func pushNavigationUpdate(
        isActive: Bool,
        maneuver: ManeuverType,
        nextAfterManeuver: ManeuverType? = nil,
        routeProgressPercent: Int = 0,
        distanceToTurnMeters: Double,
        remainingDistanceMeters: Double,
        remainingSeconds: TimeInterval,
        roadName: String,
        currentSpeedKmh: Double,
        speedLimitKmh: Int?,
        miniMapPoints: [[Int]],
        nextTurnPoint: [Int]?
    ) {
        let speedInt = Int(currentSpeedKmh.rounded())
        let limitInt = speedLimitKmh ?? 0
        let distInt = max(0, Int(distanceToTurnMeters.rounded()))

        var alert: BandAlertLevel = .normal
        var vibratePattern = 0

        if limitInt > 0 && speedInt > (limitInt + config.overspeedMarginKmh) {
            alert = .overspeed
            vibratePattern = config.vibrationEnabled ? 3 : 0
        } else if isActive && distInt <= 45 {
            alert = .imminentTurn
            vibratePattern = config.vibrationEnabled ? 2 : 0
        } else if isActive && distInt <= config.turnAlertDistanceMeters {
            alert = .approachingTurn
            vibratePattern = config.vibrationEnabled ? 1 : 0
        }

        let shouldPulseVibration = (alert != lastAlertLevel && alert != .normal)
        lastAlertLevel = alert

        sequenceNumber += 1
        let payload = BandNavigationPayload(
            v: 1,
            seq: sequenceNumber,
            act: isActive ? 1 : 0,
            dir: maneuver.bandCode,
            dist: distInt,
            rem: max(0, Int(remainingDistanceMeters.rounded())),
            eta: max(1, Int((remainingSeconds / 60.0).rounded())),
            road: String(roadName.prefix(24)),
            spd: speedInt,
            lim: limitInt,
            alrt: alert.rawValue,
            vib: shouldPulseVibration ? vibratePattern : 0,
            pts: miniMapPoints,
            turnPt: nextTurnPoint,
            ndir: nextAfterManeuver?.bandCode,
            prg: max(0, min(100, routeProgressPercent)),
            sun: config.sunlightHighContrast ? 1 : 0
        )

        latestPayload = payload

        if shouldPulseVibration && config.phoneHapticsEnabled {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(alert == .overspeed ? .error : .warning)
        }

        let now = Date()
        let bleInterval = shouldPulseVibration ? 0.15 : 0.70
        if now.timeIntervalSince(lastBlePushDate) >= bleInterval {
            lastBlePushDate = now
            sendPayloadToVelaAppIfReady(payload)
        }

        let shouldUseANCS = (config.syncMode == .ancsFallback) ||
            (config.syncMode == .hybrid && connectionState != .connected)
        if shouldUseANCS && isActive {
            sendViaANCSIfMeaningful(
                maneuver: maneuver,
                distanceMeters: distInt,
                roadName: roadName,
                alert: alert,
                speedKmh: speedInt,
                limitKmh: limitInt
            )
        }
    }

    func sendTestAlertToBand() {
        let testPayload = BandNavigationPayload(
            v: 1,
            seq: sequenceNumber + 1,
            act: 1,
            dir: "R",
            dist: 80,
            rem: 1450,
            eta: 5,
            road: "Đ. Nguyễn Huệ",
            spd: 58,
            lim: 50,
            alrt: BandAlertLevel.overspeed.rawValue,
            vib: 2,
            pts: [[106, 210], [106, 155], [106, 105], [145, 78], [182, 55]],
            turnPt: [106, 105],
            ndir: "L",
            prg: 42,
            sun: config.sunlightHighContrast ? 1 : 0
        )
        latestPayload = testPayload
        sendPayloadToVelaAppIfReady(testPayload)
        sendLocalANCSNotification(
            title: "→ Rẽ phải sau 80m • Đ. Nguyễn Huệ",
            body: "BandMaps → Mi Band 10 (58/50 km/h)",
            delaySeconds: nil
        )
        log(.tx, "Đã gửi gói kiểm tra tới Mi Band 10 (BLE + ANCS).")
    }

    func sendDelayedLockScreenTestAlert(delaySeconds: TimeInterval = 5) {
        sendLocalANCSNotification(
            title: "→ Rẽ phải sau 100m • Đường Số 1",
            body: "BandMaps đang kết nối Mi Band 10 thành công!",
            delaySeconds: delaySeconds
        )
        log(.tx, "Đã hẹn gửi thông báo test sau \(Int(delaySeconds)) giây — hãy khóa màn hình iPhone ngay!")
    }

    /// Streams a real 212x520 Apple Maps JPEG snapshot to Mi Band 10 `com.bandmaps.vela` in Base64 JSON chunks
    func pushLiveMapSnapshotIfDue(_ jpegData: Data, force: Bool = false) {
        liveMapSnapshotImage = UIImage(data: jpegData)

        guard bleProtocol.isAuthenticated,
              let fp = bleProtocol.targetAppFingerprint else {
            return
        }
        let now = Date()
        guard force || now.timeIntervalSince(lastLiveMapPushDate) >= 4.5 else { return }
        lastLiveMapPushDate = now

        let b64 = jpegData.base64EncodedString()
        let chunkLen = 1100
        var slices: [String] = []
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: chunkLen, limitedBy: b64.endIndex) ?? b64.endIndex
            slices.append(String(b64[idx..<end]))
            idx = end
        }

        liveMapImageId += 1
        let imageId = liveMapImageId
        let total = slices.count
        for (i, slice) in slices.enumerated() {
            let chunkJSON = "{\"img\":1,\"id\":\(imageId),\"i\":\(i),\"n\":\(total),\"d\":\"\(slice)\"}"
            let cmd = bleProtocol.buildSendRawPhoneMessageCommand(
                packageName: config.velaPackageName,
                fingerprint: fp,
                content: Data(chunkJSON.utf8)
            )
            sendCommand(cmd, encrypted: true)
        }
        log(.tx, "→ Đã gửi ảnh Apple Maps thật (\(jpegData.count / 1024)KB, \(total) mảnh) lên Mi Band 10!")
    }

    // MARK: - BLE V2/V3 Frame Queue & Encrypted Transmission

    private func sendPayloadToVelaAppIfReady(_ payload: BandNavigationPayload) {
        guard bleProtocol.isAuthenticated,
              let fp = bleProtocol.targetAppFingerprint else {
            return
        }
        do {
            let cmd = try bleProtocol.buildSendPhoneMessageCommand(
                packageName: config.velaPackageName,
                fingerprint: fp,
                payload: payload
            )
            sendCommand(cmd, encrypted: true)
            packetsSentCount += 1
            lastSyncTimestamp = Date()
        } catch {
            log(.error, "Lỗi đóng gói JSON Vela: \(error.localizedDescription)")
        }
    }

    private func sendCommand(_ protobuf: Data, encrypted: Bool) {
        let frame = bleProtocol.encodeCommandFrame(protobuf, encrypted: encrypted)
        enqueueFrame(frame)
    }

    private func enqueueFrame(_ frame: Data) {
        guard let peripheral = connectedPeripheral, let tx = writeCharacteristic else { return }
        let writeType: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let chunkSize = max(20, peripheral.maximumWriteValueLength(for: writeType))
        var offset = 0
        while offset < frame.count {
            let end = min(offset + chunkSize, frame.count)
            writeQueue.append((frame.subdata(in: offset..<end), tx))
            offset = end
        }
        pumpWriteQueue()
    }

    private func pumpWriteQueue() {
        guard let peripheral = connectedPeripheral else { return }
        while !writeQueue.isEmpty {
            let (chunk, tx) = writeQueue[0]
            if tx.properties.contains(.writeWithoutResponse) {
                guard peripheral.canSendWriteWithoutResponse else { return }
                writeQueue.removeFirst()
                peripheral.writeValue(chunk, for: tx, type: .withoutResponse)
            } else {
                writeQueue.removeFirst()
                peripheral.writeValue(chunk, for: tx, type: .withResponse)
            }
        }
    }

    // MARK: - Handle Decoded Xiaomi V2/V3 Frames

    private func processIncomingPackets(_ packets: [XiaomiFrame.Packet]) {
        for packet in packets {
            switch packet.kind {
            case XiaomiFrame.kindSessionConfig:
                log(.rx, "Nhận SessionConfig OK từ Mi Band 10!")
                if !sessionOpened {
                    sessionOpened = true
                    let nonceCmd = bleProtocol.buildAuthNonceCommand(phoneId: config.phoneId)
                    sendCommand(nonceCmd, encrypted: false)
                    log(.tx, "→ Auth 1/2: Gửi Nonce xác thực...")
                }

            case XiaomiFrame.kindData:
                // Always ACK every received data packet immediately
                enqueueFrame(bleProtocol.buildAckFrame(for: packet.seq))
                if let body = bleProtocol.decodeCommandPayload(from: packet) {
                    handleWearPacket(body)
                }

            case XiaomiFrame.kindAck:
                break

            case XiaomiFrame.kindNack:
                log(.warning, "← NACK seq=\(packet.seq)")

            default:
                break
            }
        }
    }

    private func handleWearPacket(_ body: Data) {
        let fields = ProtobufReader.parse(body)
        let type = fields.first(where: { $0.fieldNumber == 1 })?.varintValue ?? 0
        let subtype = fields.first(where: { $0.fieldNumber == 2 })?.varintValue ?? 0
        let status = fields.first(where: { $0.fieldNumber == 100 })?.varintValue ?? 0

        switch (type, subtype) {
        case (1, 26): // Auth Step 1 reply (watch nonce + watch HMAC)
            // Try primary AuthKey + every candidate key extracted from Mi Fitness caches automatically!
            var candidateHexes: [String] = []
            if config.isAuthKeyValid {
                candidateHexes.append(config.normalizedAuthKeyHex)
            }
            for extra in (config.candidateAuthKeys ?? []) {
                let norm = extra.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if norm.count == 32 && !candidateHexes.contains(norm) {
                    candidateHexes.append(norm)
                }
            }
            guard !candidateHexes.isEmpty else {
                log(.error, "Chưa có AuthKey hợp lệ.")
                return
            }

            var lastFailure: XiaomiBLEProtocol.AuthConfirmResult = .wrongAuthKey
            for hex in candidateHexes {
                guard let keyData = Self.hexToData(hex) else { continue }
                let result = bleProtocol.handleWatchVerify(
                    commandBody: body,
                    authKey: keyData,
                    deviceName: UIDevice.current.name
                )
                switch result {
                case .success(let confirmCmd):
                    if config.normalizedAuthKeyHex != hex {
                        config.authKeyHex = hex
                        log(.info, "Đã tự động khớp đúng AuthKey (...\(hex.suffix(6)))!")
                    }
                    sendCommand(confirmCmd, encrypted: false)
                    log(.tx, "→ Auth 2/2: HMAC khớp! Đã gửi AES-CCM Confirm...")
                    return
                case .bandHeldByMiFitness:
                    log(.warning, "Mi Fitness đang giữ kênh BLE! Hãy vuốt tắt Mi Fitness rồi bấm Quét & kết nối lại.")
                    return
                case .wrongAuthKey:
                    lastFailure = .wrongAuthKey
                }
            }

            if case .wrongAuthKey = lastFailure {
                log(.error, "Đã thử \(candidateHexes.count) AuthKey nhưng chưa khớp HMAC Mi Band 10! Hãy mở Mi Fitness bấm Đồng bộ rồi nhập lại từ MHWCahe.")
                connectionState = config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
            }

        case (1, 27): // Auth Step 2 confirm reply -> AUTHENTICATED!
            if status == 0 {
                bleProtocol.markAuthenticated()
                connectionState = .connected
                log(.info, "Xác thực Mi Band 10 THÀNH CÔNG! Đang dò mini-app \(config.velaPackageName)...")
                sendCommand(bleProtocol.buildGetInstalledAppsCommand(), encrypted: true)
            } else {
                log(.error, "Xác thực Auth 2/2 bị từ chối (status=\(status)).")
            }

        case (20, 0): // GET_INSTALLED_LIST reply
            let apps = XiaomiBLEProtocol.parseInstalledApps(from: body)
            log(.rx, "Tìm thấy \(apps.count) QuickApp trên Mi Band 10.")
            if let match = apps.first(where: { $0.packageName == config.velaPackageName }) {
                bleProtocol.targetAppFingerprint = match.fingerprint
                log(.info, "Khớp \(match.appName) (\(match.packageName))! Đang mở bản đồ trên Mi Band 10...")
                // 1. Announce phone companion app CONNECTED
                sendCommand(
                    bleProtocol.buildSyncPhoneAppStatusCommand(
                        packageName: match.packageName,
                        fingerprint: match.fingerprint,
                        connected: true
                    ),
                    encrypted: true
                )
                // 2. Auto-launch BandMaps on Mi Band 10 screen!
                sendCommand(
                    bleProtocol.buildLaunchAppCommand(
                        packageName: match.packageName,
                        fingerprint: match.fingerprint
                    ),
                    encrypted: true
                )
                // 3. Push current navigation state immediately
                sendPayloadToVelaAppIfReady(latestPayload)
            } else {
                let names = apps.map { $0.packageName }.joined(separator: ", ")
                log(.warning, "Chưa thấy \(config.velaPackageName) trên đồng hồ (đang có: \(names.isEmpty ? "trống" : names)).")
            }

        case (20, 6): // Band asks phone app connection status
            if let fp = bleProtocol.targetAppFingerprint {
                sendCommand(
                    bleProtocol.buildSyncPhoneAppStatusCommand(
                        packageName: config.velaPackageName,
                        fingerprint: fp,
                        connected: true
                    ),
                    encrypted: true
                )
            }

        default:
            log(.rx, "← WearPacket \(type)/\(subtype) (status=\(status), \(body.count)B)")
        }
    }

    // MARK: - ANCS Local Notification Bridge (Fallback via Mi Fitness)

    private func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func sendViaANCSIfMeaningful(
        maneuver: ManeuverType,
        distanceMeters: Int,
        roadName: String,
        alert: BandAlertLevel,
        speedKmh: Int,
        limitKmh: Int
    ) {
        let bucket = distanceMeters > 300 ? (distanceMeters / 200) * 200
            : distanceMeters > 100 ? (distanceMeters / 50) * 50
            : (distanceMeters / 30) * 30

        let signature = "\(maneuver.bandCode)-\(bucket)-\(roadName)-\(alert.rawValue)"
        let elapsed = Date().timeIntervalSince(lastAncsDate)
        guard signature != lastAncsSignature || elapsed > 20 else { return }

        lastAncsSignature = signature
        lastAncsDate = Date()

        let arrow: String
        switch maneuver {
        case .turnLeft, .slightLeft, .sharpLeft: arrow = "←"
        case .turnRight, .slightRight, .sharpRight: arrow = "→"
        case .uTurn: arrow = "↩"
        case .roundabout: arrow = "↻"
        case .arrive: arrow = "★"
        default: arrow = "↑"
        }

        let title: String
        let body: String
        if alert == .overspeed {
            title = "! QUÁ TỐC ĐỘ \(speedKmh)/\(limitKmh) km/h"
            body = "\(arrow) \(maneuver.shortVietnameseLabel) sau \(distanceMeters)m • \(roadName)"
        } else {
            title = "\(arrow) \(maneuver.shortVietnameseLabel) sau \(distanceMeters)m"
            body = roadName.isEmpty ? "Tiếp tục theo lộ trình" : roadName
        }
        sendLocalANCSNotification(title: title, body: body, delaySeconds: nil)
    }

    private func sendLocalANCSNotification(title: String, body: String, delaySeconds: TimeInterval?) {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .active

        let trigger: UNNotificationTrigger?
        if let delay = delaySeconds, delay > 0 {
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        } else {
            trigger = nil
        }

        let request = UNNotificationRequest(
            identifier: "bandmaps.turn.\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        center.add(request)
    }

    // MARK: - Helpers

    private func upsertDiscovered(peripheral: CBPeripheral, rssi: Int, alreadyPaired: Bool) {
        let displayName = peripheral.name ?? "Thiết bị BLE (\(peripheral.identifier.uuidString.prefix(6)))"
        let item = DiscoveredBandPeripheral(
            id: peripheral.identifier,
            name: displayName,
            rssi: rssi,
            isAlreadyPairedWithSystem: alreadyPaired,
            peripheral: peripheral
        )
        if let idx = discoveredDevices.firstIndex(where: { $0.id == item.id }) {
            discoveredDevices[idx] = item
        } else {
            discoveredDevices.append(item)
            discoveredDevices.sort { lhs, rhs in
                let lXiaomi = lhs.name.lowercased().contains("band") || lhs.name.lowercased().contains("xiaomi")
                let rXiaomi = rhs.name.lowercased().contains("band") || rhs.name.lowercased().contains("xiaomi")
                if lXiaomi != rXiaomi { return lXiaomi }
                return lhs.rssi > rhs.rssi
            }
        }
    }

    func log(_ level: BLELogEntry.Level, _ message: String) {
        let entry = BLELogEntry(timestamp: Date(), level: level, message: message)
        logs.insert(entry, at: 0)
        if logs.count > 80 {
            logs.removeLast(logs.count - 80)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    private static func hexToData(_ hex: String) -> Data? {
        guard hex.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}

// MARK: - CBCentralManagerDelegate

extension MiBandManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            switch central.state {
            case .poweredOn:
                self.log(.info, "CoreBluetooth đã sẵn sàng trên iPhone.")
                if self.connectionState == .bluetoothOff {
                    self.connectionState = self.config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
                }
            case .poweredOff:
                self.connectionState = .bluetoothOff
            case .unauthorized:
                self.log(.error, "Chưa cấp quyền Bluetooth trong Cài đặt iPhone.")
            default:
                break
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let lower = name.lowercased()
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasXiaomiService = serviceUUIDs.contains(XiaomiBLEConstants.xiaomiServiceUUID) ||
            serviceUUIDs.contains(XiaomiBLEConstants.wearableServiceUUID)

        guard hasXiaomiService || lower.contains("band") || lower.contains("xiaomi") || lower.contains("mi ") else {
            return
        }

        Task { @MainActor in
            self.upsertDiscovered(peripheral: peripheral, rssi: RSSI.intValue, alreadyPaired: false)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            if !self.config.isAuthKeyValid && self.config.syncMode != .directBLEVela {
                self.log(.info, "Chưa nhập AuthKey — chuyển sang chế độ ANCS (Mi Fitness).")
                self.connectionState = .ancsOnly
                return
            }
            self.log(.info, "Đã thiết lập GATT với \(peripheral.name ?? "Mi Band 10"). Đang dò FE95...")
            self.connectionState = .handshaking
            peripheral.discoverServices([
                XiaomiBLEConstants.xiaomiServiceUUID,
                XiaomiBLEConstants.wearableServiceUUID
            ])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log(.error, "Kết nối BLE thất bại: \(error?.localizedDescription ?? "Không rõ")")
            self.connectionState = self.config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log(.warning, "Mất kết nối BLE với Mi Band 10.")
            self.bleProtocol.resetSession()
            self.rxBuffer.removeAll()
            self.writeQueue.removeAll()
            self.sessionOpened = false
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.connectionState = self.config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
        }
    }
}

// MARK: - CBPeripheralDelegate

extension MiBandManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                self.log(.error, "Lỗi tìm GATT service: \(error.localizedDescription)")
                return
            }
            guard let services = peripheral.services, !services.isEmpty else {
                peripheral.discoverServices(nil)
                return
            }
            for service in services {
                self.log(.info, "Tìm thấy service: \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard let chars = service.characteristics else { return }
            for char in chars {
                switch char.uuid {
                case XiaomiBLEConstants.charVersionInfoUUID:
                    peripheral.readValue(for: char)
                case XiaomiBLEConstants.charV2NotifyUUID:
                    self.notifyCharacteristic = char
                    peripheral.setNotifyValue(true, for: char)
                    self.log(.info, "Đã bật RX Notify (005E).")
                case XiaomiBLEConstants.charV2WriteUUID:
                    self.writeCharacteristic = char
                    self.log(.info, "Đã gắn TX Write (005F).")
                default:
                    break
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let error {
                self.log(.error, "Lỗi bật Notify \(characteristic.uuid.uuidString): \(error.localizedDescription)")
                return
            }
            if characteristic.uuid == XiaomiBLEConstants.charV2NotifyUUID,
               characteristic.isNotifying,
               self.writeCharacteristic != nil,
               self.config.isAuthKeyValid {
                let sessionFrame = self.bleProtocol.buildSessionConfigFrame()
                self.enqueueFrame(sessionFrame)
                self.log(.tx, "→ SessionConfig (0xA5A5, \(sessionFrame.count)B) qua 005F...")
            }
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor in
            self.pumpWriteQueue()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        Task { @MainActor in
            if characteristic.uuid == XiaomiBLEConstants.charVersionInfoUUID {
                let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
                self.log(.rx, "Phiên bản BLE (0050): \(hex)")
                return
            }

            if characteristic.uuid == XiaomiBLEConstants.charV2NotifyUUID {
                self.rxBuffer.append(contentsOf: data)
                let packets = XiaomiFrame.drain(&self.rxBuffer)
                if packets.isEmpty {
                    let hex = data.prefix(12).map { String(format: "%02x", $0) }.joined(separator: " ")
                    self.log(.rx, "← 005E (\(data.count)B): \(hex)")
                } else {
                    self.processIncomingPackets(packets)
                }
            }
        }
    }
}
