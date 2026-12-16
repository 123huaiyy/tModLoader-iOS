import Foundation
import SwiftUI

public enum TMLWorkshopError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}

public struct TMLWorkshopInstallResult {
    public let itemId: UInt64
    public let title: String
    public let installedModNames: [String]
    public let destDir: URL
}

/// Manages Steam Workshop (AppID 1281930 for tModLoader, license check 105600 Terraria || 1281930 tModLoader),
/// local .tmod / .zip / .rar / .7z installation, and Documents/Terraria/tModLoader/Mods/enabled.json state.
@MainActor
final class TMLWorkshopService: ObservableObject {
    static let shared = TMLWorkshopService()
    static let tmlAppID: UInt32 = 1281930
    static let terrariaAppID: UInt32 = 105600

    @Published var steamSignedIn: Bool = false
    @Published var steamAccountName: String? = nil
    @Published var steamLicenseVerified: Bool = false
    @Published var steamCheckingLicense: Bool = false
    @Published var steamLicenseError: String? = nil

    @Published var steamItems: [SteamWorkshopItem] = []
    @Published var steamLoading: Bool = false
    @Published var steamError: String? = nil
    @Published var steamDownloadingId: UInt64? = nil
    @Published var steamDownloadProgress: Double = 0
    @Published var steamDownloadStatus: String = ""
    @Published var installedWorkshopIds: Set<UInt64> = []

    private let session = SteamSession()
    private lazy var fetcher = SteamLibraryFetcher(session: session)
    private lazy var depotDownloader = DepotDownloader(session: session)
    private var signInObserver: NSObjectProtocol?

