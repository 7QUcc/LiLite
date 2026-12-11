import SwiftUI

struct LiveFansMedalInfo: Identifiable, Equatable, Sendable {
  let medalID: Int64
  let targetUID: Int64
  let medalName: String
  let level: Int
  let intimacy: Int
  let nextIntimacy: Int
  let todayFeed: Int
  let dayLimit: Int
  let isLighted: Bool
  let isWearing: Bool
  let guardLevel: Int
  let anchorName: String
  let anchorFace: String
  let roomID: Int64

  var id: Int64 { medalID }

  var badgeDisplay: String { "\(medalName) \(level)" }

  var intimacyProgress: Double {
    guard nextIntimacy > 0 else { return 1 }
    return min(1, max(0, Double(intimacy) / Double(nextIntimacy)))
  }
}

struct LiveRoomFansClubSnapshot: Equatable, Sendable {
  var currentRoomMedal: LiveFansMedalInfo?
  var wornMedal: LiveFansMedalInfo?
  var allMedals: [LiveFansMedalInfo] = []
  var lampGiftID: Int = 31036
  var lampPrice: Int = 100
}

extension BiliAPI {
  func fetchLiveFansClub(room: LiveRoomIdentity, owner: String) async throws -> LiveRoomFansClubSnapshot {
    var snapshot = LiveRoomFansClubSnapshot()

    // 1. Current room user info (worn medal + anchor medal if any).
    if let userInfo = try? await liveJSONGet(
      "/xlive/web-room/v1/index/getInfoByUser",
      query: ["room_id": String(room.room_id)],
      room: room.room_id,
      expectedAccount: owner,
      requireLogin: true
    ) as? [String: Any],
      let medalBlock = userInfo["medal"] as? [String: Any]
    {
      if let curr = medalBlock["curr_weared"] as? [String: Any],
        let parsed = Self.parseCompactMedal(curr, wearing: true)
      {
        snapshot.wornMedal = parsed
      }
      if let up = medalBlock["up_medal"] as? [String: Any],
        let parsed = Self.parseCompactMedal(up, wearing: snapshot.wornMedal?.targetUID == room.uid)
      {
        snapshot.currentRoomMedal = parsed
      }
    }

    // 2. Full fans medal list (covers wearing status, lighting status, and all medals).
    var list: [LiveFansMedalInfo] = []
    var seen = Set<Int64>()
    for page in 1...3 {
      guard let panel = try? await liveJSONGet(
        "/xlive/app-ucenter/v1/fansMedal/panel",
        query: ["page": String(page), "page_size": "50"],
        room: room.room_id,
        expectedAccount: owner,
        requireLogin: true
      ) as? [String: Any] else { break }

      let rawGroups = [
        panel["special_list"] as? [[String: Any]] ?? [],
        panel["list"] as? [[String: Any]] ?? [],
      ]
      var addedOnPage = 0
      for group in rawGroups {
        for entry in group {
          if let medal = Self.parsePanelMedal(entry), seen.insert(medal.medalID).inserted {
            list.append(medal)
            addedOnPage += 1
          }
        }
      }
      let total = Self.liveInt(panel["total_number"]) ?? list.count
      if list.count >= total || addedOnPage == 0 { break }
    }
    snapshot.allMedals = list

    if let match = list.first(where: { $0.targetUID == room.uid }) {
      snapshot.currentRoomMedal = match
    }
    if let wearing = list.first(where: \.isWearing) {
      snapshot.wornMedal = wearing
    }

    // 3. Detailed activated medal info for current anchor if available.
    if let user = try? await AccountJar.shared.current(), let csrf = user.csrf,
      let activated = try? await liveJSONGet(
        "/xlive/app-ucenter/v1/fansMedal/GetActivatedMedalInfo",
        query: ["target_id": String(room.uid), "csrf": csrf, "web_location": "444.260"],
        room: room.room_id,
        expectedAccount: owner,
        requireLogin: true
      ) as? [String: Any],
      let medalDict = activated["medal"] as? [String: Any],
      let mid = Self.liveInt64(medalDict["medal_id"]), mid > 0
    {
      let existing = snapshot.currentRoomMedal
      snapshot.currentRoomMedal = LiveFansMedalInfo(
        medalID: mid,
        targetUID: room.uid,
        medalName: Self.liveString(medalDict["medal_name"]).isEmpty
          ? (existing?.medalName ?? "粉丝牌") : Self.liveString(medalDict["medal_name"]),
        level: Self.liveInt(medalDict["level"]) ?? existing?.level ?? 1,
        intimacy: Self.liveInt(medalDict["intimacy"]) ?? existing?.intimacy ?? 0,
        nextIntimacy: Self.liveInt(medalDict["next_intimacy"]) ?? existing?.nextIntimacy ?? 0,
        todayFeed: Self.liveInt(medalDict["today_feed"]) ?? existing?.todayFeed ?? 0,
        dayLimit: Self.liveInt(medalDict["day_limit"]) ?? existing?.dayLimit ?? 0,
        isLighted: (Self.liveInt(medalDict["is_lighted"]) ?? (existing?.isLighted == true ? 1 : 0)) == 1,
        isWearing: (Self.liveInt(medalDict["wearing_status"]) ?? (existing?.isWearing == true ? 1 : 0)) == 1,
        guardLevel: Self.liveInt(medalDict["guard_level"]) ?? existing?.guardLevel ?? 0,
        anchorName: existing?.anchorName ?? "",
        anchorFace: existing?.anchorFace ?? "",
        roomID: room.room_id
      )
    }

    return snapshot
  }

