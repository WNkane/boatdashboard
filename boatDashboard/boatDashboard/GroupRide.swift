import Foundation

// MARK: - 約騎模式：純邏輯 + 模型（Foundation only，可單元測試）
//
// ── 身分與權限 ────────────────────────────────────────────────────────────
// - 與隊友追蹤 / 教練模式共用裝置身分（UserDefaults `team_device_id` / `team_nickname`），不需登入。
// - 團長 ＝ 建立該團的裝置：`group_rides.leader_device_id == 本機 deviceId`（用戶端自報，非驗證身分）。
// - 風險（已知）：知道 6 碼團碼的人可以查看該團資訊與報名名單（暱稱），團碼只應分享給信任的人。
//
// ── 未知值容錯策略 ────────────────────────────────────────────────────────
// - 強度（intensity）：未知 / 缺值 → fallback `.steady`（只影響顯示，不影響任何權限判斷）。
// - 團狀態（status）：未知值保留 rawValue 為 `.unknown(raw)`，**不 fallback 成 open**：
//   伺服器若新增狀態（例如暫停），舊版 App 不可誤判為可報名；未知狀態一律不允許報名 / 取消 / 點名 / 出發。
// - 報名狀態（ride_signups.status）：同上，未知值為 `.unknown(raw)`，視為「未報名」但也不可重新報名覆寫。
//
// ── 欄位名稱 ─────────────────────────────────────────────────────────────
// 欄位名集中在 GroupRide.CodingKeys / RideSignup.CodingKeys / NewGroupRidePayload.CodingKeys，
// GroupRideSupabaseClient.rideColumns 由 GroupRide.CodingKeys 組成（select 不可含資料表不存在的欄位，否則 400）。
// 騎完摘要欄位（departed_at / finished_at）為選填：伺服器回欄位不存在時 client 改用 legacyRideColumns 重查。
// group_rides 無 updated_at；距離 / 爬升欄位為 distance_m / elevation_gain_m。

// MARK: - 強度分級

enum GroupRideIntensity: String, CaseIterable, Identifiable, Hashable {
    case leisure
    case steady
    case hard
    case race

    var id: String { rawValue }

    /// 未知值 / 缺值時的顯示預設
    static let fallback: GroupRideIntensity = .steady

    /// 伺服器字串解析（去空白、不分大小寫）；未知或 nil → `.steady`
    static func parse(_ raw: String?) -> GroupRideIntensity {
        guard let raw else { return fallback }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return GroupRideIntensity(rawValue: key) ?? fallback
    }

    var displayName: String {
        switch self {
        case .leisure: return "休閒"
        case .steady:  return "穩定"
        case .hard:    return "強力"
        case .race:    return "競速"
        }
    }

    /// 一句說明（均速為平路參考，實際依路線、風向與團員狀況調整）
    var summary: String {
        switch self {
        case .leisure: return "邊騎邊聊、會停下休息，平路均速約 20–25 km/h"
        case .steady:  return "穩定巡航、輪流破風，平路均速約 25–30 km/h"
        case .hard:    return "持續偏喘、爬坡不等人太久，平路均速約 30–35 km/h"
        case .race:    return "比賽強度、不保證等人，平路均速 35 km/h 以上"
        }
    }
}

// MARK: - 團狀態 / 報名狀態

enum GroupRideStatus: Hashable {
    case open
    case departed
    case finished
    case cancelled
    /// 伺服器回傳本版本不認得的值（保留原字串，見檔頭容錯策略）
    case unknown(String)

    init(raw: String?) {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "open":      self = .open
        case "departed":  self = .departed
        case "finished":  self = .finished
        case "cancelled": self = .cancelled
        default:          self = .unknown(raw ?? "")
        }
    }

    var rawValue: String {
        switch self {
        case .open:           return "open"
        case .departed:       return "departed"
        case .finished:       return "finished"
        case .cancelled:      return "cancelled"
        case .unknown(let s): return s
        }
    }

    var displayName: String {
        switch self {
        case .open:      return "報名中"
        case .departed:  return "已出發"
        case .finished:  return "已結束"
        case .cancelled: return "已取消"
        case .unknown:   return "狀態未知"
        }
    }
}

enum RideSignupStatus: Hashable {
    case registered
    case cancelled
    case unknown(String)

    init(raw: String?) {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "registered": self = .registered
        case "cancelled":  self = .cancelled
        default:           self = .unknown(raw ?? "")
        }
    }

    var rawValue: String {
        switch self {
        case .registered:     return "registered"
        case .cancelled:      return "cancelled"
        case .unknown(let s): return s
        }
    }
}

// MARK: - 團碼（6 碼，避開易混淆字元 I / L / O / 0 / 1）

enum GroupRideCode {
    static let length = 6
    /// 與 SQL check 一致的字元集（31 字）
    static let alphabetString = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
    static let alphabet: [Character] = Array(alphabetString)
    private static let allowedScalars = Set(alphabetString.unicodeScalars)

    /// 產生團碼。`randomIndex(n)` 應回傳 0..<n 的整數；超出範圍時取絕對值對 n 取餘數（測試可注入固定序列）。
    static func generate(randomIndex: (Int) -> Int = { Int.random(in: 0..<$0) }) -> String {
        let n = alphabet.count
        var out = ""
        for _ in 0..<length {
            let raw = randomIndex(n)
            out.append(alphabet[Int(raw.magnitude % UInt(n))])
        }
        return out
    }

    /// 恰 6 字、全部屬於字元集（不接受小寫；請先 `normalized`）
    static func isValid(_ code: String) -> Bool {
        let scalars = code.unicodeScalars
        guard scalars.count == length else { return false }
        return scalars.allSatisfy { allowedScalars.contains($0) }
    }

    /// 去除所有空白 / 換行並轉大寫（容忍「ab c23x」、尾端換行）
    static func normalized(_ raw: String) -> String {
        let stripped = String(raw.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(Character.init))
        return stripped.uppercased()
    }
}

// MARK: - QR / Deep link payload（本階段只做組裝與解析，不接 UI）

enum GroupRideLink: Equatable {
    case ride(code: String)
    case checkin(code: String, deviceId: String)

