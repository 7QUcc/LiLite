import SwiftUI

struct UpstreamRelease: Codable, Identifiable {
  struct Asset: Codable, Equatable, Sendable {
    let name: String
    let size: Int64
    let browser_download_url: String
    let digest: String?

    var downloadURL: URL { URL(string: browser_download_url)! }
  }

  let tag_name: String, created_at: Date, body: String?, draft: Bool?, prerelease: Bool?
  var published_at: Date? = nil
  var assets: [Asset]? = nil
  var repository: String? = nil

  var id: String { tag_name }
  /// This app's own repository (轻哩 LiLite): source, releases and issue reports.
  static let lilite = URL(string: "https://github.com/liuliuya2333/LiLite")!
  static let project = lilite
  /// The installed version; a release tagged above it is offered as an update.
  static let pinned = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
  static let pinnedDate = Date(timeIntervalSince1970: 1793691286)

  var repoURL: URL {
    if let repository, let url = URL(string: "https://github.com/\(repository)") {
      return url
    }
    return Self.project
  }

  var page: URL { repoURL.appendingPathComponent("releases/tag").appendingPathComponent(tag_name) }

  var preferredIPAAsset: Asset? {
    guard let assets, !assets.isEmpty else { return nil }
    let ipas = assets.filter {
      $0.name.lowercased().hasSuffix(".ipa") && URL(string: $0.browser_download_url)?.scheme?.lowercased() == "https"
    }
    return ipas.first { $0.name.lowercased().contains("unsigned") } ?? ipas.first
  }

  static func versionParts(_ s: String) -> [Int]? {
    let number = s.hasPrefix("v") || s.hasPrefix("V") ? String(s.dropFirst()) : s
    let fields = number.components(separatedBy: ".")
    guard !fields.isEmpty, fields.count <= 6,
      fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0) != nil })
    else { return nil }
    return fields.compactMap(Int.init)
  }

  static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
    for index in 0..<max(lhs.count, rhs.count) {
      let a = lhs.indices.contains(index) ? lhs[index] : 0
      let b = rhs.indices.contains(index) ? rhs[index] : 0
      if a != b { return a > b ? .orderedDescending : .orderedAscending }
    }
    return .orderedSame
  }

  var effectiveDate: Date { published_at ?? created_at }

  static func isNewer(_ lhs: UpstreamRelease, than rhs: UpstreamRelease) -> Bool {
    if let l = versionParts(lhs.tag_name), let r = versionParts(rhs.tag_name) {
      let cmp = compareVersions(l, r)
      if cmp != .orderedSame { return cmp == .orderedDescending }
    }
    return lhs.effectiveDate > rhs.effectiveDate
  }

  var newer: Bool {
    guard tag_name != Self.pinned else { return false }
    if let l = Self.versionParts(tag_name), let r = Self.versionParts(Self.pinned) {
      return Self.compareVersions(l, r) == .orderedDescending
    }
    return effectiveDate > Self.pinnedDate
  }
}

@MainActor final class ReleaseUpdates: ObservableObject {
  static let shared = ReleaseUpdates()
  static let enabledKey = "updates.automatic"
  @Published private(set) var latest: UpstreamRelease?
  @Published private(set) var checking = false
  @Published private(set) var issue: String?
  @Published var offer: UpstreamRelease?
  private var attempted = false
  private let cache = "updates.lastRelease.lilite"

  private init() {
    let key = cache
    Task {
      let saved = await Task.detached(priority: .utility) {
        guard let data = UserDefaults.standard.data(forKey: key), data.count <= 512_000 else { return nil as UpstreamRelease? }
        return try? JSONDecoder().decode(UpstreamRelease.self, from: data)
      }.value
      if latest == nil { latest = saved }
    }
  }

  func check(automatic: Bool) async {
    guard !checking, !automatic || !attempted else { return }
    attempted = true; checking = true; issue = nil
    defer { checking = false }
    let config = SigningCertificateStore.shared.config
    do {
      let found = try await Self.fetchRelease(cache: cache, config: config)
      try Task.checkCancellation()
      latest = found
      if automatic, found.newer, (UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true),
        UserDefaults.standard.string(forKey: "updates.notified") != found.tag_name {
        offer = found
        UserDefaults.standard.set(found.tag_name, forKey: "updates.notified")
      }
    } catch { if !Task.isCancelled { issue = error.localizedDescription } }
  }

  nonisolated static func fetchLatestInstallableRelease(config: SigningUpdateConfig) async throws -> UpstreamRelease {
    let releases = try await fetchSortedReleases(config: config, perPage: 20)
    if let withIPA = releases.first(where: { $0.draft != true && $0.preferredIPAAsset != nil }) {
      return withIPA
    }
    if let first = releases.first(where: { $0.draft != true }) {
      return first
    }
    throw ServiceError("该仓库暂时还没有可下载的 Release 版本")
  }

