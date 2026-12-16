import Foundation
import Security
import SwiftUI
import UIKit

// MARK: - SwiftSteam Logging & Config Bridge

enum SteamLog {
    static let tracing = ProcessInfo.processInfo.environment["TML_STEAM_TRACE"] == "1"

    static func trace(_ message: @autoclosure () -> String) {
        guard tracing else { return }
        NSLog("[TMLSteam-trace] %@", message())
    }

    static func event(_ message: String) {
        NSLog("[TMLSteam] %@", message)
    }
}

enum MadeiraConfig {
    private static let prefix = "tml.steam.cfg."

    static func get(_ key: String) -> String? {
        UserDefaults.standard.string(forKey: prefix + key)
    }

    static func set(_ key: String, _ value: String?) {
        if let value {
            UserDefaults.standard.set(value, forKey: prefix + key)
        } else {
            UserDefaults.standard.removeObject(forKey: prefix + key)
        }
    }
}

enum SteamInstallFiles {
    nonisolated static func safeRelativePath(_ name: String, folded: inout [String: String]) -> String? {
        let parts = name.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !parts.isEmpty, parts.count <= 64, name.utf8.count < 1024,
              !parts.contains(where: {
                  $0 == "." || $0 == ".." || $0.contains(":")
                      || $0.unicodeScalars.contains(where: { $0.value < 0x20 })
              }) else { return nil }
        var built: [String] = []
        for (index, part) in parts.enumerated() {
            if index == parts.count - 1 { built.append(part); break }
            let key = (built + [part]).joined(separator: "/").lowercased()
            if let existing = folded[key] {
                built = existing.split(separator: "/").map(String.init)
            } else {
                built.append(part)
                folded[key] = built.joined(separator: "/")
            }
        }
        return built.joined(separator: "/")
    }

    nonisolated static func safeFolderName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/").last.map(String.init) ?? ""
        guard !cleaned.isEmpty, cleaned != ".", cleaned != "..", !cleaned.contains(":"),
              !cleaned.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return "app" }
        return cleaned
    }
}

// MARK: - Token Storage (Keychain + LiveContainer Fallback)

final class SteamTokenStore {
    private let serviceName = "tml.ios.steam.tokens"

    struct StoredTokens: Codable {
        var accountName: String
        var refreshToken: String
        var accessToken: String
        var steamID: UInt64
        var savedAt: Date
    }

    private var fallbackURL: URL {
        let docs = String(cString: tml_bridge_get_documents_dir())
        return URL(fileURLWithPath: docs).appendingPathComponent(".tml_steam_session.dat")
    }

    func saveTokens(accountName: String, refreshToken: String, accessToken: String, steamID: UInt64) {
        let tokens = StoredTokens(
            accountName: accountName,
            refreshToken: refreshToken,
            accessToken: accessToken,
            steamID: steamID,
            savedAt: Date()
        )
        guard let data = try? JSONEncoder().encode(tokens) else { return }

        deleteKeychainItem()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens",
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        if SecItemAdd(query as CFDictionary, nil) == errSecSuccess {
            try? FileManager.default.removeItem(at: fallbackURL)
            return
        }

        do {
            try data.write(to: fallbackURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL.path)
        } catch {
            SteamLog.event("[steam-signin] fallback token write failed")
        }
    }

    func loadTokens() -> StoredTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let tokens = try? JSONDecoder().decode(StoredTokens.self, from: data) {
            return tokens
        }
        if let data = try? Data(contentsOf: fallbackURL),
           let tokens = try? JSONDecoder().decode(StoredTokens.self, from: data) {
            return tokens
        }
        return nil
    }

    func clearTokens() {
        deleteKeychainItem()
        try? FileManager.default.removeItem(at: fallbackURL)
    }

    private func deleteKeychainItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "steam_tokens",
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Steam Sign-In Model & View

enum SteamSignIn {
    static let didChange = Notification.Name("TMLSteamSignInDidChange")

    static var isEnabled: Bool { true }
    static var isSignedIn: Bool { credentialsForDock() != nil }
    static var accountName: String? { credentialsForDock()?.accountName }

