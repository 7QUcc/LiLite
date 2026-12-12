import Foundation

extension BiliAPI {
  func liveSubareas(parent: Int, owner: String?) async throws -> [LiveAreaTag] {
    let role = try await AccountJar.shared.current(.role(.recommend),credentials:.mobile)
    guard role?.id == owner else { throw ServiceError("账号已切换") }
    var fields = ["parent_id": String(parent), "need_entrance": "1", "source_id": "2", "platform": "ios", "mobi_app": "iphone"]
    fields["access_key"] = role?.mobileToken
    return try await read("/room/v1/Area/getList", fields, host: "api.live.bilibili.com", expectedAccount: owner ?? "", as: [LiveAreaTag].self)
  }
  func areaRoomList(parent: Int, area: String?, page: Int, sort: String? = "online") async throws -> Page<LiveRoom> {
    struct List: Decodable { let list: [LiveRoom]?, count: Int? }
    var p = [
      "parent_area_id": "\(parent)",
      "area_id": area ?? "0",
      "page": "\(page)",
      "page_size": "20",
    ]
    let resolvedSort = (sort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !resolvedSort.isEmpty {
      p["sort_type"] = resolvedSort
    } else {
      p["sort_type"] = "online"
    }
    let r = try await read(
      "/room/v3/area/getRoomList", p,
      host: "api.live.bilibili.com", as: List.self)
    let items = r.list ?? []
    let hasMore = !items.isEmpty && (r.count.map { page * 20 < $0 } ?? (items.count >= 20))
    return Page(items: items, next: hasMore ? "\(page+1)" : nil)
  }
  func rooms(area: Int?, child: String?, page: Int) async throws -> Page<LiveRoom> {
    if let area {
      return try await areaRoomList(parent: area, area: child, page: page, sort: "online")
    }
    struct List: Decodable { let list: [LiveRoom]? }
    let p = ["page": "\(page)", "page_size": "20", "platform": "web", "web_location": "444.43"]
    do {
      let r = try await read(
        "/xlive/web-interface/v1/second/getUserRecommend", try await sign(p),
        host: "api.live.bilibili.com", as: List.self)
      let items = r.list ?? []
      if !items.isEmpty || page > 1 {
        return Page(items: items, next: items.count >= 20 ? "\(page+1)" : nil)
      }
    } catch {
      if Task.isCancelled { throw error }
      if (error as? ServiceError)?.code == -352 { invalidateWBIKey() }
    }
    return try await areaRoomList(parent: 0, area: "0", page: page, sort: "online")
  }
  func liveStream(_ id: Int64, quality: Int, audioOnly: Bool, owner: String) async throws -> LiveSource {
    let params = LiveSource.request(room: id, quality: quality, audioOnly: audioOnly)
    do {
      let webSource = try await read(
        "/xlive/web-room/v2/index/getRoomPlayInfo", try await sign(params),
        host: "api.live.bilibili.com", expectedAccount: owner, as: LiveSource.self)
      if webSource.live_status != 1 || !webSource.variants.isEmpty {
        return webSource
      }
    } catch {
      if Task.isCancelled { throw error }
      if (error as? ServiceError)?.code == -352 { invalidateWBIKey() }
    }
    var fallback = params
    fallback["platform"] = "h5"
    return try await read(
      "/xlive/web-room/v2/index/getRoomPlayInfo", fallback,
      host: "api.live.bilibili.com", expectedAccount: owner, as: LiveSource.self)
  }
  func recentChat(_ id: Int64, reader: String?) async throws -> [LiveLine] {
    let data = try await fetch(
      "/xlive/web-room/v1/dM/gethistory", ["roomid": String(id)],
      host: "api.live.bilibili.com", expectedAccount: reader ?? "")
    return try LiveMessageSource.history(data, room: id)
  }
  struct ChatConfig: Decodable {
    struct Endpoint: Decodable { let host: String, wss_port: Int }
    let token: String
    let host_list: [Endpoint]
  }
  func chatConfig(_ id: Int64, reader:String?) async throws -> ChatConfig {
    try await read(
      "/xlive/web-room/v1/index/getDanmuInfo", try await sign(["id": "\(id)", "type": "0"]),
      host: "api.live.bilibili.com", expectedAccount:reader ?? "", as: ChatConfig.self)
  }
}
