import Foundation
import CryptoKit

// MARK: - 車隊追蹤：純邏輯層
//
// 本檔只放可單元測試的純邏輯（不 import CoreLocation / MapKit / CoreBluetooth）：
// - TeamCode            4 位數車隊代碼產生 / 驗證
// - TeamCodeHash        代碼 → BLE service UUID（同代碼同 UUID）
// - TeamDeviceID        裝置短 ID（BLE 廣播 local name 用，對照 Supabase device_id）
// - TeamNickname        暱稱清理（1–20 字）
// - DropDetectionEngine BLE 掉隊判定狀態機
// - PositionUploadThrottle 位置上傳節流
// - TeamSharedMetrics / TeamMetricsEarlySend / TeamMetricsFreshness  隊友心率 / 功率分享（payload、提前送、過期）
// - TeamDistance        haversine 距離 / 方位 / 文字格式
// - TeamPosition / TeamMember / TeamRecord  對齊 Supabase 欄位（snake_case）的模型
//
// 雙層架構：BLE 近距離掉隊（無伺服器、前景）＋ Supabase Realtime 位置共享（地圖 / 距離差）。

// MARK: - Coordinate

/// 自訂座標（避免純邏輯層依賴 CoreLocation）
struct TeamCoordinate: Codable, Equatable {
    var lat: Double
    var lng: Double

    init(lat: Double, lng: Double) {
        self.lat = lat
        self.lng = lng
    }

    /// 合法座標：有限值、緯度 ±90、經度 ±180，且不是 (0,0)（GPS 尚未定位時常見的預設值）
    var isValid: Bool {
        guard lat.isFinite, lng.isFinite else { return false }
        guard abs(lat) <= 90, abs(lng) <= 180 else { return false }
        return !(lat == 0 && lng == 0)
    }
}

// MARK: - Team Code

/// 4 位數車隊代碼（允許前導零，例如 "0042"）
enum TeamCode {
    static let length = 4
    static let space = 10_000

    /// 產生代碼。`randomDigits` 回傳任意整數，取絕對值後對 10000 取餘數並補零為 4 位；
    /// 預設為 0...9999 均勻亂數，測試可注入固定值。
    static func generate(randomDigits: () -> Int = { Int.random(in: 0..<TeamCode.space) }) -> String {
        let raw = randomDigits()
        // Int.min 取 magnitude 不會溢位
        let value = Int(raw.magnitude % UInt(space))
        return String(format: "%04d", value)
    }

    /// 恰為 4 個 ASCII 數字（全形數字、空白、符號一律不合法；請先 `normalized`）
    static func isValid(_ code: String) -> Bool {
        guard code.count == length else { return false }
        return code.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    /// 去除所有空白 / 換行（使用者貼上 "12 34" 或尾端換行時仍可加入）
    static func normalized(_ code: String) -> String {
        String(code.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(Character.init))
    }
}

// MARK: - Team Code Hash → BLE Service UUID

/// 把 4 位數代碼轉成 128-bit BLE service UUID：SHA256("bonkfree-team-v1:" + code) 取前 16 bytes。
///
/// - 同代碼必得同 UUID（決定性，無伺服器也能讓隊友掃到彼此）。
/// - 不同代碼的碰撞機率：10,000 個輸入映射到 2^128 空間，生日問題機率約 10^8 / 2^129 ≈ 3×10^-31，可忽略。
/// - 安全性：代碼空間只有 10,000，任何人都能窮舉全部 UUID，此雜湊**不是**保密機制，只是穩定映射。
/// - 128-bit 自訂 UUID 理論上可能與藍牙 SIG 基底 UUID（xxxxxxxx-0000-1000-8000-00805F9B34FB）重疊，
///   但需前 16 bytes 中後 12 bytes 完全吻合，機率同樣可忽略。
enum TeamCodeHash {
    static let salt = "bonkfree-team-v1:"

    /// 16 bytes 小寫 hex（32 字元）
    static func hex(for code: String) -> String {
        bytes(for: code).map { String(format: "%02x", $0) }.joined()
    }

    /// UUID 字串（8-4-4-4-12，大寫），可直接給 `CBUUID(string:)`
    static func uuidString(for code: String) -> String {
        let b = bytes(for: code)
        let uuid = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        return uuid.uuidString
    }

    private static func bytes(for code: String) -> [UInt8] {
        let digest = SHA256.hash(data: Data((salt + code).utf8))
        return Array(digest.prefix(16))
    }
}

// MARK: - Device ID / Nickname

enum TeamDeviceID {
    /// BLE 廣播 local name 前綴（"BF" + 短 ID，共 8 字元，前景廣播空間足夠）
    static let localNamePrefix = "BF"
    static let shortLength = 6

