import SwiftUI

struct LivePredictionCard: Identifiable, Equatable, Sendable {
  let id: String
  let question: String
  let optionA: String
  let optionB: String
  let countA: Int
  let countB: Int
  let cost: Int
  let status: Int // 1 = open, 2 = locked/waiting, 3 = settled, 4 = refunded
  let myAnswer: Int // 0 = none, 1 = A, 2 = B
  let correctAnswer: Int
  let deadline: Int64
  let serverOffsetSeconds: Double

  var totalCount: Int { countA + countB }

  var ratioA: Double {
    guard totalCount > 0 else { return 0.5 }
    return Double(countA) / Double(totalCount)
  }

  func remainingSeconds(at now: Date = Date()) -> Int {
    let serverNow = now.timeIntervalSince1970 + serverOffsetSeconds
    return max(0, Int(Double(deadline) - serverNow))
  }

  func estimatedReward(side: Int, joining: Bool) -> Int {
    let mine = side == 1 ? countA : countB
    let other = side == 1 ? countB : countA
    return (max(0, cost) * other) / max(1, mine + (joining ? 1 : 0))
  }

  var statusText: String {
    switch status {
    case 1: return "进行中"
    case 2: return "已封盘 · 等待结算"
    case 3: return "已结算"
    case 4: return "已流局退还"
    default: return "已结束"
    }
  }
}

struct LivePredictionHistoryItem: Identifiable, Equatable, Sendable {
  let id: String
  let question: String
  let answer: String
  let myChoice: String
  let anchorName: String
  let delta: Int?
  let status: Int
  let publishTime: Int64
}

extension BiliAPI {
  func fetchLivePredictions(
    room: LiveRoomIdentity,
    owner: String
  ) async throws -> (cards: [LivePredictionCard], coins: Int?, offset: Double) {
    let localNow = Date().timeIntervalSince1970
    var offset: Double = 0
    if let tsData = try? await liveJSONGet(
      "/xlive/open-interface/v1/rtc/getTimestamp",
      room: room.room_id
    ) as? [String: Any],
      let serverTs = Self.liveInt64(tsData["timestamp"]), serverTs > 0
    {
      offset = Double(serverTs) - localNow
    }

    let raw = try await liveJSONGet(
      "/xlive/app-ucenter/v1/elden/get_by_user",
      query: ["uid": owner, "anchor_id": String(room.uid), "with_history": "true"],
      room: room.room_id,
      expectedAccount: owner,
      requireLogin: true
    )
    guard let dict = raw as? [String: Any] else {
      throw ServiceError("无法解析直播间预言数据")
    }

    let coins = Self.liveInt(dict["user_smh_num"]).flatMap { $0 >= 0 ? $0 : nil }
    var cards: [LivePredictionCard] = []
    if let rows = dict["prophets"] as? [[String: Any]] {
      for row in rows {
        guard let prophet = row["prophet"] as? [String: Any],
          let q = prophet["question"] as? [String: Any]
        else { continue }
        let pid = Self.liveString(prophet["prophet_id"])
        let question = Self.liveString(q["question"])
        guard !pid.isEmpty, !question.isEmpty else { continue }
        let counts = prophet["answer_count"] as? [String: Any]
        cards.append(
          LivePredictionCard(
            id: pid,
            question: question,
            optionA: Self.liveString(q["answer_a"]),
            optionB: Self.liveString(q["answer_b"]),
            countA: max(0, Self.liveInt(counts?["a"]) ?? 0),
            countB: max(0, Self.liveInt(counts?["b"]) ?? 0),
            cost: max(0, Self.liveInt(prophet["smh_spend"]) ?? 0),
            status: Self.liveInt(prophet["prophet_status"]) ?? 0,
            myAnswer: Self.liveInt(row["my_answer"]) ?? 0,
            correctAnswer: Self.liveInt(prophet["correct_answer"]) ?? 0,
            deadline: Self.liveInt64(prophet["count_down_time"]) ?? 0,
            serverOffsetSeconds: offset
          )
        )
      }
    }
    return (cards, coins, offset)
  }

