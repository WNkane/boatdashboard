import Foundation

// MARK: - 約騎模式：Supabase REST（group_rides / ride_signups）
//
// 共用 TeamSupabaseClient 的 request plumbing（makeRequest / send / encodeJSON / decodeJSON），
// header 規則、錯誤型別（TeamSupabaseError）與取消處理（CancellationError）與隊友追蹤 / 教練模式一致。
// 伺服器固定使用內建設定（TeamSupabaseConfig.builtIn），不讀使用者覆寫。
//
// 團碼撞號（409）重試放在 GroupRideController（比照 CoachModeController.createCoachTeam）：
// client 只負責單次請求，重試上限與換碼策略由呼叫端決定，client 方法可單獨測試 / 重用。

final class GroupRideSupabaseClient {
    let base: TeamSupabaseClient

    init(base: TeamSupabaseClient) {
        self.base = base
    }

    convenience init(config: TeamSupabaseConfig, session: URLSession = .shared) {
        self.init(base: TeamSupabaseClient(config: config, session: session))
    }

    /// 內建伺服器的約騎 client（設定常數合法，實務上不會是 nil）
    static func builtIn() -> GroupRideSupabaseClient? {
        TeamSupabaseConfig.builtIn.map { GroupRideSupabaseClient(config: $0) }
    }

    // MARK: Columns / query 組裝（純函式，可測）

    /// group_rides 查詢欄位：與 GroupRide 解碼欄位一致，**刻意不含 gpx_text**（最大 1.5 MB，列表 / 詳情不需要）
    static let rideColumns: [String] = GroupRide.CodingKeys.allCases.map(\.rawValue)
    static var rideSelect: String { rideColumns.joined(separator: ",") }

    static func inFilter(_ ids: [String]) -> String {
        CoachSupabaseClient.inFilter(ids)
    }

