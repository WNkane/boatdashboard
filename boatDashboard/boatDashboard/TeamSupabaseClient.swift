import Foundation

// MARK: - 車隊追蹤：Supabase REST + Realtime（零第三方依賴）
//
// 為何不用 supabase-swift SDK：
// - 專案慣例為零第三方依賴；SPM 套件需改 project.pbxproj 並在 Xcode 解析，開發 VM 無 Xcode 無法驗證。
// - 功能面只需要少數 PostgREST 端點（teams / team_members / positions 的 CRUD）
//   與單一 Realtime channel（positions 的 postgres_changes），URLSession + URLSessionWebSocketTask 足以實作。
// - 代價：Phoenix 協定細節（join / heartbeat / 重連）需自行維護；Supabase 若改協定需跟進（見設計文件風險段）。

// MARK: - Config

/// Supabase 連線設定。讀取順序：UserDefaults（App 內貼上）→ Bundle 內 TeamSupabaseConfig.plist
/// → 內建預設（下方 builtIn，publishable key 為公開金鑰，可進版控）。
/// 注意：無登入模式下 RLS 僅做基本過期過濾與欄位約束，不是嚴格存取控制；知道代碼者可讀寫同隊資料。
struct TeamSupabaseConfig: Equatable {
    /// 內建預設專案（2026-12-24 換新加坡區新專案，舊專案在歐洲區已棄用）。publishable key 不是秘密；
    /// 切勿在此放 service_role / secret key。
    static let builtInURL = "https://bvzbquogprcfkidvthti.supabase.co"
    static let builtInPublishableKey = "sb_publishable_W-RDqxMiLGAwGDEBcUGTHg_A0ZQ9ycx"
    static let defaultsURLKey = "team_supabase_url"
    static let defaultsAnonKeyKey = "team_supabase_anon_key"
    static let plistName = "TeamSupabaseConfig"
    static let plistURLKey = "SUPABASE_URL"
    static let plistAnonKeyKey = "SUPABASE_ANON_KEY"

    let url: URL
    let anonKey: String

    /// 舊式 anon key 為 JWT（"eyJ" 開頭），可同時放在 Authorization: Bearer；
    /// 新式 publishable key（sb_publishable_…）不是 JWT，只放 apikey header。
    var isJWTKey: Bool { anonKey.hasPrefix("eyJ") }

    var host: String { url.host ?? url.absoluteString }

    // MARK: Validation

