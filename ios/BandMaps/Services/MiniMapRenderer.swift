import Foundation
import CoreLocation
import MapKit

/// Projects the active Apple MapKit route polyline into Mi Band 10's heading-up 212x230 mini-map coordinate space
struct MiniMapRenderer {
    struct ProjectionResult {
        /// Compact list of [x, y] pixel points (max 24 points to keep BLE JSON payload lightweight)
        let points: [[Int]]
        /// Highlighted next-turn dot [x, y] inside canvas if within viewport
        let nextTurnPoint: [Int]?
    }

    /// Projects geographic coordinates around `userLocation` rotated by `headingDegrees` (heading-up)
    static func projectRoute(
        polyline: MKPolyline?,
        userLocation: CLLocationCoordinate2D,
        headingDegrees: Double,
        nextTurnCoordinate: CLLocationCoordinate2D?,
        canvasWidth: Int = 212,
        canvasHeight: Int = 230,
        viewRadiusMeters: Double = 260
    ) -> ProjectionResult {
        guard let polyline, polyline.pointCount >= 2 else {
            return ProjectionResult(points: [], nextTurnPoint: nil)
        }

        let mapPoints = polyline.points()
        let count = polyline.pointCount

        // Convert to local East/North meters relative to user, then rotate heading-up
        let latRad = userLocation.latitude * .pi / 180.0
        let metersPerDegLat = 111_132.92
        let metersPerDegLon = 111_412.84 * cos(latRad)

        let headingRad = headingDegrees * .pi / 180.0
        let cosH = cos(headingRad)
        let sinH = sin(headingRad)

        // User cursor sits at horizontally centered, 72% down from top so rider sees road ahead
        let originX = Double(canvasWidth) * 0.5
        let originY = Double(canvasHeight) * 0.72
        let pixelsPerMeter = Double(canvasHeight) * 0.65 / viewRadiusMeters

        func project(_ coord: CLLocationCoordinate2D) -> (x: Double, y: Double, distSq: Double) {
            let east = (coord.longitude - userLocation.longitude) * metersPerDegLon
            let north = (coord.latitude - userLocation.latitude) * metersPerDegLat

            // Rotate by -heading so forward direction points straight UP (-Y in screen coords)
            let localRight = east * cosH - north * sinH
            let localForward = east * sinH + north * cosH

            let px = originX + localRight * pixelsPerMeter
            let py = originY - localForward * pixelsPerMeter
            return (px, py, east * east + north * north)
        }

        // Collect points within generous clip radius so entering/exiting segments connect cleanly
        let maxDistSq = (viewRadiusMeters * 1.9) * (viewRadiusMeters * 1.9)
        var rawCanvasPoints: [(Int, Int)] = []

        for i in 0..<count {
            let coord = mapPoints[i].coordinate
            let p = project(coord)
            if p.distSq <= maxDistSq {
                let ix = max(-20, min(canvasWidth + 20, Int(p.x.rounded())))
                let iy = max(-20, min(canvasHeight + 20, Int(p.y.rounded())))

                // Deduplicate points closer than 6px to save BLE bandwidth
                if let last = rawCanvasPoints.last {
                    let dx = ix - last.0
                    let dy = iy - last.1
                    if dx * dx + dy * dy < 36 { continue }
                }
                rawCanvasPoints.append((ix, iy))
            }
        }

        // Downsample to at most 22 points so JSON fits inside 1-2 BLE chunks effortlessly
        let sampled: [[Int]]
        if rawCanvasPoints.count <= 22 {
            sampled = rawCanvasPoints.map { [$0.0, $0.1] }
        } else {
            let strideVal = Double(rawCanvasPoints.count - 1) / 21.0
            var reduced: [[Int]] = []
            for k in 0..<22 {
                let idx = min(rawCanvasPoints.count - 1, Int((Double(k) * strideVal).rounded()))
                let pt = rawCanvasPoints[idx]
                reduced.append([pt.0, pt.1])
            }
            sampled = reduced
        }

        var turnPt: [Int]? = nil
        if let nextTurnCoordinate {
            let tp = project(nextTurnCoordinate)
            let ix = Int(tp.x.rounded())
            let iy = Int(tp.y.rounded())
            if ix >= 4 && ix <= canvasWidth - 4 && iy >= 4 && iy <= canvasHeight - 4 {
                turnPt = [ix, iy]
            }
        }

        return ProjectionResult(points: sampled, nextTurnPoint: turnPt)
    }
}
