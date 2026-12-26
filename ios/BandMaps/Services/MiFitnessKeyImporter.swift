import Foundation
import SQLite3

/// Extracts Xiaomi Smart Band 9/10 `encryptKey` (32-char AuthKey) and `phone_id`
/// directly from iOS Files -> "On My iPhone" -> "Mi Fitness"
/// (supports `MHWCahe/.../manifest.sqlite`, `LocalDeviceListManager`, binary plists / `NSKeyedArchiver`, JSON, and logs).
enum MiFitnessKeyImporter {
    struct ExtractedCredentials {
        let authKeyHex: String
        let phoneId: String?
        let deviceHint: String?
        let sourceFilename: String
    }

    struct ScanReport {
        let credentials: ExtractedCredentials?
        let scannedFileCount: Int
    }

    static func scanWithReport(urls: [URL]) -> ScanReport {
        var fileURLs: [URL] = []
        var activeScopes: [URL] = []

        for url in urls {
            if url.startAccessingSecurityScopedResource() {
                activeScopes.append(url)
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: []
                ) {
                    for case let child as URL in enumerator {
                        let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        if vals?.isRegularFile == true {
                            let size = vals?.fileSize ?? 0
                            if size > 0 && size < 35_000_000 {
                                fileURLs.append(child)
                            }
                        }
                    }
                }
            } else {
                fileURLs.append(url)
            }
        }

        defer {
            for scoped in activeScopes {
                scoped.stopAccessingSecurityScopedResource()
            }
        }

        // Prioritize the exact known Mi Fitness iOS key containers first!
        fileURLs.sort { priorityScore($0) > priorityScore($1) }

