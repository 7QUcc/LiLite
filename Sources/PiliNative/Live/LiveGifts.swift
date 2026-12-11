import SwiftUI

struct LiveGiftItem: Identifiable, Equatable, Sendable {
  enum Source: String, Equatable, Sendable {
    case gold
    case bag
  }

  let key: String
  let source: Source
  let giftID: Int
  let name: String
  let price: Int // in 1/100 battery (100 = 1 电池)
  let imageURL: String
  let counts: [Int]
  let maxCount: Int
  let allowCustomCount: Bool
  let bagID: Int64
  let stock: Int
  let expiresAt: Int64
  let cornerMark: String
  let giftType: Int
  let disabledReason: String

  var id: String { key }
  var isEnabled: Bool { disabledReason.isEmpty }

  var priceText: String {
    if source == .bag {
      return "背包 ×\(stock)"
    }
    if price == 0 { return "免费" }
    return Self.formatBattery(price) + " 电池"
  }

  static func formatBattery(_ raw: Int) -> String {
    let whole = raw / 100
    let rem = raw % 100
    if rem == 0 { return String(whole) }
    var frac = String(format: "%02d", rem)
    while frac.hasSuffix("0") { frac.removeLast() }
    return "\(whole).\(frac)"
  }
}

struct LiveGiftTab: Identifiable, Equatable, Sendable {
  let key: String
  let title: String
  let items: [LiveGiftItem]
  var id: String { key }
}

struct LiveWalletBalance: Equatable, Sendable {
  let gold: Int // 100 = 1 电池
  let silver: Int

  var batteryText: String { LiveGiftItem.formatBattery(gold) }
}

struct LiveGiftCatalogResult: Sendable {
  let tabs: [LiveGiftTab]
  let rawConfigs: [Int: [String: Any]]
  let maxSendCount: Int
}

extension BiliAPI {
  func fetchLiveWallet(owner: String) async throws -> LiveWalletBalance {
    let data = try await liveJSONGet(
      "/pay/v2/Pay/myWallet",
      expectedAccount: owner,
      requireLogin: true
    )
    guard let dict = data as? [String: Any] else {
      throw ServiceError("无法获取钱包余额")
    }
    return LiveWalletBalance(
      gold: max(0, Self.liveInt(dict["gold"]) ?? 0),
      silver: max(0, Self.liveInt(dict["silver"]) ?? 0)
    )
  }