    static let scheme = "bonkfree"
    static let rideHost = "ride"
    static let checkinHost = "checkin"
    /// 分享落地頁（Supabase Edge Function），與內建伺服器同一專案
    static let landingPath = "/functions/v1/ride"
    static var landingBaseURL: URL? {
        URL(string: TeamSupabaseConfig.builtInURL + landingPath)
    }

    /// device_id 長度上限（UUID 為 36 字，保留餘裕）
    static let maxDeviceIdLength = 64

    /// device_id 寬鬆驗證：非空、≤ 64 字、不含空白 / 換行 / 控制字元 / 斜線 / ? / #
    static func isValidDeviceId(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        guard !scalars.isEmpty, scalars.count <= maxDeviceIdLength else { return false }
        let banned = CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/?#\\"))
        return !scalars.contains { banned.contains($0) }
    }

    // MARK: 組裝

    /// `bonkfree://ride/CODE`；團碼不合法回 nil
    static func rideURL(code: String) -> URL? {
        guard GroupRideCode.isValid(code) else { return nil }
        return URL(string: "\(scheme)://\(rideHost)/\(code)")
    }

    /// `bonkfree://checkin/CODE/DEVICE_ID`；任一不合法回 nil。device_id 做 path percent-encoding。
    static func checkinURL(code: String, deviceId: String) -> URL? {
        guard GroupRideCode.isValid(code), isValidDeviceId(deviceId),
              let encoded = deviceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        else { return nil }
        return URL(string: "\(scheme)://\(checkinHost)/\(code)/\(encoded)")
    }

    /// `https://<builtin>/functions/v1/ride?code=CODE`；團碼不合法回 nil
    static func landingURL(code: String) -> URL? {
        guard GroupRideCode.isValid(code), let base = landingBaseURL,
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [URLQueryItem(name: "code", value: code)]
        return comps.url
    }

    var url: URL? {
        switch self {
        case .ride(let code):               return Self.rideURL(code: code)
        case .checkin(let code, let id):    return Self.checkinURL(code: code, deviceId: id)
        }
    }

    // MARK: 解析（非法格式一律回 nil，不 crash）

    static func parse(_ string: String) -> GroupRideLink? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return parse(url: url)
    }

    static func parse(url: URL) -> GroupRideLink? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased() else { return nil }
        switch scheme {
        case Self.scheme:
            return parseAppLink(comps)
        case "https":
            return parseLanding(comps)
        default:
            return nil
        }
    }

    /// URL 內團碼：只把 ASCII a–z 轉大寫後驗證，**不去除任何空白 / 換行**（`AB%20C234`、`AB%0AC234` 非法）。
    /// 不用 `String.uppercased()`：`ß` → `SS` 這類展開會讓非法輸入湊成合法團碼。
    /// （使用者手動輸入的團碼仍走 `GroupRideCode.normalized`，容忍空白。）
    static func linkCode(_ raw: String) -> String? {
        var out = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            if (97...122).contains(s.value), let up = Unicode.Scalar(s.value - 32) {
                out.append(up)
            } else {
                out.append(s)
            }
        }
        let code = String(out)
        return GroupRideCode.isValid(code) ? code : nil
    }

    /// 切 path 段：去「單一」前導 `/` 與至多一個尾端 `/`，以 percentEncodedPath 切段（避免 %2F 解碼後被當分段），
    /// 不省略空段，任一段為空或無法解碼即非法（`bonkfree://ride//ABC234`、`/ABC234//` 非法）。
    static func pathSegments(_ percentEncodedPath: String) -> [String]? {
        guard percentEncodedPath.hasPrefix("/") else { return nil }
        var path = Substring(percentEncodedPath.dropFirst())
        if path.hasSuffix("/") { path = path.dropLast() }
        let raw = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !raw.contains(where: { $0.isEmpty }) else { return nil }
        let decoded = raw.compactMap { String($0).removingPercentEncoding }
        guard decoded.count == raw.count, !decoded.contains(where: { $0.isEmpty }) else { return nil }
        return decoded
    }

    private static func parseAppLink(_ comps: URLComponents) -> GroupRideLink? {
        guard comps.port == nil, comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(),
              let decoded = pathSegments(comps.percentEncodedPath) else { return nil }
        switch host {
        case rideHost:
            guard decoded.count == 1, let code = linkCode(decoded[0]) else { return nil }
            return .ride(code: code)
        case checkinHost:
            guard decoded.count == 2, let code = linkCode(decoded[0]) else { return nil }
            let deviceId = decoded[1]
            guard isValidDeviceId(deviceId) else { return nil }
            return .checkin(code: code, deviceId: deviceId)
        default:
            return nil
        }
    }

    private static func parseLanding(_ comps: URLComponents) -> GroupRideLink? {
        guard let base = landingBaseURL, let expectedHost = base.host?.lowercased(),
              comps.host?.lowercased() == expectedHost,
              comps.port == nil, comps.user == nil, comps.password == nil else { return nil }
        var path = comps.path
        // 容忍至多一個尾端斜線（與 app link 規則一致）
        if path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard path == landingPath else { return nil }
        let codes = (comps.queryItems ?? []).filter { $0.name == "code" }
        guard codes.count == 1, let raw = codes[0].value, let code = linkCode(raw) else { return nil }
        return .ride(code: code)
    }
}

// MARK: - Models（對齊 Supabase 欄位，snake_case）

