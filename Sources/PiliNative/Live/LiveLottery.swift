import SwiftUI

struct LiveRedPocket: Identifiable, Equatable, Sendable {
  struct Award: Identifiable, Equatable, Sendable {
    let giftID: Int
    let giftName: String
    let giftPic: String
    let num: Int
    var id: Int { giftID }
  }

  let lotID: Int64
  let senderUID: Int64
  let senderName: String
  let senderFace: String
  let danmu: String
  let joinRequirement: Int
  let startTime: Int64
  let endTime: Int64
  let totalPrice: Int
  let awards: [Award]
  var userStatus: Int
  let lotStatus: Int
  let serverOffsetSeconds: Double

  var id: Int64 { lotID }
  var isJoined: Bool { userStatus == 1 }
  var isEnded: Bool { lotStatus == 2 }

  var batteryValueText: String {
    let whole = totalPrice / 100
    let rem = totalPrice % 100
    if rem == 0 { return "\(whole) 电池" }
    return String(format: "%d.%02d 电池", whole, rem)
  }

  func remainingSeconds(at now: Date = Date()) -> Int {
    let serverNow = now.timeIntervalSince1970 + serverOffsetSeconds
    return max(0, Int(Double(endTime) - serverNow))
  }
}

struct LiveAnchorLottery: Identifiable, Equatable, Sendable {
  let id: Int64
  let awardName: String
  let awardNum: Int
  let awardImage: String
  let danmu: String
  let requireText: String
  let requireType: Int
  let requireValue: Int
  let giftID: Int
  let giftName: String
  let giftNum: Int
  let giftPrice: Int
  let endTimestamp: Int64
  let status: Int
  let lotStatus: Int
  let curGiftNum: Int
  let serverOffsetSeconds: Double

  var requiresPaidGift: Bool { giftID > 0 && giftPrice > 0 }
  var isActive: Bool { status == 0 && lotStatus == 0 }

  var giftCostBatteryText: String {
    let total = giftPrice * max(1, giftNum)
    let whole = total / 100
    let rem = total % 100
    if rem == 0 { return "\(whole) 电池" }
    return String(format: "%d.%02d 电池", whole, rem)
  }

  func remainingSeconds(at now: Date = Date()) -> Int {
    let serverNow = now.timeIntervalSince1970 + serverOffsetSeconds
    return max(0, Int(Double(endTimestamp) - serverNow))
  }
}

struct LiveLotterySnapshot: Equatable, Sendable {
  var redPockets: [LiveRedPocket] = []
  var anchorLottery: LiveAnchorLottery? = nil

  var activeCount: Int {
    let now = Date()
    let activePockets = redPockets.filter { !$0.isEnded && $0.remainingSeconds(at: now) > 0 }.count
    let activeAnchor = anchorLottery.map { $0.isActive && $0.remainingSeconds(at: now) > 0 ? 1 : 0 } ?? 0
    return activePockets + activeAnchor
  }

  var unjoinedRedPockets: [LiveRedPocket] {
    let now = Date()
    return redPockets.filter { !$0.isEnded && !$0.isJoined && $0.remainingSeconds(at: now) > 0 }
  }
}