    /// 必須 https 且 host 非空；去頭尾空白與結尾斜線。
    static func validatedURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty,
              let comps = URLComponents(string: s),
              comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty,
              !host.contains(" ")
        else { return nil }
        return comps.url
    }

    static func validatedKey(_ raw: String) -> String? {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard k.count >= 20, !k.contains(" "), !k.uppercased().hasPrefix("YOUR_") else { return nil }
        return k
    }

    static func make(url rawURL: String?, anonKey rawKey: String?) -> TeamSupabaseConfig? {
        guard let rawURL, let rawKey,
              let url = validatedURL(rawURL),
              let key = validatedKey(rawKey) else { return nil }
        return TeamSupabaseConfig(url: url, anonKey: key)
    }

    // MARK: Resolve（純函式，可測）

    /// UserDefaults 值優先；任一不合法則改試 plist；都不合法回傳 nil。
    static func resolve(defaultsURL: String?, defaultsKey: String?,
                        plist: [String: Any]?) -> TeamSupabaseConfig? {
        if let c = make(url: defaultsURL, anonKey: defaultsKey) { return c }
        if let plist,
           let c = make(url: plist[plistURLKey] as? String, anonKey: plist[plistAnonKeyKey] as? String) {
            return c
        }
        return nil
    }

    /// 內建預設（常數合法，實務上不會是 nil）
    static var builtIn: TeamSupabaseConfig? {
        make(url: builtInURL, anonKey: builtInPublishableKey)
    }

    /// 設定來源（UI 顯示「內建 / 自訂」用）
    enum Source: Equatable {
        /// App 內貼上（UserDefaults 覆寫）
        case custom
        /// Bundle 內 TeamSupabaseConfig.plist
        case bundleFile
        /// 程式內建預設
        case builtIn

        var label: String {
            switch self {
            case .custom:     return "自訂伺服器"
            case .bundleFile: return "設定檔"
            case .builtIn:    return "內建伺服器"
            }
        }
    }

    /// 解析設定與其來源（純函式，可測）。順序：UserDefaults → plist → 內建。
    static func resolveWithSource(defaultsURL: String?, defaultsKey: String?,
                                  plist: [String: Any]?) -> (config: TeamSupabaseConfig, source: Source)? {
        if let c = make(url: defaultsURL, anonKey: defaultsKey) { return (c, .custom) }
        if let plist,
           let c = make(url: plist[plistURLKey] as? String, anonKey: plist[plistAnonKeyKey] as? String) {
            return (c, .bundleFile)
        }
        if let c = builtIn { return (c, .builtIn) }
        return nil
    }

    static func loadWithSource(defaults: UserDefaults = .standard,
                               bundle: Bundle = .main) -> (config: TeamSupabaseConfig, source: Source)? {
        resolveWithSource(defaultsURL: defaults.string(forKey: defaultsURLKey),
                          defaultsKey: defaults.string(forKey: defaultsAnonKeyKey),
                          plist: bundlePlist(bundle))
    }

    static func load(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> TeamSupabaseConfig? {
        loadWithSource(defaults: defaults, bundle: bundle)?.config
    }

    static func isConfigured(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> Bool {
        load(defaults: defaults, bundle: bundle) != nil
    }

    /// UserDefaults 是否有「合法」的 App 內覆寫（決定是否顯示「恢復內建設定」）
    static func hasUserOverride(defaults: UserDefaults = .standard) -> Bool {
        make(url: defaults.string(forKey: defaultsURLKey),
             anonKey: defaults.string(forKey: defaultsAnonKeyKey)) != nil
    }

    private static func bundlePlist(_ bundle: Bundle) -> [String: Any]? {
        guard let url = bundle.url(forResource: plistName, withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else { return nil }
        return obj as? [String: Any]
    }

    // MARK: Persist

    /// 驗證後寫入 UserDefaults；不合法回傳 nil 且不寫入。
    @discardableResult
    static func save(url: String, anonKey: String, defaults: UserDefaults = .standard) -> TeamSupabaseConfig? {
        guard let config = make(url: url, anonKey: anonKey) else { return nil }
        defaults.set(config.url.absoluteString, forKey: defaultsURLKey)
        defaults.set(config.anonKey, forKey: defaultsAnonKeyKey)
        return config
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsURLKey)
        defaults.removeObject(forKey: defaultsAnonKeyKey)
    }
}

// MARK: - Error

enum TeamSupabaseError: Error, Equatable, LocalizedError {
    case notConfigured
    case invalidInput(String)
    case http(status: Int, body: String)
    case network(String)
    case decode(String)

    /// PostgREST unique violation（代碼撞號）
    var isConflict: Bool {
        if case .http(let status, _) = self { return status == 409 }
        return false
    }

    /// 伺服器暫時無法服務：網路失敗，或閘道 / 服務層 5xx
    /// （502/503/504、Cloudflare 52x、Supabase 專案暫停 540 等）。呼叫端可降級為 BLE-only。
    /// 500 不列入：通常是 SQL / 函數錯誤，降級會掩蓋設定問題。
    var isServerUnavailable: Bool {
        switch self {
        case .network:
            return true
        case .http(let status, _):
            return (502...504).contains(status) || (520...599).contains(status)
        default:
            return false
        }
    }

    /// PostgREST 回 400 且訊息指向「欄位不存在」（PGRST204 / column … does not exist）：
    /// 伺服器尚未套用新 schema。
    var isMissingColumn: Bool {
        guard case .http(let status, let body) = self, status == 400 else { return false }
        let b = body.lowercased()
        return b.contains("pgrst204") || (b.contains("column") && (b.contains("does not exist") || b.contains("could not find")))
    }

    /// positions 尚未套用 hr_bpm / power_w migration（2026-12-24）。判定（皆須 4xx）：
    /// 1. 訊息點名 hr_bpm / power_w，且有錯誤碼 PGRST204 / 42703 或「does not exist / could not find」字樣 → true。
    /// 2. 訊息點名「其他」欄位（例如 'speed_kmh' column）→ false：降級 payload 仍含該欄位，重送也救不了。
    /// 3. 未點名任何欄位、但為 PGRST204 / 42703 的 schema cache 訊息 → true（舊版 PostgREST 不帶欄位名）。
    /// 其他 400（例如 check constraint 23514、型別錯誤）不算：降級無法修復，且會掩蓋真正問題。
    var isMissingPositionMetricsColumn: Bool {
        guard case .http(let status, let body) = self, (400..<500).contains(status) else { return false }
        let b = body.lowercased()
        let hasCode = b.contains("pgrst204") || b.contains("42703")
        if namesPositionMetricsColumn {
            return hasCode || b.contains("does not exist") || b.contains("could not find")
        }
        guard hasCode, b.contains("schema cache") else { return false }
        return Self.namedColumns(in: b).isEmpty
    }

    /// 4xx 錯誤訊息是否明確點名 hr_bpm / power_w（降級重送失敗時仍可據此記住伺服器不支援）
    var namesPositionMetricsColumn: Bool {
        guard case .http(let status, let body) = self, (400..<500).contains(status) else { return false }
        let b = body.lowercased()
        return TeamPosition.metricsColumnNames.contains { b.contains($0) }
    }

    /// 從 PostgREST / Postgres 錯誤訊息擷取被點名的欄位名（小寫）：
    /// PGRST204「the 'x' column of 'positions'」、42703「column "x" of relation」/「column x does not exist」。
    static func namedColumns(in lowercasedBody: String) -> [String] {
        let patterns = [
            #"\\?['"]([a-z0-9_]+)\\?['"]\s+column"#,
            #"column\s+\\?['"]([a-z0-9_.]+)\\?['"]"#,
        ]
        var names: [String] = []
        let ns = lowercasedBody as NSString
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in re.matches(in: lowercasedBody, range: NSRange(location: 0, length: ns.length))
            where m.numberOfRanges > 1 {
                let r = m.range(at: 1)
                if r.location != NSNotFound { names.append(ns.substring(with: r)) }
            }
        }
        return names
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未設定 Supabase"
        case .invalidInput(let msg):
            return msg
        case .http(let status, let body):
            switch status {
            case 401, 403: return "伺服器拒絕（\(status)）：金鑰錯誤或車隊已過期"
            case 404:      return "伺服器找不到資料表（\(status)）：請確認已執行建表 SQL"
            case 409:      return "資料衝突（409）"
            default:
                let snippet = body.prefix(120)
                return "伺服器錯誤（\(status)）\(snippet.isEmpty ? "" : "：\(snippet)")"
            }
        case .network(let msg):
            return "網路連線失敗：\(msg)"
        case .decode(let msg):
            return "伺服器回應格式錯誤：\(msg)"
        }
    }
}