  func fetchLivePredictionHistory(room: LiveRoomIdentity, owner: String) async throws -> [LivePredictionHistoryItem] {
    // Note: "hsitory_user" is the exact spelling on Bilibili's elden service.
    let raw = try await liveJSONGet(
      "/xlive/app-ucenter/v1/elden/hsitory_user",
      query: ["uid": owner],
      room: room.room_id,
      expectedAccount: owner,
      requireLogin: true
    )
    guard let dict = raw as? [String: Any] else { return [] }
    guard let rows = dict["prophet_history"] as? [[String: Any]] else { return [] }
    var items: [LivePredictionHistoryItem] = []
    for row in rows.prefix(100) {
      guard let prophet = row["prophet"] as? [String: Any],
        let q = prophet["question"] as? [String: Any]
      else { continue }
      let question = Self.liveString(q["question"])
      guard !question.isEmpty else { continue }
      let answers = ["", Self.liveString(q["answer_a"]), Self.liveString(q["answer_b"])]
      let correctIdx = Self.liveInt(prophet["correct_answer"]) ?? 0
      let mineIdx = Self.liveInt(row["my_answer"]) ?? 0
      let status = Self.liveInt(prophet["prophet_status"]) ?? 0
      let rawDelta = Self.liveInt(row["smh_num_change"])
      let delta = (status == 3 && mineIdx > 0) ? rawDelta : nil
      let pid = Self.liveString(prophet["prophet_id"])
      items.append(
        LivePredictionHistoryItem(
          id: pid.isEmpty ? UUID().uuidString : pid,
          question: question,
          answer: answers.indices.contains(correctIdx) && !answers[correctIdx].isEmpty ? answers[correctIdx] : "—",
          myChoice: answers.indices.contains(mineIdx) && !answers[mineIdx].isEmpty ? answers[mineIdx] : "—",
          anchorName: Self.liveString(row["anchor_name"]),
          delta: delta,
          status: status,
          publishTime: Self.liveInt64(prophet["publish_time"]) ?? 0
        )
      )
    }
    return items
  }

  func joinLivePrediction(
    room: LiveRoomIdentity,
    prophetID: String,
    side: Int,
    cost: Int,
    owner: String
  ) async throws {
    guard side == 1 || side == 2 else { throw ServiceError("预言选项无效") }
    if let balanceRaw = try? await liveJSONGet(
      "/xlive/app-ucenter/v1/elden/is_in_fans_group",
      query: ["uid": owner, "anchor_id": String(room.uid)],
      room: room.room_id,
      expectedAccount: owner,
      requireLogin: true
    ) as? [String: Any],
      let coins = Self.liveInt(balanceRaw["smh_num"]), coins >= 0, coins < cost
    {
      throw ServiceError("预言币余额不足（当前 \(coins)，需要 \(cost)）")
    }

    _ = try await liveFormPost(
      "/xlive/app-ucenter/v1/elden/user_join",
      room: room.room_id,
      fields: [
        "uid": owner,
        "anchor_id": String(room.uid),
        "prophet_id": prophetID,
        "answer": String(side),
        "visit_id": "",
      ],
      expectedAccount: owner
    )
  }
}

@MainActor final class LivePredictionStore: ObservableObject {
  @Published private(set) var cards: [LivePredictionCard] = []
  @Published private(set) var coins: Int?
  @Published private(set) var histories: [LivePredictionHistoryItem]?
  @Published private(set) var loading = false
  @Published private(set) var loadingHistory = false
  @Published private(set) var submitting = false
  @Published var notice: String?
  @Published var error: String?

  private var roomID: Int64 = 0

  var openCount: Int {
    let now = Date()
    return cards.filter { $0.status == 1 && $0.remainingSeconds(at: now) > 0 }.count
  }

  func load(room: LiveRoomIdentity, owner: String?) async {
    if roomID != room.room_id {
      roomID = room.room_id
      cards = []
      coins = nil
      histories = nil
      notice = nil
      error = nil
    }
    guard let owner, !owner.isEmpty else {
      cards = []
      coins = nil
      return
    }
    loading = true
    defer { loading = false }
    do {
      let result = try await BiliAPI.shared.fetchLivePredictions(room: room, owner: owner)
      guard !Task.isCancelled, roomID == room.room_id else { return }
      cards = result.cards
      coins = result.coins
      error = nil
    } catch {
      if !Task.isCancelled, roomID == room.room_id {
        self.error = error.localizedDescription
      }
    }
  }

