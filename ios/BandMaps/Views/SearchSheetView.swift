import SwiftUI
import MapKit
import UIKit

struct SearchSheetView: View {
    @EnvironmentObject private var navService: MapNavigationService
    @EnvironmentObject private var locationManager: LocationManager
    @EnvironmentObject private var savedPlaces: SavedPlacesStore
    @EnvironmentObject private var bandManager: MiBandManager
    @Environment(\.dismiss) private var dismiss

    let onSelectPlace: (MapPlace) -> Void

    @FocusState private var isSearchFocused: Bool
    @State private var pasteStatusMessage: String?
    @State private var isResolvingLink = false

    private var trimmedQuery: String {
        navService.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private let quickSamples: [MapPlace] = [
        MapPlace(name: "Chợ Bến Thành", subtitle: "Quận 1, TP. Hồ Chí Minh", coordinate: CLLocationCoordinate2D(latitude: 10.7725, longitude: 106.6980)),
        MapPlace(name: "Hồ Hoàn Kiếm", subtitle: "Hoàn Kiếm, Hà Nội", coordinate: CLLocationCoordinate2D(latitude: 21.0285, longitude: 105.8542)),
        MapPlace(name: "Cầu Rồng", subtitle: "Hải Châu, Đà Nẵng", coordinate: CLLocationCoordinate2D(latitude: 16.0611, longitude: 108.2276))
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Search Input + Paste Map Link Button
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Tìm địa điểm hoặc dán link Google Maps...", text: $navService.searchQuery)
                            .focused($isSearchFocused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .onSubmit {
                                handleSubmitInput(navService.searchQuery)
                            }
                        if !navService.searchQuery.isEmpty {
                            Button {
                                navService.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))

                    Button {
                        pasteFromClipboard()
                    } label: {
                        if isResolvingLink {
                            ProgressView()
                                .frame(width: 44, height: 44)
                                .background(Color.cyan.opacity(0.2), in: RoundedRectangle(cornerRadius: 14))
                        } else {
                            Image(systemName: "doc.on.clipboard.fill")
                                .font(.headline)
                                .foregroundStyle(.cyan)
                                .frame(width: 44, height: 44)
                                .background(Color.cyan.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                    .accessibilityLabel("Dán link Google Maps hoặc Apple Maps")
                }
                .padding(.horizontal)

                if let msg = pasteStatusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }

                // Transport Mode Picker
                Picker("Phương tiện", selection: $navService.transportMode) {
                    ForEach(TransportMode.allCases) { mode in
                        Label(mode.rawValue, systemImage: mode.sfSymbolName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                // Home & Work 1-Tap Pills + Quick POI Chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if let home = savedPlaces.homePlace {
                            Button {
                                chooseAndDismiss(home.mapPlace)
                            } label: {
                                Label("Nhà", systemImage: "house.fill")
                                    .font(.subheadline.weight(.bold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color.blue.opacity(0.28), in: Capsule())
                            }
                            .tint(.cyan)
                        }

                        if let work = savedPlaces.workPlace {
                            Button {
                                chooseAndDismiss(work.mapPlace)
                            } label: {
                                Label("Công ty", systemImage: "briefcase.fill")
                                    .font(.subheadline.weight(.bold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color.purple.opacity(0.28), in: Capsule())
                            }
                            .tint(.purple)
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
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(Color(.secondarySystemBackground), in: Capsule())
                            }
                            .tint(.white)
                        }
                    }
                    .padding(.horizontal)
                }

                // Results List
                List {
                    // 1-Tap Google Maps Jump Helper whenever user types a place Apple Maps might miss
                    if trimmedQuery.count >= 2 {
                        Section {
                            Button {
                                openInGoogleMaps(query: trimmedQuery)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "map.fill")
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Tìm \"\(trimmedQuery)\" trên Google Maps")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("Tìm xong bấm Chia sẻ → Sao chép liên kết rồi quay lại BandMaps (tự nhận link!)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.up.right.square")
                                        .foregroundStyle(.cyan)
                                }
                            }
                        }
                    }

                    if !navService.extendedResults.isEmpty || navService.isSearchingExtended {
                        Section {
                            if navService.isSearchingExtended && navService.extendedResults.isEmpty {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Đang dò thêm địa chỉ hẻm / xã Việt Nam...")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ForEach(navService.extendedResults) { place in
                                Button {
                                    chooseAndDismiss(place)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(place.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(place.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        } header: {
                            Text("Kết quả mở rộng Việt Nam (OSM / Goong / Google)")
                        }
                    }

                    if !navService.searchCompletions.isEmpty {
                        Section("Gợi ý Apple Maps") {
                            ForEach(navService.searchCompletions, id: \.self) { completion in
                                Button {
                                    Task {
                                        if let place = await navService.resolveCompletion(completion) {
                                            chooseAndDismiss(place)
                                        }
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(completion.title)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if !completion.subtitle.isEmpty {
                                            Text(completion.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }

                    if !navService.poiResults.isEmpty {
                        Section("Địa điểm lân cận") {
                            ForEach(navService.poiResults) { place in
                                Button {
                                    chooseAndDismiss(place)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(place.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(place.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    if !savedPlaces.favorites.isEmpty {
                        Section("Địa điểm đã lưu") {
                            ForEach(savedPlaces.favorites) { fav in
                                Button {
                                    chooseAndDismiss(fav.mapPlace)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: iconForSaved(fav.category))
                                            .foregroundStyle(.yellow)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(fav.label)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(fav.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .swipeActions {
                                    Button("Xóa", role: .destructive) {
                                        savedPlaces.removeFavorite(id: fav.id)
                                    }
                                }
                            }
                        }
                    }

                    if !savedPlaces.recents.isEmpty {
                        Section {
                            ForEach(savedPlaces.recents) { item in
                                Button {
                                    chooseAndDismiss(item.mapPlace)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.label)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text(item.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("Tìm kiếm gần đây")
                                Spacer()
                                Button("Xóa") { savedPlaces.clearRecents() }
                                    .font(.caption)
                            }
                        }
                    }

                    Section("Điểm đến mẫu tại Việt Nam") {
                        ForEach(quickSamples) { sample in
                            Button {
                                chooseAndDismiss(sample)
                            } label: {
                                HStack {
                                    Image(systemName: "mappin.circle.fill")
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(sample.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(sample.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Chọn điểm đến")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
            .onAppear {
                isSearchFocused = true
                if let loc = locationManager.currentLocation?.coordinate {
                    navService.updateSearchRegion(center: loc)
                }
            }
            .onChange(of: navService.searchQuery) { _, newValue in
                let center = locationManager.currentLocation?.coordinate
                    ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)
                navService.scheduleExtendedSearch(
                    query: newValue,
                    near: center,
                    goongApiKey: bandManager.config.goongApiKey,
                    googleApiKey: bandManager.config.googlePlacesApiKey
                )
            }
        }
    }

    private func openInGoogleMaps(query: String) {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        if let appURL = URL(string: "comgooglemaps://?q=\(encoded)"),
           UIApplication.shared.canOpenURL(appURL) {
            UIApplication.shared.open(appURL)
        } else if let webURL = URL(string: "https://www.google.com/maps/search/?api=1&query=\(encoded)") {
            UIApplication.shared.open(webURL)
        }
    }

    private func chooseAndDismiss(_ place: MapPlace) {
        savedPlaces.recordRecent(place)
        onSelectPlace(place)
        dismiss()
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            pasteStatusMessage = "Bộ nhớ tạm đang trống. Hãy sao chép link từ Google Maps hoặc Apple Maps trước."
            return
        }
        handleSubmitInput(text)
    }

    private func handleSubmitInput(_ text: String) {
        pasteStatusMessage = nil
        isResolvingLink = true
        let center = locationManager.currentLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 10.7769, longitude: 106.7009)

        Task {
            defer { isResolvingLink = false }
            let result = await MapLinkParser.parseInput(text)
            switch result {
            case .place(let place):
                chooseAndDismiss(place)
            case .query(let q):
                if let resolved = await navService.resolveTextQuery(q, near: center) {
                    chooseAndDismiss(resolved)
                } else {
                    pasteStatusMessage = "Không tìm thấy địa điểm từ nội dung đã nhập."
                }
            case .unrecognized:
                pasteStatusMessage = "Không nhận diện được link bản đồ hoặc tọa độ."
            }
        }
    }

    private func iconForSaved(_ category: SavedPlaceItem.Category) -> String {
        switch category {
        case .home: return "house.fill"
        case .work: return "briefcase.fill"
        case .favorite: return "star.fill"
        case .recent: return "clock"
        }
    }
}