  func fetchLiveGiftCatalog(room: Int64, owner: String?) async throws -> (
    tabs: [LiveGiftTab], bagTab: LiveGiftTab
  ) {
    let raw = try await liveJSONGet(
      "/xlive/web-room/v1/giftPanel/roomGiftList",
      query: ["room_id": String(room), "platform": "pc", "source": "live"],
      room: room,
      expectedAccount: owner
    )
    guard let dict = raw as? [String: Any],
      let giftData = dict["gift_data"] as? [String: Any],
      let giftConfig = dict["gift_config"] as? [String: Any],
      let roomList = giftData["room_gift_list"] as? [String: Any]
    else {
      throw ServiceError("无法解析直播间礼物列表")
    }

    var configMap: [Int: [String: Any]] = [:]
    func ingestConfigs(_ node: Any?) {
      let arr: [[String: Any]]
      if let list = node as? [[String: Any]] {
        arr = list
      } else if let obj = node as? [String: Any], let list = obj["list"] as? [[String: Any]] {
        arr = list
      } else {
        arr = []
      }
      for row in arr {
        guard let gid = Self.liveInt(row["id"] ?? row["gift_id"]), gid > 0 else { continue }
        var merged = configMap[gid] ?? [:]
        for (k, v) in row { merged[k] = v }
        configMap[gid] = merged
      }
    }
    ingestConfigs(giftConfig["base_config"])
    ingestConfigs(giftConfig["room_config"])

    let maxSend = max(1, Self.liveInt(giftData["max_send_gift"]) ?? 5000)

    func buildItem(
      config: [String: Any], key: String, source: LiveGiftItem.Source,
      bagID: Int64 = 0, stock: Int = 0, expiresAt: Int64 = 0, cornerMark: String = ""
    ) -> LiveGiftItem {
      let gid = Self.liveInt(config["id"] ?? config["gift_id"]) ?? 0
      let name = Self.liveString(config["name"]).isEmpty ? "礼物 \(gid)" : Self.liveString(config["name"])
      let price = max(0, Self.liveInt(config["price"]) ?? 0)
      let image = Self.liveString(config["img_basic"]).isEmpty
        ? Self.liveString(config["img_dynamic"]) : Self.liveString(config["img_basic"])
      let limit = Self.liveInt(config["max_send_limit"]) ?? maxSend
      var maximum = limit > 0 ? min(maxSend, limit) : maxSend
      if source == .bag { maximum = min(maximum, max(0, stock)) }

      var counts: [Int] = []
      if let countMap = config["count_map"] as? [[String: Any]] {
        for entry in countMap {
          if let num = Self.liveInt(entry["num"]), num > 0, num <= maximum, !counts.contains(num) {
            counts.append(num)
          }
        }
      }
      if counts.isEmpty && maximum > 0 { counts = [1] }

      let diy = (config["diy_count_map"] as? Bool == true) || (Self.liveInt(config["diy_count_map"]) == 1)
      let giftType = Self.liveInt(config["gift_type"]) ?? 0
      let coinType = Self.liveString(config["coin_type"])

      var disabledReason = ""
      if let special = config["special"] as? [String: Any],
        Self.liveInt(special["is_use"]) == 0
      {
        disabledReason = Self.liveString(special["tips"]).isEmpty ? "当前账号尚未解锁" : Self.liveString(special["tips"])
      } else if Self.liveInt(config["perm"]) == 0 || Self.liveInt(config["is_use"]) == 0 {
        disabledReason = "当前账号暂无法赠送"
      } else if source == .gold && !coinType.isEmpty && coinType != "gold" {
        disabledReason = "暂不支持此支付方式"
      } else if source == .bag && stock <= 0 {
        disabledReason = "库存不足"
      }

      return LiveGiftItem(
        key: key,
        source: source,
        giftID: gid,
        name: name,
        price: price,
        imageURL: image,
        counts: counts,
        maxCount: maximum,
        allowCustomCount: diy && maximum > 1,
        bagID: bagID,
        stock: stock,
        expiresAt: expiresAt,
        cornerMark: cornerMark,
        giftType: giftType,
        disabledReason: disabledReason
      )
    }

    var groups: [(String, String, [[String: Any]])] = []
    let mainRows = (roomList["gold_list"] as? [[String: Any]] ?? [])
      + (roomList["silver_list"] as? [[String: Any]] ?? [])
    groups.append(("main", "礼物", mainRows))

    if let rawTabs = giftData["tab_list"] as? [[String: Any]] {
      let sortedTabs = rawTabs.sorted {
        (Self.liveInt($0["position"]) ?? 0) < (Self.liveInt($1["position"]) ?? 0)
      }
      for tab in sortedTabs {
        let tid = Self.liveString(tab["tab_id"])
        let title = Self.liveString(tab["tab_name"])
        let rows = tab["list"] as? [[String: Any]] ?? []
        if !rows.isEmpty {
          groups.append((tid.isEmpty ? UUID().uuidString : tid, title.isEmpty ? "活动" : title, rows))
        }
      }
    }

    var tabs: [LiveGiftTab] = []
    for (key, title, rows) in groups {
      let sorted = rows.sorted {
        (Self.liveInt($0["position"]) ?? 0) < (Self.liveInt($1["position"]) ?? 0)
      }
      var seen = Set<Int>()
      var items: [LiveGiftItem] = []
      for row in sorted {
        guard let gid = Self.liveInt(row["gift_id"] ?? row["id"]), gid > 0, seen.insert(gid).inserted
        else { continue }
        var merged = configMap[gid] ?? [:]
        for (k, v) in row { merged[k] = v }
        merged["id"] = gid
        let item = buildItem(config: merged, key: "\(key):\(gid)", source: .gold)
        items.append(item)
      }
      if !items.isEmpty {
        tabs.append(LiveGiftTab(key: key, title: title, items: items))
      }
    }

    // Fetch user's backpack gifts when logged in.
    var bagItems: [LiveGiftItem] = []
    if let owner, !owner.isEmpty,
      let bagRaw = try? await liveJSONGet(
        "/xlive/web-room/v1/gift/bag_list",
        query: ["room_id": String(room)],
        room: room,
        expectedAccount: owner
      ) as? [String: Any]
    {
      ingestConfigs(bagRaw["gift_config"])
      let nowTs = Int64(Date().timeIntervalSince1970)
      if let rows = bagRaw["list"] as? [[String: Any]] {
        var seenBag = Set<Int64>()
        for row in rows {
          guard let bagID = Self.liveInt64(row["bag_id"]), bagID > 0, seenBag.insert(bagID).inserted,
            let gid = Self.liveInt(row["gift_id"]), gid > 0
          else { continue }
          let stock = Self.liveInt(row["gift_num"] ?? row["num"]) ?? 0
          let expires = Self.liveInt64(row["expire_at"] ?? row["expire_time"]) ?? 0
          if stock <= 0 || (expires > 0 && expires <= nowTs) { continue }
          var merged = configMap[gid] ?? [:]
          for (k, v) in row { merged[k] = v }
          merged["id"] = gid
          let corner = Self.liveString(row["corner_mark"])
          bagItems.append(
            buildItem(
              config: merged,
              key: "bag:\(bagID)",
              source: .bag,
              bagID: bagID,
              stock: stock,
              expiresAt: expires,
              cornerMark: corner
            )
          )
        }
      }
    }

    return (tabs, LiveGiftTab(key: "bag", title: "背包", items: bagItems))
  }