// MARK: - REST Client

/// PostgREST 用戶端。所有方法 throws `TeamSupabaseError`，呼叫端轉為狀態訊息，不閃退。
/// 例外：請求所在 Task 被取消（或 URLSession 回報 cancelled）時拋出 `CancellationError`，呼叫端應靜默忽略。
final class TeamSupabaseClient {
    let config: TeamSupabaseConfig
    private let session: URLSession

    init(config: TeamSupabaseConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    // MARK: Teams

    /// 建立車隊 payload（純函式，可測）：只放非 nil 欄位，未傳教練參數時與舊版完全相同（只有 code）。
    static func createTeamPayload(code: String, coachDeviceId: String? = nil, coachNickname: String? = nil,
                                  purpose: String? = nil, expiresAt: Date? = nil) -> [String: String] {
        var payload = ["code": code]
        if let coachDeviceId { payload["coach_device_id"] = coachDeviceId }
        if let coachNickname { payload["coach_nickname"] = coachNickname }
        if let purpose { payload["purpose"] = purpose }
        if let expiresAt { payload["expires_at"] = TeamDateCoding.format(expiresAt) }
        return payload
    }

    /// 建立車隊。代碼撞號時拋出 `.http(409, …)`（`isConflict`），由呼叫端換代碼重試。
    ///
    /// 教練模式參數皆可選（預設 nil，既有呼叫 `createTeam(code:)` 行為不變）。
    /// 若帶了額外欄位而伺服器回 400 且疑似欄位不存在（尚未套用新 schema），
    /// `fallbackOnMissingColumn == true` 時退回只送 code 重試一次；教練模式應傳 false，
    /// 否則會建出沒有 coach_device_id 的隊伍，教練身分無從判斷。
    func createTeam(code: String,
                    coachDeviceId: String? = nil,
                    coachNickname: String? = nil,
                    purpose: String? = nil,
                    expiresAt: Date? = nil,
                    fallbackOnMissingColumn: Bool = true) async throws -> TeamRecord {
        guard TeamCode.isValid(code) else { throw TeamSupabaseError.invalidInput("代碼須為 4 位數字") }
        let payload = Self.createTeamPayload(code: code, coachDeviceId: coachDeviceId,
                                             coachNickname: coachNickname, purpose: purpose,
                                             expiresAt: expiresAt)
        do {
            return try await postTeam(payload)
        } catch let e as TeamSupabaseError where e.isMissingColumn && payload.count > 1 && fallbackOnMissingColumn {
            return try await postTeam(["code": code])
        }
    }

    private func postTeam(_ payload: [String: String]) async throws -> TeamRecord {
        let body = try encodeJSON(payload)
        let data = try await send("POST", path: "teams", body: body,
                                  prefer: "return=representation")
        let rows: [TeamRecord] = try decodeJSON(data)
        guard let team = rows.first else { throw TeamSupabaseError.decode("建立車隊未回傳資料") }
        return team
    }

    /// 依代碼查詢未過期車隊（RLS 已過濾過期列；此處再加 expires_at 條件雙重保險）
    func fetchTeam(code: String) async throws -> TeamRecord? {
        guard TeamCode.isValid(code) else { throw TeamSupabaseError.invalidInput("代碼須為 4 位數字") }
        let data = try await send("GET", path: "teams", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "code", value: "eq.\(code)"),
            URLQueryItem(name: "expires_at", value: "gt.\(TeamDateCoding.format(Date()))"),
            URLQueryItem(name: "limit", value: "1"),
        ])
        let rows: [TeamRecord] = try decodeJSON(data)
        return rows.first
    }

    /// 呼叫資料庫清理函數（best-effort；免費方案無 pg_cron 時由 App 建立車隊前順手清理）
    func cleanupExpired() async throws {
        _ = try await send("POST", path: "rpc/cleanup_expired_teams", body: Data("{}".utf8))
    }

    // MARK: Members

    /// 加入車隊（upsert on_conflict team_id,device_id；重複加入只更新暱稱與 last_seen_at）
    @discardableResult
    func joinTeam(teamId: String, deviceId: String, nickname: String) async throws -> TeamMember {
        let member = TeamMember(teamId: teamId, deviceId: deviceId, nickname: nickname, lastSeenAt: Date())
        let body = try encodeJSON(member)
        let data = try await send("POST", path: "team_members",
                                  query: [URLQueryItem(name: "on_conflict", value: "team_id,device_id")],
                                  body: body,
                                  prefer: "resolution=merge-duplicates,return=representation")
        let rows: [TeamMember] = try decodeJSON(data)
        return rows.first ?? member
    }

    func fetchMembers(teamId: String) async throws -> [TeamMember] {
        let data = try await send("GET", path: "team_members", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
            URLQueryItem(name: "order", value: "joined_at.asc"),
        ])
        return try decodeJSON(data)
    }

    // MARK: Positions

    /// select=*（刻意不列欄位）：伺服器未套用 hr_bpm / power_w migration 時，
    /// 指定新欄位的 select 會回 400；用 * 則新舊 schema 都能查，缺欄位由 TeamPosition 解碼為 nil。
    func fetchPositions(teamId: String) async throws -> [TeamPosition] {
        let data = try await send("GET", path: "positions", query: [
            URLQueryItem(name: "select", value: "*"),
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
            // 30 分鐘未更新不顯示（RLS 不做此過濾，避免 upsert 衝突列 SELECT 檢查誤擋重新共享）
            URLQueryItem(name: "updated_at", value: "gt.\(TeamDateCoding.format(Date().addingTimeInterval(-1800)))"),
        ])
        return try decodeJSON(data)
    }

    /// 上傳 / 覆寫自己的最新位置（一人一列）。
    /// `includeMetrics == false`：送降級 payload（不含 hr_bpm / power_w，與舊版相同），
    /// 供伺服器尚未套用 migration 時使用。降級判斷與重送由呼叫端（控制器）負責，見 `isMissingPositionMetricsColumn`。
    func upsertPosition(_ position: TeamPosition, includeMetrics: Bool = true) async throws {
        guard position.coordinate.isValid else { throw TeamSupabaseError.invalidInput("座標不合法") }
        var p = position
        if p.updatedAt == nil { p.updatedAt = Date() }
        let body: Data
        if includeMetrics {
            body = try encodeJSON(p)
        } else {
            body = try encodeJSON(p.legacyPayload)
        }
        _ = try await send("POST", path: "positions",
                           query: [URLQueryItem(name: "on_conflict", value: "team_id,device_id")],
                           body: body,
                           prefer: "resolution=merge-duplicates,return=minimal")
    }

    func deleteMyPosition(teamId: String, deviceId: String) async throws {
        _ = try await send("DELETE", path: "positions", query: [
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
            URLQueryItem(name: "device_id", value: "eq.\(deviceId)"),
        ])
    }

    /// 離隊：先刪位置再刪成員（任一失敗即拋出）。
    /// 刪除是「嘗試」：斷網 / 伺服器錯誤時資料仍留在伺服器，只能靠過期過濾（約 30 分鐘後不再顯示）
    /// 與清理函數執行時移除，App 端無法保證即時刪除。
    func leaveTeam(teamId: String, deviceId: String) async throws {
        try await deleteMyPosition(teamId: teamId, deviceId: deviceId)
        _ = try await send("DELETE", path: "team_members", query: [
            URLQueryItem(name: "team_id", value: "eq.\(teamId)"),
            URLQueryItem(name: "device_id", value: "eq.\(deviceId)"),
        ])
    }

    // MARK: Request plumbing

    /// 組 request（獨立出來方便測試 header）
    func makeRequest(_ method: String, path: String, query: [URLQueryItem] = [],
                     body: Data? = nil, prefer: String? = nil) throws -> URLRequest {
        let base = config.url.appendingPathComponent("rest/v1").appendingPathComponent(path)
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw TeamSupabaseError.invalidInput("URL 組合失敗")
        }
        if !query.isEmpty { comps.queryItems = query }
        // URLComponents 不會編碼 "+"；PostgREST 會把 "+" 當空白，時間字串一律用 Z 結尾不含 "+"，此處再保險替換
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = comps.url else { throw TeamSupabaseError.invalidInput("URL 組合失敗") }

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        if config.isJWTKey {
            req.setValue("Bearer \(config.anonKey)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let prefer { req.setValue(prefer, forHTTPHeaderField: "Prefer") }
        req.httpBody = body
        return req
    }

    /// internal：CoachSupabaseClient 共用同一套 header / 錯誤轉換，不另寫一份 plumbing。
    func send(_ method: String, path: String, query: [URLQueryItem] = [],
              body: Data? = nil, prefer: String? = nil) async throws -> Data {
        let req = try makeRequest(method, path: path, query: query, body: body, prefer: prefer)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            throw TeamSupabaseError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TeamSupabaseError.network("非 HTTP 回應")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw TeamSupabaseError.http(status: http.statusCode,
                                         body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        do { return try JSONEncoder().encode(value) }
        catch { throw TeamSupabaseError.invalidInput("資料編碼失敗：\(error.localizedDescription)") }
    }

    func decodeJSON<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw TeamSupabaseError.decode(error.localizedDescription) }
    }
}

