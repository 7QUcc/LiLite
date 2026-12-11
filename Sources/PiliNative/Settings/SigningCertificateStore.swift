import CryptoKit
import Foundation
import Security
import SignKit

struct StoredSigningCertificate: Codable, Equatable, Sendable {
  let profileName: String
  let profileUUID: String
  let teamName: String
  let teamIdentifier: String
  let applicationIdentifierPattern: String
  let bundleIdentifierPattern: String
  let isWildcard: Bool
  let provisionsAllDevices: Bool
  let provisionedDeviceCount: Int
  let hasMulticastEntitlement: Bool
  let creationDate: Date
  let expirationDate: Date
  let commonName: String?
  let p12FileName: String
  let provisionFileName: String
  let importedAt: Date

  var kindDescription: String {
    if provisionsAllDevices { return "企业证书 (In-House)" }
    if provisionedDeviceCount > 0 { return "开发 / Ad-Hoc（\(provisionedDeviceCount) 台设备）" }
    return "分发描述文件"
  }

  var isExpired: Bool { expirationDate <= Date() }

  var daysRemaining: Int {
    let seconds = expirationDate.timeIntervalSinceNow
    if seconds <= 0 { return 0 }
    return Int(ceil(seconds / 86_400))
  }

  func supports(bundleIdentifier: String) -> Bool {
    let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !bundleIdentifierPattern.isEmpty else { return false }
    if bundleIdentifierPattern == "*" { return true }
    if bundleIdentifierPattern.hasSuffix(".*") {
      let prefix = String(bundleIdentifierPattern.dropLast(1))
      return trimmed.hasPrefix(prefix) && trimmed.count > prefix.count
    }
    return trimmed == bundleIdentifierPattern
  }
}

enum SigningBundleIDMode: String, CaseIterable, Codable, Sendable {
  case inPlace = "in_place"
  case original = "original"
  case custom = "custom"

  var title: String {
    switch self {
    case .inPlace: return "覆盖当前应用（保留数据）"
    case .original: return "保留原安装包标识"
    case .custom: return "自定义 Bundle ID"
    }
  }
}

enum SigningInstallMode: String, CaseIterable, Codable, Sendable {
  case otaLocal = "ota_local"
  case exportOnly = "export_only"

  var title: String {
    switch self {
    case .otaLocal: return "应用内一键 OTA 安装"
    case .exportOnly: return "签名后导出 / 分享 IPA"
    }
  }
}

struct SigningUpdateConfig: Codable, Equatable, Sendable {
  static let defaultRepository = "7QUcc/LiLite"
  static let forkRepository = "7QUcc/LiLite"
  static let upstreamRepository = "liuliuya2333/LiLite"

  var repository: String = Self.defaultRepository
  var mirrorPrefix: String = ""
  var bundleIDMode: SigningBundleIDMode = .inPlace
  var customBundleID: String = ""
  var customDisplayName: String = ""
  var installMode: SigningInstallMode = .otaLocal
  var manifestRelayBase: String = OTAManifest.defaultRelayBase
  var useLANAddress: Bool = false

  static let storageKey = "signing.update.config.v1"

  static func load(_ defaults: UserDefaults = .standard) -> Self {
    guard let data = defaults.data(forKey: storageKey),
      let decoded = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return decoded
  }

  func save(_ defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) {
      defaults.set(data, forKey: Self.storageKey)
    }
  }

  var normalizedRepository: String? {
    var trimmed = repository.trimmingCharacters(in: .whitespacesAndNewlines)
    if let range = trimmed.range(of: "github.com/", options: .caseInsensitive) {
      trimmed = String(trimmed[range.upperBound...])
    }
    if trimmed.hasSuffix(".git") {
      trimmed = String(trimmed.dropLast(4))
    }
    trimmed = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let parts = trimmed.split(separator: "/").map(String.init)
    guard parts.count == 2,
      parts.allSatisfy({ part in
        !part.isEmpty && part.count <= 100
          && part.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "."
          }
      })
    else { return nil }
    return parts[0] + "/" + parts[1]
  }

  var effectiveRelayBase: String {
    let trimmed = manifestRelayBase.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? OTAManifest.defaultRelayBase : trimmed
  }

  func resolvedTargetBundleID(
    currentAppBundleID: String?,
    ipaBundleID: String,
    certificate: StoredSigningCertificate
  ) -> String {
    switch bundleIDMode {
    case .inPlace:
      if let currentAppBundleID, !currentAppBundleID.isEmpty {
        return currentAppBundleID
      }
      return ipaBundleID
    case .original:
      return ipaBundleID
    case .custom:
      let custom = customBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
      if !custom.isEmpty { return custom }
      if !certificate.isWildcard, !certificate.bundleIdentifierPattern.isEmpty {
        return certificate.bundleIdentifierPattern
      }
      return ipaBundleID
    }
  }

  func rewrittenDownloadURL(_ original: URL) -> URL {
    let prefix = mirrorPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prefix.isEmpty,
      let base = URL(string: prefix),
      base.scheme?.lowercased() == "https"
    else { return original }
    let joined = prefix.hasSuffix("/") ? prefix + original.absoluteString : prefix + "/" + original.absoluteString
    return URL(string: joined) ?? original
  }
}