    /// 裝置短 ID：device_id 去掉 "-" 後前 6 字元（大寫）
    static func shortID(_ deviceId: String) -> String {
        String(deviceId.replacingOccurrences(of: "-", with: "").uppercased().prefix(shortLength))
    }

    static func localName(for deviceId: String) -> String {
        localNamePrefix + shortID(deviceId)
    }

    /// 從 BLE 廣播的 local name 解析短 ID；非本 App 格式回傳 nil
    static func shortID(fromLocalName name: String?) -> String? {
        guard let name, name.hasPrefix(localNamePrefix) else { return nil }
        let id = String(name.dropFirst(localNamePrefix.count)).uppercased()
        guard id.count == shortLength,
              id.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789ABCDEF").contains($0) })
        else { return nil }
        return id
    }

    /// 短 ID 是否對應到某個完整 device_id
    static func matches(shortID: String, deviceId: String) -> Bool {
        Self.shortID(deviceId) == shortID.uppercased()
    }
}

enum TeamNickname {
    static let maxLength = 20

    /// 預設暱稱：「隊友」＋裝置短 ID 前 4 碼
    static func defaultNickname(deviceId: String) -> String {
        "隊友" + String(TeamDeviceID.shortID(deviceId).prefix(4))
    }

    /// 去頭尾空白、截斷到 20 字；空字串回傳預設暱稱
    static func sanitize(_ raw: String, deviceId: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultNickname(deviceId: deviceId) }
        return String(trimmed.prefix(maxLength))
    }
}

// MARK: - BLE Drop Detection

/// 單一裝置的近距離出現狀態
struct TeamMemberPresence: Equatable {
    var firstSeenAt: Date
    var lastSeenAt: Date
    var lastRSSI: Int
    /// 最近一次收到「過弱訊號」的時間（不算 seen，僅記錄供 UI / 除錯）
    var lastWeakAt: Date?
    /// 已發出掉隊警告、尚未 recovered
    var isDropped: Bool
}

/// BLE 掉隊判定（純狀態機，無計時器；由上層餵 `seen` 與定期 `tick`）。
///
/// 規則：
/// 1. 只有 RSSI ≥ `weakRSSIThreshold`（預設 -90 dBm）才算「看見」；更弱的訊號視同消失，只記錄 `lastWeakAt`。
///    iOS 回報 RSSI = 127 代表「無法取得」，裝置確實被掃到，視為看見。
/// 2. 從未看見過的裝置不警告（避免隊友還沒到就誤報）。
/// 3. 曾看見、且 `now - lastSeenAt > confirmSeconds`（預設 18 秒，可設 15–20 秒）→ 產生一次 `.dropped`。
/// 4. 已警告的裝置在 recovered 前不重複警告（冷卻）。
/// 5. 已警告的裝置重新被看見 → 產生 `.recovered`，之後若再消失可再次警告。
///
/// 裝置 key：優先用廣播 local name 內的短 ID（跨 BLE 位址輪替仍穩定），
/// 取不到時退回 CBPeripheral.identifier 字串。暱稱對照由上層（Supabase 名單或短 ID）提供——
/// BLE 廣播帶不了完整暱稱；無伺服器時 UI 只能顯示短 ID。
/// 不做 RSSI 距離估算：iOS 對 iOS 的 RSSI 受握持 / 車身遮蔽影響極大，只用於「消失」判定。
struct DropDetectionEngine {

    enum Event: Equatable {
        case dropped(deviceKey: String, lastSeenAt: Date)
        case recovered(deviceKey: String)
    }

    static let defaultConfirmSeconds: TimeInterval = 18
    static let confirmSecondsRange: ClosedRange<TimeInterval> = 15...20
    static let defaultWeakRSSIThreshold = -90
    /// iOS 以 127 表示 RSSI 不可用
    static let rssiUnavailable = 127

    let confirmSeconds: TimeInterval
    let weakRSSIThreshold: Int
    private(set) var presences: [String: TeamMemberPresence] = [:]

    init(confirmSeconds: TimeInterval = DropDetectionEngine.defaultConfirmSeconds,
         weakRSSIThreshold: Int = DropDetectionEngine.defaultWeakRSSIThreshold) {
        let safe = confirmSeconds.isFinite ? confirmSeconds : Self.defaultConfirmSeconds
        self.confirmSeconds = min(max(safe, Self.confirmSecondsRange.lowerBound),
                                  Self.confirmSecondsRange.upperBound)
        self.weakRSSIThreshold = weakRSSIThreshold
    }

