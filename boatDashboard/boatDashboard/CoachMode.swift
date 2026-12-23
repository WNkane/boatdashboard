import Foundation

// MARK: - 教練模式：純邏輯 + 模型（Foundation only，可單元測試）
//
// ── 身分模型 ──────────────────────────────────────────────────────────────
// - 與車隊追蹤共用同一個 Supabase 專案、同一組裝置身分（UserDefaults `team_device_id` / `team_nickname`），
//   以「4 位數代碼 + 暱稱」加入，不需要註冊或登入。
// - 教練 ＝ 建立該隊的裝置：`teams.coach_device_id == 本機 deviceId`。教練隊 purpose = "coach"，
//   有效期 90 天（騎乘隊維持資料庫預設 12 小時）。
// - 冒用風險（已知、未解）：device_id 由用戶端自報，publishable key 是公開金鑰；
//   知道代碼的人可以直接呼叫 API 偽造教練或學員的寫入（派課、回報完成率、覆寫燈號），
//   RLS 在無登入模式下無法驗證「寫入者是誰」。僅適合熟人小團體。
//   強化方向（未來）：Supabase anonymous auth，以 auth.uid() 取代自報 device_id 並在 RLS 驗證。
//
// ── JSON 欄位處理 ─────────────────────────────────────────────────────────
// plan_json / summary_json（jsonb）不用通用 JSONValue，而是直接以既有 Codable 型別
// （WorkoutPlan / WorkoutExecutionSummary）巢狀編解碼：PostgREST 回傳 jsonb 為巢狀 JSON 物件，
// 直接 decode 成型別最省程式碼、編譯風險最低；形狀不符時以 `try?` 解為 nil，不讓整批列解碼失敗。

// MARK: - Team purpose / policy

enum TeamPurpose {
    static let ride = "ride"
    static let coach = "coach"
}

enum CoachTeamPolicy {
    /// 教練隊有效期 90 天
    static let coachTeamLifetime: TimeInterval = 90 * 24 * 3600

    static func expiresAt(from now: Date) -> Date {
        now.addingTimeInterval(coachTeamLifetime)
    }

    /// 本機是否為該隊教練（device_id 比對不分大小寫；自報身分，見檔頭風險說明）
    static func isCoach(team: TeamRecord?, deviceId: String) -> Bool {
        guard let coach = team?.coachDeviceId, !coach.isEmpty else { return false }
        return coach.lowercased() == deviceId.lowercased()
    }
}

// MARK: - Completion rate

enum CompletionRate {
    /// 提前結束的段落最多給 90%（避免「差一點」與「完成」同分）
    static let endedEarlyCap = 0.9

    /// 單段得分：completed = 1；endedEarly = 實際 / 目標（上限 0.9）；skipped = 0。
    /// 目標取 targetSeconds（時間觸發）或 targetMeters（距離觸發），兩者皆無或 ≤ 0 時提前結束得 0。
    static func segmentCredit(_ r: WorkoutSegmentRecord) -> Double {
        switch r.result {
        case .completed:
            return 1
        case .skipped:
            return 0
        case .endedEarly:
            var ratio = 0.0
            if let t = r.targetSeconds, t > 0 {
                ratio = r.actualSeconds / Double(t)
            } else if let m = r.targetMeters, m.isFinite, m > 0 {
                ratio = r.actualMeters / m
            }
            guard ratio.isFinite else { return 0 }
            return min(endedEarlyCap, max(0, ratio))
        }
    }

    /// 完成率 = Σ 段得分 / totalSegments，clamp 0...1。
    /// - 未執行（沒有紀錄）的段落得 0；totalSegments ≤ 0 回傳 0。
    /// - 同一 index 重複出現時以最後一筆為準；index 超出 0..<total 的紀錄忽略。
    static func calculate(summary: WorkoutExecutionSummary) -> Double {
        let total = summary.totalSegments
        guard total > 0 else { return 0 }
        var byIndex: [Int: WorkoutSegmentRecord] = [:]
        for r in summary.segments where r.index >= 0 && r.index < total {
            byIndex[r.index] = r
        }
        let sum = byIndex.values.reduce(0.0) { $0 + segmentCredit($1) }
        let rate = sum / Double(total)
        guard rate.isFinite else { return 0 }
        return min(1, max(0, rate))
    }
}

