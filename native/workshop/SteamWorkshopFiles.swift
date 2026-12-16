// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//  Steam Workshop, the parts without UI (docs/STEAM_WORKSHOP.md): Workshop
//  items as Steam's PublishedFile service describes them, the requests the
//  Workshop page sends over the app's own Steam connection, and Valve's
//  on-disk layout for installed items (steamapps/workshop/content/<app>/<item>
//  and the appworkshop_<app>.acf record), which Valve's client in a Madeira
//  Dock session and the game's ISteamUGC calls read.
//  Foundation only (tests/host/check-steam-workshop.py compiles and runs it).
//

import Foundation

/// One Workshop item (PublishedFileDetails).
struct SteamWorkshopItem: Identifiable, Hashable, Codable, Sendable {
    private struct Child {
        var id: UInt64 = 0
        var order: UInt32 = 0
    }

    var id: UInt64
    var appID: UInt32 = 0
    var result: UInt32 = 0
    var creator: UInt64 = 0
    var title = ""
    var summary = ""
    var previewURL = ""
    /// Older items are one file at a URL; current ones are a manifest of the
    /// app's Workshop depot (`content`, Steam's hcontent_file).
    var fileURL = ""
    var fileName = ""
    var fileSize: UInt64 = 0
    var content: UInt64 = 0
    var timeCreated: UInt32 = 0
    var timeUpdated: UInt32 = 0
    var fileType: UInt32 = 0
    var banned = false
    var banReason = ""
    var subscriptions: UInt32 = 0
    var numChildren: UInt32 = 0
    var votesUp: UInt32 = 0
    var votesDown: UInt32 = 0
    var voteScore: Float = 0
    var description: String?
    var publicCommentCount: Int?
    var childIDs: [UInt64]?

    /// EWorkshopFileType: Community (0), Microtransaction (1) and Game managed
    /// (15) items are content a game loads; collections, guides, art and
    /// videos are not.
    var isContent: Bool { [0, 1, 15].contains(fileType) }
    var isCollection: Bool { fileType == 2 }
    /// Steam answered for the item (result 1) and it has files to fetch.
    var downloadable: Bool { result == 1 && !banned && isContent && (content != 0 || !fileURL.isEmpty) }
    var storeURL: URL? { URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(id)") }
    var commentsURL: URL? { URL(string: "https://steamcommunity.com/sharedfiles/filedetails/comments/\(id)") }
    var normalizedPreviewURL: URL? {
        let trimmed = previewURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") {
            return URL(string: "https://" + trimmed.dropFirst("http://".count))
        }
        return URL(string: trimmed)
    }
    var totalVotes: UInt32 { votesUp &+ votesDown }
    var hasHighNegativeRatio: Bool {
        totalVotes >= 5 && (Double(votesDown) / Double(totalVotes)) >= 0.30
    }