    /// 此 RSSI 是否算「看見」（UI 的附近人數也用同一規則，弱訊號不納入）
    func countsAsSeen(rssi: Int) -> Bool {
        rssi == Self.rssiUnavailable || rssi >= weakRSSIThreshold
    }

    /// 收到一次廣播。回傳此次產生的事件（最多一個 `.recovered`）。
    @discardableResult
    mutating func seen(deviceKey: String, rssi: Int, at date: Date) -> [Event] {
        guard countsAsSeen(rssi: rssi) else {
            // 弱訊號：不刷新 lastSeenAt；從未看見過的裝置也不建立紀錄（不會因弱訊號而警告）
            presences[deviceKey]?.lastWeakAt = date
            return []
        }
        if var p = presences[deviceKey] {
            // 亂序的舊時間戳（不晚於 lastSeenAt）：不倒退、也不視為「重新出現」，避免掉隊後被舊封包誤判 recovered
            guard date > p.lastSeenAt else { return [] }
            p.lastSeenAt = date
            p.lastRSSI = rssi
            var events: [Event] = []
            if p.isDropped {
                p.isDropped = false
                events.append(.recovered(deviceKey: deviceKey))
            }
            presences[deviceKey] = p
            return events
        }
        presences[deviceKey] = TeamMemberPresence(firstSeenAt: date, lastSeenAt: date,
                                                  lastRSSI: rssi, lastWeakAt: nil, isDropped: false)
        return []
    }

    /// 定期檢查（建議每 2 秒）。回傳新產生的 `.dropped` 事件（依 key 排序，結果穩定）。
    @discardableResult
    mutating func tick(now: Date) -> [Event] {
        var events: [Event] = []
        for key in presences.keys.sorted() {
            guard var p = presences[key], !p.isDropped else { continue }
            if now.timeIntervalSince(p.lastSeenAt) > confirmSeconds {
                p.isDropped = true
                presences[key] = p
                events.append(.dropped(deviceKey: key, lastSeenAt: p.lastSeenAt))
            }
        }
        return events
    }

    func isDropped(_ deviceKey: String) -> Bool {
        presences[deviceKey]?.isDropped ?? false
    }

    var droppedKeys: Set<String> {
        Set(presences.filter { $0.value.isDropped }.map(\.key))
    }

    /// 停止追蹤某裝置（例如該隊友已在 Supabase 名單離隊）
    mutating func forget(_ deviceKey: String) {
        presences.removeValue(forKey: deviceKey)
    }

    mutating func reset() {
        presences.removeAll()
    }
}

// MARK: - Position Upload Throttle

/// 位置上傳節流（純函式）。規則依序判定：
/// 1. 新座標非法（NaN / 超出範圍 / (0,0)）→ 不送。
/// 2. 從未上傳過 → 送。
/// 3. 時鐘倒退（now < 上次時間）→ 送（重新建立基準，避免永遠卡住）。
/// 4. 距上次 < 5 秒 → 不送（硬上限：每人每 5 秒最多 1 筆）。
/// 5. 移動 ≥ 50 m → 送。
/// 6. 以下皆為「移動 < 50 m」：
///    a. 速度已知且 < 1 km/h（停車 / 等紅燈）→ 不送。
///    b. 距上次 ≥ 30 秒且移動 ≥ 10 m → 送（慢速移動的心跳）。
///    c. 其他 → 不送。
/// 速度非有限值或負值（CLLocation.speed = -1 表示無效）視為「未知」，跳過 6a。
enum PositionUploadThrottle {
    static let minInterval: TimeInterval = 5
    static let movementThresholdMeters: Double = 50
    static let heartbeatInterval: TimeInterval = 30
    static let heartbeatMinMovementMeters: Double = 10
    static let stationarySpeedKmh: Double = 1

    static func shouldUpload(last: (coord: TeamCoordinate, at: Date)?,
                             newCoord: TeamCoordinate,
                             now: Date,
                             speedKmh: Double?) -> Bool {
        guard newCoord.isValid else { return false }
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last.at)
        if elapsed < 0 { return true }
        if elapsed < minInterval { return false }

        let moved = last.coord.isValid ? TeamDistance.haversineMeters(last.coord, newCoord) : .infinity
        if moved >= movementThresholdMeters { return true }

        if let speedKmh, speedKmh.isFinite, speedKmh >= 0, speedKmh < stationarySpeedKmh {
            return false
        }
        return elapsed >= heartbeatInterval && moved >= heartbeatMinMovementMeters
    }
}

// MARK: - Shared Metrics（心率 / 功率）

