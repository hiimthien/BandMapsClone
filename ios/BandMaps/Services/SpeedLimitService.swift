import Foundation
import CoreLocation

@MainActor
final class SpeedLimitService: ObservableObject {
    @Published var currentSpeedLimit: SpeedLimitInfo?
    @Published var manualOverrideLimitKmh: Int? = nil

    private var lastFetchCoordinate: CLLocationCoordinate2D?
    private var lastFetchDate: Date = .distantPast
    private var activeTask: Task<Void, Never>?

    /// Query OpenStreetMap Overpass API for road `maxspeed` tag with intelligent caching & VN fallback
    func updateIfNeeded(coordinate: CLLocationCoordinate2D, transportMode: TransportMode, roadNameHint: String?) {
        if let manual = manualOverrideLimitKmh {
            currentSpeedLimit = SpeedLimitInfo(
                limitKmh: manual,
                roadName: roadNameHint,
                source: .manual,
                updatedAt: Date()
            )
            return
        }

        if transportMode == .walking {
            currentSpeedLimit = nil
            return
        }

        // Throttle network requests: only refresh if moved > 180m or > 20s elapsed
        let elapsed = Date().timeIntervalSince(lastFetchDate)
        if let last = lastFetchCoordinate {
            let moved = CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            if moved < 180 && elapsed < 20 {
                return
            }
        }

        lastFetchCoordinate = coordinate
        lastFetchDate = Date()

        // Provide immediate Vietnam heuristic fallback before network completes
        if currentSpeedLimit == nil {
            currentSpeedLimit = SpeedLimitInfo(
                limitKmh: Self.vietnamHeuristicLimit(roadName: roadNameHint, mode: transportMode),
                roadName: roadNameHint,
                source: .heuristic,
                updatedAt: Date()
            )
        }

        activeTask?.cancel()
        activeTask = Task {
            if let osmLimit = await fetchOverpassMaxSpeed(coordinate: coordinate) {
                if !Task.isCancelled {
                    self.currentSpeedLimit = SpeedLimitInfo(
                        limitKmh: osmLimit.limit,
                        roadName: osmLimit.roadName ?? roadNameHint,
                        source: .osm,
                        updatedAt: Date()
                    )
                }
            } else if !Task.isCancelled {
                self.currentSpeedLimit = SpeedLimitInfo(
                    limitKmh: Self.vietnamHeuristicLimit(roadName: roadNameHint, mode: transportMode),
                    roadName: roadNameHint,
                    source: .heuristic,
                    updatedAt: Date()
                )
            }
        }
    }

    private func fetchOverpassMaxSpeed(coordinate: CLLocationCoordinate2D) async -> (limit: Int, roadName: String?)? {
        let query = """
        [out:json][timeout:4];
        way(around:35,\(coordinate.latitude),\(coordinate.longitude))["highway"]["maxspeed"];
        out tags 1;
        """

        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://overpass-api.de/api/interpreter?data=\(encoded)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 4.5
        request.setValue("BandMaps-iOS/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
            guard let first = decoded.elements.first,
                  let rawSpeed = first.tags?["maxspeed"] else {
                return nil
            }
            let digits = rawSpeed.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            guard let value = Int(digits), value >= 15, value <= 130 else {
                return nil
            }
            return (value, first.tags?["name"])
        } catch {
            return nil
        }
    }

    /// Vietnam road speed limit heuristic based on Thông tư 31/2019/TT-BGTVT
    static func vietnamHeuristicLimit(roadName: String?, mode: TransportMode) -> Int {
        guard let name = roadName?.lowercased() else {
            return mode.defaultUrbanSpeedLimitKmh
        }
        if name.contains("cao tốc") || name.contains("expressway") || name.contains("ct.") {
            return mode == .car ? 100 : 60
        }
        if name.contains("quốc lộ") || name.contains("ql") || name.contains("đại lộ") || name.contains("vành đai") {
            return mode == .car ? 80 : 60
        }
        if name.contains("hẻm") || name.contains("ngõ") || name.contains("ngách") {
            return 30
        }
        return mode.defaultUrbanSpeedLimitKmh
    }
}

private struct OverpassResponse: Decodable {
    let elements: [OverpassElement]
}

private struct OverpassElement: Decodable {
    let tags: [String: String]?
}
