import SignKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SigningCertificatePanel: View {
  @ObservedObject private var store = SigningCertificateStore.shared
  @ObservedObject private var updater = AppSelfUpdater.shared

  @State private var p12Data: Data?
  @State private var p12Name: String?
  @State private var provisionData: Data?
  @State private var provisionName: String?
  @State private var password = ""

  @State private var activePicker: CertPickerKind?
  @State private var importing = false
  @State private var confirmDelete = false
  @State private var showAdvanced = false
  @State private var message: String?

  private var currentBundleID: String {
    Bundle.main.bundleIdentifier ?? "com.liuliuya.PiliNative"
  }

  var body: some View {
    Form {
      if let cert = store.certificate {
        currentCertificateSection(cert)
      }

      uploadSection

      signingOptionsSection

      if store.certificate != nil {
        Section {
          Button {
            updater.startOneClickUpdate()
          } label: {
            HStack {
              Label("一键获取最新版本并签名安装", systemImage: "arrow.down.circle.fill")
                .font(.body.weight(.semibold))
              Spacer()
              if updater.stage.isBusy {
                ProgressView()
              }
            }
          }
          .disabled(updater.stage.isBusy || store.certificate?.isExpired == true)
          .settingAnchor("SigningCertificatePanel/一键获取最新版本并签名安装")
        } footer: {
          Text("自动拉取所选仓库最新 Release 中的 IPA，在本地使用已上传证书签名并唤起系统安装。")
        }
      }
    }
    .navigationTitle("签名证书与自签更新")
    .sheet(item: $activePicker) { kind in
      SigningDocumentPicker(
        allowsMultiple: kind == .both,
        onPick: { urls in
          activePicker = nil
          handlePickedURLs(urls, expected: kind)
        },
        onCancel: {
          activePicker = nil
        }
      )
      .ignoresSafeArea()
    }
    .confirmationDialog("删除已保存的签名证书？", isPresented: $confirmDelete) {
      Button("删除证书", role: .destructive) {
        do {
          try store.removeCertificate()
          message = "已清除本机保存的签名证书与描述文件"
        } catch {
          message = error.localizedDescription
        }
      }
    } message: {
      Text("删除后将无法使用一键签名更新，需重新导入 .p12 与 .mobileprovision 文件。")
    }
    .alert("签名证书", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
      Button("好") {}
    } message: {
      Text(message ?? "")
    }
  }

  @ViewBuilder
  private func currentCertificateSection(_ cert: StoredSigningCertificate) -> some View {
    Section("当前已保存证书") {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(cert.profileName).font(.headline)
          Spacer()
          statusBadge(cert)
        }
        if let cn = cert.commonName, !cn.isEmpty {
          Text(cn).font(.footnote).foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 2)

      if !cert.teamName.isEmpty {
        LabeledContent("团队名称", value: cert.teamName)
      }
      if !cert.teamIdentifier.isEmpty {
        LabeledContent("Team ID", value: cert.teamIdentifier).monospacedDigit()
      }
      LabeledContent("证书类型", value: cert.kindDescription)
      LabeledContent("支持标识", value: cert.bundleIdentifierPattern).monospacedDigit()
      LabeledContent("到期时间", value: cert.expirationDate.formatted(date: .abbreviated, time: .omitted))
      LabeledContent("组播权限", value: cert.hasMulticastEntitlement ? "已包含" : "无（自动切换 Bonjour）")

      if let status = store.revocationStatus {
        revocationRow(status)
      }

      Button {
        Task { await store.checkRevocation() }
      } label: {
        HStack {
          Label("在线检查证书有效性（OCSP）", systemImage: "checkmark.shield")
          Spacer()
          if store.checkingRevocation { ProgressView() }
        }
      }
      .disabled(store.checkingRevocation)
      .settingAnchor("SigningCertificatePanel/检查证书有效性")

      Button("删除已保存证书", role: .destructive) {
        confirmDelete = true
      }
    }
  }

  private var uploadSection: some View {
    Section {
      Button {
        activePicker = .p12
      } label: {
        HStack {
          Label("选择证书文件 (.p12)", systemImage: "key.fill")
            .labelStyle(SettingsIconLabelStyle(color: .orange))
          Spacer()
          Text(p12Name ?? "点击选择")
            .foregroundStyle(p12Name == nil ? .secondary : .primary)
            .lineLimit(1)
        }
      }
      .settingAnchor("SigningCertificatePanel/上传签名证书")

      Button {
        activePicker = .provision
      } label: {
        HStack {
          Label("选择描述文件 (.mobileprovision)", systemImage: "doc.badge.gearshape.fill")
            .labelStyle(SettingsIconLabelStyle(color: .blue))
          Spacer()
          Text(provisionName ?? "点击选择")
            .foregroundStyle(provisionName == nil ? .secondary : .primary)
            .lineLimit(1)
        }
      }

      Button {
        activePicker = .both
      } label: {
        Label("一次同时选择两个文件", systemImage: "folder.badge.plus")
          .labelStyle(SettingsIconLabelStyle(color: .teal))
      }

      SecureField("证书密码（无密码可留空）", text: $password)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()

      Button {
        performImport()
      } label: {
        HStack {
          Spacer()
          if importing {
            ProgressView().padding(.trailing, 6)
            Text("正在校验并保存…")
          } else {
            Text(store.certificate == nil ? "导入并保存证书" : "替换现有证书").fontWeight(.semibold)
          }
          Spacer()
        }
      }
      .disabled(importing || p12Data == nil || provisionData == nil)
    } header: {
      Text(store.certificate == nil ? "上传签名证书" : "更新 / 替换签名证书")
    } footer: {
      Text("证书与密码仅通过 AES-256-GCM 加密与系统钥匙串保存在本机，不会上传到任何服务器，也不会随设置备份导出。")
    }
  }

  private var signingOptionsSection: some View {
    Section {
      Picker("更新源仓库", selection: repositoryPresetBinding) {
        Text("我的定制版（7QUcc/LiLite，推荐）").tag(SigningUpdateConfig.forkRepository)
        Text("原作者官方（liuliuya2333/LiLite）").tag(SigningUpdateConfig.upstreamRepository)
        Text("自定义仓库").tag("__custom__")
      }
      .settingAnchor("SigningCertificatePanel/更新源仓库")

      if repositoryPresetBinding.wrappedValue == "__custom__" {
        TextField("owner/repo", text: $store.config.repository)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
      }

      Picker("安装标识 (Bundle ID)", selection: $store.config.bundleIDMode) {
        ForEach(SigningBundleIDMode.allCases, id: \.self) { mode in
          Text(mode.title).tag(mode)
        }
      }
      .settingAnchor("SigningCertificatePanel/安装标识")

      if store.config.bundleIDMode == .custom {
        TextField("例如 com.example.lilite", text: $store.config.customBundleID)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
      }

      if let cert = store.certificate {
        let previewID = store.config.resolvedTargetBundleID(
          currentAppBundleID: currentBundleID,
          ipaBundleID: "com.liuliuya.PiliNative",
          certificate: cert
        )
        let ok = cert.supports(bundleIdentifier: previewID)
        HStack {
          Text("目标 Bundle ID").foregroundStyle(.secondary)
          Spacer()
          Text(previewID).font(.footnote.monospaced()).foregroundStyle(ok ? Color.secondary : Color.red)
        }
        if !ok {
          Text("当前描述文件（\(cert.bundleIdentifierPattern)）不覆盖该 Bundle ID，请改为自定义或更换通配符描述文件。")
            .font(.footnote)
            .foregroundStyle(.red)
          if !cert.isWildcard, !cert.bundleIdentifierPattern.isEmpty {
            Button("一键改用描述文件标识（\(cert.bundleIdentifierPattern)）") {
              store.config.bundleIDMode = .custom
              store.config.customBundleID = cert.bundleIdentifierPattern
            }
            .font(.footnote.weight(.medium))
          }
        }
      }

      TextField("自定义应用名称（留空保持原名）", text: $store.config.customDisplayName)

      Picker("安装方式", selection: $store.config.installMode) {
        ForEach(SigningInstallMode.allCases, id: \.self) { mode in
          Text(mode.title).tag(mode)
        }
      }

      DisclosureGroup("高级网络与安装选项", isExpanded: $showAdvanced) {
        TextField("GitHub 加速前缀（可选，如 https://gh-proxy.com/）", text: $store.config.mirrorPrefix)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
        TextField("OTA 清单中继地址", text: $store.config.manifestRelayBase)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
        Toggle("使用局域网 IP 代替 127.0.0.1", isOn: $store.config.useLANAddress)
        Button("恢复默认网络选项") {
          store.config.mirrorPrefix = ""
          store.config.manifestRelayBase = OTAManifest.defaultRelayBase
          store.config.useLANAddress = false
        }
        .font(.footnote)
      }
    } header: {
      Text("签名与更新设置")
    } footer: {
      Text("默认使用「7QUcc/LiLite」定制版更新源：上游有新代码时云端会自动同步并重新打包发布，应用内一键更新可完整保留你的签名证书设置与直播间福袋、送礼物、预言、粉丝团等全部功能。")
    }
  }

  private var repositoryPresetBinding: Binding<String> {
    Binding(
      get: {
        let normalized = store.config.normalizedRepository ?? store.config.repository
        if normalized == SigningUpdateConfig.forkRepository
          || normalized == SigningUpdateConfig.upstreamRepository
        {
          return normalized
        }
        return "__custom__"
      },
      set: { value in
        if value == "__custom__" {
          if store.config.repository == SigningUpdateConfig.forkRepository
            || store.config.repository == SigningUpdateConfig.upstreamRepository
          {
            store.config.repository = ""
          }
        } else {
          store.config.repository = value
        }
      }
    )
  }

  private func statusBadge(_ cert: StoredSigningCertificate) -> some View {
    let text: String
    let color: Color
    if cert.isExpired {
      text = "已过期"
      color = .red
    } else if cert.daysRemaining <= 30 {
      text = "剩余 \(cert.daysRemaining) 天"
      color = .orange
    } else {
      text = "剩余 \(cert.daysRemaining) 天"
      color = .green
    }
    return Text(text)
      .font(.caption.weight(.semibold))
      .foregroundStyle(.white)
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .background(color, in: Capsule())
  }

  @ViewBuilder
  private func revocationRow(_ status: CodeSigner.RevocationStatus) -> some View {
    switch status {
    case .valid(let date):
      LabeledContent("OCSP 状态") {
        VStack(alignment: .trailing, spacing: 2) {
          Text("有效（未吊销）").foregroundStyle(.green).fontWeight(.medium)
          if let date {
            Text("证书到期：\(date.formatted(date: .abbreviated, time: .omitted))")
              .font(.caption2).foregroundStyle(.secondary)
          }
        }
      }
    case .revoked:
      LabeledContent("OCSP 状态") {
        Text("已被 Apple 吊销").foregroundStyle(.red).fontWeight(.semibold)
      }
    case .unknown(_, let detail):
      LabeledContent("OCSP 状态") {
        Text(detail ?? "无法确认").foregroundStyle(.secondary).font(.footnote)
      }
    }
  }

  private func handlePickedURLs(_ urls: [URL], expected: CertPickerKind) {
    guard !urls.isEmpty else { return }
    Task {
      do {
        let loaded: [(Data, String)] = try await Task.detached(priority: .userInitiated) {
          var items: [(Data, String)] = []
          for url in urls.prefix(4) {
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0 && size <= 4 * 1024 * 1024 else {
              throw ServiceError("文件「\(url.lastPathComponent)」为空或超过 4 MB 限制")
            }
            let bytes = try Data(contentsOf: url)
            items.append((bytes, url.lastPathComponent))
          }
          return items
        }.value

        for (data, name) in loaded {
          let ext = (name as NSString).pathExtension.lowercased()
          let looksLikeProvision =
            ext == "mobileprovision"
            || (data.range(of: Data("<?xml".utf8)) != nil
              && data.range(of: Data("</plist>".utf8)) != nil)
          let looksLikeP12 = (ext == "p12" || ext == "pfx")

          switch expected {
          case .p12:
            if looksLikeProvision && !looksLikeP12 {
              provisionData = data
              provisionName = name
            } else {
              p12Data = data
              p12Name = name
            }
          case .provision:
            if looksLikeP12 && !looksLikeProvision {
              p12Data = data
              p12Name = name
            } else {
              provisionData = data
              provisionName = name
            }
          case .both:
            if looksLikeProvision {
              provisionData = data
              provisionName = name
            } else {
              p12Data = data
              p12Name = name
            }
          }
        }
      } catch {
        message = error.localizedDescription
      }
    }
  }

  private func performImport() {
    guard let p12Data, let provisionData else { return }
    importing = true
    let p12Name = p12Name ?? "cert.p12"
    let provName = provisionName ?? "embedded.mobileprovision"
    let pass = password
    Task {
      defer { importing = false }
      do {
        let saved = try await store.importCertificate(
          p12Data: p12Data,
          p12FileName: p12Name,
          provisionData: provisionData,
          provisionFileName: provName,
          password: pass
        )
        self.p12Data = nil
        self.p12Name = nil
        self.provisionData = nil
        self.provisionName = nil
        self.password = ""
        message = "证书导入成功：\(saved.profileName)（剩余 \(saved.daysRemaining) 天）"
      } catch {
        message = error.localizedDescription
      }
    }
  }
}