/// 感測器原始讀值（App 層注入給車隊控制器；尚未經隱私開關與範圍清理）
struct TeamSensorReading: Equatable {
    var heartRateBpm: Int?
    var powerWatts: Int?

    static let empty = TeamSensorReading(heartRateBpm: nil, powerWatts: nil)
}

/// 隨位置一起分享的即時數值。`nil` = 無資料（感測器未連線、資料過期或使用者關閉分享），
/// 上傳時送 JSON null，**不可**以 0 冒充。
///
/// - 心率：0 或負值視為無資料（BLE 心率帶接觸不良時會回 0）；超出 DB check（0–250）送 null。
/// - 功率：0 W 在功率計連線中是真值（滑行不踩），照送 0；負值或超出 DB check（0–3000）送 null。
///   超出範圍一律送 null 而非截斷：違反 check constraint 會讓整筆位置 upsert 被拒（23514），不能拖垮位置共享。
struct TeamSharedMetrics: Equatable {
    var hrBpm: Int?
    var powerW: Int?

    static let empty = TeamSharedMetrics(hrBpm: nil, powerW: nil)
    static let hrRange: ClosedRange<Int> = 1...250
    static let powerRange: ClosedRange<Int> = 0...3000

    init(hrBpm: Int?, powerW: Int?) {
        self.hrBpm = hrBpm
        self.powerW = powerW
    }

    var isEmpty: Bool { hrBpm == nil && powerW == nil }

    static func sanitizedHeartRate(_ raw: Int?) -> Int? {
        guard let raw, hrRange.contains(raw) else { return nil }
        return raw
    }

    static func sanitizedPower(_ raw: Int?) -> Int? {
        guard let raw, powerRange.contains(raw) else { return nil }
        return raw
    }

    /// 組上傳值（純函式）：隱私開關關閉 → 兩者皆 null；否則各自清理。
    static func resolve(heartRateBpm: Int?, powerWatts: Int?, shareEnabled: Bool) -> TeamSharedMetrics {
        guard shareEnabled else { return TeamSharedMetrics.empty }
        return TeamSharedMetrics(hrBpm: sanitizedHeartRate(heartRateBpm),
                                 powerW: sanitizedPower(powerWatts))
    }
}

/// 心率 / 功率變化時的「提前送」判定（純函式）。
///
/// 一般位置節流（`PositionUploadThrottle`）不變；本規則是額外的提前觸發：
/// - 必須曾成功送出過（否則交給一般節流的「首筆必送」）。
/// - 距上次「已送出」≥ 2 秒（硬下限；最壞情況每 2 秒 1 筆）。時鐘倒退視為不滿足，等一般節流重建基準。
/// - 與上次「已送出」值比較：心率差 ≥ 10 bpm 或功率差 ≥ 50 W；null ↔ 有值也算變化（例如感測器斷線、關閉分享）。
enum TeamMetricsEarlySend {
    static let minInterval: TimeInterval = 2
    static let heartRateDeltaBpm = 10
    static let powerDeltaWatts = 50

    static func hasSignificantChange(from last: TeamSharedMetrics, to current: TeamSharedMetrics) -> Bool {
        changed(last.hrBpm, current.hrBpm, threshold: heartRateDeltaBpm)
            || changed(last.powerW, current.powerW, threshold: powerDeltaWatts)
    }

    static func shouldSendEarly(lastSent: TeamSharedMetrics?, lastSentAt: Date?,
                                current: TeamSharedMetrics, now: Date) -> Bool {
        guard let lastSent, let lastSentAt else { return false }
        let elapsed = now.timeIntervalSince(lastSentAt)
        guard elapsed >= minInterval else { return false }
        return hasSignificantChange(from: lastSent, to: current)
    }

    private static func changed(_ a: Int?, _ b: Int?, threshold: Int) -> Bool {
        switch (a, b) {
        case (nil, nil):            return false
        case (nil, _?), (_?, nil):  return true
        case let (x?, y?):          return abs(x - y) >= threshold
        }
    }
}

/// 本次為何上傳（nil = 不上傳）
enum TeamUploadReason: Equatable {
    /// 一般位置節流通過（新定位）
    case regular
    /// 心率 / 功率顯著變化提前送
    case metricsChanged
    /// 使用者關閉分享，送一筆 null 清除伺服器舊值（繞過節流）
    case privacyClear
}