  func sendLiveGift(
    item: LiveGiftItem,
    quantity: Int,
    room: LiveRoomIdentity,
    owner: String
  ) async throws {
    guard quantity > 0, quantity <= item.maxCount else {
      throw ServiceError("赠送数量超出允许范围")
    }
    guard item.isEnabled else {
      throw ServiceError(item.disabledReason)
    }

    let endpoint: String
    var fields: [String: String] = [
      "uid": owner,
      "gift_id": String(item.giftID),
      "ruid": String(room.uid),
      "send_ruid": "0",
      "gift_num": String(quantity),
      "price": String(item.price),
      "platform": "pc",
      "biz_id": String(room.room_id),
      "storm_beat_id": "0",
    ]

    switch item.source {
    case .bag:
      endpoint = "/xlive/revenue/v1/gift/sendBag"
      fields["bag_id"] = String(item.bagID)
      fields["biz_code"] = "live"
    case .gold:
      if item.giftType == 6 {
        endpoint = "/xlive/revenue/v2/gift/sendGoldMultiUser"
        fields["coin_type"] = "gold"
        fields["bag_id"] = "0"
        fields["biz_code"] = "Live"
        fields["receive_users"] = "[{\"uid\":\(room.uid)}]"
        fields["all_flag"] = "0"
        fields["web_location"] = "444.8"
      } else {
        endpoint = "/xlive/revenue/v1/gift/sendGold"
        fields["coin_type"] = "gold"
        fields["bag_id"] = "0"
        fields["biz_code"] = "live"
        fields["rnd"] = String(Int(Date().timeIntervalSince1970))
        fields["visit_id"] = ""
      }
    }

    _ = try await liveFormPost(endpoint, room: room.room_id, fields: fields, expectedAccount: owner)
  }

  /// Sends the 1-battery fan-club light-sign gift (粉丝团灯牌) to join or light up the anchor's fans club.
  func sendFanClubLamp(room: LiveRoomIdentity, owner: String, giftID: Int = 31036, price: Int = 100) async throws {
    let lamp = LiveGiftItem(
      key: "lamp:\(giftID)",
      source: .gold,
      giftID: giftID,
      name: "粉丝团灯牌",
      price: price,
      imageURL: "",
      counts: [1],
      maxCount: 1,
      allowCustomCount: false,
      bagID: 0,
      stock: 0,
      expiresAt: 0,
      cornerMark: "",
      giftType: 0,
      disabledReason: ""
    )
    try await sendLiveGift(item: lamp, quantity: 1, room: room, owner: owner)
  }
}

struct LiveGiftPanel: View {
  let room: LiveRoomIdentity
  @EnvironmentObject private var accounts: AccountContext

  @State private var tabs: [LiveGiftTab] = []
  @State private var bagTab = LiveGiftTab(key: "bag", title: "背包", items: [])
  @State private var selectedTabKey = "main"
  @State private var selectedGiftKey: String?
  @State private var quantity = 1
  @State private var wallet: LiveWalletBalance?
  @State private var loading = false
  @State private var sending = false
  @State private var notice: String?
  @State private var error: String?
  @State private var pendingPaidConfirm: (LiveGiftItem, Int)?

  private var allTabs: [LiveGiftTab] {
    tabs + [bagTab]
  }

  private var activeTab: LiveGiftTab? {
    allTabs.first { $0.key == selectedTabKey } ?? allTabs.first
  }

  private var selectedGift: LiveGiftItem? {
    allTabs.flatMap(\.items).first { $0.key == selectedGiftKey }
  }

