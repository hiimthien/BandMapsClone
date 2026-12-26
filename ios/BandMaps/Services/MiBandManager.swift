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
    @Published var packetsSentCount: Int = 0
    @Published var lastSyncTimestamp: Date?
    @Published var logs: [BLELogEntry] = []

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var massDataCharacteristic: CBCharacteristic?

    private let bleProtocol = XiaomiBLEProtocol()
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

    // MARK: - Scanning & Discovering Mi Band 10 on iOS

    func startScan() {
        guard centralManager.state == .poweredOn else {
            connectionState = .bluetoothOff
            log(.warning, "Vui lòng bật Bluetooth trên iPhone 12 Pro.")
            return
        }

        discoveredDevices.removeAll()
        connectionState = .scanning
        log(.info, "Bắt đầu quét Xiaomi Smart Band 10 (kể cả thiết bị đã ghép với Mi Fitness)...")

        // Critical on iOS: Mi Band 10 paired with Mi Fitness stops advertising,
        // so we MUST query already-connected system peripherals by Xiaomi Service UUIDs!
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: [
            XiaomiBLEConstants.xiaomiServiceUUID,
            XiaomiBLEConstants.wearableServiceUUID
        ])

        for p in systemConnected {
            upsertDiscovered(peripheral: p, rssi: -45, alreadyPaired: true)
            log(.info, "Phát hiện thiết bị đã ghép hệ thống: \(p.name ?? p.identifier.uuidString)")
        }

        // Also scan actively for advertising Xiaomi devices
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
        massDataCharacteristic = nil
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

        // Determine alert state & vibration cue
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

        // Only fire haptic edge-trigger on state transition so band doesn't buzz endlessly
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

        // Optional iPhone haptic feedback on critical alerts
        if shouldPulseVibration && config.phoneHapticsEnabled {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(alert == .overspeed ? .error : .warning)
        }

        // Throttle BLE packets to ~1.5 Hz unless alert escalated
        let now = Date()
        let bleInterval = shouldPulseVibration ? 0.15 : 0.65
        if now.timeIntervalSince(lastBlePushDate) >= bleInterval {
            lastBlePushDate = now
            sendViaBLEIfReady(payload: payload)
        }

        // ANCS fallback (works immediately with official Mi Fitness on iPhone 12 Pro!)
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
        sendViaBLEIfReady(payload: testPayload)
        sendLocalANCSNotification(
            title: "➡️ Rẽ phải sau 80m • Đ. Nguyễn Huệ",
            body: "BandMaps → Mi Band 10 (58/50 km/h)",
            delaySeconds: nil
        )
        log(.tx, "Đã gửi gói kiểm tra tới Mi Band 10 (BLE + ANCS).")
    }

    /// Schedules a test turn alert 5 seconds later so the user can lock the iPhone screen and verify Mi Band 10 ANCS delivery
    func sendDelayedLockScreenTestAlert(delaySeconds: TimeInterval = 5) {
        sendLocalANCSNotification(
            title: "➡️ Rẽ phải sau 100m • Đường Số 1",
            body: "BandMaps đang kết nối Mi Band 10 thành công!",
            delaySeconds: delaySeconds
        )
        log(.tx, "Đã hẹn gửi thông báo test sau \(Int(delaySeconds)) giây — hãy khóa màn hình iPhone ngay!")
    }

    // MARK: - BLE Transmission

    private func sendViaBLEIfReady(payload: BandNavigationPayload) {
        guard let peripheral = connectedPeripheral,
              let txChar = massDataCharacteristic ?? writeCharacteristic else {
            return
        }

        do {
            let framed = try bleProtocol.buildVelaNavigationPacket(
                packageName: config.velaPackageName,
                payload: payload
            )
            let maxLen = peripheral.maximumWriteValueLength(for: .withoutResponse)
            let chunks = XiaomiBLEProtocol.chunk(framed, mtu: maxLen)
            let writeType: CBCharacteristicWriteType = txChar.properties.contains(.writeWithoutResponse)
                ? .withoutResponse
                : .withResponse

            for chunk in chunks {
                peripheral.writeValue(chunk, for: txChar, type: writeType)
            }
            packetsSentCount += 1
            lastSyncTimestamp = Date()
        } catch {
            log(.error, "Lỗi đóng gói BLE: \(error.localizedDescription)")
        }
    }

    // MARK: - ANCS Local Notification Bridge (iOS -> Mi Fitness -> Mi Band 10)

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
        // Clear old turn notifications so Mi Band 10 always triggers a fresh alert
        center.removeAllDeliveredNotifications()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // Non-nil sound is REQUIRED on iOS for ANCS to forward & vibrate Bluetooth wearables like Mi Band 10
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
                self.log(.info, "Chưa nhập AuthKey — chuyển sang chế độ ANCS (Mi Fitness) để nhận chỉ đường ngay.")
                self.connectionState = .ancsOnly
                return
            }
            self.log(.info, "Đã thiết lập kết nối GATT với \(peripheral.name ?? "Mi Band 10"). Đang dò dịch vụ Xiaomi...")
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
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.massDataCharacteristic = nil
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
                self.log(.warning, "Không thấy service 0xFE95; đang quét toàn bộ dịch vụ của thiết bị...")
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
                // Xiaomi Smart Band 9 / 10 BLE V2 (FE95 -> 0050 / 005E / 005F)
                case XiaomiBLEConstants.charVersionInfoUUID:
                    peripheral.readValue(for: char)
                    self.log(.info, "Đang đọc thông tin phiên bản 0050...")
                case XiaomiBLEConstants.charV2NotifyUUID:
                    self.notifyCharacteristic = char
                    peripheral.setNotifyValue(true, for: char)
                    self.log(.info, "Đã gắn RX Notify Mi Band 10 (005E).")
                case XiaomiBLEConstants.charV2WriteUUID:
                    self.writeCharacteristic = char
                    self.massDataCharacteristic = char
                    if char.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: char)
                    }
                    self.log(.info, "Đã gắn TX/Data Mi Band 10 (005F).")

                // Legacy Band 8 fallback (0051 / 0052 / 0053)
                case XiaomiBLEConstants.charNotifyProtoUUID:
                    if self.notifyCharacteristic == nil {
                        self.notifyCharacteristic = char
                        peripheral.setNotifyValue(true, for: char)
                        self.log(.info, "Đã bật Notify trên characteristic 0051.")
                    }
                case XiaomiBLEConstants.charWriteProtoUUID:
                    if self.writeCharacteristic == nil {
                        self.writeCharacteristic = char
                        self.log(.info, "Đã gắn TX Protobuf characteristic 0052.")
                    }
                case XiaomiBLEConstants.charMassDataUUID:
                    if self.massDataCharacteristic == nil {
                        self.massDataCharacteristic = char
                        self.log(.info, "Đã gắn TX Interconnect/MassData characteristic 0053.")
                    }
                default:
                    self.log(.info, "Char khác: \(char.uuid.uuidString) [props=\(char.properties.rawValue)]")
                    break
                }
            }

            // Begin Xiaomi AuthKey handshake once TX characteristic (005F or 0052) is discovered
            if let tx = self.writeCharacteristic {
                if self.config.isAuthKeyValid {
                    let req = self.bleProtocol.buildAuthNonceRequest(phoneId: self.config.phoneId)
                    let writeType: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse)
                        ? .withoutResponse
                        : .withResponse
                    peripheral.writeValue(req, for: tx, type: writeType)
                    self.log(.tx, "Đã gửi gói Auth Nonce qua \(tx.uuid.uuidString) (\(req.count)B, \(writeType == .withoutResponse ? "noResp" : "withResp")).")
                } else {
                    self.log(.warning, "Chưa nhập AuthKey 32 ký tự hợp lệ — dùng chế độ ANCS dự phòng.")
                    self.connectionState = self.config.syncMode == .directBLEVela ? .handshaking : .ancsOnly
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        Task { @MainActor in
            let hexPreview = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
            self.log(.rx, "Nhận \(data.count)B từ \(characteristic.uuid.uuidString): \(hexPreview)")

            if characteristic.uuid == XiaomiBLEConstants.charVersionInfoUUID {
                return
            }

            if !self.bleProtocol.isAuthenticated,
               let authKey = self.config.authKeyData,
               let tx = self.writeCharacteristic {
                if let verifyPacket = self.bleProtocol.handleBandNonceResponse(data, authKeyData: authKey) {
                    let writeType: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse)
                        ? .withoutResponse
                        : .withResponse
                    peripheral.writeValue(verifyPacket, for: tx, type: writeType)
                    self.connectionState = .connected
                    self.log(.tx, "Đã gửi HMAC-SHA256 qua \(tx.uuid.uuidString) → Kênh Vela BLE sẵn sàng!")
                }
            }
        }
    }
}