/// public.group_rides（列表 / 詳情用；刻意不含 gpx_text，見 GroupRideSupabaseClient.rideColumns）
/// 欄位對齊 SQL schema：group_rides **沒有 updated_at**；距離 / 爬升欄位為 distance_m / elevation_gain_m。
struct GroupRide: Decodable, Hashable, Identifiable {
    var id: String
    var code: String
    var title: String
    /// 缺值 / 格式錯誤為 nil（顯示「時間未定」，排序置後）
    var startAt: Date?
    var meetingPoint: String?
    /// 集合點座標（選填；缺值 / 非有限 / 超出經緯度範圍為 nil）
    var meetingLat: Double?
    var meetingLng: Double?
    var intensity: GroupRideIntensity
    var notes: String?
    var gpxName: String?
    /// distance_m（公尺）
    var distanceMeters: Double?
    /// elevation_gain_m（公尺）
    var ascentMeters: Double?
    var leaderDeviceId: String
    var leaderNickname: String?
    /// 出發後綁定的隊友追蹤 4 碼隊伍代碼（SQL check ^[0-9]{4}$）
    var trackingTeamCode: String?
    var status: GroupRideStatus
    var expiresAt: Date?
    var createdAt: Date?
    /// 出發時間（騎完摘要欄位；伺服器未套用增量 SQL 時為 nil）
    var departedAt: Date?
    /// 團長結束約騎時間（騎完摘要欄位；同上）
    var finishedAt: Date?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, code, title
        case startAt = "start_at"
        case meetingPoint = "meeting_point"
        case meetingLat = "meeting_lat"
        case meetingLng = "meeting_lng"
        case intensity
        case notes
        case gpxName = "gpx_name"
        case distanceMeters = "distance_m"
        case ascentMeters = "elevation_gain_m"
        case leaderDeviceId = "leader_device_id"
        case leaderNickname = "leader_nickname"
        case trackingTeamCode = "tracking_team_code"
        case status
        case expiresAt = "expires_at"
        case createdAt = "created_at"
        // 騎完摘要（增量 SQL）欄位：select 時為選填，見 GroupRideSupabaseClient.summaryRideColumns
        case departedAt = "departed_at"
        case finishedAt = "finished_at"
    }

    /// 騎完摘要的選填欄位（伺服器可能尚未建立；查詢遇欄位不存在時移除重查）
    static let summaryCodingKeys: [CodingKeys] = [.departedAt, .finishedAt]

    init(id: String, code: String, title: String, startAt: Date? = nil, meetingPoint: String? = nil,
         meetingLat: Double? = nil, meetingLng: Double? = nil,
         intensity: GroupRideIntensity = .steady, notes: String? = nil, gpxName: String? = nil,
         distanceMeters: Double? = nil, ascentMeters: Double? = nil, leaderDeviceId: String,
         leaderNickname: String? = nil, trackingTeamCode: String? = nil,
         status: GroupRideStatus = .open, expiresAt: Date? = nil, createdAt: Date? = nil,
         departedAt: Date? = nil, finishedAt: Date? = nil) {
        self.id = id; self.code = code; self.title = title; self.startAt = startAt
        self.meetingPoint = meetingPoint; self.meetingLat = meetingLat; self.meetingLng = meetingLng
        self.intensity = intensity; self.notes = notes
        self.gpxName = gpxName; self.distanceMeters = distanceMeters; self.ascentMeters = ascentMeters
        self.leaderDeviceId = leaderDeviceId; self.leaderNickname = leaderNickname
        self.trackingTeamCode = trackingTeamCode; self.status = status
        self.expiresAt = expiresAt; self.createdAt = createdAt
        self.departedAt = departedAt; self.finishedAt = finishedAt
    }

    /// id / code 為必要欄位；其餘缺值、null、型別異常皆容錯，不讓整批列解碼失敗
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        code = try c.decode(String.self, forKey: .code)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        startAt = c.decodeDateIfPresent(forKey: .startAt)
        meetingPoint = Self.nonEmpty(try? c.decodeIfPresent(String.self, forKey: .meetingPoint))
        meetingLat = Self.inRange(try? c.decodeLenientDoubleIfPresent(forKey: .meetingLat), limit: 90)
        meetingLng = Self.inRange(try? c.decodeLenientDoubleIfPresent(forKey: .meetingLng), limit: 180)
        intensity = GroupRideIntensity.parse(try? c.decodeIfPresent(String.self, forKey: .intensity))
        notes = Self.nonEmpty(try? c.decodeIfPresent(String.self, forKey: .notes))
        gpxName = Self.nonEmpty(try? c.decodeIfPresent(String.self, forKey: .gpxName))
        distanceMeters = Self.finite(try? c.decodeLenientDoubleIfPresent(forKey: .distanceMeters))
        ascentMeters = Self.finite(try? c.decodeLenientDoubleIfPresent(forKey: .ascentMeters))
        leaderDeviceId = (try? c.decodeIfPresent(String.self, forKey: .leaderDeviceId)) ?? ""
        leaderNickname = Self.nonEmpty(try? c.decodeIfPresent(String.self, forKey: .leaderNickname))
        trackingTeamCode = Self.nonEmpty(try? c.decodeIfPresent(String.self, forKey: .trackingTeamCode))
        status = GroupRideStatus(raw: try? c.decodeIfPresent(String.self, forKey: .status))
        expiresAt = c.decodeDateIfPresent(forKey: .expiresAt)
        createdAt = c.decodeDateIfPresent(forKey: .createdAt)
        departedAt = c.decodeDateIfPresent(forKey: .departedAt)
        finishedAt = c.decodeDateIfPresent(forKey: .finishedAt)
    }

    /// 經緯度：非有限或 |值| > limit 視為無值
    private static func inRange(_ d: Double?, limit: Double) -> Double? {
        guard let d, d.isFinite, abs(d) <= limit else { return nil }
        return d
    }

    /// 空白字串視為無值（`try?` 於 Swift 5 會攤平成單層 Optional）
    private static func nonEmpty(_ s: String?) -> String? {
        guard let s else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : s
    }

    private static func finite(_ d: Double?) -> Double? {
        guard let d, d.isFinite else { return nil }
        return d
    }
}

/// public.ride_signups（unique(ride_id, device_id)）
struct RideSignup: Decodable, Hashable, Identifiable {
    var signupId: String?
    var rideId: String
    var deviceId: String
    var nickname: String
    var status: RideSignupStatus
    var checkedInAt: Date?
    var checkedInByDeviceId: String?
    var createdAt: Date?
    var updatedAt: Date?
    /// 騎完摘要欄位（伺服器未套用增量 SQL 時皆為 nil）
    var finishedAt: Date?
    var finishedByDeviceId: String?
    /// 個人距離（公尺，選填）
    var personalDistanceM: Double?
    /// 個人用時（秒，選填）
    var personalDurationS: Double?

    var id: String { signupId ?? "\(rideId)|\(deviceId.lowercased())" }
    var isRegistered: Bool { status == .registered }
    var isCheckedIn: Bool { checkedInAt != nil }
    var isFinished: Bool { finishedAt != nil }

