import Foundation

// MARK: - 約騎：點名 / 出發 / 加入隊友追蹤（純邏輯，Foundation only，可單元測試）
//
// ── 點名語意（與 Android 版對齊）────────────────────────────────────────────
// - 只有 registered 的報名列可被點名；取消報名（cancelled）不計入已到 / 未到。
// - 團狀態 open / departed 可點名（出發後可補點遲到者）；finished / cancelled / 未知狀態不可點名。
// - 冪等：已點名者再掃 / 再點不覆寫原 checked_in_at / checked_in_by_device_id，回饋「已點名」。
//   PATCH 帶 `checked_in_at=is.null` 條件防止兩台裝置同時點名互相覆寫；伺服器回傳空列 = 已被點名（冪等成功）。
// - 取消點名（團長手動）PATCH 兩欄為 null，帶 `checked_in_at=not.is.null`；回傳空列 = 本來就未點名（冪等成功）。
//
// ── 身分與冒名風險 ─────────────────────────────────────────────────────────
// device_id 為用戶端自報（非驗證身分）。個人點名 QR = `bonkfree://checkin/團碼/device_id`，
// 被翻拍 / 轉傳即可被他人出示；團長應確認本人在現場。邀請 QR（落地頁）也可被轉傳，
// 隊友「掃團 QR 自我點名」只能證明手上有該 QR，不能證明人在集合點。團碼只分享給信任的人。
//
// ── 掃碼權限分流 ───────────────────────────────────────────────────────────
// - 團長模式（leaderCheckin）：掃隊員的個人點名 QR → 為該隊員點名（checked_in_by = 團長）。
// - 隊友模式（selfCheckin）：掃團長出示的邀請 QR（https 落地頁或 bonkfree://ride/CODE）→ 自我點名
//   （checked_in_by = 自己）。未報名者只提示先報名，不自動「報名 + 點名」跳過確認。
// - 非團長掃到他人的個人點名 QR：明確拒絕（不可代他人點名）。

// MARK: - 掃碼模式

enum GroupRideScanMode: Equatable {
    /// 團長掃隊員個人 QR 點名
    case leaderCheckin
    /// 隊友掃團長的邀請 QR 自我點名
    case selfCheckin

    var title: String {
        switch self {
        case .leaderCheckin: return "掃碼點名"
        case .selfCheckin:   return "掃團 QR 點名"
        }
    }

    var instruction: String {
        switch self {
        case .leaderCheckin: return "對準隊員詳情頁上的「個人點名 QR」"
        case .selfCheckin:   return "對準團長出示的約騎邀請 QR"
        }
    }
}

// MARK: - 點名摘要

struct GroupRideCheckinSummary: Equatable {
    var arrived: Int
    var absent: Int
    var total: Int { arrived + absent }

    /// 只計 registered（同一 device_id 只計一次，規則同名單 GroupRideRoster.rows）；取消報名不計
    static func make(signups: [RideSignup]) -> GroupRideCheckinSummary {
        var seen = Set<String>()
        var arrived = 0
        var absent = 0
        for s in signups where s.isRegistered {
            guard seen.insert(s.deviceId.lowercased()).inserted else { continue }
            if s.isCheckedIn { arrived += 1 } else { absent += 1 }
        }
        return GroupRideCheckinSummary(arrived: arrived, absent: absent)
    }

    var text: String { "已到 \(arrived)・未到 \(absent)" }
}

enum GroupRideCheckinFormat {
    /// 點名時間 `HH:mm`（確定性格式，不依賴語系）
    static func timeText(_ date: Date?, timeZone: TimeZone = .current) -> String? {
        guard let date else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.hour, .minute], from: date)
        guard let h = c.hour, let m = c.minute else { return nil }
        return String(format: "%02d:%02d", h, m)
    }
}

// MARK: - 點名權限（policy 層；controller / UI 雙層擋）

extension GroupRidePolicy {
    /// 團狀態是否允許點名（open / departed）
    static func statusAllowsCheckIn(_ status: GroupRideStatus) -> Bool {
        status == .open || status == .departed
    }

    /// 隊友自我點名：團 open / departed、自己為 registered
    static func canSelfCheckIn(status: GroupRideStatus, mySignup: RideSignup?) -> Bool {
        guard statusAllowsCheckIn(status), let s = mySignup else { return false }
        return s.isRegistered
    }