    /// Decodes PublishedFileDetails (steammessages_publishedfile). Wire types
    /// are taken as they come: a field in an unexpected encoding is skipped.
    static func parse(_ data: Data) throws -> SteamWorkshopItem {
        var item = SteamWorkshopItem(id: 0)
        var children: [Child] = []
        var decoder = ProtobufDecoder(data)
        while let tag = try decoder.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, .varint): item.result = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (2, .varint): item.id = try decoder.readVarint()
            case (2, .fixed64): item.id = try decoder.readFixed64()
            case (3, .fixed64): item.creator = try decoder.readFixed64()
            case (3, .varint): item.creator = try decoder.readVarint()
            case (5, .varint): item.appID = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (7, .lengthDelimited): item.fileName = text(try decoder.readBytes(), limit: 260)
            case (8, .varint): item.fileSize = try decoder.readVarint()
            case (10, .lengthDelimited): item.fileURL = text(try decoder.readBytes(), limit: 2048)
            case (11, .lengthDelimited): item.previewURL = text(try decoder.readBytes(), limit: 2048)
            case (14, .fixed64): item.content = try decoder.readFixed64()
            case (14, .varint): item.content = try decoder.readVarint()
            case (16, .lengthDelimited): item.title = text(try decoder.readBytes(), limit: 200)
            case (17, .lengthDelimited): item.description = text(try decoder.readBytes(), limit: 8_000)
            case (18, .lengthDelimited): item.summary = text(try decoder.readBytes(), limit: 600)
            case (19, .varint): item.timeCreated = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (20, .varint): item.timeUpdated = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (27, .varint): item.publicCommentCount = max(0, Int(Int32(truncatingIfNeeded: try decoder.readVarint())))
            case (28, .varint): item.banned = try decoder.readVarint() != 0
            case (29, .lengthDelimited): item.banReason = text(try decoder.readBytes(), limit: 500)
            case (34, .varint): item.fileType = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (36, .varint): item.subscriptions = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (49, .varint): item.numChildren = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (53, .lengthDelimited): children.append(try child(try decoder.readBytes()))
            case (55, .lengthDelimited):
                let votes = try voteData(try decoder.readBytes())
                item.voteScore = votes.score
                item.votesUp = votes.up
                item.votesDown = votes.down
            default: try decoder.skip(wireType: tag.wireType)
            }
        }
        if item.title.isEmpty { item.title = "Item \(item.id)" }
        if !children.isEmpty {
            var seen: Set<UInt64> = [0, item.id]
            item.childIDs = children.sorted { $0.order < $1.order }.map(\.id).filter { seen.insert($0).inserted }
        }
        return item
    }

    private static func voteData(_ data: Data) throws -> (score: Float, up: UInt32, down: UInt32) {
        var score: Float = 0
        var up: UInt32 = 0
        var down: UInt32 = 0
        var decoder = ProtobufDecoder(data)
        while let tag = try decoder.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, .fixed32): score = Float(bitPattern: try decoder.readFixed32())
            case (2, .varint): up = UInt32(truncatingIfNeeded: try decoder.readVarint())
            case (3, .varint): down = UInt32(truncatingIfNeeded: try decoder.readVarint())
            default: try decoder.skip(wireType: tag.wireType)
            }
        }
        return (score, up, down)
    }

    private static func child(_ data: Data) throws -> Child {
        var child = Child()
        var decoder = ProtobufDecoder(data)
        while let tag = try decoder.readTag() {
            switch (tag.fieldNumber, tag.wireType) {
            case (1, .varint): child.id = try decoder.readVarint()
            case (2, .varint): child.order = UInt32(truncatingIfNeeded: try decoder.readVarint())
            default: try decoder.skip(wireType: tag.wireType)
            }
        }
        return child
    }

    private static func text(_ data: Data, limit: Int) -> String {
        let value = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(value.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\n" }.prefix(limit).map(Character.init))
    }
}

/// A page of items and how many Steam has in all.
struct SteamWorkshopPage: Equatable, Sendable {
    var total = 0
    var items: [SteamWorkshopItem] = []
}

/// Steam publishes DLC requirements on the item page separately from the
/// PublishedFile children. Read only the store links in the Required DLC block.
struct SteamWorkshopDLC: Identifiable, Equatable, Sendable {
    let id: UInt32
    let title: String

    var storeURL: URL? { URL(string: "https://store.steampowered.com/app/\(id)/") }

    static func read(_ html: String) -> [Self]? {
        guard html.contains("class=\"workshopItemTitle\"") else { return nil }
        let pattern = #"<span class="requiredDLCName">\s*<a href="https://store\.steampowered\.com/app/(\d+)[^"<>]*">([^<>]+)</a>\s*</span>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        var seen = Set<UInt32>()
        let items: [Self] = regex.matches(in: html, range: range).compactMap { match in
            guard let idRange = Range(match.range(at: 1), in: html), let id = UInt32(html[idRange]),
                  let titleRange = Range(match.range(at: 2), in: html), seen.insert(id).inserted else { return nil }
            let title = html[titleRange].replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#039;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(id: id, title: title)
        }
        return items.isEmpty && html.contains("class=\"requiredDLCName\"") ? nil : items
    }
}