    enum CodingKeys: String, CodingKey {
        case signupId = "id"
        case rideId = "ride_id"
        case deviceId = "device_id"
        case nickname
        case status
        case checkedInAt = "checked_in_at"
        case checkedInByDeviceId = "checked_in_by_device_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case finishedAt = "finished_at"
        case finishedByDeviceId = "finished_by_device_id"
        case personalDistanceM = "personal_distance_m"
        case personalDurationS = "personal_duration_s"
    }

    init(signupId: String? = nil, rideId: String, deviceId: String, nickname: String,
         status: RideSignupStatus = .registered, checkedInAt: Date? = nil,
         checkedInByDeviceId: String? = nil, createdAt: Date? = nil, updatedAt: Date? = nil,
         finishedAt: Date? = nil, finishedByDeviceId: String? = nil,
         personalDistanceM: Double? = nil, personalDurationS: Double? = nil) {
        self.signupId = signupId; self.rideId = rideId; self.deviceId = deviceId; self.nickname = nickname
        self.status = status; self.checkedInAt = checkedInAt; self.checkedInByDeviceId = checkedInByDeviceId
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.finishedAt = finishedAt; self.finishedByDeviceId = finishedByDeviceId
        self.personalDistanceM = personalDistanceM; self.personalDurationS = personalDurationS
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signupId = try? c.decodeIfPresent(String.self, forKey: .signupId)
        rideId = try c.decode(String.self, forKey: .rideId)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        nickname = (try? c.decodeIfPresent(String.self, forKey: .nickname)) ?? ""
        status = RideSignupStatus(raw: try? c.decodeIfPresent(String.self, forKey: .status))
        checkedInAt = c.decodeDateIfPresent(forKey: .checkedInAt)
        checkedInByDeviceId = try? c.decodeIfPresent(String.self, forKey: .checkedInByDeviceId)
        createdAt = c.decodeDateIfPresent(forKey: .createdAt)
        updatedAt = c.decodeDateIfPresent(forKey: .updatedAt)
        // 摘要欄位：欄位不存在 / null / 型別異常皆為 nil；距離 / 用時非有限或負值視為無值
        finishedAt = c.decodeDateIfPresent(forKey: .finishedAt)
        finishedByDeviceId = try? c.decodeIfPresent(String.self, forKey: .finishedByDeviceId)
        personalDistanceM = Self.nonNegative(try? c.decodeLenientDoubleIfPresent(forKey: .personalDistanceM))
        personalDurationS = Self.nonNegative(try? c.decodeLenientDoubleIfPresent(forKey: .personalDurationS))
    }

    private static func nonNegative(_ d: Double?) -> Double? {
        guard let d, d.isFinite, d >= 0 else { return nil }
        return d
    }
}

// MARK: - Payloads（POST / PATCH body）

/// 建團（POST group_rides）。未填的選填欄位不送（由資料庫預設 / null）。
struct NewGroupRidePayload: Encodable, Equatable {
    var code: String
    var title: String
    var startAt: Date
    var meetingPoint: String?
    /// 集合點座標（選填；nil / 非有限值不送）
    var meetingLat: Double? = nil
    var meetingLng: Double? = nil
    var intensity: GroupRideIntensity
    var notes: String?
    var gpxText: String?
    var gpxName: String?
    var distanceMeters: Double?
    var ascentMeters: Double?
    var leaderDeviceId: String
    var leaderNickname: String
    var expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case code, title
        case startAt = "start_at"
        case meetingPoint = "meeting_point"
        case meetingLat = "meeting_lat"
        case meetingLng = "meeting_lng"
        case intensity, notes
        case gpxText = "gpx_text"
        case gpxName = "gpx_name"
        case distanceMeters = "distance_m"
        case ascentMeters = "elevation_gain_m"
        case leaderDeviceId = "leader_device_id"
        case leaderNickname = "leader_nickname"
        case status
        case expiresAt = "expires_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(code, forKey: .code)
        try c.encode(title, forKey: .title)
        try c.encode(TeamDateCoding.format(startAt), forKey: .startAt)
        try c.encodeIfPresent(meetingPoint, forKey: .meetingPoint)
        try c.encodeIfPresent(meetingLat.flatMap { $0.isFinite ? $0 : nil }, forKey: .meetingLat)
        try c.encodeIfPresent(meetingLng.flatMap { $0.isFinite ? $0 : nil }, forKey: .meetingLng)
        try c.encode(intensity.rawValue, forKey: .intensity)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encodeIfPresent(gpxText, forKey: .gpxText)
        try c.encodeIfPresent(gpxName, forKey: .gpxName)
        // JSON 無法表示 NaN：非有限值不送
        try c.encodeIfPresent(distanceMeters.flatMap { $0.isFinite ? $0 : nil }, forKey: .distanceMeters)
        try c.encodeIfPresent(ascentMeters.flatMap { $0.isFinite ? $0 : nil }, forKey: .ascentMeters)
        try c.encode(leaderDeviceId, forKey: .leaderDeviceId)
        try c.encode(leaderNickname, forKey: .leaderNickname)
        try c.encode(GroupRideStatus.open.rawValue, forKey: .status)
        try c.encode(TeamDateCoding.format(expiresAt), forKey: .expiresAt)
    }
}

/// 報名 / 重新報名（upsert on_conflict ride_id,device_id）。
/// checked_in_at / checked_in_by_device_id **一律送 null**（encodeNil）：已取消後重新報名時清掉舊點名，
/// 避免 merge-duplicates 只更新 payload 內欄位而保留過期的點名紀錄。
struct RideSignupUpsertPayload: Encodable, Equatable {
    var rideId: String
    var deviceId: String
    var nickname: String
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case rideId = "ride_id"
        case deviceId = "device_id"
        case nickname, status
        case checkedInAt = "checked_in_at"
        case checkedInByDeviceId = "checked_in_by_device_id"
        case updatedAt = "updated_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rideId, forKey: .rideId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(nickname, forKey: .nickname)
        try c.encode(RideSignupStatus.registered.rawValue, forKey: .status)
        try c.encodeNil(forKey: .checkedInAt)
        try c.encodeNil(forKey: .checkedInByDeviceId)
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

/// 取消報名（upsert on_conflict ride_id,device_id；與 Android 版語意一致）：
/// status=cancelled 並清點名兩欄（送 null）。用 upsert 而非 PATCH：無既有列時也成立（寫入一筆 cancelled 列），
/// 有既有列時 merge-duplicates 只更新 payload 內欄位。nickname 一併送出（insert 路徑需要 NOT NULL 欄位）。
struct RideSignupCancelPayload: Encodable, Equatable {
    var rideId: String
    var deviceId: String
    var nickname: String
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case rideId = "ride_id"
        case deviceId = "device_id"
        case nickname, status
        case checkedInAt = "checked_in_at"
        case checkedInByDeviceId = "checked_in_by_device_id"
        case updatedAt = "updated_at"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rideId, forKey: .rideId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(nickname, forKey: .nickname)
        try c.encode(RideSignupStatus.cancelled.rawValue, forKey: .status)
        try c.encodeNil(forKey: .checkedInAt)
        try c.encodeNil(forKey: .checkedInByDeviceId)
        try c.encode(TeamDateCoding.format(updatedAt), forKey: .updatedAt)
    }
}