// MARK: - 位置上傳（含 hr_bpm / power_w 未 migration 降級）

/// 單筆位置上傳 + 降級重送（無狀態；是否已降級由呼叫端記住後傳入 `includeMetrics`）。
///
/// - `includeMetrics == false`：只送舊版 payload，一次請求。
/// - `includeMetrics == true`：先送含新欄位的 payload；若回 `isMissingPositionMetricsColumn`，
///   檢查取消後以舊版 payload 重送「一次」（不迴圈）。
///   - 重送成功 → `Outcome(includedMetrics: false, detectedServerUnsupported: true)`，呼叫端此時才記住降級。
///   - 重送失敗 → 拋 `DegradedResendError`；第一次錯誤明確點名 hr_bpm / power_w 時
///     `serverUnsupportedConfirmed == true`（例如重送時剛好斷網，仍應記住降級）。
/// - 取消：一律拋 `CancellationError`。
enum TeamPositionUploader {
    struct Outcome: Equatable {
        /// 成功送出的 payload 是否含 hr_bpm / power_w
        var includedMetrics: Bool
        /// 本次確認伺服器缺 hr_bpm / power_w 欄位（呼叫端應記住降級）
        var detectedServerUnsupported: Bool
    }

    struct DegradedResendError: Error {
        /// 降級重送本身的錯誤
        var underlying: Error
        /// 第一次錯誤已明確點名 hr_bpm / power_w：即使重送失敗也應記住降級
        var serverUnsupportedConfirmed: Bool
    }

