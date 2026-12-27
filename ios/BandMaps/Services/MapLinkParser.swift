import Foundation
import CoreLocation
import MapKit

/// Parses shared Google Maps / Apple Maps URLs, short links (`maps.app.goo.gl`),
/// `bandmaps://` deep links, and raw `lat, lng` coordinates into a `MapPlace`.
enum MapLinkParser {
    enum ParseResult {
        case place(MapPlace)
        case query(String)
        case unrecognized
    }

    /// Quick synchronous check to detect if clipboard contains a Google/Apple Maps URL or raw lat,lng pair.
    static func looksLikeMapLinkOrCoordinate(_ rawInput: String) -> Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 1200 else { return false }
        if extractLatLngPair(from: trimmed) != nil { return true }
        let lower = trimmed.lowercased()
        return lower.contains("maps.app.goo.gl")
            || lower.contains("goo.gl/maps")
            || lower.contains("google.com/maps")
            || lower.contains("maps.google.")
            || lower.contains("maps.apple.com")
            || lower.contains("bandmaps://")
    }

    static func parseInput(_ rawInput: String) async -> ParseResult {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unrecognized }

        // 1. Direct "lat, lng" coordinate input (e.g. "10.7725, 106.6980")
        if let coord = extractLatLngPair(from: trimmed) {
            return .place(MapPlace(
                name: String(format: "Tọa độ %.5f, %.5f", coord.latitude, coord.longitude),
                subtitle: "Vị trí từ tọa độ",
                coordinate: coord
            ))
        }

        // 2. Find first URL inside pasted text (Google Maps share text often includes address + URL)
        let candidateURLString = extractFirstURL(from: trimmed) ?? trimmed
        guard let initialURL = URL(string: candidateURLString) else {
            return .query(trimmed)
        }

        // Handle bandmaps://navigate?url=... or bandmaps://navigate?lat=...&lng=...&name=...
        if initialURL.scheme?.lowercased() == "bandmaps" {
            return await parseBandMapsDeepLink(initialURL)
        }

        // 3. Follow Google Maps / Apple Maps short links (maps.app.goo.gl, goo.gl/maps) & inspect HTML fallback
        var resolvedURL = initialURL
        var htmlBody: String? = nil
        if let host = initialURL.host?.lowercased(),
           host.contains("goo.gl") || host.contains("g.co") || host.contains("google.") {
            let fetched = await fetchRedirectAndBody(initialURL)
            if let finalURL = fetched.url { resolvedURL = finalURL }
            htmlBody = fetched.html
        }

        let urlResult = parseResolvedMapURL(resolvedURL, originalText: trimmed)
        if case .place = urlResult {
            return urlResult
        }

        // 4. Fallback: extract exact pin coordinates & og:title from Google Maps mobile HTML wrapper
        if let html = htmlBody, let htmlPlace = parseCoordinatesFromHTML(html, fallbackTitle: trimmed) {
            return .place(htmlPlace)
        }

        return urlResult
    }

    static func parseBandMapsDeepLink(_ url: URL) async -> ParseResult {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .unrecognized
        }
        let items = components.queryItems ?? []
        if let nested = items.first(where: { $0.name == "url" || $0.name == "text" })?.value {
            return await parseInput(nested)
        }
        if let latStr = items.first(where: { $0.name == "lat" })?.value,
           let lngStr = items.first(where: { $0.name == "lng" || $0.name == "lon" })?.value,
           let lat = Double(latStr), let lng = Double(lngStr),
           isValidCoordinate(lat: lat, lng: lng) {
            let name = items.first(where: { $0.name == "name" || $0.name == "q" })?.value ?? "Điểm chia sẻ"
            return .place(MapPlace(
                name: name,
                subtitle: "Nhận từ liên kết chia sẻ",
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lng)
            ))
        }
        if let query = items.first(where: { $0.name == "q" || $0.name == "query" })?.value, !query.isEmpty {
            return .query(query)
        }
        return .unrecognized
    }

    private static func parseResolvedMapURL(_ url: URL, originalText: String) -> ParseResult {
        let fullString = url.absoluteString
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []

        // Extract friendly title if present in /place/<Name>/ or ?q=<Name>
        let placeLabel = extractPlaceName(from: url, queryItems: queryItems) ?? "Điểm từ bản đồ"

        // Pattern A: Google Maps `!3d<lat>!4d<lng>` (exact pin coordinate, highest accuracy!)
        if let pinCoord = matchRegexPair(pattern: #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#, in: fullString) {
            return .place(MapPlace(name: placeLabel, subtitle: "Nhập từ Google Maps", coordinate: pinCoord))
        }

        // Pattern B: Query parameters `ll`, `daddr`, `q`, `query`, `center`, `sll`
        for paramName in ["ll", "daddr", "q", "query", "center", "sll"] {
            if let value = queryItems.first(where: { $0.name == paramName })?.value,
               let coord = extractLatLngPair(from: value) {
                return .place(MapPlace(
                    name: placeLabel,
                    subtitle: url.host?.contains("apple") == true ? "Nhập từ Apple Maps" : "Nhập từ Google Maps",
                    coordinate: coord
                ))
            }
        }

        // Pattern C: Google Maps `/@<lat>,<lng>,<zoom>z`
        if let atCoord = matchRegexPair(pattern: #"/@(-?\d+\.\d+),(-?\d+\.\d+)"#, in: fullString) {
            return .place(MapPlace(name: placeLabel, subtitle: "Nhập từ Google Maps", coordinate: atCoord))
        }

        // Pattern D: Fallback to text query (e.g. ?q=Cho+Ben+Thanh or ?address=...)
        if let q = queryItems.first(where: { $0.name == "q" || $0.name == "query" || $0.name == "address" || $0.name == "daddr" })?.value,
           !q.isEmpty {
            return .query(q)
        }

        if placeLabel != "Điểm từ bản đồ" {
            return .query(placeLabel)
        }

        return .query(originalText)
    }

    private static func fetchRedirectAndBody(_ shortURL: URL) async -> (url: URL?, html: String?) {
        var request = URLRequest(url: shortURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let capped = data.prefix(160_000)
            let html = String(data: capped, encoding: .utf8) ?? String(data: capped, encoding: .isoLatin1)
            return (response.url, html)
        } catch {
            return (nil, nil)
        }
    }

    private static func parseCoordinatesFromHTML(_ html: String, fallbackTitle: String) -> MapPlace? {
        let patterns = [
            #"!3d(-?\d{1,2}\.\d{4,})!4d(-?\d{1,3}\.\d{4,})"#,
            #"center=(-?\d{1,2}\.\d{4,})(?:%2C|,)(-?\d{1,3}\.\d{4,})"#,
            #"ll=(-?\d{1,2}\.\d{4,})(?:%2C|,)(-?\d{1,3}\.\d{4,})"#,
            #"/@(-?\d{1,2}\.\d{4,}),(-?\d{1,3}\.\d{4,})"#
        ]
        var foundCoord: CLLocationCoordinate2D? = nil
        for pattern in patterns {
            if let coord = matchRegexPair(pattern: pattern, in: html) {
                foundCoord = coord
                break
            }
        }
        guard let coord = foundCoord else { return nil }

        // Try reading friendly place title from <meta property="og:title" content="...">
        var title = "Điểm từ Google Maps"
        if let regex = try? NSRegularExpression(pattern: #"property="og:title"\s+content="([^"]+)""#),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           match.numberOfRanges >= 2,
           let r = Range(match.range(at: 1), in: html) {
            let rawTitle = String(html[r])
                .replacingOccurrences(of: " · Google Maps", with: "")
                .replacingOccurrences(of: " - Google Maps", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawTitle.isEmpty && rawTitle.lowercased() != "google maps" {
                title = rawTitle
            }
        } else if !fallbackTitle.lowercased().hasPrefix("http") {
            let firstLine = fallbackTitle.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !firstLine.isEmpty && firstLine.count <= 60 {
                title = firstLine
            }
        }

        return MapPlace(name: title, subtitle: "Nhập từ Google Maps", coordinate: coord)
    }

    private static func extractPlaceName(from url: URL, queryItems: [URLQueryItem]) -> String? {
        if let q = queryItems.first(where: { $0.name == "q" || $0.name == "name" })?.value,
           extractLatLngPair(from: q) == nil, !q.isEmpty {
            return q.replacingOccurrences(of: "+", with: " ")
        }
        let pathParts = url.pathComponents
        if let placeIdx = pathParts.firstIndex(of: "place"), placeIdx + 1 < pathParts.count {
            let raw = pathParts[placeIdx + 1]
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? pathParts[placeIdx + 1]
            if !raw.isEmpty { return raw }
        }
        return nil
    }

    private static func extractFirstURL(from text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.firstMatch(in: text, options: [], range: range)?.url?.absoluteString
    }

    private static func extractLatLngPair(from text: String) -> CLLocationCoordinate2D? {
        matchRegexPair(pattern: #"(-?\d{1,2}\.\d{3,})\s*,\s*(-?\d{1,3}\.\d{3,})"#, in: text)
    }

    private static func matchRegexPair(pattern: String, in text: String) -> CLLocationCoordinate2D? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 3,
              let r1 = Range(match.range(at: 1), in: text),
              let r2 = Range(match.range(at: 2), in: text),
              let lat = Double(text[r1]),
              let lng = Double(text[r2]),
              isValidCoordinate(lat: lat, lng: lng) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    private static func isValidCoordinate(lat: Double, lng: Double) -> Bool {
        (-90...90).contains(lat) && (-180...180).contains(lng) && !(lat == 0 && lng == 0)
    }
}
