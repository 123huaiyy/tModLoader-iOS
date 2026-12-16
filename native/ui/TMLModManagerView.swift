import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Aligned 1:1 with TMLMono.GameFixes/ModControlStore.cs JSON schemas

struct TMLCompatEntry: Codable {
    var modId: String
    var name: String
    var status: String
    var summary: String
    var actions: [String]
    var warnings: [String]
    var errors: [String]
    var dllPath: String
    var updatedAt: Int64
}

struct TMLQuarantineRecord: Codable {
    var modId: String
    var phase: String
    var reason: String
    var timestamp: Int64
}

struct TMLCompatReport: Codable {
    var generatedAt: Int64 = 0
    var runtimeMode: String = "Mono9-Interpreter"
    var entries: [String: TMLCompatEntry] = [:]
    var quarantined: [String: TMLQuarantineRecord] = [:]
}

struct TMLInstalledMod: Identifiable {
    var id: String { internalName.lowercased() }
    var internalName: String
    var fileName: String
    var fileURL: URL
    var fileSize: Int64
    var sourceLabel: String // "创意工坊" | "本地"
    var enabled: Bool
    var compatEntry: TMLCompatEntry?
    var quarantined: TMLQuarantineRecord?
}

final class TMLModStore: ObservableObject {
    @Published var mods: [TMLInstalledMod] = []
    @Published var report = TMLCompatReport()
    @Published var pendingLCModHub: [URL] = []
    @Published var bannerText: String? = nil