  // AsyncBytes iteration can resume thousands of times; none of it belongs on MainActor.
  nonisolated private static func fetchRelease(cache: String, config: SigningUpdateConfig) async throws -> UpstreamRelease {
    let releases = try await fetchSortedReleases(config: config, perPage: 20)
    guard let found = releases.first(where: { $0.draft != true && $0.preferredIPAAsset != nil })
      ?? releases.first(where: { $0.draft != true })
    else { throw ServiceError("暂时还没有发布版本") }
    try Task.checkCancellation()
    UserDefaults.standard.set(try JSONEncoder().encode(found), forKey: cache)
    return found
  }

  nonisolated private static func fetchSortedReleases(config: SigningUpdateConfig, perPage: Int) async throws -> [UpstreamRelease] {
    let repo = config.normalizedRepository ?? SigningUpdateConfig.defaultRepository
    var combined: [UpstreamRelease] = []
    if let latest = try? await fetchSingleLatestRelease(repo: repo) {
      combined.append(latest)
    }
    if let list = try? await fetchReleaseList(repo: repo, perPage: perPage) {
      for item in list where !combined.contains(where: { $0.tag_name == item.tag_name }) {
        combined.append(item)
      }
    }
    if combined.isEmpty {
      // Re-run list fetch to surface the real network/format error.
      combined = try await fetchReleaseList(repo: repo, perPage: perPage)
    }
    return combined.sorted { UpstreamRelease.isNewer($0, than: $1) }
  }

