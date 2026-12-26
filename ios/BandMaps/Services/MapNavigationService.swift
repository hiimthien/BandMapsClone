import Foundation
import MapKit
import CoreLocation

@MainActor
final class MapNavigationService: NSObject, ObservableObject {
    // MARK: - Search State
    @Published var searchQuery: String = "" {
        didSet {
            completer.queryFragment = searchQuery
        }
    }
    @Published var searchCompletions: [MKLocalSearchCompletion] = []
    @Published var poiResults: [MapPlace] = []
    @Published var isSearching: Bool = false

    // MARK: - Route Planning State
    @Published var selectedDestination: MapPlace?
    @Published var transportMode: TransportMode = .motorbike
    @Published var availableRoutes: [MKRoute] = []
    @Published var selectedRouteIndex: Int = 0
    @Published var isCalculatingRoute: Bool = false
    @Published var routeErrorMessage: String?

    // MARK: - Active Turn-by-Turn State
    @Published var isNavigating: Bool = false
    @Published var currentStepIndex: Int = 0
    @Published var currentManeuver: ManeuverType = .straight
    @Published var nextAfterManeuver: ManeuverType?
    @Published var nextInstruction: String = ""
    @Published var nextRoadName: String = ""
    @Published var distanceToNextTurnMeters: Double = 0
    @Published var remainingDistanceMeters: Double = 0
    @Published var remainingTimeSeconds: TimeInterval = 0
    @Published var routeProgressPercent: Int = 0
    @Published var isOffRoute: Bool = false

    var activeRoute: MKRoute? {
        guard availableRoutes.indices.contains(selectedRouteIndex) else { return nil }
        return availableRoutes[selectedRouteIndex]
    }

    var activeRouteCoordinates: [CLLocationCoordinate2D] {
        guard let polyline = activeRoute?.polyline else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        return coords
    }

    private let completer = MKLocalSearchCompleter()
    private var lastRerouteDate: Date = .distantPast

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func updateSearchRegion(center: CLLocationCoordinate2D) {
        completer.region = MKCoordinateRegion(
            center: center,
            latitudinalMeters: 25_000,
            longitudinalMeters: 25_000
        )
    }

    // MARK: - Resolve Search Completion / Quick POI