@MainActor final class SigningCertificateStore: ObservableObject {
  static let shared = SigningCertificateStore()

  @Published private(set) var certificate: StoredSigningCertificate?
  @Published private(set) var revocationStatus: CodeSigner.RevocationStatus?
  @Published private(set) var checkingRevocation = false
  @Published var config: SigningUpdateConfig {
    didSet { config.save() }
  }

  private static let keychainService = "PiliNative.SigningCert"
  private static let keyAccount = "aes-key"
  private static let passwordAccount = "p12-password"
  private static let metadataAccount = "metadata"
  private static let p12BlobAccount = "cert-p12-enc"
  private static let provisionBlobAccount = "profile-mobileprovision-enc"
  private static let maxKeychainBlobBytes = 512 * 1024
  private static let maxP12Bytes = 4 * 1024 * 1024
  private static let maxProvisionBytes = 4 * 1024 * 1024

  private init() {
    self.config = SigningUpdateConfig.load()
    self.certificate = Self.readMetadata()
  }

  func reload() {
    certificate = Self.readMetadata()
  }

  func importCertificate(
    p12Data: Data,
    p12FileName: String,
    provisionData: Data,
    provisionFileName: String,
    password: String
  ) async throws -> StoredSigningCertificate {
    let result = try await Task.detached(priority: .userInitiated) {
      try Self.validateAndPersist(
        p12Data: p12Data,
        p12FileName: p12FileName,
        provisionData: provisionData,
        provisionFileName: provisionFileName,
        password: password
      )
    }.value
    self.certificate = result
    self.revocationStatus = nil
    return result
  }

  func removeCertificate() throws {
    try Self.deleteStoredMaterial()
    self.certificate = nil
    self.revocationStatus = nil
  }

  func checkRevocation() async {
    guard !checkingRevocation, certificate != nil else { return }
    checkingRevocation = true
    defer { checkingRevocation = false }
    let status = await Task.detached(priority: .userInitiated) { () -> CodeSigner.RevocationStatus in
      do {
        return try await Self.withMaterializedFilesAsync { p12URL, provURL, password in
          await CodeSigner.checkRevocation(provisionFile: provURL, p12File: p12URL, password: password)
        }
      } catch {
        return .unknown(expirationDate: nil, detail: error.localizedDescription)
      }
    }.value
    self.revocationStatus = status
  }

