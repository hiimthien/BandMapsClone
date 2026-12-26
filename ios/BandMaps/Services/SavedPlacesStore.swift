import Foundation
import CoreLocation

struct SavedPlaceItem: Identifiable, Codable, Equatable {
    let id: UUID
    var label: String
    var subtitle: String
    var latitude: Double
    var longitude: Double
    var category: Category

    enum Category: String, Codable {
        case home
        case work
        case favorite
        case recent
    }

    init(
        id: UUID = UUID(),
        label: String,
        subtitle: String,
        latitude: Double,
        longitude: Double,
        category: Category
    ) {
        self.id = id
        self.label = label
        self.subtitle = subtitle
        self.latitude = latitude
        self.longitude = longitude
        self.category = category
    }

    var mapPlace: MapPlace {
        MapPlace(
            name: label,
            subtitle: subtitle,
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        )
    }
}

@MainActor
final class SavedPlacesStore: ObservableObject {
    @Published var favorites: [SavedPlaceItem] = []
    @Published var recents: [SavedPlaceItem] = []

    private let favKey = "com.bandmaps.savedFavorites.v1"
    private let recentKey = "com.bandmaps.recentPlaces.v1"

    init() {
        load()
    }

    var homePlace: SavedPlaceItem? {
        favorites.first(where: { $0.category == .home })
    }

    var workPlace: SavedPlaceItem? {
        favorites.first(where: { $0.category == .work })
    }

    func saveSpecial(_ place: MapPlace, as category: SavedPlaceItem.Category) {
        favorites.removeAll(where: { $0.category == category })
        let title = category == .home ? "Nhà" : (category == .work ? "Công ty" : place.name)
        let item = SavedPlaceItem(
            label: title,
            subtitle: place.name + (place.subtitle.isEmpty ? "" : " • \(place.subtitle)"),
            latitude: place.coordinate.latitude,
            longitude: place.coordinate.longitude,
            category: category
        )
        favorites.insert(item, at: 0)
        persist()
    }

    func toggleFavorite(_ place: MapPlace) {
        if let idx = favorites.firstIndex(where: {
            $0.category == .favorite && $0.label == place.name
        }) {
            favorites.remove(at: idx)
        } else {
            let item = SavedPlaceItem(
                label: place.name,
                subtitle: place.subtitle,
                latitude: place.coordinate.latitude,
                longitude: place.coordinate.longitude,
                category: .favorite
            )
            favorites.append(item)
        }
        persist()
    }

    func isFavorite(_ place: MapPlace) -> Bool {
        favorites.contains(where: { $0.label == place.name })
    }

    func recordRecent(_ place: MapPlace) {
        recents.removeAll(where: { $0.label == place.name })
        let item = SavedPlaceItem(
            label: place.name,
            subtitle: place.subtitle,
            latitude: place.coordinate.latitude,
            longitude: place.coordinate.longitude,
            category: .recent
        )
        recents.insert(item, at: 0)
        if recents.count > 10 {
            recents.removeLast(recents.count - 10)
        }
        persist()
    }

    func removeFavorite(id: UUID) {
        favorites.removeAll(where: { $0.id == id })
        persist()
    }

    func clearRecents() {
        recents.removeAll()
        persist()
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: favKey),
           let decoded = try? JSONDecoder().decode([SavedPlaceItem].self, from: data) {
            favorites = decoded
        }
        if let data = UserDefaults.standard.data(forKey: recentKey),
           let decoded = try? JSONDecoder().decode([SavedPlaceItem].self, from: data) {
            recents = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(data, forKey: favKey)
        }
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: recentKey)
        }
    }
}