  func wearFansMedal(medalID: Int64, room: Int64, owner: String) async throws {
    _ = try await liveFormPost(
      "/xlive/web-room/v1/fansMedal/wear",
      room: room,
      fields: ["medal_id": String(medalID)],
      expectedAccount: owner
    )
  }

  func takeOffFansMedal(room: Int64, owner: String) async throws {
    _ = try await liveFormPost(
      "/xlive/web-room/v1/fansMedal/take_off",
      room: room,
      fields: [:],
      expectedAccount: owner
    )
  }

  private static func parseCompactMedal(_ dict: [String: Any], wearing: Bool) -> LiveFansMedalInfo? {
    let mid = liveInt64(dict["medal_id"] ?? dict["id"]) ?? 0
    let target = liveInt64(dict["target_id"]) ?? 0
    let name = liveString(dict["medal_name"])
    guard mid > 0, !name.isEmpty else { return nil }
    return LiveFansMedalInfo(
      medalID: mid,
      targetUID: target,
      medalName: name,
      level: liveInt(dict["level"]) ?? 1,
      intimacy: liveInt(dict["intimacy"]) ?? 0,
      nextIntimacy: liveInt(dict["next_intimacy"]) ?? 0,
      todayFeed: liveInt(dict["today_feed"]) ?? 0,
      dayLimit: liveInt(dict["day_limit"]) ?? 0,
      isLighted: (liveInt(dict["is_lighted"]) ?? 1) == 1,
      isWearing: wearing,
      guardLevel: liveInt(dict["guard_level"]) ?? 0,
      anchorName: liveString(dict["target_name"]),
      anchorFace: "",
      roomID: liveInt64(dict["target_roomid"]) ?? 0
    )
  }

  private static func parsePanelMedal(_ entry: [String: Any]) -> LiveFansMedalInfo? {
    guard let medal = entry["medal"] as? [String: Any],
      let mid = liveInt64(medal["medal_id"]), mid > 0
    else { return nil }
    let anchor = entry["anchor_info"] as? [String: Any]
    let roomInfo = entry["room_info"] as? [String: Any]
    return LiveFansMedalInfo(
      medalID: mid,
      targetUID: liveInt64(medal["target_id"]) ?? 0,
      medalName: liveString(medal["medal_name"]),
      level: liveInt(medal["level"]) ?? 1,
      intimacy: liveInt(medal["intimacy"]) ?? 0,
      nextIntimacy: liveInt(medal["next_intimacy"]) ?? 0,
      todayFeed: liveInt(medal["today_feed"]) ?? 0,
      dayLimit: liveInt(medal["day_limit"]) ?? 0,
      isLighted: (liveInt(medal["is_lighted"]) ?? 0) == 1,
      isWearing: (liveInt(medal["wearing_status"]) ?? 0) == 1,
      guardLevel: liveInt(medal["guard_level"]) ?? 0,
      anchorName: liveString(anchor?["nick_name"]),
      anchorFace: liveString(anchor?["avatar"]),
      roomID: liveInt64(roomInfo?["room_id"]) ?? 0
    )
  }
}

@MainActor final class LiveFansClubStore: ObservableObject {
  @Published private(set) var snapshot = LiveRoomFansClubSnapshot()
  @Published private(set) var loading = false
  @Published private(set) var busy = false
  @Published var notice: String?
  @Published var error: String?