  nonisolated static func withMaterializedFiles<T>(
    _ body: (URL, URL, String) throws -> T
  ) throws -> T {
    let (p12Data, provData, password) = try loadDecryptedMaterial()
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent("pili-cert-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    let p12URL = work.appendingPathComponent("cert.p12")
    let provURL = work.appendingPathComponent("profile.mobileprovision")
    try p12Data.write(to: p12URL, options: .completeFileProtection)
    try provData.write(to: provURL, options: .completeFileProtection)
    return try body(p12URL, provURL, password)
  }

  nonisolated static func withMaterializedFilesAsync<T>(
    _ body: (URL, URL, String) async throws -> T
  ) async throws -> T {
    let (p12Data, provData, password) = try loadDecryptedMaterial()
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent("pili-cert-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    let p12URL = work.appendingPathComponent("cert.p12")
    let provURL = work.appendingPathComponent("profile.mobileprovision")
    try p12Data.write(to: p12URL, options: .completeFileProtection)
    try provData.write(to: provURL, options: .completeFileProtection)
    return try await body(p12URL, provURL, password)
  }

  // MARK: - Private validation & encrypted persistence

  nonisolated private static func validateAndPersist(
    p12Data: Data,
    p12FileName: String,
    provisionData: Data,
    provisionFileName: String,
    password: String
  ) throws -> StoredSigningCertificate {
    guard !p12Data.isEmpty, p12Data.count <= maxP12Bytes else {
      throw ServiceError("证书文件 (.p12) 为空或体积过大")
    }
    guard !provisionData.isEmpty, provisionData.count <= maxProvisionBytes else {
      throw ServiceError("描述文件 (.mobileprovision) 为空或体积过大")
    }

    let profile = try ProvisioningProfile(data: provisionData)
    let commonName = try verifyP12(p12Data: p12Data, password: password, profile: profile, provisionData: provisionData)

    let folder = try storageDirectory()
    let masterKey = SymmetricKey(size: .bits256)
    let keyBytes = masterKey.withUnsafeBytes { Data($0) }

    let sealedP12 = try AES.GCM.seal(p12Data, using: masterKey).combined
    let sealedProv = try AES.GCM.seal(provisionData, using: masterKey).combined
    guard let sealedP12, let sealedProv else {
      throw ServiceError("无法加密保存签名证书")
    }

    let metadata = StoredSigningCertificate(
      profileName: profile.name,
      profileUUID: profile.uuid,
      teamName: profile.teamName,
      teamIdentifier: profile.primaryTeamIdentifier,
      applicationIdentifierPattern: profile.applicationIdentifierPattern,
      bundleIdentifierPattern: profile.bundleIdentifierPattern,
      isWildcard: profile.isWildcard,
      provisionsAllDevices: profile.provisionsAllDevices,
      provisionedDeviceCount: profile.provisionedDevices.count,
      hasMulticastEntitlement: profile.hasMulticastEntitlement,
      creationDate: profile.creationDate,
      expirationDate: profile.expirationDate,
      commonName: commonName,
      p12FileName: p12FileName,
      provisionFileName: provisionFileName,
      importedAt: Date()
    )
    let metaBytes = try JSONEncoder().encode(metadata)

    try sealedP12.write(
      to: folder.appendingPathComponent("cert.p12.enc"),
      options: [.atomic, .completeFileProtection]
    )
    try sealedProv.write(
      to: folder.appendingPathComponent("profile.mobileprovision.enc"),
      options: [.atomic, .completeFileProtection]
    )
    try saveKeychainItem(account: keyAccount, data: keyBytes)
    try saveKeychainItem(account: passwordAccount, data: Data(password.utf8))
    if sealedP12.count <= maxKeychainBlobBytes {
      try? saveKeychainItem(account: p12BlobAccount, data: sealedP12)
    } else {
      deleteKeychainItem(account: p12BlobAccount)
    }
    if sealedProv.count <= maxKeychainBlobBytes {
      try? saveKeychainItem(account: provisionBlobAccount, data: sealedProv)
    } else {
      deleteKeychainItem(account: provisionBlobAccount)
    }
    try saveKeychainItem(account: metadataAccount, data: metaBytes)

    return metadata
  }

  nonisolated private static func verifyP12(
    p12Data: Data,
    password: String,
    profile: ProvisioningProfile,
    provisionData: Data
  ) throws -> String? {
    var rawItems: CFArray?
    let options: [String: Any] = [kSecImportExportPassphrase as String: password]
    let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &rawItems)
    if status == errSecAuthFailed {
      throw ServiceError("证书密码不正确，请核对后重新导入")
    }
    if status == errSecSuccess,
      let items = rawItems as? [[String: Any]],
      let first = items.first,
      let identityRef = first[kSecImportItemIdentity as String]
    {
      let identity = identityRef as! SecIdentity
      var certRef: SecCertificate?
      if SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess, let cert = certRef {
        let certDER = SecCertificateCopyData(cert) as Data
        if !profile.developerCertificates.isEmpty && !profile.containsCertificate(der: certDER) {
          throw ServiceError("所选 .p12 证书与 .mobileprovision 描述文件不匹配，请使用同一套签名证书")
        }
        return SecCertificateCopySubjectSummary(cert) as String?
      }
    }

    // Fallback to OpenSSL legacy provider inside SignKit for older RC2/3DES-encrypted .p12 archives.
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("pili-p12-check-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temp) }
    let p12URL = temp.appendingPathComponent("check.p12")
    let provURL = temp.appendingPathComponent("check.mobileprovision")
    try p12Data.write(to: p12URL)
    try provisionData.write(to: provURL)
    guard CodeSigner.verifyP12Password(p12File: p12URL, password: password, provisionFile: provURL) else {
      throw ServiceError("无法解析 .p12 证书或证书密码不正确")
    }
    return nil
  }

  nonisolated private static func loadDecryptedMaterial() throws -> (Data, Data, String) {
    guard let keyData = readKeychainItem(account: keyAccount),
      let passwordData = readKeychainItem(account: passwordAccount)
    else {
      throw ServiceError("尚未上传签名证书，请先在设置中导入 .p12 和描述文件")
    }
    let folder = try storageDirectory()
    let p12URL = folder.appendingPathComponent("cert.p12.enc")
    let provURL = folder.appendingPathComponent("profile.mobileprovision.enc")

    let encP12: Data
    if let fromKeychain = readKeychainItem(account: p12BlobAccount), !fromKeychain.isEmpty {
      encP12 = fromKeychain
      if !FileManager.default.fileExists(atPath: p12URL.path) {
        try? fromKeychain.write(to: p12URL, options: [.atomic, .completeFileProtection])
      }
    } else if let fromDisk = try? Data(contentsOf: p12URL), !fromDisk.isEmpty {
      encP12 = fromDisk
      if fromDisk.count <= maxKeychainBlobBytes {
        try? saveKeychainItem(account: p12BlobAccount, data: fromDisk)
      }
    } else {
      throw ServiceError("签名证书文件缺失（可能是重装应用后本地沙盒被清空），请先在「签名证书设置」中重新导入 .p12 与描述文件")
    }

    let encProv: Data
    if let fromKeychain = readKeychainItem(account: provisionBlobAccount), !fromKeychain.isEmpty {
      encProv = fromKeychain
      if !FileManager.default.fileExists(atPath: provURL.path) {
        try? fromKeychain.write(to: provURL, options: [.atomic, .completeFileProtection])
      }
    } else if let fromDisk = try? Data(contentsOf: provURL), !fromDisk.isEmpty {
      encProv = fromDisk
      if fromDisk.count <= maxKeychainBlobBytes {
        try? saveKeychainItem(account: provisionBlobAccount, data: fromDisk)
      }
    } else {
      throw ServiceError("描述文件缺失（可能是重装应用后本地沙盒被清空），请先在「签名证书设置」中重新导入 .p12 与描述文件")
    }

    let key = SymmetricKey(data: keyData)
    let p12Data = try AES.GCM.open(try AES.GCM.SealedBox(combined: encP12), using: key)
    let provData = try AES.GCM.open(try AES.GCM.SealedBox(combined: encProv), using: key)
    let password = String(decoding: passwordData, as: UTF8.self)
    return (p12Data, provData, password)
  }

  nonisolated private static func hasStoredMaterial() -> Bool {
    guard readKeychainItem(account: keyAccount) != nil,
      readKeychainItem(account: passwordAccount) != nil
    else { return false }
    let fm = FileManager.default
    let folder = try? storageDirectory()
    let hasP12 =
      (readKeychainItem(account: p12BlobAccount)?.isEmpty == false)
      || (folder.map { fm.fileExists(atPath: $0.appendingPathComponent("cert.p12.enc").path) } ?? false)
    let hasProv =
      (readKeychainItem(account: provisionBlobAccount)?.isEmpty == false)
      || (folder.map { fm.fileExists(atPath: $0.appendingPathComponent("profile.mobileprovision.enc").path) } ?? false)
    return hasP12 && hasProv
  }

  nonisolated private static func readMetadata() -> StoredSigningCertificate? {
    guard hasStoredMaterial(),
      let data = readKeychainItem(account: metadataAccount)
    else { return nil }
    return try? JSONDecoder().decode(StoredSigningCertificate.self, from: data)
  }

  nonisolated private static func deleteStoredMaterial() throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw ServiceError("无法清除钥匙串中的证书信息")
    }
    if let folder = try? storageDirectory(), FileManager.default.fileExists(atPath: folder.path) {
      try FileManager.default.removeItem(at: folder)
    }
  }

  nonisolated private static func storageDirectory() throws -> URL {
    let fm = FileManager.default
    let base = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    var dir = base.appendingPathComponent("SigningCert", isDirectory: true)
    if !fm.fileExists(atPath: dir.path) {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? dir.setResourceValues(values)
    return dir
  }

  nonisolated private static func saveKeychainItem(account: String, data: Data) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
    ]
    let update: [String: Any] = [kSecValueData as String: data]
    var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      var insert = query
      insert[kSecValueData as String] = data
      insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      status = SecItemAdd(insert as CFDictionary, nil)
    }
    guard status == errSecSuccess else {
      throw ServiceError("无法将签名证书保存到系统钥匙串")
    }
  }

  nonisolated private static func deleteKeychainItem(account: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }

  nonisolated private static func readKeychainItem(account: String) -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess else { return nil }
    return item as? Data
  }
}
