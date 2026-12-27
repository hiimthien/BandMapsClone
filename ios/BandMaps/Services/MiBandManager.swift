import Foundation
import CoreBluetooth
import CoreLocation
import UserNotifications
import UniformTypeIdentifiers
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
    @Published var isVelaAppReady: Bool = false
    /// Auto-enabled when Mi Band 10 reports Vela QuickApp v13+ (`{"req":"sync","v":13}`);
    /// stays false for existing <= v1.0.12 so Sideloadly-only updates work with zero AstroBox reinstall!
    @Published var watchSupportsLiveOverlay: Bool = false
    /// Non-nil while iPhone is directly installing bundled `bandmaps.rpk` onto Mi Band 10 over BLE (zero AstroBox!)
    @Published var rpkInstallProgress: Double?
    @Published var rpkInstallStatusText: String?
    @Published var packetsSentCount: Int = 0
    @Published var lastSyncTimestamp: Date?
    @Published var logs: [BLELogEntry] = []

    enum WatchMapCommand {
        case sync
        case center
        case pan(dx: Int, dy: Int)
    }

    /// Fired whenever Mi Band 10 is authenticated and `com.bandmaps.vela` is ready (or asks for a sync)
    var onBandReadyForMap: (@MainActor () -> Void)?
    /// Fired when the user swipes or taps on Mi Band 10 to pan/recenter the live Apple Map
    var onBandMapCommand: (@MainActor (WatchMapCommand) -> Void)?

    private enum QueuedPayload {
        case command(protobuf: Data, encrypted: Bool)
        case bulkPart(Data)
    }

    private struct PendingL1Frame {
        let seq: UInt8
        let frame: Data
        let isRpkBulkPart: Bool
        var sentAt: Date?
        var retries: Int = 0
    }

    private let bundledRpkVersionCode = 15
    private var isInstallingRpk = false
    private var rpkInstallTriedThisSession = false
    /// 0 = OronBox (pkg, v15, slice-6), 1 = OpenMemeBand (pkg, v114514, slice-4), 2 = AstroBox (empty pkg, v1, slice-6)
    private var rpkAttemptMode = 0
    private var rpkPendingData: Data?
    private var rpkPrepareSliceLength: Int?
    private var rpkTotalParts = 0
    private var rpkAckedParts = 0
    private var rpkVerifyFallbackTask: Task<Void, Never>?
    private var sessionConfigWatchdogTask: Task<Void, Never>?

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    private let bleProtocol = XiaomiBLEProtocol()
    private var rxBuffer: [UInt8] = []
    /// Frame-level TX queues: each L1 frame is sliced and written atomically via `activeTxChunks`
    /// so an 8-byte ACK can NEVER splice into the middle of a multi-chunk 4104B RPK data frame!
    private var controlFrameQueue: [Data] = []
    private var dataFrameQueue: [Data] = []
    private var activeTxChunks: [(Data, CBCharacteristic)] = []
    /// Payloads queued BEFORE L1 seq assignment so dropping/reordering never creates an L1 seq gap!
    private var pendingPayloads: [QueuedPayload] = []
    private var inFlightFrames: [PendingL1Frame] = []
    private let maxInFlightFrames = 3
    private var ackWatchdogTask: Task<Void, Never>?
    private var sessionOpened = false
    private var userRequestedDisconnect = false
    private var liveMapImageId: Int = Int(Date().timeIntervalSince1970) % 100_000
    private var lastLiveMapPushDate: Date = .distantPast
    /// Geographic anchor of the latest PNG frame streamed to Mi Band 10 for smooth sub-second map glide
    private(set) var activeMapAnchor: MiniMapRenderer.LiveMapAnchor?

    private var sequenceNumber: Int = 0
    private var lastBlePushDate: Date = .distantPast
    private var lastBleTelemetrySignature: String = ""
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
        userRequestedDisconnect = false
        resetTransportState()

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
        userRequestedDisconnect = true
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        resetTransportState()
        connectionState = config.syncMode == .ancsFallback ? .ancsOnly : .disconnected
        log(.info, "Đã ngắt kết nối Mi Band 10.")
    }

    private func resetTransportState() {
        ackWatchdogTask?.cancel()
        ackWatchdogTask = nil
        rpkVerifyFallbackTask?.cancel()
        rpkVerifyFallbackTask = nil
        sessionConfigWatchdogTask?.cancel()
        sessionConfigWatchdogTask = nil
        rxBuffer.removeAll()
        controlFrameQueue.removeAll()
        dataFrameQueue.removeAll()
        activeTxChunks.removeAll()
        pendingPayloads.removeAll()
        inFlightFrames.removeAll()
        sessionOpened = false
        isVelaAppReady = false
        watchSupportsLiveOverlay = false
        isInstallingRpk = false
        rpkInstallTriedThisSession = false
        rpkAttemptMode = 0
        rpkPendingData = nil
        rpkPrepareSliceLength = nil
        rpkTotalParts = 0
        rpkAckedParts = 0
        rpkInstallProgress = nil
        rpkInstallStatusText = nil
        bleProtocol.resetSession()
    }

    // MARK: - Streaming Navigation Payload to Mi Band 10

    func pushNavigationUpdate(
        isActive: Bool,
        maneuver: ManeuverType,
        roundaboutExit: Int? = nil,
        nextAfterManeuver: ManeuverType? = nil,
        routeProgressPercent: Int = 0,
        distanceToTurnMeters: Double,
        remainingDistanceMeters: Double,
        remainingSeconds: TimeInterval,
        roadName: String,
        currentSpeedKmh: Double,
        speedLimitKmh: Int?,
        miniMapPoints: [[Int]],
        nextTurnPoint: [Int]?,
        currentCoordinate: CLLocationCoordinate2D? = nil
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

        // Compute real-time smooth map glide + GPS puck coordinates relative to the displayed PNG
        var motionMid: Int? = nil
        var motionOx: Int? = nil
        var motionOy: Int? = nil
        var motionPx: Int? = nil
        var motionPy: Int? = nil
        if watchSupportsLiveOverlay, let coord = currentCoordinate, let anchor = activeMapAnchor {
            let delta = MiniMapRenderer.computeLiveMotion(currentLocation: coord, anchor: anchor)
            motionMid = anchor.imageId
            motionOx = delta.mapOffX
            motionOy = delta.mapOffY
            motionPx = delta.puckX
            motionPy = delta.puckY
        }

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
            sun: config.sunlightHighContrast ? 1 : 0,
            ex: roundaboutExit,
            mid: motionMid,
            ox: motionOx,
            oy: motionOy,
            px: motionPx,
            py: motionPy
        )

        // Only publish latestPayload when visible fields changed (prevents 60Hz SwiftUI Map redraws!)
        if latestPayload.act != payload.act ||
            latestPayload.dir != payload.dir ||
            latestPayload.dist != payload.dist ||
            latestPayload.spd != payload.spd ||
            latestPayload.lim != payload.lim ||
            latestPayload.alrt != payload.alrt ||
            latestPayload.road != payload.road ||
            latestPayload.ex != payload.ex ||
            latestPayload.ox != payload.ox ||
            latestPayload.oy != payload.oy ||
            latestPayload.px != payload.px ||
            latestPayload.py != payload.py {
            latestPayload = payload
        }

        if shouldPulseVibration && config.phoneHapticsEnabled {
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(alert == .overspeed ? .error : .warning)
        }

        // Delta-deduplicate BLE telemetry while allowing smooth 2.5-3 Hz map glide & puck updates!
        let distBucket = distInt > 200 ? (distInt / 10) * 10 : (distInt / 5) * 5
        let oxBucket = (motionOx ?? 0) / 2
        let oyBucket = (motionOy ?? 0) / 2
        let pxBucket = (motionPx ?? 106) / 3
        let pyBucket = (motionPy ?? 338) / 3
        let sig = "\(isActive ? 1 : 0)|\(maneuver.bandCode)|\(distBucket)|\(speedInt)|\(limitInt)|\(alert.rawValue)|\(payload.road)|\(oxBucket),\(oyBucket)|\(pxBucket),\(pyBucket)"
        let now = Date()
        let bleInterval = shouldPulseVibration ? 0.12 : 0.35
        let isUrgent = shouldPulseVibration || alert != .normal
        if (sig != lastBleTelemetrySignature && now.timeIntervalSince(lastBlePushDate) >= bleInterval) ||
            (shouldPulseVibration) ||
            now.timeIntervalSince(lastBlePushDate) >= 3.0 {
            lastBleTelemetrySignature = sig
            lastBlePushDate = now
            sendPayloadToVelaAppIfReady(payload, urgent: isUrgent)
        }

        // When BLE is connected to Mi Band 10, NEVER spam iOS notifications on top of the watch map —
        // render the visual upcoming-turn alert card directly inside BandMaps on the wrist!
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
            sun: config.sunlightHighContrast ? 1 : 0,
            ex: nil,
            mid: activeMapAnchor?.imageId,
            ox: 0,
            oy: 0,
            px: 106,
            py: 338
        )
        latestPayload = testPayload
        sendPayloadToVelaAppIfReady(testPayload)
        sendLocalANCSNotification(
            title: "→ Rẽ phải sau 80m • Đ. Nguyễn Huệ",
            body: "BandMaps → Mi Band 10 (58/50 km/h)",
            maneuver: .turnRight,
            distanceMeters: 80,
            roadName: "Đ. Nguyễn Huệ",
            alert: .approachingTurn,
            speedKmh: 58,
            limitKmh: 50,
            delaySeconds: nil
        )
        log(.tx, "Đã gửi gói kiểm tra (kèm ảnh sắp rẽ) tới Mi Band 10 & iPhone.")
    }

    func sendDelayedLockScreenTestAlert(delaySeconds: TimeInterval = 5) {
        sendLocalANCSNotification(
            title: "→ Rẽ phải sau 100m • Đường Số 1",
            body: "Sắp rẽ phải vào Đường Số 1 • Giới hạn 50 km/h",
            maneuver: .turnRight,
            distanceMeters: 100,
            roadName: "Đường Số 1",
            alert: .approachingTurn,
            speedKmh: 42,
            limitKmh: 50,
            delaySeconds: delaySeconds
        )
        log(.tx, "Đã hẹn gửi thông báo ảnh sắp rẽ sau \(Int(delaySeconds)) giây — hãy khóa màn hình iPhone ngay!")
    }

    /// Streams a real 212x520 quantized 32-bit RGBA PNG snapshot to Mi Band 10 `com.bandmaps.vela`
    /// and stores its geographic anchor for sub-second live map gliding + GPS puck overlay.
    func pushLiveMapSnapshotIfDue(_ snapshot: MiniMapRenderer.LiveMapSnapshot, force: Bool = false) {
        let pngData = snapshot.pngData
        liveMapSnapshotImage = UIImage(data: pngData)

        guard bleProtocol.isAuthenticated,
              !isInstallingRpk,
              let fp = bleProtocol.targetAppFingerprint else {
            return
        }
        // Avoid piling up chunks if previous image is still streaming over BLE
        guard pendingPayloads.count <= 3 else { return }

        let now = Date()
        guard force || now.timeIntervalSince(lastLiveMapPushDate) >= 1.5 else { return }
        lastLiveMapPushDate = now

        liveMapImageId += 1
        let imageId = liveMapImageId
        activeMapAnchor = MiniMapRenderer.LiveMapAnchor(
            imageId: imageId,
            originLocation: snapshot.originLocation,
            headingDegrees: snapshot.headingDegrees,
            pixelsPerMeter: snapshot.pixelsPerMeter,
            puckAnchorX: snapshot.puckAnchorX,
            puckAnchorY: snapshot.puckAnchorY
        )
        let pkgName = config.velaPackageName
        let ax = Int(snapshot.puckAnchorX.rounded())
        let ay = Int(snapshot.puckAnchorY.rounded())

        // Encode Base64 & slice off the MainActor so iPhone 12 Pro UI stays locked at 60fps
        Task.detached(priority: .utility) { [weak self] in
            let b64 = pngData.base64EncodedString()
            let chunkLen = 960
            var slices: [String] = []
            slices.reserveCapacity((b64.count / chunkLen) + 1)
            var idx = b64.startIndex
            while idx < b64.endIndex {
                let end = b64.index(idx, offsetBy: chunkLen, limitedBy: b64.endIndex) ?? b64.endIndex
                slices.append(String(b64[idx..<end]))
                idx = end
            }
            let total = slices.count
            let chunkPayloads: [Data] = slices.enumerated().map { (i, slice) in
                // Include anchor puck position (ax, ay) on chunk 0 so watch centers chevron cleanly on swap
                if i == 0 {
                    return Data("{\"img\":1,\"id\":\(imageId),\"i\":0,\"n\":\(total),\"ax\":\(ax),\"ay\":\(ay),\"d\":\"\(slice)\"}".utf8)
                }
                return Data("{\"img\":1,\"id\":\(imageId),\"i\":\(i),\"n\":\(total),\"d\":\"\(slice)\"}".utf8)
            }

            await MainActor.run {
                guard let self, self.bleProtocol.isAuthenticated, !self.isInstallingRpk, self.pendingPayloads.count <= 3 else { return }
                for chunkBytes in chunkPayloads {
                    let cmd = self.bleProtocol.buildSendRawPhoneMessageCommand(
                        packageName: pkgName,
                        fingerprint: fp,
                        content: chunkBytes
                    )
                    self.sendCommand(cmd, encrypted: true, urgent: false)
                }
            }
        }
    }

    // MARK: - BLE V2/V3 Frame Queue & ACK-Paced Encrypted Transmission

    private func sendPayloadToVelaAppIfReady(_ payload: BandNavigationPayload, urgent: Bool = false) {
        guard bleProtocol.isAuthenticated,
              !isInstallingRpk,
              let fp = bleProtocol.targetAppFingerprint else {
            return
        }
        // Let urgent turn/overspeed alerts jump ahead of image chunks; skip non-urgent ticks if busy
        if !urgent && pendingPayloads.count > 4 { return }
        do {
            let cmd = try bleProtocol.buildSendPhoneMessageCommand(
                packageName: config.velaPackageName,
                fingerprint: fp,
                payload: payload
            )
            sendCommand(cmd, encrypted: true, urgent: urgent)
            packetsSentCount += 1
            lastSyncTimestamp = Date()
        } catch {
            log(.error, "Lỗi đóng gói JSON Vela: \(error.localizedDescription)")
        }
    }

    private func sendCommand(_ protobuf: Data, encrypted: Bool, urgent: Bool = false) {
        let item = QueuedPayload.command(protobuf: protobuf, encrypted: encrypted)
        if urgent && !pendingPayloads.isEmpty {
            pendingPayloads.insert(item, at: 0)
        } else {
            pendingPayloads.append(item)
        }
        flushPendingDataFrames()
    }

    private func sendBulkDataPart(_ partBytes: Data) {
        pendingPayloads.append(.bulkPart(partBytes))
        flushPendingDataFrames()
    }

    /// Installs the bundled `bandmaps.rpk` (v1.0.13) directly from iPhone onto Mi Band 10 over BLE — ZERO AstroBox needed!
    func startBundledRpkInstall(autoTriggered: Bool = false) {
        guard bleProtocol.isAuthenticated else {
            log(.warning, "Hãy kết nối BLE Mi Band 10 trước khi cài BandMaps lên đồng hồ.")
            return
        }
        guard !isInstallingRpk else { return }
        guard let url = Bundle.main.url(forResource: "bandmaps", withExtension: "rpk"),
              let data = try? Data(contentsOf: url), !data.isEmpty else {
            log(.error, "Không tìm thấy tệp bandmaps.rpk nhúng trong ứng dụng.")
            return
        }

        isInstallingRpk = true
        rpkInstallTriedThisSession = true
        rpkAttemptMode = 0
        rpkPendingData = data
        rpkPrepareSliceLength = nil
        rpkTotalParts = 0
        rpkAckedParts = 0
        rpkInstallProgress = 0.02
        rpkInstallStatusText = autoTriggered
            ? "Đồng hồ chưa có BandMaps — đang tự cài qua Bluetooth..."
            : "Đang chuẩn bị cài BandMaps lên Mi Band 10..."
        log(.tx, "→ Tự động cài \(config.velaPackageName) (\(data.count / 1024) KB) thẳng sang Mi Band 10 qua BLE (không cần AstroBox)...")

        // Safely clear un-sequenced pending map chunks (no L1 seq gap possible!)
        pendingPayloads.removeAll()
        let prepCmd = bleProtocol.buildPrepareRpkInstallCommand(
            packageName: config.velaPackageName,
            versionCode: bundledRpkVersionCode,
            size: data.count
        )
        sendCommand(prepCmd, encrypted: true, urgent: true)
    }

    private func finishRpkInstallState(statusMessage: String?, success: Bool) {
        rpkVerifyFallbackTask?.cancel()
        rpkVerifyFallbackTask = nil
        isInstallingRpk = false
        rpkPendingData = nil
        rpkTotalParts = 0
        rpkAckedParts = 0
        if success {
            rpkInstallProgress = 1.0
            rpkInstallStatusText = statusMessage ?? "Đã cài xong BandMaps lên Mi Band 10!"
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !self.isInstallingRpk else { return }
                self.rpkInstallProgress = nil
                self.rpkInstallStatusText = nil
            }
        } else {
            rpkInstallProgress = nil
            rpkInstallStatusText = statusMessage
        }
    }

    private func enqueueControlFrame(_ frame: Data) {
        controlFrameQueue.append(frame)
        pumpWriteQueue()
    }

    private func enqueueDataFrame(_ frame: Data) {
        dataFrameQueue.append(frame)
        pumpWriteQueue()
    }

    private func sliceFrameIntoChunks(_ frame: Data, peripheral: CBPeripheral, tx: CBCharacteristic) -> [(Data, CBCharacteristic)] {
        let writeType: CBCharacteristicWriteType = tx.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let chunkSize = max(20, min(182, peripheral.maximumWriteValueLength(for: writeType)))
        var chunks: [(Data, CBCharacteristic)] = []
        chunks.reserveCapacity((frame.count + chunkSize - 1) / chunkSize)
        var offset = 0
        while offset < frame.count {
            let end = min(offset + chunkSize, frame.count)
            chunks.append((frame.subdata(in: offset..<end), tx))
            offset = end
        }
        return chunks
    }

    private func flushPendingDataFrames() {
        // Strict stop-and-wait (window = 1) during RPK bulk install guarantees 100% bit-perfect ordered delivery over BLE!
        let windowLimit = isInstallingRpk ? 1 : maxInFlightFrames
        while inFlightFrames.count < windowLimit && !pendingPayloads.isEmpty {
            let queued = pendingPayloads.removeFirst()
            let next: PendingL1Frame
            switch queued {
            case .command(let protobuf, let encrypted):
                let enc = bleProtocol.encodeCommandFrameWithSeq(protobuf, encrypted: encrypted)
                next = PendingL1Frame(seq: enc.seq, frame: enc.frame, isRpkBulkPart: false, sentAt: Date())
            case .bulkPart(let partBytes):
                let enc = bleProtocol.encodeBulkDataFrameWithSeq(partBytes)
                next = PendingL1Frame(seq: enc.seq, frame: enc.frame, isRpkBulkPart: true, sentAt: Date())
            }
            inFlightFrames.append(next)
            enqueueDataFrame(next.frame)
        }
        scheduleAckWatchdogIfNeeded()
    }

    private func seqLessOrEqual(_ a: UInt8, _ b: UInt8) -> Bool {
        ((Int(b) - Int(a)) & 0xFF) < 128
    }

    private func handleIncomingAck(seq: UInt8) {
        // Exact Xiaomi L1 cumulative ACK (matching OronBox): ONLY pop frames with item.seq <= seq;
        // NEVER pop un-acked frames when a duplicate/stale ACK arrives!
        var ackedBulkCount = 0
        var advanced = false
        while let front = inFlightFrames.first, seqLessOrEqual(front.seq, seq) {
            if front.isRpkBulkPart { ackedBulkCount += 1 }
            inFlightFrames.removeFirst()
            advanced = true
        }
        guard advanced else { return }

        if isInstallingRpk && ackedBulkCount > 0 && rpkTotalParts > 0 {
            rpkAckedParts = min(rpkTotalParts, rpkAckedParts + ackedBulkCount)
            let ratio = Double(rpkAckedParts) / Double(rpkTotalParts)
            rpkInstallProgress = min(0.95, 0.08 + ratio * 0.87)
            rpkInstallStatusText = "Đang cài BandMaps lên Mi Band 10... \(Int((rpkInstallProgress ?? 0) * 100))%"

            let hasMoreBulkPending = pendingPayloads.contains {
                if case .bulkPart = $0 { return true }
                return false
            }
            if rpkAckedParts >= rpkTotalParts && !hasMoreBulkPending && !inFlightFrames.contains(where: { $0.isRpkBulkPart }) {
                rpkInstallStatusText = "Đã gửi xong \(rpkTotalParts)/\(rpkTotalParts) gói — đồng hồ đang giải nén..."
                log(.info, "Đã truyền đủ \(rpkTotalParts) phần bandmaps.rpk! Đang chờ Mi Band 10 hoàn tất cài đặt...")
                // Wait for 20/2 install result, with automatic 6.5s fallback list refresh (spec §5)
                rpkVerifyFallbackTask?.cancel()
                rpkVerifyFallbackTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 6_500_000_000)
                    guard let self, !Task.isCancelled, self.isInstallingRpk else { return }
                    self.log(.info, "Kiểm tra danh sách ứng dụng (20/0) sau khi cài...")
                    self.sendCommand(self.bleProtocol.buildGetInstalledAppsCommand(), encrypted: true, urgent: true)
                }
            }
        }
        flushPendingDataFrames()
    }

    private func handleIncomingNack(seq: UInt8) {
        // Proper Xiaomi L1 Go-Back-N NACK: ACK everything before `seq`, then retransmit `seq` and all later in-flight frames
        handleIncomingAck(seq: seq &- 1)
        for idx in inFlightFrames.indices where seqLessOrEqual(seq, inFlightFrames[idx].seq) {
            if inFlightFrames[idx].retries < 5 {
                inFlightFrames[idx].retries += 1
                inFlightFrames[idx].sentAt = Date()
                enqueueDataFrame(inFlightFrames[idx].frame)
            } else if inFlightFrames[idx].isRpkBulkPart {
                log(.error, "Gói RPK seq=\(inFlightFrames[idx].seq) bị NACK quá 5 lần — hủy cài để tránh file lỗi.")
                pendingPayloads.removeAll()
                inFlightFrames.removeAll()
                finishRpkInstallState(statusMessage: "Mất gói Bluetooth khi cài — bấm thử lại gần iPhone hơn.", success: false)
                return
            }
        }
        scheduleAckWatchdogIfNeeded()
    }

    private func scheduleAckWatchdogIfNeeded() {
        ackWatchdogTask?.cancel()
        guard !inFlightFrames.isEmpty else {
            ackWatchdogTask = nil
            return
        }
        ackWatchdogTask = Task { @MainActor [weak self] in
            let waitNs: UInt64 = (self?.isInstallingRpk == true) ? 6_000_000_000 : 2_200_000_000
            try? await Task.sleep(nanoseconds: waitNs)
            guard let self, !Task.isCancelled, !self.inFlightFrames.isEmpty else { return }
            let isBulk = self.inFlightFrames[0].isRpkBulkPart
            let maxRetries = isBulk ? 4 : 1
            if self.inFlightFrames[0].retries < maxRetries {
                self.inFlightFrames[0].retries += 1
                self.inFlightFrames[0].sentAt = Date()
                self.enqueueDataFrame(self.inFlightFrames[0].frame)
                self.scheduleAckWatchdogIfNeeded()
            } else if isBulk {
                // NEVER silently drop a bulk RPK part (would corrupt the zip!)
                self.log(.error, "Hết thời gian chờ ACK gói RPK seq=\(self.inFlightFrames[0].seq) — hủy cài đặt.")
                self.pendingPayloads.removeAll()
                self.inFlightFrames.removeAll()
                self.finishRpkInstallState(statusMessage: "Hết thời gian chờ đồng hồ phản hồi — hãy bấm thử lại.", success: false)
            } else {
                // Advance window for non-critical live telemetry
                self.inFlightFrames.removeFirst()
                self.flushPendingDataFrames()
            }
        }
    }

    private func pumpWriteQueue() {
        guard let peripheral = connectedPeripheral, let tx = writeCharacteristic else { return }
        while true {
            if activeTxChunks.isEmpty {
                if !controlFrameQueue.isEmpty {
                    let frame = controlFrameQueue.removeFirst()
                    activeTxChunks = sliceFrameIntoChunks(frame, peripheral: peripheral, tx: tx)
                } else if !dataFrameQueue.isEmpty {
                    let frame = dataFrameQueue.removeFirst()
                    activeTxChunks = sliceFrameIntoChunks(frame, peripheral: peripheral, tx: tx)
                } else {
                    return
                }
            }
            let (chunk, char) = activeTxChunks[0]
            if char.properties.contains(.writeWithoutResponse) {
                guard peripheral.canSendWriteWithoutResponse else { return }
                activeTxChunks.removeFirst()
                peripheral.writeValue(chunk, for: char, type: .withoutResponse)
            } else {
                activeTxChunks.removeFirst()
                peripheral.writeValue(chunk, for: char, type: .withResponse)
            }
        }
    }

    // MARK: - Handle Decoded Xiaomi V2/V3 Frames

    private func processIncomingPackets(_ packets: [XiaomiFrame.Packet]) {
        for packet in packets {
            switch packet.kind {
            case XiaomiFrame.kindSessionConfig:
                sessionConfigWatchdogTask?.cancel()
                sessionConfigWatchdogTask = nil
                log(.rx, "Nhận SessionConfig OK từ Mi Band 10!")
                if !sessionOpened {
                    sessionOpened = true
                    let nonceCmd = bleProtocol.buildAuthNonceCommand(phoneId: config.phoneId)
                    sendCommand(nonceCmd, encrypted: false)
                    log(.tx, "→ Auth 1/2: Gửi Nonce xác thực...")
                }

            case XiaomiFrame.kindData:
                // Always ACK every received data packet immediately on high-priority control queue
                enqueueControlFrame(bleProtocol.buildAckFrame(for: packet.seq))
                if let body = bleProtocol.decodeCommandPayload(from: packet) {
                    handleWearPacket(body)
                }

            case XiaomiFrame.kindAck:
                handleIncomingAck(seq: packet.seq)

            case XiaomiFrame.kindNack:
                log(.warning, "← NACK seq=\(packet.seq), đang gửi lại...")
                handleIncomingNack(seq: packet.seq)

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
                    deviceName: "BandMaps"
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
                let capSummary = XiaomiBLEProtocol.parseAuthConfirmSummary(from: body)
                log(.info, "Xác thực Mi Band 10 THÀNH CÔNG (\(capSummary))! Đang dò mini-app \(config.velaPackageName)...")
                sendCommand(bleProtocol.buildGetInstalledAppsCommand(), encrypted: true)
            } else {
                log(.error, "Xác thực Auth 2/2 bị từ chối (status=\(status)).")
            }

        case (20, 0): // GET_INSTALLED_LIST reply
            let apps = XiaomiBLEProtocol.parseInstalledApps(from: body)
            log(.rx, "Tìm thấy \(apps.count) QuickApp trên Mi Band 10.")
            if let match = apps.first(where: { $0.packageName == config.velaPackageName }) {
                // If we just finished uploading RPK over BLE, celebrate and launch!
                if isInstallingRpk {
                    finishRpkInstallState(statusMessage: "Cài đặt BandMaps thành công!", success: true)
                } else if match.versionCode > 0 && match.versionCode < bundledRpkVersionCode && !rpkInstallTriedThisSession {
                    log(.info, "Phát hiện BandMaps cũ (v\(match.versionCode)) — tự động nâng cấp lên v\(bundledRpkVersionCode) qua BLE!")
                    startBundledRpkInstall(autoTriggered: true)
                    return
                }

                bleProtocol.targetAppFingerprint = match.fingerprint
                isVelaAppReady = true
                log(.info, "Khớp \(match.appName) (\(match.packageName) v\(match.versionCode))! Đang mở bản đồ trên Mi Band 10...")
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
                // 3. Give QuickApp ~1.0s to open interconnect, then re-announce CONNECTED + push real Apple Maps!
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, self.isVelaAppReady, let fp = self.bleProtocol.targetAppFingerprint else { return }
                    self.sendCommand(
                        self.bleProtocol.buildSyncPhoneAppStatusCommand(
                            packageName: self.config.velaPackageName,
                            fingerprint: fp,
                            connected: true
                        ),
                        encrypted: true
                    )
                    self.sendPayloadToVelaAppIfReady(self.latestPayload)
                    self.onBandReadyForMap?()
                }
            } else {
                if isInstallingRpk {
                    finishRpkInstallState(statusMessage: "Đồng hồ chưa hiển thị BandMaps sau khi gửi.", success: false)
                    log(.warning, "Sau khi truyền .rpk vẫn chưa thấy \(config.velaPackageName) trong danh sách.")
                } else if !rpkInstallTriedThisSession {
                    log(.info, "Chưa thấy \(config.velaPackageName) trên đồng hồ — tự động cài thẳng từ iPhone qua BLE!")
                    startBundledRpkInstall(autoTriggered: true)
                } else {
                    let names = apps.map { $0.packageName }.joined(separator: ", ")
                    log(.warning, "Chưa thấy \(config.velaPackageName) trên đồng hồ (đang có: \(names.isEmpty ? "trống" : names)).")
                }
            }

        case (20, 1): // INSTALL_PREPARE reply
            guard isInstallingRpk, let rpkData = rpkPendingData else { return }
            let reply = XiaomiBLEProtocol.parseRpkPrepareReply(from: body)
            let code = reply?.status ?? -1
            if code == 0 {
                rpkPrepareSliceLength = reply?.sliceLength
                rpkInstallProgress = 0.06
                rpkInstallStatusText = "Đồng hồ chấp nhận! Đang mở kênh truyền dữ liệu..."
                log(.rx, "← 20/1 OK (slice=\(reply?.sliceLength ?? 0)). Gửi bắt tay DataUpload (22/0)...")
                sendCommand(bleProtocol.buildDataUploadRequestCommand(uploadType: XiaomiBLEProtocol.uploadTypeQuickApp, data: rpkData), encrypted: true, urgent: true)
            } else if code == 2 {
                log(.info, "← 20/1 báo ứng dụng đã tồn tại trên đồng hồ — đang mở ngay...")
                finishRpkInstallState(statusMessage: "BandMaps đã có sẵn trên đồng hồ!", success: true)
                sendCommand(bleProtocol.buildGetInstalledAppsCommand(), encrypted: true, urgent: true)
            } else {
                let reason = Self.rpkPrepareErrorLabel(code)
                log(.error, "← Đồng hồ từ chối cài BandMaps (20/1 status=\(code): \(reason)).")
                finishRpkInstallState(statusMessage: "Không thể tự cài: \(reason) (mã \(code))", success: false)
            }

        case (22, 0): // DataUpload Handshake ACK -> stream Channel 2 plaintext parts!
            guard isInstallingRpk, let rpkData = rpkPendingData else { return }
            guard let ack = XiaomiBLEProtocol.parseDataUploadAck(from: body) else {
                log(.error, "← 22/0 không đọc được gói xác nhận.")
                finishRpkInstallState(statusMessage: "Lỗi phản hồi truyền tệp (22/0)", success: false)
                return
            }
            guard ack.errno == 0 else {
                let reason = Self.rpkPrepareErrorLabel(ack.errno)
                log(.error, "← 22/0 từ chối truyền tệp (errno=\(ack.errno): \(reason)).")
                finishRpkInstallState(statusMessage: "Lỗi truyền tệp: \(reason)", success: false)
                return
            }
            // Mode 0: OronBox (slice-6 = 4090B); Mode 1: OpenMemeBand (slice-4 = 4092B); Mode 2: AstroBox (empty pkg, v1, slice-6)
            let sliceLength = ack.chunkSize ?? rpkPrepareSliceLength ?? 244
            let overhead = (rpkAttemptMode == 1) ? 4 : 6
            let parts = XiaomiBLEProtocol.buildDataUploadParts(
                uploadType: 64,
                data: rpkData,
                resumePosition: ack.resumePosition,
                sliceLength: sliceLength,
                headerOverhead: overhead
            )
            rpkTotalParts = parts.count
            rpkAckedParts = 0
            rpkInstallProgress = 0.08
            rpkInstallStatusText = rpkAttemptMode == 0
                ? "Đang cài BandMaps lên Mi Band 10... 8%"
                : "Đang thử chế độ \(rpkAttemptMode + 1) cài BandMaps... 8%"
            let p0Hex = parts.first.map { $0.prefix(26).map { String(format: "%02x", $0) }.joined() } ?? ""
            let pLastHex = parts.last.map { $0.suffix(8).map { String(format: "%02x", $0) }.joined() } ?? ""
            log(.tx, "→ 22/0 OK [mode=\(rpkAttemptMode)] (ackSlice=\(ack.chunkSize ?? 0), dùng=\(sliceLength)B, ovh=\(overhead), resume=\(ack.resumePosition), \(parts.count) gói, \(rpkData.count)B, hdr=\(p0Hex), tail=\(pLastHex))...")
            for part in parts {
                sendBulkDataPart(part)
            }

        case (22, 1): // Band cancelled bulk upload
            if isInstallingRpk {
                log(.error, "← Mi Band 10 đã hủy phiên truyền tệp (22/1).")
                finishRpkInstallState(statusMessage: "Mi Band 10 đã hủy cài đặt (thử lại khi pin > 20%).", success: false)
            }

        case (20, 2): // INSTALLED result after RPK upload
            guard let res = XiaomiBLEProtocol.parseRpkInstallResult(from: body) else {
                let rawHex = body.map { String(format: "%02x", $0) }.joined(separator: " ")
                log(.warning, "← 20/2 không parse được (\(body.count)B): \(rawHex)")
                return
            }
            if res.code == 0 {
                log(.rx, "← 20/2: Mi Band 10 cài đặt \(res.packageName) THÀNH CÔNG! Đang khởi chạy...")
                rpkInstallStatusText = "Cài thành công! Đang tự bật BandMaps trên đồng hồ..."
                sendCommand(bleProtocol.buildGetInstalledAppsCommand(), encrypted: true, urgent: true)
            } else {
                let rawHex = body.map { String(format: "%02x", $0) }.joined(separator: " ")
                let msg = res.code == 2 ? "Đồng hồ từ chối chữ ký .rpk (mã 2)" : "Cài đặt thất bại (mã \(res.code), pkg=\(res.packageName))"
                log(.error, "← 20/2: \(msg) [raw: \(rawHex)]")
                if res.code == 1 && rpkAttemptMode < 2, let rpkData = rpkPendingData {
                    rpkAttemptMode += 1
                    rpkTotalParts = 0
                    rpkAckedParts = 0
                    rpkInstallProgress = 0.03
                    pendingPayloads.removeAll()
                    if rpkAttemptMode == 1 {
                        rpkInstallStatusText = "Đang tự thử chế độ 2 (OpenMemeBand slice-4)..."
                        log(.warning, "→ Tự động thử chế độ 2 (slice-4 / 4092B + versionCode=114514)...")
                        let retryPrep = bleProtocol.buildPrepareRpkInstallCommand(
                            packageName: config.velaPackageName,
                            versionCode: 114514,
                            size: rpkData.count
                        )
                        sendCommand(retryPrep, encrypted: true, urgent: true)
                    } else {
                        rpkInstallStatusText = "Đang tự thử chế độ 3 (chuẩn AstroBox 20/1)..."
                        log(.warning, "→ Tự động thử chế độ 3 (AstroBox: pkg=\"\", versionCode=1, slice-6)...")
                        let retryPrep = bleProtocol.buildPrepareRpkInstallCommand(
                            packageName: "",
                            versionCode: 1,
                            size: rpkData.count
                        )
                        sendCommand(retryPrep, encrypted: true, urgent: true)
                    }
                    return
                }
                finishRpkInstallState(statusMessage: msg, success: false)
            }

        case (20, 6): // Band QuickApp opened interconnect & asks phone app connection status!
            if let fp = bleProtocol.targetAppFingerprint {
                log(.rx, "← Mi Band 10 đã mở BandMaps! Đang gửi bản đồ thật ngay...")
                sendCommand(
                    bleProtocol.buildSyncPhoneAppStatusCommand(
                        packageName: config.velaPackageName,
                        fingerprint: fp,
                        connected: true
                    ),
                    encrypted: true
                )
                sendPayloadToVelaAppIfReady(latestPayload)
                onBandReadyForMap?()
            }

        case (20, 9): // SEND_WEAR_MESSAGE: QuickApp sent a sync / pan / center command
            if let raw = XiaomiBLEProtocol.parseWearMessageContent(from: body),
               let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
                if let ver = obj["v"] as? Int, ver >= 13, !watchSupportsLiveOverlay {
                    watchSupportsLiveOverlay = true
                    log(.rx, "← Mi Band 10 hỗ trợ bản đồ trượt mượt 3Hz (v\(ver))!")
                }
                if let req = obj["req"] as? String {
                    if req == "pan" {
                        let dx = (obj["dx"] as? Int) ?? 0
                        let dy = (obj["dy"] as? Int) ?? 0
                        log(.rx, "← Mi Band 10 kéo map (dx=\(dx), dy=\(dy)).")
                        onBandMapCommand?(.pan(dx: dx, dy: dy))
                        return
                    } else if req == "center" {
                        log(.rx, "← Mi Band 10 về giữa vị trí GPS.")
                        onBandMapCommand?(.center)
                        return
                    }
                }
            }
            log(.rx, "← Mi Band 10 yêu cầu làm mới bản đồ.")
            sendPayloadToVelaAppIfReady(latestPayload)
            onBandMapCommand?(.sync)
            onBandReadyForMap?()

        default:
            log(.rx, "← WearPacket \(type)/\(subtype) (status=\(status), \(body.count)B)")
        }
    }

    private static func rpkPrepareErrorLabel(_ code: Int) -> String {
        switch code {
        case 1: return "Đồng hồ đang bận"
        case 2: return "Đã cài sẵn"
        case 3: return "Hết bộ nhớ trên Mi Band 10"
        case 4: return "Pin Mi Band 10 quá yếu"
        case 5: return "Bản trên đồng hồ mới hơn"
        case 6: return "Firmware chưa hỗ trợ cài .rpk"
        case 7: return "Quá số lượng ứng dụng tối đa"
        case 9: return "Đồng hồ đang quá nóng"
        default: return "Lỗi mã \(code)"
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
        sendLocalANCSNotification(
            title: title,
            body: body,
            maneuver: maneuver,
            distanceMeters: distanceMeters,
            roadName: roadName,
            alert: alert,
            speedKmh: speedKmh,
            limitKmh: limitKmh,
            delaySeconds: nil
        )
    }

    private func sendLocalANCSNotification(
        title: String,
        body: String,
        maneuver: ManeuverType,
        distanceMeters: Int,
        roadName: String,
        alert: BandAlertLevel,
        speedKmh: Int,
        limitKmh: Int,
        delaySeconds: TimeInterval?
    ) {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .active

        // Attach crisp visual Turn Card PNG (upcoming turn arrow + mini-map + distance + speed limit sign)
        if let pngData = MiniMapRenderer.renderTurnNotificationPNG(
            maneuver: maneuver,
            distanceMeters: distanceMeters,
            roadName: roadName,
            alert: alert,
            speedKmh: speedKmh,
            limitKmh: limitKmh,
            liveMapBackground: liveMapSnapshotImage
        ) {
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("bandmaps_turn_\(UUID().uuidString).png")
            if (try? pngData.write(to: tmpURL)) != nil,
               let attachment = try? UNNotificationAttachment(
                   identifier: "turn-card",
                   url: tmpURL,
                   options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier]
               ) {
                content.attachments = [attachment]
            }
        }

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
                // Auto-reconnect to previously paired Mi Band 10 on app launch if AuthKey is configured
                if !self.userRequestedDisconnect,
                   self.connectedPeripheral == nil,
                   self.config.isAuthKeyValid,
                   self.config.syncMode != .ancsFallback,
                   let uuidStr = self.config.savedPeripheralUUID,
                   let uuid = UUID(uuidString: uuidStr),
                   let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
                    let item = DiscoveredBandPeripheral(
                        id: known.identifier,
                        name: known.name ?? self.config.savedPeripheralName ?? "Xiaomi Smart Band 10",
                        rssi: -50,
                        isAlreadyPairedWithSystem: true,
                        peripheral: known
                    )
                    self.upsertDiscovered(peripheral: known, rssi: -50, alreadyPaired: true)
                    self.log(.info, "Tự động kết nối lại \(item.name)...")
                    self.connect(to: item)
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
            self.resetTransportState()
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
                self.enqueueControlFrame(sessionFrame)
                self.log(.tx, "→ SessionConfig (0xA5A5, \(sessionFrame.count)B) qua 005F...")
                self.sessionConfigWatchdogTask?.cancel()
                self.sessionConfigWatchdogTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_500_000_000)
                    guard let self, !Task.isCancelled, !self.sessionOpened, self.connectedPeripheral != nil else { return }
                    self.log(.warning, "Chưa thấy phản hồi SessionConfig — gửi lại lần 2 (nhớ tắt hẳn Mi Fitness nếu đang chạy nền)...")
                    let retryFrame = self.bleProtocol.buildSessionConfigFrame()
                    self.enqueueControlFrame(retryFrame)
                }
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
