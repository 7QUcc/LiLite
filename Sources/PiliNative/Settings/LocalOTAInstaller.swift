import AVFoundation
import Darwin
import Foundation
import Network
import SignKit
import UIKit

/// Lightweight on-device HTTP server for serving a signed `.ipa` to iOS `appstored`
/// via an HTTPS OTA manifest relay (`itms-services://?action=download-manifest&url=...`).
final class LocalOTAInstaller: @unchecked Sendable {
  struct Endpoints: Sendable {
    let packageURL: URL
    let itmsURL: URL
    let safariInstallURL: URL
  }

  enum TransferEvent: Sendable {
    case manifestRequested
    case sending(sentBytes: Int64, totalBytes: Int64)
    case transferFinished
    case failed(String)
  }

  private let ipaURL: URL
  private let bundleIdentifier: String
  private let title: String
  private let version: String
  private let relayBase: String
  private let useLANAddress: Bool
  private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  private let queue = DispatchQueue(label: "pili.ota.installer.http")

  private var listener: NWListener?
  private var clients: [ObjectIdentifier: NWConnection] = [:]
  private var awaiting: Set<ObjectIdentifier> = []
  private var pendingStart: CheckedContinuation<Endpoints, Error>?
  private var stopped = false
  private var installHTML: Data = Data()
  private var onEvent: (@Sendable (TransferEvent) -> Void)?

  private var bgTask: UIBackgroundTaskIdentifier = .invalid
  private var silentPlayer: AVAudioPlayer?

  init(
    ipaURL: URL,
    bundleIdentifier: String,
    title: String,
    version: String,
    relayBase: String,
    useLANAddress: Bool,
    onEvent: @escaping @Sendable (TransferEvent) -> Void
  ) {
    self.ipaURL = ipaURL
    self.bundleIdentifier = bundleIdentifier
    self.title = title
    self.version = version
    self.relayBase = relayBase
    self.useLANAddress = useLANAddress
    self.onEvent = onEvent
  }