// MARK: - Light

enum CoachLight: String, Codable, CaseIterable, Identifiable {
    case green, yellow, red, pending

    var id: String { rawValue }

    static let defaultGreen = 0.9
    static let defaultYellow = 0.6

    var label: String {
        switch self {
        case .green:   return "綠燈"
        case .yellow:  return "黃燈"
        case .red:     return "紅燈"
        case .pending: return "待完成"
        }
    }

    /// 可由教練覆寫的燈號（pending 不可覆寫）
    static let overridable: [CoachLight] = [.green, .yellow, .red]

    /// 由伺服器字串解析覆寫值；只接受 green / yellow / red
    static func overrideValue(_ raw: String?) -> CoachLight? {
        guard let raw, let l = CoachLight(rawValue: raw.lowercased()), l != .pending else { return nil }
        return l
    }

    /// 門檻校正：非有限值 → 預設；clamp 0...1；黃燈門檻不得高於綠燈（高於時壓到與綠燈相同）
    static func normalizedThresholds(green: Double, yellow: Double) -> (green: Double, yellow: Double) {
        let g = min(1, max(0, green.isFinite ? green : defaultGreen))
        var y = min(1, max(0, yellow.isFinite ? yellow : defaultYellow))
        if y > g { y = g }
        return (g, y)
    }

    /// 燈號判定（依序）：
    /// 1. 教練覆寫（green / yellow / red）優先。
    /// 2. 無完成紀錄（rate == nil）：未到期 pending、已到期（now ≥ dueAt）red。
    /// 3. rate ≥ 綠門檻 green；≥ 黃門檻 yellow；否則 red（門檻先經 normalizedThresholds 校正）。
    static func judge(rate: Double?, green: Double, yellow: Double,
                      dueAt: Date, now: Date, override: CoachLight?) -> CoachLight {
        if let override, override != .pending { return override }
        guard let rate else {
            return isOverdue(dueAt: dueAt, now: now) ? .red : .pending
        }
        let t = normalizedThresholds(green: green, yellow: yellow)
        let r = rate.isFinite ? min(1, max(0, rate)) : 0
        if r >= t.green { return .green }
        if r >= t.yellow { return .yellow }
        return .red
    }

    static func isOverdue(dueAt: Date, now: Date) -> Bool {
        now >= dueAt
    }
}

// MARK: - Models（對齊 Supabase 欄位，snake_case）