    static func rideByCodeQuery(code: String, now: Date) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: rideSelect),
            URLQueryItem(name: "code", value: "eq.\(code)"),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "limit", value: "1"),
        ]
    }

    static func ridesLedQuery(deviceId: String, now: Date) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: rideSelect),
            URLQueryItem(name: "leader_device_id", value: "eq.\(deviceId)"),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "order", value: "start_at.asc"),
        ]
    }

    static func ridesByIdsQuery(ids: [String], now: Date) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: rideSelect),
            URLQueryItem(name: "id", value: inFilter(ids)),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "order", value: "start_at.asc"),
        ]
    }

    static func mySignupsQuery(deviceId: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: "ride_id"),
            URLQueryItem(name: "device_id", value: "eq.\(deviceId)"),
            URLQueryItem(name: "status", value: "eq.\(RideSignupStatus.registered.rawValue)"),
        ]
    }

    static func signupsQuery(rideId: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "ride_id", value: "eq.\(rideId)"),
            URLQueryItem(name: "status", value: "eq.\(RideSignupStatus.registered.rawValue)"),
            URLQueryItem(name: "order", value: "created_at.asc"),
        ]
    }

    // MARK: Rides

    /// 建團（單次）。團碼撞號拋 `.http(409, …)`（`isConflict`），由 controller 換碼重試。
    /// return=representation 搭配 select 限定欄位，避免把剛上傳的 gpx_text 原樣回傳。
    func createRide(_ payload: NewGroupRidePayload) async throws -> GroupRide {
        guard GroupRideCode.isValid(payload.code) else {
            throw TeamSupabaseError.invalidInput("團碼格式錯誤")
        }
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "group_rides",
                                       query: [URLQueryItem(name: "select", value: Self.rideSelect)],
                                       body: body,
                                       prefer: "return=representation")
        let rows: [GroupRide] = try base.decodeJSON(data)
        guard let row = rows.first else { throw TeamSupabaseError.decode("建團未回傳資料") }
        return row
    }

    /// 依團碼查未過期的團（不含 gpx_text）；查無回 nil
    func fetchRide(code: String) async throws -> GroupRide? {
        guard GroupRideCode.isValid(code) else { throw TeamSupabaseError.invalidInput("團碼須為 6 碼英數字") }
        let data = try await base.send("GET", path: "group_rides",
                                       query: Self.rideByCodeQuery(code: code, now: Date()))
        let rows: [GroupRide] = try base.decodeJSON(data)
        return rows.first
    }

    func fetchRidesLed(by deviceId: String) async throws -> [GroupRide] {
        let data = try await base.send("GET", path: "group_rides",
                                       query: Self.ridesLedQuery(deviceId: deviceId, now: Date()))
        return try base.decodeJSON(data)
    }

    /// 依 id 批次查；空集合直接回 []，不發出無效的 `in.()` 查詢
    func fetchRides(ids: [String]) async throws -> [GroupRide] {
        let unique = GroupRideListMerge.uniqueIds(ids.filter { !$0.isEmpty })
        guard !unique.isEmpty else { return [] }
        let data = try await base.send("GET", path: "group_rides",
                                       query: Self.ridesByIdsQuery(ids: unique, now: Date()))
        return try base.decodeJSON(data)
    }

    /// 我目前報名中（status=registered）的 ride_id
    func fetchMyRegisteredRideIds(deviceId: String) async throws -> [String] {
        struct Row: Decodable { let rideId: String
            enum CodingKeys: String, CodingKey { case rideId = "ride_id" } }
        let data = try await base.send("GET", path: "ride_signups",
                                       query: Self.mySignupsQuery(deviceId: deviceId))
        let rows: [Row] = try base.decodeJSON(data)
        return GroupRideListMerge.uniqueIds(rows.map(\.rideId))
    }

    /// 我的約騎：我是團長的團 ∪ 我報名中的團，去重、依開始時間排序。
    /// 依序請求（不用 async let：避免非 Sendable client 被子任務捕獲的並行診斷，同 CoachModeController）。
    func fetchMyRides(deviceId: String) async throws -> [GroupRide] {
        let led = try await fetchRidesLed(by: deviceId)
        let ledIds = Set(led.map(\.id))
        let signedIds = try await fetchMyRegisteredRideIds(deviceId: deviceId).filter { !ledIds.contains($0) }
        let signed = try await fetchRides(ids: signedIds)
        return GroupRideListMerge.merge(led: led, signedUp: signed)
    }

    // MARK: Signups

    /// 報名 / 重新報名（upsert on_conflict ride_id,device_id；點名欄位送 null 清除）
    @discardableResult
    func signUp(rideId: String, deviceId: String, nickname: String, now: Date = Date()) async throws -> RideSignup? {
        let payload = RideSignupUpsertPayload(rideId: rideId, deviceId: deviceId, nickname: nickname, updatedAt: now)
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "ride_signups",
                                       query: [URLQueryItem(name: "on_conflict", value: "ride_id,device_id")],
                                       body: body,
                                       prefer: "resolution=merge-duplicates,return=representation")
        let rows: [RideSignup] = try base.decodeJSON(data)
        return rows.first
    }

    /// 取消報名：upsert on_conflict ride_id,device_id，status=cancelled、清點名兩欄（null）、updated_at。
    /// 無既有列時也成立（與 Android 版一致）。
    @discardableResult
    func cancelSignup(rideId: String, deviceId: String, nickname: String, now: Date = Date()) async throws -> RideSignup? {
        let payload = RideSignupCancelPayload(rideId: rideId, deviceId: deviceId, nickname: nickname, updatedAt: now)
        let body = try base.encodeJSON(payload)
        let data = try await base.send("POST", path: "ride_signups",
                                       query: [URLQueryItem(name: "on_conflict", value: "ride_id,device_id")],
                                       body: body,
                                       prefer: "resolution=merge-duplicates,return=representation")
        let rows: [RideSignup] = try base.decodeJSON(data)
        return rows.first
    }

    // MARK: Check-in

    /// 點名 PATCH 的 query（純函式，可測）：限定 ride_id / device_id / registered，並以點名欄位狀態做條件更新：
    /// - 點名：`checked_in_at=is.null`（已被點名者不覆寫原時間 / 點名人，防兩台同時點名競態）
    /// - 取消點名：`checked_in_at=not.is.null`
    static func checkinQuery(rideId: String, deviceId: String, checkingIn: Bool) -> [URLQueryItem] {
        [
            URLQueryItem(name: "ride_id", value: "eq.\(rideId)"),
            URLQueryItem(name: "device_id", value: "eq.\(deviceId)"),
            URLQueryItem(name: "status", value: "eq.\(RideSignupStatus.registered.rawValue)"),
            URLQueryItem(name: "checked_in_at", value: checkingIn ? "is.null" : "not.is.null"),
        ]
    }

    /// 點名 / 取消點名（PATCH 只送點名兩欄 + updated_at）。
    /// 回傳 nil = 條件不成立、沒有列被更新（點名時：已被點名；取消時：本來就未點名）——呼叫端視為冪等成功並重讀名單。
    func setCheckin(rideId: String, deviceId: String, payload: RideCheckinPayload) async throws -> RideSignup? {
        let checkingIn = payload.checkedInAt != nil
        let body = try base.encodeJSON(payload)
        let data = try await base.send("PATCH", path: "ride_signups",
                                       query: Self.checkinQuery(rideId: rideId, deviceId: deviceId, checkingIn: checkingIn),
                                       body: body,
                                       prefer: "return=representation")
        let rows: [RideSignup] = try base.decodeJSON(data)
        return rows.first
    }

    // MARK: Depart（團狀態 / 追蹤車隊碼）

    /// 團狀態 PATCH 的 query：限定 id，`expectedStatus` 有值時加條件（出發只在 open 時成立，防重複出發）；
    /// select 限定 rideColumns（回傳不含 gpx_text）
    static func rideUpdateQuery(rideId: String, expectedStatus: GroupRideStatus?) -> [URLQueryItem] {
        var q = [
            URLQueryItem(name: "id", value: "eq.\(rideId)"),
        ]
        if let expectedStatus { q.append(URLQueryItem(name: "status", value: "eq.\(expectedStatus.rawValue)")) }
        q.append(URLQueryItem(name: "select", value: rideSelect))
        return q
    }

    /// 更新團狀態 / 追蹤車隊碼（欄位限定 PATCH，不整列覆寫）。回傳 nil = 條件不成立（例如已不是 open）。
    func updateRide(rideId: String, patch: GroupRideStatusPatch, expectedStatus: GroupRideStatus?) async throws -> GroupRide? {
        if let code = patch.trackingTeamCode, !GroupRideDepartRules.isValidTrackingCode(code) {
            throw TeamSupabaseError.invalidInput("追蹤車隊碼須為 4 位數字")
        }
        let body = try base.encodeJSON(patch)
        let data = try await base.send("PATCH", path: "group_rides",
                                       query: Self.rideUpdateQuery(rideId: rideId, expectedStatus: expectedStatus),
                                       body: body,
                                       prefer: "return=representation")
        let rows: [GroupRide] = try base.decodeJSON(data)
        return rows.first
    }

    /// 出發用追蹤車隊（單次）：建在約騎同一個伺服器（本 client 的 base = 固定內建專案），
    /// purpose=ride、有效期由呼叫端給（出發起 12 小時）。撞號拋 409，由 controller 換碼重試。
    func createTrackingTeam(code: String, expiresAt: Date) async throws -> TeamRecord {
        try await base.createTeam(code: code, purpose: TeamPurpose.ride, expiresAt: expiresAt)
    }

    /// 某團報名中名單（依報名時間）
    func fetchSignups(rideId: String) async throws -> [RideSignup] {
        let data = try await base.send("GET", path: "ride_signups", query: Self.signupsQuery(rideId: rideId))
        return try base.decodeJSON(data)
    }
}
