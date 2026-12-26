import Foundation
import CoreLocation
import Combine

@MainActor
final class LocationManager: NSObject, ObservableObject {
    @Published var currentLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var headingDegrees: Double = 0
    @Published var speedKmh: Double = 0
    @Published var isSimulating: Bool = false

    private let manager = CLLocationManager()
    private var simulationTask: Task<Void, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 3
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
    }

    func requestPermissions() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
        default:
            break
        }
    }

    func startUpdating(backgroundEnabled: Bool = false) {
        if authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        if backgroundEnabled,
           authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
        }
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        }
    }

    func stopBackgroundTracking() {
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
    }

    // MARK: - Demo Simulation along a real MapKit polyline

    func startSimulation(along coordinates: [CLLocationCoordinate2D], targetSpeedKmh: Double = 46) {
        stopSimulation()
        guard coordinates.count >= 2 else { return }

        isSimulating = true
        let densified = Self.densify(coordinates: coordinates, stepMeters: 8.0)

        simulationTask = Task { [weak self] in
            guard let self else { return }
            var index = 0
            while !Task.isCancelled && index < densified.count {
                let current = densified[index]
                let next = densified[min(index + 1, densified.count - 1)]
                let course = Self.bearing(from: current, to: next)

                // Vary speed smoothly (including brief overspeed burst to demo Mi Band 10 red alert)
                let wave = sin(Double(index) * 0.12) * 14.0
                let simulatedKmh = max(18.0, targetSpeedKmh + wave)
                let speedMps = simulatedKmh / 3.6

                let loc = CLLocation(
                    coordinate: current,
                    altitude: 12,
                    horizontalAccuracy: 5,
                    verticalAccuracy: 5,
                    course: course,
                    speed: speedMps,
                    timestamp: Date()
                )

                self.currentLocation = loc
                self.headingDegrees = course
                self.speedKmh = simulatedKmh

                index += 1
                try? await Task.sleep(nanoseconds: 550_000_000) // ~1.8 updates/sec
            }
            self.isSimulating = false
        }
    }

    func stopSimulation() {
        simulationTask?.cancel()
        simulationTask = nil
        isSimulating = false
    }

    // MARK: - Geometry Helpers

    static func bearing(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> Double {
        let lat1 = start.latitude * .pi / 180
        let lon1 = start.longitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let lon2 = end.longitude * .pi / 180
        let dLon = lon2 - lon1

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let radians = atan2(y, x)
        let degrees = radians * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    private static func densify(coordinates: [CLLocationCoordinate2D], stepMeters: Double) -> [CLLocationCoordinate2D] {
        var result: [CLLocationCoordinate2D] = []
        for i in 0..<(coordinates.count - 1) {
            let a = coordinates[i]
            let b = coordinates[i + 1]
            let locA = CLLocation(latitude: a.latitude, longitude: a.longitude)
            let locB = CLLocation(latitude: b.latitude, longitude: b.longitude)
            let dist = locA.distance(from: locB)
            let segments = max(1, Int(ceil(dist / stepMeters)))
            for s in 0..<segments {
                let t = Double(s) / Double(segments)
                let lat = a.latitude + (b.latitude - a.latitude) * t
                let lon = a.longitude + (b.longitude - a.longitude) * t
                result.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
        if let last = coordinates.last {
            result.append(last)
        }
        return result
    }
}

extension LocationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.authorizationStatus = manager.authorizationStatus
            if manager.authorizationStatus == .authorizedWhenInUse ||
                manager.authorizationStatus == .authorizedAlways {
                manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            guard !self.isSimulating else { return }
            self.currentLocation = latest
            if latest.speed >= 0 {
                let kmh = latest.speed * 3.6
                self.speedKmh = kmh < 1.5 ? 0 : kmh
            }
            if latest.course >= 0 && latest.speed > 1.2 {
                self.headingDegrees = latest.course
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in
            guard !self.isSimulating else { return }
            if self.speedKmh < 4.0 {
                self.headingDegrees = heading
            }
        }
    }
}