/// public.assignments
struct CoachAssignment: Codable, Equatable, Identifiable {
    var id: String
    var teamId: String
    var coachDeviceId: String
    /// nil = 全隊
    var targetDeviceId: String?
    var title: String
    /// plan_json（jsonb）→ WorkoutPlan；形狀不符時為 nil
    var plan: WorkoutPlan?
    var sportMode: String?
    /// 伺服器缺值時為 distantFuture（永遠未到期），避免整批解碼失敗
    var dueAt: Date
    var greenThreshold: Double
    var yellowThreshold: Double
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case teamId = "team_id"
        case coachDeviceId = "coach_device_id"
        case targetDeviceId = "target_device_id"
        case title
        case plan = "plan_json"
        case sportMode = "sport_mode"
        case dueAt = "due_at"
        case greenThreshold = "green_threshold"
        case yellowThreshold = "yellow_threshold"
        case createdAt = "created_at"
    }

    init(id: String, teamId: String, coachDeviceId: String, targetDeviceId: String? = nil,
         title: String, plan: WorkoutPlan? = nil, sportMode: String? = nil, dueAt: Date,
         greenThreshold: Double = CoachLight.defaultGreen,
         yellowThreshold: Double = CoachLight.defaultYellow, createdAt: Date? = nil) {
        self.id = id; self.teamId = teamId; self.coachDeviceId = coachDeviceId
        self.targetDeviceId = targetDeviceId; self.title = title; self.plan = plan
        self.sportMode = sportMode; self.dueAt = dueAt
        self.greenThreshold = greenThreshold; self.yellowThreshold = yellowThreshold
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        teamId = try c.decode(String.self, forKey: .teamId)
        coachDeviceId = (try? c.decodeIfPresent(String.self, forKey: .coachDeviceId)) ?? ""
        targetDeviceId = try? c.decodeIfPresent(String.self, forKey: .targetDeviceId)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        plan = try? c.decodeIfPresent(WorkoutPlan.self, forKey: .plan)
        sportMode = try? c.decodeIfPresent(String.self, forKey: .sportMode)
        dueAt = c.decodeDateIfPresent(forKey: .dueAt) ?? .distantFuture
        greenThreshold = (try? c.decodeLenientDoubleIfPresent(forKey: .greenThreshold)) ?? CoachLight.defaultGreen
        yellowThreshold = (try? c.decodeLenientDoubleIfPresent(forKey: .yellowThreshold)) ?? CoachLight.defaultYellow
        createdAt = c.decodeDateIfPresent(forKey: .createdAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(coachDeviceId, forKey: .coachDeviceId)
        try c.encode(targetDeviceId, forKey: .targetDeviceId)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(plan, forKey: .plan)
        try c.encodeIfPresent(sportMode, forKey: .sportMode)
        try c.encode(TeamDateCoding.format(dueAt), forKey: .dueAt)
        try c.encode(greenThreshold, forKey: .greenThreshold)
        try c.encode(yellowThreshold, forKey: .yellowThreshold)
        try c.encodeIfPresent(createdAt.map(TeamDateCoding.format), forKey: .createdAt)
    }

    /// 是否派給某裝置（全隊或指定該裝置）
    func isAssigned(to deviceId: String) -> Bool {
        guard let target = targetDeviceId, !target.isEmpty else { return true }
        return target.lowercased() == deviceId.lowercased()
    }
}

/// public.assignment_completions（unique(assignment_id, device_id)）
struct AssignmentCompletion: Codable, Equatable, Identifiable {
    var completionId: String?
    var assignmentId: String
    var teamId: String
    var deviceId: String
    var nickname: String?
    /// nil = 尚未回報（例如只有教練覆寫的列）
    var completionRate: Double?
    var completedSegments: Int?
    var totalSegments: Int?
    /// summary_json（jsonb）→ WorkoutExecutionSummary；形狀不符時為 nil
    var summary: WorkoutExecutionSummary?
    var statusOverride: CoachLight?
    var overrideReason: String?
    var overrideBy: String?
    var completedAt: Date?
    var updatedAt: Date?

    var id: String { completionId ?? "\(assignmentId)|\(deviceId)" }

    enum CodingKeys: String, CodingKey {
        case completionId = "id"
        case assignmentId = "assignment_id"
        case teamId = "team_id"
        case deviceId = "device_id"
        case nickname
        case completionRate = "completion_rate"
        case completedSegments = "completed_segments"
        case totalSegments = "total_segments"
        case summary = "summary_json"
        case statusOverride = "status_override"
        case overrideReason = "override_reason"
        case overrideBy = "override_by"
        case completedAt = "completed_at"
        case updatedAt = "updated_at"
    }

