import SwiftUI
import UIKit

/// Pixel-faithful Full-Map 212x520 preview of Xiaomi Smart Band 10 AMOLED pill.
/// Full-bleed live vector map covers the entire 212x520 pill with compact floating top & bottom HUD pills.
struct BandPreviewCapsuleView: View {
    let payload: BandNavigationPayload
    var liveMapImage: UIImage? = nil
    var drawOverlayPuck: Bool = false
    var scale: CGFloat = 0.62

    private let baseWidth: CGFloat = 212
    private let baseHeight: CGFloat = 520

    private var alertLevel: BandAlertLevel {
        BandAlertLevel(rawValue: payload.alrt) ?? .normal
    }

    private var isSunlightMode: Bool {
        payload.sun == 1
    }

    private var maneuver: ManeuverType {
        ManeuverType.allCases.first(where: { $0.bandCode == payload.dir }) ?? .straight
    }

    private var nextAfterManeuver: ManeuverType? {
        guard let code = payload.ndir else { return nil }
        return ManeuverType.allCases.first(where: { $0.bandCode == code })
    }

    private var hudBackground: Color {
        switch alertLevel {
        case .overspeed: return Color(red: 0.52, green: 0.04, blue: 0.07).opacity(0.92)
        case .imminentTurn: return Color(red: 0.0, green: 0.28, blue: 0.18).opacity(0.90)
        case .approachingTurn: return Color(red: 0.36, green: 0.20, blue: 0.0).opacity(0.90)
        case .normal: return Color(red: 0.04, green: 0.07, blue: 0.12).opacity(0.86)
        }
    }

    private var accentColor: Color {
        switch alertLevel {
        case .normal: return isSunlightMode ? Color.yellow : Color.cyan
        case .approachingTurn: return Color.orange
        case .imminentTurn: return Color.green
        case .overspeed: return Color.red
        }
    }

