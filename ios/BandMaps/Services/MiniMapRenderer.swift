import Foundation
import CoreLocation
import MapKit
import UIKit

/// Projects the active Apple MapKit route polyline into Mi Band 10's heading-up mini-map coordinate space
/// AND renders real live Apple Maps 212x520 JPEG snapshots (`MKMapSnapshotter`) for streaming to Mi Band 10.
struct MiniMapRenderer {
    struct ProjectionResult {
        let points: [[Int]]
        let nextTurnPoint: [Int]?
    }

    /// Renders a real live Apple Maps Dark Mode 212x520 JPEG snapshot centered around `userLocation`
    /// with the active blue route polyline, turn waypoint, and compact GPS puck drawn on top.
    static func renderLiveAppleMapJPEG(
        polyline: MKPolyline?,
        userLocation: CLLocationCoordinate2D,
        headingDegrees: Double,
        nextTurnCoordinate: CLLocationCoordinate2D?,
        zoomMeters: Double = 360
    ) async -> Data? {
        let options = MKMapSnapshotter.Options()
        options.size = CGSize(width: 212, height: 520)
        options.scale = 1.0
        options.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        options.mapType = .standard
        options.showsBuildings = true
        options.pointOfInterestFilter = .includingAll

        // Shift center slightly ahead of user along current heading so rider sees ~70% road ahead
        let aheadMeters = zoomMeters * 0.28
        let rad = headingDegrees * .pi / 180.0
        let dLat = (aheadMeters * cos(rad)) / 111_132.92
        let dLon = (aheadMeters * sin(rad)) / (111_412.84 * max(0.2, cos(userLocation.latitude * .pi / 180.0)))
        let cameraCenter = CLLocationCoordinate2D(
            latitude: userLocation.latitude + dLat,
            longitude: userLocation.longitude + dLon
        )

        let camera = MKMapCamera(
            lookingAtCenter: cameraCenter,
            fromDistance: max(450, zoomMeters * 2.8),
            pitch: 0,
            heading: headingDegrees
        )
        options.camera = camera

        let snapshotter = MKMapSnapshotter(options: options)
        guard let snapshot = try? await snapshotter.start() else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: options.size, format: format)

        let composed = renderer.image { ctx in
            snapshot.image.draw(at: .zero)
            let cg = ctx.cgContext

            // Draw real Apple Maps route polyline
            if let polyline, polyline.pointCount >= 2 {
                let pts = polyline.points()
                let path = UIBezierPath()
                var started = false
                for i in 0..<polyline.pointCount {
                    let pt = snapshot.point(for: pts[i].coordinate)
                    if !started {
                        path.move(to: pt)
                        started = true
                    } else {
                        path.addLine(to: pt)
                    }
                }
                path.lineCapStyle = .round
                path.lineJoinStyle = .round

                cg.saveGState()
                UIColor(red: 0.02, green: 0.34, blue: 0.77, alpha: 1.0).setStroke()
                path.lineWidth = 8.5
                path.stroke()

                UIColor(red: 0.14, green: 0.70, blue: 1.0, alpha: 1.0).setStroke()
                path.lineWidth = 5.5
                path.stroke()
                cg.restoreGState()
            }

            // Draw next turn dot
            if let turnCoord = nextTurnCoordinate {
                let tp = snapshot.point(for: turnCoord)
                if tp.x >= 0 && tp.x <= 212 && tp.y >= 0 && tp.y <= 520 {
                    let dot = CGRect(x: tp.x - 5, y: tp.y - 5, width: 10, height: 10)
                    UIColor.white.setFill()
                    UIBezierPath(ovalIn: dot).fill()
                    UIColor.systemBlue.setStroke()
                    let ring = UIBezierPath(ovalIn: dot)
                    ring.lineWidth = 2.5
                    ring.stroke()
                }
            }

            // Draw compact Apple/Google Maps style GPS puck at user's exact location
            let up = snapshot.point(for: userLocation)
            let haloRect = CGRect(x: up.x - 16, y: up.y - 16, width: 32, height: 32)
            UIColor(red: 0.14, green: 0.70, blue: 1.0, alpha: 0.25).setFill()
            UIBezierPath(ovalIn: haloRect).fill()

            let puckRect = CGRect(x: up.x - 9, y: up.y - 9, width: 18, height: 18)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: puckRect).fill()

            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: up.x, y: up.y - 6))
            arrow.addLine(to: CGPoint(x: up.x + 5, y: up.y + 4.5))
            arrow.addLine(to: CGPoint(x: up.x, y: up.y + 2))
            arrow.addLine(to: CGPoint(x: up.x - 5, y: up.y + 4.5))
            arrow.close()
            UIColor.systemBlue.setFill()
            arrow.fill()
        }

        return composed.jpegData(compressionQuality: 0.34)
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