    init(completionId: String? = nil, assignmentId: String, teamId: String, deviceId: String,
         nickname: String? = nil, completionRate: Double? = nil, completedSegments: Int? = nil,
         totalSegments: Int? = nil, summary: WorkoutExecutionSummary? = nil,
         statusOverride: CoachLight? = nil, overrideReason: String? = nil, overrideBy: String? = nil,
         completedAt: Date? = nil, updatedAt: Date? = nil) {
        self.completionId = completionId; self.assignmentId = assignmentId; self.teamId = teamId
        self.deviceId = deviceId; self.nickname = nickname; self.completionRate = completionRate
        self.completedSegments = completedSegments; self.totalSegments = totalSegments
        self.summary = summary; self.statusOverride = statusOverride
        self.overrideReason = overrideReason; self.overrideBy = overrideBy
        self.completedAt = completedAt; self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        completionId = try? c.decodeIfPresent(String.self, forKey: .completionId)
        assignmentId = try c.decode(String.self, forKey: .assignmentId)
        teamId = try c.decode(String.self, forKey: .teamId)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        nickname = try? c.decodeIfPresent(String.self, forKey: .nickname)
        completionRate = try? c.decodeLenientDoubleIfPresent(forKey: .completionRate)
        completedSegments = try? c.decodeIfPresent(Int.self, forKey: .completedSegments)
        totalSegments = try? c.decodeIfPresent(Int.self, forKey: .totalSegments)
        summary = try? c.decodeIfPresent(WorkoutExecutionSummary.self, forKey: .summary)
        statusOverride = CoachLight.overrideValue(try? c.decodeIfPresent(String.self, forKey: .statusOverride))
        overrideReason = try? c.decodeIfPresent(String.self, forKey: .overrideReason)
        overrideBy = try? c.decodeIfPresent(String.self, forKey: .overrideBy)
        completedAt = c.decodeDateIfPresent(forKey: .completedAt)
        updatedAt = c.decodeDateIfPresent(forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(completionId, forKey: .completionId)
        try c.encode(assignmentId, forKey: .assignmentId)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encodeIfPresent(nickname, forKey: .nickname)
        try c.encodeIfPresent(completionRate.flatMap { $0.isFinite ? $0 : nil }, forKey: .completionRate)
        try c.encodeIfPresent(completedSegments, forKey: .completedSegments)
        try c.encodeIfPresent(totalSegments, forKey: .totalSegments)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(statusOverride?.rawValue, forKey: .statusOverride)
        try c.encodeIfPresent(overrideReason, forKey: .overrideReason)
        try c.encodeIfPresent(overrideBy, forKey: .overrideBy)
        try c.encodeIfPresent(completedAt.map(TeamDateCoding.format), forKey: .completedAt)
        try c.encodeIfPresent(updatedAt.map(TeamDateCoding.format), forKey: .updatedAt)
    }

    /// 此列的燈號（門檻 / 期限取自派課）
    func light(for assignment: CoachAssignment, now: Date) -> CoachLight {
        CoachLight.judge(rate: completionRate, green: assignment.greenThreshold,
                         yellow: assignment.yellowThreshold, dueAt: assignment.dueAt,
                         now: now, override: statusOverride)
    }
}

// MARK: - Payloads（POST body；不含伺服器產生欄位）

/// 新增派課（POST assignments）
struct NewAssignmentPayload: Encodable, Equatable {
    var teamId: String
    var coachDeviceId: String
    var targetDeviceId: String?
    var title: String
    var plan: WorkoutPlan
    var sportMode: String?
    var dueAt: Date
    var greenThreshold: Double
    var yellowThreshold: Double

