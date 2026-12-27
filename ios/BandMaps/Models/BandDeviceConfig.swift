import Foundation

enum BandModel: String, CaseIterable, Identifiable, Codable {
    case miBand10 = "Xiaomi Smart Band 10"
    case miBand9 = "Xiaomi Smart Band 9"

    var id: String { rawValue }

    var screenWidthPx: Int {
        switch self {
        case .miBand10: return 212
        case .miBand9: return 192
        }
    }

    var screenHeightPx: Int {
        switch self {
        case .miBand10: return 520
        case .miBand9: return 490
        }
    }

    var miniMapHeightPx: Int {
        switch self {
        case .miBand10: return 230
        case .miBand9: return 210
        }
    }
}

enum BandSyncMode: String, CaseIterable, Identifiable, Codable {
    case directBLEVela = "BLE trực tiếp + Vela (.rpk)"
    case ancsFallback = "Thông báo ANCS (qua Mi Fitness)"
    case hybrid = "Kết hợp (BLE + ANCS dự phòng)"

    var id: String { rawValue }

    var description: String {
        switch self {
        case .directBLEVela:
            return "Gửi trực tiếp bản đồ thu nhỏ, mũi tên và biển báo tốc độ sang mini-app Vela trên Mi Band 10 qua AuthKey."
        case .ancsFallback:
            return "Đẩy thông báo chỉ đường từng chặng qua iOS Notification -> Mi Fitness -> Mi Band 10 (không cần AuthKey)."
        case .hybrid:
            return "Ưu tiên truyền bản đồ trực tiếp qua BLE; nếu mất kết nối BLE sẽ tự động đẩy chỉ dẫn qua ANCS."
        }
    }
}

struct BandDeviceConfig: Codable, Equatable {
    var bandModel: BandModel = .miBand10
    var syncMode: BandSyncMode = .hybrid
    /// 32-character hex AuthKey (16 bytes) extracted from Mi Fitness / Xiaomi Account
    var authKeyHex: String = ""
    /// Additional candidate AuthKeys extracted from Mi Fitness caches (auto-tried against watch HMAC)
    var candidateAuthKeys: [String]? = nil
    /// Device / Phone ID bound during Mi Fitness pairing (required for Band 9/10 Xiaomi Protobuf)
    var phoneId: String = ""
    /// Optional saved peripheral UUID on iOS CoreBluetooth
    var savedPeripheralUUID: String?
    var savedPeripheralName: String?
    /// Vela QuickApp package name installed on Mi Band 10
    var velaPackageName: String = "com.bandmaps.vela"
    /// Overspeed tolerance in km/h before flashing red & vibrating
    var overspeedMarginKmh: Int = 5
    /// Distance threshold (meters) to alert approaching turn
    var turnAlertDistanceMeters: Int = 120
    /// Enable haptic vibration cues on band
    var vibrationEnabled: Bool = true
    /// Enable voice/haptic alert on iPhone as well
    var phoneHapticsEnabled: Bool = true
    /// Enable Vietnamese AVSpeechSynthesizer voice turn-by-turn guidance
    var voiceGuidanceEnabled: Bool = true
    /// High-contrast outdoor sunlight palette on Mi Band 10 screen
    var sunlightHighContrast: Bool = false
    /// Mini-map look-ahead radius in meters (150 = city alleys, 260 = balanced, 420 = highway)
    var miniMapZoomMeters: Int = 260
    /// Optional Goong.io Vietnam API key (free tier) for ultra-accurate VN alley/house search
    var goongApiKey: String? = nil
    /// Optional Google Places API key for direct Google Maps search inside BandMaps
    var googlePlacesApiKey: String? = nil

    var normalizedAuthKeyHex: String {
        authKeyHex
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    var authKeyData: Data? {
        let hex = normalizedAuthKeyHex
        guard hex.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    var isAuthKeyValid: Bool {
        authKeyData != nil
    }
}

struct BLELogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let level: Level
    let message: String

    enum Level: String {
        case info = "INFO"
        case tx = "TX"
        case rx = "RX"
        case warning = "WARN"
        case error = "ERR"
    }
}
