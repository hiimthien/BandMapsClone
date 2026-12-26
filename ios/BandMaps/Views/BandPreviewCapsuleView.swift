import SwiftUI

/// Pixel-faithful interactive preview of Xiaomi Smart Band 10 (212x520 AMOLED pill)
/// Supports Dark AMOLED mode, Outdoor Sunlight High-Contrast mode, Next-Next turn pill, and route progress bar.
struct BandPreviewCapsuleView: View {
    let payload: BandNavigationPayload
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

    private var backgroundTint: Color {
        switch alertLevel {
        case .overspeed:
            return Color(red: 0.45, green: 0.02, blue: 0.04)
        case .imminentTurn:
            return isSunlightMode ? Color(red: 0.0, green: 0.34, blue: 0.20) : Color(red: 0.0, green: 0.22, blue: 0.15)
        case .approachingTurn:
            return isSunlightMode ? Color(red: 0.38, green: 0.20, blue: 0.0) : Color(red: 0.24, green: 0.14, blue: 0.0)
        case .normal:
            return isSunlightMode ? Color(red: 0.04, green: 0.06, blue: 0.10) : Color.black
        }
    }

    private var accentColor: Color {
        switch alertLevel {
        case .normal: return isSunlightMode ? .yellow : .cyan
        case .approachingTurn: return .orange
        case .imminentTurn: return .green
        case .overspeed: return .red
        }
    }

    var body: some View {
        ZStack {
            // Pill chassis bezel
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

            // Active 212x520 AMOLED screen
            ZStack {
                backgroundTint

                VStack(spacing: 5) {
                    // Top status bar: Clock + Speed Limit Sign
                    HStack {
                        Text(Self.currentTimeString())
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white.opacity(0.9))
                        Spacer()
                        if payload.lim > 0 {
                            ZStack {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 38, height: 38)
                                Circle()
                                    .stroke(.red, lineWidth: 4.5)
                                    .frame(width: 38, height: 38)
                                Text("\(payload.lim)")
                                    .font(.system(size: 15, weight: .black, design: .rounded))
                                    .foregroundStyle(.black)
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 24)

                    // Maneuver Arrow + Distance + Road Name
                    VStack(spacing: 3) {
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: maneuver.sfSymbolName)
                                .font(.system(size: 42, weight: .heavy))
                                .foregroundStyle(accentColor)

                            if let nextM = nextAfterManeuver, payload.act == 1 {
                                VStack(spacing: 2) {
                                    Text("SAU ĐÓ")
                                        .font(.system(size: 8, weight: .black))
                                        .foregroundStyle(Color.white.opacity(0.7))
                                    Image(systemName: nextM.sfSymbolName)
                                        .font(.system(size: 18, weight: .bold))
                                        .foregroundStyle(.yellow)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }

                        Text(payload.act == 1 ? formatBandDistance(payload.dist) : "Sẵn sàng")
                            .font(.system(size: 31, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)

                        Text(payload.road.isEmpty ? maneuver.shortVietnameseLabel : payload.road)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 12)
                    }

                    // Live Vector Mini-Map Canvas (192x202)
                    ZStack {
                        RoundedRectangle(cornerRadius: 24)
                            .fill(isSunlightMode ? Color(red: 0.11, green: 0.14, blue: 0.20) : Color(red: 0.06, green: 0.08, blue: 0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 24)
                                    .stroke(accentColor.opacity(isSunlightMode ? 0.9 : 0.5), lineWidth: isSunlightMode ? 2.5 : 1.5)
                            )

                        Canvas { context, size in
                            var grid = Path()
                            for x in stride(from: 24.0, to: size.width, by: 36.0) {
                                grid.move(to: CGPoint(x: x, y: 0))
                                grid.addLine(to: CGPoint(x: x, y: size.height))
                            }
                            for y in stride(from: 24.0, to: size.height, by: 36.0) {
                                grid.move(to: CGPoint(x: 0, y: y))
                                grid.addLine(to: CGPoint(x: size.width, y: y))
                            }
                            context.stroke(grid, with: .color(Color.white.opacity(isSunlightMode ? 0.14 : 0.06)), lineWidth: 1)

                            if payload.pts.count >= 2 {
                                var routePath = Path()
                                let scaleX = size.width / 212.0
                                let scaleY = size.height / 230.0
                                let first = payload.pts[0]
                                routePath.move(to: CGPoint(x: CGFloat(first[0]) * scaleX, y: CGFloat(first[1]) * scaleY))
                                for pt in payload.pts.dropFirst() {
                                    routePath.addLine(to: CGPoint(x: CGFloat(pt[0]) * scaleX, y: CGFloat(pt[1]) * scaleY))
                                }

                                context.stroke(
                                    routePath,
                                    with: .color(accentColor.opacity(0.35)),
                                    style: StrokeStyle(lineWidth: isSunlightMode ? 17 : 14, lineCap: .round, lineJoin: .round)
                                )
                                context.stroke(
                                    routePath,
                                    with: .color(accentColor),
                                    style: StrokeStyle(lineWidth: isSunlightMode ? 8.5 : 6.5, lineCap: .round, lineJoin: .round)
                                )
                            }

                            if let tp = payload.turnPt, tp.count == 2 {
                                let scaleX = size.width / 212.0
                                let scaleY = size.height / 230.0
                                let cx = CGFloat(tp[0]) * scaleX
                                let cy = CGFloat(tp[1]) * scaleY
                                let dotRect = CGRect(x: cx - 7, y: cy - 7, width: 14, height: 14)
                                context.fill(Path(ellipseIn: dotRect), with: .color(.yellow))
                                context.stroke(Path(ellipseIn: dotRect), with: .color(.black), lineWidth: 2)
                            }

                            let ux = size.width * 0.5
                            let uy = size.height * 0.72
                            var chevron = Path()
                            chevron.move(to: CGPoint(x: ux, y: uy - 13))
                            chevron.addLine(to: CGPoint(x: ux + 10, y: uy + 10))
                            chevron.addLine(to: CGPoint(x: ux, y: uy + 5))
                            chevron.addLine(to: CGPoint(x: ux - 10, y: uy + 10))
                            chevron.closeSubpath()
                            context.fill(chevron, with: .color(.white))
                            context.stroke(chevron, with: .color(.blue), lineWidth: 2)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                    }
                    .frame(width: 190, height: 198)

                    // Route Completion Progress Bar
                    if payload.act == 1 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.18))
                                Capsule()
                                    .fill(accentColor)
                                    .frame(width: geo.size.width * CGFloat(max(4, min(100, payload.prg))) / 100.0)
                            }
                        }
                        .frame(width: 152, height: 5)
                    }

                    // Bottom Telemetry: Speed + ETA
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(payload.spd)")
                                .font(.system(size: 27, weight: .black, design: .rounded))
                                .foregroundStyle(alertLevel == .overspeed ? Color.red : Color.white)
                            Text("km/h")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.7))
                        }

                        Spacer()

                        if payload.act == 1 {
                            VStack(alignment: .trailing, spacing: 0) {
                                Text("\(payload.eta)p")
                                    .font(.system(size: 16, weight: .bold, design: .rounded))
                                    .foregroundStyle(.green)
                                Text(formatBandDistance(payload.rem))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.75))
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 22)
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

    private static func currentTimeString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: Date())
    }
}