    var docsURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_documents_dir())) }
    var modsURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_mods_dir())) }
    var workshopURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_workshop_dir())) }
    var dotnetURL: URL { URL(fileURLWithPath: String(cString: tml_bridge_get_dotnet_dir())) }
    var reportURL: URL { dotnetURL.appendingPathComponent("tml_compat_report.json") }
    var autoCompatDisabledURL: URL { dotnetURL.appendingPathComponent("DISABLE_AUTOCOMPAT") }
    var jitDisabledURL: URL { dotnetURL.appendingPathComponent("DISABLE_JIT") }

    @Published var autoCompatEnabled: Bool = true
    @Published var allowJitWhenAvailable: Bool = true

    func reload() {
        autoCompatEnabled = !FileManager.default.fileExists(atPath: autoCompatDisabledURL.path)
        allowJitWhenAvailable = !FileManager.default.fileExists(atPath: jitDisabledURL.path)

        let docs = docsURL
        let localModsDir = modsURL
        let wsDir = workshopURL
        let repURL = reportURL

        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var loadedReport = TMLCompatReport()
            if let data = try? Data(contentsOf: repURL),
               let dec = try? JSONDecoder().decode(TMLCompatReport.self, from: data) {
                loadedReport = dec
            }

            let enabledList = Self.readEnabledJson(modsDir: localModsDir)
            let enabledSet = Set(enabledList.map { $0.lowercased() })

            var byName: [String: TMLInstalledMod] = [:]

            func scan(dir: URL, label: String) {
                guard let it = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return }
                while let url = it.nextObject() as? URL {
                    guard url.pathExtension.lowercased() == "tmod" else { continue }
                    let stem = url.deletingPathExtension().lastPathComponent
                    let key = stem.lowercased()
                    let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    let compat = loadedReport.entries.first(where: { $0.key.lowercased() == key })?.value
                    let quar = loadedReport.quarantined.first(where: { $0.key.lowercased() == key })?.value
                    if byName[key] == nil {
                        byName[key] = TMLInstalledMod(
                            internalName: stem,
                            fileName: url.lastPathComponent,
                            fileURL: url,
                            fileSize: sz,
                            sourceLabel: label,
                            enabled: enabledSet.contains(key),
                            compatEntry: compat,
                            quarantined: quar
                        )
                    }
                }
            }

            scan(dir: localModsDir, label: "本地")
            scan(dir: wsDir, label: "工坊 1281930")

            let sorted = byName.values.sorted {
                if $0.enabled != $1.enabled { return $0.enabled && !$1.enabled }
                return $0.internalName.localizedCaseInsensitiveCompare($1.internalName) == .orderedAscending
            }
            let lcPending = TMLLCModHubBridge.shared.pendingLCModHubDownloads(gameDocsURL: docs)

            DispatchQueue.main.async {
                self.report = loadedReport
                self.mods = sorted
                self.pendingLCModHub = lcPending
            }
        }
    }

    func toggleMod(_ mod: TMLInstalledMod, enabled: Bool) {
        var cur = Self.readEnabledJson(modsDir: modsURL)
        cur.removeAll { $0.caseInsensitiveCompare(mod.internalName) == .orderedSame }
        if enabled { cur.append(mod.internalName) }
        Self.writeEnabledJson(cur, modsDir: modsURL)
        reload()
    }

    func enableAll(_ enable: Bool) {
        let names = enable ? mods.map(\.internalName) : []
        Self.writeEnabledJson(names, modsDir: modsURL)
        reload()
    }

    func deleteMod(_ mod: TMLInstalledMod) {
        try? FileManager.default.removeItem(at: mod.fileURL)
        var cur = Self.readEnabledJson(modsDir: modsURL)
        cur.removeAll { $0.caseInsensitiveCompare(mod.internalName) == .orderedSame }
        Self.writeEnabledJson(cur, modsDir: modsURL)
        reload()
    }

    func clearQuarantine(modId: String) {
        report.quarantined = report.quarantined.filter { $0.key.caseInsensitiveCompare(modId) != .orderedSame }
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: reportURL, options: .atomic)
        }
        reload()
    }

    func setAutoCompat(_ enabled: Bool) {
        autoCompatEnabled = enabled
        if enabled {
            try? FileManager.default.removeItem(at: autoCompatDisabledURL)
        } else {
            try? FileManager.default.createDirectory(at: dotnetURL, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: autoCompatDisabledURL.path, contents: Data())
        }
    }

    func setAllowJit(_ enabled: Bool) {
        allowJitWhenAvailable = enabled
        if enabled {
            try? FileManager.default.removeItem(at: jitDisabledURL)
        } else {
            try? FileManager.default.createDirectory(at: dotnetURL, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: jitDisabledURL.path, contents: Data())
        }
    }

    private static func readEnabledJson(modsDir: URL) -> [String] {
        let url = modsDir.appendingPathComponent("enabled.json")
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return []
        }
        return arr
    }

    private static func writeEnabledJson(_ names: [String], modsDir: URL) {
        try? FileManager.default.createDirectory(at: modsDir, withIntermediateDirectories: true)
        var dedup: [String] = []
        var seen = Set<String>()
        for n in names where seen.insert(n.lowercased()).inserted {
            dedup.append(n)
        }
        if let data = try? JSONSerialization.data(withJSONObject: dedup, options: [.prettyPrinted]) {
            try? data.write(to: modsDir.appendingPathComponent("enabled.json"), options: .atomic)
        }
    }
}

struct TMLModManagerView: View {
    @ObservedObject var state: TMLOverlayState
    @ObservedObject private var telemetry = TMLTelemetryState.shared
    @StateObject private var store = TMLModStore()
    @ObservedObject private var layoutStore = TMLTouchLayoutStore.shared