  private let columns = [GridItem(.adaptive(minimum: 82, maximum: 110), spacing: 10)]

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Divider().overlay(.white.opacity(0.08))

      if loading && tabs.isEmpty {
        Spacer()
        ProgressView("加载礼物列表中…")
        Spacer()
      } else {
        tabStrip
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if let notice {
              Label(notice, systemImage: "checkmark.circle.fill")
                .font(.footnote).foregroundStyle(.green)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }
            if let error {
              Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.orange)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }

            if let items = activeTab?.items, !items.isEmpty {
              LazyVGrid(columns: columns, spacing: 10) {
                ForEach(items) { gift in
                  giftCell(gift)
                }
              }
            } else {
              ContentUnavailableView(
                selectedTabKey == "bag" ? "背包暂无礼物" : "暂无可赠送礼物",
                systemImage: selectedTabKey == "bag" ? "bag" : "gift"
              )
              .padding(.vertical, 32)
            }
          }
          .padding(12)
        }
        sendFooterBar
      }
    }
    .task(id: "\(room.room_id):\(accounts.state.active ?? "")") {
      await loadAll()
    }
    .confirmationDialog(
      "确认赠送礼物？",
      isPresented: Binding(get: { pendingPaidConfirm != nil }, set: { if !$0 { pendingPaidConfirm = nil } }),
      presenting: pendingPaidConfirm
    ) { pair in
      Button("确认赠送（消耗 \(LiveGiftItem.formatBattery(pair.0.price * pair.1)) 电池）") {
        performSend(item: pair.0, count: pair.1)
      }
    } message: { pair in
      Text("将向主播赠送「\(pair.0.name)」×\(pair.1)，共消耗 \(LiveGiftItem.formatBattery(pair.0.price * pair.1)) 电池。")
    }
  }

  private var headerBar: some View {
    HStack(spacing: 10) {
      if let wallet {
        HStack(spacing: 4) {
          Image(systemName: "bolt.batteryblock.fill").foregroundStyle(.yellow)
          Text("\(wallet.batteryText) 电池").font(.subheadline.weight(.semibold)).monospacedDigit()
        }
      } else if accounts.state.active == nil {
        Text("登录后可查看余额并赠送礼物").font(.caption).foregroundStyle(.secondary)
      } else {
        Text("余额读取中…").font(.caption).foregroundStyle(.secondary)
      }
      Spacer()
      Button {
        Task { await loadAll() }
      } label: {
        Image(systemName: "arrow.clockwise").font(.subheadline)
      }
      .buttonStyle(.bordered).controlSize(.small)
      .disabled(loading)
    }
    .padding(.horizontal, 14).padding(.vertical, 8)
  }

  private var tabStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(allTabs) { tab in
          let active = (tab.key == (activeTab?.key ?? selectedTabKey))
          Button {
            selectedTabKey = tab.key
            if let first = tab.items.first(where: \.isEnabled) ?? tab.items.first {
              selectGift(first)
            } else {
              selectedGiftKey = nil
            }
          } label: {
            HStack(spacing: 4) {
              Text(tab.title)
              if tab.key == "bag" && !tab.items.isEmpty {
                Text("\(tab.items.count)")
                  .font(.caption2.weight(.bold))
                  .padding(.horizontal, 5).padding(.vertical, 1)
                  .background(.white.opacity(0.2), in: Capsule())
              }
            }
            .font(.subheadline.weight(active ? .semibold : .regular))
            .foregroundStyle(active ? .white : .white.opacity(0.65))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(active ? Color.accentColor : Color.white.opacity(0.08), in: Capsule())
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12).padding(.vertical, 8)
    }
  }

  private func giftCell(_ gift: LiveGiftItem) -> some View {
    let selected = selectedGiftKey == gift.key
    return Button {
      TouchFeedback.light()
      selectGift(gift)
    } label: {
      VStack(spacing: 5) {
        ZStack(alignment: .topTrailing) {
          if let url = httpsURL(gift.imageURL) {
            RemoteArtwork(url: url) { $0.resizable().scaledToFit() } placeholder: {
              Image(systemName: "gift.fill").foregroundStyle(.secondary)
            }
            .frame(width: 44, height: 44)
          } else {
            Image(systemName: "gift.fill").font(.title2).foregroundStyle(.pink).frame(width: 44, height: 44)
          }
          if !gift.cornerMark.isEmpty {
            Text(gift.cornerMark)
              .font(.system(size: 9, weight: .semibold))
              .foregroundStyle(.white)
              .padding(.horizontal, 4).padding(.vertical, 1)
              .background(.orange, in: Capsule())
          }
        }
        Text(gift.name).font(.caption.weight(.medium)).foregroundStyle(.white).lineLimit(1)
        Text(gift.priceText)
          .font(.caption2).foregroundStyle(gift.source == .bag ? .green : .yellow.opacity(0.9))
          .lineLimit(1)
      }
      .padding(.vertical, 8).padding(.horizontal, 6)
      .frame(maxWidth: .infinity)
      .background(
        selected ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.06),
        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .stroke(selected ? Color.accentColor : Color.white.opacity(0.08), lineWidth: selected ? 1.5 : 0.6)
      )
      .opacity(gift.isEnabled ? 1 : 0.45)
    }
    .buttonStyle(.plain)
  }

  private var sendFooterBar: some View {
    VStack(spacing: 8) {
      Divider().overlay(.white.opacity(0.1))
      if accounts.state.active == nil {
        HStack {
          Text("请先登录账号再赠送礼物").font(.footnote).foregroundStyle(.secondary)
          Spacer()
          NavigationLink("登录") { DeferredPage { QRLoginView() } }
            .buttonStyle(.borderedProminent).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.bottom, 10)
      } else if let gift = selectedGift {
        if !gift.isEnabled {
          Text(gift.disabledReason).font(.caption).foregroundStyle(.orange)
            .padding(.horizontal, 14).padding(.bottom, 10)
        } else {
          HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 6) {
                ForEach(gift.counts, id: \.self) { count in
                  Button {
                    quantity = count
                  } label: {
                    Text("×\(count)")
                      .font(.caption.weight(.semibold)).monospacedDigit()
                      .padding(.horizontal, 10).padding(.vertical, 6)
                      .background(
                        quantity == count ? Color.accentColor : Color.white.opacity(0.1),
                        in: Capsule()
                      )
                      .foregroundStyle(.white)
                  }
                  .buttonStyle(.plain)
                }
              }
            }

            Button {
              TouchFeedback.light()
              if gift.source == .gold && gift.price > 0 {
                pendingPaidConfirm = (gift, quantity)
              } else {
                performSend(item: gift, count: quantity)
              }
            } label: {
              HStack(spacing: 5) {
                if sending { ProgressView().controlSize(.small).tint(.white) }
                Text(
                  gift.source == .bag
                    ? "免费赠送"
                    : "赠送（\(LiveGiftItem.formatBattery(gift.price * quantity)) 电池）"
                )
                .font(.subheadline.weight(.semibold))
              }
              .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
            .disabled(sending)
          }
          .padding(.horizontal, 14).padding(.bottom, 10)
        }
      }
    }
    .background(Color.black.opacity(0.25))
  }

  private func selectGift(_ gift: LiveGiftItem) {
    selectedGiftKey = gift.key
    quantity = gift.counts.first ?? 1
    error = nil
  }

  private func loadAll() async {
    loading = true
    error = nil
    defer { loading = false }
    let owner = accounts.state.active
    do {
      async let catalogTask = BiliAPI.shared.fetchLiveGiftCatalog(room: room.room_id, owner: owner)
      async let walletTask: LiveWalletBalance? = fetchOptionalWallet(owner)
      let (loadedTabs, loadedBag) = try await catalogTask
      let loadedWallet = await walletTask
      guard !Task.isCancelled else { return }
      self.tabs = loadedTabs
      self.bagTab = loadedBag
      self.wallet = loadedWallet
      if selectedGift == nil, let first = activeTab?.items.first(where: \.isEnabled) ?? loadedTabs.first?.items.first {
        selectGift(first)
      }
    } catch {
      if !Task.isCancelled {
        self.error = error.localizedDescription
      }
    }
  }

  private func fetchOptionalWallet(_ owner: String?) async -> LiveWalletBalance? {
    guard let owner, !owner.isEmpty else { return nil }
    return try? await BiliAPI.shared.fetchLiveWallet(owner: owner)
  }

  private func performSend(item: LiveGiftItem, count: Int) {
    guard let owner = accounts.state.active, !sending else { return }
    sending = true
    notice = nil
    error = nil
    Task {
      defer { sending = false }
      do {
        if item.source == .gold, let wallet, wallet.gold < item.price * count {
          throw ServiceError("电池余额不足（当前 \(wallet.batteryText) 电池）")
        }
        try await BiliAPI.shared.sendLiveGift(item: item, quantity: count, room: room, owner: owner)
        notice = "已赠送「\(item.name)」×\(count)"
        await loadAll()
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
