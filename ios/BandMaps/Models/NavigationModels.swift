import Foundation
import CoreLocation
import MapKit

// MARK: - Maneuver Types

enum ManeuverType: String, Codable, CaseIterable {
    case straight
    case slightLeft
    case turnLeft
    case sharpLeft
    case slightRight
    case turnRight
    case sharpRight
    case uTurn
    case roundabout
    case merge
    case arrive

    var sfSymbolName: String {
        switch self {
        case .straight: return "arrow.up"
        case .slightLeft: return "arrow.up.left"
        case .turnLeft: return "arrow.turn.up.left"
        case .sharpLeft: return "arrow.turn.down.left"
        case .slightRight: return "arrow.up.right"
        case .turnRight: return "arrow.turn.up.right"
        case .sharpRight: return "arrow.turn.down.right"
        case .uTurn: return "arrow.uturn.down"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .merge: return "arrow.merge"
        case .arrive: return "flag.checkered"
        }
    }

    var shortVietnameseLabel: String {
        switch self {
        case .straight: return "Đi thẳng"
        case .slightLeft: return "Chếch trái"
        case .turnLeft: return "Rẽ trái"
        case .sharpLeft: return "Ngoặt trái"
        case .slightRight: return "Chếch phải"
        case .turnRight: return "Rẽ phải"
        case .sharpRight: return "Ngoặt phải"
        case .uTurn: return "Quay đầu"
        case .roundabout: return "Vào vòng xuyến"
        case .merge: return "Nhập làn"
        case .arrive: return "Đã đến nơi"
        }
    }

    var bandCode: String {
        switch self {
        case .straight: return "S"
        case .slightLeft: return "SL"
        case .turnLeft: return "L"
        case .sharpLeft: return "HL"
        case .slightRight: return "SR"
        case .turnRight: return "R"
        case .sharpRight: return "HR"
        case .uTurn: return "U"
        case .roundabout: return "RB"
        case .merge: return "M"
        case .arrive: return "F"
        }
    }

    static func infer(from instruction: String) -> ManeuverType {
        let lower = instruction.lowercased()
        if lower.contains("đến") || lower.contains("arrive") || lower.contains("destination") {
            return .arrive
        }
        if lower.contains("quay đầu") || lower.contains("u-turn") || lower.contains("u turn") {
            return .uTurn
        }
        if lower.contains("vòng xuyến") || lower.contains("bùng binh") || lower.contains("roundabout") {
            return .roundabout
        }
        if lower.contains("nhập làn") || lower.contains("merge") {
            return .merge
        }
        if lower.contains("ngoặt trái") || lower.contains("sharp left") {
            return .sharpLeft
        }
        if lower.contains("chếch trái") || lower.contains("slight left") || lower.contains("keep left") {
            return .slightLeft
        }
        if lower.contains("trái") || lower.contains("left") {
            return .turnLeft
        }
        if lower.contains("ngoặt phải") || lower.contains("sharp right") {
            return .sharpRight
        }
        if lower.contains("chếch phải") || lower.contains("slight right") || lower.contains("keep right") {
            return .slightRight
        }
        if lower.contains("phải") || lower.contains("right") {
            return .turnRight
        }
        return .straight
    }
}

// MARK: - Transport Mode

enum TransportMode: String, CaseIterable, Identifiable, Codable {
    case motorbike = "Xe máy"
    case car = "Ô tô"
    case walking = "Đi bộ"

    var id: String { rawValue }

    var sfSymbolName: String {
        switch self {
        case .motorbike: return "scooter"
        case .car: return "car.fill"
        case .walking: return "figure.walk"
        }
    }

    var mkTransportType: MKDirectionsTransportType {
        switch self {
        case .motorbike, .car: return .automobile
        case .walking: return .walking
        }
    }

    var defaultUrbanSpeedLimitKmh: Int {
        switch self {
        case .motorbike: return 50
        case .car: return 60
        case .walking: return 0
        }
    }
}

// MARK: - Search & Places

