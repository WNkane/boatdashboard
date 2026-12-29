import Foundation

// MARK: - 約騎：騎完團體摘要（純邏輯，Foundation only，可單元測試）
//
// ── 語意（與 Android 版對齊）─────────────────────────────────────────────────
// 成員狀態（只看 registered / cancelled；未知報名狀態不列入）：
// - finished：registered 且 finished_at 非空（未點名也可標記完騎，不自動補點名）
// - checkedInNotFinished：registered、已點名、未完騎
// - noShow：registered、未點名、未完騎
// - cancelled：已取消報名（名單淡化顯示，不計入任何比率）
// 統計：
// - registeredCount = registered 人數；checkedInCount = registered 且已點名（含已完騎者）
// - finishedCount / noShowCount / cancelledCount 依上方狀態
// - attendanceRate = checkedIn / registered；completionRate = finished / checkedIn（分母 0 → nil）
//   completionRate 依公式不夾上限：未點名但完騎者會使比率 > 100%
// 用時：
// - 團體：finished_at − (departed_at ?? start_at)，負值 clamp 0；未結束但已出發 → 以 now 推算（進行中）
// - 個人：personal_duration_s 優先，否則 finished_at − (departed_at ?? start_at) clamp 0；未完騎 → nil
// - 個人距離：personal_distance_m 優先，否則計畫 distance_m（標記為計畫值）；兩者皆無 → nil
// - 用時格式：≥ 1 小時 `H:MM:SS`，< 1 小時 `M:SS`（秒數無條件捨去）
// 名單排序：完騎（finished_at 升冪）→ 已到未完騎 → 未到 → 已取消；同組依顯示暱稱、再依 device_id。
//
// ── 寫入權限 ─────────────────────────────────────────────────────────────
// - 結束約騎：團長、團 open / departed。
// - 標記 / 取消完騎：團 departed / finished、對象為 registered；隊友只能標記自己，團長可標記任何人。
//
// ── 伺服器未套用增量 SQL ────────────────────────────────────────────────────
// 讀取：選填欄位不存在時移除重查（GroupRideSupabaseClient），摘要照常顯示（完騎數為 0）。
// 寫入：出發 / 結束降級為不寫時間欄位；標記完騎無法降級 → 友善錯誤並回復樂觀值。

// MARK: - 成員狀態

enum GroupRideMemberState: Int, Equatable, CaseIterable, Comparable {
    case finished = 0
    case checkedInNotFinished = 1
    case noShow = 2
    case cancelled = 3

    static func < (a: GroupRideMemberState, b: GroupRideMemberState) -> Bool { a.rawValue < b.rawValue }

    /// 未知報名狀態回 nil（不列入摘要）
    static func of(_ s: RideSignup) -> GroupRideMemberState? {
        switch s.status {
        case .cancelled:  return .cancelled
        case .unknown:    return nil
        case .registered:
            if s.isFinished { return .finished }
            return s.isCheckedIn ? .checkedInNotFinished : .noShow
        }
    }

    var title: String {
        switch self {
        case .finished:             return "完騎"
        case .checkedInNotFinished: return "已到未完騎"
        case .noShow:               return "未到"
        case .cancelled:            return "已取消"
        }
    }
}

/// 個人距離（計畫值時 isPlanned = true，畫面 / 分享標註「計畫」）
struct GroupRideMemberDistance: Equatable {
    var meters: Double
    var isPlanned: Bool
}

/// 團體用時（isOngoing = 已出發未結束，以 now 推算）
struct GroupRideGroupDuration: Equatable {
    var seconds: TimeInterval
    var isOngoing: Bool
}

struct GroupRideSummaryMember: Identifiable, Equatable {
    var signup: RideSignup
    var state: GroupRideMemberState
    var isLeader: Bool
    var isMe: Bool
    /// 個人用時（秒）；未完騎為 nil
    var durationSeconds: TimeInterval?
    var distance: GroupRideMemberDistance?
    var id: String { signup.id }
    var displayName: String { GroupRideScanDecision.displayName(signup.nickname) }
}

// MARK: - 摘要

struct GroupRideSummary: Equatable {
    var registeredCount: Int
    var checkedInCount: Int
    var finishedCount: Int
    var noShowCount: Int
    var cancelledCount: Int
    var attendanceRate: Double?
    var completionRate: Double?
    var departedAt: Date?
    var finishedAt: Date?
    var groupDuration: GroupRideGroupDuration?
    /// 已排序（見檔頭排序規則）
    var members: [GroupRideSummaryMember]