/// 位置上傳觸發判定（純函式；控制器在「新定位」與每 2 秒 tick 時呼叫）。依序：
/// 1. 定位非法 → 不送。
/// 2. 待隱私清除 → 送（繞過節流與 2 秒下限；失敗退避由呼叫端處理）。
/// 3. 新定位且 `PositionUploadThrottle` 通過 → 送（原規則不變：5 秒 / 50 m / 停車不送 / 30 秒心跳）。
/// 4. tick 觸發（無新定位）時，最後定位須在 `maxFixAge` 內（避免以過舊位置刷新 updated_at）。
/// 5. `TeamMetricsEarlySend` 成立 → 提前送。停車時也允許（位置不變但數值是新資訊），上限每 2 秒 1 筆。
enum TeamPositionUploadDecision {
    static func decide(fromNewLocation: Bool,
                       lastUpload: (coord: TeamCoordinate, at: Date)?,
                       fixCoord: TeamCoordinate,
                       fixAt: Date,
                       speedKmh: Double?,
                       now: Date,
                       maxFixAge: TimeInterval,
                       lastSentMetrics: TeamSharedMetrics?,
                       currentMetrics: TeamSharedMetrics,
                       pendingMetricsClear: Bool) -> TeamUploadReason? {
        guard fixCoord.isValid else { return nil }
        if pendingMetricsClear { return .privacyClear }
        if fromNewLocation,
           PositionUploadThrottle.shouldUpload(last: lastUpload, newCoord: fixCoord, now: now, speedKmh: speedKmh) {
            return .regular
        }
        if !fromNewLocation {
            let age = now.timeIntervalSince(fixAt)
            guard age >= 0, age <= maxFixAge else { return nil }
        }
        if TeamMetricsEarlySend.shouldSendEarly(lastSent: lastSentMetrics, lastSentAt: lastUpload?.at,
                                                current: currentMetrics, now: now) {
            return .metricsChanged
        }
        return nil
    }
}

/// 隊友數值新鮮度（純函式）：`updated_at` 距今 > 30 秒視為過期（UI 灰階 + 「x 秒前」）。
/// `updated_at` 由上傳端時鐘填寫，裝置間時鐘誤差會直接反映在秒數上（未來時間視為 0 秒）。
enum TeamMetricsFreshness {
    static let staleAfterSeconds: TimeInterval = 30

    /// 無時間戳視為過期（無從判斷新鮮度）；恰好 30 秒仍算新鮮，> 30 秒才過期。
    static func isStale(updatedAt: Date?, now: Date) -> Bool {
        guard let updatedAt else { return true }
        return now.timeIntervalSince(updatedAt) > staleAfterSeconds
    }

    /// 「12 秒前」「3 分鐘前」；無時間戳回傳 nil
    static func ageText(updatedAt: Date?, now: Date) -> String? {
        guard let updatedAt else { return nil }
        let s = max(0, Int(now.timeIntervalSince(updatedAt)))
        if s < 60 { return "\(s) 秒前" }
        return "\(s / 60) 分鐘前"
    }

    /// 「♥ 142」「⚡ 230 W」顯示文字；無資料顯示 "—"
    static func heartRateText(_ bpm: Int?) -> String { bpm.map { "\($0)" } ?? "—" }
    static func powerText(_ watts: Int?) -> String { watts.map { "\($0) W" } ?? "—" }
}

// MARK: - Distance

/// 與隊友的直線距離描述。直線距離無法判斷沿路線誰在前 / 後，所以只給距離與方位。
struct TeamGap: Equatable {
    var meters: Double
    /// 從自己指向隊友的方位角（0 = 北，順時針，0..<360）
    var bearingDegrees: Double
    var text: String
}

enum TeamDistance {
    static let earthRadiusMeters: Double = 6_371_000

    static func haversineMeters(_ a: TeamCoordinate, _ b: TeamCoordinate) -> Double {
        let lat1 = a.lat * .pi / 180, lat2 = b.lat * .pi / 180
        let dLat = (b.lat - a.lat) * .pi / 180
        let dLng = (b.lng - a.lng) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * earthRadiusMeters * asin(min(1, sqrt(h)))
    }