struct MapPlace: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: MapPlace, rhs: MapPlace) -> Bool {
        lhs.id == rhs.id
    }
}

struct QuickPOICategory: Identifiable {
    let id = UUID()
    let title: String
    let query: String
    let icon: String
    let accentHex: String

    static let vietnamDefaults: [QuickPOICategory] = [
        QuickPOICategory(title: "Trạm xăng", query: "Trạm xăng", icon: "fuelpump.fill", accentHex: "#F59E0B"),
        QuickPOICategory(title: "Quán ăn", query: "Quán ăn", icon: "fork.knife", accentHex: "#EF4444"),
        QuickPOICategory(title: "Cà phê", query: "Quán cà phê", icon: "cup.and.saucer.fill", accentHex: "#A855F7"),
        QuickPOICategory(title: "Bãi giữ xe", query: "Bãi đỗ xe", icon: "parkingsign.circle.fill", accentHex: "#3B82F6"),
        QuickPOICategory(title: "Bệnh viện", query: "Bệnh viện", icon: "cross.case.fill", accentHex: "#10B981"),
        QuickPOICategory(title: "ATM", query: "ATM", icon: "banknote.fill", accentHex: "#06B6D4")
    ]
}

// MARK: - Speed Limit

struct SpeedLimitInfo: Equatable {
    let limitKmh: Int
    let roadName: String?
    let source: Source
    let updatedAt: Date

    enum Source: String {
        case osm = "OSM"
        case heuristic = "Ước tính VN"
        case manual = "Thủ công"
    }
}

// MARK: - Band Mini-Map Point & Payload (212x520 Mi Band 10)

struct BandPoint: Codable, Equatable {
    /// Normalized to Mi Band 10 mini-map canvas (width: 0...212, height: 0...230)
    let x: Int
    let y: Int
}

enum BandAlertLevel: Int, Codable {
    case normal = 0
    case approachingTurn = 1   // Amber highlight + double tap haptic
    case imminentTurn = 2      // Green/Cyan highlight + strong haptic
    case overspeed = 3         // Red flash + urgent haptic
}

/// Compact JSON payload transmitted over BLE to Xiaomi Vela QuickApp (`com.bandmaps.vela`)
struct BandNavigationPayload: Codable, Equatable {
    /// Packet version
    let v: Int
    /// Sequence number
    let seq: Int
    /// Navigation active flag (1 = active, 0 = idle)
    let act: Int
    /// Maneuver code ("L", "R", "S", "U", "RB", "F"...)
    let dir: String
    /// Distance to next turn in meters
    let dist: Int
    /// Total remaining distance in meters
    let rem: Int
    /// Estimated remaining minutes
    let eta: Int
    /// Primary street / maneuver title (truncated for 212px pill width)
    let road: String
    /// Current GPS speed in km/h
    let spd: Int
    /// Speed limit in km/h (0 if unknown / walking)
    let lim: Int
    /// Alert level (0 normal, 1 approach, 2 imminent, 3 overspeed)
    let alrt: Int
    /// Trigger haptic pulse on band (0 none, 1 short, 2 double, 3 warning)
    let vib: Int
    /// Heading-up vector route polyline points inside [0..212, 0..230] canvas
    let pts: [[Int]]
    /// Secondary road/turn-point marker inside canvas [x, y] if visible
    let turnPt: [Int]?
    /// Subsequent ("then...") maneuver code if another turn follows soon
    let ndir: String?
    /// Route completion progress (0...100)
    let prg: Int
    /// High-contrast outdoor sunlight mode (0 = dark AMOLED, 1 = sunlight high-contrast)
    let sun: Int

    static let idle = BandNavigationPayload(
        v: 1,
        seq: 0,
        act: 0,
        dir: "S",
        dist: 0,
        rem: 0,
        eta: 0,
        road: "Sẵn sàng dẫn đường",
        spd: 0,
        lim: 50,
        alrt: 0,
        vib: 0,
        pts: [],
        turnPt: nil,
        ndir: nil,
        prg: 0,
        sun: 0
    )
}
