import Foundation

/// Scans exported files or folders from iOS Files -> "On My iPhone" -> "Mi Fitness"
/// to automatically extract Xiaomi Smart Band 10 `encryptKey` (32-char AuthKey) and `phone_id`.
enum MiFitnessKeyImporter {
    struct ExtractedCredentials {
        let authKeyHex: String
        let phoneId: String?
        let sourceFilename: String
    }

    static func scan(urls: [URL]) -> ExtractedCredentials? {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let found = scanDirectory(url) {
                    return found
                }
            } else {
                if let found = scanSingleFile(url) {
                    return found
                }
            }
        }
        return nil
    }

    private static func scanDirectory(_ directoryURL: URL) -> ExtractedCredentials? {
        guard let enumerator = FileManager.default.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            // Skip huge binary media blobs (> 25 MB)
            guard size > 0 && size < 25_000_000 else { continue }
            if let found = scanSingleFile(fileURL) {
                return found
            }
        }
        return nil
    }

    private static func scanSingleFile(_ fileURL: URL) -> ExtractedCredentials? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        // Decode lossily as UTF-8 / Latin-1 so even SQLite DBs containing JSON strings are searchable
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        guard !text.isEmpty else { return nil }

        // Patterns seen in Mi Fitness iOS SQLite/JSON/log exports
        let keyPatterns = [
            #""encrypt_key"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""encryptKey"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""token"\s*:\s*"([0-9a-fA-F]{32})""#,
            #"encryptKey[=:\s]+([0-9a-fA-F]{32})"#,
            #"auth_key[=:\s"]+([0-9a-fA-F]{32})"#
        ]

        var matchedKey: String?
        for pattern in keyPatterns {
            if let key = firstRegexGroup(pattern: pattern, in: text) {
                matchedKey = key.lowercased()
                break
            }
        }

        guard let authKey = matchedKey else { return nil }

        let phoneIdPatterns = [
            #""phone_id"\s*:\s*"([^"]{4,64})""#,
            #""phoneId"\s*:\s*"([^"]{4,64})""#,
            #""device_id"\s*:\s*"([^"]{4,64})""#
        ]

        var matchedPhoneId: String?
        for pattern in phoneIdPatterns {
            if let pid = firstRegexGroup(pattern: pattern, in: text) {
                matchedPhoneId = pid
                break
            }
        }

        return ExtractedCredentials(
            authKeyHex: authKey,
            phoneId: matchedPhoneId,
            sourceFilename: fileURL.lastPathComponent
        )
    }

    private static func firstRegexGroup(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let groupRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[groupRange])
    }
}
