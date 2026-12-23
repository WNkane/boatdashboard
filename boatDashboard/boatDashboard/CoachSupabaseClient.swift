import Foundation

// MARK: - 教練模式：Supabase REST（assignments / assignment_completions）
//
// 共用 TeamSupabaseClient 的 request plumbing（makeRequest / send / encodeJSON / decodeJSON），
// header 規則、錯誤型別（TeamSupabaseError）與取消處理（CancellationError）完全一致，不另寫一份。
// 身分與 RLS 限制見 CoachMode.swift 檔頭：寫入者身分為用戶端自報，伺服器無法驗證。

final class CoachSupabaseClient {
    let base: TeamSupabaseClient

    init(base: TeamSupabaseClient) {
        self.base = base
    }

    convenience init(config: TeamSupabaseConfig, session: URLSession = .shared) {
        self.init(base: TeamSupabaseClient(config: config, session: session))
    }

    /// PostgREST `in` 過濾值：in.(a,b,c)。id 為 uuid（不含逗號 / 括號），不需額外引號。
    static func inFilter(_ ids: [String]) -> String {
        "in.(" + ids.joined(separator: ",") + ")"
    }

    // MARK: Assignments

    /// 新增派課；plan_json 為 WorkoutPlan JSON（巢狀物件）
    func createAssignment(_ payload: NewAssignmentPayload) async throws -> CoachAssignment {
        guard !payload.plan.intervals.isEmpty else {
            throw TeamSupabaseError.invalidInput("課表沒有任何區段")
        }
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "assignments", body: body,
                                       prefer: "return=representation")
        let rows: [CoachAssignment] = try base.decodeJSON(data)
        guard let row = rows.first else { throw TeamSupabaseError.decode("派課未回傳資料") }
        return row
    }

    func fetchAssignments(teamId: String) async throws -> [CoachAssignment] {
        let data = try await base.send("GET", path: "assignments", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
            URLQueryItem(name: "order", value: "due_at.asc"),
        ])
        return try base.decodeJSON(data)
    }

    func deleteAssignment(id: String) async throws {
        _ = try await base.send("DELETE", path: "assignments", query: [
            URLQueryItem(name: "id", value: "eq.\(id)"),
        ])
    }

    // MARK: Completions

    func fetchCompletions(teamId: String) async throws -> [AssignmentCompletion] {
        let data = try await base.send("GET", path: "assignment_completions", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
        ])
        return try base.decodeJSON(data)
    }

    func fetchCompletions(assignmentIds: [String]) async throws -> [AssignmentCompletion] {
        guard !assignmentIds.isEmpty else { return [] }
        let data = try await base.send("GET", path: "assignment_completions", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "assignment_id", value: Self.inFilter(assignmentIds)),
        ])
        return try base.decodeJSON(data)
    }

    /// 學員回報完成率（upsert on_conflict assignment_id,device_id；不含覆寫欄位，不會抹掉教練覆寫）
    @discardableResult
    func upsertCompletion(_ payload: CompletionUploadPayload) async throws -> AssignmentCompletion? {
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "assignment_completions",
                                       query: [URLQueryItem(name: "on_conflict", value: "assignment_id,device_id")],
                                       body: body,
                                       prefer: "resolution=merge-duplicates,return=representation")
        let rows: [AssignmentCompletion] = try base.decodeJSON(data)
        return rows.first
    }

    /// 教練覆寫燈號：欄位限定 upsert（見 CompletionOverridePayload 說明），保留學員既有完成率等欄位
    @discardableResult
    func overrideStatus(_ payload: CompletionOverridePayload) async throws -> AssignmentCompletion? {
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "assignment_completions",
                                       query: [URLQueryItem(name: "on_conflict", value: "assignment_id,device_id")],
                                       body: body,
                                       prefer: "resolution=merge-duplicates,return=representation")
        let rows: [AssignmentCompletion] = try base.decodeJSON(data)
        return rows.first
    }
}