    var checkedInNotFinishedCount: Int { members.filter { $0.state == .checkedInNotFinished }.count }

    func group(_ state: GroupRideMemberState) -> [GroupRideSummaryMember] {
        members.filter { $0.state == state }
    }

    static func make(ride: GroupRide, signups: [RideSignup], myDeviceId: String, now: Date) -> GroupRideSummary {
        let leader = ride.leaderDeviceId.lowercased()
        let me = myDeviceId.lowercased()
        let rows = dedupe(signups.filter { $0.rideId == ride.id })
        var members: [GroupRideSummaryMember] = []
        for s in rows {
            guard let state = GroupRideMemberState.of(s) else { continue }
            let key = s.deviceId.lowercased()
            members.append(GroupRideSummaryMember(
                signup: s, state: state,
                isLeader: !leader.isEmpty && key == leader,
                isMe: !me.isEmpty && key == me,
                durationSeconds: state == .finished ? personalDuration(signup: s, ride: ride) : nil,
                distance: state == .finished ? personalDistance(signup: s, ride: ride) : nil))
        }
        members.sort(by: order)

        let registered = members.filter { $0.signup.isRegistered }
        let checkedIn = registered.filter { $0.signup.isCheckedIn }.count
        let finished = registered.filter { $0.state == .finished }.count
        return GroupRideSummary(
            registeredCount: registered.count,
            checkedInCount: checkedIn,
            finishedCount: finished,
            noShowCount: members.filter { $0.state == .noShow }.count,
            cancelledCount: members.filter { $0.state == .cancelled }.count,
            attendanceRate: rate(checkedIn, registered.count),
            completionRate: rate(finished, checkedIn),
            departedAt: ride.departedAt,
            finishedAt: ride.finishedAt,
            groupDuration: groupDuration(ride: ride, now: now),
            members: members)
    }

    /// 分母 0 → nil
    static func rate(_ numerator: Int, _ denominator: Int) -> Double? {
        denominator > 0 ? Double(numerator) / Double(denominator) : nil
    }

    /// 同一 device_id（不分大小寫）只留一列：registered 優先，其餘取第一筆
    static func dedupe(_ rows: [RideSignup]) -> [RideSignup] {
        var order: [String] = []
        var byKey: [String: RideSignup] = [:]
        for r in rows {
            let k = r.deviceId.lowercased()
            if let existing = byKey[k] {
                if !existing.isRegistered && r.isRegistered { byKey[k] = r }
            } else {
                byKey[k] = r
                order.append(k)
            }
        }
        return order.compactMap { byKey[$0] }
    }

    /// 狀態組 → （完騎組）finished_at 升冪 → 顯示暱稱 → device_id
    static func order(_ a: GroupRideSummaryMember, _ b: GroupRideSummaryMember) -> Bool {
        if a.state != b.state { return a.state < b.state }
        if a.state == .finished {
            switch (a.signup.finishedAt, b.signup.finishedAt) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil):                 return true
            case (nil, _?):                 return false
            default:                        break
            }
        }
        if a.displayName != b.displayName { return a.displayName < b.displayName }
        return a.signup.deviceId.lowercased() < b.signup.deviceId.lowercased()
    }

    // MARK: 用時 / 距離

    /// 用時起點：出發時間，沒有則用計畫開始時間
    static func baseTime(ride: GroupRide) -> Date? { ride.departedAt ?? ride.startAt }

    static func groupDuration(ride: GroupRide, now: Date) -> GroupRideGroupDuration? {
        guard let base = baseTime(ride: ride) else { return nil }
        if let end = ride.finishedAt {
            return GroupRideGroupDuration(seconds: max(0, end.timeIntervalSince(base)), isOngoing: false)
        }
        if ride.status == .departed {
            return GroupRideGroupDuration(seconds: max(0, now.timeIntervalSince(base)), isOngoing: true)
        }
        return nil
    }

    static func personalDuration(signup: RideSignup, ride: GroupRide) -> TimeInterval? {
        guard let finished = signup.finishedAt else { return nil }
        if let p = signup.personalDurationS, p.isFinite, p >= 0 { return p }
        guard let base = baseTime(ride: ride) else { return nil }
        return max(0, finished.timeIntervalSince(base))
    }

    static func personalDistance(signup: RideSignup, ride: GroupRide) -> GroupRideMemberDistance? {
        if let p = signup.personalDistanceM, p.isFinite, p > 0 {
            return GroupRideMemberDistance(meters: p, isPlanned: false)
        }
        if let d = ride.distanceMeters, d.isFinite, d > 0 {
            return GroupRideMemberDistance(meters: d, isPlanned: true)
        }
        return nil
    }
}