    /// 初始方位角（度，0..<360）
    static func bearingDegrees(from a: TeamCoordinate, to b: TeamCoordinate) -> Double {
        let lat1 = a.lat * .pi / 180, lat2 = b.lat * .pi / 180
        let dLng = (b.lng - a.lng) * .pi / 180
        let y = sin(dLng) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLng)
        let deg = atan2(y, x) * 180 / .pi
        let normalized = (deg + 360).truncatingRemainder(dividingBy: 360)
        return normalized.isFinite ? normalized : 0
    }

    /// 八方位中文
    static func compassName(_ degrees: Double) -> String {
        let names = ["北", "東北", "東", "東南", "南", "西南", "西", "西北"]
        guard degrees.isFinite else { return "—" }
        let d = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let idx = Int((d + 22.5) / 45) % 8
        return names[idx]
    }

    /// 例：「1.2 km・東北方」；任一座標非法回傳 nil
    static func gapDescription(from me: TeamCoordinate, to mate: TeamCoordinate) -> TeamGap? {
        guard me.isValid, mate.isValid else { return nil }
        let m = haversineMeters(me, mate)
        let bearing = bearingDegrees(from: me, to: mate)
        let text = m < 5 ? "就在附近" : "\(formatDistance(m))・\(compassName(bearing))方"
        return TeamGap(meters: m, bearingDegrees: bearing, text: text)
    }

    /// < 1 km 顯示整數公尺（"850 m"）；≥ 1 km 顯示一位小數（"1.2 km"）；非法值 "--"
    static func formatDistance(_ meters: Double) -> String {
        guard meters.isFinite, meters >= 0 else { return "--" }
        let rounded = meters.rounded()
        if rounded < 1000 { return "\(Int(rounded)) m" }
        return String(format: "%.1f km", meters / 1000)
    }
}

// MARK: - Date Coding（Supabase / Postgres timestamptz）

/// Postgres timestamptz 可能回傳 "2026-12-23T10:00:00.123456+00:00"、"2026-12-23 10:00:00+00"、
/// "2026-12-23T10:00:00Z" 等格式。先正規化（空白→T、小數截為 3 位、時區補 ":00"）再交給 ISO8601DateFormatter。
enum TeamDateCoding {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func format(_ date: Date) -> String {
        withFraction.string(from: date)
    }

    static func parse(_ raw: String) -> Date? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 19 else { return nil }
        // 日期與時間之間的空白
        let idx = s.index(s.startIndex, offsetBy: 10)
        if s[idx] == " " { s.replaceSubrange(idx...idx, with: "T") }

        guard let tIndex = s.firstIndex(of: "T") else { return nil }
        let datePart = String(s[..<tIndex])
        var timePart = String(s[s.index(after: tIndex)...])

        // 拆出時區
        var tz = "Z"
        if timePart.hasSuffix("Z") || timePart.hasSuffix("z") {
            timePart.removeLast()
        } else if let signIdx = timePart.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            tz = String(timePart[signIdx...])
            timePart = String(timePart[..<signIdx])
            if tz.count == 3 { tz += ":00" }                    // "+08" → "+08:00"
            else if tz.count == 5, !tz.contains(":") {          // "+0800" → "+08:00"
                tz.insert(":", at: tz.index(tz.startIndex, offsetBy: 3))
            }
        }

        // 小數秒截 / 補為 3 位
        var hasFraction = false
        if let dot = timePart.firstIndex(of: ".") {
            let whole = String(timePart[..<dot])
            var frac = String(timePart[timePart.index(after: dot)...].prefix(3))
            while frac.count < 3 { frac += "0" }
            timePart = whole + "." + frac
            hasFraction = true
        }

        let normalized = datePart + "T" + timePart + tz
        return hasFraction ? withFraction.date(from: normalized) : plain.date(from: normalized)
    }
}

/// 解碼時容許數字欄位以字串形式出現（Realtime 舊版 / 自訂 view 可能如此）。
/// internal：教練模式模型（CoachMode.swift）共用同一套 timestamptz 解碼。
extension KeyedDecodingContainer {
    func decodeLenientDouble(forKey key: Key) throws -> Double? {
        if try decodeNil(forKey: key) { return nil }
        if let d = try? decode(Double.self, forKey: key) { return d }
        if let s = try? decode(String.self, forKey: key) { return Double(s) }
        return nil
    }

    func decodeLenientDoubleIfPresent(forKey key: Key) throws -> Double? {
        guard contains(key) else { return nil }
        return try decodeLenientDouble(forKey: key)
    }

    /// 容錯整數：缺 key / null / 型別不符 / 非有限值一律回 nil，**永不 throw**
    /// （舊資料沒有此欄位、Realtime 送字串或小數時都不能讓整列解碼失敗）。
    func decodeLenientIntIfPresent(forKey key: Key) -> Int? {
        guard contains(key) else { return nil }
        if (try? decodeNil(forKey: key)) == true { return nil }
        // JSON true / false 不可被當成 1 / 0（功率 0 W 是真值，false 冒充成 0 W 會誤導）。
        // 數字 0 / 1 不會被 decode(Bool) 接受，此判斷只排除真正的布林值。
        if (try? decode(Bool.self, forKey: key)) != nil { return nil }
        if let i = try? decode(Int.self, forKey: key) { return i }
        let d: Double?
        if let v = try? decode(Double.self, forKey: key) {
            d = v
        } else if let s = try? decode(String.self, forKey: key) {
            d = Double(s.trimmingCharacters(in: .whitespaces))
        } else {
            d = nil
        }
        guard let d, d.isFinite, abs(d) < 1_000_000 else { return nil }
        return Int(d.rounded())
    }

