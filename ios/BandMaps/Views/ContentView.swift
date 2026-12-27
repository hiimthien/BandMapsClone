import SwiftUI
import MapKit
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var locationManager: LocationManager
    @EnvironmentObject private var navService: MapNavigationService
    @EnvironmentObject private var speedService: SpeedLimitService
    @EnvironmentObject private var bandManager: MiBandManager
    @EnvironmentObject private var voiceService: VoiceGuidanceService
    @EnvironmentObject private var savedPlaces: SavedPlacesStore

    @State private var cameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009),
            latitudinalMeters: 2500,
            longitudinalMeters: 2500
        )
    )
    @State private var showSearchSheet = false
    @State private var showBandSettings = false
    @State private var showBandPreview = true
    @State private var showSpeedOverrideDialog = false
    @State private var incomingLinkBanner: String?
    @State private var detectedClipboardLink: String?
    @State private var lastPasteboardChangeCount: Int = -1
    @State private var isFollowingCamera: Bool = true
    @State private var lastSnapshotTime: Date = .distantPast
    @State private var lastSnapshotLocation: CLLocation?
    @State private var lastSnapshotHeading: Double = -999
    @State private var isRenderingSnapshot: Bool = false
    @State private var watchPanForwardMeters: Double = 0
    @State private var watchPanRightMeters: Double = 0
    @State private var watchPanResetTask: Task<Void, Never>?

    private var effectiveSpeedLimit: Int? {
        speedService.currentSpeedLimit?.limitKmh
    }

    private var isOverspeeding: Bool {
        guard let limit = effectiveSpeedLimit, limit > 0 else { return false }
        return Int(locationManager.speedKmh.rounded()) > (limit + bandManager.config.overspeedMarginKmh)
    }

    var body: some View {
        ZStack {
            // MARK: - Full-Screen Apple MapKit Canvas (Tap anywhere to pick POI or drop pin!)
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    UserAnnotation()

                    if let route = navService.activeRoute {
                        MapPolyline(route.polyline)
                            .stroke(Color.cyan.opacity(0.35), style: StrokeStyle(lineWidth: 14, lineCap: .round, lineJoin: .round))
                        MapPolyline(route.polyline)
                            .stroke(Color.cyan, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    }

                    if let dest = navService.selectedDestination {
                        Annotation(dest.name, coordinate: dest.coordinate) {
                            ZStack {
                                Circle()
                                    .fill(.red)
                                    .frame(width: 28, height: 28)
                                    .shadow(radius: 4)
                                Image(systemName: "flag.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                            }
                        }
                    }

                    ForEach(navService.poiResults) { poi in
                        Annotation(poi.name, coordinate: poi.coordinate) {
                            Button {
                                selectPlaceAndRoute(poi)
                            } label: {
                                Image(systemName: "mappin.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.orange)
                                    .background(Color.black.opacity(0.6), in: Circle())
                            }
                        }
                    }
                }
                .mapStyle(.standard(elevation: .realistic, emphasis: .automatic, pointsOfInterest: .all, showsTraffic: true))
                .mapControls {
                    MapCompass()
                    MapScaleView()
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { _ in
                            if navService.isNavigating && isFollowingCamera {
                                isFollowingCamera = false
                            }
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { _ in
                            if navService.isNavigating && isFollowingCamera {
                                isFollowingCamera = false
                            }
                        }
                )
                .onTapGesture { screenPoint in
                    guard !navService.isNavigating else { return }
                    if let coord = proxy.convert(screenPoint, from: .local) {
                        handleMapTap(at: coord)
                    }
                }
                .ignoresSafeArea()
            }

            // MARK: - Overlay Controls
            VStack(spacing: 0) {
                if navService.isNavigating {
                    activeTurnBanner
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                } else {
                    topBrowsingBar
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                }

                if let progress = bandManager.rpkInstallProgress {
                    VStack(spacing: 4) {
                        Text(bandManager.rpkInstallStatusText ?? "Đang tự cài BandMaps lên Mi Band 10...")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                        ProgressView(value: progress)
                            .tint(.cyan)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let clipLink = detectedClipboardLink {
                    HStack(spacing: 8) {
                        Button {
                            let link = clipLink
                            withAnimation { detectedClipboardLink = nil }
                            handleClipboardMapLink(link)
                        } label: {
                            Label("Nhận thấy link Google Maps — Bấm dẫn đường ngay!", systemImage: "location.magnifyingglass")
                                .font(.caption.bold())
                                .foregroundStyle(.black)
                        }
                        Button {
                            withAnimation { detectedClipboardLink = nil }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.black.opacity(0.65))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.green, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let banner = incomingLinkBanner {
                    Text(banner)
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.cyan.opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                // Middle-right Floating Mi Band 10 Live Capsule Mirror + Quick Buttons
                HStack(alignment: .bottom) {
                    speedometerWidget
                        .padding(.leading, 14)

                    Spacer()

                    VStack(alignment: .trailing, spacing: 10) {
                        if showBandPreview {
                            BandPreviewCapsuleView(
                                payload: bandManager.latestPayload,
                                liveMapImage: bandManager.liveMapSnapshotImage,
                                drawOverlayPuck: bandManager.watchSupportsLiveOverlay,
                                scale: 0.44
                            )
                                .onTapGesture {
                                    showBandSettings = true
                                }
                                .transition(.scale.combined(with: .opacity))
                        }

                        // Map Action Pills
                        HStack(spacing: 8) {
                            // Sunlight High-Contrast Toggle for Mi Band 10
                            Button {
                                bandManager.config.sunlightHighContrast.toggle()
                                if let loc = locationManager.currentLocation {
                                    handleLocationTick(loc)
                                }
                            } label: {
                                Image(systemName: bandManager.config.sunlightHighContrast ? "sun.max.fill" : "moon.fill")
                                    .font(.headline)
                                    .frame(width: 44, height: 44)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .foregroundStyle(bandManager.config.sunlightHighContrast ? Color.yellow : Color.white)
                            }

                            Button {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                                    showBandPreview.toggle()
                                }
                            } label: {
                                Image(systemName: showBandPreview ? "eye.slash.fill" : "applewatch")
                                    .font(.headline)
                                    .frame(width: 44, height: 44)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .foregroundStyle(.cyan)
                            }

                            Button {
                                recenterCamera()
                            } label: {
                                if navService.isNavigating && !isFollowingCamera {
                                    HStack(spacing: 5) {
                                        Image(systemName: "location.north.fill")
                                            .font(.subheadline.bold())
                                        Text("Về giữa")
                                            .font(.caption.bold())
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(height: 44)
                                    .background(Color.cyan, in: Capsule())
                                    .foregroundStyle(Color.black)
                                } else {
                                    Image(systemName: "location.north.fill")
                                        .font(.headline)
                                        .frame(width: 44, height: 44)
                                        .background(.ultraThinMaterial, in: Circle())
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 14)
                }
                .padding(.bottom, 12)

                // Bottom Sheet: Route Preview OR Active Nav Telemetry
                if navService.isNavigating {
                    activeNavigationFooter
                } else if !navService.availableRoutes.isEmpty {
                    routeSelectionCard
                }
            }
        }
        .sheet(isPresented: $showSearchSheet) {
            SearchSheetView { place in
                selectPlaceAndRoute(place)
            }
        }
        .sheet(isPresented: $showBandSettings) {
            BandConnectionView()
        }
        .confirmationDialog("Chọn giới hạn tốc độ thủ công", isPresented: $showSpeedOverrideDialog) {
            Button("Tự động (OSM / Ước tính VN)") { speedService.manualOverrideLimitKmh = nil }
            ForEach([30, 40, 50, 60, 80, 90, 100], id: \.self) { limit in
                Button("\(limit) km/h") { speedService.manualOverrideLimitKmh = limit }
            }
            Button("Hủy", role: .cancel) {}
        }
        .onOpenURL { url in
            handleIncomingDeepLink(url)
        }
        .onAppear {
            if lastPasteboardChangeCount < 0 {
                lastPasteboardChangeCount = UIPasteboard.general.changeCount
            }
            voiceService.isMuted = !bandManager.config.voiceGuidanceEnabled
            locationManager.requestPermissions()
            locationManager.startUpdating(backgroundEnabled: false)
            bandManager.onBandReadyForMap = {
                pushCurrentMapAndTelemetry(force: true)
            }
            bandManager.onBandMapCommand = { cmd in
                handleWatchMapCommand(cmd)
            }
        }
        .task(id: bandManager.isVelaAppReady) {
            UIApplication.shared.isIdleTimerDisabled = bandManager.isVelaAppReady
            guard bandManager.isVelaAppReady else { return }
            // Continuously mirror real Apple Maps 212x520 + telemetry to Mi Band 10 (2.2s navigating / 4s idle)
            pushCurrentMapAndTelemetry(force: true)
            while !Task.isCancelled && bandManager.isVelaAppReady {
                let sleepNs: UInt64 = navService.isNavigating ? 2_200_000_000 : 4_000_000_000
                try? await Task.sleep(nanoseconds: sleepNs)
                guard !Task.isCancelled && bandManager.isVelaAppReady else { break }
                pushCurrentMapAndTelemetry(force: false)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                checkClipboardForSharedMapLink()
            }
        }
        .onChange(of: locationManager.currentLocation) { _, newLoc in
            guard let loc = newLoc else { return }
            handleLocationTick(loc)
        }
        .onChange(of: locationManager.headingDegrees) { _, newHeading in
            guard bandManager.isVelaAppReady, let loc = locationManager.currentLocation else { return }
            var diff = abs(newHeading - lastSnapshotHeading).truncatingRemainder(dividingBy: 360)
            if diff > 180 { diff = 360 - diff }
            if diff >= 12 {
                captureAndStreamLiveMap(coordinate: loc.coordinate, heading: newHeading, force: false)
            }
        }
    }

    // MARK: - Top Browsing Bar

    private var topBrowsingBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    showSearchSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.cyan)
                        Text(navService.selectedDestination?.name ?? "Tìm điểm đến hoặc dán link Maps...")
                            .foregroundStyle(navService.selectedDestination == nil ? Color.secondary : Color.primary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }

                // Mi Band 10 Status Pill Button
                Button {
                    showBandSettings = true
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(bandStatusDotColor)
                            .frame(width: 9, height: 9)
                        Image(systemName: "applewatch")
                            .font(.subheadline.bold())
                        Text("Band 10")
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(.white)
                }
            }

            // Quick POI Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let home = savedPlaces.homePlace {
                        Button {
                            selectPlaceAndRoute(home.mapPlace)
                        } label: {
                            Label("Về nhà", systemImage: "house.fill")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Color.blue.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }

                    if let work = savedPlaces.workPlace {
                        Button {
                            selectPlaceAndRoute(work.mapPlace)
                        } label: {
                            Label("Công ty", systemImage: "briefcase.fill")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Color.purple.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }

                    ForEach(QuickPOICategory.vietnamDefaults) { cat in
                        Button {
                            let center = locationManager.currentLocation?.coordinate
                                ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)
                            Task {
                                await navService.searchQuickPOI(query: cat.query, near: center)
                            }
                        } label: {
                            Label(cat.title, systemImage: cat.icon)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                }
            }

            if let error = navService.routeErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: - Active Turn-by-Turn Top Banner

    private var activeTurnBanner: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(isOverspeeding ? Color.red : Color.cyan.opacity(0.22))
                        .frame(width: 60, height: 60)
                    Image(systemName: navService.currentManeuver.sfSymbolName)
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(isOverspeeding ? Color.white : Color.cyan)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(MapNavigationService.formatDistance(navService.distanceToNextTurnMeters))
                            .font(.system(size: 26, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                        if let exitNum = navService.roundaboutExitNumber {
                            Text("LỐI RA \(exitNum)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.orange, in: Capsule())
                                .foregroundStyle(.white)
                        } else if navService.currentManeuver != .straight {
                            Text(navService.currentManeuver.shortVietnameseLabel)
                                .font(.caption.bold())
                                .foregroundStyle(Color.cyan)
                        }
                        if locationManager.isSimulating {
                            Text("MÔ PHỎNG")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.purple, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }

                    Text(navService.nextRoadName.isEmpty ? navService.nextInstruction : navService.nextRoadName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)

                    if navService.isOffRoute {
                        Text("Đang tính lại lộ trình...")
                            .font(.caption2.bold())
                            .foregroundStyle(.orange)
                    }
                }

                Spacer()
            }
            .padding(14)
            .background(
                (isOverspeeding ? Color.red.opacity(0.92) : Color(red: 0.08, green: 0.11, blue: 0.16).opacity(0.94)),
                in: RoundedRectangle(cornerRadius: 22)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 12, y: 6)

            // Secondary "Then..." pill when another turn follows
            if let nextAfter = navService.nextAfterManeuver {
                HStack(spacing: 6) {
                    Text("Sau đó")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white.opacity(0.75))
                    Image(systemName: nextAfter.sfSymbolName)
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    Text(nextAfter.shortVietnameseLabel)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.78), in: Capsule())
            }
        }
    }

    // MARK: - Speedometer & Vietnam Speed Limit Sign

    private var speedometerWidget: some View {
        VStack(spacing: 8) {
            if let limit = effectiveSpeedLimit, limit > 0 {
                Button {
                    showSpeedOverrideDialog = true
                } label: {
                    ZStack {
                        Circle()
                            .fill(.white)
                            .frame(width: 56, height: 56)
                        Circle()
                            .stroke(.red, lineWidth: 6)
                            .frame(width: 56, height: 56)
                        Text("\(limit)")
                            .font(.system(size: 21, weight: .black, design: .rounded))
                            .foregroundStyle(.black)
                    }
                    .shadow(radius: 6)
                }
            }

            VStack(spacing: 0) {
                Text("\(Int(locationManager.speedKmh.rounded()))")
                    .font(.system(size: 26, weight: .black, design: .rounded))
                    .foregroundStyle(isOverspeeding ? Color.white : Color.cyan)
                Text("km/h")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.75))
            }
            .frame(width: 60, height: 56)
            .background(
                (isOverspeeding ? Color.red : Color.black.opacity(0.82)),
                in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(isOverspeeding ? Color.white : Color.white.opacity(0.18), lineWidth: 1.5)
            )
            .onTapGesture {
                showSpeedOverrideDialog = true
            }
        }
    }

    // MARK: - Route Preview Bottom Card

    private var routeSelectionCard: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(navService.selectedDestination?.name ?? "Tuyến đường")
                        .font(.headline)
                        .lineLimit(1)
                    if let route = navService.activeRoute {
                        Text("\(MapNavigationService.formatDuration(route.expectedTravelTime)) • \(MapNavigationService.formatDistance(route.distance))")
                            .font(.subheadline.bold())
                            .foregroundStyle(.cyan)
                    }
                }
                Spacer()

                if let dest = navService.selectedDestination {
                    Menu {
                        Button {
                            savedPlaces.toggleFavorite(dest)
                        } label: {
                            Label(savedPlaces.isFavorite(dest) ? "Bỏ yêu thích" : "Lưu yêu thích", systemImage: "star.fill")
                        }
                        Button {
                            savedPlaces.saveSpecial(dest, as: .home)
                        } label: {
                            Label("Đặt làm Nhà", systemImage: "house.fill")
                        }
                        Button {
                            savedPlaces.saveSpecial(dest, as: .work)
                        } label: {
                            Label("Đặt làm Công ty", systemImage: "briefcase.fill")
                        }
                    } label: {
                        Image(systemName: savedPlaces.isFavorite(dest) ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(.yellow)
                            .padding(.trailing, 4)
                    }
                }

                Button {
                    navService.clearSelection()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }

            // Alternate Routes Selector
            if navService.availableRoutes.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(navService.availableRoutes.enumerated()), id: \.offset) { index, route in
                            Button {
                                navService.selectRoute(at: index)
                                pushCurrentMapAndTelemetry(force: true)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Tuyến \(index + 1)")
                                        .font(.caption.bold())
                                    Text("\(MapNavigationService.formatDuration(route.expectedTravelTime)) • \(MapNavigationService.formatDistance(route.distance))")
                                        .font(.caption2)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    navService.selectedRouteIndex == index ? Color.cyan.opacity(0.25) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(navService.selectedRouteIndex == index ? Color.cyan : Color.clear, lineWidth: 1.5)
                                )
                            }
                            .foregroundStyle(.white)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    startRealNavigation()
                } label: {
                    Label("Bắt đầu & Gửi Band 10", systemImage: "location.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(.cyan, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.black)
                }

                Button {
                    startSimulatedNavigation()
                } label: {
                    Label("Chạy thử", systemImage: "play.fill")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .background(Color.purple.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: - Active Navigation Bottom Bar

    private var activeNavigationFooter: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(MapNavigationService.formatDuration(navService.remainingTimeSeconds))
                    .font(.title3.bold())
                    .foregroundStyle(.green)
                Text("Còn \(MapNavigationService.formatDistance(navService.remainingDistanceMeters)) • \(navService.routeProgressPercent)%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            // Quick Vietnamese Voice Mute/Unmute Toggle
            Button {
                voiceService.isMuted.toggle()
                bandManager.config.voiceGuidanceEnabled = !voiceService.isMuted
            } label: {
                Image(systemName: voiceService.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.headline)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .foregroundStyle(voiceService.isMuted ? Color.secondary : Color.cyan)
            }

            Button {
                showBandSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.headline)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .foregroundStyle(.white)
            }

            Button {
                stopAllNavigation()
            } label: {
                Text("Kết thúc")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(.red, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: - Actions & Navigation Loop

    private var bandStatusDotColor: Color {
        switch bandManager.connectionState {
        case .connected: return .green
        case .ancsOnly: return .cyan
        case .scanning, .connecting, .handshaking: return .orange
        case .disconnected, .bluetoothOff: return .red
        }
    }

    private func handleMapTap(at coordinate: CLLocationCoordinate2D) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        showTransientBanner("Đang chọn điểm trên bản đồ...")
        Task {
            let place = await navService.resolveCoordinate(coordinate)
            showTransientBanner("Đã chọn: \(place.name)")
            selectPlaceAndRoute(place)
        }
    }

    private func handleIncomingDeepLink(_ url: URL) {
        handleClipboardMapLink(url.absoluteString)
    }

    private func checkClipboardForSharedMapLink() {
        let currentCount = UIPasteboard.general.changeCount
        guard currentCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = currentCount
        guard let str = UIPasteboard.general.string,
              MapLinkParser.looksLikeMapLinkOrCoordinate(str) else { return }
        withAnimation {
            detectedClipboardLink = str
        }
    }

    private func handleClipboardMapLink(_ rawText: String) {
        let center = locationManager.currentLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)
        showTransientBanner("Đang phân tích vị trí từ Google Maps...")
        Task {
            let parsed = await MapLinkParser.parseInput(rawText)
            switch parsed {
            case .place(let place):
                showTransientBanner("Đã nhận điểm đến: \(place.name)")
                selectPlaceAndRoute(place)
            case .query(let q):
                showTransientBanner("Đang tìm: \(q)")
                if let resolved = await navService.resolveTextQuery(q, near: center) {
                    selectPlaceAndRoute(resolved)
                }
            case .unrecognized:
                break
            }
        }
    }

    private func showTransientBanner(_ message: String) {
        withAnimation { incomingLinkBanner = message }
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            withAnimation { incomingLinkBanner = nil }
        }
    }

    private func selectPlaceAndRoute(_ place: MapPlace) {
        savedPlaces.recordRecent(place)
        let origin = locationManager.currentLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)
        Task {
            await navService.calculateRoutes(from: origin, to: place)
            if let route = navService.activeRoute {
                let rect = route.polyline.boundingMapRect
                let padded = rect.insetBy(dx: -rect.size.width * 0.25, dy: -rect.size.height * 0.25)
                withAnimation {
                    cameraPosition = .rect(padded)
                }
                pushCurrentMapAndTelemetry(force: true)
            }
        }
    }

    private func startRealNavigation() {
        locationManager.stopSimulation()
        locationManager.startUpdating(backgroundEnabled: true)
        isFollowingCamera = true
        navService.startNavigation()
        if let dest = navService.selectedDestination, let route = navService.activeRoute {
            voiceService.announceRouteStart(
                destinationName: dest.name,
                durationText: MapNavigationService.formatDuration(route.expectedTravelTime),
                distanceText: MapNavigationService.formatDistance(route.distance)
            )
        }
        // Immediately push initial turn & mini-map to Mi Band 10 even while stationary at 0 km/h
        if let loc = locationManager.currentLocation {
            handleLocationTick(loc)
        } else if let firstCoord = navService.activeRouteCoordinates.first {
            handleLocationTick(CLLocation(latitude: firstCoord.latitude, longitude: firstCoord.longitude))
        }
        recenterCamera()
    }

    private func startSimulatedNavigation() {
        let coords = navService.activeRouteCoordinates
        guard coords.count >= 2 else { return }
        locationManager.startUpdating(backgroundEnabled: true)
        isFollowingCamera = true
        navService.startNavigation()
        if let dest = navService.selectedDestination, let route = navService.activeRoute {
            voiceService.announceRouteStart(
                destinationName: dest.name,
                durationText: MapNavigationService.formatDuration(route.expectedTravelTime),
                distanceText: MapNavigationService.formatDistance(route.distance)
            )
        }
        locationManager.startSimulation(along: coords, targetSpeedKmh: 48)
    }

    private func stopAllNavigation() {
        locationManager.stopSimulation()
        locationManager.stopBackgroundTracking()
        voiceService.deactivateAudioSession()
        navService.stopNavigation()
        bandManager.pushNavigationUpdate(
            isActive: false,
            maneuver: .straight,
            nextAfterManeuver: nil,
            routeProgressPercent: 0,
            distanceToTurnMeters: 0,
            remainingDistanceMeters: 0,
            remainingSeconds: 0,
            roadName: "Đã kết thúc",
            currentSpeedKmh: locationManager.speedKmh,
            speedLimitKmh: effectiveSpeedLimit,
            miniMapPoints: [],
            nextTurnPoint: nil
        )
    }

    private func recenterCamera() {
        isFollowingCamera = true
        guard let loc = locationManager.currentLocation else { return }
        withAnimation(.easeInOut(duration: 0.45)) {
            if navService.isNavigating {
                cameraPosition = .camera(
                    MapCamera(
                        centerCoordinate: loc.coordinate,
                        distance: 650,
                        heading: locationManager.headingDegrees,
                        pitch: 52
                    )
                )
            } else {
                cameraPosition = .region(
                    MKCoordinateRegion(
                        center: loc.coordinate,
                        latitudinalMeters: 1200,
                        longitudinalMeters: 1200
                    )
                )
            }
        }
    }

    private func handleLocationTick(_ location: CLLocation) {
        // 1. Update speed limit (OSM Overpass + VN road heuristic)
        speedService.updateIfNeeded(
            coordinate: location.coordinate,
            transportMode: navService.transportMode,
            roadNameHint: navService.nextRoadName
        )

        guard navService.isNavigating else { return }

        // 2. Advance turn-by-turn steps & auto-reroute if off-route
        navService.updateProgress(userLocation: location) {
            if let dest = navService.selectedDestination, !locationManager.isSimulating {
                voiceService.announceRerouting()
                Task {
                    await navService.calculateRoutes(from: location.coordinate, to: dest)
                }
            }
        }

        // 3. Vietnamese Voice Guidance (300m / 100m / 30m + roundabout exit + overspeed alerts)
        voiceService.evaluateTurnAnnouncement(
            stepIndex: navService.currentStepIndex,
            maneuver: navService.currentManeuver,
            roundaboutExit: navService.roundaboutExitNumber,
            distanceMeters: navService.distanceToNextTurnMeters,
            roadName: navService.nextRoadName
        )

        if isOverspeeding, let limit = effectiveSpeedLimit {
            voiceService.announceOverspeedIfNeeded(
                currentKmh: Int(locationManager.speedKmh.rounded()),
                limitKmh: limit
            )
        }

        // 4. Follow-heading 3D camera on iPhone 12 Pro (paused automatically whenever user pans/zooms map!)
        if scenePhase == .active && isFollowingCamera {
            cameraPosition = .camera(
                MapCamera(
                    centerCoordinate: location.coordinate,
                    distance: 580,
                    heading: locationManager.headingDegrees,
                    pitch: 54
                )
            )
        }

        // 5. Project heading-up route polyline only when iPhone mini-preview is visible in foreground
        let projected: MiniMapRenderer.ProjectionResult
        if scenePhase == .active && showBandPreview {
            let model = bandManager.config.bandModel
            projected = MiniMapRenderer.projectRoute(
                polyline: navService.activeRoute?.polyline,
                userLocation: location.coordinate,
                headingDegrees: locationManager.headingDegrees,
                nextTurnCoordinate: navService.nextTurnCoordinate(),
                canvasWidth: model.screenWidthPx,
                canvasHeight: model.miniMapHeightPx,
                viewRadiusMeters: Double(bandManager.config.miniMapZoomMeters)
            )
        } else {
            projected = MiniMapRenderer.ProjectionResult(points: [], nextTurnPoint: nil)
        }

        // 6. Push telemetry + real-time map glide & GPS puck coordinates to Mi Band 10 (~3 Hz over BLE!)
        bandManager.pushNavigationUpdate(
            isActive: true,
            maneuver: navService.currentManeuver,
            roundaboutExit: navService.roundaboutExitNumber,
            nextAfterManeuver: navService.nextAfterManeuver,
            routeProgressPercent: navService.routeProgressPercent,
            distanceToTurnMeters: navService.distanceToNextTurnMeters,
            remainingDistanceMeters: navService.remainingDistanceMeters,
            remainingSeconds: navService.remainingTimeSeconds,
            roadName: navService.nextRoadName.isEmpty ? navService.nextInstruction : navService.nextRoadName,
            currentSpeedKmh: locationManager.speedKmh,
            speedLimitKmh: effectiveSpeedLimit,
            miniMapPoints: projected.points,
            nextTurnPoint: projected.nextTurnPoint,
            currentCoordinate: location.coordinate
        )

        // 7. Stream fresh heading-up Apple Maps 212x520 RGBA PNG every ~1.6s when moving or turning!
        captureAndStreamLiveMap(
            coordinate: location.coordinate,
            heading: locationManager.headingDegrees,
            force: false
        )
    }

    private func pushCurrentMapAndTelemetry(force: Bool) {
        let coord = locationManager.currentLocation?.coordinate
            ?? navService.activeRouteCoordinates.first
            ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)
        let heading = locationManager.headingDegrees

        if navService.isNavigating {
            let model = bandManager.config.bandModel
            let projected = MiniMapRenderer.projectRoute(
                polyline: navService.activeRoute?.polyline,
                userLocation: coord,
                headingDegrees: heading,
                nextTurnCoordinate: navService.nextTurnCoordinate(),
                canvasWidth: model.screenWidthPx,
                canvasHeight: model.miniMapHeightPx,
                viewRadiusMeters: Double(bandManager.config.miniMapZoomMeters)
            )
            bandManager.pushNavigationUpdate(
                isActive: true,
                maneuver: navService.currentManeuver,
                roundaboutExit: navService.roundaboutExitNumber,
                nextAfterManeuver: navService.nextAfterManeuver,
                routeProgressPercent: navService.routeProgressPercent,
                distanceToTurnMeters: navService.distanceToNextTurnMeters,
                remainingDistanceMeters: navService.remainingDistanceMeters,
                remainingSeconds: navService.remainingTimeSeconds,
                roadName: navService.nextRoadName.isEmpty ? navService.nextInstruction : navService.nextRoadName,
                currentSpeedKmh: locationManager.speedKmh,
                speedLimitKmh: effectiveSpeedLimit,
                miniMapPoints: projected.points,
                nextTurnPoint: projected.nextTurnPoint,
                currentCoordinate: coord
            )
        } else {
            let label = navService.selectedDestination?.name ?? "Vị trí hiện tại"
            bandManager.pushNavigationUpdate(
                isActive: false,
                maneuver: .straight,
                nextAfterManeuver: nil,
                routeProgressPercent: 0,
                distanceToTurnMeters: 0,
                remainingDistanceMeters: navService.activeRoute?.distance ?? 0,
                remainingSeconds: navService.activeRoute?.expectedTravelTime ?? 0,
                roadName: label,
                currentSpeedKmh: locationManager.speedKmh,
                speedLimitKmh: effectiveSpeedLimit,
                miniMapPoints: [],
                nextTurnPoint: nil,
                currentCoordinate: coord
            )
        }

        captureAndStreamLiveMap(coordinate: coord, heading: heading, force: force)
    }

    private func captureAndStreamLiveMap(coordinate: CLLocationCoordinate2D, heading: Double, force: Bool) {
        guard !isRenderingSnapshot else { return }
        let now = Date()
        let minInterval: TimeInterval = force ? 0.35 : (navService.isNavigating ? 1.6 : 2.6)
        guard now.timeIntervalSince(lastSnapshotTime) >= minInterval else { return }

        // Responsive movement / heading gate (6m or 8 deg) so walking & city riding stay smoothly heading-up!
        if !force, let prevLoc = lastSnapshotLocation {
            let movedMeters = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                .distance(from: prevLoc)
            var headingDiff = abs(heading - lastSnapshotHeading).truncatingRemainder(dividingBy: 360)
            if headingDiff > 180 { headingDiff = 360 - headingDiff }
            if movedMeters < 6 && headingDiff < 8 && now.timeIntervalSince(lastSnapshotTime) < 12 {
                return
            }
        }

        isRenderingSnapshot = true
        lastSnapshotTime = now
        lastSnapshotLocation = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        lastSnapshotHeading = heading

        let poly = navService.activeRoute?.polyline
        let turnCoord = navService.nextTurnCoordinate()
        // Auto-zoom closer (210m) when approaching a roundabout or complex 5/6-way intersection so every branch is crystal clear!
        let approachingComplexTurn = navService.isNavigating &&
            (navService.currentManeuver == .roundabout || navService.distanceToNextTurnMeters <= 140)
        let zoomM = approachingComplexTurn
            ? 210.0
            : max(320, Double(bandManager.config.miniMapZoomMeters))
        let panFwd = watchPanForwardMeters
        let panRight = watchPanRightMeters
        let drawBakedPuck = !bandManager.watchSupportsLiveOverlay
        Task {
            defer { isRenderingSnapshot = false }
            if let snap = await MiniMapRenderer.renderLiveAppleMapSnapshot(
                polyline: poly,
                userLocation: coordinate,
                headingDegrees: heading,
                nextTurnCoordinate: turnCoord,
                zoomMeters: zoomM,
                panForwardMeters: panFwd,
                panRightMeters: panRight,
                drawBakedPuck: drawBakedPuck
            ) {
                bandManager.pushLiveMapSnapshotIfDue(snap, force: force)
            }
        }
    }

    private func handleWatchMapCommand(_ cmd: MiBandManager.WatchMapCommand) {
        switch cmd {
        case .pan(let dx, let dy):
            // Dragging finger DOWN on watch pans map UP (looks further ahead along route), just like Google/Apple Maps!
            watchPanForwardMeters = max(-1000, min(1400, watchPanForwardMeters + Double(dy) * 220))
            watchPanRightMeters = max(-1000, min(1000, watchPanRightMeters + Double(dx) * 180))
            watchPanResetTask?.cancel()
            watchPanResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
                watchPanForwardMeters = 0
                watchPanRightMeters = 0
                pushCurrentMapAndTelemetry(force: true)
            }
            pushCurrentMapAndTelemetry(force: true)

        case .center:
            watchPanResetTask?.cancel()
            watchPanForwardMeters = 0
            watchPanRightMeters = 0
            pushCurrentMapAndTelemetry(force: true)

        case .sync:
            pushCurrentMapAndTelemetry(force: true)
        }
    }
}