// MARK: - 格式（確定性輸出，不依賴語系）

enum GroupRideSummaryFormat {
    /// ≥ 1 小時 `H:MM:SS`，< 1 小時 `M:SS`；負值 / 非有限值視為 0；秒數無條件捨去
    static func durationText(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? min(max(0, seconds), 999_999_999) : 0
        let total = Int(clamped.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// 比率 → `75%`（四捨五入到整數；nil → `—`）
    static func rateText(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return "—" }
        return "\(Int((rate * 100).rounded()))%"
    }

    /// `42.0 km`；計畫值加註 `（計畫）`
    static func distanceText(_ d: GroupRideMemberDistance) -> String {
        String(format: "%.1f km", d.meters / 1000) + (d.isPlanned ? "（計畫）" : "")
    }

    /// 日期 `12月27日（週日）`；跨年 `2027年1月2日（週六）`
    static func dateText(_ date: Date, timeZone: TimeZone, now: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .weekday], from: date)
        guard let year = c.year, let month = c.month, let day = c.day, let weekday = c.weekday else { return "" }
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let wd = names[((weekday - 1) % 7 + 7) % 7]
        let yearPrefix = year == cal.component(.year, from: now) ? "" : "\(year)年"
        return "\(yearPrefix)\(month)月\(day)日（週\(wd)）"
    }

    /// 完騎者的「用時・距離」（皆無回 nil）
    static func memberDetail(_ m: GroupRideSummaryMember) -> String? {
        var parts: [String] = []
        if let d = m.durationSeconds { parts.append(durationText(d)) }
        if let dist = m.distance { parts.append(distanceText(dist)) }
        return parts.isEmpty ? nil : parts.joined(separator: "・")
    }
}

// MARK: - 分享文字（純函式）

enum GroupRideSummaryShareText {

    static func subject(for ride: GroupRide) -> String {
        "約騎摘要：\(GroupRideShareText.title(ride))"
    }

    /// 欄位缺漏時整行省略（不出現空行、「nil」或多餘分隔符）
    static func make(ride: GroupRide, summary: GroupRideSummary, timeZone: TimeZone = .current,
                     now: Date = Date()) -> String {
        var lines: [String] = []
        lines.append("【約騎摘要】\(GroupRideShareText.title(ride))")
        if let date = ride.startAt ?? ride.departedAt {
            lines.append("日期：\(GroupRideSummaryFormat.dateText(date, timeZone: timeZone, now: now))")
        }
        if let route = GroupRideShareText.routeText(distanceMeters: ride.distanceMeters, ascentMeters: ride.ascentMeters) {
            lines.append("計畫路線：\(route)")
        }
        if let t = GroupRideCheckinFormat.timeText(summary.departedAt, timeZone: timeZone) {
            lines.append("出發：\(t)")
        }
        if let t = GroupRideCheckinFormat.timeText(summary.finishedAt, timeZone: timeZone) {
            lines.append("結束：\(t)")
        }
        if let g = summary.groupDuration {
            lines.append("團體用時：\(GroupRideSummaryFormat.durationText(g.seconds))" + (g.isOngoing ? "（進行中）" : ""))
        }
        lines.append("人數：報名 \(summary.registeredCount)・到場 \(summary.checkedInCount)・完騎 \(summary.finishedCount)")

        let finished = summary.group(.finished)
        if !finished.isEmpty {
            lines.append("完騎（\(finished.count)）：")
            for m in finished {
                let name = GroupRideShareText.singleLine(m.displayName) ?? GroupRideScanDecision.displayName("")
                if let detail = GroupRideSummaryFormat.memberDetail(m) {
                    lines.append("・\(name) \(detail)")
                } else {
                    lines.append("・\(name)")
                }
            }
        }
        if let names = nameList(summary.group(.checkedInNotFinished)) {
            lines.append("已到未完騎：\(names)")
        }
        if let names = nameList(summary.group(.noShow)) {
            lines.append("未到：\(names)")
        }
        return lines.joined(separator: "\n")
    }

