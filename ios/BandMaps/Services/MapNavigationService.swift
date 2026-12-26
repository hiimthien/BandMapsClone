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
    @Published var roundaboutExitNumber: Int?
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

    func selectRoute(at index: Int) {
        guard availableRoutes.indices.contains(index) else { return }
        selectedRouteIndex = index
        prepareStepState(from: availableRoutes[index])
    }

    func startNavigation() {
        guard let route = activeRoute else { return }
        isNavigating = true
        // First meaningful road segment is usually steps[1] (steps[0] is often empty departure point)
        currentStepIndex = firstActiveSegmentIndex(in: route.steps)
        prepareStepState(from: route)
    }

    func stopNavigation() {
        isNavigating = false
        isOffRoute = false
        currentStepIndex = 0
        roundaboutExitNumber = nil
        distanceToNextTurnMeters = 0
    }

    func clearSelection() {
        stopNavigation()
        selectedDestination = nil
        availableRoutes = []
        poiResults = []
        routeErrorMessage = nil
    }

    // MARK: - Live Progress Tracking (Exact Upcoming Turn + Roundabout Exit + 5/6-Way Geometry!)

    func updateProgress(userLocation: CLLocation, onRerouteNeeded: @escaping () -> Void) {
        guard isNavigating, let route = activeRoute else { return }
        let steps = route.steps
        guard !steps.isEmpty else { return }

        // In Apple MapKit MKRoute:
        // - `steps[idx]` is the road segment the rider is CURRENTLY riding on.
        // - `steps[idx + 1]` is the UPCOMING TURN/ROUNDABOUT, located at `stepStartCoordinate(steps[idx + 1])`!
        var idx = min(currentStepIndex, steps.count - 1)

        // Advance past completed segments (handles both tight turns & wide 50m Vietnam roundabouts!)
        let maxLookahead = min(idx + 2, steps.count - 1)
        if idx < maxLookahead {
            for candidate in (idx + 1)...maxLookahead {
                let turnCoord = stepStartCoordinate(steps[candidate])
                let distToTurnStart = userLocation.distance(from: CLLocation(latitude: turnCoord.latitude, longitude: turnCoord.longitude))
                let distToCandidateLine = minimumDistanceToPolyline(from: userLocation, polyline: steps[candidate].polyline)
                let distToCurrentLine = minimumDistanceToPolyline(from: userLocation, polyline: steps[idx].polyline)

                // Advance if we reached the turn point (<18m) OR clearly entered the next step's road segment
                if distToTurnStart < 18 || (distToCandidateLine < 20 && distToCandidateLine + 6 < distToCurrentLine) {
                    idx = candidate
                    currentStepIndex = idx
                }
            }
        }

        let currentSegment = steps[idx]
        let upcomingStep: MKRoute.Step? = (idx + 1 < steps.count) ? steps[idx + 1] : nil

        // Measure actual distance along currentSegment's remaining polyline to the upcoming turn (accurate on curves/roundabouts!)
        let distToTurn: Double
        if let nextStep = upcomingStep {
            let polyDist = remainingDistanceOnStep(currentSegment, from: userLocation)
            let directDist = userLocation.distance(from: CLLocation(
                latitude: stepStartCoordinate(nextStep).latitude,
                longitude: stepStartCoordinate(nextStep).longitude
            ))
            distToTurn = max(0, max(directDist, polyDist))
        } else {
            let endCoord = stepEndCoordinate(currentSegment)
            distToTurn = max(0, userLocation.distance(from: CLLocation(latitude: endCoord.latitude, longitude: endCoord.longitude)))
        }

        distanceToNextTurnMeters = distToTurn

        if let nextStep = upcomingStep {
            let rawInst = nextStep.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            nextInstruction = rawInst.isEmpty ? "Tiếp tục theo tuyến đường" : rawInst
            nextRoadName = Self.extractRoadName(from: nextInstruction)

            var inferred = ManeuverType.infer(from: nextInstruction)
            roundaboutExitNumber = (inferred == .roundabout) ? ManeuverType.extractRoundaboutExit(from: nextInstruction) : nil

            // Geometric turn-angle refinement for Ngã 5 / Ngã 6 multi-branch junctions:
            // If Apple Maps text only says "Tiếp tục vào..." or ambiguous left/right, verify exact angle from polyline vectors!
            if inferred != .roundabout && inferred != .arrive && inferred != .uTurn,
               let turnAngle = computeJunctionTurnAngle(incoming: currentSegment.polyline, outgoing: nextStep.polyline) {
                let geom = ManeuverType.infer(fromTurnAngleDegrees: turnAngle)
                if inferred == .straight && geom != .straight {
                    inferred = geom
                } else if (inferred == .turnRight || inferred == .turnLeft) && (geom == .slightRight || geom == .sharpRight || geom == .slightLeft || geom == .sharpLeft) {
                    // Preserve exact sharpness at 5-way / 6-way forks (Chếch phải vs Ngoặt gắt phải)
                    if (inferred == .turnRight && turnAngle > 0) || (inferred == .turnLeft && turnAngle < 0) {
                        inferred = geom
                    }
                }
            }
            currentManeuver = inferred

            if idx + 2 < steps.count {
                let afterManeuver = ManeuverType.infer(from: steps[idx + 2].instructions)
                nextAfterManeuver = afterManeuver == .straight ? nil : afterManeuver
            } else {
                nextAfterManeuver = nil
            }
        } else {
            // Final segment approaching destination!
            roundaboutExitNumber = nil
            nextAfterManeuver = nil
            nextInstruction = distToTurn < 40 ? "Bạn sắp đến nơi" : (currentSegment.instructions.isEmpty ? "Đi thẳng đến đích" : currentSegment.instructions)
            nextRoadName = selectedDestination?.name ?? Self.extractRoadName(from: nextInstruction)
            currentManeuver = distToTurn < 120 ? .arrive : .straight
        }

        // Compute total remaining distance from current position to destination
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
        guard let route = activeRoute else { return nil }
        if route.steps.indices.contains(currentStepIndex + 1) {
            return stepStartCoordinate(route.steps[currentStepIndex + 1])
        }
        if route.steps.indices.contains(currentStepIndex) {
            return stepEndCoordinate(route.steps[currentStepIndex])
        }
        return nil
    }

    // MARK: - Helpers

    private func firstActiveSegmentIndex(in steps: [MKRoute.Step]) -> Int {
        guard steps.count > 1 else { return 0 }
        // Skip zero-length initial departure stub if present
        if steps[0].distance < 5 && steps[0].polyline.pointCount <= 2 {
            return 1
        }
        return 0
    }

    private func prepareStepState(from route: MKRoute) {
        let startIdx = firstActiveSegmentIndex(in: route.steps)
        let upcomingStep = route.steps.indices.contains(startIdx + 1)
            ? route.steps[startIdx + 1]
            : route.steps.last
        let currentSegment = route.steps.indices.contains(startIdx) ? route.steps[startIdx] : route.steps.first

        let inst = upcomingStep?.instructions.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        nextInstruction = inst.isEmpty ? "Đi theo tuyến đường" : inst
        nextRoadName = Self.extractRoadName(from: nextInstruction)
        currentManeuver = ManeuverType.infer(from: nextInstruction)
        roundaboutExitNumber = (currentManeuver == .roundabout)
            ? ManeuverType.extractRoundaboutExit(from: nextInstruction)
            : nil
        distanceToNextTurnMeters = currentSegment?.distance ?? route.distance
        remainingDistanceMeters = route.distance
        remainingTimeSeconds = route.expectedTravelTime
    }

    private func stepStartCoordinate(_ step: MKRoute.Step) -> CLLocationCoordinate2D {
        let count = step.polyline.pointCount
        guard count > 0 else { return CLLocationCoordinate2D() }
        return step.polyline.points()[0].coordinate
    }

    private func stepEndCoordinate(_ step: MKRoute.Step) -> CLLocationCoordinate2D {
        let count = step.polyline.pointCount
        guard count > 0 else { return CLLocationCoordinate2D() }
        return step.polyline.points()[count - 1].coordinate
    }

    /// Computes exact remaining distance along `step.polyline` from `userLocation` to the step's end
    /// (accurate on both sparse 2-vertex straight highways and dense curved roundabouts!)
    private func remainingDistanceOnStep(_ step: MKRoute.Step, from userLocation: CLLocation) -> Double {
        let count = step.polyline.pointCount
        guard count >= 2 else { return 0 }
        let pts = step.polyline.points()
        var closestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for i in 0..<count {
            let c = pts[i].coordinate
            let d = userLocation.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < bestDist {
                bestDist = d
                closestIdx = i
            }
        }
        var total = 0.0
        var startSumIdx = closestIdx
        if closestIdx + 1 < count {
            let currLoc = CLLocation(latitude: pts[closestIdx].coordinate.latitude, longitude: pts[closestIdx].coordinate.longitude)
            let nextLoc = CLLocation(latitude: pts[closestIdx + 1].coordinate.latitude, longitude: pts[closestIdx + 1].coordinate.longitude)
            let segLen = currLoc.distance(from: nextLoc)
            let distUserToNext = userLocation.distance(from: nextLoc)
            // If rider has already passed `closestIdx` heading toward `closestIdx + 1`, measure directly from user to `nextLoc`
            if distUserToNext < segLen {
                total += distUserToNext
                startSumIdx = closestIdx + 1
            } else {
                total += bestDist
            }
        } else {
            return bestDist
        }
        for i in startSumIdx..<(count - 1) {
            let a = pts[i].coordinate
            let b = pts[i + 1].coordinate
            total += CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        return total
    }

    /// Computes signed turn angle (-180...180, + right, - left) between incoming polyline end and outgoing polyline start
    private func computeJunctionTurnAngle(incoming: MKPolyline, outgoing: MKPolyline) -> Double? {
        guard incoming.pointCount >= 2, outgoing.pointCount >= 2 else { return nil }
        let inPts = incoming.points()
        let outPts = outgoing.points()

        // Find a point ~15m back along incoming segment for stable bearing
        let junctionIn = inPts[incoming.pointCount - 1].coordinate
        let jLoc = CLLocation(latitude: junctionIn.latitude, longitude: junctionIn.longitude)
        var backCoord = inPts[incoming.pointCount - 2].coordinate
        for i in stride(from: incoming.pointCount - 2, through: 0, by: -1) {
            let c = inPts[i].coordinate
            backCoord = c
            if jLoc.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)) >= 14 {
                break
            }
        }

        // Find a point ~18m forward along outgoing segment for stable bearing
        let junctionOut = outPts[0].coordinate
        let jOutLoc = CLLocation(latitude: junctionOut.latitude, longitude: junctionOut.longitude)
        var fwdCoord = outPts[1].coordinate
        for i in 1..<outgoing.pointCount {
            let c = outPts[i].coordinate
            fwdCoord = c
            if jOutLoc.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)) >= 16 {
                break
            }
        }

        let inBearing = LocationManager.bearing(from: backCoord, to: junctionIn)
        let outBearing = LocationManager.bearing(from: junctionOut, to: fwdCoord)
        var delta = (outBearing - inBearing).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return delta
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
        let markers = [" vào ", " ra ", " onto ", " trên ", " on ", " theo ", " toward ", " về hướng "]
        for marker in markers {
            if let range = instruction.range(of: marker, options: [.caseInsensitive, .backwards]) {
                let tail = instruction[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty && !tail.lowercased().hasPrefix("thứ ") {
                    return String(tail.prefix(28))
                }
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