// MARK: - 狀態機（報名 / 取消 / 點名 / 出發）

/// 詳情頁報名區塊應呈現的動作
enum GroupRideSignupAction: Equatable {
    /// 可報名（未報名或已取消後重新報名）
    case signUp
    /// 已報名，可取消
    case cancel
    /// 團長已報名：不可取消（顯示團長徽章）
    case leaderLocked
    /// 團不在報名中（已出發 / 結束 / 取消 / 未知狀態）；`registered` 表示自己是否在名單內
    case closed(registered: Bool)
}

enum GroupRidePolicy {

    /// 本機是否為團長（device_id 比對不分大小寫；自報身分）
    static func isLeader(ride: GroupRide, deviceId: String) -> Bool {
        let leader = ride.leaderDeviceId
        guard !leader.isEmpty, !deviceId.isEmpty else { return false }
        return leader.lowercased() == deviceId.lowercased()
    }

    /// 從名單找出自己的報名列（不分大小寫；多筆時以 registered 優先）
    static func mySignup(in signups: [RideSignup], deviceId: String) -> RideSignup? {
        let mine = signups.filter { $0.deviceId.lowercased() == deviceId.lowercased() }
        return mine.first(where: { $0.isRegistered }) ?? mine.first
    }

    /// 可否報名：團須為 open；未報名或已取消者可（重新）報名。
    /// 未知報名狀態不允許覆寫（避免把伺服器新狀態蓋回 registered）。
    static func canSignUp(status: GroupRideStatus, mySignup: RideSignup?) -> Bool {
        guard status == .open else { return false }
        guard let s = mySignup else { return true }
        return s.status == .cancelled
    }

    /// 可否取消報名：團須為 open、自己為 registered，且不是團長（團長不可取消自己的報名）
    static func canCancelSignup(status: GroupRideStatus, mySignup: RideSignup?, isLeader: Bool) -> Bool {
        guard status == .open, !isLeader, let s = mySignup else { return false }
        return s.status == .registered
    }

    /// 團長可否為隊員點名 / 取消點名（掃碼或手動）：只有團長、團為 open 或 departed（出發後仍可補點遲到者）。
    /// 隊友自我點名見 GroupRidePolicy.canSelfCheckIn（GroupRideCheckin.swift）。
    static func canCheckIn(status: GroupRideStatus, isLeader: Bool) -> Bool {
        guard isLeader else { return false }
        return status == .open || status == .departed
    }

    /// 可否按出發：只有團長、團為 open（已出發不可重複出發）
    static func canDepart(status: GroupRideStatus, isLeader: Bool) -> Bool {
        isLeader && status == .open
    }

    static func signupAction(status: GroupRideStatus, mySignup: RideSignup?, isLeader: Bool) -> GroupRideSignupAction {
        let registered = mySignup?.isRegistered == true
        guard status == .open else { return .closed(registered: registered) }
        if registered { return isLeader ? .leaderLocked : .cancel }
        return canSignUp(status: status, mySignup: mySignup) ? .signUp : .closed(registered: false)
    }
}

// MARK: - 名單（純函式）

struct GroupRideRosterRow: Identifiable, Equatable {
    var signup: RideSignup
    var isLeader: Bool
    var isMe: Bool
    var id: String { signup.id }
}

enum GroupRideRoster {
    /// 只列 registered；團長置頂，其餘依報名時間（缺值置後），同一 device_id 只留一列
    static func rows(signups: [RideSignup], leaderDeviceId: String, myDeviceId: String) -> [GroupRideRosterRow] {
        let leader = leaderDeviceId.lowercased()
        let me = myDeviceId.lowercased()
        var seen = Set<String>()
        let registered = signups.filter { s in
            let key = s.deviceId.lowercased()
            guard s.isRegistered, !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
        let rows = registered.map {
            GroupRideRosterRow(signup: $0,
                               isLeader: !leader.isEmpty && $0.deviceId.lowercased() == leader,
                               isMe: $0.deviceId.lowercased() == me)
        }
        return rows.enumerated().sorted { a, b in
            if a.element.isLeader != b.element.isLeader { return a.element.isLeader }
            switch (a.element.signup.createdAt, b.element.signup.createdAt) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil):                 return true
            case (nil, _?):                 return false
            default:                        return a.offset < b.offset
            }
        }.map { $0.element }
    }

    /// 以單筆報名結果取代名單內同一裝置的列（本機操作後即時反映，不等輪詢）
    static func replacing(_ row: RideSignup, in signups: [RideSignup]) -> [RideSignup] {
        var out = signups.filter {
            !($0.rideId == row.rideId && $0.deviceId.lowercased() == row.deviceId.lowercased())
        }
        out.append(row)
        return out
    }
}

// MARK: - 我的約騎清單合併

enum GroupRideListMerge {
    /// 我是團長的團 ∪ 我報名的團，依 id 去重，依開始時間排序（無時間置後，同時間依團碼）
    static func merge(led: [GroupRide], signedUp: [GroupRide]) -> [GroupRide] {
        var byId: [String: GroupRide] = [:]
        for r in signedUp { byId[r.id] = r }
        for r in led { byId[r.id] = r }
        return byId.values.sorted(by: order)
    }