extension BiliAPI {
  func fetchLiveLotteries(room: Int64, owner: String?) async throws -> LiveLotterySnapshot {
    let raw = try await liveJSONGet(
      "/xlive/lottery-interface/v1/lottery/getLotteryInfoWeb",
      query: ["roomid": String(room)],
      room: room,
      expectedAccount: owner
    )
    guard let dict = raw as? [String: Any] else { return LiveLotterySnapshot() }
    let now = Date().timeIntervalSince1970

    var pockets: [LiveRedPocket] = []
    if let list = dict["popularity_red_pocket"] as? [[String: Any]] {
      for item in list {
        guard let lotID = Self.liveInt64(item["lot_id"]), lotID > 0 else { continue }
        let currentTime = Self.liveInt64(item["current_time"]) ?? Int64(now)
        let offset = Double(currentTime) - now
        let startTime = Self.liveInt64(item["start_time"]) ?? currentTime
        let lastTime = Self.liveInt64(item["last_time"]) ?? 0
        let endTime = Self.liveInt64(item["end_time"]) ?? (startTime + lastTime)
        var awards: [LiveRedPocket.Award] = []
        if let rawAwards = item["awards"] as? [[String: Any]] {
          for a in rawAwards {
            guard let gid = Self.liveInt(a["gift_id"]), gid > 0 else { continue }
            awards.append(
              LiveRedPocket.Award(
                giftID: gid,
                giftName: Self.liveString(a["gift_name"]),
                giftPic: Self.liveString(a["gift_pic"]),
                num: Self.liveInt(a["num"]) ?? 1
              )
            )
          }
        }
        pockets.append(
          LiveRedPocket(
            lotID: lotID,
            senderUID: Self.liveInt64(item["sender_uid"]) ?? 0,
            senderName: Self.liveString(item["sender_name"]),
            senderFace: Self.liveString(item["sender_face"]),
            danmu: Self.liveString(item["danmu"]),
            joinRequirement: Self.liveInt(item["join_requirement"]) ?? 0,
            startTime: startTime,
            endTime: endTime,
            totalPrice: Self.liveInt(item["total_price"]) ?? 0,
            awards: awards,
            userStatus: Self.liveInt(item["user_status"]) ?? 2,
            lotStatus: Self.liveInt(item["lot_status"]) ?? 1,
            serverOffsetSeconds: offset
          )
        )
      }
    }

    var anchor: LiveAnchorLottery?
    if let a = dict["anchor"] as? [String: Any], let aid = Self.liveInt64(a["id"]), aid > 0 {
      let currentTime = Self.liveInt64(a["current_time"]) ?? Int64(now)
      let offset = Double(currentTime) - now
      let remaining = Self.liveInt64(a["time"]) ?? 0
      anchor = LiveAnchorLottery(
        id: aid,
        awardName: Self.liveString(a["award_name"]),
        awardNum: Self.liveInt(a["award_num"]) ?? 1,
        awardImage: Self.liveString(a["award_image"]),
        danmu: Self.liveString(a["danmu"]),
        requireText: Self.liveString(a["require_text"]),
        requireType: Self.liveInt(a["require_type"]) ?? 0,
        requireValue: Self.liveInt(a["require_value"]) ?? 0,
        giftID: Self.liveInt(a["gift_id"]) ?? 0,
        giftName: Self.liveString(a["gift_name"]),
        giftNum: Self.liveInt(a["gift_num"]) ?? 0,
        giftPrice: Self.liveInt(a["gift_price"]) ?? 0,
        endTimestamp: currentTime + max(0, remaining),
        status: Self.liveInt(a["status"]) ?? 0,
        lotStatus: Self.liveInt(a["lot_status"]) ?? 0,
        curGiftNum: Self.liveInt(a["cur_gift_num"]) ?? 0,
        serverOffsetSeconds: offset
      )
    }

    return LiveLotterySnapshot(redPockets: pockets, anchorLottery: anchor)
  }

  func drawLiveRedPocket(room: Int64, ruid: Int64, lotID: Int64, owner: String) async throws -> String {
    let data = try await liveFormPost(
      "/xlive/lottery-interface/v1/popularityRedPocket/RedPocketDraw",
      room: room,
      fields: [
        "room_id": String(room),
        "ruid": String(ruid),
        "lot_id": String(lotID),
        "jump_from": "0",
        "session_id": "",
        "spm_id": "444.8.red_envelope.extract",
        "visit_id": "",
      ],
      expectedAccount: owner
    )
    if let dict = data as? [String: Any], let joinStatus = Self.liveInt(dict["join_status"]) {
      if joinStatus == 1 { return "已参与福袋抽奖，等待开奖！" }
      if joinStatus == 2 { return "已参与过该福袋" }
    }
    return "已成功参与福袋抽奖，等待开奖！"
  }

  func joinLiveAnchorLottery(room: Int64, lotteryID: Int64, owner: String) async throws -> String {
    _ = try await liveFormPost(
      "/xlive/lottery-interface/v1/Anchor/Join",
      room: room,
      fields: [
        "id": String(lotteryID),
        "room_id": String(room),
        "platform": "pc",
        "visit_id": "",
      ],
      expectedAccount: owner
    )
    return "已成功参与天选时刻抽奖！"
  }
}

@MainActor final class LiveLotteryStore: ObservableObject {
  @Published private(set) var snapshot = LiveLotterySnapshot()
  @Published private(set) var loading = false
  @Published private(set) var busyID: Int64?
  @Published var notice: String?
  @Published var error: String?

  private var roomID: Int64 = 0

  func load(room: Int64, owner: String?) async {
    if roomID != room {
      roomID = room
      snapshot = LiveLotterySnapshot()
      notice = nil
      error = nil
    }
    loading = true
    defer { loading = false }
    do {
      let fresh = try await BiliAPI.shared.fetchLiveLotteries(room: room, owner: owner)
      guard !Task.isCancelled, roomID == room else { return }
      snapshot = fresh
      error = nil
    } catch {
      if !Task.isCancelled, roomID == room {
        self.error = error.localizedDescription
      }
    }
  }