    enum CodingKeys: String, CodingKey {
        case teamId = "team_id"
        case coachDeviceId = "coach_device_id"
        case targetDeviceId = "target_device_id"
        case title
        case plan = "plan_json"
        case sportMode = "sport_mode"
        case dueAt = "due_at"
        case greenThreshold = "green_threshold"
        case yellowThreshold = "yellow_threshold"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(coachDeviceId, forKey: .coachDeviceId)
        try c.encode(targetDeviceId, forKey: .targetDeviceId)   // nil → null（全隊）
        try c.encode(title, forKey: .title)
        try c.encode(plan, forKey: .plan)
        try c.encodeIfPresent(sportMode, forKey: .sportMode)
        try c.encode(TeamDateCoding.format(dueAt), forKey: .dueAt)
        try c.encode(greenThreshold, forKey: .greenThreshold)
        try c.encode(yellowThreshold, forKey: .yellowThreshold)
    }
}

/// 學員回報完成（upsert on_conflict assignment_id,device_id）。
/// 刻意不含 status_override / override_reason / override_by：PostgREST merge-duplicates 只更新
/// payload 內出現的欄位，學員重傳不會抹掉教練覆寫。
struct CompletionUploadPayload: Encodable, Equatable {
    var assignmentId: String
    var teamId: String
    var deviceId: String
    var nickname: String
    var completionRate: Double
    var completedSegments: Int
    var totalSegments: Int
    var summary: WorkoutExecutionSummary
    var completedAt: Date
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case assignmentId = "assignment_id"
        case teamId = "team_id"
        case deviceId = "device_id"
        case nickname
        case completionRate = "completion_rate"
        case completedSegments = "completed_segments"
        case totalSegments = "total_segments"
        case summary = "summary_json"
        case completedAt = "completed_at"
        case updatedAt = "updated_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(assignmentId, forKey: .assignmentId)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(nickname, forKey: .nickname)
        try c.encode(completionRate.isFinite ? min(1, max(0, completionRate)) : 0, forKey: .completionRate)
        try c.encode(completedSegments, forKey: .completedSegments)
        try c.encode(totalSegments, forKey: .totalSegments)
        try c.encode(summary, forKey: .summary)
        try c.encode(TeamDateCoding.format(completedAt), forKey: .completedAt)
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

/// 教練覆寫燈號（upsert on_conflict assignment_id,device_id）。
///
/// 做法選擇：「欄位限定的 upsert」而非 PATCH 或整列回寫——
/// payload 只含識別欄位與覆寫欄位，PostgREST merge-duplicates 只更新這些欄位：
/// - 學員已回報：保留既有 completion_rate / summary 等欄位，只改覆寫。
/// - 學員未回報：插入一列 completion_rate = null 的覆寫列（未完成者也能被標燈號）。
/// 一條路徑涵蓋兩種情況，且不需先讀後寫（無競態覆寫學員資料的問題）。
/// light == nil 表示清除覆寫（送 null）。
struct CompletionOverridePayload: Encodable, Equatable {
    var assignmentId: String
    var teamId: String
    var deviceId: String
    /// nil 時不送（不覆寫學員自己的暱稱）
    var nickname: String?
    var light: CoachLight?
    var reason: String?
    var overrideBy: String
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case assignmentId = "assignment_id"
        case teamId = "team_id"
        case deviceId = "device_id"
        case nickname
        case statusOverride = "status_override"
        case overrideReason = "override_reason"
        case overrideBy = "override_by"
        case updatedAt = "updated_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(assignmentId, forKey: .assignmentId)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encodeIfPresent(nickname, forKey: .nickname)
        let value: String? = (light == nil || light == .pending) ? nil : light?.rawValue
        let reasonValue: String? = value == nil ? nil : reason
        try c.encode(value, forKey: .statusOverride)              // nil → null（清除覆寫）
        try c.encode(reasonValue, forKey: .overrideReason)
        try c.encode(overrideBy, forKey: .overrideBy)
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

enum CoachPayloads {
    static let maxTitleLength = 40
    static let maxReasonLength = 200