  nonisolated private static func fetchSingleLatestRelease(repo: String) async throws -> UpstreamRelease {
    guard let endpoint = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
      throw ServiceError("更新源仓库格式无效，应为 owner/repo")
    }
    let bytes = try await fetchGitHubAPIBytes(endpoint: endpoint, repo: repo)
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    var item = try decoder.decode(UpstreamRelease.self, from: bytes)
    guard item.draft != true, !item.tag_name.isEmpty, item.tag_name.utf8.count <= 100,
      !item.tag_name.contains("/"), !item.tag_name.contains("..")
    else {
      throw ServiceError("暂时还没有发布版本")
    }
    item.repository = repo
    return item
  }

  nonisolated private static func fetchReleaseList(repo: String, perPage: Int) async throws -> [UpstreamRelease] {
    guard let endpoint = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=\(perPage)") else {
      throw ServiceError("更新源仓库格式无效，应为 owner/repo")
    }
    let bytes = try await fetchGitHubAPIBytes(endpoint: endpoint, repo: repo)
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode([UpstreamRelease].self, from: bytes)
    return decoded.compactMap { item -> UpstreamRelease? in
      guard item.draft != true, !item.tag_name.isEmpty, item.tag_name.utf8.count <= 100,
        !item.tag_name.contains("/"), !item.tag_name.contains("..") else { return nil }
      var copy = item
      copy.repository = repo
      return copy
    }
  }

  nonisolated private static func fetchGitHubAPIBytes(endpoint: URL, repo: String) async throws -> Data {
    var req = URLRequest(url: endpoint, timeoutInterval: 15)
    req.setValue("LiLite", forHTTPHeaderField: "User-Agent")
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let configSession = URLSessionConfiguration.ephemeral
    configSession.httpCookieStorage = nil
    configSession.httpShouldSetCookies = false
    configSession.urlCredentialStorage = nil
    configSession.urlCache = nil
    let session = URLSession(configuration: configSession, delegate: CertificateSessionDelegate(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (stream, response) = try await session.bytes(for: req)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.host == "api.github.com",
      http.expectedContentLength <= 2_000_000 else { throw ServiceError("暂时无法检查更新（\(repo)）") }
    var bytes = Data()
    for try await byte in stream {
      guard bytes.count < 2_000_000 else { throw ServiceError("更新信息过长") }
      bytes.append(byte)
    }
    return bytes
  }
}

struct VersionPanel: View {
  @ObservedObject private var updates = ReleaseUpdates.shared
  @ObservedObject private var certStore = SigningCertificateStore.shared
  @ObservedObject private var updater = AppSelfUpdater.shared
  @AppStorage(ReleaseUpdates.enabledKey) private var automatic = true

  var body: some View {
    Form {
      Section {
        LabeledContent("轻哩 LiLite", value: UpstreamRelease.pinned)
        LabeledContent("当前更新源", value: certStore.config.normalizedRepository ?? SigningUpdateConfig.defaultRepository)
      }
      Section {
        NavigationLink {
          SigningCertificatePanel()
        } label: {
          HStack {
            Label("签名证书设置", systemImage: "checkmark.seal.fill")
              .labelStyle(SettingsIconLabelStyle(color: .orange))
            Spacer()
            if let cert = certStore.certificate {
              Text(cert.isExpired ? "已过期" : "剩余 \(cert.daysRemaining) 天")
                .foregroundStyle(cert.isExpired ? Color.red : Color.secondary)
                .font(.footnote)
            } else {
              Text("未上传").foregroundStyle(.secondary).font(.footnote)
            }
          }
        }
        .settingAnchor("VersionPanel/签名证书设置")

        Button {
          updater.startOneClickUpdate()
        } label: {
          HStack {
            Label("一键获取最新版本并签名安装", systemImage: "arrow.down.app.fill")
              .labelStyle(SettingsIconLabelStyle(color: .blue))
            Spacer()
            if updater.stage.isBusy {
              ProgressView()
            }
          }
        }
        .disabled(updater.stage.isBusy || certStore.certificate == nil || certStore.certificate?.isExpired == true)
        .settingAnchor("VersionPanel/一键获取最新版本并签名安装")
      } header: {
        Text("证书与一键签名安装")
      } footer: {
        if certStore.certificate == nil {
          Text("请先在「签名证书设置」中导入 .p12 与 .mobileprovision 文件，即可一键拉取最新版 IPA 并自动签名安装。")
        } else if certStore.certificate?.isExpired == true {
          Text("已上传的签名证书已过期，请先更换有效证书。")
        } else {
          Text("使用本地保存的证书自动下载、签名并唤起系统安装，无需电脑或第三方签名工具。")
        }
      }
      Section {
        Toggle("提醒新版本", isOn: $automatic).settingAnchor("VersionPanel/提醒新版本")
        Button { Task { await updates.check(automatic: false) } } label: {
          HStack {
            Text("检查更新")
            Spacer()
            if updates.checking { ProgressView().transition(.opacity) }
          }
        }.settingAnchor("VersionPanel/检查更新").disabled(updates.checking)
      } footer: {
        if let issue = updates.issue { Text(issue) } else { Text("打开后，轻哩发布新版本时会提醒你。") }
      }
      if let release = updates.latest {
        Section(release.newer ? "有新版本" : "最新发布") {
          HStack {
            Text("轻哩 " + release.tag_name).font(.headline)
            Spacer()
            if release.newer {
              Text("新版本").font(.caption.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 3).background(.red, in: Capsule())
            }
          }
          if let ipa = release.preferredIPAAsset {
            LabeledContent(
              "安装包",
              value: "\(ipa.name) · \(ByteCountFormatter.string(fromByteCount: ipa.size, countStyle: .file))"
            )
            .font(.footnote)
            if let cert = certStore.certificate, !cert.isExpired {
              Button {
                updater.startOneClickUpdate(release: release)
              } label: {
                Label("签名并安装此版本（\(release.tag_name)）", systemImage: "signature")
              }
              .disabled(updater.stage.isBusy)
            }
          }
          if let notes = release.body, !notes.isEmpty {
            Text(verbatim: notes).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
          }
          Link("在 GitHub 查看版本", destination: release.page)
        }
        .transition(.opacity)
      }
      Section {
        let repo = certStore.config.normalizedRepository ?? SigningUpdateConfig.defaultRepository
        if let commitsURL = URL(string: "https://github.com/\(repo)/commits/main") {
          Link("查看全部变更", destination: commitsURL)
        }
      }
    }
    .animation(.snappy(duration: 0.25), value: updates.checking)
    .navigationTitle("版本与更新")
  }
}

struct UpdatePrompt: ViewModifier {
  @ObservedObject private var updates = ReleaseUpdates.shared
  @ObservedObject private var certStore = SigningCertificateStore.shared
  @ObservedObject private var updater = AppSelfUpdater.shared
  @AppStorage(ReleaseUpdates.enabledKey) private var enabled = true
  @Environment(\.openURL) private var openURL

  func body(content: Content) -> some View {
    content.task(id: enabled) { if enabled { await updates.check(automatic: true) } }
      .alert("轻哩有新版本", isPresented: Binding(get: { updates.offer != nil }, set: { if !$0 { updates.offer = nil } }), presenting: updates.offer) { item in
        if let cert = certStore.certificate, !cert.isExpired, item.preferredIPAAsset != nil {
          Button("一键签名并安装") {
            updater.startOneClickUpdate(release: item)
          }
        }
        Button("查看版本") { openURL(item.page) }
        Button("关闭自动提醒") { enabled = false }
        Button("稍后", role: .cancel) {}
      } message: { item in Text(item.tag_name + "\n" + String((item.body ?? "").prefix(400))) }
      .piliSheet(isPresented: $updater.showProgressSheet) {
        AppSelfUpdateProgressSheet()
      }
  }
}