    private static func nameList(_ members: [GroupRideSummaryMember]) -> String? {
        guard !members.isEmpty else { return nil }
        return members.map { GroupRideShareText.singleLine($0.displayName) ?? GroupRideScanDecision.displayName("") }
            .joined(separator: "、")
    }
}

// MARK: - 權限

extension GroupRidePolicy {
    /// 結束約騎：團長、團 open / departed
    static func canFinishRide(status: GroupRideStatus, isLeader: Bool) -> Bool {
        isLeader && (status == .open || status == .departed)
    }

    /// 團狀態是否允許標記完騎（departed / finished）
    static func statusAllowsFinishMark(_ status: GroupRideStatus) -> Bool {
        status == .departed || status == .finished
    }

    /// 標記 / 取消完騎：團 departed / finished、對象為 registered；隊友只能操作自己，團長可操作任何人
    static func canMarkFinished(status: GroupRideStatus, target: RideSignup?, actorDeviceId: String,
                                isLeader: Bool) -> Bool {
        guard statusAllowsFinishMark(status), let t = target, t.isRegistered else { return false }
        if isLeader { return true }
        return !actorDeviceId.isEmpty && t.deviceId.lowercased() == actorDeviceId.lowercased()
    }
}

// MARK: - 標記完騎表單（個人距離 km / 用時分鐘，皆選填）

struct GroupRideFinishValues: Equatable {
    var distanceMeters: Double?
    var durationSeconds: Double?
}

enum GroupRideFinishInputIssue: Error, Equatable {
    case invalidDistance
    case invalidDuration

    var message: String {
        switch self {
        case .invalidDistance:
            return "個人距離請輸入 0–\(Int(GroupRideFinishInput.maxDistanceKm)) 之間的公里數，或留白"
        case .invalidDuration:
            return "個人用時請輸入 0–\(Int(GroupRideFinishInput.maxDurationMinutes)) 之間的分鐘數，或留白"
        }
    }
}

enum GroupRideFinishInput {
    static let maxDistanceKm: Double = GroupRideValidation.maxDistanceMeters / 1000
    /// 個人用時上限 48 小時
    static let maxDurationMinutes: Double = 48 * 60

    /// 預填距離：計畫距離（km，一位小數）；無則空字串
    static func defaultDistanceText(ride: GroupRide) -> String {
        guard let d = ride.distanceMeters, d.isFinite, d > 0 else { return "" }
        return String(format: "%.1f", d / 1000)
    }

    /// 預填用時（分鐘，四捨五入）：(結束時間 ?? now) − (出發 ?? 開始)；無法推算或 < 1 分鐘為空字串
    static func defaultDurationText(ride: GroupRide, now: Date) -> String {
        guard let base = GroupRideSummary.baseTime(ride: ride) else { return "" }
        var end = now
        if let f = ride.finishedAt, f < now { end = f }
        let minutes = (end.timeIntervalSince(base) / 60).rounded()
        guard minutes.isFinite, minutes >= 1, minutes <= maxDurationMinutes else { return "" }
        return String(Int(minutes))
    }

    /// 數字解析：去空白、全形 / 半形逗號視為小數點；空字串 → nil（成功）
    static func number(_ raw: String) -> Double?? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "，", with: ".")
            .replacingOccurrences(of: ",", with: ".")
        if t.isEmpty { return .some(nil) }
        guard let v = Double(t), v.isFinite else { return nil }
        return .some(v)
    }

    static func parse(distanceText: String, durationText: String) -> Result<GroupRideFinishValues, GroupRideFinishInputIssue> {
        guard let km = number(distanceText) else { return .failure(.invalidDistance) }
        if let km, !(km > 0 && km <= maxDistanceKm) { return .failure(.invalidDistance) }
        guard let minutes = number(durationText) else { return .failure(.invalidDuration) }
        if let minutes, !(minutes > 0 && minutes <= maxDurationMinutes) { return .failure(.invalidDuration) }
        return .success(GroupRideFinishValues(distanceMeters: km.map { $0 * 1000 },
                                              durationSeconds: minutes.map { $0 * 60 }))
    }
}

// MARK: - Payload

