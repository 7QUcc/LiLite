import Foundation

public enum OTAManifest {
  public static let defaultRelayBase = "https://api.palera.in/genPlist"

  public static func makePlist(
    bundleIdentifier: String,
    bundleVersion: String,
    title: String,
    packageURL: URL,
    displayImageURL: URL? = nil,
    fullSizeImageURL: URL? = nil
  ) throws -> Data {
    guard !bundleIdentifier.isEmpty, !title.isEmpty else {
      throw SignKitError.manifestGenerationFailed("安装清单缺少应用标识或名称")
    }
    var assets: [[String: String]] = [
      [
        "kind": "software-package",
        "url": packageURL.absoluteString,
      ]
    ]
    if let displayImageURL {
      assets.append([
        "kind": "display-image",
        "url": displayImageURL.absoluteString,
      ])
    }
    if let fullSizeImageURL {
      assets.append([
        "kind": "full-size-image",
        "url": fullSizeImageURL.absoluteString,
      ])
    }

    let manifest: [String: Any] = [
      "items": [
        [
          "assets": assets,
          "metadata": [
            "bundle-identifier": bundleIdentifier,
            "bundle-version": bundleVersion.isEmpty ? "1.0" : bundleVersion,
            "kind": "software",
            "title": title,
          ],
        ]
      ]
    ]

    do {
      return try PropertyListSerialization.data(
        fromPropertyList: manifest,
        format: .xml,
        options: 0
      )
    } catch {
      throw SignKitError.manifestGenerationFailed("无法生成 OTA 安装清单")
    }
  }

  public static func relayManifestURL(
    relayBase: String = defaultRelayBase,
    bundleIdentifier: String,
    title: String,
    bundleVersion: String,
    packageURL: URL
  ) -> URL? {
    let trimmed = relayBase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "https",
      let host = components.host, !host.isEmpty
    else {
      return nil
    }
    var items = components.queryItems ?? []
    items.append(contentsOf: [
      URLQueryItem(name: "bundleid", value: bundleIdentifier),
      URLQueryItem(name: "name", value: title),
      URLQueryItem(name: "version", value: bundleVersion.isEmpty ? "1.0" : bundleVersion),
      URLQueryItem(name: "fetchurl", value: packageURL.absoluteString),
    ])
    components.queryItems = items
    return components.url
  }

  public static func itmsServicesURL(manifestURL: URL) -> URL? {
    guard manifestURL.scheme?.lowercased() == "https" else { return nil }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    guard let encoded = manifestURL.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed)
    else {
      return nil
    }
    return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
  }

  public static func installRedirectHTML(itmsURL: URL, title: String) -> String {
    let escapedURL = htmlEscape(itmsURL.absoluteString)
    let escapedTitle = htmlEscape(title)
    let jsURL = jsEscape(itmsURL.absoluteString)
    return """
    <!DOCTYPE html>
    <html lang="zh-CN">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>安装 \(escapedTitle)</title>
      <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; display: flex; flex-direction: column; align-items: center; justify-content: center; min-height: 100vh; margin: 0; padding: 24px; background: #0f172a; color: #f8fafc; text-align: center; }
        .card { max-width: 360px; width: 100%; background: rgba(255,255,255,0.08); border-radius: 20px; padding: 28px 22px; }
        h1 { font-size: 20px; margin: 0 0 10px; }
        p { font-size: 14px; color: #cbd5e1; line-height: 1.5; margin: 0 0 22px; }
        a.btn { display: inline-block; background: #1e7bf5; color: #fff; text-decoration: none; font-weight: 600; padding: 13px 26px; border-radius: 12px; }
      </style>
    </head>
    <body>
      <div class="card">
        <h1>正在安装 \(escapedTitle)</h1>
        <p>如果系统未自动弹出安装确认框，请点击下方按钮手动触发。</p>
        <a class="btn" href="\(escapedURL)">立即安装</a>
      </div>
      <script>
        setTimeout(function() { window.location.href = "\(jsURL)"; }, 150);
      </script>
    </body>
    </html>
    """
  }

  private static func htmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&#39;")
  }

  private static func jsEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
      .replacingOccurrences(of: "<", with: "\\u003c")
  }
}
