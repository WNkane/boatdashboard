import Foundation
import Combine

// MARK: - 教練模式控制器
//
// 身分：沿用車隊追蹤的 UserDefaults key（TeamTrackingController.deviceIdKey / nicknameKey），
// 同一支手機在車隊追蹤與教練模式是同一個 device_id，不另建身分。
// 教練判定：teams.coach_device_id == 本機 deviceId（自報身分，冒用風險見 CoachMode.swift 檔頭）。
//
// 設定：與車隊追蹤共用 TeamSupabaseConfig（App 內自訂 → plist → 內建預設）；內建預設恆存在，視為已設定。
// 所有 async 錯誤轉為 statusMessage，不閃退。

@MainActor
final class CoachModeController: ObservableObject {

    // MARK: Published state

    @Published var nickname: String
    let deviceId: String

    @Published private(set) var team: TeamRecord? = nil
    @Published private(set) var assignments: [CoachAssignment] = []
    @Published private(set) var completions: [AssignmentCompletion] = []
    @Published private(set) var members: [TeamMember] = []
    @Published var statusMessage: String? = nil
    @Published private(set) var isBusy = false
    @Published private(set) var pending: [CoachPendingAssignment] = []
    @Published private(set) var config: TeamSupabaseConfig? = nil

    var isConfigured: Bool { config != nil }
    var isInTeam: Bool { team != nil }
    var isCoach: Bool { CoachTeamPolicy.isCoach(team: team, deviceId: deviceId) }

    // MARK: Keys

    /// 目前所在教練隊代碼（重新開啟 App 時還原）
    static let teamCodeKey = "coach_team_code_v1"
    /// 「帶入執行」的本機紀錄（assignmentId + planId + startedAt）
    static let pendingKey = "coach_pending_assignments_v1"
    static let maxCodeAttempts = 5