    /// 加入隊友追蹤：團 departed、tracking_team_code 為合法 4 碼、自己為 registered（不論是否已點名）
    static func canJoinTracking(ride: GroupRide, mySignup: RideSignup?) -> Bool {
        guard ride.status == .departed, let code = ride.trackingTeamCode, TeamCode.isValid(code),
              mySignup?.isRegistered == true else { return false }
        return true
    }
}

// MARK: - 掃碼分流決策

enum GroupRideScanOutcome: Equatable {
    /// 團長：為此報名列點名
    case checkIn(RideSignup)
    /// 隊友：自我點名
    case selfCheckIn
    /// 對象已點名（冪等：不覆寫，回饋「已點名」）
    case alreadyCheckedIn(nickname: String)
    /// 團長掃到的人不在本團報名名單（未報名或已取消）
    case notRegistered
    /// 隊友掃到本團 QR 但自己尚未報名：引導先報名
    case needSignUp
    /// 團碼不符（別團的 QR）；可跳該團詳情
    case otherRide(code: String)
    /// 非團長掃到他人的個人點名 QR：不可代他人點名
    case cannotCheckInOthers
    /// 隊友掃到自己的個人點名 QR
    case ownPersonalQR
    /// 團長掃到邀請 QR（不是個人點名 QR）
    case leaderScannedInviteQR
    /// 此團目前不可點名（已結束 / 已取消 / 未知狀態）
    case rideClosed(GroupRideStatus)
    /// 不是約騎 QR / 格式非法
    case invalid

    var banner: GroupRideBanner {
        switch self {
        case .checkIn(let s):
            return .info("正在為「\(GroupRideScanDecision.displayName(s.nickname))」點名…")
        case .selfCheckIn:
            return .info("正在點名…")
        case .alreadyCheckedIn(let name):
            return .info("「\(GroupRideScanDecision.displayName(name))」已點名（不重複寫入）")
        case .notRegistered:
            return .warning("此人不在本團報名名單（未報名或已取消報名），無法點名")
        case .needSignUp:
            return .warning("你還沒報名此團：請先在詳情頁按「報名」，報名後再掃碼點名")
        case .otherRide(let code):
            return .warning("團碼不符：這是約騎 \(code) 的 QR，不是本團")
        case .cannotCheckInOthers:
            return .warning("這是其他隊友的個人點名 QR，只有團長可以為隊員點名，你不能代他人點名")
        case .ownPersonalQR:
            return .info("這是你自己的個人點名 QR：請出示給團長掃描，或掃團長的邀請 QR 自我點名")
        case .leaderScannedInviteQR:
            return .info("這是約騎邀請 QR；請掃隊員詳情頁上的「個人點名 QR」")
        case .rideClosed(let status):
            return .warning("此團\(status.displayName)，無法點名")
        case .invalid:
            return .warning("無法辨識：這不是約騎的 QR Code")
        }
    }
}

enum GroupRideScanDecision {

    static func displayName(_ nickname: String) -> String {
        nickname.isEmpty ? "未命名" : nickname
    }

    /// 掃到的字串 → 解析後分流
    static func decide(payload: String, mode: GroupRideScanMode, ride: GroupRide, isLeader: Bool,
                       myDeviceId: String, signups: [RideSignup]) -> GroupRideScanOutcome {
        guard let link = GroupRideLink.parse(payload) else { return .invalid }
        return decide(link: link, mode: mode, ride: ride, isLeader: isLeader, myDeviceId: myDeviceId, signups: signups)
    }