    func decodeDateIfPresent(forKey key: Key) -> Date? {
        guard let s = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        return TeamDateCoding.parse(s)
    }
}

// MARK: - Models（對齊 Supabase 欄位）

/// public.teams
///
/// 教練模式新增欄位（coach_device_id / coach_nickname / purpose）皆為 Optional：
/// 伺服器尚未套用新 schema 時回傳的列沒有這些 key，decodeIfPresent 解為 nil，騎乘隊流程不受影響。
struct TeamRecord: Codable, Equatable {
    var id: String
    var code: String
    var createdAt: Date?
    var expiresAt: Date?
    /// 建立教練隊的裝置 device_id（用戶端自報，非驗證身分；見 CoachMode.swift 身分模型說明）
    var coachDeviceId: String?
    var coachNickname: String?
    /// "ride"（騎乘隊，預設）或 "coach"（教練隊）
    var purpose: String?

    enum CodingKeys: String, CodingKey {
        case id, code
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case coachDeviceId = "coach_device_id"
        case coachNickname = "coach_nickname"
        case purpose
    }

    init(id: String, code: String, createdAt: Date? = nil, expiresAt: Date? = nil,
         coachDeviceId: String? = nil, coachNickname: String? = nil, purpose: String? = nil) {
        self.id = id; self.code = code; self.createdAt = createdAt; self.expiresAt = expiresAt
        self.coachDeviceId = coachDeviceId; self.coachNickname = coachNickname; self.purpose = purpose
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        code = try c.decode(String.self, forKey: .code)
        createdAt = c.decodeDateIfPresent(forKey: .createdAt)
        expiresAt = c.decodeDateIfPresent(forKey: .expiresAt)
        coachDeviceId = try? c.decodeIfPresent(String.self, forKey: .coachDeviceId)
        coachNickname = try? c.decodeIfPresent(String.self, forKey: .coachNickname)
        purpose = try? c.decodeIfPresent(String.self, forKey: .purpose)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(code, forKey: .code)
        try c.encodeIfPresent(createdAt.map(TeamDateCoding.format), forKey: .createdAt)
        try c.encodeIfPresent(expiresAt.map(TeamDateCoding.format), forKey: .expiresAt)
        try c.encodeIfPresent(coachDeviceId, forKey: .coachDeviceId)
        try c.encodeIfPresent(coachNickname, forKey: .coachNickname)
        try c.encodeIfPresent(purpose, forKey: .purpose)
    }
}

/// public.team_members
struct TeamMember: Codable, Equatable, Identifiable {
    var memberId: String?
    var teamId: String
    var deviceId: String
    var nickname: String
    var joinedAt: Date?
    var lastSeenAt: Date?

    var id: String { deviceId }

    enum CodingKeys: String, CodingKey {
        case memberId = "id"
        case teamId = "team_id"
        case deviceId = "device_id"
        case nickname
        case joinedAt = "joined_at"
        case lastSeenAt = "last_seen_at"
    }

    init(memberId: String? = nil, teamId: String, deviceId: String, nickname: String,
         joinedAt: Date? = nil, lastSeenAt: Date? = nil) {
        self.memberId = memberId; self.teamId = teamId; self.deviceId = deviceId
        self.nickname = nickname; self.joinedAt = joinedAt; self.lastSeenAt = lastSeenAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memberId = try c.decodeIfPresent(String.self, forKey: .memberId)
        teamId = try c.decode(String.self, forKey: .teamId)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        joinedAt = c.decodeDateIfPresent(forKey: .joinedAt)
        lastSeenAt = c.decodeDateIfPresent(forKey: .lastSeenAt)
    }

    /// 上傳用：不送 id / joined_at（由資料庫預設）
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(teamId, forKey: .teamId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(nickname, forKey: .nickname)
        try c.encodeIfPresent(lastSeenAt.map(TeamDateCoding.format), forKey: .lastSeenAt)
    }
}