    static func credentialsForDock() -> (accountName: String, refreshToken: String)? {
        guard let tokens = SteamTokenStore().loadTokens() else { return nil }
        return usable(accountName: tokens.accountName, refreshToken: tokens.refreshToken, now: Date())
    }

    static func signOut() {
        SteamTokenStore().clearTokens()
        notifyChange()
    }

    static func store(accountName: String, refreshToken: String, accessToken: String) -> Bool {
        let store = SteamTokenStore()
        store.saveTokens(accountName: accountName, refreshToken: refreshToken, accessToken: accessToken, steamID: 0)
        let saved = store.loadTokens()?.refreshToken == refreshToken
        notifyChange()
        return saved
    }

    static func usable(accountName: String, refreshToken: String, now: Date) -> (accountName: String, refreshToken: String)? {
        let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !refreshToken.isEmpty else { return nil }
        if let exp = expiry(of: refreshToken), exp <= now { return nil }
        return (name, refreshToken)
    }

    static func expiry(of token: String) -> Date? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].utf8.count <= 8192 else { return nil }
        var encoded = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }

    private static func notifyChange() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }

    static func message(_ error: Error) -> String {
        if let steam = error as? SteamError, let text = steam.errorDescription { return text }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost: return "无网络连接，请检查网络后重试。"
            case .timedOut: return "连接 Steam 超时，请稍后重试。"
            default: return "网络错误（\(url.code.rawValue)），请重试。"
            }
        }
        return error.localizedDescription
    }
}

@MainActor
final class SteamSignInModel: ObservableObject {
    static let shared = SteamSignInModel()

    enum SignInMethod: String { case password, qr }

    @Published private(set) var accountName: String?
    @Published private(set) var qrImage: UIImage?
    @Published private(set) var qrLink: URL?
    @Published private(set) var guardPrompt: SteamGuardPrompt?
    @Published private(set) var signInBusy = false
    @Published var signInError: String?

    private let credentials = SteamCredentialAuth()
    private let qr = SteamQRAuth()
    private var signInTask: Task<Void, Never>?

    var signedIn: Bool { accountName != nil }

    init() { refresh() }

    func refresh() { accountName = SteamSignIn.accountName }

    func beginQR() {
        cancelSignIn()
        signInBusy = true; signInError = nil
        qr.onNewChallenge = { [weak self] image, url in
            self?.qrImage = image; self?.qrLink = URL(string: url)
        }
        signInTask = Task { @MainActor in
            do {
                let image = try await qr.beginQRAuth()
                qrImage = image
                if case .showingQR(_, let url) = qr.authState { qrLink = URL(string: url) }
                signInBusy = false
                let tokens = try await qr.pollForConfirmation()
                finishSignIn(account: tokens.accountName, refresh: tokens.refreshToken, access: tokens.accessToken)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { failSignIn(error) }
            }
        }
    }

    func signIn(account: String, password: String) {
        cancelSignIn()
        let name = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else { return }
        signInBusy = true; signInError = nil
        signInTask = Task { @MainActor in
            do {
                let prompt = try await credentials.begin(username: name, password: password)
                guardPrompt = prompt
                signInBusy = prompt == nil
                let tokens = try await credentials.pollForTokens()
                finishSignIn(account: tokens.accountName, refresh: tokens.refreshToken, access: tokens.accessToken)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { failSignIn(error) }
            }
        }
    }