    /// 分流規則（依序）：團碼不符 → 團狀態不可點名 → 依模式與 QR 種類分流
    static func decide(link: GroupRideLink, mode: GroupRideScanMode, ride: GroupRide, isLeader: Bool,
                       myDeviceId: String, signups: [RideSignup]) -> GroupRideScanOutcome {
        let rideCode = GroupRideLink.linkCode(ride.code) ?? ride.code.uppercased()
        guard link.rideCode == rideCode else { return .otherRide(code: link.rideCode) }
        guard GroupRidePolicy.statusAllowsCheckIn(ride.status) else { return .rideClosed(ride.status) }

        let isMine: (String) -> Bool = { !myDeviceId.isEmpty && $0.lowercased() == myDeviceId.lowercased() }

        switch (mode, link) {
        case (.leaderCheckin, .checkin(_, let deviceId)):
            // 防禦：團長模式只給團長（UI 已擋，這裡再擋一次）
            guard isLeader else { return isMine(deviceId) ? .ownPersonalQR : .cannotCheckInOthers }
            guard let target = registeredSignup(deviceId: deviceId, in: signups) else { return .notRegistered }
            if target.isCheckedIn { return .alreadyCheckedIn(nickname: target.nickname) }
            return .checkIn(target)

        case (.leaderCheckin, .ride):
            return .leaderScannedInviteQR

        case (.selfCheckin, .ride):
            guard let me = registeredSignup(deviceId: myDeviceId, in: signups) else { return .needSignUp }
            if me.isCheckedIn { return .alreadyCheckedIn(nickname: me.nickname) }
            return .selfCheckIn

        case (.selfCheckin, .checkin(_, let deviceId)):
            return isMine(deviceId) ? .ownPersonalQR : .cannotCheckInOthers
        }
    }

    /// 名單中此裝置的 registered 列（device_id 不分大小寫）
    static func registeredSignup(deviceId: String, in signups: [RideSignup]) -> RideSignup? {
        guard !deviceId.isEmpty else { return nil }
        return signups.first { $0.isRegistered && $0.deviceId.lowercased() == deviceId.lowercased() }
    }
}

// MARK: - Deep link 點名（bonkfree://checkin/…）開啟後的處理

enum GroupRideDeepLinkCheckinPlan: Equatable {
    /// 團長、對象在名單且未點名：顯示確認對話框後才寫入（連結可被轉傳，見檔頭冒名風險）
    case confirm(RideSignup)
    /// 其餘情況只顯示提示（不寫入）
    case notice(GroupRideBanner)

    static func decide(scanned: GroupRidePendingCheckin, ride: GroupRide, isLeader: Bool,
                       myDeviceId: String, signups: [RideSignup]) -> GroupRideDeepLinkCheckinPlan {
        let link = GroupRideLink.checkin(code: scanned.code, deviceId: scanned.deviceId)
        let outcome = GroupRideScanDecision.decide(link: link, mode: isLeader ? .leaderCheckin : .selfCheckin,
                                                   ride: ride, isLeader: isLeader,
                                                   myDeviceId: myDeviceId, signups: signups)
        switch outcome {
        case .checkIn(let s):
            return .confirm(s)
        case .ownPersonalQR:
            return .notice(.info("這是你自己的個人點名 QR，需由團長掃描；你也可以用「掃團 QR 點名」掃團長的邀請 QR"))
        default:
            return .notice(outcome.banner)
        }
    }
}

/// Deep link 點名待確認（詳情頁 confirmationDialog）
struct GroupRideCheckinConfirmation: Identifiable, Equatable {
    var rideId: String
    var signup: RideSignup
    var id: String { GroupRideCheckinOverlay.key(rideId: rideId, deviceId: signup.deviceId) }
}

/// 掃碼後掃描畫面顯示的回饋
struct GroupRideScanFeedback: Equatable {
    var banner: GroupRideBanner
    /// 掃到別團 QR：可「前往該團」
    var otherRideCode: String? = nil
    /// 自我點名已完成（掃描畫面可自動關閉）
    var finished: Bool = false
}

extension GroupRideScanMode: Identifiable {
    var id: String {
        switch self {
        case .leaderCheckin: return "leader"
        case .selfCheckin:   return "self"
        }
    }
}

// MARK: - 樂觀更新 × 10 秒輪詢

/// 點名採樂觀更新：按下即更新名單，寫入期間（in-flight）輪詢 / 重讀回應以樂觀值覆蓋同一列，
/// 避免「寫入前發出、寫入後才抵達」的舊名單把打勾蓋回去；寫入成功以伺服器回傳列取代，失敗回復原列。
/// 另外本機寫入時遞增 signupsGeneration，丟棄寫入前已發出的輪詢回應（雙重保險）。
enum GroupRideCheckinOverlay {
    static func key(rideId: String, deviceId: String) -> String { "\(rideId)|\(deviceId.lowercased())" }

    /// 伺服器名單已無該列（例如已取消報名）時不補回樂觀列
    static func apply(_ rows: [RideSignup], inFlight: [String: RideSignup], rideId: String) -> [RideSignup] {
        guard !inFlight.isEmpty else { return rows }
        return rows.map { r in
            guard r.rideId == rideId, let o = inFlight[key(rideId: rideId, deviceId: r.deviceId)] else { return r }
            var m = r
            m.checkedInAt = o.checkedInAt
            m.checkedInByDeviceId = o.checkedInByDeviceId
            return m
        }
    }
}