  private var roomID: Int64 = 0

  func load(room: LiveRoomIdentity, owner: String?) async {
    if roomID != room.room_id {
      roomID = room.room_id
      snapshot = LiveRoomFansClubSnapshot()
      notice = nil
      error = nil
    }
    guard let owner, !owner.isEmpty else {
      snapshot = LiveRoomFansClubSnapshot()
      return
    }
    loading = true
    defer { loading = false }
    do {
      let fresh = try await BiliAPI.shared.fetchLiveFansClub(room: room, owner: owner)
      guard !Task.isCancelled, roomID == room.room_id else { return }
      snapshot = fresh
      error = nil
    } catch {
      if !Task.isCancelled, roomID == room.room_id {
        self.error = error.localizedDescription
      }
    }
  }

  func wear(_ medal: LiveFansMedalInfo, room: LiveRoomIdentity, owner: String) async {
    guard !busy else { return }
    busy = true
    notice = nil
    error = nil
    defer { busy = false }
    do {
      try await BiliAPI.shared.wearFansMedal(medalID: medal.medalID, room: room.room_id, owner: owner)
      notice = "已佩戴粉丝牌「\(medal.badgeDisplay)」"
      await load(room: room, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }

  func takeOff(room: LiveRoomIdentity, owner: String) async {
    guard !busy else { return }
    busy = true
    notice = nil
    error = nil
    defer { busy = false }
    do {
      try await BiliAPI.shared.takeOffFansMedal(room: room.room_id, owner: owner)
      notice = "已取消佩戴粉丝牌"
      await load(room: room, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }

  func joinOrLightUp(room: LiveRoomIdentity, owner: String) async {
    guard !busy else { return }
    busy = true
    notice = nil
    error = nil
    defer { busy = false }
    do {
      try await BiliAPI.shared.sendFanClubLamp(
        room: room, owner: owner, giftID: snapshot.lampGiftID, price: snapshot.lampPrice)
      notice = snapshot.currentRoomMedal == nil ? "已成功加入主播粉丝团！" : "已发送粉丝团灯牌点亮勋章！"
      await load(room: room, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }
}

struct LiveFansClubPanel: View {
  let room: LiveRoomIdentity
  let anchorName: String
  @ObservedObject var store: LiveFansClubStore
  @EnvironmentObject private var accounts: AccountContext

  @State private var confirmLamp = false
  @State private var search = ""

  private var filteredMedals: [LiveFansMedalInfo] {
    let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !q.isEmpty else { return store.snapshot.allMedals }
    return store.snapshot.allMedals.filter {
      $0.medalName.lowercased().contains(q) || $0.anchorName.lowercased().contains(q)
    }
  }

  var body: some View {
    if accounts.state.active == nil {
      ContentUnavailableView {
        Label("登录后管理粉丝团与粉丝牌", systemImage: "heart.circle")
      } actions: {
        NavigationLink("登录") { DeferredPage { QRLoginView() } }
          .buttonStyle(.borderedProminent)
      }
    } else {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if let notice = store.notice {
            Label(notice, systemImage: "checkmark.circle.fill")
              .font(.footnote).foregroundStyle(.green)
              .padding(10).frame(maxWidth: .infinity, alignment: .leading)
              .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
          }
          if let error = store.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote).foregroundStyle(.orange)
              .padding(10).frame(maxWidth: .infinity, alignment: .leading)
              .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
          }

          currentAnchorSection
          allMedalsSection
        }
        .padding(14)
      }
      .task(id: "\(room.room_id):\(accounts.state.active ?? "")") {
        await store.load(room: room, owner: accounts.state.active)
      }
      .confirmationDialog("发送粉丝团灯牌？", isPresented: $confirmLamp) {
        Button(store.snapshot.currentRoomMedal == nil ? "消耗 1 电池加入粉丝团" : "消耗 1 电池点亮粉丝牌") {
          if let owner = accounts.state.active {
            Task { await store.joinOrLightUp(room: room, owner: owner) }
          }
        }
      } message: {
        Text("将向「\(anchorName)」赠送 1 个粉丝团灯牌（消耗 1 电池）。")
      }
    }
  }

  private var currentAnchorSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("当前主播粉丝团").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
        Spacer()
        Button {
          Task { await store.load(room: room, owner: accounts.state.active) }
        } label: {
          Image(systemName: "arrow.clockwise").font(.caption)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .disabled(store.loading)
      }

      if let medal = store.snapshot.currentRoomMedal {
        HStack(spacing: 10) {
          LiveMedal(text: medal.badgeDisplay)
          Text(medal.isLighted ? "已点亮" : "未点亮")
            .font(.caption.weight(.medium))
            .foregroundStyle(medal.isLighted ? .green : .orange)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background((medal.isLighted ? Color.green : Color.orange).opacity(0.16), in: Capsule())
          Spacer()
          if medal.isWearing {
            Text("佩戴中").font(.caption.weight(.semibold)).foregroundStyle(.cyan)
          }
        }

        if medal.nextIntimacy > 0 {
          VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: medal.intimacyProgress).tint(.pink)
            HStack {
              Text("亲密度 \(medal.intimacy) / \(medal.nextIntimacy)")
              Spacer()
              if medal.dayLimit > 0 {
                Text("今日 \(medal.todayFeed) / \(medal.dayLimit)")
              }
            }
            .font(.caption2).foregroundStyle(.white.opacity(0.65)).monospacedDigit()
          }
        }

        HStack(spacing: 10) {
          if let owner = accounts.state.active {
            if medal.isWearing {
              Button("取下粉丝牌") {
                Task { await store.takeOff(room: room, owner: owner) }
              }
              .buttonStyle(.bordered)
              .disabled(store.busy)
            } else {
              Button("佩戴本房间粉丝牌") {
                Task { await store.wear(medal, room: room, owner: owner) }
              }
              .buttonStyle(.borderedProminent)
              .tint(.pink)
              .disabled(store.busy)
            }

            if !medal.isLighted {
              Button("1 电池点亮") {
                confirmLamp = true
              }
              .buttonStyle(.borderedProminent)
              .tint(.orange)
              .disabled(store.busy)
            }
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 8) {
          Text("你尚未加入「\(anchorName)」的粉丝团").font(.footnote).foregroundStyle(.white.opacity(0.75))
          Button {
            TouchFeedback.light()
            confirmLamp = true
          } label: {
            Label("1 电池加入粉丝团", systemImage: "heart.fill")
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .tint(.pink)
          .disabled(store.busy)
        }
      }
    }
    .padding(12)
    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  private var allMedalsSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("我的全部粉丝牌（\(store.snapshot.allMedals.count)）")
          .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
        Spacer()
        if store.snapshot.wornMedal != nil, let owner = accounts.state.active {
          Button("卸下当前佩戴") {
            Task { await store.takeOff(room: room, owner: owner) }
          }
          .font(.caption).buttonStyle(.bordered).controlSize(.small)
          .disabled(store.busy)
        }
      }