        for fileURL in fileURLs {
            if let creds = inspectFile(fileURL) {
                return ScanReport(credentials: creds, scannedFileCount: fileURLs.count)
            }
        }
        return ScanReport(credentials: nil, scannedFileCount: fileURLs.count)
    }

    private static func priorityScore(_ url: URL) -> Int {
        let p = url.path.lowercased()
        if p.contains("virtualdevice_registerlist") || p.contains("manifest.sqlite") { return 100 }
        if p.contains("localdevicelist") { return 90 }
        if p.contains("mhwcahe") { return 85 }
        if p.contains("deviceconfig") { return 70 }
        if p.contains("database") && (p.hasSuffix(".db") || p.hasSuffix(".sqlite")) { return 60 }
        if p.contains("miwdatalog") { return 50 }
        return 10
    }

    private static func inspectFile(_ fileURL: URL) -> ExtractedCredentials? {
        let name = fileURL.lastPathComponent
        let ext = fileURL.pathExtension.lowercased()

        // 1. SQLite database inspection (reads every TEXT and BLOB cell, including embedded bplist00!)
        if ext == "sqlite" || ext == "db" || ext == "sqlite3" || isSQLiteFile(fileURL) {
            if let found = inspectSQLite(fileURL) {
                return found
            }
        }

        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return nil
        }

        // 2. Direct Binary or XML Property List (including NSKeyedArchiver)
        if let found = inspectPlistData(data, sourceName: name) {
            return found
        }

        // 3. Embedded `bplist00` chunks inside arbitrary container files
        if let found = inspectEmbeddedBplists(in: data, sourceName: name) {
            return found
        }

        // 4. Text / JSON / Log pattern matching
        return inspectRawTextData(data, sourceName: name)
    }

    // MARK: - SQLite3 Reader (handles MHWCahe/.../VirtualDevice_registerList/manifest.sqlite)

    private static func isSQLiteFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 16), header.count == 16 else { return false }
        return String(data: header, encoding: .ascii) == "SQLite format 3\0"
    }

    private static func inspectSQLite(_ fileURL: URL) -> ExtractedCredentials? {
        // Copy to temp directory if needed so SQLite can open cleanly even under iOS sandbox read-only locks
        let tempDir = FileManager.default.temporaryDirectory
        let tempCopy = tempDir.appendingPathComponent("bandmaps_scan_\(UUID().uuidString).sqlite")
        let targetPath: String
        if (try? FileManager.default.copyItem(at: fileURL, to: tempCopy)) != nil {
            targetPath = tempCopy.path
        } else {
            targetPath = fileURL.path
        }
        defer { try? FileManager.default.removeItem(at: tempCopy) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(targetPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        defer { sqlite3_close(db) }

        // List all tables
        var tableNames: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table';", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    tableNames.append(String(cString: cStr))
                }
            }
        }
        sqlite3_finalize(stmt)

        let sourceName = fileURL.lastPathComponent

        for table in tableNames {
            let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
            var qStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT * FROM \"\(escaped)\" LIMIT 300;", -1, &qStmt, nil) == SQLITE_OK else {
                continue
            }
            defer { sqlite3_finalize(qStmt) }

            let colCount = sqlite3_column_count(qStmt)
            while sqlite3_step(qStmt) == SQLITE_ROW {
                for col in 0..<colCount {
                    let colType = sqlite3_column_type(qStmt, col)
                    if colType == SQLITE_BLOB {
                        if let ptr = sqlite3_column_blob(qStmt, col) {
                            let len = Int(sqlite3_column_bytes(qStmt, col))
                            if len > 8 {
                                let blob = Data(bytes: ptr, count: len)
                                if let creds = inspectPlistData(blob, sourceName: sourceName)
                                    ?? inspectEmbeddedBplists(in: blob, sourceName: sourceName)
                                    ?? inspectRawTextData(blob, sourceName: sourceName) {
                                    return creds
                                }
                            }
                        }
                    } else if colType == SQLITE_TEXT {
                        if let cStr = sqlite3_column_text(qStmt, col) {
                            let str = String(cString: cStr)
                            if let creds = inspectRawText(str, sourceName: sourceName) {
                                return creds
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    // MARK: - PropertyList / NSKeyedArchiver Decoder

    private static func inspectPlistData(_ data: Data, sourceName: String) -> ExtractedCredentials? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return nil
        }

        // First: walk standard Dictionary/Array structure
        var foundKey: String?
        var foundPhoneId: String?
        var foundModel: String?

        walkPlistObject(plist, foundKey: &foundKey, foundPhoneId: &foundPhoneId, foundModel: &foundModel)

        if let key = foundKey {
            return ExtractedCredentials(
                authKeyHex: key,
                phoneId: foundPhoneId,
                deviceHint: foundModel,
                sourceFilename: sourceName
            )
        }

        // Second: NSKeyedArchiver `$objects` array inspection (used heavily by Mi Fitness iOS!)
        if let dict = plist as? [String: Any],
           let objects = dict["$objects"] as? [Any] {
            if let creds = extractFromKeyedArchiverObjects(objects, sourceName: sourceName) {
                return creds
            }
        }

        return nil
    }

    private static func walkPlistObject(
        _ obj: Any,
        foundKey: inout String?,
        foundPhoneId: inout String?,
        foundModel: inout String?
    ) {
        if let dict = obj as? [String: Any] {
            for (k, v) in dict {
                let lower = k.lowercased()
                if foundKey == nil && (lower == "encryptkey" || lower == "encrypt_key" || lower == "authkey" || lower == "auth_key" || lower == "bindkey" || lower == "token") {
                    if let hex = extract32Hex(from: v) {
                        foundKey = hex
                    }
                } else if foundPhoneId == nil && (lower == "phoneid" || lower == "phone_id" || lower == "deviceid" || lower == "did") {
                    if let s = v as? String, !s.isEmpty {
                        foundPhoneId = s
                    }
                } else if foundModel == nil && (lower == "model" || lower == "name" || lower == "devicename") {
                    if let s = v as? String, !s.isEmpty {
                        foundModel = s
                    }
                }

                // Recursively inspect nested values (or nested bplist Data blobs!)
                if let nestedData = v as? Data, nestedData.count > 16 {
                    if let nestedPlist = try? PropertyListSerialization.propertyList(from: nestedData, options: [], format: nil) {
                        walkPlistObject(nestedPlist, foundKey: &foundKey, foundPhoneId: &foundPhoneId, foundModel: &foundModel)
                    } else if let str = String(data: nestedData, encoding: .utf8),
                              let rawCreds = inspectRawText(str, sourceName: "") {
                        if foundKey == nil { foundKey = rawCreds.authKeyHex }
                        if foundPhoneId == nil { foundPhoneId = rawCreds.phoneId }
                    }
                } else {
                    walkPlistObject(v, foundKey: &foundKey, foundPhoneId: &foundPhoneId, foundModel: &foundModel)
                }
            }
        } else if let arr = obj as? [Any] {
            for item in arr {
                walkPlistObject(item, foundKey: &foundKey, foundPhoneId: &foundPhoneId, foundModel: &foundModel)
            }
        }
    }

    private static func extractFromKeyedArchiverObjects(_ objects: [Any], sourceName: String) -> ExtractedCredentials? {
        var hasEncryptKeyField = false
        var hexCandidates: [String] = []
        var modelHint: String?
        var phoneIdHint: String?

        for obj in objects {
            if let str = obj as? String {
                let lower = str.lowercased()
                if lower.contains("encryptkey") || lower.contains("encrypt_key") || lower.contains("bindkey") || lower == "token" {
                    hasEncryptKeyField = true
                }
                if lower.contains("band") || lower.contains("miwear") || lower.contains("xiaomi") {
                    modelHint = modelHint ?? str
                }
                if isStrict32Hex(str) {
                    hexCandidates.append(str.lowercased())
                }
                if let raw = inspectRawText(str, sourceName: sourceName) {
                    return raw
                }
            } else if let dict = obj as? [String: Any] {
                // Check NS.keys / NS.objects pair mappings inside NSKeyedArchiver NSDictionary
                if let keys = dict["NS.keys"] as? [Any],
                   let values = dict["NS.objects"] as? [Any],
                   keys.count == values.count {
                    for i in 0..<keys.count {
                        if let kStr = resolveArchiverUID(keys[i], in: objects) as? String {
                            let kl = kStr.lowercased()
                            if kl == "encryptkey" || kl == "encrypt_key" || kl == "authkey" || kl == "token" || kl == "bindkey" {
                                if let val = resolveArchiverUID(values[i], in: objects),
                                   let hex = extract32Hex(from: val) {
                                    return ExtractedCredentials(
                                        authKeyHex: hex,
                                        phoneId: phoneIdHint,
                                        deviceHint: modelHint,
                                        sourceFilename: sourceName
                                    )
                                }
                            } else if kl == "phoneid" || kl == "phone_id" || kl == "did" {
                                if let val = resolveArchiverUID(values[i], in: objects) as? String {
                                    phoneIdHint = val
                                }
                            }
                        }
                    }
                }
                // Check direct archived ivars like `encryptKey` -> CFKeyedArchiverUID
                for (k, v) in dict {
                    let kl = k.lowercased()
                    if kl.contains("encryptkey") || kl.contains("encrypt_key") || kl == "token" || kl == "authkey" {
                        if let resolved = resolveArchiverUID(v, in: objects),
                           let hex = extract32Hex(from: resolved) {
                            return ExtractedCredentials(
                                authKeyHex: hex,
                                phoneId: phoneIdHint,
                                deviceHint: modelHint,
                                sourceFilename: sourceName
                            )
                        }
                    }
                }
            }
        }

        // If archive explicitly references encryptKey/token and has a 32-hex candidate string
        if hasEncryptKeyField, let firstHex = hexCandidates.first {
            return ExtractedCredentials(
                authKeyHex: firstHex,
                phoneId: phoneIdHint,
                deviceHint: modelHint,
                sourceFilename: sourceName
            )
        }
        return nil
    }

    private static func resolveArchiverUID(_ value: Any, in objects: [Any]) -> Any? {
        // CFKeyedArchiverUID formats as `{"CF$UID": Int}` or prints `value = N`
        if let dict = value as? [String: Any], let uid = dict["CF$UID"] as? Int, objects.indices.contains(uid) {
            return objects[uid]
        }
        let desc = String(describing: value)
        if let match = firstRegexGroup(pattern: #"value\s*=\s*(\d+)"#, in: desc),
           let idx = Int(match), objects.indices.contains(idx) {
            return objects[idx]
        }
        return value
    }

    // MARK: - Embedded bplist00 Scanner

    private static func inspectEmbeddedBplists(in data: Data, sourceName: String) -> ExtractedCredentials? {
        let magic = Data("bplist00".utf8)
        var searchStart = data.startIndex
        var attempts = 0
        while attempts < 12,
              let range = data.range(of: magic, options: [], in: searchStart..<data.endIndex) {
            attempts += 1
            let slice = data.subdata(in: range.lowerBound..<data.endIndex)
            if let creds = inspectPlistData(slice, sourceName: sourceName) {
                return creds
            }
            searchStart = range.upperBound
        }
        return nil
    }

    // MARK: - Raw Text / JSON / Log Scanner

    private static func inspectRawTextData(_ data: Data, sourceName: String) -> ExtractedCredentials? {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return inspectRawText(text, sourceName: sourceName)
    }

    private static func inspectRawText(_ text: String, sourceName: String) -> ExtractedCredentials? {
        guard !text.isEmpty else { return nil }

        let keyPatterns = [
            #""encrypt_key"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""encryptKey"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""authKey"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""token"\s*:\s*"([0-9a-fA-F]{32})""#,
            #"encryptKey[^0-9a-fA-F]{1,40}([0-9a-fA-F]{32})"#,
            #"encrypt_key[^0-9a-fA-F]{1,40}([0-9a-fA-F]{32})"#,
            #"auth_key[^0-9a-fA-F]{1,40}([0-9a-fA-F]{32})"#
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
            deviceHint: nil,
            sourceFilename: sourceName
        )
    }

    // MARK: - Hex Helpers

    private static func extract32Hex(from value: Any) -> String? {
        if let str = value as? String {
            let cleaned = str.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isStrict32Hex(cleaned) { return cleaned.lowercased() }
        } else if let data = value as? Data, data.count == 16 {
            return data.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    private static func isStrict32Hex(_ s: String) -> Bool {
        guard s.count == 32 else { return false }
        return s.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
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