/// Request bodies and response readers for Steam's PublishedFile service.
/// Field numbers are Valve's (steammessages_publishedfile.steamclient.proto).
enum SteamWorkshopRequests {
    /// What Browse lists.
    enum Order: String, CaseIterable, Identifiable, Sendable {
        case trend, subscribed, recent, search
        var id: String { rawValue }
        var label: String {
            switch self {
            case .trend: return "Popular this week"
            case .subscribed: return "Most subscribed"
            case .recent: return "Most recent"
            case .search: return "Search"
            }
        }
        /// EPublishedFileQueryType.
        var queryType: UInt32 {
            switch self {
            case .trend: return 3
            case .subscribed: return 9
            case .recent: return 1
            case .search: return 12
            }
        }
    }

    static let pageSize: UInt32 = 30
    static let subscribedPageSize: UInt32 = 100
    /// Steam's subscription list (EUCMListType subscribed).
    static let subscribedList: UInt32 = 1

    /// PublishedFile.GetUserFiles: the account's subscribed items for one app.
    static func subscribed(steamID: UInt64, appID: UInt32, page: UInt32) -> Data {
        var request = ProtobufEncoder()
        request.writeFixed64(fieldNumber: 1, value: steamID)              // steamid
        request.writeUInt32(fieldNumber: 2, value: appID)                 // appid
        request.writeUInt32(fieldNumber: 4, value: max(page, 1))          // page
        request.writeUInt32(fieldNumber: 5, value: subscribedPageSize)    // numperpage
        request.writeString(fieldNumber: 6, value: "mysubscriptions")     // type
        request.writeBool(fieldNumber: 19, value: true)                   // return_vote_data
        request.writeBool(fieldNumber: 24, value: true)                   // return_short_description
        request.writeBool(fieldNumber: 32, value: true)                   // strip_description_bbcode
        return request.data
    }

    /// PublishedFile.QueryFiles: one page of an app's items.
    static func query(appID: UInt32, order: Order, text: String, page: UInt32) -> Data {
        var request = ProtobufEncoder()
        request.writeUInt32(fieldNumber: 1, value: order.queryType)       // query_type
        request.writeUInt32(fieldNumber: 2, value: max(page, 1))          // page
        request.writeUInt32(fieldNumber: 3, value: pageSize)              // numperpage
        request.writeUInt32(fieldNumber: 5, value: appID)                 // appid
        if order == .search {
            request.writeString(fieldNumber: 11, value: String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))
        }
        if order == .trend { request.writeUInt32(fieldNumber: 14, value: 7) }   // days
        request.writeBool(fieldNumber: 17, value: true)                   // return_vote_data
        request.writeBool(fieldNumber: 22, value: true)                   // return_short_description
        request.writeBool(fieldNumber: 37, value: true)                   // return_details
        request.writeBool(fieldNumber: 38, value: true)                   // strip_description_bbcode
        return request.data
    }

    /// PublishedFile.GetDetails: items by ID (installed items that are no longer subscribed).
    static func details(appID: UInt32, ids: [UInt64], full: Bool = false) -> Data {
        var request = ProtobufEncoder()
        for id in ids.prefix(100) { request.writeFixed64(fieldNumber: 1, value: id) }   // publishedfileids
        if full { request.writeBool(fieldNumber: 4, value: true) }       // includechildren
        request.writeBool(fieldNumber: 6, value: true)                    // includevotes
        request.writeBool(fieldNumber: 8, value: !full)                   // short_description
        request.writeUInt32(fieldNumber: 14, value: appID)                // appid
        request.writeBool(fieldNumber: 15, value: true)                   // strip_description_bbcode
        return request.data
    }

    /// PublishedFile.Subscribe / Unsubscribe.
    static func subscription(itemID: UInt64, appID: UInt32) -> Data {
        var request = ProtobufEncoder()
        request.writeUInt64(fieldNumber: 1, value: itemID)                // publishedfileid
        request.writeUInt32(fieldNumber: 2, value: subscribedList)        // list_type
        request.writeInt32(fieldNumber: 3, value: Int32(bitPattern: appID)) // appid
        request.writeBool(fieldNumber: 4, value: true)                    // notify_client
        return request.data
    }

    /// The response's total and its PublishedFileDetails, which sit at
    /// `itemsField` (GetUserFiles 3, QueryFiles 2, GetDetails 1).
    static func page(_ data: Data, itemsField: UInt32, totalField: UInt32? = 1) throws -> SteamWorkshopPage {
        var page = SteamWorkshopPage()
        var decoder = ProtobufDecoder(data)
        while let tag = try decoder.readTag() {
            if tag.fieldNumber == itemsField, tag.wireType == .lengthDelimited {
                let item = try SteamWorkshopItem.parse(try decoder.readBytes())
                if item.id != 0, page.items.count < 1000 { page.items.append(item) }
            } else if tag.fieldNumber == totalField, tag.wireType == .varint {
                page.total = Int(truncatingIfNeeded: min(try decoder.readVarint(), 1_000_000))
            } else {
                try decoder.skip(wireType: tag.wireType)
            }
        }
        return page
    }
}

