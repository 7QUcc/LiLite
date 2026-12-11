import CryptoKit
import Foundation
import PiliArchive
import SignKit
import SwiftUI
import UIKit

@MainActor final class AppSelfUpdater: ObservableObject {
  static let shared = AppSelfUpdater()

  enum Stage: Equatable {
    case idle
    case checking
    case downloading(version: String, progress: Double, received: Int64, total: Int64)
    case extracting(version: String)
    case signing(version: String)
    case packing(version: String)
    case ready(SignedBuild)
    case transferring(SignedBuild, sent: Int64, total: Int64)
    case installing(SignedBuild)
    case failed(String)

    var isBusy: Bool {
      switch self {
      case .checking, .downloading, .extracting, .signing, .packing: return true
      default: return false
      }
    }

    var signedBuild: SignedBuild? {
      switch self {
      case .ready(let b), .transferring(let b, _, _), .installing(let b): return b
      default: return nil
      }
    }
  }

  struct SignedBuild: Equatable, Sendable {
    let versionTag: String
    let bundleIdentifier: String
    let displayName: String
    let shortVersion: String
    let signedIPAURL: URL
    let fileSize: Int64
    let isSelfUpdate: Bool
    let itmsURL: URL?
    let safariInstallURL: URL?
  }

  @Published private(set) var stage: Stage = .idle
  @Published var showProgressSheet = false

  private var activeTask: Task<Void, Never>?
  private var installer: LocalOTAInstaller?
  private var downloadControl: IPADownloadHandle?

  private init() {}

