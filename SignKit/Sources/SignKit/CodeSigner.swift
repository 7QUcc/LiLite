import Foundation
import ZsignC

public enum CodeSigner {
  private static let signingLock = NSLock()

  public struct SignRequest: Sendable {
    public let appDirectory: URL
    public let provisionFile: URL
    public let p12File: URL
    public let password: String
    public let entitlementsFile: URL?
    public let bundleIdentifier: String?
    public let displayName: String?
    public let bundleVersion: String?
    public let removeProvision: Bool

    public init(
      appDirectory: URL,
      provisionFile: URL,
      p12File: URL,
      password: String,
      entitlementsFile: URL? = nil,
      bundleIdentifier: String? = nil,
      displayName: String? = nil,
      bundleVersion: String? = nil,
      removeProvision: Bool = false
    ) {
      self.appDirectory = appDirectory
      self.provisionFile = provisionFile
      self.p12File = p12File
      self.password = password
      self.entitlementsFile = entitlementsFile
      self.bundleIdentifier = bundleIdentifier
      self.displayName = displayName
      self.bundleVersion = bundleVersion
      self.removeProvision = removeProvision
    }
  }

  public enum RevocationStatus: Sendable, Equatable {
    case valid(expirationDate: Date?)
    case revoked(expirationDate: Date?)
    case unknown(expirationDate: Date?, detail: String?)
  }

  public static func sign(_ request: SignRequest) throws {
    guard FileManager.default.fileExists(atPath: request.appDirectory.path) else {
      throw SignKitError.signingFailed("未找到待签名的 .app 目录")
    }
    guard FileManager.default.fileExists(atPath: request.provisionFile.path) else {
      throw SignKitError.signingFailed("未找到描述文件 (.mobileprovision)")
    }
    guard FileManager.default.fileExists(atPath: request.p12File.path) else {
      throw SignKitError.signingFailed("未找到证书文件 (.p12)")
    }

    signingLock.lock()
    defer { signingLock.unlock() }

    var callbackSucceeded = false
    let result = zsign(
      request.appDirectory.path,
      request.provisionFile.path,
      request.p12File.path,
      request.password,
      request.entitlementsFile?.path ?? "",
      request.bundleIdentifier ?? "",
      request.displayName ?? "",
      request.bundleVersion ?? "",
      false,
      request.removeProvision
    ) { success in
      callbackSucceeded = success
    }

    guard result == 0 && callbackSucceeded else {
      throw SignKitError.signingFailed("签名失败，请检查证书密码、描述文件匹配状态及证书是否有效")
    }
  }

  public static func isSigned(executable: URL) -> Bool {
    signingLock.lock()
    defer { signingLock.unlock() }
    return CheckIfSigned(executable.path)
  }

  public static func verifyP12Password(p12File: URL, password: String, provisionFile: URL? = nil) -> Bool {
    signingLock.lock()
    defer { signingLock.unlock() }
    if let provisionFile {
      password_check_fix(provisionFile.path)
      defer { password_check_fix_free(provisionFile.path) }
      return p12_password_check(p12File.path, password)
    }
    return p12_password_check(p12File.path, password)
  }

  public static func checkRevocation(
    provisionFile: URL,
    p12File: URL,
    password: String
  ) async -> RevocationStatus {
    await withCheckedContinuation { continuation in
      let onceLock = NSLock()
      var resumed = false
      func finish(_ status: RevocationStatus) {
        onceLock.lock()
        defer { onceLock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(returning: status)
      }

      DispatchQueue.global(qos: .userInitiated).async {
        let rc = checkCert(provisionFile.path, p12File.path, password) { status, expirationDate, error in
          switch status {
          case 0:
            finish(.valid(expirationDate: expirationDate))
          case 1:
            finish(.revoked(expirationDate: expirationDate))
          default:
            finish(.unknown(expirationDate: expirationDate, detail: error))
          }
        }
        if rc != 1 {
          finish(.unknown(expirationDate: nil, detail: "无法向 Apple OCSP 服务器发起证书状态查询"))
        }
      }
    }
  }
}