    /// 組派課 payload（純函式）：標題空白時用課表名稱、截斷 40 字；門檻校正；
    /// targetDeviceId 空字串視為全隊；sport_mode 取課表的 sportModeRaw（未標記為 nil）。
    static func makeAssignment(teamId: String, coachDeviceId: String, plan: WorkoutPlan,
                               title: String? = nil, dueAt: Date, targetDeviceId: String?,
                               green: Double, yellow: Double) -> NewAssignmentPayload {
        let t = CoachLight.normalizedThresholds(green: green, yellow: yellow)
        let rawTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = String((rawTitle.isEmpty ? plan.name : rawTitle).prefix(maxTitleLength))
        let target = targetDeviceId.flatMap { $0.isEmpty ? nil : $0 }
        return NewAssignmentPayload(teamId: teamId, coachDeviceId: coachDeviceId, targetDeviceId: target,
                                    title: finalTitle, plan: plan, sportMode: plan.sportModeRaw ?? plan.sportMode.rawValue,
                                    dueAt: dueAt, greenThreshold: t.green, yellowThreshold: t.yellow)
    }

    static func makeCompletion(assignment: CoachAssignment, deviceId: String, nickname: String,
                               summary: WorkoutExecutionSummary, now: Date) -> CompletionUploadPayload {
        CompletionUploadPayload(assignmentId: assignment.id, teamId: assignment.teamId, deviceId: deviceId,
                                nickname: nickname,
                                completionRate: CompletionRate.calculate(summary: summary),
                                completedSegments: max(0, summary.completedSegments),
                                totalSegments: max(0, summary.totalSegments),
                                summary: summary, completedAt: now, updatedAt: now)
    }

    static func makeOverride(assignment: CoachAssignment, deviceId: String, nickname: String?,
                             light: CoachLight?, reason: String, coachDeviceId: String,
                             now: Date) -> CompletionOverridePayload {
        let r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return CompletionOverridePayload(assignmentId: assignment.id, teamId: assignment.teamId,
                                         deviceId: deviceId, nickname: nickname, light: light,
                                         reason: r.isEmpty ? nil : String(r.prefix(maxReasonLength)),
                                         overrideBy: coachDeviceId, updatedAt: now)
    }
}

// MARK: - Roster / board（純函式）

/// 教練看板一列（某份派課 × 某位學員）
struct CoachBoardRow: Identifiable, Equatable {
    var deviceId: String
    var nickname: String
    var light: CoachLight
    var completion: AssignmentCompletion?

    var id: String { deviceId }
    var rate: Double? { completion?.completionRate }
    var isOverridden: Bool { completion?.statusOverride != nil }
}

enum CoachRoster {