/// Valve's record of an app's installed Workshop items:
/// steamapps/workshop/appworkshop_<app>.acf. Valve's client reads it to know
/// which items are on disk and current; entries it wrote itself are kept.
struct SteamWorkshopRecord: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var installed = false
        var size: UInt64 = 0
        var timeUpdated: UInt32 = 0
        var manifest: UInt64 = 0
        var timeTouched: UInt32 = 0
        var subscribedBy: UInt32 = 0
    }
    var appID: UInt32
    var entries: [UInt64: Entry] = [:]
    var timeLastAppRan: UInt32 = 0
    var lastBuildID: UInt32 = 0

    var installed: [UInt64: Entry] { entries.filter(\.value.installed) }

    static func workshopFolder(_ steamApps: URL) -> URL { steamApps.appendingPathComponent("workshop", isDirectory: true) }
    static func url(appID: UInt32, steamApps: URL) -> URL {
        workshopFolder(steamApps).appendingPathComponent("appworkshop_\(appID).acf")
    }
    /// Where Valve's client keeps one item's files.
    static func itemFolder(appID: UInt32, itemID: UInt64, steamApps: URL) -> URL {
        workshopFolder(steamApps).appendingPathComponent("content/\(appID)/\(itemID)", isDirectory: true)
    }
    /// Madeira's resume journal for one item, apart from Valve's own downloads folder.
    static func journalFolder(appID: UInt32, itemID: UInt64, steamApps: URL) -> URL {
        workshopFolder(steamApps).appendingPathComponent("downloads/madeira/\(appID)_\(itemID)", isDirectory: true)
    }

    /// The record on disk, or an empty one. A record that does not read keeps
    /// nothing (Valve's client rebuilds it from the folders at its next start).
    static func read(appID: UInt32, steamApps: URL) -> SteamWorkshopRecord {
        guard let data = try? Data(contentsOf: url(appID: appID, steamApps: steamApps)) else { return SteamWorkshopRecord(appID: appID) }
        return parse(data, appID: appID)
    }

    static func parse(_ data: Data, appID: UInt32) -> SteamWorkshopRecord {
        var record = SteamWorkshopRecord(appID: appID)
        guard var reader = try? SteamKeyValues(data), let root = try? reader.read()["appworkshop"] else { return record }
        func number<T: FixedWidthInteger>(_ value: SteamValue?) -> T { value?.string.flatMap { T($0) } ?? 0 }
        record.timeLastAppRan = number(root["TimeLastAppRan"])
        record.lastBuildID = number(root["LastBuildID"])
        for (key, value) in root["WorkshopItemDetails"]?.fields ?? [:] {
            guard let id = UInt64(key), id != 0 else { continue }
            var entry = record.entries[id] ?? Entry()
            entry.manifest = number(value["manifest"])
            entry.timeUpdated = number(value["timeupdated"])
            entry.timeTouched = number(value["timetouched"])
            entry.subscribedBy = number(value["subscribedby"])
            record.entries[id] = entry
        }
        for (key, value) in root["WorkshopItemsInstalled"]?.fields ?? [:] {
            guard let id = UInt64(key), id != 0 else { continue }
            var entry = record.entries[id] ?? Entry()
            entry.installed = true
            entry.size = number(value["size"])
            let manifest: UInt64 = number(value["manifest"]), updated: UInt32 = number(value["timeupdated"])
            if manifest != 0 { entry.manifest = manifest }
            if updated != 0 { entry.timeUpdated = updated }
            record.entries[id] = entry
        }
        return record
    }

    /// The record as Valve's client writes it.
    func text(now: UInt32 = UInt32(Date().timeIntervalSince1970)) -> String {
        let ids = entries.keys.sorted()
        let installedIDs = ids.filter { entries[$0]!.installed }
        let size = installedIDs.reduce(UInt64(0)) { $0 &+ entries[$1]!.size }
        var lines = ["\"AppWorkshop\"", "{"]
        func field(_ indent: Int, _ key: String, _ value: CustomStringConvertible) {
            lines.append(String(repeating: "\t", count: indent) + "\"\(key)\"\t\t\"\(value)\"")
        }
        field(1, "appid", appID)
        field(1, "SizeOnDisk", size)
        field(1, "NeedsUpdate", 0)
        field(1, "NeedsDownload", installedIDs.count == ids.count ? 0 : 1)
        field(1, "TimeLastUpdated", now)
        field(1, "TimeLastAppRan", timeLastAppRan)
        field(1, "LastBuildID", lastBuildID)
        lines += ["\t\"WorkshopItemsInstalled\"", "\t{"]
        for id in installedIDs {
            let entry = entries[id]!
            lines += ["\t\t\"\(id)\"", "\t\t{"]
            field(3, "size", entry.size)
            field(3, "timeupdated", entry.timeUpdated)
            field(3, "manifest", entry.manifest)
            lines.append("\t\t}")
        }
        lines += ["\t}", "\t\"WorkshopItemDetails\"", "\t{"]
        for id in ids {
            let entry = entries[id]!
            lines += ["\t\t\"\(id)\"", "\t\t{"]
            field(3, "manifest", entry.manifest)
            field(3, "timeupdated", entry.timeUpdated)
            field(3, "timetouched", entry.timeTouched == 0 ? now : entry.timeTouched)
            field(3, "subscribedby", entry.subscribedBy)
            if entry.installed {
                field(3, "latest_timeupdated", entry.timeUpdated)
                field(3, "latest_manifest", entry.manifest)
            }
            lines.append("\t\t}")
        }
        lines += ["\t}", "}"]
        return lines.joined(separator: "\n") + "\n"
    }

    func write(steamApps: URL) throws {
        let url = Self.url(appID: appID, steamApps: steamApps)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text().utf8).write(to: url, options: .atomic)
    }

    /// Installed means recorded and its folder present (an item whose folder was
    /// removed by hand needs downloading again).
    func isOnDisk(_ itemID: UInt64, steamApps: URL) -> Bool {
        guard entries[itemID]?.installed == true else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: Self.itemFolder(appID: appID, itemID: itemID, steamApps: steamApps).path,
                                              isDirectory: &directory) && directory.boolValue
    }

    /// Whether Steam has a newer version than the one on disk.
    func needsUpdate(_ item: SteamWorkshopItem) -> Bool {
        guard let entry = entries[item.id], entry.installed else { return false }
        if item.content != 0, entry.manifest != 0 { return item.content != entry.manifest }
        return item.timeUpdated > entry.timeUpdated
    }

    /// The file name an older (single-file) item is saved under in its folder.
    static func legacyFileName(_ item: SteamWorkshopItem) -> String {
        let name = SteamInstallFiles.safeFolderName(item.fileName)
        return name == "app" || name.isEmpty ? "\(item.id)_legacy.bin" : name
    }
}