    func resolveCompletion(_ completion: MKLocalSearchCompletion) async -> MapPlace? {
        let request = MKLocalSearch.Request(completion: completion)
        isSearching = true
        defer { isSearching = false }
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else { return nil }
            let place = MapPlace(
                name: item.name ?? completion.title,
                subtitle: item.placemark.title ?? completion.subtitle,
                coordinate: item.placemark.coordinate
            )
            selectedDestination = place
            return place
        } catch {
            routeErrorMessage = "Không tìm thấy địa điểm: \(error.localizedDescription)"
            return nil
        }
    }

    func searchQuickPOI(query: String, near center: CLLocationCoordinate2D) async {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(
            center: center,
            latitudinalMeters: 5_000,
            longitudinalMeters: 5_000
        )
        isSearching = true
        defer { isSearching = false }
        do {
            let response = try await MKLocalSearch(request: request).start()
            poiResults = response.mapItems.prefix(12).map { item in
                MapPlace(
                    name: item.name ?? query,
                    subtitle: item.placemark.title ?? "",
                    coordinate: item.placemark.coordinate
                )
            }
        } catch {
            poiResults = []
        }
    }

    func resolveTextQuery(_ query: String, near center: CLLocationCoordinate2D) async -> MapPlace? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(
            center: center,
            latitudinalMeters: 30_000,
            longitudinalMeters: 30_000
        )
        isSearching = true
        defer { isSearching = false }
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else { return nil }
            let place = MapPlace(
                name: item.name ?? query,
                subtitle: item.placemark.title ?? "",
                coordinate: item.placemark.coordinate
            )
            selectedDestination = place
            return place
        } catch {
            routeErrorMessage = "Không tìm thấy địa điểm '\(query)'."
            return nil
        }
    }

    /// Resolves any arbitrary tap on the map: first checks nearby Apple Maps POIs (within 40m),
    /// then falls back to reverse-geocoding the exact Vietnamese street address.
    func resolveCoordinate(_ coordinate: CLLocationCoordinate2D) async -> MapPlace {
        // 1. Try matching an Apple Maps POI right where the user tapped
        let poiRequest = MKLocalPointsOfInterestRequest(center: coordinate, radius: 40)
        if let response = try? await MKLocalSearch(request: poiRequest).start() {
            let tappedLoc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let nearest = response.mapItems.min { a, b in
                let da = tappedLoc.distance(from: CLLocation(latitude: a.placemark.coordinate.latitude, longitude: a.placemark.coordinate.longitude))
                let db = tappedLoc.distance(from: CLLocation(latitude: b.placemark.coordinate.latitude, longitude: b.placemark.coordinate.longitude))
                return da < db
            }
            if let item = nearest, let name = item.name, !name.isEmpty {
                let place = MapPlace(
                    name: name,
                    subtitle: item.placemark.title ?? "",
                    coordinate: item.placemark.coordinate
                )
                selectedDestination = place
                return place
            }
        }

        // 2. Fallback: reverse-geocode exact street address via CLGeocoder
        let geocoder = CLGeocoder()
        let loc = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if let placemark = try? await geocoder.reverseGeocodeLocation(loc).first {
            let title = [placemark.subThoroughfare, placemark.thoroughfare]
                .compactMap { $0 }
                .joined(separator: " ")
            let fallbackName = title.isEmpty ? (placemark.name ?? "Điểm đã ghim") : title
            let subtitle = [placemark.subLocality, placemark.locality, placemark.administrativeArea]
                .compactMap { $0 }
                .joined(separator: ", ")
            let place = MapPlace(name: fallbackName, subtitle: subtitle, coordinate: coordinate)
            selectedDestination = place
            return place
        }

        let fallback = MapPlace(
            name: String(format: "Điểm ghim (%.5f, %.5f)", coordinate.latitude, coordinate.longitude),
            subtitle: "Vị trí chọn trên bản đồ",
            coordinate: coordinate
        )
        selectedDestination = fallback
        return fallback
    }

    // MARK: - Route Calculation via Apple MapKit

    func calculateRoutes(from origin: CLLocationCoordinate2D, to destination: MapPlace) async {
        selectedDestination = destination
        isCalculatingRoute = true
        routeErrorMessage = nil
        defer { isCalculatingRoute = false }

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination.coordinate))
        request.transportType = transportMode.mkTransportType
        request.requestsAlternateRoutes = true

        do {
            let response = try await MKDirections(request: request).calculate()
            guard !response.routes.isEmpty else {
                routeErrorMessage = "Không tìm được tuyến đường phù hợp."
                return
            }
            availableRoutes = response.routes
            selectedRouteIndex = 0
            prepareStepState(from: response.routes[0])
        } catch {
            routeErrorMessage = "Lỗi tìm đường Apple Maps: \(error.localizedDescription)"
        }
    }

    func startNavigation() {
        guard let route = activeRoute else { return }
        isNavigating = true
        currentStepIndex = route.steps.count > 1 ? 1 : 0
        prepareStepState(from: route)
    }

    func stopNavigation() {
        isNavigating = false
        isOffRoute = false
        currentStepIndex = 0
        distanceToNextTurnMeters = 0
    }

    func clearSelection() {
        stopNavigation()
        selectedDestination = nil
        availableRoutes = []
        poiResults = []
        routeErrorMessage = nil
    }

    // MARK: - Live Progress Tracking

    func updateProgress(userLocation: CLLocation, onRerouteNeeded: @escaping () -> Void) {
        guard isNavigating, let route = activeRoute else { return }
        let steps = route.steps
        guard !steps.isEmpty else { return }

        // Advance step when user gets within 22m of step endpoint or passes closer to next step
        var idx = min(currentStepIndex, steps.count - 1)

        if idx < steps.count {
            let stepEnd = stepEndCoordinate(steps[idx])
            let distToStepEnd = userLocation.distance(from: CLLocation(latitude: stepEnd.latitude, longitude: stepEnd.longitude))

            if distToStepEnd < 24 && idx + 1 < steps.count {
                idx += 1
                currentStepIndex = idx
            }
        }

        let currentStep = steps[idx]
        let stepTarget = stepEndCoordinate(currentStep)
        let distToTurn = userLocation.distance(from: CLLocation(latitude: stepTarget.latitude, longitude: stepTarget.longitude))

        distanceToNextTurnMeters = max(0, distToTurn)
        nextInstruction = currentStep.instructions.isEmpty ? "Tiếp tục đi thẳng" : currentStep.instructions
        nextRoadName = Self.extractRoadName(from: nextInstruction)
        currentManeuver = (idx == steps.count - 1 && distToTurn < 35)
            ? .arrive
            : ManeuverType.infer(from: nextInstruction)

        if idx + 1 < steps.count {
            let followingStep = steps[idx + 1]
            let followingManeuver = ManeuverType.infer(from: followingStep.instructions)
            nextAfterManeuver = followingManeuver == .straight ? nil : followingManeuver
        } else {
            nextAfterManeuver = nil
        }

        // Compute remaining distance from current step onwards
        var remaining = distToTurn
        if idx + 1 < steps.count {
            for futureIndex in (idx + 1)..<steps.count {
                remaining += steps[futureIndex].distance
            }
        }
        remainingDistanceMeters = max(0, remaining)
        if route.distance > 1 {
            let ratio = 1.0 - (remainingDistanceMeters / route.distance)
            routeProgressPercent = max(0, min(100, Int((ratio * 100.0).rounded())))
        } else {
            routeProgressPercent = 0
        }
        let avgSpeedMps = max(4.0, route.distance / max(1.0, route.expectedTravelTime))
        remainingTimeSeconds = remaining / avgSpeedMps

        // Off-route detection (> 55m away from closest polyline vertex)
        let closestDist = minimumDistanceToPolyline(from: userLocation, polyline: route.polyline)
        if closestDist > 55 {
            isOffRoute = true
            if Date().timeIntervalSince(lastRerouteDate) > 12 {
                lastRerouteDate = Date()
                onRerouteNeeded()
            }
        } else {
            isOffRoute = false
        }
    }

    func nextTurnCoordinate() -> CLLocationCoordinate2D? {
        guard let route = activeRoute, route.steps.indices.contains(currentStepIndex) else { return nil }
        return stepEndCoordinate(route.steps[currentStepIndex])
    }

    // MARK: - Helpers

    private func prepareStepState(from route: MKRoute) {
        let initialStep = route.steps.count > 1 ? route.steps[1] : route.steps.first
        nextInstruction = initialStep?.instructions.isEmpty == false
            ? initialStep!.instructions
            : "Đi theo tuyến đường"
        nextRoadName = Self.extractRoadName(from: nextInstruction)
        currentManeuver = ManeuverType.infer(from: nextInstruction)
        distanceToNextTurnMeters = initialStep?.distance ?? route.distance
        remainingDistanceMeters = route.distance
        remainingTimeSeconds = route.expectedTravelTime
    }

    private func stepEndCoordinate(_ step: MKRoute.Step) -> CLLocationCoordinate2D {
        let count = step.polyline.pointCount
        guard count > 0 else { return CLLocationCoordinate2D() }
        return step.polyline.points()[count - 1].coordinate
    }

    private func minimumDistanceToPolyline(from location: CLLocation, polyline: MKPolyline) -> Double {
        let count = polyline.pointCount
        guard count > 0 else { return 0 }
        let points = polyline.points()
        var best = Double.greatestFiniteMagnitude
        // Sample every 2nd vertex for O(N) fast evaluation on iPhone
        let step = count > 200 ? 2 : 1
        var i = 0
        while i < count {
            let coord = points[i].coordinate
            let d = location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
            if d < best { best = d }
            i += step
        }
        return best
    }

    static func extractRoadName(from instruction: String) -> String {
        let markers = [" vào ", " onto ", " trên ", " on ", " theo ", " toward "]
        for marker in markers {
            if let range = instruction.range(of: marker, options: .caseInsensitive) {
                let tail = instruction[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { return String(tail.prefix(28)) }
            }
        }
        return String(instruction.prefix(28))
    }

    static func formatDistance(_ meters: Double) -> String {
        if meters < 1000 {
            let rounded = Int((meters / 10).rounded() * 10)
            return "\(max(0, rounded)) m"
        } else {
            return String(format: "%.1f km", meters / 1000.0)
        }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = max(1, Int((seconds / 60).rounded()))
        if mins < 60 {
            return "\(mins) phút"
        }
        let hrs = mins / 60
        let remMins = mins % 60
        return "\(hrs)g \(remMins)p"
    }
}

extension MapNavigationService: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = completer.results
        Task { @MainActor in
            self.searchCompletions = results
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in
            self.searchCompletions = []
        }
    }
}