struct AppSelfUpdateProgressSheet: View {
  @ObservedObject private var updater = AppSelfUpdater.shared
  @State private var sharingURL: URL?

  var body: some View {
    PiliNavigationStack {
      VStack(spacing: 20) {
        Spacer(minLength: 8)
        stageBody
        Spacer(minLength: 8)
      }
      .padding(24)
      .navigationTitle("一键签名更新")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(updater.stage.isBusy ? "取消" : "关闭") {
            if updater.stage.isBusy {
              updater.cancel()
            }
            updater.dismissSheet()
          }
        }
      }
      .sheet(isPresented: Binding(get: { sharingURL != nil }, set: { if !$0 { sharingURL = nil } })) {
        if let url = sharingURL {
          SignedIPAShareSheet(fileURL: url)
        }
      }
    }
  }

  @ViewBuilder
  private var stageBody: some View {
    switch updater.stage {
    case .idle:
      ContentUnavailableView("准备就绪", systemImage: "arrow.down.app")

    case .checking:
      ProgressView().controlSize(.large)
      Text("正在获取最新版本信息…").font(.headline)

    case .downloading(let version, let progress, let received, let total):
      Image(systemName: "arrow.down.circle.fill")
        .font(.system(size: 46))
        .foregroundStyle(Color.accentColor)
      Text("正在下载 \(version)").font(.headline)
      ProgressView(value: progress).progressViewStyle(.linear)
      Text(
        "\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: max(total, received), countStyle: .file))（\(Int((progress * 100).rounded()))%）"
      )
      .font(.footnote).foregroundStyle(.secondary).monospacedDigit()

    case .extracting(let version):
      ProgressView().controlSize(.large)
      Text("正在解压 \(version) 安装包…").font(.headline)

    case .signing(let version):
      ProgressView().controlSize(.large)
      Text("正在使用本机证书签名 \(version)…").font(.headline)
      Text("正在写入描述文件、权限与 Mach-O 代码签名").font(.footnote).foregroundStyle(.secondary)

    case .packing(let version):
      ProgressView().controlSize(.large)
      Text("正在重新打包已签名 IPA（\(version)）…").font(.headline)

    case .ready(let build):
      signedBuildView(build, statusText: build.itmsURL != nil ? "已向系统发起安装请求，请在弹窗中点击「安装」" : "签名完成，可导出或分享 IPA", progress: nil)

    case .transferring(let build, let sent, let total):
      let fraction = total > 0 ? min(1, max(0, Double(sent) / Double(total))) : 0
      signedBuildView(
        build,
        statusText: "正在向系统传输已签名安装包（\(Int((fraction * 100).rounded()))%）",
        progress: fraction
      )

    case .installing(let build):
      signedBuildView(
        build,
        statusText: "安装包已全部传输给系统，正在完成安装，可返回桌面查看进度",
        progress: 1.0
      )

    case .failed(let errorMessage):
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 46))
        .foregroundStyle(.orange)
      Text("签名更新未完成").font(.headline)
      Text(errorMessage)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button {
        updater.startOneClickUpdate()
      } label: {
        Label("重试", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
    }
  }

  @ViewBuilder
  private func signedBuildView(
    _ build: AppSelfUpdater.SignedBuild,
    statusText: String,
    progress: Double?
  ) -> some View {
    Image(systemName: "checkmark.seal.fill")
      .font(.system(size: 48))
      .foregroundStyle(.green)

    VStack(spacing: 4) {
      Text("\(build.displayName) \(build.versionTag)").font(.title3.weight(.semibold))
      Text(
        "\(build.bundleIdentifier) · \(ByteCountFormatter.string(fromByteCount: build.fileSize, countStyle: .file))"
      )
      .font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }

    Text(statusText)
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)

    if let progress {
      ProgressView(value: progress).progressViewStyle(.linear)
    }

    VStack(spacing: 10) {
      if build.itmsURL != nil {
        Button {
          updater.triggerSystemInstall(build)
        } label: {
          Label("唤起系统安装", systemImage: "square.and.arrow.down.fill")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
      }

      if build.safariInstallURL != nil {
        Button {
          updater.openSafariInstaller(build)
        } label: {
          Label("通过 Safari 触发安装", systemImage: "safari")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
      }

      Button {
        sharingURL = build.signedIPAURL
      } label: {
        Label("导出 / 分享已签名 IPA", systemImage: "square.and.arrow.up")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
    }

    if build.isSelfUpdate {
      Text("提示：覆盖安装当前应用时，系统下载完毕后会自动退出并重启应用；如部分 iOS 版本限制应用自覆盖，可直接点击上方「导出 / 分享已签名 IPA」进行安装。")
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
  }
}

private enum CertPickerKind: String, Identifiable {
  case p12
  case provision
  case both
  var id: String { rawValue }
}

private struct SigningDocumentPicker: UIViewControllerRepresentable {
  let allowsMultiple: Bool
  let onPick: ([URL]) -> Void
  let onCancel: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    picker.allowsMultipleSelection = allowsMultiple
    picker.shouldShowFileExtensions = true
    picker.delegate = context.coordinator
    return picker
  }

  func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void
    init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
      self.onPick = onPick
      self.onCancel = onCancel
    }
    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
      onPick(urls)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      onCancel()
    }
  }
}

private struct SignedIPAShareSheet: UIViewControllerRepresentable {
  let fileURL: URL
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
  }
  func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