/// One public comment on a Steam Workshop item.
struct SteamWorkshopComment: Identifiable, Hashable, Sendable {
    let id: String
    let author: String
    let authorSteamID: UInt64?
    let timestamp: UInt32?
    let timeText: String
    let body: String
    let hasAuthorBadge: Bool
}

/// A page of parsed Steam Workshop comments.
struct SteamWorkshopCommentPage: Equatable, Sendable {
    var totalCount: Int
    var comments: [SteamWorkshopComment]
    var start: Int
    var hasMore: Bool
}

/// Parses Steam Community's public Workshop comment JSON (`/comment/PublishedFile_Public/render/...`)
/// and full-page fallback HTML (`/sharedfiles/filedetails/comments/<id>`).
enum SteamWorkshopCommentsParser {
    private static let steamID64Base: UInt64 = 76_561_197_960_265_728

    private static let blockStartRegex = try? NSRegularExpression(
        pattern: #"<div[^>]+class="[^"]*commentthread_comment(?:\s|")"#,
        options: [.caseInsensitive]
    )
    private static let commentIDRegex = try? NSRegularExpression(
        pattern: #"id="comment_(\d+)""#,
        options: [.caseInsensitive]
    )
    private static let miniprofileRegex = try? NSRegularExpression(
        pattern: #"data-miniprofile="(\d+)""#,
        options: [.caseInsensitive]
    )
    private static let profileIDRegex = try? NSRegularExpression(
        pattern: #"steamcommunity\.com/profiles/(\d+)"#,
        options: [.caseInsensitive]
    )
    private static let authorBdiRegex = try? NSRegularExpression(
        pattern: #"<a[^>]*commentthread_author_link[^>]*>[\s\S]*?<bdi>([\s\S]*?)</bdi>"#,
        options: [.caseInsensitive]
    )
    private static let authorLinkRegex = try? NSRegularExpression(
        pattern: #"<a[^>]*commentthread_author_link[^>]*>([\s\S]*?)</a>"#,
        options: [.caseInsensitive]
    )
    private static let timestampRegex = try? NSRegularExpression(
        pattern: #"<div[^>]*commentthread_comment_timestamp[^>]*data-timestamp="(\d+)"[^>]*>([\s\S]*?)</div>"#,
        options: [.caseInsensitive]
    )
    private static let timestampOnlyRegex = try? NSRegularExpression(
        pattern: #"data-timestamp="(\d+)""#,
        options: [.caseInsensitive]
    )
    private static let quoteAuthorRegex = try? NSRegularExpression(
        pattern: #"<div[^>]*class="[^"]*bb_quoteauthor[^"]*"[^>]*>([\s\S]*?)</div>"#,
        options: [.caseInsensitive]
    )
    private static let brRegex = try? NSRegularExpression(
        pattern: #"<br\s*/?>"#,
        options: [.caseInsensitive]
    )
    private static let blockBreakRegex = try? NSRegularExpression(
        pattern: #"</(?:p|div|li|blockquote)>"#,
        options: [.caseInsensitive]
    )
    private static let htmlTagRegex = try? NSRegularExpression(
        pattern: #"<[^>]+>"#,
        options: []
    )
    private static let numericDecEntityRegex = try? NSRegularExpression(
        pattern: #"&#(\d+);"#,
        options: []
    )
    private static let numericHexEntityRegex = try? NSRegularExpression(
        pattern: #"&#[xX]([0-9a-fA-F]+);"#,
        options: []
    )
    private static let totalCountHTMLRegex = try? NSRegularExpression(
        pattern: #"commentthread_PublishedFile_Public_\d+_\d+_totalcount[^>]*>\s*([\d,\s]+)\s*<"#,
        options: [.caseInsensitive]
    )
    private static let multiBlankLineRegex = try? NSRegularExpression(
        pattern: #"\n{3,}"#,
        options: []
    )