/// public.positions（每人只存最新一筆，不存軌跡）
///
/// hr_bpm / power_w（2026-12-24 新增，nullable）：
/// - 解碼容錯：舊資料 / 舊版 App 寫入的列 / 未套用 migration 的伺服器沒有這兩個 key → nil；
///   型別異常（字串、小數）也只會變 nil，不會讓整列解碼失敗。
/// - 編碼：`encode(to:)` 一律寫出兩個 key（無資料為 null，覆寫伺服器舊值）；
///   伺服器尚未 migration 時改用 `legacyPayload`（不含兩欄）。
struct TeamPosition: Codable, Equatable, Identifiable {
    var teamId: String
    var deviceId: String
    var nickname: String
    var lat: Double
    var lng: Double
    var speedKmh: Double?
    var heading: Double?
    var updatedAt: Date?
    var hrBpm: Int?
    var powerW: Int?

    var id: String { deviceId }
    var coordinate: TeamCoordinate { TeamCoordinate(lat: lat, lng: lng) }
    var metrics: TeamSharedMetrics { TeamSharedMetrics(hrBpm: hrBpm, powerW: powerW) }

    enum CodingKeys: String, CodingKey {
        case teamId = "team_id"
        case deviceId = "device_id"
        case nickname, lat, lng
        case speedKmh = "speed_kmh"
        case heading
        case updatedAt = "updated_at"
        case hrBpm = "hr_bpm"
        case powerW = "power_w"
    }

    /// 需要 migration 才存在的欄位名（降級判定與測試用）
    static let metricsColumnNames = [CodingKeys.hrBpm.rawValue, CodingKeys.powerW.rawValue]

    init(teamId: String, deviceId: String, nickname: String, lat: Double, lng: Double,
         speedKmh: Double? = nil, heading: Double? = nil, updatedAt: Date? = nil,
         hrBpm: Int? = nil, powerW: Int? = nil) {
        self.teamId = teamId; self.deviceId = deviceId; self.nickname = nickname
        self.lat = lat; self.lng = lng; self.speedKmh = speedKmh; self.heading = heading
        self.updatedAt = updatedAt
        self.hrBpm = hrBpm; self.powerW = powerW
    }

    /// 伺服器未套用 migration 時的上傳內容：與 2026-12-24 前的舊版 payload 完全相同（不含 hr_bpm / power_w）
    var legacyPayload: TeamPositionLegacyPayload { TeamPositionLegacyPayload(position: self) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        teamId = try c.decode(String.self, forKey: .teamId)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        guard let lat = try c.decodeLenientDouble(forKey: .lat),
              let lng = try c.decodeLenientDouble(forKey: .lng) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "lat / lng 缺少或格式錯誤"))
        }
        self.lat = lat
        self.lng = lng
        speedKmh = try c.decodeLenientDoubleIfPresent(forKey: .speedKmh)
        heading = try c.decodeLenientDoubleIfPresent(forKey: .heading)
        updatedAt = c.decodeDateIfPresent(forKey: .updatedAt)
        // 新欄位：缺 key / null / 格式錯誤 → nil；超出合理範圍（DB check 之外）也視為無資料
        hrBpm = TeamSharedMetrics.sanitizedHeartRate(c.decodeLenientIntIfPresent(forKey: .hrBpm))
        powerW = TeamSharedMetrics.sanitizedPower(c.decodeLenientIntIfPresent(forKey: .powerW))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try encodeBase(into: &c)
        // 一律寫出 key：nil 送 null，才能覆寫伺服器上的舊值（關閉分享 / 感測器斷線時清除）
        try c.encode(TeamSharedMetrics.sanitizedHeartRate(hrBpm), forKey: .hrBpm)
        try c.encode(TeamSharedMetrics.sanitizedPower(powerW), forKey: .powerW)
    }

    /// 舊欄位（2026-12-24 前即存在）的編碼，legacy payload 共用
    fileprivate func encodeBase(into c: inout KeyedEncodingContainer<CodingKeys>) throws {
        try c.encode(teamId, forKey: .teamId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(nickname, forKey: .nickname)
        try c.encode(lat, forKey: .lat)
        try c.encode(lng, forKey: .lng)
        // JSON 無法表示 NaN：非有限值一律送 null
        try c.encode(speedKmh.flatMap { $0.isFinite ? $0 : nil }, forKey: .speedKmh)
        try c.encode(heading.flatMap { $0.isFinite ? $0 : nil }, forKey: .heading)
        try c.encodeIfPresent(updatedAt.map(TeamDateCoding.format), forKey: .updatedAt)
    }
}

/// 降級 payload：不含 hr_bpm / power_w（伺服器尚未貼 migration SQL 時使用）
struct TeamPositionLegacyPayload: Encodable {
    let position: TeamPosition

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TeamPosition.CodingKeys.self)
        try position.encodeBase(into: &c)
    }
}