/// 標記 / 取消完騎（PATCH ride_signups）：只送四個摘要欄位 + updated_at。
/// 取消標記四欄皆送 null；個人距離 / 用時空值送 null（不省略，確保覆寫舊值）。
/// 數值以整數（公尺 / 秒）送出，相容 integer 與 numeric 欄位。
struct RideFinishPayload: Encodable, Equatable {
    var finishedAt: Date?
    var finishedByDeviceId: String?
    var personalDistanceM: Double?
    var personalDurationS: Double?
    var updatedAt: Date

    static func mark(by deviceId: String, now: Date, values: GroupRideFinishValues) -> RideFinishPayload {
        RideFinishPayload(finishedAt: now, finishedByDeviceId: deviceId,
                          personalDistanceM: values.distanceMeters, personalDurationS: values.durationSeconds,
                          updatedAt: now)
    }

    static func undo(now: Date) -> RideFinishPayload {
        RideFinishPayload(finishedAt: nil, finishedByDeviceId: nil, personalDistanceM: nil,
                          personalDurationS: nil, updatedAt: now)
    }

    var isMark: Bool { finishedAt != nil }

    enum CodingKeys: String, CodingKey {
        case finishedAt = "finished_at"
        case finishedByDeviceId = "finished_by_device_id"
        case personalDistanceM = "personal_distance_m"
        case personalDurationS = "personal_duration_s"
        case updatedAt = "updated_at"
    }

    static func wholeNumber(_ d: Double?) -> Int? {
        guard let d, d.isFinite, d >= 0, d < 1e12 else { return nil }
        return Int(d.rounded())
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let finishedAt, let finishedByDeviceId {
            try c.encode(TeamDateCoding.format(finishedAt), forKey: .finishedAt)
            try c.encode(finishedByDeviceId, forKey: .finishedByDeviceId)
            if let d = Self.wholeNumber(personalDistanceM) { try c.encode(d, forKey: .personalDistanceM) }
            else { try c.encodeNil(forKey: .personalDistanceM) }
            if let s = Self.wholeNumber(personalDurationS) { try c.encode(s, forKey: .personalDurationS) }
            else { try c.encodeNil(forKey: .personalDurationS) }
        } else {
            try c.encodeNil(forKey: .finishedAt)
            try c.encodeNil(forKey: .finishedByDeviceId)
            try c.encodeNil(forKey: .personalDistanceM)
            try c.encodeNil(forKey: .personalDurationS)
        }
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

// MARK: - 摘要欄位未啟用

/// 伺服器 ride_signups 尚無摘要欄位：標記完騎無法降級，回報友善錯誤
struct GroupRideSummaryFieldsUnavailableError: Error, Equatable {}

enum GroupRideSummaryMessages {
    static let fieldsUnavailable = "摘要欄位尚未啟用，請團長執行增量 SQL 後再試"
    static let fieldsUnavailableBanner = "伺服器尚未啟用騎完摘要欄位：名單與人數照常顯示，但無法標記完騎、出發 / 結束時間不會記錄。請團長在 Supabase 執行增量 SQL。"
}

// MARK: - 樂觀更新 × 輪詢

/// 完騎標記寫入期間，輪詢回應以樂觀值覆蓋同一列（規則同 GroupRideCheckinOverlay）
enum GroupRideFinishOverlay {
    static func apply(_ rows: [RideSignup], inFlight: [String: RideSignup], rideId: String) -> [RideSignup] {
        guard !inFlight.isEmpty else { return rows }
        return rows.map { r in
            guard r.rideId == rideId,
                  let o = inFlight[GroupRideCheckinOverlay.key(rideId: rideId, deviceId: r.deviceId)] else { return r }
            var m = r
            m.finishedAt = o.finishedAt
            m.finishedByDeviceId = o.finishedByDeviceId
            m.personalDistanceM = o.personalDistanceM
            m.personalDurationS = o.personalDurationS
            return m
        }
    }

    /// 樂觀列：套用 payload 的四個欄位
    static func optimistic(_ target: RideSignup, payload: RideFinishPayload) -> RideSignup {
        var m = target
        m.finishedAt = payload.finishedAt
        m.finishedByDeviceId = payload.finishedByDeviceId
        m.personalDistanceM = payload.isMark ? payload.personalDistanceM : nil
        m.personalDurationS = payload.isMark ? payload.personalDurationS : nil
        return m
    }
}