// MARK: - 連續掃碼防重複

/// 同一內容在 `window` 秒內不重複處理（相機每秒回呼多次）；不同內容立即處理
struct GroupRideScanDebouncer {
    var window: TimeInterval = 3
    private(set) var lastPayload: String? = nil
    private(set) var lastAt: Date? = nil

    init(window: TimeInterval = 3) { self.window = window }

    mutating func shouldAccept(_ payload: String, now: Date) -> Bool {
        if payload == lastPayload, let at = lastAt, now.timeIntervalSince(at) < window, now >= at {
            return false
        }
        lastPayload = payload
        lastAt = now
        return true
    }

    mutating func reset() {
        lastPayload = nil
        lastAt = nil
    }
}

// MARK: - Payloads

/// 點名 / 取消點名（PATCH ride_signups）：只送 checked_in_at / checked_in_by_device_id / updated_at 三欄。
/// 取消點名兩欄送 null（encodeNil），不送 status / nickname，不覆寫其他欄位。
struct RideCheckinPayload: Encodable, Equatable {
    /// nil = 取消點名
    var checkedInAt: Date?
    var checkedInByDeviceId: String?
    var updatedAt: Date

    static func checkIn(by deviceId: String, now: Date) -> RideCheckinPayload {
        RideCheckinPayload(checkedInAt: now, checkedInByDeviceId: deviceId, updatedAt: now)
    }

    static func undo(now: Date) -> RideCheckinPayload {
        RideCheckinPayload(checkedInAt: nil, checkedInByDeviceId: nil, updatedAt: now)
    }

    enum CodingKeys: String, CodingKey {
        case checkedInAt = "checked_in_at"
        case checkedInByDeviceId = "checked_in_by_device_id"
        case updatedAt = "updated_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let checkedInAt, let checkedInByDeviceId {
            try c.encode(TeamDateCoding.format(checkedInAt), forKey: .checkedInAt)
            try c.encode(checkedInByDeviceId, forKey: .checkedInByDeviceId)
        } else {
            try c.encodeNil(forKey: .checkedInAt)
            try c.encodeNil(forKey: .checkedInByDeviceId)
        }
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

/// 更新團狀態（PATCH group_rides）：只送有值的欄位（status / tracking_team_code / departed_at / finished_at），
/// 絕不整列覆寫（gpx_text 等其他欄位不在 body 內）。
/// departed_at / finished_at 為騎完摘要欄位：伺服器未建立時由 client 以 `withoutSummaryFields` 降級重送。
struct GroupRideStatusPatch: Encodable, Equatable {
    var status: GroupRideStatus?
    var trackingTeamCode: String?
    var departedAt: Date? = nil
    var finishedAt: Date? = nil

    static func depart(teamCode: String) -> GroupRideStatusPatch {
        GroupRideStatusPatch(status: .departed, trackingTeamCode: teamCode)
    }

    /// 出發並記錄出發時間
    static func depart(teamCode: String, departedAt: Date) -> GroupRideStatusPatch {
        GroupRideStatusPatch(status: .departed, trackingTeamCode: teamCode, departedAt: departedAt)
    }

    /// 團長結束約騎
    static func finish(at date: Date) -> GroupRideStatusPatch {
        GroupRideStatusPatch(status: .finished, trackingTeamCode: nil, finishedAt: date)
    }

    var hasSummaryFields: Bool { departedAt != nil || finishedAt != nil }

    /// 降級版本：移除摘要欄位（伺服器尚未建立 departed_at / finished_at）
    var withoutSummaryFields: GroupRideStatusPatch {
        GroupRideStatusPatch(status: status, trackingTeamCode: trackingTeamCode)
    }

