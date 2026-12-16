import SwiftUI
import UIKit

/// Steam Workshop browser & 1-click downloader for tModLoader (AppID 1281930).
struct TMLWorkshopView: View {
    let onInstalled: ([String], String) -> Void

    @ObservedObject private var service = TMLWorkshopService.shared
    @State private var searchText: String = ""
    @State private var order: SteamWorkshopRequests.Order = .trend
    @State private var currentPage: UInt32 = 1
    @State private var showSignIn = false
    @State private var alertMessage: String? = nil

    private let quickQueries = ["Calamity", "Magic Storage", "Recipe Browser", "Boss Checklist", "Thorium", "Fargo"]

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    if service.steamSignedIn {
                        Label(
                            service.steamAccountName ?? "Steam",
                            systemImage: service.steamLicenseVerified ? "checkmark.seal.fill" : "person.crop.circle"
                        )
                        .font(.caption.bold())
                        .foregroundColor(service.steamLicenseVerified ? .green : .orange)
                        Spacer()
                        if !service.steamLicenseVerified {
                            Button(service.steamCheckingLicense ? "验证中…" : "验证正版许可") {
                                Task { await service.verifySteamLicense() }
                            }
                            .font(.caption.bold())
                            .buttonStyle(.borderedProminent)
                            .disabled(service.steamCheckingLicense)
                        }
                        Button("切换账号") { showSignIn = true }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    } else {
                        Label("需登录拥有《泰拉瑞亚》或 tModLoader 的 Steam 账号", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Steam 登录") { showSignIn = true }
                            .font(.caption.bold())
                            .buttonStyle(.borderedProminent)
                    }
                }

                HStack(spacing: 8) {
                    TextField("搜索 Mod 名称，或粘贴工坊 ID / URL…", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { triggerSearch(page: 1) }

                    Picker("排序", selection: $order) {
                        Text("本周热门").tag(SteamWorkshopRequests.Order.trend)
                        Text("我的订阅").tag(SteamWorkshopRequests.Order.subscribed)
                        Text("最新发布").tag(SteamWorkshopRequests.Order.recent)
                    }
                    .pickerStyle(.menu)
                    .onChange(of: order) { _ in triggerSearch(page: 1) }

                    Button("搜索") { triggerSearch(page: 1) }
                        .buttonStyle(.borderedProminent)
                        .disabled(service.steamLoading)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickQueries, id: \.self) { tag in
                            Button(tag) {
                                searchText = tag
                                triggerSearch(page: 1)
                            }
                            .font(.caption2.bold())
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(12)
            .background(Color(.secondarySystemBackground))

            if let licErr = service.steamLicenseError {
                Text(licErr)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
            }
            if let err = service.steamError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
            }

            if service.steamLoading {
                Spacer()
                ProgressView("正在连接 Steam 创意工坊 (1281930)…")
                Spacer()
            } else if service.steamItems.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 38))
                        .foregroundColor(.secondary)
                    Text(service.steamSignedIn ? "点击「搜索」或上方热门标签浏览 tModLoader 创意工坊" : "请先点击右上角「Steam 登录」即可直接下载正版工坊模组")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    if service.steamSignedIn {
                        Button("加载本周热门 Mod") { triggerSearch(page: 1) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
                Spacer()
            } else {
                List {
                    ForEach(service.steamItems) { item in
                        TMLSteamWorkshopRow(
                            item: item,
                            isInstalled: service.installedWorkshopIds.contains(item.id),
                            isDownloading: service.steamDownloadingId == item.id,
                            progress: service.steamDownloadProgress,
                            status: service.steamDownloadStatus,
                            busyAny: service.steamDownloadingId != nil
                        ) {
                            Task {
                                let res = await service.downloadWorkshopItem(item, autoEnable: true)
                                switch res {
                                case .success(let info):
                                    let names = info.installedModNames.isEmpty ? [info.title] : info.installedModNames
                                    onInstalled(names, "已安装并自动启用：\(names.joined(separator: ", "))")
                                case .failure(let err):
                                    alertMessage = err.localizedDescription
                                }
                            }
                        }
                    }

                    HStack {
                        Button("上一页") {
                            if currentPage > 1 { triggerSearch(page: currentPage - 1) }
                        }
                        .disabled(currentPage <= 1 || service.steamLoading)
                        Spacer()
                        Text("第 \(currentPage) 页").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("下一页") {
                            triggerSearch(page: currentPage + 1)
                        }
                        .disabled(service.steamItems.count < 20 || service.steamLoading)
                    }
                    .padding(.vertical, 6)
                }
                .listStyle(.plain)
            }
        }
        .sheet(isPresented: $showSignIn) {
            SteamSignInView()
        }
        .alert("Steam 工坊提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .onAppear {
            service.refreshInstalledIds()
            if service.steamSignedIn && service.steamItems.isEmpty {
                triggerSearch(page: 1)
            }
        }
    }

    private func triggerSearch(page: UInt32) {
        currentPage = page
        Task {
            await service.loadWorkshop(order: order, query: searchText, page: page)
        }
    }
}

private struct TMLSteamWorkshopRow: View {
    let item: SteamWorkshopItem
    let isInstalled: Bool
    let isDownloading: Bool
    let progress: Double
    let status: String
    let busyAny: Bool
    let onDownload: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AsyncImage(url: item.normalizedPreviewURL) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    Color.gray.opacity(0.2)
                        .overlay(Image(systemName: "puzzlepiece.extension").foregroundColor(.secondary))
                }
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    if isInstalled {
                        Text("已安装")
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.2))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                    }
                }
                if !item.summary.isEmpty {
                    Text(item.summary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 10) {
                    Text("ID: \(item.id)")
                    if item.fileSize > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.fileSize), countStyle: .file))
                    }
                    if item.subscriptions > 0 {
                        Text("订阅 \(item.subscriptions)")
                    }
                }
                .font(.caption2)
                .foregroundColor(.secondary)

                if isDownloading {
                    ProgressView(value: progress)
                    Text(status).font(.caption2).foregroundColor(.accentColor)
                }
            }

            Spacer(minLength: 4)

            Button(isDownloading ? "下载中" : (isInstalled ? "更新" : "下载")) {
                onDownload()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .disabled(busyAny)
        }
        .padding(.vertical, 4)
    }
}