    static func order(_ a: GroupRide, _ b: GroupRide) -> Bool {
        switch (a.startAt, b.startAt) {
        case let (x?, y?) where x != y: return x < y
        case (_?, nil):                 return true
        case (nil, _?):                 return false
        default:                        return a.code < b.code
        }
    }

    /// 去重後的 id 列表（保留首次出現順序）
    static func uniqueIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - 表單驗證

/// GPX 附件（建團時一併上傳 gpx_text；距離 / 爬升於本機計算後寫入欄位）
struct GroupRideGPXAttachment: Equatable {
    var fileName: String
    var text: String
    var byteCount: Int
    var distanceMeters: Double
    var ascentMeters: Double?
}

struct GroupRideDraft: Equatable {
    var title: String = ""
    var startAt: Date
    var meetingPoint: String = ""
    var intensity: GroupRideIntensity = .steady
    var notes: String = ""
    var gpx: GroupRideGPXAttachment? = nil
    /// 集合點座標（本階段 UI 未提供選點，保留給後續；兩者皆合法才送出）
    var meetingLat: Double? = nil
    var meetingLng: Double? = nil
}

enum GroupRideFormIssue: Equatable {
    case titleEmpty
    case titleTooLong(count: Int)
    case meetingPointTooLong(count: Int)
    case notesTooLong(count: Int)
    case startTooEarly
    case startTooLate
    case gpxTooLarge(bytes: Int)
    case gpxTooManyCharacters(count: Int)
    case gpxNotText
    /// 路線距離超出 SQL check（0 ~ 2,000,000 m）或非有限值
    case gpxDistanceOutOfRange
    /// 累計爬升超出 SQL check（0 ~ 30,000 m）或非有限值
    case gpxAscentOutOfRange

    var message: String {
        switch self {
        case .titleEmpty:
            return "請輸入標題"
        case .titleTooLong(let n):
            return "標題最多 \(GroupRideValidation.titleMax) 字（目前 \(n) 字）"
        case .meetingPointTooLong(let n):
            return "集合點最多 \(GroupRideValidation.meetingPointMax) 字（目前 \(n) 字）"
        case .notesTooLong(let n):
            return "備註最多 \(GroupRideValidation.notesMax) 字（目前 \(n) 字）"
        case .startTooEarly:
            return "開始時間不能早於現在"
        case .startTooLate:
            return "開始時間最晚只能設在 \(GroupRideValidation.latestStartDays) 天內"
        case .gpxTooLarge(let bytes):
            return String(format: "GPX 檔案過大（%.2f MB），上限 1.5 MB；請精簡軌跡點或移除時間 / 心率等延伸資料後再匯入",
                          Double(bytes) / 1_000_000)
        case .gpxTooManyCharacters:
            return "GPX 內容超過 1,500,000 字，請精簡軌跡點後再匯入"
        case .gpxNotText:
            return "GPX 檔案不是有效的 UTF-8 文字，無法上傳"
        case .gpxDistanceOutOfRange:
            return "GPX 路線距離超過 2,000 km 或無法計算，請確認檔案內容"
        case .gpxAscentOutOfRange:
            return "GPX 累計爬升超過 30,000 m 或無法計算，請確認高度資料"
        }
    }
}

enum GroupRideValidation {
    static let titleMax = 60
    static let meetingPointMax = 120
    static let notesMax = 1000
    /// 與 SQL gpx_text char_length ≤ 1,500,000 對齊；位元組另設同值上限（UTF-8 位元組數 ≥ 字元數）
    static let gpxMaxBytes = 1_500_000
    static let gpxMaxCharacters = 1_500_000
    /// 與 SQL gpx_name char_length ≤ 120 對齊（以 Unicode scalar 計）
    static let gpxNameMax = 120
    static let defaultGPXName = "route.gpx"
    /// 與 SQL check distance_m 0..2,000,000、elevation_gain_m 0..30,000 對齊
    static let maxDistanceMeters: Double = 2_000_000
    static let maxAscentMeters: Double = 30_000
    /// 建團後有效期：開始時間 + 7 天
    static let expiresAfterStart: TimeInterval = 7 * 24 * 3600
    /// 開始時間最早可比現在早 15 分鐘（表單開著時時間流逝的容忍）。
    /// 比 SQL RLS（start_at > now − 1 天）嚴格，確保通過本機驗證者不會被伺服器拒絕。
    static let earliestStartTolerance: TimeInterval = 15 * 60
    /// 開始時間最晚 173 天內。RLS 兩條上界取較嚴者：
    /// - start_at < now + 180 天
    /// - expires_at（= start + 7 天）< now + 181 天 → start < now + 174 天
    /// 再保留 1 天時鐘誤差餘裕 → 173 天（DatePicker 範圍相同）。
    static let latestStartDays = 173
    static var latestStartInterval: TimeInterval { TimeInterval(latestStartDays) * 24 * 3600 }

    /// 字數以 Unicode scalar 計（對齊 Postgres char_length；emoji 組合字以 code point 計）
    static func charCount(_ s: String) -> Int { s.unicodeScalars.count }

    static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func startRange(now: Date) -> ClosedRange<Date> {
        now.addingTimeInterval(-earliestStartTolerance)...now.addingTimeInterval(latestStartInterval)
    }

    /// DatePicker 可選範圍：現在 ~ +latestStartDays 天
    static func pickerRange(now: Date) -> ClosedRange<Date> {
        now...now.addingTimeInterval(latestStartInterval)
    }

    static func expiresAt(startAt: Date) -> Date {
        startAt.addingTimeInterval(expiresAfterStart)
    }

    /// GPX 原始資料檢查（大小 / 字數 / UTF-8 / NUL 字元）
    static func validateGPX(byteCount: Int, text: String?) -> GroupRideFormIssue? {
        guard byteCount <= gpxMaxBytes else { return .gpxTooLarge(bytes: byteCount) }
        guard let text, !text.unicodeScalars.contains(where: { $0.value == 0 }) else { return .gpxNotText }
        let n = charCount(text)
        guard n <= gpxMaxCharacters else { return .gpxTooManyCharacters(count: n) }
        return nil
    }