    enum CodingKeys: String, CodingKey {
        case status
        case trackingTeamCode = "tracking_team_code"
        case departedAt = "departed_at"
        case finishedAt = "finished_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(status?.rawValue, forKey: .status)
        try c.encodeIfPresent(trackingTeamCode, forKey: .trackingTeamCode)
        try c.encodeIfPresent(departedAt.map(TeamDateCoding.format), forKey: .departedAt)
        try c.encodeIfPresent(finishedAt.map(TeamDateCoding.format), forKey: .finishedAt)
    }
}

// MARK: - 出發決策

enum GroupRideDepartPlan: Equatable {
    /// 不可出發（原因文字）
    case notAllowed(String)
    /// 已出發（不重複出發）；帶伺服器上的追蹤車隊碼（可能缺）
    case alreadyDeparted(teamCode: String?)
    /// 建 12 小時追蹤車隊 → PATCH 團狀態
    case createTeamThenPatch
    /// 上次建隊成功但寫回失敗：沿用保存的車隊碼只重試寫回，不重複建隊
    case patchOnly(teamCode: String)

    static func decide(ride: GroupRide, isLeader: Bool, pending: GroupRidePendingDepart?, now: Date) -> GroupRideDepartPlan {
        guard isLeader else { return .notAllowed("只有團長可以按出發") }
        if ride.status == .departed {
            return .alreadyDeparted(teamCode: ride.trackingTeamCode.flatMap { TeamCode.isValid($0) ? $0 : nil })
        }
        guard GroupRidePolicy.canDepart(status: ride.status, isLeader: isLeader) else {
            return .notAllowed("此團\(ride.status.displayName)，無法出發")
        }
        if let p = pending, p.rideId == ride.id, p.isUsable(now: now) {
            return .patchOnly(teamCode: p.teamCode)
        }
        return .createTeamThenPatch
    }
}

/// 出發部分失敗（建隊成功、寫回團狀態失敗）時保存的車隊碼。
/// 存 UserDefaults（App 被關閉後重開仍可只重試寫回）；車隊過期前 30 分鐘起不再沿用（改建新隊）。
struct GroupRidePendingDepart: Codable, Equatable {
    var rideId: String
    var teamCode: String
    var teamExpiresAt: Date

    static let reuseMargin: TimeInterval = 30 * 60

    func isUsable(now: Date) -> Bool {
        TeamCode.isValid(teamCode) && now < teamExpiresAt.addingTimeInterval(-Self.reuseMargin)
    }

    static func defaultsKey(rideId: String) -> String { "group_ride_pending_depart_\(rideId)" }
}

enum GroupRideDepartRules {
    /// 追蹤車隊有效期：出發起 12 小時
    static let trackingLifetime: TimeInterval = 12 * 3600
    static let maxTeamCodeAttempts = 5

    static func teamExpiresAt(now: Date) -> Date { now.addingTimeInterval(trackingLifetime) }

    /// 寫回伺服器前再驗一次（SQL check `^[0-9]{4}$`）
    static func isValidTrackingCode(_ code: String?) -> Bool {
        guard let code else { return false }
        return TeamCode.isValid(code)
    }
}

/// 出發流程狀態（詳情頁顯示）
enum GroupRideDepartState: Equatable {
    case idle
    case inProgress
    /// 建隊成功、寫回失敗：保留車隊碼，按鈕改為「重試出發」（不重複建隊）
    case partialFailure(teamCode: String, message: String)
    case failed(String)
}

// MARK: - 加入隊友追蹤（AppView 接線決策）

enum GroupRideTrackingJoinPlan: Equatable {
    /// 呼叫 TeamTrackingController.joinTeam(code:) 後切隊友追蹤頁
    case join(code: String)
    /// 已在同一車隊：直接切頁
    case alreadyInTeam
    /// 已在其他車隊：不自動離隊，切頁並提示先離開
    case inOtherTeam(current: String)
    /// 隊友追蹤連到非內建伺服器（開發者覆寫 / 設定檔）：該伺服器上不會有約騎建的車隊，不加入
    case serverMismatch
    case invalidCode

    static func decide(targetCode: String, currentTeamCode: String?, trackingServer: URL?,
                       builtInServer: URL?) -> GroupRideTrackingJoinPlan {
        guard TeamCode.isValid(targetCode) else { return .invalidCode }
        // 先核伺服器一致：非內建伺服器上的同號車隊（例如 0420）不是約騎建的那一隊，不可判為「已在車隊」
        guard let builtInServer, let trackingServer,
              trackingServer.absoluteString.lowercased() == builtInServer.absoluteString.lowercased() else {
            return .serverMismatch
        }
        if let current = currentTeamCode {
            return current == targetCode ? .alreadyInTeam : .inOtherTeam(current: current)
        }
        return .join(code: targetCode)
    }
}
