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

    /// Calibrated geographic anchor of a streamed 212x520 PNG snapshot, enabling
    /// sub-second smooth map gliding + live GPS puck tracking over tiny 125B BLE packets.
    struct LiveMapAnchor {
        let imageId: Int
        let originLocation: CLLocationCoordinate2D
        let headingDegrees: Double
        let pixelsPerMeter: Double
        let puckAnchorX: Double
        let puckAnchorY: Double
    }

    struct LiveMapSnapshot {
        let pngData: Data
        let originLocation: CLLocationCoordinate2D
        let headingDegrees: Double
        let pixelsPerMeter: Double
        let puckAnchorX: Double
        let puckAnchorY: Double
    }

    struct LiveMotionDelta {
        let mapOffX: Int
        let mapOffY: Int
        let puckX: Int
        let puckY: Int
    }

    /// Computes real-time map glide `(ox, oy)` and live GPS puck `(px, py)` relative to the
    /// currently displayed PNG on Mi Band 10 so the map slides smoothly under the arrow like Google Maps!
    static func computeLiveMotion(
        currentLocation: CLLocationCoordinate2D,
        anchor: LiveMapAnchor
    ) -> LiveMotionDelta {
        let latRad = anchor.originLocation.latitude * .pi / 180.0
        let east = (currentLocation.longitude - anchor.originLocation.longitude) * 111_412.84 * max(0.2, cos(latRad))
        let north = (currentLocation.latitude - anchor.originLocation.latitude) * 111_132.92

        let hRad = anchor.headingDegrees * .pi / 180.0
        let localRight = east * cos(hRad) - north * sin(hRad)
        let localForward = east * sin(hRad) + north * cos(hRad)

        let dx = localRight * anchor.pixelsPerMeter
        let dy = -localForward * anchor.pixelsPerMeter

        // Glide the map image under the arrow (clamped safely inside pill margins)
        let offX = max(-16.0, min(16.0, -dx))
        let offY = max(-24.0, min(28.0, -dy))

        // Any movement beyond the glide margin smoothly advances the live GPS puck along the cyan route
        let puckX = max(22.0, min(190.0, anchor.puckAnchorX + dx + offX))
        let puckY = max(130.0, min(445.0, anchor.puckAnchorY + dy + offY))

        return LiveMotionDelta(
            mapOffX: Int(offX.rounded()),
            mapOffY: Int(offY.rounded()),
            puckX: Int(puckX.rounded()),
            puckY: Int(puckY.rounded())
        )
    }

    /// Renders a real live Apple Maps Dark Mode at EXACT native Mi Band 10 resolution (212x520 @ 1x)
    /// as a compact, color-quantized 32-bit RGBA PNG (`colorType = 6`, ~5-7KB) with exact camera calibration
    /// so Mi Band 10 glides the map & GPS chevron smoothly between PNG refreshes.
    static func renderLiveAppleMapSnapshot(
        polyline: MKPolyline?,
        userLocation: CLLocationCoordinate2D,
        headingDegrees: Double,
        nextTurnCoordinate: CLLocationCoordinate2D?,
        zoomMeters: Double = 360,
        panForwardMeters: Double = 0,
        panRightMeters: Double = 0,
        drawBakedPuck: Bool = true
    ) async -> LiveMapSnapshot? {
        let mapSize = CGSize(width: 212, height: 520)
        let options = MKMapSnapshotter.Options()
        options.size = mapSize
        options.scale = 1.0
        options.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        options.mapType = .standard
        options.showsBuildings = false
        options.pointOfInterestFilter = .excludingAll

        // Shift center ahead along heading + any user watch-swipe pan offset (heading-relative!)
        let forwardMeters = (zoomMeters * 0.28) + panForwardMeters
        let rad = headingDegrees * .pi / 180.0
        let northMeters = forwardMeters * cos(rad) - panRightMeters * sin(rad)
        let eastMeters = forwardMeters * sin(rad) + panRightMeters * cos(rad)
        let dLat = northMeters / 111_132.92
        let dLon = eastMeters / (111_412.84 * max(0.2, cos(userLocation.latitude * .pi / 180.0)))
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

        // Measure exact pixels-per-meter from the real MKMapSnapshotter projection
        let up = snapshot.point(for: userLocation)
        let probeNorth = CLLocationCoordinate2D(
            latitude: userLocation.latitude + (50.0 / 111_132.92),
            longitude: userLocation.longitude
        )
        let probePt = snapshot.point(for: probeNorth)
        let calibratedPPM = max(0.08, hypot(probePt.x - up.x, probePt.y - up.y) / 50.0)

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
                path.lineWidth = 8.0
                path.stroke()

                UIColor(red: 0.14, green: 0.70, blue: 1.0, alpha: 1.0).setStroke()
                path.lineWidth = 5.2
                path.stroke()
                cg.restoreGState()
            }

            // Draw next turn dot
            if let turnCoord = nextTurnCoordinate {
                let tp = snapshot.point(for: turnCoord)
                if tp.x >= 0 && tp.x <= mapSize.width && tp.y >= 0 && tp.y <= mapSize.height {
                    let dot = CGRect(x: tp.x - 5, y: tp.y - 5, width: 10, height: 10)
                    UIColor.white.setFill()
                    UIBezierPath(ovalIn: dot).fill()
                    UIColor.systemBlue.setStroke()
                    let ring = UIBezierPath(ovalIn: dot)
                    ring.lineWidth = 2.4
                    ring.stroke()
                }
            }
            // Draw baked GPS puck when watch runs <= v1.0.12 (.rpk without AstroBox update);
            // skip when watch reports v13 live overlay so chevron moves smoothly at ~3 Hz!
            if drawBakedPuck {
                let haloRect = CGRect(x: up.x - 15, y: up.y - 15, width: 30, height: 30)
                UIColor(red: 0.14, green: 0.70, blue: 1.0, alpha: 0.25).setFill()
                UIBezierPath(ovalIn: haloRect).fill()

                let puckRect = CGRect(x: up.x - 9, y: up.y - 9, width: 18, height: 18)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: puckRect).fill()

                let arrow = UIBezierPath()
                arrow.move(to: CGPoint(x: up.x, y: up.y - 6.0))
                arrow.addLine(to: CGPoint(x: up.x + 4.8, y: up.y + 4.4))
                arrow.addLine(to: CGPoint(x: up.x, y: up.y + 1.8))
                arrow.addLine(to: CGPoint(x: up.x - 4.8, y: up.y + 4.4))
                arrow.close()
                UIColor.systemBlue.setFill()
                arrow.fill()
            }
        }

        // Quantize RGB to crisp 8-level bands inside a guaranteed 32-bit RGBA PNG (`colorType = 6`, ~4.5-6.5KB!)
        guard let png = encodeCompactRGBA32PNG(from: composed) ?? composed.pngData() else {
            return nil
        }
        return LiveMapSnapshot(
            pngData: png,
            originLocation: userLocation,
            headingDegrees: headingDegrees,
            pixelsPerMeter: calibratedPPM,
            puckAnchorX: Double(up.x),
            puckAnchorY: Double(up.y)
        )
    }

    private static func encodeCompactRGBA32PNG(from image: UIImage) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 255, count: height * bytesPerRow)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let outCG: CGImage? = pixels.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return nil
            }

            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            let bytes = rawBuf.bindMemory(to: UInt8.self)
            var i = 0
            let total = bytes.count
            while i + 3 < total {
                bytes[i] = bytes[i] & 0xE0
                bytes[i + 1] = bytes[i + 1] & 0xE0
                bytes[i + 2] = bytes[i + 2] & 0xE0
                bytes[i + 3] = 255
                i += 4
            }
            // Set hidden corner pixel (0,0) alpha=254 so iOS pngData() is guaranteed to emit 32-bit RGBA (colorType=6)
            if total >= 4 {
                bytes[3] = 254
            }

            return ctx.makeImage()
        }

        guard let finalCG = outCG else { return nil }
        return UIImage(cgImage: finalCG, scale: 1.0, orientation: .up).pngData()
    }

    /// Renders a rich 480x420 PNG Turn Notification Card (live Apple Maps backdrop + centered big maneuver arrow + distance + road + VN speed sign)
    /// for iOS Lock Screen / Banner `UNNotificationAttachment` so turn alerts show crisp turn graphics in both thumbnail and expanded view.
    static func renderTurnNotificationPNG(
        maneuver: ManeuverType,
        distanceMeters: Int,
        roadName: String,
        alert: BandAlertLevel,
        speedKmh: Int,
        limitKmh: Int,
        liveMapBackground: UIImage?
    ) -> Data? {
        let size = CGSize(width: 480, height: 420)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let image = renderer.image { ctx in
            let cg = ctx.cgContext

            // 1. Dark navigation background (or live Apple Maps snapshot with dark readability scrim)
            UIColor(red: 0.06, green: 0.09, blue: 0.15, alpha: 1.0).setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            if let mapImg = liveMapBackground {
                let scale = max(size.width / mapImg.size.width, size.height / mapImg.size.height)
                let drawW = mapImg.size.width * scale
                let drawH = mapImg.size.height * scale
                let drawRect = CGRect(
                    x: (size.width - drawW) * 0.5,
                    y: (size.height - drawH) * 0.5,
                    width: drawW,
                    height: drawH
                )
                mapImg.draw(in: drawRect)
                UIColor(red: 0.04, green: 0.07, blue: 0.12, alpha: 0.62).setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            } else {
                // Tactical dark street grid + glowing cyan preview route curve for the upcoming turn
                UIColor(red: 0.14, green: 0.20, blue: 0.30, alpha: 0.90).setStroke()
                cg.setLineWidth(14)
                for y in [95.0, 210.0, 325.0] {
                    cg.move(to: CGPoint(x: 0, y: y))
                    cg.addLine(to: CGPoint(x: size.width, y: y))
                }
                for x in [120.0, 240.0, 360.0] {
                    cg.move(to: CGPoint(x: x, y: 0))
                    cg.addLine(to: CGPoint(x: x, y: size.height))
                }
                cg.strokePath()

                let routePath = UIBezierPath()
                routePath.lineCapStyle = .round
                routePath.lineJoinStyle = .round
                routePath.move(to: CGPoint(x: 240, y: 415))
                routePath.addLine(to: CGPoint(x: 240, y: 210))
                switch maneuver {
                case .turnRight, .slightRight, .sharpRight:
                    routePath.addLine(to: CGPoint(x: 465, y: 210))
                case .turnLeft, .slightLeft, .sharpLeft:
                    routePath.addLine(to: CGPoint(x: 15, y: 210))
                case .uTurn:
                    routePath.addCurve(
                        to: CGPoint(x: 330, y: 210),
                        controlPoint1: CGPoint(x: 240, y: 120),
                        controlPoint2: CGPoint(x: 330, y: 120)
                    )
                    routePath.addLine(to: CGPoint(x: 330, y: 390))
                default:
                    routePath.addLine(to: CGPoint(x: 240, y: 15))
                }
                UIColor(red: 0.14, green: 0.70, blue: 1.0, alpha: 0.32).setStroke()
                routePath.lineWidth = 26
                routePath.stroke()
                UIColor(red: 0.14, green: 0.78, blue: 1.0, alpha: 1.0).setStroke()
                routePath.lineWidth = 11
                routePath.stroke()
            }

            // 2. Urgency palette
            let accentColor: UIColor
            let badgeBg: UIColor
            switch alert {
            case .overspeed:
                accentColor = UIColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 1.0)
                badgeBg = UIColor(red: 0.72, green: 0.08, blue: 0.10, alpha: 0.96)
            case .imminentTurn:
                accentColor = UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)
                badgeBg = UIColor(red: 0.04, green: 0.48, blue: 0.24, alpha: 0.96)
            case .approachingTurn:
                accentColor = UIColor(red: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)
                badgeBg = UIColor(red: 0.68, green: 0.36, blue: 0.02, alpha: 0.96)
            case .normal:
                accentColor = UIColor(red: 0.14, green: 0.72, blue: 1.0, alpha: 1.0)
                badgeBg = UIColor(red: 0.03, green: 0.38, blue: 0.68, alpha: 0.96)
            }

            // 3. Top-Center Hero Maneuver Shield (framed perfectly inside both square Lock Screen thumbnail & expanded card)
            let shieldRect = CGRect(x: 150, y: 26, width: 180, height: 180)
            let shieldPath = UIBezierPath(roundedRect: shieldRect, cornerRadius: 38)
            badgeBg.setFill()
            shieldPath.fill()
            accentColor.setStroke()
            shieldPath.lineWidth = 6
            shieldPath.stroke()

            let symConfig = UIImage.SymbolConfiguration(pointSize: 94, weight: .bold)
            if let sym = UIImage(systemName: maneuver.sfSymbolName, withConfiguration: symConfig)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symSize = sym.size
                let symRect = CGRect(
                    x: shieldRect.midX - symSize.width * 0.5,
                    y: shieldRect.midY - symSize.height * 0.5,
                    width: symSize.width,
                    height: symSize.height
                )
                sym.draw(in: symRect)
            }

            // 4. Vietnam Speed Limit Road Sign (top-right corner)
            if limitKmh > 0 {
                let signRect = CGRect(x: 384, y: 28, width: 68, height: 68)
                UIColor.white.setFill()
                UIBezierPath(ovalIn: signRect).fill()
                UIColor.systemRed.setStroke()
                let ring = UIBezierPath(ovalIn: signRect.insetBy(dx: 4, dy: 4))
                ring.lineWidth = 8
                ring.stroke()

                let limStr = "\(limitKmh)"
                let limAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 26, weight: .black),
                    .foregroundColor: UIColor.black
                ]
                let limSize = (limStr as NSString).size(withAttributes: limAttrs)
                (limStr as NSString).draw(
                    at: CGPoint(x: signRect.midX - limSize.width * 0.5, y: signRect.midY - limSize.height * 0.5),
                    withAttributes: limAttrs
                )
            }

            // 5. Bottom Turn Info Card
            let cardRect = CGRect(x: 24, y: 224, width: 432, height: 172)
            let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 26)
            UIColor(red: 0.05, green: 0.08, blue: 0.14, alpha: 0.90).setFill()
            cardPath.fill()
            accentColor.withAlphaComponent(0.75).setStroke()
            cardPath.lineWidth = 2.5
            cardPath.stroke()

            let centerStyle = NSMutableParagraphStyle()
            centerStyle.alignment = .center
            centerStyle.lineBreakMode = .byTruncatingTail

            let distText = distanceMeters >= 1000
                ? String(format: "%.1f km", Double(distanceMeters) / 1000.0)
                : "\(distanceMeters) m"
            let actionTitle = alert == .overspeed
                ? "QUÁ TỐC ĐỘ • \(speedKmh)/\(limitKmh) km/h"
                : "SẮP \(maneuver.shortVietnameseLabel.uppercased())"

            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .heavy),
                .foregroundColor: accentColor,
                .paragraphStyle: centerStyle
            ]
            (actionTitle as NSString).draw(in: CGRect(x: 36, y: 240, width: 408, height: 30), withAttributes: tagAttrs)

            let distAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 56, weight: .black),
                .foregroundColor: UIColor.white,
                .paragraphStyle: centerStyle
            ]
            (distText as NSString).draw(in: CGRect(x: 36, y: 274, width: 408, height: 66), withAttributes: distAttrs)

            let roadDisplay = roadName.isEmpty ? "Tiếp tục theo lộ trình" : roadName
            let roadAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .semibold),
                .foregroundColor: UIColor(white: 0.86, alpha: 1.0),
                .paragraphStyle: centerStyle
            ]
            (roadDisplay as NSString).draw(in: CGRect(x: 40, y: 346, width: 400, height: 34), withAttributes: roadAttrs)
        }

        return image.pngData()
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