    private init() {
        refreshSteamSignIn()
        refreshInstalledIds()
        signInObserver = NotificationCenter.default.addObserver(forName: SteamSignIn.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshSteamSignIn()
            }
        }
    }

    var documentsURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_documents_dir())) }
    var modsURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_mods_dir())) }
    var workshopContentURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_workshop_dir())) }
    var enabledJsonURL: URL { modsURL.appendingPathComponent("enabled.json") }

    func refreshSteamSignIn() {
        steamSignedIn = SteamSignIn.isSignedIn
        steamAccountName = SteamSignIn.accountName
        if !steamSignedIn {
            steamLicenseVerified = false
            steamLicenseError = nil
        }
    }

    func refreshInstalledIds() {
        var ids = Set<UInt64>()
        let fm = FileManager.default
        if let dirs = try? fm.contentsOfDirectory(at: workshopContentURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for d in dirs {
                if let id = UInt64(d.lastPathComponent), id > 0 {
                    ids.insert(id)
                }
            }
        }
        installedWorkshopIds = ids
    }

    func verifySteamLicense() async {
        guard !steamCheckingLicense else { return }
        refreshSteamSignIn()
        guard steamSignedIn, let name = steamAccountName else {
            steamLicenseError = "请先登录拥有正版《泰拉瑞亚》或《tModLoader》的 Steam 账号。"
            return
        }
        if steamLicenseVerified { return }

        steamCheckingLicense = true
        steamLicenseError = nil
        defer { steamCheckingLicense = false }

        do {
            try await session.ensureConnected()
            let sid = session.steamID
            guard sid != 0 else { throw SteamError.disconnected }
            let packages = try await session.awaitPersonalLicenseList()
            let ownsTml = (try? await fetcher.includesApp(Self.tmlAppID, in: packages)) ?? false
            let ownsTerraria = (try? await fetcher.includesApp(Self.terrariaAppID, in: packages)) ?? false
            guard ownsTml || ownsTerraria else {
                throw TMLWorkshopError.message("Steam 账号未持有《泰拉瑞亚》(105600) 或《tModLoader》(1281930) 正版许可，无法拉取工坊 Depot 内容。")
            }
            steamLicenseVerified = true
            tml_bridge_set_steam_identity(sid, name)
        } catch {
            steamLicenseError = (error as? LocalizedError)?.errorDescription ?? SteamSignIn.message(error)
        }
    }

    func loadWorkshop(order: SteamWorkshopRequests.Order, query: String, page: UInt32 = 1) async {
        if !steamLicenseVerified {
            await verifySteamLicense()
        }
        guard steamLicenseVerified else {
            steamError = steamLicenseError ?? "请先登录并验证 Steam 账号"
            return
        }

        steamLoading = true
        steamError = nil
        defer { steamLoading = false }

        do {
            try await session.ensureConnected()
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

            if let directId = extractWorkshopID(from: trimmed) {
                let resp = try await session.callServiceMethodWithResult(
                    method: .workshopGetDetails,
                    body: SteamWorkshopRequests.details(appID: Self.tmlAppID, ids: [directId], full: true),
                    timeout: 20
                )
                guard resp.eresult == 1 else {
                    throw TMLWorkshopError.message("Steam 返回错误码 \(resp.eresult)")
                }
                let parsed = try SteamWorkshopRequests.page(resp.body, itemsField: 1, totalField: nil)
                steamItems = parsed.items.filter { $0.result == 1 && $0.appID == Self.tmlAppID }
                if steamItems.isEmpty {
                    steamError = "未找到属于 tModLoader (1281930) 的工坊模组 #\(directId)"
                }
                return
            }

            let effectiveOrder: SteamWorkshopRequests.Order = trimmed.isEmpty ? order : .search
            let resp: (eresult: Int32, body: Data)
            if effectiveOrder == .subscribed && trimmed.isEmpty {
                resp = try await session.callServiceMethodWithResult(
                    method: .workshopGetUserFiles,
                    body: SteamWorkshopRequests.subscribed(steamID: session.steamID, appID: Self.tmlAppID, page: page),
                    timeout: 20
                )
                guard resp.eresult == 1 else {
                    throw TMLWorkshopError.message("获取个人订阅列表失败 (EResult=\(resp.eresult))")
                }
                let parsed = try SteamWorkshopRequests.page(resp.body, itemsField: 3)
                steamItems = parsed.items.filter { $0.downloadable }
            } else {
                resp = try await session.callServiceMethodWithResult(
                    method: .workshopQueryFiles,
                    body: SteamWorkshopRequests.query(appID: Self.tmlAppID, order: effectiveOrder, text: trimmed, page: page),
                    timeout: 20
                )
                guard resp.eresult == 1 else {
                    throw TMLWorkshopError.message("工坊查询失败 (EResult=\(resp.eresult))")
                }
                let parsed = try SteamWorkshopRequests.page(resp.body, itemsField: 2)
                steamItems = parsed.items.filter { $0.downloadable }
            }
        } catch {
            steamError = (error as? LocalizedError)?.errorDescription ?? SteamSignIn.message(error)
        }
    }

    func downloadWorkshopItem(_ item: SteamWorkshopItem, autoEnable: Bool = true) async -> Result<TMLWorkshopInstallResult, Error> {
        if !steamLicenseVerified {
            await verifySteamLicense()
        }
        guard steamLicenseVerified else {
            return .failure(TMLWorkshopError.message(steamLicenseError ?? "请先验证 Steam 正版许可"))
        }

        steamDownloadingId = item.id
        steamDownloadProgress = 0.05
        steamDownloadStatus = "正在连接 SteamPipe CDN…"
        defer {
            steamDownloadingId = nil
            steamDownloadStatus = ""
            refreshInstalledIds()
        }

        let fm = FileManager.default
        let targetDir = workshopContentURL.appendingPathComponent("\(item.id)", isDirectory: true)
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("tml-ws-stage-\(item.id)", isDirectory: true)
        let journalDir = fm.temporaryDirectory.appendingPathComponent("tml-ws-journal-\(item.id)", isDirectory: true)

        try? fm.removeItem(at: stagingDir)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingDir)
            try? fm.removeItem(at: journalDir)
        }

        do {
            try await session.ensureConnected()
            if item.content != 0 && item.fileURL.isEmpty {
                _ = try await depotDownloader.installWorkshopItem(
                    appID: Self.tmlAppID,
                    itemID: item.id,
                    manifestGID: item.content,
                    into: stagingDir,
                    journalDir: journalDir
                ) { [weak self] prog in
                    Task { @MainActor in
                        let frac = max(0.05, min(0.95, prog.fraction))
                        self?.steamDownloadProgress = frac
                        self?.steamDownloadStatus = "下载 .tmod 中 \(Int(frac * 100))%…"
                    }
                }
            } else if let directURL = URL(string: item.fileURL), !item.fileURL.isEmpty {
                steamDownloadStatus = "正在下载直链文件…"
                let (tmpURL, response) = try await URLSession.shared.download(from: directURL)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      http.mimeType?.lowercased() != "text/html" else {
                    throw TMLWorkshopError.message("工坊下载未返回有效文件")
                }
                let fname = item.fileName.isEmpty ? "\(item.id).tmod" : URL(fileURLWithPath: item.fileName).lastPathComponent
                try fm.moveItem(at: tmpURL, to: stagingDir.appendingPathComponent(fname))
            } else {
                throw TMLWorkshopError.message("该工坊条目不含可下载 Depot 清单")
            }

            steamDownloadProgress = 0.96
            steamDownloadStatus = "正在部署 .tmod 并写入启用列表…"

            guard try !fm.contentsOfDirectory(atPath: stagingDir.path).isEmpty else {
                throw TMLWorkshopError.message("工坊返回空目录，未修改本地模组")
            }

            try fm.createDirectory(at: workshopContentURL, withIntermediateDirectories: true)
            if fm.fileExists(atPath: targetDir.path) {
                _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
            } else {
                try fm.moveItem(at: stagingDir, to: targetDir)
            }

            let tmodNames = collectModNames(in: targetDir)
            if autoEnable && !tmodNames.isEmpty {
                enableModsInEnabledJson(tmodNames)
            }

            TMLLCModHubBridge.shared.recordWorkshopInstall(
                gameDocsURL: documentsURL,
                workshopId: item.id,
                title: item.title,
                modNames: tmodNames,
                previewImageUrl: item.normalizedPreviewURL?.absoluteString
            )

            steamDownloadProgress = 1.0
            return .success(TMLWorkshopInstallResult(
                itemId: item.id,
                title: item.title,
                installedModNames: tmodNames,
                destDir: targetDir
            ))
        } catch {
            return .failure(error)
        }
    }

    func collectModNames(in folder: URL) -> [String] {
        var names: [String] = []
        let fm = FileManager.default
        guard let it = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return names
        }
        while let url = it.nextObject() as? URL {
            if url.pathExtension.lowercased() == "tmod" {
                let stem = url.deletingPathExtension().lastPathComponent
                if !names.contains(stem) {
                    names.append(stem)
                }
            }
        }
        return names.sorted()
    }

    func readEnabledMods() -> [String] {
        guard let data = try? Data(contentsOf: enabledJsonURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }
        return arr
    }

    func writeEnabledMods(_ names: [String]) {
        try? FileManager.default.createDirectory(at: modsURL, withIntermediateDirectories: true)
        var dedup: [String] = []
        var seen = Set<String>()
        for n in names {
            let trimmed = n.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed.lowercased()).inserted {
                dedup.append(trimmed)
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: dedup, options: [.prettyPrinted]) {
            try? data.write(to: enabledJsonURL, options: .atomic)
        }
    }

    func enableModsInEnabledJson(_ names: [String]) {
        var cur = readEnabledMods()
        var existing = Set(cur.map { $0.lowercased() })
        for n in names {
            if !existing.contains(n.lowercased()) {
                cur.append(n)
                existing.insert(n.lowercased())
            }
        }
        writeEnabledMods(cur)
    }

    func installLocalModFile(_ fileURL: URL) throws -> [String] {
        let fm = FileManager.default
        try fm.createDirectory(at: modsURL, withIntermediateDirectories: true)
        let ext = fileURL.pathExtension.lowercased()

        if ext == "tmod" {
            let dst = modsURL.appendingPathComponent(fileURL.lastPathComponent)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: fileURL, to: dst)
            let modName = dst.deletingPathExtension().lastPathComponent
            enableModsInEnabledJson([modName])
            return [modName]
        }

        // Archive (.zip / .rar / .7z / .tar.gz) -> extract to temp and copy all *.tmod into ModsDir
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("tml-local-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        var errBuf = [CChar](repeating: 0, count: 512)
        if ext == "zip" {
            if sv_zip_extract_to_dir(fileURL.path, tmpDir.path, &errBuf, errBuf.count) != 0 {
                throw TMLWorkshopError.message(String(cString: errBuf))
            }
        } else {
            var topBuf = [CChar](repeating: 0, count: 2048)
            if sv_archive_extract_mod_to_dir(fileURL.path, tmpDir.path, "ImportedMod", &topBuf, topBuf.count, &errBuf, errBuf.count) != 0 {
                throw TMLWorkshopError.message(String(cString: errBuf))
            }
        }

        var installed: [String] = []
        if let it = fm.enumerator(at: tmpDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            while let u = it.nextObject() as? URL {
                if u.pathExtension.lowercased() == "tmod" {
                    let dst = modsURL.appendingPathComponent(u.lastPathComponent)
                    try? fm.removeItem(at: dst)
                    try fm.copyItem(at: u, to: dst)
                    installed.append(dst.deletingPathExtension().lastPathComponent)
                }
            }
        }
        if !installed.isEmpty {
            enableModsInEnabledJson(installed)
        }
        return installed
    }

    private func extractWorkshopID(from input: String) -> UInt64? {
        if let direct = UInt64(input), direct > 100000 { return direct }
        if let rx = try? NSRegularExpression(pattern: "id=([0-9]{6,15})"),
           let m = rx.firstMatch(in: input, range: NSRange(location: 0, length: (input as NSString).length)),
           m.numberOfRanges >= 2 {
            return UInt64((input as NSString).substring(with: m.range(at: 1)))
        }
        return nil
    }
}