    private let defaults: UserDefaults
    private var teamClient: TeamSupabaseClient?
    private var client: CoachSupabaseClient?
    private var hasRestored = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let id: String
        if let saved = defaults.string(forKey: TeamTrackingController.deviceIdKey), !saved.isEmpty {
            id = saved
        } else {
            // 與 TeamTrackingController 相同規則：第一次使用時產生並寫入同一 key
            id = UUID().uuidString
            defaults.set(id, forKey: TeamTrackingController.deviceIdKey)
        }
        deviceId = id
        nickname = TeamNickname.sanitize(defaults.string(forKey: TeamTrackingController.nicknameKey) ?? "",
                                         deviceId: id)
        config = TeamSupabaseConfig.load(defaults: defaults)
        if let config {
            let base = TeamSupabaseClient(config: config)
            teamClient = base
            client = CoachSupabaseClient(base: base)
        }
        pending = Self.loadPending(defaults)
    }

    // MARK: - Nickname

    func commitNickname() {
        nickname = TeamNickname.sanitize(nickname, deviceId: deviceId)
        defaults.set(nickname, forKey: TeamTrackingController.nicknameKey)
        guard let teamClient, let team else { return }
        let name = nickname
        Task {
            do { try await teamClient.joinTeam(teamId: team.id, deviceId: deviceId, nickname: name) }
            catch is CancellationError { return }
            catch { statusMessage = "暱稱同步失敗：\(describe(error))" }
        }
    }

    // MARK: - Team lifecycle

    /// 依本機記錄的代碼還原所在教練隊（只做一次）；代碼已過期則清除
    func restoreIfNeeded() async {
        guard !hasRestored else { return }
        hasRestored = true
        guard team == nil, let code = defaults.string(forKey: Self.teamCodeKey), TeamCode.isValid(code),
              let teamClient else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            guard let t = try await teamClient.fetchTeam(code: code) else {
                defaults.removeObject(forKey: Self.teamCodeKey)
                statusMessage = "教練隊 \(code) 已過期或不存在"
                return
            }
            // 重新報到（更新 last_seen_at；名單被清理過也能補回）
            // best-effort：失敗不中斷還原流程，後續 refresh() 會反映實際名單狀態；回傳的 TeamMember 不需要
            _ = try? await teamClient.joinTeam(teamId: t.id, deviceId: deviceId, nickname: nickname)
            team = t
            await refresh()
        } catch is CancellationError {
            hasRestored = false
        } catch {
            hasRestored = false
            statusMessage = "無法還原教練隊：\(describe(error))"
        }
    }

    /// 建立教練隊：產生代碼、撞號（409）換碼重試；purpose = coach、有效期 90 天。
    /// 不允許退回「只送 code」：伺服器缺教練欄位時建出的隊伍無法判斷教練身分，直接回報需套用 schema。
    func createCoachTeam() async {
        guard !isInTeam, !isBusy else { return }
        guard let teamClient else {
            statusMessage = "尚未設定伺服器，無法使用教練模式"
            return
        }
        commitNickname()
        isBusy = true
        defer { isBusy = false }

        try? await teamClient.cleanupExpired()
        var lastError: Error?
        for _ in 0..<Self.maxCodeAttempts {
            let code = TeamCode.generate()
            do {
                let t = try await teamClient.createTeam(code: code,
                                                         coachDeviceId: deviceId,
                                                         coachNickname: nickname,
                                                         purpose: TeamPurpose.coach,
                                                         expiresAt: CoachTeamPolicy.expiresAt(from: Date()),
                                                         fallbackOnMissingColumn: false)
                try await teamClient.joinTeam(teamId: t.id, deviceId: deviceId, nickname: nickname)
                // 伺服器若未回傳教練欄位（例如 select 權限不足），以本機送出的值補齊
                var record = t
                if record.coachDeviceId == nil { record.coachDeviceId = deviceId }
                if record.purpose == nil { record.purpose = TeamPurpose.coach }
                enter(record)
                statusMessage = "已建立教練隊，請學員輸入代碼 \(t.code)"
                await refresh()
                return
            } catch let e as TeamSupabaseError where e.isConflict {
                lastError = e
                continue
            } catch is CancellationError {
                return
            } catch {
                lastError = error
                break
            }
        }
        if let e = lastError as? TeamSupabaseError, e.isMissingColumn {
            statusMessage = "伺服器尚未套用教練模式資料表欄位，請聯絡管理者更新資料庫"
        } else {
            statusMessage = "建立教練隊失敗：\(describe(lastError))"
        }
    }

    func joinTeam(code raw: String) async {
        guard !isInTeam, !isBusy else { return }
        let code = TeamCode.normalized(raw)
        guard TeamCode.isValid(code) else {
            statusMessage = "請輸入 4 位數字代碼"
            return
        }
        guard let teamClient else {
            statusMessage = "尚未設定伺服器，無法使用教練模式"
            return
        }
        commitNickname()
        isBusy = true
        defer { isBusy = false }
        do {
            guard let t = try await teamClient.fetchTeam(code: code) else {
                statusMessage = "找不到代碼 \(code)（可能已過期）"
                return
            }
            if t.purpose != nil, t.purpose != TeamPurpose.coach {
                statusMessage = "代碼 \(code) 是騎乘車隊，不是教練隊；請到「車隊追蹤」加入"
                return
            }
            try await teamClient.joinTeam(teamId: t.id, deviceId: deviceId, nickname: nickname)
            enter(t)
            statusMessage = isCoach ? "已回到你的教練隊 \(t.code)" : "已加入教練隊 \(t.code)"
            await refresh()
        } catch is CancellationError {
            return
        } catch {
            statusMessage = "加入失敗：\(describe(error))"
        }
    }

    /// 離開教練隊：本機忘記代碼，並嘗試刪除自己的成員列（教練離開不會刪除隊伍與派課）
    func leaveTeam() async {
        guard let t = team, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var failure: String?
        if let teamClient {
            do { try await teamClient.leaveTeam(teamId: t.id, deviceId: deviceId) }
            catch is CancellationError { failure = "請求被取消" }
            catch { failure = describe(error) }
        }
        team = nil
        assignments = []
        completions = []
        members = []
        defaults.removeObject(forKey: Self.teamCodeKey)
        statusMessage = failure.map { "已離開教練隊，但伺服器成員資料刪除失敗：\($0)" } ?? "已離開教練隊"
    }

    private func enter(_ t: TeamRecord) {
        team = t
        defaults.set(t.code, forKey: Self.teamCodeKey)
    }

    // MARK: - Refresh

    func refresh() async {
        guard let t = team, let client, let teamClient else { return }
        do {
            // 依序請求（不用 async let：避免非 Sendable client 被子任務捕獲的並行診斷）
            let mm = try await teamClient.fetchMembers(teamId: t.id)
            let aa = try await client.fetchAssignments(teamId: t.id)
            let cc = try await client.fetchCompletions(teamId: t.id)
            guard team?.id == t.id else { return }
            members = mm
            assignments = aa
            completions = cc
        } catch is CancellationError {
            return
        } catch {
            statusMessage = "資料讀取失敗：\(describe(error))"
        }
    }

    // MARK: - Coach actions

    /// 派課。只有教練可派；課表需有區段；期限須晚於現在。
    @discardableResult
    func assign(plan: WorkoutPlan, dueAt: Date, targetDeviceId: String?,
                green: Double, yellow: Double, title: String? = nil) async -> Bool {
        guard let t = team, let client else { statusMessage = "請先建立或加入教練隊"; return false }
        guard isCoach else { statusMessage = "只有教練可以派課表"; return false }
        guard !plan.intervals.isEmpty else { statusMessage = "課表沒有任何區段"; return false }
        guard dueAt > Date() else { statusMessage = "期限需晚於現在"; return false }
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        let payload = CoachPayloads.makeAssignment(teamId: t.id, coachDeviceId: deviceId, plan: plan,
                                                   title: title, dueAt: dueAt, targetDeviceId: targetDeviceId,
                                                   green: green, yellow: yellow)
        do {
            let row = try await client.createAssignment(payload)
            assignments.append(row)
            assignments.sort { $0.dueAt < $1.dueAt }
            statusMessage = "已派出「\(row.title)」"
            return true
        } catch is CancellationError {
            return false
        } catch {
            statusMessage = "派課失敗：\(describe(error))"
            return false
        }
    }

    func deleteAssignment(_ a: CoachAssignment) async {
        guard isCoach, let client, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.deleteAssignment(id: a.id)
            assignments.removeAll { $0.id == a.id }
            completions.removeAll { $0.assignmentId == a.id }
            statusMessage = "已刪除「\(a.title)」"
        } catch is CancellationError {
            return
        } catch {
            statusMessage = "刪除失敗：\(describe(error))"
        }
    }

    /// 教練覆寫某學員在某派課的燈號；light == nil 清除覆寫
    @discardableResult
    func overrideLight(assignment: CoachAssignment, deviceId target: String, nickname: String?,
                  light: CoachLight?, reason: String) async -> Bool {
        guard isCoach, let client else { statusMessage = "只有教練可以調整燈號"; return false }
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        let payload = CoachPayloads.makeOverride(assignment: assignment, deviceId: target, nickname: nickname,
                                                 light: light, reason: reason, coachDeviceId: deviceId,
                                                 now: Date())
        do {
            let row = try await client.overrideStatus(payload)
            if let row {
                replaceCompletion(row)
            } else {
                await refresh()
            }
            statusMessage = light.map { "已將 \(nickname ?? "學員") 標為\($0.label)" } ?? "已清除 \(nickname ?? "學員") 的燈號覆寫"
            return true
        } catch is CancellationError {
            return false
        } catch {
            statusMessage = "調整燈號失敗：\(describe(error))"
            return false
        }
    }

    // MARK: - Student actions

    /// 派給我的課表（全隊或指定我），依期限排序
    var myAssignments: [CoachAssignment] {
        CoachRoster.assignments(for: deviceId, in: assignments)
    }

    func myCompletion(for a: CoachAssignment) -> AssignmentCompletion? {
        CoachRoster.completion(assignmentId: a.id, deviceId: deviceId, in: completions)
    }

    func myLight(for a: CoachAssignment, now: Date = Date()) -> CoachLight {
        myCompletion(for: a)?.light(for: a, now: now)
            ?? CoachLight.judge(rate: nil, green: a.greenThreshold, yellow: a.yellowThreshold,
                                dueAt: a.dueAt, now: now, override: nil)
    }

    func boardRows(for a: CoachAssignment, now: Date = Date()) -> [CoachBoardRow] {
        CoachRoster.boardRows(assignment: a, members: members, completions: completions,
                              coachDeviceId: team?.coachDeviceId ?? deviceId, now: now)
    }

    func incompleteMembers(for a: CoachAssignment) -> [TeamMember] {
        CoachRoster.incompleteMembers(assignment: a, members: members, completions: completions,
                                      coachDeviceId: team?.coachDeviceId ?? deviceId)
    }

    /// 學員按「帶入執行」：記錄 pending，供執行完成後把紀錄對應回派課
    func markStarted(_ a: CoachAssignment, planId: UUID, at date: Date = Date()) {
        let p = CoachPendingAssignment(assignmentId: a.id, teamId: a.teamId, planId: planId, startedAt: date)
        pending = CoachPendingMatcher.upserting(p, into: pending, now: date)
        savePending()
    }

    func isPending(_ a: CoachAssignment) -> Bool {
        pending.contains { $0.assignmentId == a.id }
    }

    /// 回報完成率（算 rate 上傳）；成功後移除對應 pending
    @discardableResult
    func reportCompletion(assignment: CoachAssignment, summary: WorkoutExecutionSummary) async -> Bool {
        guard let client else { statusMessage = "尚未設定伺服器"; return false }
        guard team?.id == assignment.teamId else { statusMessage = "這份課表不屬於目前的教練隊"; return false }
        let payload = CoachPayloads.makeCompletion(assignment: assignment, deviceId: deviceId,
                                                   nickname: nickname, summary: summary, now: Date())
        do {
            if let row = try await client.upsertCompletion(payload) {
                replaceCompletion(row)
            }
            pending = CoachPendingMatcher.removing(assignmentId: assignment.id, from: pending)
            savePending()
            statusMessage = "已回報「\(assignment.title)」完成率 \(Int((payload.completionRate * 100).rounded()))%"
            return true
        } catch is CancellationError {
            return false
        } catch {
            statusMessage = "回報失敗：\(describe(error))"
            return false
        }
    }

    /// 從一筆執行紀錄（workoutSummaryJSON + 開始時間）找出對應的 pending 派課並回報。
    /// 找不到對應（非派課執行 / 已回報 / 不同隊）回傳 false，不顯示錯誤。
    @discardableResult
    func reportFromActivity(summaryJSON: Data?, activityStart: Date) async -> Bool {
        guard let summary = WorkoutExecutionSummary.decode(summaryJSON),
              let match = CoachPendingMatcher.match(pending, planId: summary.planId, activityStart: activityStart),
              let a = assignments.first(where: { $0.id == match.assignmentId })
        else { return false }
        return await reportCompletion(assignment: a, summary: summary)
    }

    /// 某筆紀錄是否可對應到尚未回報的 pending（UI 用來顯示「回報」按鈕）
    func pendingAssignment(forSummaryJSON data: Data?, activityStart: Date) -> CoachAssignment? {
        guard let summary = WorkoutExecutionSummary.decode(data),
              let match = CoachPendingMatcher.match(pending, planId: summary.planId, activityStart: activityStart)
        else { return nil }
        return assignments.first { $0.id == match.assignmentId }
    }

    // MARK: - Private

    private func replaceCompletion(_ row: AssignmentCompletion) {
        completions.removeAll {
            $0.assignmentId == row.assignmentId && $0.deviceId.lowercased() == row.deviceId.lowercased()
        }
        completions.append(row)
    }

    private static func loadPending(_ defaults: UserDefaults) -> [CoachPendingAssignment] {
        guard let data = defaults.data(forKey: pendingKey),
              let list = try? JSONDecoder().decode([CoachPendingAssignment].self, from: data)
        else { return [] }
        return list
    }

    private func savePending() {
        if let data = try? JSONEncoder().encode(pending) {
            defaults.set(data, forKey: Self.pendingKey)
        }
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "未知錯誤" }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