  func start() async throws -> Endpoints {
    await beginBackgroundKeepAlive()
    return try await withCheckedThrowingContinuation { continuation in
      queue.async {
        guard !self.stopped else {
          continuation.resume(throwing: CancellationError())
          return
        }
        do {
          let params = NWParameters.tcp
          let listener = try NWListener(using: params, on: .any)
          self.listener = listener
          self.pendingStart = continuation

          listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
              guard let port = listener?.port?.rawValue, port > 0 else {
                self.finishStart(.failure(ServiceError("无法启动本地安装服务端口")))
                return
              }
              let host = (self.useLANAddress ? Self.localIPv4Address() : nil) ?? "127.0.0.1"
              guard
                let packageURL = URL(string: "http://\(host):\(port)/\(self.token).ipa"),
                let safariInstallURL = URL(string: "http://\(host):\(port)/\(self.token)/install"),
                let manifestURL = OTAManifest.relayManifestURL(
                  relayBase: self.relayBase,
                  bundleIdentifier: self.bundleIdentifier,
                  title: self.title,
                  bundleVersion: self.version,
                  packageURL: packageURL
                ),
                let itmsURL = OTAManifest.itmsServicesURL(manifestURL: manifestURL)
              else {
                self.finishStart(.failure(ServiceError("无法构造有效的 OTA 安装链接，请检查安装清单服务器地址")))
                return
              }
              self.installHTML = Data(
                OTAManifest.installRedirectHTML(itmsURL: itmsURL, title: self.title).utf8)
              self.finishStart(
                .success(
                  Endpoints(
                    packageURL: packageURL,
                    itmsURL: itmsURL,
                    safariInstallURL: safariInstallURL
                  )
                )
              )
            case .failed(let error):
              self.finishStart(.failure(error))
            case .cancelled:
              self.finishStart(.failure(CancellationError()))
            default:
              break
            }
          }

          listener.newConnectionHandler = { [weak self] conn in
            guard let self, !self.stopped, self.clients.count < 16 else {
              conn.cancel()
              return
            }
            let id = ObjectIdentifier(conn)
            self.clients[id] = conn
            self.awaiting.insert(id)
            conn.stateUpdateHandler = { [weak self, weak conn] state in
              guard let self, let conn else { return }
              if case .failed = state { self.close(conn) }
              if case .cancelled = state { self.close(conn) }
            }
            conn.start(queue: self.queue)
            self.receiveHeader(conn, Data())
            self.queue.asyncAfter(deadline: .now() + 15) { [weak self, weak conn] in
              guard let self, let conn, self.awaiting.contains(id) else { return }
              self.close(conn)
            }
          }

          listener.start(queue: self.queue)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  func stop() {
    queue.async {
      self.stopped = true
      self.finishStart(.failure(CancellationError()))
      self.listener?.cancel()
      self.listener = nil
      for conn in Array(self.clients.values) {
        self.close(conn)
      }
      self.onEvent = nil
    }
    Task { @MainActor in
      self.endBackgroundKeepAlive()
    }
  }

  deinit {
    listener?.cancel()
  }

  // MARK: - Background keep-alive while appstored downloads the IPA

  @MainActor private func beginBackgroundKeepAlive() {
    if bgTask == .invalid {
      bgTask = UIApplication.shared.beginBackgroundTask(withName: "LiLiteOTAInstall") { [weak self] in
        self?.endBackgroundKeepAlive()
      }
    }
    startSilentKeepAliveAudio()
  }

  @MainActor private func endBackgroundKeepAlive() {
    silentPlayer?.stop()
    silentPlayer = nil
    if bgTask != .invalid {
      UIApplication.shared.endBackgroundTask(bgTask)
      bgTask = .invalid
    }
  }

  @MainActor private func startSilentKeepAliveAudio() {
    guard silentPlayer == nil else { return }
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try? session.setActive(true)
    let wav = Self.makeSilentWAV()
    if let player = try? AVAudioPlayer(data: wav) {
      player.numberOfLoops = -1
      player.volume = 0.0
      player.prepareToPlay()
      player.play()
      silentPlayer = player
    }
  }

  private static func makeSilentWAV() -> Data {
    let sampleRate: UInt32 = 8000
    let channels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
    var out = Data()
    out.append(contentsOf: "RIFF".utf8)
    var chunkSize = (36 + dataSize).littleEndian
    withUnsafeBytes(of: &chunkSize) { out.append(contentsOf: $0) }
    out.append(contentsOf: "WAVEfmt ".utf8)
    var subchunk1: UInt32 = 16
    subchunk1 = subchunk1.littleEndian
    withUnsafeBytes(of: &subchunk1) { out.append(contentsOf: $0) }
    var audioFormat: UInt16 = 1
    audioFormat = audioFormat.littleEndian
    withUnsafeBytes(of: &audioFormat) { out.append(contentsOf: $0) }
    var ch = channels.littleEndian
    withUnsafeBytes(of: &ch) { out.append(contentsOf: $0) }
    var sr = sampleRate.littleEndian
    withUnsafeBytes(of: &sr) { out.append(contentsOf: $0) }
    var byteRate = (sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)).littleEndian
    withUnsafeBytes(of: &byteRate) { out.append(contentsOf: $0) }
    var blockAlign = (channels * (bitsPerSample / 8)).littleEndian
    withUnsafeBytes(of: &blockAlign) { out.append(contentsOf: $0) }
    var bps = bitsPerSample.littleEndian
    withUnsafeBytes(of: &bps) { out.append(contentsOf: $0) }
    out.append(contentsOf: "data".utf8)
    var ds = dataSize.littleEndian
    withUnsafeBytes(of: &ds) { out.append(contentsOf: $0) }
    out.append(Data(count: Int(dataSize)))
    return out
  }

  // MARK: - HTTP handling

  private func finishStart(_ result: Result<Endpoints, Error>) {
    let cont = pendingStart
    pendingStart = nil
    cont?.resume(with: result)
  }

  private func close(_ conn: NWConnection) {
    let id = ObjectIdentifier(conn)
    awaiting.remove(id)
    if clients.removeValue(forKey: id) != nil {
      conn.stateUpdateHandler = nil
      conn.cancel()
    }
  }

  private func receiveHeader(_ conn: NWConnection, _ prefix: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
      [weak self, weak conn] part, _, complete, error in
      guard let self, let conn else { return }
      var all = prefix
      if let part { all.append(part) }
      guard all.count <= 16 * 1024 else {
        self.close(conn)
        return
      }
      if let end = all.range(of: Data([13, 10, 13, 10])) {
        self.awaiting.remove(ObjectIdentifier(conn))
        self.handleRequest(conn, String(decoding: all[..<end.lowerBound], as: UTF8.self))
        return
      }
      if complete || error != nil {
        self.close(conn)
      } else {
        self.receiveHeader(conn, all)
      }
    }
  }