      if store.snapshot.allMedals.count > 6 {
        TextField("搜索粉丝牌或主播名", text: $search)
          .textFieldStyle(.roundedBorder)
      }

      if store.loading && store.snapshot.allMedals.isEmpty {
        HStack { Spacer(); ProgressView("加载粉丝牌…"); Spacer() }.padding(.vertical, 20)
      } else if filteredMedals.isEmpty {
        Text("暂无匹配的粉丝牌").font(.footnote).foregroundStyle(.secondary).padding(.vertical, 12)
      } else {
        LazyVStack(spacing: 8) {
          ForEach(filteredMedals) { medal in
            HStack(spacing: 10) {
              LiveMedal(text: medal.badgeDisplay)
              VStack(alignment: .leading, spacing: 2) {
                Text(medal.anchorName.isEmpty ? "UID \(medal.targetUID)" : medal.anchorName)
                  .font(.footnote.weight(.medium)).foregroundStyle(.white).lineLimit(1)
                Text(medal.isLighted ? "已点亮" : "未点亮")
                  .font(.caption2).foregroundStyle(medal.isLighted ? Color.green : Color.secondary)
              }
              Spacer()
              if let owner = accounts.state.active {
                if medal.isWearing {
                  Text("佩戴中")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.cyan.opacity(0.16), in: Capsule())
                } else {
                  Button("佩戴") {
                    TouchFeedback.light()
                    Task { await store.wear(medal, room: room, owner: owner) }
                  }
                  .buttonStyle(.bordered)
                  .controlSize(.small)
                  .disabled(store.busy)
                }
              }
            }
            .padding(10)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          }
        }
      }
    }
  }
}