  func draw(pocket: LiveRedPocket, room: LiveRoomIdentity, owner: String) async {
    guard busyID == nil else { return }
    busyID = pocket.lotID
    notice = nil
    error = nil
    defer { busyID = nil }
    do {
      let msg = try await BiliAPI.shared.drawLiveRedPocket(
        room: room.room_id, ruid: room.uid, lotID: pocket.lotID, owner: owner)
      notice = msg
      if let idx = snapshot.redPockets.firstIndex(where: { $0.lotID == pocket.lotID }) {
        snapshot.redPockets[idx].userStatus = 1
      }
      await load(room: room.room_id, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }

  func drawAll(room: LiveRoomIdentity, owner: String) async {
    let targets = snapshot.unjoinedRedPockets
    guard !targets.isEmpty, busyID == nil else { return }
    var succeeded = 0
    var lastError: String?
    for pocket in targets {
      busyID = pocket.lotID
      do {
        _ = try await BiliAPI.shared.drawLiveRedPocket(
          room: room.room_id, ruid: room.uid, lotID: pocket.lotID, owner: owner)
        succeeded += 1
      } catch {
        lastError = error.localizedDescription
      }
    }
    busyID = nil
    if succeeded > 0 {
      notice = "已一键参与 \(succeeded) 个福袋抽奖！"
    }
    if let lastError, succeeded == 0 {
      self.error = lastError
    }
    await load(room: room.room_id, owner: owner)
  }

  func joinAnchor(_ lottery: LiveAnchorLottery, room: LiveRoomIdentity, owner: String) async {
    guard busyID == nil else { return }
    busyID = lottery.id
    notice = nil
    error = nil
    defer { busyID = nil }
    do {
      let msg = try await BiliAPI.shared.joinLiveAnchorLottery(
        room: room.room_id, lotteryID: lottery.id, owner: owner)
      notice = msg
      await load(room: room.room_id, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }
}

struct LiveLotteryPanel: View {
  let room: LiveRoomIdentity
  @ObservedObject var store: LiveLotteryStore
  @EnvironmentObject private var accounts: AccountContext
  @State private var confirmPaidAnchor: LiveAnchorLottery?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Text("直播间福袋与天选时刻")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.85))
          Spacer()
          Button {
            Task { await store.load(room: room.room_id, owner: accounts.state.active) }
          } label: {
            Label("刷新", systemImage: "arrow.clockwise")
              .font(.caption.weight(.medium))
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(store.loading)
        }

        if let notice = store.notice {
          Label(notice, systemImage: "checkmark.circle.fill")
            .font(.footnote)
            .foregroundStyle(.green)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        if let error = store.error {
          Label(error, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }

        if accounts.state.active == nil {
          HStack {
            Text("登录后即可一键抢福袋与参与天选时刻").font(.footnote).foregroundStyle(.secondary)
            Spacer()
            NavigationLink("登录") { DeferredPage { QRLoginView() } }
              .buttonStyle(.borderedProminent).controlSize(.small)
          }
          .padding(12)
          .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }

        if store.snapshot.unjoinedRedPockets.count > 1, let owner = accounts.state.active {
          Button {
            TouchFeedback.light()
            Task { await store.drawAll(room: room, owner: owner) }
          } label: {
            HStack {
              Image(systemName: "sparkles")
              Text("一键抢全部福袋（\(store.snapshot.unjoinedRedPockets.count) 个）").fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .tint(.red)
          .disabled(store.busyID != nil)
        }

        if let anchor = store.snapshot.anchorLottery {
          anchorCard(anchor)
        }

        if !store.snapshot.redPockets.isEmpty {
          ForEach(store.snapshot.redPockets) { pocket in
            redPocketCard(pocket)
          }
        }

        if !store.loading && store.snapshot.redPockets.isEmpty && store.snapshot.anchorLottery == nil {
          ContentUnavailableView {
            Label("当前直播间暂无福袋或天选时刻", systemImage: "gift.circle")
          } description: {
            Text("有新福袋或天选时刻开启时会自动提醒，也可点击右上角手动刷新。")
          }
          .padding(.vertical, 28)
        }
      }
      .padding(14)
    }
    .task(id: "\(room.room_id):\(accounts.state.active ?? "")") {
      await store.load(room: room.room_id, owner: accounts.state.active)
    }
    .confirmationDialog(
      "确认参与天选时刻？",
      isPresented: Binding(get: { confirmPaidAnchor != nil }, set: { if !$0 { confirmPaidAnchor = nil } }),
      presenting: confirmPaidAnchor
    ) { item in
      Button("确认并消耗 \(item.giftCostBatteryText) 参与") {
        if let owner = accounts.state.active {
          Task { await store.joinAnchor(item, room: room, owner: owner) }
        }
      }
    } message: { item in
      Text("该天选时刻需要赠送「\(item.giftName) ×\(max(1, item.giftNum))」（价值 \(item.giftCostBatteryText)），是否确认参与？")
    }
  }

  private func redPocketCard(_ pocket: LiveRedPocket) -> some View {
    TimelineView(.periodic(from: .now, by: 1)) { tick in
      let left = pocket.remainingSeconds(at: tick.date)
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          ProfileAvatar(url: httpsURL(pocket.senderFace), size: 34)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text("人气福袋").font(.subheadline.weight(.bold)).foregroundStyle(.white)
              Text(pocket.batteryValueText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.yellow)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.yellow.opacity(0.16), in: Capsule())
            }
            Text("由 \(pocket.senderName.isEmpty ? "热心观众" : pocket.senderName) 发出")
              .font(.caption).foregroundStyle(.white.opacity(0.65))
          }
          Spacer()
          Text(pocket.isEnded || left == 0 ? "已开奖" : formatCountdown(left))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(left > 0 && !pocket.isEnded ? Color.red : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.white.opacity(0.08), in: Capsule())
        }

        if !pocket.danmu.isEmpty {
          Text("参与弹幕：\(pocket.danmu)")
            .font(.caption)
            .foregroundStyle(.white.opacity(0.75))
        }

        if !pocket.awards.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
              ForEach(pocket.awards) { award in
                HStack(spacing: 4) {
                  if let url = httpsURL(award.giftPic) {
                    RemoteArtwork(url: url) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                      .frame(width: 22, height: 22)
                  }
                  Text("\(award.giftName) ×\(award.num)")
                    .font(.caption2).foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
              }
            }
          }
        }

        HStack {
          if pocket.isJoined {
            Label("已参与抽奖，等待开奖", systemImage: "checkmark.seal.fill")
              .font(.footnote.weight(.medium))
              .foregroundStyle(.green)
          } else if pocket.isEnded || left == 0 {
            Text("该福袋已结束").font(.footnote).foregroundStyle(.secondary)
          } else if let owner = accounts.state.active {
            Button {
              TouchFeedback.light()
              Task { await store.draw(pocket: pocket, room: room, owner: owner) }
            } label: {
              HStack {
                if store.busyID == pocket.lotID {
                  ProgressView().controlSize(.small).tint(.white)
                } else {
                  Image(systemName: "envelope.open.fill")
                }
                Text("一键抢福袋").fontWeight(.semibold)
              }
              .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(store.busyID != nil)
          }
        }
      }
      .padding(12)
      .background(
        LinearGradient(
          colors: [Color(red: 0.45, green: 0.11, blue: 0.14).opacity(0.55), Color.white.opacity(0.07)],
          startPoint: .topLeading, endPoint: .bottomTrailing
        ),
        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .stroke(.red.opacity(0.32), lineWidth: 0.8)
      )
    }
  }

  private func anchorCard(_ item: LiveAnchorLottery) -> some View {
    TimelineView(.periodic(from: .now, by: 1)) { tick in
      let left = item.remainingSeconds(at: tick.date)
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          if let url = httpsURL(item.awardImage) {
            RemoteArtwork(url: url) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.08) }
              .frame(width: 44, height: 44)
              .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
          }
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text("天选时刻").font(.caption.weight(.bold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.purple, in: Capsule())
              Text("\(item.awardName) ×\(item.awardNum)")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
            }
            if !item.requireText.isEmpty {
              Text("参与条件：\(item.requireText)").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            if !item.danmu.isEmpty {
              Text("口令弹幕：\(item.danmu)").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
          }
          Spacer()
          Text(!item.isActive || left == 0 ? "已结束" : formatCountdown(left))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(item.isActive && left > 0 ? Color.purple : Color.secondary)
        }

        if item.isActive && left > 0, let owner = accounts.state.active {
          Button {
            TouchFeedback.light()
            if item.requiresPaidGift {
              confirmPaidAnchor = item
            } else {
              Task { await store.joinAnchor(item, room: room, owner: owner) }
            }
          } label: {
            HStack {
              if store.busyID == item.id { ProgressView().controlSize(.small).tint(.white) }
              Text(item.requiresPaidGift ? "参与天选时刻（需 \(item.giftCostBatteryText)）" : "一键参与天选时刻")
                .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
          .tint(.purple)
          .disabled(store.busyID != nil)
        }
      }
      .padding(12)
      .background(.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .stroke(.purple.opacity(0.35), lineWidth: 0.8)
      )
    }
  }

  private func formatCountdown(_ seconds: Int) -> String {
    String(format: "%02d:%02d", seconds / 60, seconds % 60)
  }
}
