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

    /// group_rides 查詢欄位：與 GroupRide 解碼欄位一致，**刻意不含 gpx_text**（最大 1.5 MB，列表 / 詳情不需要）。
    /// 含騎完摘要選填欄位（departed_at / finished_at）。
    static let rideColumns: [String] = GroupRide.CodingKeys.allCases.map(\.rawValue)
    static var rideSelect: String { rideColumns.joined(separator: ",") }

    /// 騎完摘要選填欄位（增量 SQL 新增；伺服器可能尚未建立）
    static let summaryRideColumns: [String] = GroupRide.summaryCodingKeys.map(\.rawValue)
    static let summarySignupColumns: [String] = [
        RideSignup.CodingKeys.finishedAt.rawValue, RideSignup.CodingKeys.finishedByDeviceId.rawValue,
        RideSignup.CodingKeys.personalDistanceM.rawValue, RideSignup.CodingKeys.personalDurationS.rawValue,
    ]
    /// 舊 schema 欄位（摘要欄位不存在時的降級 select）
    static var legacyRideColumns: [String] { rideColumns.filter { !summaryRideColumns.contains($0) } }

    static func selectColumns(includeSummary: Bool) -> String {
        (includeSummary ? rideColumns : legacyRideColumns).joined(separator: ",")
    }

    static func inFilter(_ ids: [String]) -> String {
        CoachSupabaseClient.inFilter(ids)
    }

    static func rideByCodeQuery(code: String, now: Date, includeSummary: Bool = true) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: selectColumns(includeSummary: includeSummary)),
            URLQueryItem(name: "code", value: "eq.\(code)"),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "limit", value: "1"),
        ]
    }

    static func ridesLedQuery(deviceId: String, now: Date, includeSummary: Bool = true) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: selectColumns(includeSummary: includeSummary)),
            URLQueryItem(name: "leader_device_id", value: "eq.\(deviceId)"),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "order", value: "start_at.asc"),
        ]
    }

    static func ridesByIdsQuery(ids: [String], now: Date, includeSummary: Bool = true) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: selectColumns(includeSummary: includeSummary)),
            URLQueryItem(name: "id", value: inFilter(ids)),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(now))"),
            URLQueryItem(name: "order", value: "start_at.asc"),
        ]
    }

    // MARK: 摘要欄位可用性（降級狀態）
    //
    // - group_rides：select / PATCH 含摘要欄位遇「欄位不存在」→ 以舊欄位重送一次；重送成功才記為不可用，
    //   之後 `summaryReprobeInterval` 內直接用舊欄位，過期再試新欄位（團長執行 SQL 後不必重開 App）。
    // - ride_signups：select=* 不會因欄位不存在失敗，改由回傳列是否含摘要欄位判斷。
    // 狀態以 lock 保護（controller 的輪詢與寫入可能交錯）。

    static let summaryReprobeInterval: TimeInterval = 10 * 60

    private let stateLock = NSLock()
    private var _rideSummaryAvailable: Bool? = nil
    private var _rideSummaryRetryAfter: Date? = nil
    private var _signupSummaryAvailable: Bool? = nil

    /// nil = 尚未得知
    var rideSummaryColumnsAvailable: Bool? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _rideSummaryAvailable
    }

    var signupSummaryColumnsAvailable: Bool? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _signupSummaryAvailable
    }

    func shouldIncludeRideSummary(now: Date) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard _rideSummaryAvailable == false, let until = _rideSummaryRetryAfter else { return true }
        return now >= until
    }

    private func markRideSummary(available: Bool, now: Date) {
        stateLock.lock(); defer { stateLock.unlock() }
        _rideSummaryAvailable = available
        _rideSummaryRetryAfter = available ? nil : now.addingTimeInterval(Self.summaryReprobeInterval)
    }

    private func markSignupSummary(available: Bool) {
        stateLock.lock(); defer { stateLock.unlock() }
        _signupSummaryAvailable = available
    }

    /// 錯誤是否為「摘要欄位不存在」：4xx 且為 PGRST204 / 42703 / 欄位不存在訊息；
    /// 訊息有點名欄位時須點名到 `columns` 之一（點名其他欄位 → 降級也救不了，不降級）。
    static func isMissingSummaryColumn(_ error: Error, columns: [String]) -> Bool {
        guard let e = error as? TeamSupabaseError, case .http(let status, let body) = e,
              (400..<500).contains(status) else { return false }
        let b = body.lowercased()
        guard b.contains("pgrst204") || b.contains("42703") || e.isMissingColumn else { return false }
        if columns.contains(where: { b.contains($0) }) { return true }
        return TeamSupabaseError.namedColumns(in: b).isEmpty && unquotedMissingColumns(in: b).isEmpty
    }

    /// 擷取無引號的 42703 訊息「column group_rides.gpx_name does not exist」點名的欄位（取最後一段，小寫）
    static func unquotedMissingColumns(in lowercasedBody: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"column\s+([a-z0-9_.]+)\s+does\s+not\s+exist"#) else { return [] }
        let ns = lowercasedBody as NSString
        return re.matches(in: lowercasedBody, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
            return ns.substring(with: m.range(at: 1)).split(separator: ".").last.map(String.init)
        }
    }

    /// 回傳列是否含摘要欄位（空陣列 / 無法解析 → nil，不改變既有判斷）
    static func signupRowsHaveSummaryColumns(_ data: Data) -> Bool? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              let first = rows.first else { return nil }
        return summarySignupColumns.allSatisfy { first.keys.contains($0) }
    }

    private func noteSignupColumns(_ data: Data) {
        if let has = Self.signupRowsHaveSummaryColumns(data) { markSignupSummary(available: has) }
    }

    /// group_rides 請求（含摘要欄位降級）：`build(true)` 為含摘要欄位版本，`build(false)` 為舊 schema 版本
    private func sendRides(_ method: String, now: Date = Date(), prefer: String? = nil,
                           build: (Bool) throws -> (query: [URLQueryItem], body: Data?)) async throws -> Data {
        guard shouldIncludeRideSummary(now: now) else {
            let legacy = try build(false)
            return try await base.send(method, path: "group_rides", query: legacy.query, body: legacy.body, prefer: prefer)
        }
        let full = try build(true)
        do {
            let data = try await base.send(method, path: "group_rides", query: full.query, body: full.body, prefer: prefer)
            markRideSummary(available: true, now: now)
            return data
        } catch let error where Self.isMissingSummaryColumn(error, columns: Self.summaryRideColumns) {
            let legacy = try build(false)
            let data = try await base.send(method, path: "group_rides", query: legacy.query, body: legacy.body, prefer: prefer)
            markRideSummary(available: false, now: now)
            return data
        }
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
        // 建團回傳只取舊欄位：新團的摘要欄位必為 null，避免為了 select 選填欄位而讓建團失敗
        let data = try await base.send("POST", path: "group_rides",
                                       query: [URLQueryItem(name: "select", value: Self.selectColumns(includeSummary: false))],
                                       body: body,
                                       prefer: "return=representation")
        let rows: [GroupRide] = try base.decodeJSON(data)
        guard let row = rows.first else { throw TeamSupabaseError.decode("建團未回傳資料") }
        return row
    }

    /// 依團碼查未過期的團（不含 gpx_text）；查無回 nil
    func fetchRide(code: String) async throws -> GroupRide? {
        guard GroupRideCode.isValid(code) else { throw TeamSupabaseError.invalidInput("團碼須為 6 碼英數字") }
        let now = Date()
        let data = try await sendRides("GET", now: now) { include in
            (Self.rideByCodeQuery(code: code, now: now, includeSummary: include), nil)
        }
        let rows: [GroupRide] = try base.decodeJSON(data)
        return rows.first
    }

    func fetchRidesLed(by deviceId: String) async throws -> [GroupRide] {
        let now = Date()
        let data = try await sendRides("GET", now: now) { include in
            (Self.ridesLedQuery(deviceId: deviceId, now: now, includeSummary: include), nil)
        }
        return try base.decodeJSON(data)
    }

    /// 依 id 批次查；空集合直接回 []，不發出無效的 `in.()` 查詢
    func fetchRides(ids: [String]) async throws -> [GroupRide] {
        let unique = GroupRideListMerge.uniqueIds(ids.filter { !$0.isEmpty })
        guard !unique.isEmpty else { return [] }
        let now = Date()
        let data = try await sendRides("GET", now: now) { include in
            (Self.ridesByIdsQuery(ids: unique, now: now, includeSummary: include), nil)
        }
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
    static func rideUpdateQuery(rideId: String, expectedStatus: GroupRideStatus?,
                                includeSummary: Bool = true) -> [URLQueryItem] {
        var q = [
            URLQueryItem(name: "id", value: "eq.\(rideId)"),
        ]
        if let expectedStatus { q.append(URLQueryItem(name: "status", value: "eq.\(expectedStatus.rawValue)")) }
        q.append(URLQueryItem(name: "select", value: selectColumns(includeSummary: includeSummary)))
        return q
    }

    /// 更新團狀態 / 追蹤車隊碼（欄位限定 PATCH，不整列覆寫）。回傳 nil = 條件不成立（例如已不是 open）。
    /// patch 含 departed_at 等摘要欄位而伺服器尚未建立：降級重送不含摘要欄位（出發不因此失敗）。
    func updateRide(rideId: String, patch: GroupRideStatusPatch, expectedStatus: GroupRideStatus?) async throws -> GroupRide? {
        if let code = patch.trackingTeamCode, !GroupRideDepartRules.isValidTrackingCode(code) {
            throw TeamSupabaseError.invalidInput("追蹤車隊碼須為 4 位數字")
        }
        let data = try await sendRides("PATCH", prefer: "return=representation") { include in
            (Self.rideUpdateQuery(rideId: rideId, expectedStatus: expectedStatus, includeSummary: include),
             try self.base.encodeJSON(include ? patch : patch.withoutSummaryFields))
        }
        let rows: [GroupRide] = try base.decodeJSON(data)
        return rows.first
    }

    // MARK: Finish（團長結束約騎）

    /// 結束約騎 PATCH 的 query（樂觀鎖）：id + leader_device_id + status in (open, departed)
    static func finishRideQuery(rideId: String, leaderDeviceId: String, includeSummary: Bool = true) -> [URLQueryItem] {
        [
            URLQueryItem(name: "id", value: "eq.\(rideId)"),
            URLQueryItem(name: "leader_device_id", value: "eq.\(leaderDeviceId)"),
            URLQueryItem(name: "status", value: "in.(\(GroupRideStatus.open.rawValue),\(GroupRideStatus.departed.rawValue))"),
            URLQueryItem(name: "select", value: selectColumns(includeSummary: includeSummary)),
        ]
    }

    /// 團長結束約騎：status=finished + finished_at（欄位不存在時只寫 status）。
    /// 回傳 nil = 條件不成立（不是團長 / 已結束 / 已取消）。
    func finishRide(rideId: String, leaderDeviceId: String, now: Date = Date()) async throws -> GroupRide? {
        let patch = GroupRideStatusPatch.finish(at: now)
        let data = try await sendRides("PATCH", now: now, prefer: "return=representation") { include in
            (Self.finishRideQuery(rideId: rideId, leaderDeviceId: leaderDeviceId, includeSummary: include),
             try self.base.encodeJSON(include ? patch : patch.withoutSummaryFields))
        }
        let rows: [GroupRide] = try base.decodeJSON(data)
        return rows.first
    }

    // MARK: 完騎標記

    /// 完騎標記 PATCH 的 query：限定 ride_id / device_id / registered（已取消報名者不可標記）
    static func finishMarkQuery(rideId: String, deviceId: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "ride_id", value: "eq.\(rideId)"),
            URLQueryItem(name: "device_id", value: "eq.\(deviceId)"),
            URLQueryItem(name: "status", value: "eq.\(RideSignupStatus.registered.rawValue)"),
        ]
    }

    /// 標記 / 取消完騎（PATCH 只送四個摘要欄位 + updated_at）。回傳 nil = 沒有列被更新（對象已非 registered）。
    /// 欄位不存在：拋 `GroupRideSummaryFieldsUnavailableError`（無法降級，不假裝成功）。
    func setFinish(rideId: String, deviceId: String, payload: RideFinishPayload) async throws -> RideSignup? {
        let body = try base.encodeJSON(payload)
        let data: Data
        do {
            data = try await base.send("PATCH", path: "ride_signups",
                                       query: Self.finishMarkQuery(rideId: rideId, deviceId: deviceId),
                                       body: body,
                                       prefer: "return=representation")
        } catch let error where Self.isMissingSummaryColumn(error, columns: Self.summarySignupColumns) {
            markSignupSummary(available: false)
            throw GroupRideSummaryFieldsUnavailableError()
        }
        noteSignupColumns(data)
        let rows: [RideSignup] = try base.decodeJSON(data)
        return rows.first
    }

    /// 某團全部報名列（含已取消；騎完摘要用），依報名時間
    static func allSignupsQuery(rideId: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "ride_id", value: "eq.\(rideId)"),
            URLQueryItem(name: "order", value: "created_at.asc"),
        ]
    }

    func fetchAllSignups(rideId: String) async throws -> [RideSignup] {
        let data = try await base.send("GET", path: "ride_signups", query: Self.allSignupsQuery(rideId: rideId))
        noteSignupColumns(data)
        return try base.decodeJSON(data)
    }

    /// 出發用追蹤車隊（單次）：建在約騎同一個伺服器（本 client 的 base = 固定內建專案），
    /// purpose=ride、有效期由呼叫端給（出發起 12 小時）。撞號拋 409，由 controller 換碼重試。
    func createTrackingTeam(code: String, expiresAt: Date) async throws -> TeamRecord {
        try await base.createTeam(code: code, purpose: TeamPurpose.ride, expiresAt: expiresAt)
    }

    /// 某團報名中名單（依報名時間）
    func fetchSignups(rideId: String) async throws -> [RideSignup] {
        let data = try await base.send("GET", path: "ride_signups", query: Self.signupsQuery(rideId: rideId))
        noteSignupColumns(data)
        return try base.decodeJSON(data)
    }
}