  func startOneClickUpdate(release: UpstreamRelease? = nil) {
    guard !stage.isBusy else {
      showProgressSheet = true
      return
    }
    guard let cert = SigningCertificateStore.shared.certificate else {
      stage = .failed("请先在设置中上传签名证书（.p12）和描述文件（.mobileprovision）")
      showProgressSheet = true
      return
    }
    if cert.isExpired {
      stage = .failed("当前签名证书已过期，请先更新证书后再签名安装")
      showProgressSheet = true
      return
    }

    stopInstaller()
    activeTask?.cancel()
    showProgressSheet = true
    stage = .checking

    let config = SigningCertificateStore.shared.config
    let currentBundleID = Bundle.main.bundleIdentifier

    activeTask = Task {
      do {
        // 1. Fetch latest release with an IPA asset (or use supplied release if it already has an IPA).
        let targetRelease: UpstreamRelease
        let ipaAsset: UpstreamRelease.Asset
        if let release, let found = release.preferredIPAAsset {
          targetRelease = release
          ipaAsset = found
        } else {
          let fetched = try await ReleaseUpdates.fetchLatestInstallableRelease(config: config)
          try Task.checkCancellation()
          guard let found = fetched.preferredIPAAsset else {
            throw ServiceError("最新发布版本（\(fetched.tag_name)）中未找到 .ipa 安装包")
          }
          targetRelease = fetched
          ipaAsset = found
        }

        // 2. Download unsigned IPA (with SHA-256 disk cache reuse).
        let downloadURL = config.rewrittenDownloadURL(ipaAsset.downloadURL)
        let unsignedIPA = try await downloadOrReuseIPA(
          asset: ipaAsset,
          url: downloadURL,
          versionTag: targetRelease.tag_name
        )
        try Task.checkCancellation()

        // 3. Extract, adjust multicast flag if profile lacks it, sign with Zsign, repack.
        let versionTag = targetRelease.tag_name
        stage = .extracting(version: versionTag)

        let signedResult = try await Task.detached(priority: .userInitiated) { [weak self] () throws -> (URL, IPABundleMetadata, String, String, Int64) in
          let fm = FileManager.default
          let workDir = fm.temporaryDirectory.appendingPathComponent(
            "pili-sign-work-\(UUID().uuidString)", isDirectory: true)
          try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
          defer { try? fm.removeItem(at: workDir) }

          let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
          let meta = try IPAArchive.extract(from: unsignedIPA, to: extractDir)
          try Task.checkCancellation()

          // Match multicast capability with the uploaded provisioning profile.
          if !cert.hasMulticastEntitlement {
            Self.disableMulticastDiscoveryFlag(in: meta.appDirectory)
          }

          let targetBundleID = config.resolvedTargetBundleID(
            currentAppBundleID: currentBundleID,
            ipaBundleID: meta.bundleIdentifier,
            certificate: cert
          )
          guard cert.supports(bundleIdentifier: targetBundleID) else {
            throw ServiceError(
              "描述文件（\(cert.bundleIdentifierPattern)）不支持目标 Bundle ID「\(targetBundleID)」。请在签名设置中调整安装标识或更换通配符描述文件。"
            )
          }

          let customName = config.customDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
          let targetDisplayName = customName.isEmpty ? meta.displayName : customName

          await MainActor.run { self?.stage = .signing(version: versionTag) }
          try SigningCertificateStore.withMaterializedFiles { p12URL, provURL, password in
            try CodeSigner.sign(
              CodeSigner.SignRequest(
                appDirectory: meta.appDirectory,
                provisionFile: provURL,
                p12File: p12URL,
                password: password,
                bundleIdentifier: targetBundleID == meta.bundleIdentifier ? nil : targetBundleID,
                displayName: customName.isEmpty ? nil : customName
              )
            )
          }
          try Task.checkCancellation()

          guard CodeSigner.isSigned(executable: meta.executableURL) else {
            throw ServiceError("签名后校验未通过，主程序未能写入有效签名")
          }

          await MainActor.run { self?.stage = .packing(version: versionTag) }
          let outputDir = try Self.signedOutputDirectory()
          // Clean up older signed artifacts so disk stays tidy.
          if let old = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) {
            for item in old where item.pathExtension == "ipa" {
              try? fm.removeItem(at: item)
            }
          }
          let safeTag = versionTag.replacingOccurrences(of: "/", with: "_")
          let signedIPA = outputDir.appendingPathComponent("LiLite-\(safeTag)-signed.ipa")
          try IPAArchive.pack(payloadRoot: extractDir, to: signedIPA, compress: true)
          let size = Int64((try? signedIPA.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
          return (signedIPA, meta, targetBundleID, targetDisplayName, size)
        }.value

        try Task.checkCancellation()
        let (signedIPA, meta, targetBundleID, targetDisplayName, fileSize) = signedResult
        let isSelfUpdate = (currentBundleID != nil && targetBundleID == currentBundleID)

        if config.installMode == .exportOnly {
          let build = SignedBuild(
            versionTag: versionTag,
            bundleIdentifier: targetBundleID,
            displayName: targetDisplayName,
            shortVersion: meta.shortVersion,
            signedIPAURL: signedIPA,
            fileSize: fileSize,
            isSelfUpdate: isSelfUpdate,
            itmsURL: nil,
            safariInstallURL: nil
          )
          stage = .ready(build)
          return
        }

        // 4. Start local OTA installer server and trigger system install prompt.
        let server = LocalOTAInstaller(
          ipaURL: signedIPA,
          bundleIdentifier: targetBundleID,
          title: targetDisplayName,
          version: meta.shortVersion,
          relayBase: config.effectiveRelayBase,
          useLANAddress: config.useLANAddress
        ) { [weak self] event in
          Task { @MainActor [weak self] in
            self?.handleTransferEvent(event)
          }
        }
        self.installer = server
        let endpoints = try await server.start()
        try Task.checkCancellation()

        let build = SignedBuild(
          versionTag: versionTag,
          bundleIdentifier: targetBundleID,
          displayName: targetDisplayName,
          shortVersion: meta.shortVersion,
          signedIPAURL: signedIPA,
          fileSize: fileSize,
          isSelfUpdate: isSelfUpdate,
          itmsURL: endpoints.itmsURL,
          safariInstallURL: endpoints.safariInstallURL
        )
        stage = .ready(build)
        triggerSystemInstall(build)
      } catch is CancellationError {
        stopInstaller()
        stage = .idle
      } catch {
        stopInstaller()
        stage = .failed(error.localizedDescription)
      }
    }
  }

  func triggerSystemInstall(_ build: SignedBuild) {
    guard let url = build.itmsURL else { return }
    UIApplication.shared.open(url)
  }

  func openSafariInstaller(_ build: SignedBuild) {
    guard let url = build.safariInstallURL else { return }
    UIApplication.shared.open(url)
  }

  func cancel() {
    activeTask?.cancel()
    activeTask = nil
    downloadControl?.cancel()
    downloadControl = nil
    stopInstaller()
    stage = .idle
  }

  func dismissSheet() {
    showProgressSheet = false
    if !stage.isBusy, case .failed = stage {
      stage = .idle
    }
  }

  private func stopInstaller() {
    installer?.stop()
    installer = nil
  }

  private func handleTransferEvent(_ event: LocalOTAInstaller.TransferEvent) {
    guard let build = stage.signedBuild else { return }
    switch event {
    case .manifestRequested:
      break
    case .sending(let sent, let total):
      stage = .transferring(build, sent: sent, total: total)
    case .transferFinished:
      stage = .installing(build)
      // Give appstored a short grace period before shutting down the silent keep-alive.
      Task {
        try? await Task.sleep(for: .seconds(8))
        if case .installing(let current) = stage, current == build {
          stopInstaller()
        }
      }
    case .failed(let message):
      stage = .failed("向系统传输安装包中断：\(message)")
    }
  }

  private func downloadOrReuseIPA(
    asset: UpstreamRelease.Asset,
    url: URL,
    versionTag: String
  ) async throws -> URL {
    let cacheDir = try Self.unsignedCacheDirectory()
    let safeName = asset.name.replacingOccurrences(of: "/", with: "_")
    let cachedURL = cacheDir.appendingPathComponent("\(versionTag)-\(safeName)")

    if FileManager.default.fileExists(atPath: cachedURL.path) {
      let valid = await Task.detached(priority: .utility) {
        Self.verifyCachedIPA(at: cachedURL, expectedSize: asset.size, expectedDigest: asset.digest)
      }.value
      if valid {
        return cachedURL
      }
      try? FileManager.default.removeItem(at: cachedURL)
    }

    stage = .downloading(version: versionTag, progress: 0, received: 0, total: asset.size)
    let handle = IPADownloadHandle()
    self.downloadControl = handle
    defer { self.downloadControl = nil }

    let tempFile = try await handle.download(from: url) { [weak self] received, total in
      let expected = total > 0 ? total : asset.size
      let fraction = expected > 0 ? min(1, max(0, Double(received) / Double(expected))) : 0
      Task { @MainActor [weak self] in
        self?.stage = .downloading(
          version: versionTag, progress: fraction, received: received, total: expected)
      }
    }

    let valid = await Task.detached(priority: .utility) {
      Self.verifyCachedIPA(at: tempFile, expectedSize: 0, expectedDigest: asset.digest)
    }.value
    guard valid else {
      try? FileManager.default.removeItem(at: tempFile)
      throw ServiceError("下载的 IPA 文件校验失败，请重试")
    }

    let fm = FileManager.default
    if fm.fileExists(atPath: cachedURL.path) {
      try? fm.removeItem(at: cachedURL)
    }
    try fm.moveItem(at: tempFile, to: cachedURL)
    return cachedURL
  }

  nonisolated private static func verifyCachedIPA(
    at url: URL,
    expectedSize: Int64,
    expectedDigest: String?
  ) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    guard let magic = try? handle.read(upToCount: 4),
      magic == Data([0x50, 0x4B, 0x03, 0x04])
    else { return false }
    let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    if expectedSize > 0 && size != expectedSize { return false }
    guard size > 0 && size <= 512 * 1024 * 1024 else { return false }
    if let expectedDigest, expectedDigest.hasPrefix("sha256:") {
      let targetHex = String(expectedDigest.dropFirst("sha256:".count)).lowercased()
      try? handle.seek(toOffset: 0)
      var hasher = SHA256()
      while let chunk = try? handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
        hasher.update(data: chunk)
      }
      let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
      return actualHex == targetHex
    }
    return true
  }

  nonisolated private static func disableMulticastDiscoveryFlag(in appDirectory: URL) {
    let plistURL = appDirectory.appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
      var dict = try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil) as? [String: Any],
      dict["PiliMulticastDiscovery"] as? Bool == true
    else { return }
    dict["PiliMulticastDiscovery"] = false
    if let updated = try? PropertyListSerialization.data(
      fromPropertyList: dict, format: .xml, options: 0)
    {
      try? updated.write(to: plistURL, options: .atomic)
    }
  }

  nonisolated private static func unsignedCacheDirectory() throws -> URL {
    let fm = FileManager.default
    let base = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent("UnsignedIPA", isDirectory: true)
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }

  nonisolated private static func signedOutputDirectory() throws -> URL {
    let fm = FileManager.default
    let base = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let dir = base.appendingPathComponent("SignedIPA", isDirectory: true)
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    return dir
  }
}