  private func sendEmpty(_ conn: NWConnection, status: String, extraHeaders: String = "") {
    let response = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\(extraHeaders)\r\n"
    conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
      self?.close(conn)
    })
  }

  private func handleRequest(_ conn: NWConnection, _ rawHeader: String) {
    let lines = rawHeader.components(separatedBy: "\r\n")
    let requestLine = lines.first?.split(separator: " ") ?? []
    guard requestLine.count >= 2 else {
      sendEmpty(conn, status: "400 Bad Request")
      return
    }
    let method = String(requestLine[0])
    guard method == "GET" || method == "HEAD" else {
      sendEmpty(conn, status: "405 Method Not Allowed")
      return
    }
    let rawTarget = String(requestLine[1])
    let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

    if path == "/\(token)/install" {
      onEvent?(.manifestRequested)
      let body = installHTML
      let headers =
        "HTTP/1.1 200 OK\r\nConnection: close\r\nCache-Control: no-store\r\n"
        + "Content-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n\r\n"
      var payload = Data(headers.utf8)
      if method == "GET" { payload.append(body) }
      conn.send(content: payload, completion: .contentProcessed { [weak self] _ in
        self?.close(conn)
      })
      return
    }

    guard path == "/\(token).ipa" else {
      sendEmpty(conn, status: "404 Not Found")
      return
    }

    guard let file = try? FileHandle(forReadingFrom: ipaURL) else {
      sendEmpty(conn, status: "404 Not Found")
      return
    }
    guard let fileSize = try? file.seekToEnd(), fileSize > 0, fileSize < UInt64(Int64.max) else {
      try? file.close()
      sendEmpty(conn, status: "404 Not Found")
      return
    }
    let totalSize = Int64(fileSize)

    let rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }.map {
      String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces)
    }
    guard let span = RelayRange(rangeHeader, length: totalSize) else {
      try? file.close()
      sendEmpty(conn, status: "416 Range Not Satisfiable", extraHeaders: "Content-Range: bytes */\(totalSize)\r\n")
      return
    }
    do {
      try file.seek(toOffset: UInt64(span.first))
    } catch {
      try? file.close()
      sendEmpty(conn, status: "500 Internal Server Error")
      return
    }

    let contentLength = span.last - span.first + 1
    var headers =
      "HTTP/1.1 " + (rangeHeader == nil ? "200 OK" : "206 Partial Content")
      + "\r\nConnection: close\r\nCache-Control: no-store\r\nAccept-Ranges: bytes\r\n"
      + "Content-Type: application/octet-stream\r\nContent-Length: \(contentLength)\r\n"
    if rangeHeader != nil {
      headers += "Content-Range: bytes \(span.first)-\(span.last)/\(totalSize)\r\n"
    }
    headers += "\r\n"

    let isHead = (method == "HEAD")
    let isFullOrFinalRange = (span.last + 1 >= totalSize)
    conn.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
      guard let self else {
        try? file.close()
        return
      }
      if isHead || error != nil {
        try? file.close()
        self.close(conn)
      } else {
        self.streamBody(
          file: file,
          conn: conn,
          remaining: contentLength,
          sentBase: span.first,
          totalSize: totalSize,
          emitFinishedAtEnd: isFullOrFinalRange,
          lastReported: 0
        )
      }
    })
  }

  private func streamBody(
    file: FileHandle,
    conn: NWConnection,
    remaining: Int64,
    sentBase: Int64,
    totalSize: Int64,
    emitFinishedAtEnd: Bool,
    lastReported: Int64
  ) {
    guard !stopped, remaining > 0,
      let chunk = try? file.read(upToCount: Int(min(remaining, 128 * 1024))),
      !chunk.isEmpty
    else {
      try? file.close()
      close(conn)
      if !stopped && remaining == 0 && emitFinishedAtEnd {
        onEvent?(.sending(sentBytes: totalSize, totalBytes: totalSize))
        onEvent?(.transferFinished)
      }
      return
    }

    let nextRemaining = remaining - Int64(chunk.count)
    let sentSoFar = min(totalSize, sentBase + (totalSize - sentBase - nextRemaining))
    var reported = lastReported
    if sentSoFar - lastReported >= 256 * 1024 || nextRemaining == 0 {
      reported = sentSoFar
      onEvent?(.sending(sentBytes: sentSoFar, totalBytes: totalSize))
    }

    conn.send(content: chunk, completion: .contentProcessed { [weak self] error in
      guard let self else {
        try? file.close()
        return
      }
      if let error {
        try? file.close()
        self.close(conn)
        if !self.stopped {
          self.onEvent?(.failed(error.localizedDescription))
        }
      } else {
        self.streamBody(
          file: file,
          conn: conn,
          remaining: nextRemaining,
          sentBase: sentBase,
          totalSize: totalSize,
          emitFinishedAtEnd: emitFinishedAtEnd,
          lastReported: reported
        )
      }
    })
  }

  private static func localIPv4Address() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }
    var candidate: String?
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let ptr = cursor {
      let interface = ptr.pointee
      if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
        let name = String(cString: interface.ifa_name)
        if name == "en0" || name == "pdp_ip0" {
          var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
          if getnameinfo(
            addr, socklen_t(addr.pointee.sa_len),
            &hostBuffer, socklen_t(hostBuffer.count),
            nil, 0, NI_NUMERICHOST
          ) == 0 {
            let ip = String(cString: hostBuffer)
            if name == "en0" { return ip }
            candidate = ip
          }
        }
      }
      cursor = interface.ifa_next
    }
    return candidate
  }
}
