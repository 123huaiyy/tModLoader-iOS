import Foundation

// Bidirectional Bridge between tModLoader-iOS and LiveContainer LCModHub.
// Discovers <LC_ROOT>/Documents/LCModHub/ when running inside LiveContainer and syncs installed Workshop metadata.

final class TMLLCModHubBridge {
    static let shared = TMLLCModHubBridge()
    private init() {}

    func discoverHostLCModHubURL(gameDocsURL: URL) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let lcHome = ProcessInfo.processInfo.environment["LC_HOME_PATH"], !lcHome.isEmpty {
            candidates.append(URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/LCModHub", isDirectory: true))
        }

        let path = gameDocsURL.standardizedFileURL.path
        if let range = path.range(of: "/Data/Application/") {
            let lcDocsPrefix = String(path[..<range.lowerBound])
            candidates.append(URL(fileURLWithPath: lcDocsPrefix).appendingPathComponent("LCModHub", isDirectory: true))
        }

        var cur = gameDocsURL.deletingLastPathComponent()
        for _ in 0..<5 {
            candidates.append(cur.appendingPathComponent("LCModHub", isDirectory: true))
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }

        for cand in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cand.path, isDirectory: &isDir), isDir.boolValue {
                if fm.fileExists(atPath: cand.appendingPathComponent("Downloads").path) ||
                   fm.fileExists(atPath: cand.appendingPathComponent("settings.json").path) {
                    return cand
                }
            }
        }
        return nil
    }

    func pendingLCModHubDownloads(gameDocsURL: URL) -> [URL] {
        guard let hostDir = discoverHostLCModHubURL(gameDocsURL: gameDocsURL) else { return [] }
        let dlDir = hostDir.appendingPathComponent("Downloads", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dlDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let exts: Set<String> = ["tmod", "zip", "rar", "7z", "tar", "gz", "tgz"]
        return items.filter { exts.contains($0.pathExtension.lowercased()) }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    func recordWorkshopInstall(
        gameDocsURL: URL,
        workshopId: UInt64,
        title: String,
        modNames: [String],
        previewImageUrl: String?
    ) {
        let metaURL = gameDocsURL.appendingPathComponent(".tml_installed_meta.json")
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: metaURL),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = parsed
        }
        var items = (root["workshopItems"] as? [String: Any]) ?? [:]
        items["\(workshopId)"] = [
            "id": workshopId,
            "title": title,
            "mods": modNames,
            "previewImageUrl": previewImageUrl ?? "",
            "updatedAt": Int64(Date().timeIntervalSince1970)
        ]
        root["workshopItems"] = items
        root["updatedAt"] = Int64(Date().timeIntervalSince1970)
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: metaURL, options: .atomic)
        }
    }
}
