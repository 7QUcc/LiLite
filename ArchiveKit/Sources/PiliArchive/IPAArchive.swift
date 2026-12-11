import Foundation
import ZIPFoundation

public struct IPABundleMetadata: Sendable, Equatable {
  public let appDirectory: URL
  public let bundleIdentifier: String
  public let displayName: String
  public let shortVersion: String
  public let bundleVersion: String
  public let executableName: String

  public var executableURL: URL {
    appDirectory.appendingPathComponent(executableName)
  }
}

public enum IPAArchive {
  /// Maximum uncompressed size allowed when unpacking an IPA (1 GB).
  public static let maxUncompressedBytes: UInt64 = 1024 * 1024 * 1024
  /// Maximum entry count allowed inside an IPA.
  public static let maxEntryCount = 20_000

  /// Safely extracts an `.ipa` archive into `destination` with path-traversal protection
  /// and locates the single `Payload/*.app` bundle inside it.
  public static func extract(from ipaURL: URL, to destination: URL) throws -> IPABundleMetadata {
    let fm = FileManager.default
    guard fm.fileExists(atPath: ipaURL.path) else {
      throw ArchiveIssue("找不到 IPA 安装包文件")
    }
    let archive: Archive
    do {
      archive = try Archive(url: ipaURL, accessMode: .read)
    } catch {
      throw ArchiveIssue("IPA 文件已损坏或不是有效的 ZIP 压缩包")
    }

    var totalBytes: UInt64 = 0
    var entryCount = 0
    for entry in archive {
      entryCount += 1
      guard entryCount <= maxEntryCount else {
        throw ArchiveIssue("IPA 包含的文件数量超过安全上限")
      }
      guard entry.uncompressedSize <= maxUncompressedBytes - totalBytes else {
        throw ArchiveIssue("IPA 解压后体积超过安全上限")
      }
      totalBytes += entry.uncompressedSize
      let path = entry.path
      guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else {
        throw ArchiveIssue("IPA 包含非法路径：\(path)")
      }
      let components = path.split(separator: "/")
      guard !components.contains("..") else {
        throw ArchiveIssue("IPA 包含越界路径：\(path)")
      }
    }

    if fm.fileExists(atPath: destination.path) {
      try fm.removeItem(at: destination)
    }
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)

    do {
      try fm.unzipItem(at: ipaURL, to: destination, skipCRC32: false)
    } catch {
      throw ArchiveIssue("解压 IPA 失败：\(error.localizedDescription)")
    }

    let appDir = try findAppBundle(in: destination)
    let metadata = try readMetadata(at: appDir)
    ensureExecutablePermissions(at: metadata.executableURL)
    return metadata
  }

  /// Packs a directory containing `Payload/<App>.app` back into a signed `.ipa` archive.
  public static func pack(payloadRoot: URL, to ipaURL: URL, compress: Bool = true) throws {
    let fm = FileManager.default
    let payloadDir = payloadRoot.appendingPathComponent("Payload", isDirectory: true)
    guard fm.fileExists(atPath: payloadDir.path) else {
      throw ArchiveIssue("缺少 Payload 目录，无法打包 IPA")
    }
    if fm.fileExists(atPath: ipaURL.path) {
      try fm.removeItem(at: ipaURL)
    }
    try fm.createDirectory(
      at: ipaURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    do {
      try fm.zipItem(
        at: payloadDir,
        to: ipaURL,
        shouldKeepParent: true,
        compressionMethod: compress ? .deflate : .none
      )
    } catch {
      throw ArchiveIssue("重新打包 IPA 失败：\(error.localizedDescription)")
    }
  }

  public static func readMetadata(at appDirectory: URL) throws -> IPABundleMetadata {
    let infoURL = appDirectory.appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: infoURL),
      let plist = try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil) as? [String: Any]
    else {
      throw ArchiveIssue("无法读取应用包内的 Info.plist")
    }
    guard let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty,
      let executable = plist["CFBundleExecutable"] as? String, !executable.isEmpty
    else {
      throw ArchiveIssue("Info.plist 缺少 CFBundleIdentifier 或 CFBundleExecutable")
    }
    let displayName =
      (plist["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      ?? (plist["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      ?? appDirectory.deletingPathExtension().lastPathComponent
    let shortVersion = (plist["CFBundleShortVersionString"] as? String) ?? "1.0"
    let bundleVersion = (plist["CFBundleVersion"] as? String) ?? "1"
    return IPABundleMetadata(
      appDirectory: appDirectory,
      bundleIdentifier: bundleID,
      displayName: displayName.isEmpty ? "轻哩" : displayName,
      shortVersion: shortVersion,
      bundleVersion: bundleVersion,
      executableName: executable
    )
  }

  private static func findAppBundle(in extractedRoot: URL) throws -> URL {
    let payloadDir = extractedRoot.appendingPathComponent("Payload", isDirectory: true)
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(
      at: payloadDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
    ) else {
      throw ArchiveIssue("IPA 中未找到 Payload 目录")
    }
    let apps = items.filter { url in
      url.pathExtension == "app"
        && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
    guard apps.count == 1, let app = apps.first else {
      throw ArchiveIssue("IPA 中未找到唯一的主应用 (.app)")
    }
    return app
  }

  private static func ensureExecutablePermissions(at url: URL) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else { return }
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
}
