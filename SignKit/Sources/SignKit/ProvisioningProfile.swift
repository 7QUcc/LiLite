import Foundation

public enum SignKitError: LocalizedError, Sendable {
  case invalidProvisioningProfile(String)
  case invalidP12(String)
  case signingFailed(String)
  case manifestGenerationFailed(String)

  public var errorDescription: String? {
    switch self {
    case .invalidProvisioningProfile(let message): return message
    case .invalidP12(let message): return message
    case .signingFailed(let message): return message
    case .manifestGenerationFailed(let message): return message
    }
  }
}

public struct ProvisioningProfile: Sendable, Equatable {
  public enum Kind: Sendable, Equatable {
    case enterprise
    case adHocOrDevelopment(deviceCount: Int)
    case appStoreOrOther

    public var displayName: String {
      switch self {
      case .enterprise: return "企业证书 (In-House)"
      case .adHocOrDevelopment(let count): return "开发 / Ad-Hoc（\(count) 台设备）"
      case .appStoreOrOther: return "分发描述文件"
      }
    }
  }

  public let name: String
  public let uuid: String
  public let appIDName: String
  public let teamName: String
  public let teamIdentifiers: [String]
  public let applicationIdentifierPrefix: [String]
  public let creationDate: Date
  public let expirationDate: Date
  public let provisionsAllDevices: Bool
  public let provisionedDevices: [String]
  public let developerCertificates: [Data]
  public let applicationIdentifierPattern: String
  public let hasMulticastEntitlement: Bool

  public var primaryTeamIdentifier: String {
    teamIdentifiers.first ?? applicationIdentifierPrefix.first ?? ""
  }

  public var bundleIdentifierPattern: String {
    for prefix in applicationIdentifierPrefix + teamIdentifiers where !prefix.isEmpty {
      let token = prefix + "."
      if applicationIdentifierPattern.hasPrefix(token) {
        return String(applicationIdentifierPattern.dropFirst(token.count))
      }
    }
    if let dot = applicationIdentifierPattern.firstIndex(of: ".") {
      return String(applicationIdentifierPattern[applicationIdentifierPattern.index(after: dot)...])
    }
    return applicationIdentifierPattern
  }

  public var isWildcard: Bool {
    bundleIdentifierPattern == "*" || bundleIdentifierPattern.hasSuffix(".*")
  }

  public var kind: Kind {
    if provisionsAllDevices {
      return .enterprise
    }
    if !provisionedDevices.isEmpty {
      return .adHocOrDevelopment(deviceCount: provisionedDevices.count)
    }
    return .appStoreOrOther
  }

  public func isExpired(at date: Date = Date()) -> Bool {
    expirationDate <= date
  }

  public func daysRemaining(from date: Date = Date()) -> Int {
    let seconds = expirationDate.timeIntervalSince(date)
    if seconds <= 0 { return 0 }
    return Int(ceil(seconds / 86_400))
  }

  public func supports(bundleIdentifier: String) -> Bool {
    let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let pattern = bundleIdentifierPattern
    guard !pattern.isEmpty else { return false }
    if pattern == "*" { return true }
    if pattern.hasSuffix(".*") {
      let base = String(pattern.dropLast(1)) // keep trailing "."
      return trimmed.hasPrefix(base) && trimmed.count > base.count
    }
    return trimmed == pattern
  }

  public func containsCertificate(der: Data) -> Bool {
    developerCertificates.contains(der)
  }

  public init(data: Data) throws {
    guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else {
      throw SignKitError.invalidProvisioningProfile("描述文件为空或体积过大")
    }
    let xmlData = try Self.extractPlistData(from: data)
    let rawObject: Any
    do {
      rawObject = try PropertyListSerialization.propertyList(
        from: xmlData, options: [], format: nil)
    } catch {
      throw SignKitError.invalidProvisioningProfile("无法解析描述文件内的 plist 数据")
    }
    guard let dict = rawObject as? [String: Any] else {
      throw SignKitError.invalidProvisioningProfile("描述文件格式无效")
    }
    guard let name = dict["Name"] as? String, !name.isEmpty,
      let expirationDate = dict["ExpirationDate"] as? Date
    else {
      throw SignKitError.invalidProvisioningProfile("描述文件缺少必要字段（Name 或 ExpirationDate）")
    }

    let entitlements = dict["Entitlements"] as? [String: Any] ?? [:]
    let appIdentifier = entitlements["application-identifier"] as? String ?? ""
    guard !appIdentifier.isEmpty else {
      throw SignKitError.invalidProvisioningProfile("描述文件缺少 application-identifier 权限声明")
    }

    self.name = name
    self.uuid = dict["UUID"] as? String ?? ""
    self.appIDName = dict["AppIDName"] as? String ?? name
    self.teamName = dict["TeamName"] as? String ?? ""
    self.teamIdentifiers = dict["TeamIdentifier"] as? [String] ?? []
    self.applicationIdentifierPrefix = dict["ApplicationIdentifierPrefix"] as? [String] ?? []
    self.creationDate = dict["CreationDate"] as? Date ?? Date(timeIntervalSince1970: 0)
    self.expirationDate = expirationDate
    self.provisionsAllDevices = dict["ProvisionsAllDevices"] as? Bool ?? false
    self.provisionedDevices = dict["ProvisionedDevices"] as? [String] ?? []
    self.developerCertificates = dict["DeveloperCertificates"] as? [Data] ?? []
    self.applicationIdentifierPattern = appIdentifier
    self.hasMulticastEntitlement =
      entitlements["com.apple.developer.networking.multicast"] as? Bool ?? false
  }

  public static func extractPlistData(from cmsData: Data) throws -> Data {
    let startMarker = Data("<?xml".utf8)
    let endMarker = Data("</plist>".utf8)
    guard let startRange = cmsData.range(of: startMarker),
      let endRange = cmsData.range(
        of: endMarker, options: .backwards, in: startRange.lowerBound..<cmsData.endIndex)
    else {
      throw SignKitError.invalidProvisioningProfile("不是有效的 .mobileprovision 描述文件")
    }
    return cmsData.subdata(in: startRange.lowerBound..<endRange.upperBound)
  }
}