    static func upload(_ position: TeamPosition, includeMetrics: Bool,
                       client: TeamSupabaseClient) async throws -> Outcome {
        guard includeMetrics else {
            try await client.upsertPosition(position, includeMetrics: false)
            return Outcome(includedMetrics: false, detectedServerUnsupported: false)
        }
        do {
            try await client.upsertPosition(position, includeMetrics: true)
            return Outcome(includedMetrics: true, detectedServerUnsupported: false)
        } catch let first as TeamSupabaseError where first.isMissingPositionMetricsColumn {
            // 停止共享 / 離隊後不可再送降級重送（否則 DELETE 之後位置可能被寫回）
            try Task.checkCancellation()
            do {
                try await client.upsertPosition(position, includeMetrics: false)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DegradedResendError(underlying: error,
                                          serverUnsupportedConfirmed: first.namesPositionMetricsColumn)
            }
            return Outcome(includedMetrics: false, detectedServerUnsupported: true)
        }
    }
}

// MARK: - Realtime Protocol（Phoenix vsn 1.0.0，純函式）

enum TeamRealtimeEvent: Equatable {
    case upsert(TeamPosition)
    /// DELETE 事件在 RLS + replica identity full 下 old record 只保證含主鍵（team_id, device_id）；
    /// 且 Supabase 的 DELETE 事件不套用 filter，可能收到其他車隊的刪除，需由呼叫端比對 team_id。
    case delete(teamId: String?, deviceId: String)
}