private final class IPADownloadHandle: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var session: URLSession?
  private var task: URLSessionDownloadTask?
  private var continuation: CheckedContinuation<URL, Error>?
  private var onProgress: (@Sendable (Int64, Int64) -> Void)?
  private var finished = false

  func download(
    from url: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> URL {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("LiLite", forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: request)
        lock.lock()
        self.session = session
        self.task = task
        self.continuation = continuation
        self.onProgress = onProgress
        lock.unlock()
        task.resume()
      }
    } onCancel: {
      self.cancel()
    }
  }

  func cancel() {
    lock.lock()
    let t = task
    let s = session
    lock.unlock()
    t?.cancel()
    s?.invalidateAndCancel()
    finish(.failure(CancellationError()))
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    lock.lock()
    let cb = onProgress
    lock.unlock()
    cb?(totalBytesWritten, totalBytesExpectedToWrite)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      finish(.failure(ServiceError("下载安装包失败（HTTP \(http.statusCode)）")))
      return
    }
    let fm = FileManager.default
    let dest = fm.temporaryDirectory.appendingPathComponent("pili-dl-\(UUID().uuidString).ipa")
    do {
      if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
      try fm.moveItem(at: location, to: dest)
      finish(.success(dest))
    } catch {
      finish(.failure(error))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      if (error as? URLError)?.code == .cancelled {
        finish(.failure(CancellationError()))
      } else {
        finish(.failure(ServiceError("下载安装包失败：\(error.localizedDescription)")))
      }
    }
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    ServerCertificatePolicy.respond(to: challenge, completion: completionHandler)
  }

  private func finish(_ result: Result<URL, Error>) {
    lock.lock()
    guard !finished else {
      lock.unlock()
      return
    }
    finished = true
    let cont = continuation
    let sess = session
    continuation = nil
    onProgress = nil
    task = nil
    session = nil
    lock.unlock()
    sess?.finishTasksAndInvalidate()
    cont?.resume(with: result)
  }
}
