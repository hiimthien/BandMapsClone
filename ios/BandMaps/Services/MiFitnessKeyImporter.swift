import Foundation
import SQLite3

/// Extracts ALL candidate Xiaomi Smart Band 9/10 `encryptKey`s from iOS Files -> "On My iPhone" -> "Mi Fitness".
/// Properly handles YYKVStorage (`VirtualDevice_registerList/manifest.sqlite` + `-wal`/`-shm` + external `data/<filename>`),
/// `NSKeyedArchiver` (`bplist00`), `LocalDeviceListManager`, JSON, and logs.
enum MiFitnessKeyImporter {
    struct ExtractedKey: Equatable {
        let authKeyHex: String
        let deviceName: String?
        let mac: String?
        let sourceFilename: String
    }

    struct ScanReport {
        let keys: [ExtractedKey]
        let scannedFileCount: Int
        let diagnostics: String
    }

    static func scanAll(urls: [URL]) -> ScanReport {
        var activeScopes: [URL] = []
        var manifests: [URL] = []
        var otherFiles: [URL] = []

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
                        guard vals?.isRegularFile == true else { continue }
                        let size = vals?.fileSize ?? 0
                        guard size > 0 && size < 35_000_000 else { continue }
                        if child.lastPathComponent == "manifest.sqlite" {
                            manifests.append(child)
                        } else {
                            otherFiles.append(child)
                        }
                    }
                }
            } else {
                if url.lastPathComponent == "manifest.sqlite" {
                    manifests.append(url)
                } else {
                    otherFiles.append(url)
                }
            }
        }

        defer {
            for scoped in activeScopes {
                scoped.stopAccessingSecurityScopedResource()
            }
        }

        var collected: [ExtractedKey] = []
        var notes: [String] = []

        func appendUnique(_ key: ExtractedKey) {
            if !collected.contains(where: { $0.authKeyHex == key.authKeyHex }) {
                collected.append(key)
            }
        }

        // 1. Prioritize VirtualDevice_registerList/manifest.sqlite (YYKVStorage with -wal/-shm + data/<filename>)
        manifests.sort {
            let a = $0.path.lowercased().contains("virtualdevice_registerlist") ? 1 : 0
            let b = $1.path.lowercased().contains("virtualdevice_registerlist") ? 1 : 0
            return a > b
        }
        for manifest in manifests {
            let (found, note) = readYYKVManifest(manifest)
            if !note.isEmpty { notes.append(note) }
            for k in found { appendUnique(k) }
        }

        // 2. Also scan LocalDeviceListManager, MHWCahe data blobs, and other files for any newer/additional keys
        otherFiles.sort { priorityScore($0) > priorityScore($1) }
        for fileURL in otherFiles {
            guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { continue }
            let name = fileURL.lastPathComponent
            for k in parsePlistOrJSONKeys(data, sourceName: name) {
                appendUnique(k)
            }
            for k in parseRawTextKeys(data, sourceName: name) {
                appendUnique(k)
            }
        }

        // Put keys that explicitly match "Band 10" or have a MAC suffix first
        collected.sort { lhs, rhs in
            let lScore = (lhs.mac != nil ? 2 : 0) + ((lhs.deviceName?.lowercased().contains("band 10") == true) ? 4 : 0)
            let rScore = (rhs.mac != nil ? 2 : 0) + ((rhs.deviceName?.lowercased().contains("band 10") == true) ? 4 : 0)
            return lScore > rScore
        }

        return ScanReport(
            keys: collected,
            scannedFileCount: manifests.count + otherFiles.count,
            diagnostics: notes.joined(separator: " | ")
        )
    }

    private static func priorityScore(_ url: URL) -> Int {
        let p = url.path.lowercased()
        if p.contains("virtualdevice_registerlist") { return 100 }
        if p.contains("localdevicelist") { return 90 }
        if p.contains("mhwcahe") { return 85 }
        if p.contains("deviceconfig") { return 70 }
        if p.contains("miwdatalog") { return 50 }
        return 10
    }

    // MARK: - YYKVStorage Manifest Reader (copies manifest.sqlite + -wal + -shm + reads data/<filename>)

    private static func readYYKVManifest(_ manifest: URL) -> ([ExtractedKey], String) {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("bandmaps_yykv_\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return ([], "mkdir fail")
        }
        defer { try? fm.removeItem(at: workDir) }

        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: manifest.path + suffix)
            if fm.fileExists(atPath: src.path) {
                try? fm.copyItem(at: src, to: workDir.appendingPathComponent("manifest.sqlite" + suffix))
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open(workDir.appendingPathComponent("manifest.sqlite").path, &db) == SQLITE_OK, let db else {
            return ([], "open sqlite fail")
        }
        defer { sqlite3_close(db) }

        var keys: [ExtractedKey] = []
        var stmt: OpaquePointer?
        let sql = "SELECT key, inline_data, filename FROM manifest;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return ([], "no manifest table")
        }
        defer { sqlite3_finalize(stmt) }

        let parentDir = manifest.deletingLastPathComponent()
        var rowCount = 0

        while sqlite3_step(stmt) == SQLITE_ROW {
            rowCount += 1
            let entryKey = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "?"
            var blob = Data()
            if sqlite3_column_type(stmt, 1) == SQLITE_BLOB,
               let ptr = sqlite3_column_blob(stmt, 1) {
                let len = Int(sqlite3_column_bytes(stmt, 1))
                if len > 0 { blob = Data(bytes: ptr, count: len) }
            }
            if blob.isEmpty,
               let fnPtr = sqlite3_column_text(stmt, 2) {
                let filename = String(cString: fnPtr)
                if !filename.isEmpty {
                    let externalFile = parentDir.appendingPathComponent("data").appendingPathComponent(filename)
                    if let extData = try? Data(contentsOf: externalFile) {
                        blob = extData
                    }
                }
            }
            guard !blob.isEmpty else { continue }
            let found = parsePlistOrJSONKeys(blob, sourceName: "manifest(\(entryKey))")
            for k in found where !keys.contains(where: { $0.authKeyHex == k.authKeyHex }) {
                keys.append(k)
            }
        }

        return (keys, "manifest rows=\(rowCount), keys=\(keys.count)")
    }

    // MARK: - NSKeyedArchiver / Binary Plist / JSON Parser

    private static func parsePlistOrJSONKeys(_ blob: Data, sourceName: String) -> [ExtractedKey] {
        let root: Any? = (try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil))
            ?? (try? JSONSerialization.jsonObject(with: blob, options: []))
        guard let root else { return [] }

        let objects = (root as? [String: Any])?["$objects"] as? [Any]

        func deref(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if let objects, let idx = uidIndex(value) {
                guard objects.indices.contains(idx), (objects[idx] as? String) != "$null" else { return nil }
                return objects[idx]
            }
            return value
        }

        func text(_ value: Any?) -> String? {
            switch deref(value) {
            case let s as String:
                return s
            case let d as Data:
                return d.map { String(format: "%02x", $0) }.joined()
            case let wrapped as [String: Any]:
                return text(wrapped["NS.string"]) ?? text(wrapped["NS.bytes"]) ?? text(wrapped["NS.data"])
            default:
                return nil
            }
        }

        var dictionaries: [[String: Any]] = []
        if let objects {
            for case let obj as [String: Any] in objects {
                if let names = obj["NS.keys"] as? [Any], let values = obj["NS.objects"] as? [Any] {
                    var dict: [String: Any] = [:]
                    for (n, v) in zip(names, values) {
                        if let kName = text(n) { dict[kName] = v }
                    }
                    dictionaries.append(dict)
                } else {
                    dictionaries.append(obj)
                }
            }
        } else {
            func walk(_ node: Any) {
                if let dict = node as? [String: Any] {
                    dictionaries.append(dict)
                    dict.values.forEach(walk)
                } else if let list = node as? [Any] {
                    list.forEach(walk)
                }
            }
            walk(root)
        }

        var keys: [ExtractedKey] = []
        for dict in dictionaries {
            guard let field = dict.keys.first(where: {
                let norm = $0.lowercased().replacingOccurrences(of: "_", with: "")
                return norm == "encryptkey" || norm == "authkey" || norm == "bindkey"
            }),
            var hex = text(dict[field])?.lowercased() else {
                continue
            }
            if hex.hasPrefix("0x") { hex.removeFirst(2) }
            hex = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isStrict32Hex(hex) else { continue }

            let name = text(dict["name"]) ?? text(dict["deviceName"]) ?? text(dict["model"])
            let mac = text(dict["mac"]) ?? text(dict["randomMac"]) ?? text(dict["bleMac"])
            let entry = ExtractedKey(authKeyHex: hex, deviceName: name, mac: mac, sourceFilename: sourceName)
            if !keys.contains(where: { $0.authKeyHex == hex }) {
                keys.append(entry)
            }
        }
        return keys
    }

    private static func uidIndex(_ value: Any) -> Int? {
        if let dict = value as? [String: Any], let uid = dict["CF$UID"] as? Int {
            return uid
        }
        let desc = String(describing: value)
        guard desc.contains("CFKeyedArchiverUID"),
              let range = desc.range(of: #"value = (\d+)"#, options: .regularExpression) else {
            return nil
        }
        return Int(desc[range].dropFirst("value = ".count))
    }

    private static func parseRawTextKeys(_ data: Data, sourceName: String) -> [ExtractedKey] {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        guard !text.isEmpty else { return [] }
        let patterns = [
            #""encrypt_key"\s*:\s*"([0-9a-fA-F]{32})""#,
            #""encryptKey"\s*:\s*"([0-9a-fA-F]{32})""#,
            #"encryptKey[^0-9a-fA-F]{1,32}([0-9a-fA-F]{32})"#
        ]
        var out: [ExtractedKey] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text))
            for m in matches where m.numberOfRanges >= 2 {
                if let r = Range(m.range(at: 1), in: text) {
                    let hex = String(text[r]).lowercased()
                    if !out.contains(where: { $0.authKeyHex == hex }) {
                        out.append(ExtractedKey(authKeyHex: hex, deviceName: nil, mac: nil, sourceFilename: sourceName))
                    }
                }
            }
        }
        return out
    }

    private static func isStrict32Hex(_ s: String) -> Bool {
        guard s.count == 32 else { return false }
        return s.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
    }
}