    static func parseRenderResponse(_ data: Data) -> SteamWorkshopCommentPage? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let ok: Bool = {
            if let b = json["success"] as? Bool { return b }
            if let n = json["success"] as? NSNumber { return n.intValue != 0 }
            return false
        }()
        guard ok else { return nil }

        let total = intValue(json["total_count"]) ?? 0
        let start = intValue(json["start"]) ?? 0
        let html = json["comments_html"] as? String ?? ""
        let comments = parseCommentsHTML(html)
        let effectiveTotal = max(total, start + comments.count)
        let hasMore = !comments.isEmpty && (start + comments.count) < effectiveTotal
        return SteamWorkshopCommentPage(
            totalCount: effectiveTotal,
            comments: comments,
            start: start,
            hasMore: hasMore
        )
    }

    static func parseFullPageHTML(_ html: String) -> SteamWorkshopCommentPage {
        let comments = parseCommentsHTML(html)
        var total = comments.count
        if let rawTotal = firstMatchGroup(totalCountHTMLRegex, in: html, group: 1) {
            let digits = rawTotal.filter(\.isNumber)
            if let parsed = Int(digits) {
                total = max(parsed, comments.count)
            }
        }
        return SteamWorkshopCommentPage(
            totalCount: total,
            comments: comments,
            start: 0,
            hasMore: false
        )
    }

    static func parseCommentsHTML(_ html: String) -> [SteamWorkshopComment] {
        guard !html.isEmpty, let regex = blockStartRegex else { return [] }
        let fullRange = NSRange(html.startIndex..., in: html)
        let matches = regex.matches(in: html, range: fullRange)
        guard !matches.isEmpty else { return [] }

        var results: [SteamWorkshopComment] = []
        var seen = Set<String>()

        for idx in 0..<matches.count {
            guard let start = Range(matches[idx].range, in: html)?.lowerBound else { continue }
            let end: String.Index
            if idx + 1 < matches.count, let nextStart = Range(matches[idx + 1].range, in: html)?.lowerBound {
                end = nextStart
            } else {
                end = html.endIndex
            }
            let block = String(html[start..<end])

            let commentID = firstMatchGroup(commentIDRegex, in: block, group: 1) ?? "row-\(idx)"
            guard seen.insert(commentID).inserted else { continue }

            var authorSteamID: UInt64?
            if let mini = firstMatchGroup(miniprofileRegex, in: block, group: 1), let acct = UInt64(mini), acct > 0 {
                authorSteamID = steamID64Base &+ acct
            } else if let profile = firstMatchGroup(profileIDRegex, in: block, group: 1), let sid = UInt64(profile), sid > 0 {
                authorSteamID = sid
            }

            let rawAuthor = firstMatchGroup(authorBdiRegex, in: block, group: 1)
                ?? firstMatchGroup(authorLinkRegex, in: block, group: 1).map(stripHTMLTags)
                ?? ""
            let author = decodeHTMLEntities(rawAuthor).trimmingCharacters(in: .whitespacesAndNewlines)

            var timestamp: UInt32?
            var timeText = ""
            if let regexTs = timestampRegex,
               let m = regexTs.firstMatch(in: block, range: NSRange(block.startIndex..., in: block)) {
                if let r1 = Range(m.range(at: 1), in: block), let ts = UInt32(block[r1]) {
                    timestamp = ts
                }
                if let r2 = Range(m.range(at: 2), in: block) {
                    timeText = decodeHTMLEntities(stripHTMLTags(String(block[r2])))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if let rawTs = firstMatchGroup(timestampOnlyRegex, in: block, group: 1), let ts = UInt32(rawTs) {
                timestamp = ts
            }

            let bodyHTML = extractCommentBodyHTML(from: block)
            let body = cleanCommentBody(bodyHTML)
            let hasAuthorBadge = block.contains("commentthread_author_role") || block.contains("author_badge")

            if author.isEmpty && body.isEmpty { continue }

            results.append(SteamWorkshopComment(
                id: commentID,
                author: author.isEmpty ? "Steam 用户" : author,
                authorSteamID: authorSteamID,
                timestamp: timestamp,
                timeText: timeText,
                body: body.isEmpty ? "（空白评论或仅含图片/表情）" : body,
                hasAuthorBadge: hasAuthorBadge
            ))
        }
        return results
    }

    private static func extractCommentBodyHTML(from block: String) -> String {
        guard let marker = block.range(of: "commentthread_comment_text") else { return "" }
        guard let openEnd = block[marker.upperBound...].firstIndex(of: ">") else { return "" }
        let contentStart = block.index(after: openEnd)
        var depth = 1
        var cursor = contentStart

        while cursor < block.endIndex {
            guard let nextLT = block[cursor...].firstIndex(of: "<") else { break }
            let tail = block[nextLT...]
            if tail.hasPrefix("</div") || tail.hasPrefix("</DIV") {
                depth -= 1
                if depth == 0 {
                    return String(block[contentStart..<nextLT])
                }
                cursor = block.index(after: nextLT)
            } else if tail.hasPrefix("<div") || tail.hasPrefix("<DIV") {
                if let afterDiv = block.index(nextLT, offsetBy: 4, limitedBy: block.endIndex), afterDiv < block.endIndex {
                    let ch = block[afterDiv]
                    if ch == ">" || ch.isWhitespace {
                        depth += 1
                    }
                    cursor = afterDiv
                } else {
                    break
                }
            } else {
                cursor = block.index(after: nextLT)
            }
        }
        if let footer = block[contentStart...].range(of: "comment_footer_ctn") {
            return String(block[contentStart..<footer.lowerBound])
        }
        return String(block[contentStart...])
    }

    private static func cleanCommentBody(_ html: String) -> String {
        var text = html
        if let quoteAuthorRegex {
            text = quoteAuthorRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "「引用 $1」\n"
            )
        }
        if let brRegex {
            text = brRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "\n"
            )
        }
        if let blockBreakRegex {
            text = blockBreakRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "\n"
            )
        }
        text = stripHTMLTags(text)
        text = decodeHTMLEntities(text)
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        text = lines.joined(separator: "\n")
        if let multiBlankLineRegex {
            text = multiBlankLineRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "\n\n"
            )
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHTMLTags(_ input: String) -> String {
        guard let htmlTagRegex else { return input }
        return htmlTagRegex.stringByReplacingMatches(
            in: input,
            range: NSRange(input.startIndex..., in: input),
            withTemplate: ""
        )
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var text = input

        if let numericHexEntityRegex {
            let matches = numericHexEntityRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for m in matches.reversed() {
                guard let full = Range(m.range, in: text),
                      let hexRange = Range(m.range(at: 1), in: text),
                      let code = UInt32(text[hexRange], radix: 16),
                      let scalar = UnicodeScalar(code) else { continue }
                text.replaceSubrange(full, with: String(scalar))
            }
        }
        if let numericDecEntityRegex {
            let matches = numericDecEntityRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for m in matches.reversed() {
                guard let full = Range(m.range, in: text),
                      let decRange = Range(m.range(at: 1), in: text),
                      let code = UInt32(text[decRange]),
                      let scalar = UnicodeScalar(code) else { continue }
                text.replaceSubrange(full, with: String(scalar))
            }
        }

        return text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func firstMatchGroup(_ regex: NSRegularExpression?, in text: String, group: Int) -> String? {
        guard let regex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > group,
              let range = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[range])
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }
}