    /// 派課對象：全隊（排除教練本人）或指定學員。
    /// 指定學員不在名單內（已離隊 / 名單尚未同步）時以完成列暱稱或「學員 + 短 ID」補一列，避免從看板消失。
    static func targetMembers(assignment: CoachAssignment, members: [TeamMember],
                              completions: [AssignmentCompletion], coachDeviceId: String) -> [TeamMember] {
        let coach = coachDeviceId.lowercased()
        if let target = assignment.targetDeviceId, !target.isEmpty {
            if let m = members.first(where: { $0.deviceId.lowercased() == target.lowercased() }) { return [m] }
            let name = completions.first(where: {
                $0.assignmentId == assignment.id && $0.deviceId.lowercased() == target.lowercased()
            })?.nickname
            return [TeamMember(teamId: assignment.teamId, deviceId: target,
                               nickname: name ?? "學員 \(TeamDeviceID.shortID(target).prefix(4))")]
        }
        var seen = Set<String>()
        return members.filter {
            let key = $0.deviceId.lowercased()
            guard key != coach, !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    static func completion(assignmentId: String, deviceId: String,
                           in completions: [AssignmentCompletion]) -> AssignmentCompletion? {
        completions.first {
            $0.assignmentId == assignmentId && $0.deviceId.lowercased() == deviceId.lowercased()
        }
    }

    /// 看板列：紅 → 黃 → 待完成 → 綠，同燈號依暱稱
    static func boardRows(assignment: CoachAssignment, members: [TeamMember],
                          completions: [AssignmentCompletion], coachDeviceId: String,
                          now: Date) -> [CoachBoardRow] {
        let order: [CoachLight: Int] = [.red: 0, .yellow: 1, .pending: 2, .green: 3]
        return targetMembers(assignment: assignment, members: members, completions: completions,
                             coachDeviceId: coachDeviceId).map { (m: TeamMember) -> CoachBoardRow in
            let comp = completion(assignmentId: assignment.id, deviceId: m.deviceId, in: completions)
            let light = comp?.light(for: assignment, now: now)
                ?? CoachLight.judge(rate: nil, green: assignment.greenThreshold,
                                    yellow: assignment.yellowThreshold, dueAt: assignment.dueAt,
                                    now: now, override: nil)
            return CoachBoardRow(deviceId: m.deviceId, nickname: m.nickname, light: light, completion: comp)
        }
        .sorted {
            let a = order[$0.light] ?? 9, b = order[$1.light] ?? 9
            if a != b { return a < b }
            return $0.nickname < $1.nickname
        }
    }

    /// 未完成名單：派課對象中「尚未回報完成率」且「未被教練覆寫為綠燈」者，依暱稱排序。
    /// （有回報但完成率低的人屬於黃 / 紅燈，不算「未完成」，由看板燈號呈現。）
    static func incompleteMembers(assignment: CoachAssignment, members: [TeamMember],
                                  completions: [AssignmentCompletion], coachDeviceId: String) -> [TeamMember] {
        targetMembers(assignment: assignment, members: members, completions: completions,
                      coachDeviceId: coachDeviceId).filter { m in
            let comp = completion(assignmentId: assignment.id, deviceId: m.deviceId, in: completions)
            if comp?.statusOverride == .green { return false }
            return comp?.completionRate == nil
        }
        .sorted { $0.nickname < $1.nickname }
    }

    /// 學員待辦：派給自己（全隊或指定），依期限由近到遠
    static func assignments(for deviceId: String, in assignments: [CoachAssignment]) -> [CoachAssignment] {
        assignments.filter { $0.isAssigned(to: deviceId) }.sorted { $0.dueAt < $1.dueAt }
    }
}

// MARK: - Pending（本機：學員按「帶入執行」時記錄，執行完的紀錄據此對應回派課）

struct CoachPendingAssignment: Codable, Equatable {
    var assignmentId: String
    var teamId: String
    var planId: UUID
    var startedAt: Date
}

enum CoachPendingMatcher {
    /// 紀錄開始時間可比按下「帶入執行」早的容忍秒數（時鐘誤差 / 先開始記錄再選課表）
    static let earlyTolerance: TimeInterval = 5 * 60
    /// 超過此時間的 pending 視為過期，不再對應
    static let maxAge: TimeInterval = 14 * 24 * 3600

    /// 找出與「某次執行紀錄」對應的 pending：planId 相同、紀錄開始時間 ≥ startedAt − 容忍、
    /// 且 pending 未過期；多筆符合時取 startedAt 最晚者。
    static func match(_ pendings: [CoachPendingAssignment], planId: UUID,
                      activityStart: Date) -> CoachPendingAssignment? {
        pendings
            .filter {
                $0.planId == planId
                    && activityStart >= $0.startedAt.addingTimeInterval(-earlyTolerance)
                    && activityStart.timeIntervalSince($0.startedAt) <= maxAge
            }
            .max { $0.startedAt < $1.startedAt }
    }

    /// 新增 / 取代（同一 assignmentId 只保留最新一筆），並移除過期項目
    static func upserting(_ p: CoachPendingAssignment, into list: [CoachPendingAssignment],
                          now: Date) -> [CoachPendingAssignment] {
        var out = list.filter { $0.assignmentId != p.assignmentId && now.timeIntervalSince($0.startedAt) <= maxAge }
        out.append(p)
        return out
    }

    static func removing(assignmentId: String, from list: [CoachPendingAssignment]) -> [CoachPendingAssignment] {
        list.filter { $0.assignmentId != assignmentId }
    }
}