    func submitGuardCode(_ code: String) {
        guard let type = guardPrompt?.codeType, !code.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        signInBusy = true; signInError = nil
        Task { @MainActor in
            do { try await credentials.submitSteamGuardCode(code, type: type) }
            catch { signInError = SteamSignIn.message(error); signInBusy = false }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel(); signInTask = nil
        qr.cancel(); qr.onNewChallenge = nil
        qrImage = nil; qrLink = nil; guardPrompt = nil; signInBusy = false
    }

    func signOut() {
        cancelSignIn()
        SteamSignIn.signOut()
        refresh()
    }

    private func failSignIn(_ error: Error) {
        signInError = SteamSignIn.message(error)
        signInBusy = false; guardPrompt = nil; qrImage = nil; qrLink = nil
    }

    private func finishSignIn(account: String, refresh: String, access: String) {
        signInTask = nil; qr.onNewChallenge = nil
        qrImage = nil; qrLink = nil; guardPrompt = nil; signInBusy = false
        guard SteamSignIn.store(accountName: account, refreshToken: refresh, accessToken: access) else {
            signInError = "Steam 验证已通过，但无法保存登录令牌。"
            return
        }
        signInError = nil
        self.refresh()
    }
}

struct SteamSignInView: View {
    @ObservedObject private var steam = SteamSignInModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var method: SteamSignInModel.SignInMethod = .qr
    @State private var account = ""
    @State private var password = ""
    @State private var code = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("登录 Steam 账号", systemImage: "person.crop.circle.fill").font(.title3.bold())
                        Text("用于连接 tModLoader（AppID 1281930）/ Terraria（AppID 105600）Steam 创意工坊，免电脑直接下载 .tmod 模组。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(.vertical, 2)
                }
                if let name = steam.accountName {
                    Section {
                        LabeledContent("当前账号", value: name)
                        Button("退出登录", role: .destructive) { steam.signOut() }
                    }
                } else if let prompt = steam.guardPrompt {
                    Section("Steam 令牌验证") {
                        if let type = prompt.codeType {
                            Text(type == .device ? "请输入手机 Steam App 令牌验证码。" : "请输入邮箱验证码。")
                            TextField("验证码", text: $code).font(.title3.monospaced())
                            Button("继续") { steam.submitGuardCode(code) }
                                .disabled(code.trimmingCharacters(in: .whitespaces).count < 5 || steam.signInBusy)
                        }
                        if prompt.canApprove {
                            HStack(spacing: 10) { ProgressView(); Text("或直接在手机 Steam App 批准登录").foregroundStyle(.secondary) }
                        }
                        Button("重新开始", role: .cancel) { code = ""; steam.cancelSignIn() }
                    }
                } else {
                    Section {
                        Picker("登录方式", selection: $method) {
                            Text("扫码 / App").tag(SteamSignInModel.SignInMethod.qr)
                            Text("账号密码").tag(SteamSignInModel.SignInMethod.password)
                        }.pickerStyle(.segmented)
                    }
                    if method == .password {
                        Section {
                            TextField("Steam 账号名（非邮箱）", text: $account)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            SecureField("密码", text: $password)
                            Button {
                                steam.signIn(account: account, password: password)
                                password = ""
                            } label: {
                                HStack {
                                    Text("登录").fontWeight(.semibold)
                                    if steam.signInBusy { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(account.isEmpty || password.isEmpty || steam.signInBusy)
                        }
                    } else {
                        Section {
                            if let image = steam.qrImage {
                                Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                                    .frame(maxWidth: 210).padding(10)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                                    .frame(maxWidth: .infinity)
                                if let link = steam.qrLink {
                                    Button { UIApplication.shared.open(link) } label: {
                                        Label("在本机 Steam App 一键批准", systemImage: "arrow.up.forward.app")
                                    }
                                }
                                HStack(spacing: 10) { ProgressView(); Text("等待 Steam 确认…").foregroundStyle(.secondary) }
                            } else if steam.signInBusy {
                                HStack(spacing: 10) { ProgressView(); Text("正在获取登录二维码…") }
                            } else {
                                Button("刷新二维码") { steam.beginQR() }
                            }
                        }
                    }
                }
                if let error = steam.signInError {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
            }
            .navigationTitle("Steam 创意工坊登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(steam.signedIn ? "完成" : "取消") { steam.cancelSignIn(); dismiss() }
                }
            }
            .onAppear {
                steam.refresh(); steam.signInError = nil
                if !steam.signedIn && method == .qr { steam.beginQR() }
            }
            .onChange(of: method) { val in
                if !steam.signedIn {
                    if val == .qr { steam.beginQR() } else { steam.cancelSignIn() }
                }
            }
            .onChange(of: steam.accountName) { name in
                if name != nil { dismiss() }
            }
            .onDisappear { if !steam.signedIn { steam.cancelSignIn() } }
        }
    }
}