    @State private var showFileImporter = false
    @State private var logTailText: String = ""
    @State private var alertMessage: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("面板", selection: $state.selectedSheetTab) {
                    Text("已安装模组 (\(store.mods.count))").tag(0)
                    Text("Steam 创意工坊").tag(1)
                    Text("性能与按键").tag(2)
                    Text("运行日志").tag(3)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))

                if let banner = store.bannerText {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        Text(banner).font(.caption).lineLimit(2)
                        Spacer()
                        Button("关闭") { store.bannerText = nil }.font(.caption2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.12))
                }

                switch state.selectedSheetTab {
                case 0: modsTab
                case 1: TMLWorkshopView { _, msg in
                    store.bannerText = msg
                    store.reload()
                }
                case 2: settingsTab
                default: logTab
                }
            }
            .navigationTitle("tModLoader iOS 控制中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 8) {
                        Text(telemetry.jitStatusText)
                            .font(.caption2.bold())
                            .foregroundColor(telemetry.isJitEnabled ? .green : .orange)
                        if !telemetry.liveMemoryShortText.isEmpty {
                            Text("RAM \(telemetry.liveMemoryShortText)")
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("返回游戏") {
                        TMLOverlayHost.shared.closeModManager()
                    }
                    .font(.body.bold())
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data, .zip, .item],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .onAppear {
                store.reload()
                refreshLog()
            }
        }
    }

    private var modsTab: some View {
        List {
            if !store.pendingLCModHub.isEmpty {
                Section("LCModHub 待导入压缩包") {
                    ForEach(store.pendingLCModHub, id: \.path) { url in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(url.lastPathComponent).font(.subheadline.bold())
                                Text("点击直接提取其中所有 .tmod 并自动启用").font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("导入") {
                                importSingleURL(url)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }

            Section {
                HStack(spacing: 10) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("导入 .tmod / 压缩包", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)

                    Button("全部启用") { store.enableAll(true) }
                        .buttonStyle(.bordered)
                    Button("全部停用") { store.enableAll(false) }
                        .buttonStyle(.bordered)
                }
                Text("切换开关写入 Documents/Terraria/tModLoader/Mods/enabled.json，请在游戏主菜单「模组管理」中点击重新加载生效。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if store.mods.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.system(size: 30))
                            .foregroundColor(.secondary)
                        Text("暂无已安装的 .tmod 模组")
                            .font(.subheadline)
                        Text("可切换到顶部「Steam 创意工坊」登录直接下载，或点击上方从“文件”导入 .tmod。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
            } else {
                Section("本地与工坊模组 (\(store.mods.count))") {
                    ForEach(store.mods) { mod in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(mod.internalName).font(.subheadline.bold())
                                        Text(mod.sourceLabel)
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(mod.sourceLabel.contains("工坊") ? Color.blue.opacity(0.18) : Color.gray.opacity(0.18))
                                            .cornerRadius(4)
                                    }
                                    Text(ByteCountFormatter.string(fromByteCount: mod.fileSize, countStyle: .file))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { mod.enabled },
                                    set: { val in store.toggleMod(mod, enabled: val) }
                                ))
                                .labelsHidden()
                            }

                            if let q = mod.quarantined {
                                HStack {
                                    Label("已自动隔离(\(q.phase)): \(q.reason)", systemImage: "exclamationmark.shield.fill")
                                        .font(.caption2)
                                        .foregroundColor(.red)
                                    Spacer()
                                    Button("解除隔离") {
                                        store.clearQuarantine(modId: mod.internalName)
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.bordered)
                                }
                            } else if let c = mod.compatEntry {
                                Text("AutoCompat [\(c.status)]: \(c.summary)")
                                    .font(.caption2)
                                    .foregroundColor(c.status == "adapted" ? .green : .secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteMod(mod)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .refreshable { store.reload() }
    }

    private var settingsTab: some View {
        Form {
            Section("帧率与分辨率") {
                Picker("目标帧率上限", selection: $state.targetFpsMode) {
                    Text("60 FPS（标准均衡）").tag(0)
                    if telemetry.maxDisplayFps >= 90 {
                        Text("120 FPS（ProMotion 高刷）").tag(1)
                    }
                    Text("40 FPS（省电降热）").tag(2)
                    Text("30 FPS（超长续航）").tag(3)
                }
                Toggle("机身过热自动降帧保护 (Thermal Guard)", isOn: $state.autoThermalGuard)

                Picker("内部分辨率缩放", selection: $state.renderResolutionMode) {
                    Text("均衡高清（推荐）").tag(0)
                    Text("720p 流畅省电").tag(1)
                    Text("原生视网膜满分辨率").tag(2)
                    Text("600p 极低温续航").tag(3)
                }
                if !telemetry.liveResolutionText.isEmpty {
                    LabeledContent("当前输出分辨率", value: telemetry.liveResolutionText)
                }
            }

            Section("虚拟按键与 HUD") {
                Picker("HUD 预设方案", selection: Binding(
                    get: { 0 },
                    set: { idx in
                        if let p = TMLLayoutPreset(rawValue: idx) { layoutStore.applyPreset(p) }
                    }
                )) {
                    ForEach(TMLLayoutPreset.allCases) { p in
                        Text(p.displayName).tag(p.rawValue)
                    }
                }
                Picker("HUD 外观材质", selection: $layoutStore.theme) {
                    ForEach(TMLHudTheme.allCases) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                Toggle("触控震动反馈", isOn: $layoutStore.hapticsEnabled)
                VStack(alignment: .leading) {
                    Text("HUD 整体透明度：\(Int(state.hudOpacity * 100))%").font(.caption)
                    Slider(value: $state.hudOpacity, in: 0.25...1.0, step: 0.05)
                }
                VStack(alignment: .leading) {
                    Text("HUD 整体缩放：\(Int(state.hudScale * 100))%").font(.caption)
                    Slider(value: $state.hudScale, in: 0.70...1.40, step: 0.05)
                }
                Button {
                    TMLOverlayHost.shared.openLayoutEditor()
                } label: {
                    Label("打开全屏可视化拖拽改键编辑器", systemImage: "hand.draw.fill")
                }
                .buttonStyle(.borderedProminent)
            }

            Section("Mono 9 模组引擎与内存") {
                Toggle("开启 Mod AutoCompat IL 自动兼容改写", isOn: Binding(
                    get: { store.autoCompatEnabled },
                    set: { store.setAutoCompat($0) }
                ))
                Toggle("允许 StikJIT 激活 ARM64 JIT（需重启生效）", isOn: Binding(
                    get: { store.allowJitWhenAvailable },
                    set: { store.setAllowJit($0) }
                ))
                LabeledContent("运行模式", value: telemetry.jitStatusText)
                if !telemetry.liveMemoryFullText.isEmpty {
                    LabeledContent("物理内存占用", value: telemetry.liveMemoryFullText)
                }
                Button("立即深度触发 .NET GC 回收内存") {
                    state.requestMemoryPurge()
                }
            }
        }
    }

    private var logTab: some View {
        VStack(spacing: 0) {
            HStack {
                Button { refreshLog() } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                Button {
                    UIPasteboard.general.string = logTailText
                    state.showToast("已复制最近日志到剪贴板", duration: 2.0)
                } label: {
                    Label("复制日志", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                Spacer()
                Text("tModLoader-iOS.log")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground))

            ScrollView {
                Text(logTailText.isEmpty ? "（暂无日志内容）" : logTailText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .textSelection(.enabled)
            }
        }
    }

    private func refreshLog() {
        let logURL = URL(fileURLWithPath: String(cString: tml_bridge_get_log_path()))
        if let data = try? Data(contentsOf: logURL) {
            let maxBytes = 28 * 1024
            let slice = data.count > maxBytes ? data.suffix(maxBytes) : data[...]
            logTailText = String(decoding: slice, as: UTF8.self)
        } else {
            logTailText = ""
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            alertMessage = err.localizedDescription
        case .success(let urls):
            var importedAll: [String] = []
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let mods = try TMLWorkshopService.shared.installLocalModFile(url)
                    importedAll.append(contentsOf: mods)
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
            if !importedAll.isEmpty {
                store.bannerText = "已导入并启用：\(importedAll.joined(separator: ", "))"
                store.reload()
            }
        }
    }

    private func importSingleURL(_ url: URL) {
        do {
            let mods = try TMLWorkshopService.shared.installLocalModFile(url)
            if mods.isEmpty {
                alertMessage = "压缩包内未发现 *.tmod 文件"
            } else {
                store.bannerText = "已从 LCModHub 导入并启用：\(mods.joined(separator: ", "))"
                store.reload()
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }
}