  func loadHistory(room: LiveRoomIdentity, owner: String) async {
    guard !loadingHistory else { return }
    loadingHistory = true
    defer { loadingHistory = false }
    do {
      histories = try await BiliAPI.shared.fetchLivePredictionHistory(room: room, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }

  func join(card: LivePredictionCard, side: Int, room: LiveRoomIdentity, owner: String) async {
    guard !submitting else { return }
    submitting = true
    notice = nil
    error = nil
    defer { submitting = false }
    do {
      try await BiliAPI.shared.joinLivePrediction(
        room: room, prophetID: card.id, side: side, cost: card.cost, owner: owner)
      notice = "已参与预言「\(side == 1 ? card.optionA : card.optionB)」，等待结算"
      await load(room: room, owner: owner)
    } catch {
      self.error = error.localizedDescription
    }
  }
}

struct LivePredictionPanel: View {
  let room: LiveRoomIdentity
  @ObservedObject var store: LivePredictionStore
  @EnvironmentObject private var accounts: AccountContext

  @State private var tab = 0 // 0 = 当前预言, 1 = 预言历史
  @State private var confirmChoice: (LivePredictionCard, Int)?

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Picker("", selection: $tab) {
          Text("当前预言").tag(0)
          Text("预言历史").tag(1)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 190)

        Spacer()

        if let coins = store.coins {
          Label("\(coins)", systemImage: "bitcoinsign.circle.fill")
            .font(.caption.weight(.semibold)).monospacedDigit()
            .foregroundStyle(.yellow)
        }

        Button {
          Task {
            if tab == 0 {
              await store.load(room: room, owner: accounts.state.active)
            } else if let owner = accounts.state.active {
              await store.loadHistory(room: room, owner: owner)
            }
          }
        } label: {
          Image(systemName: "arrow.clockwise").font(.caption)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .disabled(store.loading || store.loadingHistory)
      }
      .padding(.horizontal, 14).padding(.vertical, 8)

      Divider().overlay(.white.opacity(0.08))

      if accounts.state.active == nil {
        ContentUnavailableView {
          Label("登录后可参与直播间预言", systemImage: "sparkles")
        } actions: {
          NavigationLink("登录") { DeferredPage { QRLoginView() } }
            .buttonStyle(.borderedProminent)
        }
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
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

            if tab == 0 {
              currentPredictionsContent
            } else {
              historyContent
            }
          }
          .padding(14)
        }
      }
    }
    .task(id: "\(room.room_id):\(accounts.state.active ?? "")") {
      await store.load(room: room, owner: accounts.state.active)
    }
    .onChange(of: tab) { _, next in
      if next == 1, store.histories == nil, let owner = accounts.state.active {
        Task { await store.loadHistory(room: room, owner: owner) }
      }
    }
    .confirmationDialog(
      "确认参与预言？",
      isPresented: Binding(get: { confirmChoice != nil }, set: { if !$0 { confirmChoice = nil } }),
      presenting: confirmChoice
    ) { pair in
      let (card, side) = pair
      Button("投入 \(card.cost) 参与「\(side == 1 ? card.optionA : card.optionB)」") {
        if let owner = accounts.state.active {
          Task { await store.join(card: card, side: side, room: room, owner: owner) }
        }
      }
    } message: { pair in
      let (card, side) = pair
      let reward = card.estimatedReward(side: side, joining: true)
      Text("题目：\(card.question)\n选择：\(side == 1 ? card.optionA : card.optionB)\n消耗：\(card.cost) · 当前预计净赢约 \(reward)")
    }
  }

  @ViewBuilder
  private var currentPredictionsContent: some View {
    if store.loading && store.cards.isEmpty {
      HStack { Spacer(); ProgressView("加载预言中…"); Spacer() }.padding(.vertical, 32)
    } else if store.cards.isEmpty {
      ContentUnavailableView {
        Label("当前直播间暂无进行中的预言", systemImage: "questionmark.circle")
      } description: {
        Text("主播发起预言或竞猜后，可在此实时查看赔率并参与下注。")
      }
      .padding(.vertical, 28)
    } else {
      ForEach(store.cards) { card in
        predictionCardView(card)
      }
    }
  }

  private func predictionCardView(_ card: LivePredictionCard) -> some View {
    TimelineView(.periodic(from: .now, by: 1)) { tick in
      let left = card.remainingSeconds(at: tick.date)
      let canBet = card.status == 1 && card.myAnswer == 0 && left > 0
        && accounts.state.active != String(room.uid)
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .top) {
          Text(card.question).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
          Spacer(minLength: 8)
          Text(card.status == 1 && left > 0 ? String(format: "%02d:%02d", left / 60, left % 60) : card.statusText)
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(card.status == 1 && left > 0 ? Color.cyan : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.white.opacity(0.09), in: Capsule())
        }

        // Visual A vs B ratio bar
        GeometryReader { geo in
          HStack(spacing: 2) {
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.0, green: 0.67, blue: 0.91))
              .frame(width: max(6, geo.size.width * card.ratioA - 1))
            RoundedRectangle(cornerRadius: 4)
              .fill(Color(red: 0.99, green: 0.39, blue: 0.58))
          }
        }
        .frame(height: 8)

        HStack(spacing: 10) {
          optionButton(card: card, side: 1, title: card.optionA, count: card.countA, color: Color(red: 0.0, green: 0.67, blue: 0.91), enabled: canBet)
          optionButton(card: card, side: 2, title: card.optionB, count: card.countB, color: Color(red: 0.99, green: 0.39, blue: 0.58), enabled: canBet)
        }

        HStack {
          Text("投入：\(card.cost)")
          Spacer()
          if card.myAnswer == 1 {
            Text("已押：\(card.optionA)").foregroundStyle(.cyan)
          } else if card.myAnswer == 2 {
            Text("已押：\(card.optionB)").foregroundStyle(.pink)
          }
          if card.status == 3 && (card.correctAnswer == 1 || card.correctAnswer == 2) {
            Text("结果：\(card.correctAnswer == 1 ? card.optionA : card.optionB)").foregroundStyle(.green)
          }
        }
        .font(.caption).foregroundStyle(.white.opacity(0.7))
      }
      .padding(12)
      .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .stroke(.white.opacity(0.1), lineWidth: 0.7)
      )
    }
  }

  private func optionButton(
    card: LivePredictionCard,
    side: Int,
    title: String,
    count: Int,
    color: Color,
    enabled: Bool
  ) -> some View {
    let picked = card.myAnswer == side
    let reward = card.estimatedReward(side: side, joining: card.myAnswer == 0)
    return Button {
      TouchFeedback.light()
      confirmChoice = (card, side)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(side == 1 ? "蓝方" : "红方").font(.caption2.weight(.bold)).foregroundStyle(color)
          Spacer()
          Text("\(count) 人").font(.caption2).foregroundStyle(.white.opacity(0.65)).monospacedDigit()
        }
        Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(2)
        Text("预计赢 +\(reward)").font(.caption2).foregroundStyle(.white.opacity(0.65)).monospacedDigit()
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(color.opacity(picked ? 0.28 : 0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .stroke(picked ? Color.white : color.opacity(0.45), lineWidth: picked ? 1.5 : 0.8)
      )
    }
    .buttonStyle(.plain)
    .disabled(!enabled || store.submitting)
  }

  @ViewBuilder
  private var historyContent: some View {
    if store.loadingHistory {
      HStack { Spacer(); ProgressView("加载历史记录…"); Spacer() }.padding(.vertical, 32)
    } else if let histories = store.histories, !histories.isEmpty {
      ForEach(histories) { item in
        VStack(alignment: .leading, spacing: 5) {
          HStack {
            Text(item.question).font(.subheadline.weight(.medium)).foregroundStyle(.white)
            Spacer()
            if let delta = item.delta {
              Text(delta >= 0 ? "+\(delta)" : "\(delta)")
                .font(.caption.weight(.bold)).monospacedDigit()
                .foregroundStyle(delta >= 0 ? .green : .red)
            }
          }
          HStack(spacing: 12) {
            if !item.anchorName.isEmpty { Text(item.anchorName) }
            Text("我选：\(item.myChoice)")
            Text("结果：\(item.answer)")
          }
          .font(.caption).foregroundStyle(.white.opacity(0.65))
        }
        .padding(10)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      }
    } else {
      ContentUnavailableView("暂无预言历史", systemImage: "clock.arrow.circlepath")
        .padding(.vertical, 28)
    }
  }
}