    var body: some View {
        ZStack {
            // Pill titanium chassis bezel
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.30), Color(white: 0.12), Color(white: 0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: baseWidth + 14, height: baseHeight + 14)
                .shadow(color: .black.opacity(0.75), radius: 14, x: 0, y: 8)

            // Active Full-Screen 212x520 AMOLED Map + Floating HUD Overlay
            ZStack {
                // Layer 1: Full-Bleed Edge-to-Edge Live Apple Maps Snapshot + Live Gliding GPS Puck
                if let snapshotImg = liveMapImage {
                    ZStack {
                        Image(uiImage: snapshotImg)
                            .resizable()
                            .scaledToFill()
                            .frame(width: baseWidth, height: baseHeight)
                            .offset(x: CGFloat(payload.ox ?? 0), y: CGFloat(payload.oy ?? 0))

                        // Live GPS puck overlay when watch runs v13+ (otherwise already baked cleanly into PNG)
                        if drawOverlayPuck {
                            ZStack {
                                Circle()
                                    .fill(Color.cyan.opacity(0.28))
                                    .frame(width: 30, height: 30)
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 18, height: 18)
                                Image(systemName: "location.north.fill")
                                    .font(.system(size: 11, weight: .black))
                                    .foregroundStyle(Color.blue)
                            }
                            .position(x: CGFloat(payload.px ?? 106), y: CGFloat(payload.py ?? 338))
                        }
                    }
                    .frame(width: baseWidth, height: baseHeight)
                    .clipped()
                } else {
                Canvas { context, size in
                    let mapBg = isSunlightMode
                        ? Color(red: 0.10, green: 0.15, blue: 0.22)
                        : Color(red: 0.05, green: 0.08, blue: 0.13)
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(mapBg))

                    // Subtle urban blocks & road network
                    let blockColor = Color.white.opacity(isSunlightMode ? 0.08 : 0.04)
                    for rect in [
                        CGRect(x: 10, y: 175, width: 54, height: 68),
                        CGRect(x: 148, y: 185, width: 52, height: 62),
                        CGRect(x: 12, y: 278, width: 50, height: 60),
                        CGRect(x: 148, y: 315, width: 52, height: 74)
                    ] {
                        context.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(blockColor))
                    }

                    var grid = Path()
                    for x in stride(from: 34.0, to: size.width, by: 46.0) {
                        grid.move(to: CGPoint(x: x, y: 0))
                        grid.addLine(to: CGPoint(x: x, y: size.height))
                    }
                    for y in stride(from: 60.0, to: size.height, by: 68.0) {
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(Color.white.opacity(isSunlightMode ? 0.16 : 0.08)), lineWidth: 2)

                    // Project Apple MapKit route polyline across the full 212x520 vertical span
                    let scaleX = size.width / 212.0
                    let scaleY = (size.height * 0.72) / 230.0
                    let yOffset: CGFloat = 95.0

                    if payload.pts.count >= 2 {
                        var routePath = Path()
                        let first = payload.pts[0]
                        routePath.move(to: CGPoint(x: CGFloat(first[0]) * scaleX, y: CGFloat(first[1]) * scaleY + yOffset))
                        for pt in payload.pts.dropFirst() {
                            routePath.addLine(to: CGPoint(x: CGFloat(pt[0]) * scaleX, y: CGFloat(pt[1]) * scaleY + yOffset))
                        }
                        context.stroke(
                            routePath,
                            with: .color(accentColor.opacity(0.32)),
                            style: StrokeStyle(lineWidth: isSunlightMode ? 24 : 20, lineCap: .round, lineJoin: .round)
                        )
                        context.stroke(
                            routePath,
                            with: .color(accentColor),
                            style: StrokeStyle(lineWidth: isSunlightMode ? 11 : 9, lineCap: .round, lineJoin: .round)
                        )
                    } else {
                        // Subtle idle route line
                        var idlePath = Path()
                        idlePath.move(to: CGPoint(x: size.width * 0.5, y: size.height - 20))
                        idlePath.addLine(to: CGPoint(x: size.width * 0.5, y: 80))
                        context.stroke(
                            idlePath,
                            with: .color(accentColor.opacity(0.35)),
                            style: StrokeStyle(lineWidth: 10, lineCap: .round)
                        )
                    }

                    // Next turn beacon dot
                    if let tp = payload.turnPt, tp.count == 2 {
                        let cx = CGFloat(tp[0]) * scaleX
                        let cy = CGFloat(tp[1]) * scaleY + yOffset
                        let halo = CGRect(x: cx - 14, y: cy - 14, width: 28, height: 28)
                        let dot = CGRect(x: cx - 7, y: cy - 7, width: 14, height: 14)
                        context.fill(Path(ellipseIn: halo), with: .color(Color.yellow.opacity(0.38)))
                        context.fill(Path(ellipseIn: dot), with: .color(Color.yellow))
                        context.stroke(Path(ellipseIn: dot), with: .color(Color.black), lineWidth: 2)
                    }

                    // User heading-up navigation arrow chevron
                    let ux = size.width * 0.5
                    let uy: CGFloat = 356
                    var chevron = Path()
                    chevron.move(to: CGPoint(x: ux, y: uy - 17))
                    chevron.addLine(to: CGPoint(x: ux + 13, y: uy + 14))
                    chevron.addLine(to: CGPoint(x: ux, y: uy + 7))
                    chevron.addLine(to: CGPoint(x: ux - 13, y: uy + 14))
                    chevron.closeSubpath()
                    context.fill(chevron, with: .color(Color.white))
                    context.stroke(chevron, with: .color(Color.blue), lineWidth: 2.5)
                }
                }

                // Layer 2: Compact Floating Top & Bottom HUD Pills
                VStack {
                    // Top HUD Pill
                    VStack(spacing: 5) {
                        HStack {
                            Text(Self.currentTimeString())
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.9))
                            Spacer()
                            if let nextM = nextAfterManeuver, payload.act == 1 {
                                HStack(spacing: 3) {
                                    Text("SAU")
                                        .font(.system(size: 8, weight: .black))
                                        .foregroundStyle(Color.white.opacity(0.7))
                                    Image(systemName: nextM.sfSymbolName)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(Color.yellow)
                                }
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.14), in: Capsule())
                            }
                            if payload.lim > 0 {
                                ZStack {
                                    Circle().fill(Color.white).frame(width: 28, height: 28)
                                    Circle().stroke(Color.red, lineWidth: 3.5).frame(width: 28, height: 28)
                                    Text("\(payload.lim)")
                                        .font(.system(size: 11, weight: .black, design: .rounded))
                                        .foregroundStyle(Color.black)
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Image(systemName: maneuver.sfSymbolName)
                                .font(.system(size: 30, weight: .heavy))
                                .foregroundStyle(accentColor)
                                .frame(width: 36)

                            VStack(alignment: .leading, spacing: 1) {
                                if let exitNum = payload.ex, exitNum > 0, payload.act == 1 {
                                    Text("LỐI RA \(exitNum)")
                                        .font(.system(size: 10, weight: .black))
                                        .foregroundStyle(Color.orange)
                                        .lineLimit(1)
                                }
                                Text(payload.act == 1 ? formatBandDistance(payload.dist) : "Sẵn sàng")
                                    .font(.system(size: 22, weight: .black, design: .rounded))
                                    .foregroundStyle(Color.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)

                                Text(payload.road.isEmpty ? maneuver.shortVietnameseLabel : payload.road)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.85))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(width: 178)
                    .background(hudBackground, in: RoundedRectangle(cornerRadius: 22))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(accentColor.opacity(0.7), lineWidth: 1.2)
                    )
                    .padding(.top, 36)

                    Spacer()

                    // Bottom Floating Speed & ETA Pill
                    HStack(alignment: .center, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(payload.spd)")
                                .font(.system(size: 24, weight: .black, design: .rounded))
                                .foregroundStyle(alertLevel == .overspeed ? Color.red : Color.white)
                            Text("km/h")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.7))
                        }

                        Spacer()

                        if payload.act == 1 {
                            VStack(alignment: .trailing, spacing: 0) {
                                Text("\(payload.eta)p")
                                    .font(.system(size: 14, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color.green)
                                Text(formatBandDistance(payload.rem))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.75))
                            }
                        } else {
                            Text("FULL MAP")
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(Color.cyan)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(width: 158)
                    .background(hudBackground, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(accentColor.opacity(0.65), lineWidth: 1.2)
                    )
                    .padding(.bottom, 34)
                }
            }
            .frame(width: baseWidth, height: baseHeight)
            .clipShape(Capsule())
        }
        .scaleEffect(scale)
        .frame(width: (baseWidth + 14) * scale, height: (baseHeight + 14) * scale)
    }

    private func formatBandDistance(_ meters: Int) -> String {
        if meters < 1000 {
            return "\(meters) m"
        }
        return String(format: "%.1f km", Double(meters) / 1000.0)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func currentTimeString() -> String {
        timeFormatter.string(from: Date())
    }
}
