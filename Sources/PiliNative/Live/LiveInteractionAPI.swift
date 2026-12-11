import Foundation

struct LiveDirectoryPage {
  struct Tag: Decodable, Hashable { let name: String?, sort_type: String? }
  let page: Page<LiveRoom>
  var followed: [LiveRoom] = [], areas: [LiveFeedCards.Tab] = [], tags: [Tag] = []
}
extension BiliAPI {
  private static let liveHost = "api.live.bilibili.com"
  private func liveActionResult(_ request: URLRequest, identity: Identity, use: AccountUse) async throws {
    struct Ack: Decodable { let code: Int, message: String?, msg: String? }
    let (bytes, response) = try await webResponse(request, identity: identity, use: use)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ServiceError("服务器未接受请求") }
    let ack = try JSONDecoder().decode(Ack.self, from: bytes)
    guard ack.code == 0 else { throw ServiceError(ack.message ?? ack.msg ?? "操作未成功") }
  }
  func mobileLiveRooms(page: Int, owner: String?, area: Int?, child: String?, sort: String?)
    async throws -> LiveDirectoryPage
  {
    let user = try await AccountJar.shared.current(.role(.recommend),credentials:.mobile)
    guard user?.id == owner else { throw ServiceError("推荐账号已切换") }
    var query = [
      "mobi_app": "iphone", "platform": "ios", "device": "phone", "https_url_req": "1",
      "s_locale": "zh_CN", "c_locale": "zh_CN", "page": String(page),
    ]
    if let token = user?.mobileToken, !token.isEmpty {
      query["access_key"] = token
      query["relation_page"] = "1"
    }
    func stamp(_ rooms: [LiveRoom]) -> [LiveRoom] {
      rooms.map { item in
        var row = item
        row.page = page
        row.viewer = owner
        return row
      }
    }
    if let area {
      struct List: Decodable {
        let list: [LiveRoom]?, count: Int?, new_tags: [LiveDirectoryPage.Tag]?
      }
      query["parent_area_id"] = String(area)
      query["area_id"] = child ?? "0"
      query["page_size"] = "20"
      query["sort_type"] = sort
      query["tag_version"] = "1"
      let r = try await read(
        "/xlive/app-interface/v2/second/getList", query, host: Self.liveHost,
        expectedAccount: owner ?? "", as: List.self)
      let rows = stamp(r.list ?? [])
      let more = !rows.isEmpty && (r.count.map { page * 20 < $0 } ?? (rows.count == 20))
      return .init(
        page: .init(items: rows, next: more ? String(page + 1) : nil), tags: r.new_tags ?? [])
    }
    let data = try await read(
      "/xlive/app-interface/v2/index/feed", query, host: Self.liveHost,
      expectedAccount: owner ?? "", as: LiveFeedCards.self)
    return .init(
      page: .init(
        items: stamp(data.card_list.compactMap(\.room)),
        next: data.has_more == 1 ? String(page + 1) : nil),
      followed: data.card_list.flatMap(\.followed), areas: data.card_list.flatMap(\.areas))
  }
  func liveFeedback(_ room: LiveRoom, reason: LiveFeedbackGroup.Reason, owner: String) async throws
  {
    guard var fields = room.feedbackFields(reason, owner: owner),
      let user = try await AccountJar.shared.current(.role(.recommend),credentials:.both), user.id == owner
    else {
      throw ServiceError("推荐账号或直播卡片已变更")
    }
    guard let token = user.mobileToken, !token.isEmpty else { throw ServiceError("请先为推荐账号完成移动端授权") }
    fields["access_key"] = token
    fields["mobi_app"] = "iphone"
    fields["platform"] = "ios"
    var c = URLComponents()
    c.scheme = "https"
    c.host = Self.liveHost
    c.path = "/xlive/app-interface/v2/index/feedback"
    c.queryItems = fields.sorted { $0.key < $1.key }.map(URLQueryItem.init)
    guard let url = c.url else { throw URLError(.badURL) }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
    req.setValue(user.header, forHTTPHeaderField: "Cookie")
    // This endpoint mutates state despite its GET method. Do not use read retries.
    try await liveActionResult(req, identity: user, use: .role(.recommend))
  }
  func likeLive(room: LiveRoomIdentity, taps: Int, owner: String) async throws {
    guard room.room_id > 0, room.uid > 0, taps > 0,
      let user = try await AccountJar.shared.current(.role(.heartbeat)),
      user.id == owner, let csrf = user.csrf,
      let unsigned = room.likeFields(taps: taps, owner: owner, csrf: csrf)
    else { throw ServiceError("观看账号已切换或未登录") }
    let fields = try await sign(unsigned)
    try Task.checkCancellation()
    guard try await AccountJar.shared.current(.role(.heartbeat))?.id == owner else {
      throw ServiceError("观看账号已切换")
    }
    var req = URLRequest(
      url: URL(
        string: "https://api.live.bilibili.com/xlive/app-ucenter/v1/like_info_v3/like/likeReportV3")!,
      timeoutInterval: 18)
    req.httpMethod = "POST"
    req.setValue(
      "application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
    req.setValue("https://live.bilibili.com/\(room.room_id)", forHTTPHeaderField: "Referer")
    req.setValue(user.header, forHTTPHeaderField: "Cookie")
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    req.httpBody = Data(
      fields.sorted { $0.key < $1.key }.map {
        $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
      }.joined(separator: "&").utf8)
    try await liveActionResult(req, identity: user, use: .role(.heartbeat))
  }
  func changeLiveShield(room: Int64, sender: Int64, adding: Bool, owner: String) async throws {
    guard room > 0, sender > 0, !owner.isEmpty else { throw ServiceError("无法识别发送者") }
    try await submit(
      "/liveact/shield_user",
      [
        "uid": String(sender), "roomid": String(room),
        "type": adding ? "1" : "0",
      ], expectedAccount: owner, service: .live)
  }

  /// Authenticated GET to `api.live.bilibili.com` returning the parsed `data` field of a JSON envelope.
  func liveJSONGet(
    _ path: String,
    query: [String: String] = [:],
    room: Int64 = 0,
    expectedAccount: String? = nil,
    requireLogin: Bool = false
  ) async throws -> Any? {
    let user = try await AccountJar.shared.current()
    if requireLogin {
      guard let user, user.csrf != nil else { throw ServiceError("请先登录哔哩哔哩账号") }
      if let expectedAccount, !expectedAccount.isEmpty, user.id != expectedAccount {
        throw ServiceError("账号已切换")
      }
    } else if let expectedAccount, !expectedAccount.isEmpty, (user?.id ?? "") != expectedAccount {
      throw ServiceError("账号已切换")
    }

    var components = URLComponents()
    components.scheme = "https"
    components.host = Self.liveHost
    components.path = path
    if !query.isEmpty {
      components.queryItems = query.sorted { $0.key < $1.key }.map(URLQueryItem.init)
    }
    guard let url = components.url else { throw URLError(.badURL) }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.setValue(
      room > 0 ? "https://live.bilibili.com/\(room)" : "https://live.bilibili.com/",
      forHTTPHeaderField: "Referer"
    )
    req.setValue("https://live.bilibili.com", forHTTPHeaderField: "Origin")
    req.setValue(
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
      forHTTPHeaderField: "User-Agent"
    )
    if let user {
      req.setValue(user.header, forHTTPHeaderField: "Cookie")
    }

    let (bytes, response): (Data, URLResponse)
    if let user {
      (bytes, response) = try await webResponse(req, identity: user, use: .role(.main))
    } else {
      let session = URLSession(configuration: .ephemeral, delegate: CertificateSessionDelegate(), delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }
      (bytes, response) = try await session.data(for: req)
    }

    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      throw ServiceError("直播服务响应异常")
    }
    guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
      let code = Self.liveInt(root["code"])
    else {
      throw ServiceError("无法解析直播接口返回的数据")
    }
    if code != 0 {
      let msg = (root["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? (root["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      if code == -101 || code == -111 {
        throw ServiceError("登录已过期，请重新登录哔哩哔哩账号", code: code)
      }
      throw ServiceError(msg ?? "操作未成功（\(code)）", code: code)
    }
    return root["data"]
  }

  /// Authenticated form-urlencoded POST to `api.live.bilibili.com` with live Referer/Origin and CSRF tokens.
  @discardableResult
  func liveFormPost(
    _ path: String,
    room: Int64,
    fields: [String: String],
    expectedAccount: String
  ) async throws -> Any? {
    guard let user = try await AccountJar.shared.current(), let csrf = user.csrf else {
      throw ServiceError("请先登录哔哩哔哩账号")
    }
    guard user.id == expectedAccount else { throw ServiceError("账号已切换") }
    guard let url = URL(string: "https://\(Self.liveHost)\(path)") else {
      throw URLError(.badURL)
    }

    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
    req.setValue(
      room > 0 ? "https://live.bilibili.com/\(room)" : "https://live.bilibili.com/",
      forHTTPHeaderField: "Referer"
    )
    req.setValue("https://live.bilibili.com", forHTTPHeaderField: "Origin")
    req.setValue(
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
      forHTTPHeaderField: "User-Agent"
    )
    req.setValue(user.header, forHTTPHeaderField: "Cookie")

    var payload = fields
    payload["csrf"] = csrf
    payload["csrf_token"] = csrf

    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let encoded = payload.keys.sorted().map { key in
      let value = payload[key] ?? ""
      return key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }.joined(separator: "&")
    req.httpBody = Data(encoded.utf8)

    let (bytes, response) = try await webResponse(req, identity: user, use: .role(.main))
    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      throw ServiceError("服务器未接受请求")
    }
    guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
      let code = Self.liveInt(root["code"])
    else {
      throw ServiceError("无法解析服务器返回结果")
    }
    if code != 0 {
      let msg = (root["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? (root["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      if code == -101 || code == -111 {
        throw ServiceError("登录已过期，请重新登录哔哩哔哩账号", code: code)
      }
      throw ServiceError(msg ?? "操作未成功（\(code)）", code: code)
    }
    return root["data"]
  }

  static func liveInt(_ value: Any?) -> Int? {
    if let n = value as? Int { return n }
    if let n = value as? Int64 { return Int(exactly: n) }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
    if let s = value as? String { return Int(s) }
    return nil
  }

  static func liveInt64(_ value: Any?) -> Int64? {
    if let n = value as? Int64 { return n }
    if let n = value as? Int { return Int64(n) }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.int64Value }
    if let s = value as? String { return Int64(s) }
    return nil
  }

  static func liveString(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
    return ""
  }
}