    /// GPX 計算結果檢查（對齊 SQL check）：距離 0…2,000,000 m、爬升 0…30,000 m（nil = 無高度資料，不檢查）
    static func validateGPXMetrics(distanceMeters: Double, ascentMeters: Double?) -> GroupRideFormIssue? {
        guard distanceMeters.isFinite, distanceMeters >= 0, distanceMeters <= maxDistanceMeters else {
            return .gpxDistanceOutOfRange
        }
        if let a = ascentMeters, !(a.isFinite && a >= 0 && a <= maxAscentMeters) {
            return .gpxAscentOutOfRange
        }
        return nil
    }

    /// gpx_name 清洗：去頭尾空白，空字串 → route.gpx；超過 120 個 Unicode scalar 時截斷，
    /// 原檔名以 .gpx 結尾（不分大小寫）則保留副檔名、只截主檔名。
    static func sanitizedGPXName(_ raw: String) -> String {
        let name = trimmed(raw)
        guard !name.isEmpty else { return defaultGPXName }
        let scalars = Array(name.unicodeScalars)
        guard scalars.count > gpxNameMax else { return name }
        let extScalars = Array(".gpx".unicodeScalars)
        let hasExt = scalars.count > extScalars.count
            && String(String.UnicodeScalarView(scalars.suffix(extScalars.count))).lowercased() == ".gpx"
        if hasExt {
            let ext = scalars.suffix(extScalars.count)
            let stem = scalars.dropLast(extScalars.count).prefix(gpxNameMax - extScalars.count)
            return String(String.UnicodeScalarView(Array(stem) + Array(ext)))
        }
        return String(String.UnicodeScalarView(scalars.prefix(gpxNameMax)))
    }

    /// 回傳所有問題（逐項提示）；空陣列 = 可送出
    static func validate(_ d: GroupRideDraft, now: Date) -> [GroupRideFormIssue] {
        var issues: [GroupRideFormIssue] = []
        let title = trimmed(d.title)
        let titleCount = charCount(title)
        if titleCount == 0 { issues.append(.titleEmpty) }
        else if titleCount > titleMax { issues.append(.titleTooLong(count: titleCount)) }

        let mp = charCount(trimmed(d.meetingPoint))
        if mp > meetingPointMax { issues.append(.meetingPointTooLong(count: mp)) }

        let notes = charCount(trimmed(d.notes))
        if notes > notesMax { issues.append(.notesTooLong(count: notes)) }

        let range = startRange(now: now)
        if d.startAt < range.lowerBound { issues.append(.startTooEarly) }
        else if d.startAt > range.upperBound { issues.append(.startTooLate) }

        if let g = d.gpx {
            if let issue = validateGPX(byteCount: g.byteCount, text: g.text) {
                issues.append(issue)
            } else if let issue = validateGPXMetrics(distanceMeters: g.distanceMeters, ascentMeters: g.ascentMeters) {
                issues.append(issue)
            }
        }
        return issues
    }

    /// 集合點座標：兩者皆有限且在經緯度範圍內才送，否則都不送
    static func meetingCoordinate(lat: Double?, lng: Double?) -> (lat: Double, lng: Double)? {
        guard let lat, let lng, lat.isFinite, lng.isFinite, abs(lat) <= 90, abs(lng) <= 180 else { return nil }
        return (lat, lng)
    }

    /// 驗證通過後組建團 payload（標題 / 集合點 / 備註去頭尾空白，空字串不送）
    static func makePayload(_ d: GroupRideDraft, code: String, leaderDeviceId: String,
                            leaderNickname: String) -> NewGroupRidePayload {
        let mp = trimmed(d.meetingPoint)
        let notes = trimmed(d.notes)
        let coord = meetingCoordinate(lat: d.meetingLat, lng: d.meetingLng)
        // gpx_name 雙保險：GPXLoader.make 已清洗，此處再截一次（草稿可能由其他路徑組成）
        return NewGroupRidePayload(code: code, title: trimmed(d.title), startAt: d.startAt,
                                   meetingPoint: mp.isEmpty ? nil : mp,
                                   meetingLat: coord?.lat, meetingLng: coord?.lng,
                                   intensity: d.intensity,
                                   notes: notes.isEmpty ? nil : notes,
                                   gpxText: d.gpx?.text, gpxName: d.gpx.map { sanitizedGPXName($0.fileName) },
                                   distanceMeters: d.gpx?.distanceMeters, ascentMeters: d.gpx?.ascentMeters,
                                   leaderDeviceId: leaderDeviceId, leaderNickname: leaderNickname,
                                   expiresAt: expiresAt(startAt: d.startAt))
    }
}

// MARK: - GPX：爬升計算 + 附件建立

enum GroupRideElevation {
    /// 累計爬升（公尺）：與 FIT 匯出相同的高度死區法（死區 2 m，見 FITDerivedActivity.altitudeDeadbandMeters）。
    /// 路線檔多半沒有時間戳，因此不套用暫停間隔判斷；依檔案順序處理有效座標且高度為有限值的點。
    /// 可用高度點少於 2 點時回 nil（無法計算，不顯示 0 誤導）。
    static func ascentMeters(_ points: [GPXTrackPoint],
                             deadband: Double = FITDerivedActivity.altitudeDeadbandMeters) -> Double? {
        var ref: Double?
        var ascent = 0.0
        var usable = 0
        for p in points where p.hasValidCoordinate {
            guard let ele = p.elevationMeters, ele.isFinite else { continue }
            usable += 1
            guard let r = ref else { ref = ele; continue }
            let diff = ele - r
            if diff >= deadband {
                ascent += diff
                ref = ele
            } else if diff <= -deadband {
                ref = ele
            }
        }
        return usable >= 2 ? ascent : nil
    }
}

enum GroupRideGPXError: Error, Equatable {
    case form(GroupRideFormIssue)
    case parse(GPXParseError)
    case unreadable