enum TeamRealtimeProtocol {
    static let heartbeatInterval: TimeInterval = 25
    static let maxBackoff: TimeInterval = 60

    static func topic(teamId: String) -> String {
        "realtime:public:positions:team_id=eq.\(teamId)"
    }

    static func websocketURL(config: TeamSupabaseConfig) -> URL? {
        guard var comps = URLComponents(url: config.url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "wss"
        comps.path = "/realtime/v1/websocket"
        comps.queryItems = [URLQueryItem(name: "apikey", value: config.anonKey),
                            URLQueryItem(name: "vsn", value: "1.0.0")]
        return comps.url
    }

    /// 指數退避：attempt 0 → 1 秒、1 → 2、2 → 4 … 上限 60 秒
    static func backoffDelay(attempt: Int) -> TimeInterval {
        let a = max(0, min(attempt, 10))
        return min(maxBackoff, pow(2, Double(a)))
    }

    static func joinMessage(teamId: String, ref: String, accessToken: String?) -> Data {
        var payload: [String: Any] = [
            "config": [
                "broadcast": ["self": false],
                "presence": ["key": ""],
                "postgres_changes": [[
                    "event": "*",
                    "schema": "public",
                    "table": "positions",
                    "filter": "team_id=eq.\(teamId)",
                ]],
            ] as [String: Any],
        ]
        if let accessToken { payload["access_token"] = accessToken }
        let msg: [String: Any] = [
            "topic": topic(teamId: teamId),
            "event": "phx_join",
            "payload": payload,
            "ref": ref,
            "join_ref": ref,
        ]
        return (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
    }

    static func heartbeatMessage(ref: String) -> Data {
        let msg: [String: Any] = ["topic": "phoenix", "event": "heartbeat", "payload": [String: Any](), "ref": ref]
        return (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
    }

    static func leaveMessage(teamId: String, ref: String) -> Data {
        let msg: [String: Any] = ["topic": topic(teamId: teamId), "event": "phx_leave",
                                  "payload": [String: Any](), "ref": ref]
        return (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
    }

    /// 伺服器端關閉 / 錯誤了「我們的 channel」（phx_error / phx_close，topic 非 "phoenix"）。
    /// 此時 socket 可能仍連著但已收不到資料，需重新 join（由 client 走退避重連）。
    static func isChannelTerminated(_ data: Data) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = root["event"] as? String,
              event == "phx_error" || event == "phx_close"
        else { return false }
        return (root["topic"] as? String) != "phoenix"
    }

    /// 連線穩定超過此秒數後斷線，退避次數才歸零（避免「join 成功→立刻 phx_error」的 1 秒重連風暴）
    static let stableConnectionSeconds: TimeInterval = 30
}

/// 解析 Realtime 訊息。支援兩種 payload 格式：
/// - 新版：payload.data = { type | eventType, record | new, old_record | old }
/// - 舊版：payload = { type, record, old_record }
enum TeamRealtimeMessageParser {

    /// INSERT / UPDATE → TeamPosition；其餘（DELETE、heartbeat 回覆、系統訊息、格式錯誤）→ nil
    static func parse(_ data: Data) -> TeamPosition? {
        if case .upsert(let p) = parseEvent(data) { return p }
        return nil
    }

    static func parseEvent(_ data: Data) -> TeamRealtimeEvent? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (root["event"] as? String) == "postgres_changes",
              let payload = root["payload"] as? [String: Any]
        else { return nil }
        let body = (payload["data"] as? [String: Any]) ?? payload

        let type = ((body["eventType"] as? String) ?? (body["type"] as? String))?.uppercased()
        switch type {
        case "INSERT", "UPDATE":
            guard let record = (body["record"] as? [String: Any]) ?? (body["new"] as? [String: Any]),
                  let recordData = try? JSONSerialization.data(withJSONObject: record),
                  let position = try? JSONDecoder().decode(TeamPosition.self, from: recordData)
            else { return nil }
            return .upsert(position)
        case "DELETE":
            guard let old = (body["old_record"] as? [String: Any]) ?? (body["old"] as? [String: Any]),
                  let deviceId = old["device_id"] as? String
            else { return nil }
            return .delete(teamId: old["team_id"] as? String, deviceId: deviceId)
        default:
            return nil
        }
    }

    /// phx_reply / phx_error / system 錯誤訊息 → 使用者可讀描述；正常訊息回傳 nil
    static func errorDescription(_ data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = root["event"] as? String else { return nil }
        let payload = root["payload"] as? [String: Any]
        switch event {
        case "phx_error":
            return "即時連線錯誤"
        case "phx_reply":
            guard (payload?["status"] as? String) == "error" else { return nil }
            let reason = (payload?["response"] as? [String: Any])?["reason"] as? String
            return "即時訂閱失敗" + (reason.map { "：\($0)" } ?? "")
        case "system":
            guard (payload?["status"] as? String) == "error" else { return nil }
            return "即時訂閱錯誤" + ((payload?["message"] as? String).map { "：\($0)" } ?? "")
        default:
            return nil
        }
    }
}

// MARK: - Realtime Client

/// 單一 positions channel 的 Realtime 連線。主執行緒專用；斷線指數退避重連（上限 60 秒），`stop()` 後不再重連。
///
/// 重連觸發：socket receive / send 失敗，或伺服器對本 channel 送 phx_error / phx_close。
/// 防風暴：同一連線世代只會排一次重連（排程時世代 +1，舊回呼一律忽略）；
/// 退避次數只在「上次 join 成功且穩定 ≥ 30 秒」後斷線才歸零。
@MainActor
final class TeamRealtimeClient {
    var onEvent: ((TeamRealtimeEvent) -> Void)?
    var onStatus: ((String) -> Void)?
    /// 斷線重連後重新 join 成功時呼叫；斷線期間的變更不會補送，呼叫端應補拉一次完整資料。
    var onReconnected: (() -> Void)?

    /// 本連線 join 成功的時間（nil = 尚未 join 成功）
    private var joinedAt: Date?
    /// 曾經斷線，下次 join 成功時需通知 onReconnected
    private var needsResync = false

    private let config: TeamSupabaseConfig
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var heartbeatTimer: Timer?
    private var reconnectTask: Task<Void, Never>?
    private var teamId: String?
    private var attempt = 0
    private var ref = 0
    /// 每次連線遞增；舊 socket 的回呼比對不符即忽略
    private var generation = 0
    private(set) var isStopped = true

    init(config: TeamSupabaseConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    func start(teamId: String) {
        stop()
        self.teamId = teamId
        isStopped = false
        attempt = 0
        needsResync = false
        joinedAt = nil
        connect()
    }

    func stop() {
        isStopped = true
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        joinedAt = nil
        needsResync = false
        if let task, let teamId {
            // Phoenix 以文字 frame 傳 JSON（best-effort；隨即關閉 socket，伺服器也會因斷線釋放 channel）
            let text = String(data: TeamRealtimeProtocol.leaveMessage(teamId: teamId, ref: nextRef()),
                              encoding: .utf8) ?? "{}"
            task.send(.string(text)) { _ in }
        }
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        generation += 1
    }

    // MARK: Private

    private func nextRef() -> String {
        ref += 1
        return String(ref)
    }

    private func connect() {
        guard !isStopped, let teamId,
              let url = TeamRealtimeProtocol.websocketURL(config: config) else { return }
        generation += 1
        let gen = generation
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()

        let join = TeamRealtimeProtocol.joinMessage(teamId: teamId, ref: nextRef(),
                                                    accessToken: config.isJWTKey ? config.anonKey : nil)
        send(join, generation: gen)
        receive(generation: gen)

        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: TeamRealtimeProtocol.heartbeatInterval,
                                              repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, gen == self.generation, !self.isStopped else { return }
                self.send(TeamRealtimeProtocol.heartbeatMessage(ref: self.nextRef()), generation: gen)
            }
        }
    }

    private func send(_ data: Data, generation gen: Int) {
        // Phoenix 以文字 frame 傳 JSON
        let text = String(data: data, encoding: .utf8) ?? "{}"
        task?.send(.string(text)) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.scheduleReconnect(reason: error.localizedDescription)
            }
        }
    }

    private func receive(generation gen: Int) {
        task?.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation, !self.isStopped else { return }
                switch result {
                case .success(let message):
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d):   data = d
                    @unknown default:    data = Data()
                    }
                    self.handle(data)
                    self.receive(generation: gen)
                case .failure(let error):
                    self.scheduleReconnect(reason: error.localizedDescription)
                }
            }
        }
    }

    private func handle(_ data: Data) {
        if let event = TeamRealtimeMessageParser.parseEvent(data) {
            onEvent?(event)
            return
        }
        // channel 被伺服器關閉 / 錯誤：socket 可能還活著但已不會再收到資料 → 走退避重連
        if TeamRealtimeProtocol.isChannelTerminated(data) {
            scheduleReconnect(reason: TeamRealtimeMessageParser.errorDescription(data) ?? "即時頻道已關閉")
            return
        }
        if let err = TeamRealtimeMessageParser.errorDescription(data) {
            onStatus?(err)
            return
        }
        // 訂閱成功（phx_reply ok，非 heartbeat 回覆）：記錄 join 時間；退避次數待連線穩定後才歸零
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           (root["event"] as? String) == "phx_reply",
           ((root["payload"] as? [String: Any])?["status"] as? String) == "ok",
           (root["topic"] as? String) != "phoenix",
           joinedAt == nil {
            joinedAt = Date()
            if needsResync {
                needsResync = false
                onStatus?("即時連線已恢復")
                onReconnected?()
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard !isStopped else { return }
        // 同一世代只排一次（receive 失敗、send 失敗、phx_error 可能接連到達）
        guard reconnectTask == nil else { return }
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        self.task?.cancel(with: .abnormalClosure, reason: nil)
        self.task = nil
        generation += 1
        needsResync = true
        if let joinedAt, Date().timeIntervalSince(joinedAt) >= TeamRealtimeProtocol.stableConnectionSeconds {
            attempt = 0
        }
        joinedAt = nil

        let delay = TeamRealtimeProtocol.backoffDelay(attempt: attempt)
        attempt += 1
        onStatus?("即時連線中斷，\(Int(delay)) 秒後重連")
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isStopped else { return }
            self.reconnectTask = nil
            self.connect()
        }
    }
}