    var message: String {
        switch self {
        case .form(let issue):  return issue.message
        case .parse(let e):     return e.message
        case .unreadable:       return "無法讀取檔案，請確認檔案存在且未被其他 App 鎖定"
        }
    }
}

enum GroupRideGPXLoader {
    /// 由檔案內容建立附件（純函式）：先擋大小，再檢查 UTF-8 / 字數，最後以 GPXParser 解析距離與爬升
    static func make(data: Data, fileName: String) -> Result<GroupRideGPXAttachment, GroupRideGPXError> {
        if data.count > GroupRideValidation.gpxMaxBytes {
            return .failure(.form(.gpxTooLarge(bytes: data.count)))
        }
        let text = String(data: data, encoding: .utf8)
        if let issue = GroupRideValidation.validateGPX(byteCount: data.count, text: text) {
            return .failure(.form(issue))
        }
        switch GPXParser.parse(data: data) {
        case .failure(let e):
            return .failure(.parse(e))
        case .success(let parsed):
            let distance = parsed.totalDistanceMeters
            let ascent = GroupRideElevation.ascentMeters(parsed.points)
            if let issue = GroupRideValidation.validateGPXMetrics(distanceMeters: distance, ascentMeters: ascent) {
                return .failure(.form(issue))
            }
            return .success(GroupRideGPXAttachment(fileName: GroupRideValidation.sanitizedGPXName(fileName),
                                                   text: text ?? "",
                                                   byteCount: data.count,
                                                   distanceMeters: distance,
                                                   ascentMeters: ascent))
        }
    }

    /// 讀取 fileImporter 回傳的 security-scoped URL（開關成對）；有界讀取上限 + 1 byte 以判斷是否超限
    static func load(url: URL) -> Result<GroupRideGPXAttachment, GroupRideGPXError> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > GroupRideValidation.gpxMaxBytes {
            return .failure(.form(.gpxTooLarge(bytes: size)))
        }
        guard let data = GPXFileLoader.readBounded(url: url, limit: GroupRideValidation.gpxMaxBytes + 1) else {
            return .failure(.unreadable)
        }
        return make(data: data, fileName: url.lastPathComponent)
    }
}

// MARK: - 提示訊息（文字 + 語意型別；畫面依 tone 配色，不從文字內容反推）

struct GroupRideBanner: Equatable {
    enum Tone: Equatable {
        case success
        case info
        case warning
        case error
    }

    var text: String
    var tone: Tone

    static func success(_ text: String) -> GroupRideBanner { .init(text: text, tone: .success) }
    static func info(_ text: String) -> GroupRideBanner { .init(text: text, tone: .info) }
    static func warning(_ text: String) -> GroupRideBanner { .init(text: text, tone: .warning) }
    static func error(_ text: String) -> GroupRideBanner { .init(text: text, tone: .error) }
}

// MARK: - 錯誤分類 → 使用者訊息

enum GroupRideErrorKind: Equatable {
    /// 伺服器尚未建立 group_rides / ride_signups 資料表
    case tableMissing
    /// 資料表存在但欄位不符（schema 版本不一致）
    case schemaOutdated
    case network
    case conflict
    /// 權限 / RLS 拒絕（401 / 403，或 42501）
    case rejected(status: Int)
    /// 資料不符伺服器限制（check constraint 等 4xx）
    case invalidData(status: Int)
    /// 伺服器 5xx
    case server(status: Int)
    case decode
    case invalidInput(String)
    case notConfigured
    case other
}

enum GroupRideErrorText {
    static let tableMissingMessage = "約騎功能尚未啟用：伺服器資料表尚未建立，請先在 Supabase 執行建表 SQL 後再試。"

    /// body 是否指向「資料表不存在」：PGRST205（schema cache 找不到資料表）或 Postgres 42P01（relation does not exist）
    /// 欄位不存在（PGRST204 / 42703：`column "x" of relation "y" does not exist`）不算，交給 schemaOutdated。
    static func bodyIndicatesMissingTable(_ body: String) -> Bool {
        let b = body.lowercased()
        if b.contains("pgrst205") || b.contains("42p01") { return true }
        if b.contains("could not find the table") { return true }
        if b.contains("pgrst204") || b.contains("42703") || b.contains("column") { return false }
        return b.contains("relation") && b.contains("does not exist")
    }

    /// 錯誤分類；`CancellationError` 回 nil（呼叫端應靜默）
    static func classify(_ error: Error) -> GroupRideErrorKind? {
        if error is CancellationError { return nil }
        if let e = error as? URLError {
            return e.code == .cancelled ? nil : .network
        }
        guard let e = error as? TeamSupabaseError else { return .other }
        switch e {
        case .notConfigured:
            return .notConfigured
        case .invalidInput(let msg):
            return .invalidInput(msg)
        case .network:
            return .network
        case .decode:
            return .decode
        case .http(let status, let body):
            if bodyIndicatesMissingTable(body) { return .tableMissing }
            // PostgREST 對不存在的資料表回 404（新版帶 PGRST205，舊版可能是空 body）
            if status == 404 { return .tableMissing }
            if e.isMissingColumn { return .schemaOutdated }
            if status == 409 { return .conflict }
            if status == 401 || status == 403 || body.contains("42501") { return .rejected(status: status) }
            if (500...599).contains(status) { return .server(status: status) }
            if (400...499).contains(status) { return .invalidData(status: status) }
            return .other
        }
    }

    static func message(for kind: GroupRideErrorKind) -> String {
        switch kind {
        case .tableMissing:
            return tableMissingMessage
        case .schemaOutdated:
            return "伺服器約騎資料表版本不符，請更新 Supabase 建表 SQL 後再試"
        case .network:
            return "網路連線失敗，請確認網路後再試"
        case .conflict:
            return "資料衝突（HTTP 409），請再試一次"
        case .rejected(let status):
            return "伺服器拒絕此操作（HTTP \(status)），團可能已過期或資料不符權限規則"
        case .invalidData(let status):
            return "資料不符合伺服器限制（HTTP \(status)），請檢查內容後再試"
        case .server(let status):
            return "伺服器暫時無法服務（HTTP \(status)），請稍後再試"
        case .decode:
            return "伺服器回應格式無法解讀"
        case .invalidInput(let msg):
            return msg
        case .notConfigured:
            return "尚未設定伺服器"
        case .other:
            return "發生未預期的錯誤，請稍後再試"
        }
    }

    /// 完整使用者訊息：`<動作>失敗：<原因>`；資料表未建立時只顯示友善說明（不加前綴、不含 raw body）。
    /// CancellationError 回 nil。
    static func message(for error: Error, action: String) -> String? {
        guard let kind = classify(error) else { return nil }
        if kind == .tableMissing { return tableMissingMessage }
        return "\(action)失敗：\(message(for: kind))"
    }
}
