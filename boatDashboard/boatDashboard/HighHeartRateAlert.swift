import Foundation

// MARK: - Config

struct HighHeartRateAlertConfig: Equatable {
    /// 單一門檻（例：LTHR + 3 bpm）
    var thresholdBpm: Int
    /// 一般持續時間門檻（秒）
    var sustainSec: Double            = 30
    /// 上坡（grade > uphillGradePercent）時放寬的持續時間門檻（秒）
    var uphillSustainSec: Double      = 45
    var uphillGradePercent: Double    = 3.0
    /// 視窗內有效樣本佔比下限（以 1Hz 計）
    var minValidRatio: Double         = 0.8
    /// 播報後冷卻
    var cooldownSec: Double           = 180
    /// 冷卻期間二次提醒：高出門檻超過此值且持續 sustainSec，且距上次播報至少 escalationMinGapSec
    var escalationMarginBpm: Int      = 5
    var escalationMinGapSec: Double   = 90
    /// 上坡判定：最近 uphillSustainSec 視窗內「有坡度資料」的樣本佔比下限；不足視為坡度來源不可用（不放寬）
    var uphillGradeMinCoverage: Double = 0.8
    /// 樣本最小間隔（秒）：小於此值（含時間倒序 / 重複）的樣本一律忽略，防止 >1Hz 灌水灌大有效樣本數；
    /// 取 0.8 秒以容許 1Hz timer 抖動
    var minSampleIntervalSec: Double  = 0.8
    /// 連續超標計數的最大取樣間隔：兩個超標樣本間隔超過此值（例如由 checkpoint 復原、時鐘跳動）即重新計數
    var consecutiveMaxGapSec: Double  = 2
    /// 系統時鐘大幅回撥：樣本時間早於上一個樣本超過此秒數時，視為時鐘重設而非亂序樣本——
    /// 清空視窗後重新開始累計，否則之後所有樣本都會被當成「倒序」忽略，直到時鐘追回原時間點
    var clockRollbackResetSec: Double = 60

    init(thresholdBpm: Int) {
        self.thresholdBpm = thresholdBpm
    }
}

// MARK: - Sample

struct HeartRateAlertSample: Equatable {
    var timestamp: Date
    /// nil = 無有效心率（斷線、超過 5 秒未收到封包等）
    var heartRateBpm: Int?
    /// 坡度（%）；nil = 坡度來源不可用（不放寬）
    var gradePercent: Double?
    /// 由 `CadenceLockDetector` 或其他來源判定
    var cadenceLockSuspected: Bool

    init(timestamp: Date, heartRateBpm: Int?, gradePercent: Double? = nil, cadenceLockSuspected: Bool = false) {
        self.timestamp            = timestamp
        self.heartRateBpm         = heartRateBpm
        self.gradePercent         = gradePercent
        self.cadenceLockSuspected = cadenceLockSuspected
    }
}

// MARK: - Decision / Persisted State

struct HighHeartRateAlertDecision: Equatable {
    /// 需要播報高心率語音警報
    var shouldAnnounce: Bool
    /// 視窗條件成立（持續超標）
    var isSustainedHigh: Bool
    /// 條件成立但因 cadence lock 被抑制（UI 小圖示提示檢查配戴）
    var suppressedByCadenceLock: Bool
    /// 本次使用的持續時間門檻（30 或 45 秒）
    var requiredSustainSec: Double
    /// 樣本因時間倒序 / 重複 / 間隔過短被忽略（其餘欄位沿用上一次判定，且必不播報）
    var sampleIgnored: Bool = false
}

/// checkpoint 持久化欄位
struct HighHRAlertPersistedState: Codable, Equatable {
    var lastAlertAt: Date?
    var consecutiveHighSec: Int
    var lastHighExceedAt: Date?

    init(lastAlertAt: Date? = nil, consecutiveHighSec: Int = 0, lastHighExceedAt: Date? = nil) {
        self.lastAlertAt        = lastAlertAt
        self.consecutiveHighSec = consecutiveHighSec
        self.lastHighExceedAt   = lastHighExceedAt
    }
}

// MARK: - High Heart Rate Alert Engine

/// 單一門檻高心率警報（純邏輯，1Hz 輸入）。
/// - 最近 N 秒（30；上坡 45）視窗內有效樣本佔比 ≥ 80%，且所有有效樣本皆 > 門檻 → 條件成立
/// - 上坡判定：最近 45 秒視窗內坡度平均 > 3%（且坡度資料涵蓋 ≥ 80% 樣本），不以單點瞬時坡度決定
/// - 條件成立但視窗內有 cadence lock 疑似樣本 → 抑制語音
/// - 播報後冷卻 3 分鐘；冷卻中若高出門檻 > 5 bpm 持續成立且距上次 ≥ 90 秒，允許二次提醒
/// - 時間倒序、重複或間隔 < 0.8 秒的樣本忽略
/// - 暫停期間呼叫端不輸入樣本；resume 時呼叫 `resetWindow()`
struct HighHeartRateAlertEngine {
    let config: HighHeartRateAlertConfig

    private(set) var lastAlertAt: Date?
    private(set) var consecutiveHighSec: Int = 0
    private(set) var lastHighExceedAt: Date?

    private var window: [HeartRateAlertSample] = []
    private var lastSampleAt: Date?
    private var lastDecision = HighHeartRateAlertDecision(shouldAnnounce: false,
                                                          isSustainedHigh: false,
                                                          suppressedByCadenceLock: false,
                                                          requiredSustainSec: 0)

    init(config: HighHeartRateAlertConfig, restored: HighHRAlertPersistedState? = nil) {
        self.config = config
        if let r = restored {
            lastAlertAt        = r.lastAlertAt
            consecutiveHighSec = r.consecutiveHighSec
            lastHighExceedAt   = r.lastHighExceedAt
        }
    }

    var persistedState: HighHRAlertPersistedState {
        HighHRAlertPersistedState(lastAlertAt: lastAlertAt,
                                  consecutiveHighSec: consecutiveHighSec,
                                  lastHighExceedAt: lastHighExceedAt)
    }

    mutating func resetWindow() {
        window.removeAll()
        consecutiveHighSec = 0
        lastSampleAt = nil
    }

    mutating func ingest(_ sample: HeartRateAlertSample) -> HighHeartRateAlertDecision {
        let now = sample.timestamp

        // 時鐘大幅回撥：重設視窗與連續計數（冷卻時間戳落在未來的情況由下方 since < 0 分支處理）
        if let last = lastSampleAt, now.timeIntervalSince(last) < -config.clockRollbackResetSec {
            resetWindow()
            lastSampleAt     = nil
            lastHighExceedAt = nil
        }

        // 時間倒序 / 重複 / >1Hz 灌水：忽略，不進視窗、不改計數
        if let last = lastSampleAt, now.timeIntervalSince(last) < config.minSampleIntervalSec {
            var ignored = lastDecision
            ignored.shouldAnnounce = false
            ignored.sampleIgnored  = true
            return ignored
        }
        lastSampleAt = now

        // 輸入正規化：非正心率視為無效；非有限坡度視為不可用
        var s = sample
        if let hr = s.heartRateBpm, hr <= 0 { s.heartRateBpm = nil }
        if let g = s.gradePercent, !g.isFinite { s.gradePercent = nil }

        // 連續超標秒數（checkpoint 用）：與上一個超標樣本間隔需在 consecutiveMaxGapSec 內才累加
        if let hr = s.heartRateBpm, hr > config.thresholdBpm {
            var continues = false
            if consecutiveHighSec > 0, let prev = lastHighExceedAt {
                let gap = now.timeIntervalSince(prev)
                continues = gap > 0 && gap <= config.consecutiveMaxGapSec
            }
            consecutiveHighSec = continues ? consecutiveHighSec + 1 : 1
            lastHighExceedAt = now
        } else {
            consecutiveHighSec = 0
        }

        window.append(s)
        let maxSpan = max(config.sustainSec, config.uphillSustainSec)
        window.removeAll { now.timeIntervalSince($0.timestamp) >= maxSpan }

        let required = isUphill(now: now) ? config.uphillSustainSec : config.sustainSec

        let sustained = isSustained(above: config.thresholdBpm, span: required, now: now)
        var decision = HighHeartRateAlertDecision(shouldAnnounce: false,
                                                  isSustainedHigh: sustained,
                                                  suppressedByCadenceLock: false,
                                                  requiredSustainSec: required)
        defer { lastDecision = decision }
        guard sustained else { return decision }

        let lockInWindow = window.contains {
            now.timeIntervalSince($0.timestamp) < required && $0.cadenceLockSuspected
        }
        if lockInWindow {
            decision.suppressedByCadenceLock = true
            return decision
        }

        if let last = lastAlertAt {
            let since = now.timeIntervalSince(last)
            if since < 0 {
                // 復原資料或時鐘回撥使 lastAlertAt 落在未來：視為無有效冷卻，不讓警報被無限期壓住
                decision.shouldAnnounce = true
            } else if since >= config.cooldownSec {
                decision.shouldAnnounce = true
            } else if since >= config.escalationMinGapSec,
                      isSustained(above: config.thresholdBpm + config.escalationMarginBpm,
                                  span: required, now: now) {
                decision.shouldAnnounce = true
            }
        } else {
            decision.shouldAnnounce = true
        }

        if decision.shouldAnnounce { lastAlertAt = now }
        return decision
    }

    /// 上坡判定：最近 uphillSustainSec 視窗內坡度平均 > uphillGradePercent，
    /// 且有坡度資料的樣本佔比 ≥ uphillGradeMinCoverage。單點瞬時坡度不足以放寬門檻。
    private func isUphill(now: Date) -> Bool {
        let inSpan = window.filter { now.timeIntervalSince($0.timestamp) < config.uphillSustainSec }
        let grades = inSpan.compactMap { $0.gradePercent }
        guard !grades.isEmpty,
              Double(grades.count) >= Double(inSpan.count) * config.uphillGradeMinCoverage else { return false }
        let mean = grades.reduce(0, +) / Double(grades.count)
        return mean > config.uphillGradePercent
    }

    /// 視窗涵蓋完整 span 秒、有效樣本數 ≥ span × minValidRatio，且所有有效樣本皆 > bpm
    private func isSustained(above bpm: Int, span: Double, now: Date) -> Bool {
        let inSpan = window.filter { now.timeIntervalSince($0.timestamp) < span }
        guard let oldest = inSpan.first,
              now.timeIntervalSince(oldest.timestamp) >= span - 1 else { return false }
        let valid = inSpan.compactMap { $0.heartRateBpm }
        guard Double(valid.count) >= span * config.minValidRatio else { return false }
        return valid.allSatisfy { $0 > bpm }
    }
}

// MARK: - Cadence Lock Detector

/// Cadence Lock（光學心率鎖定步頻）偵測：
/// 步頻有效，且 10 秒內心率突升 > 12 bpm，同時 |HR − cadenceSPM| ≤ 3 → 疑似鎖定。
/// 疑似狀態在 |HR − cadence| ≤ 3 期間持續；每次進入疑似狀態累計一次 `suspectedCount`。
/// 解除後 `reentryDebounceSec` 內再次進入視為同一次鎖定（HR 在步頻附近抖動），不重複計數。
/// 心率無效（nil / ≤ 0）時立即解除並清空近期心率，回傳 false。
struct CadenceLockDetector {
    static let jumpWindowSec: Double = 10
    static let jumpBpm: Int          = 12
    static let matchToleranceBpm: Int = 3
    /// 取與 jumpWindowSec 相同：突升證據會在 recentHR 保留 10 秒，期間解除再進入屬同一事件
    static let reentryDebounceSec: Double = 10
    /// 時鐘大幅回撥（早於上一樣本超過此秒數）：清空近期心率後重新開始，而非永久當成倒序樣本忽略
    static let clockRollbackResetSec: Double = 60

    private(set) var isSuspected: Bool = false
    private(set) var suspectedCount: Int

    private var recentHR: [(timestamp: Date, bpm: Int)] = []
    private var lastReleasedAt: Date?
    private var lastTimestamp: Date?

    init(restoredCount: Int = 0) {
        self.suspectedCount = restoredCount
    }

    /// - Parameter cadenceSpm: 步頻（步/分），nil、非有限值或 ≤ 0 代表步頻無效
    mutating func ingest(timestamp: Date, heartRateBpm: Int?, cadenceSpm: Double?) -> Bool {
        // 時鐘大幅回撥：舊時間軸的突升證據與解除時間不再有意義
        if let last = lastTimestamp, timestamp.timeIntervalSince(last) < -Self.clockRollbackResetSec {
            release(at: timestamp)
            recentHR.removeAll()
            lastReleasedAt = nil
            lastTimestamp  = nil
        }
        // 時間倒序 / 重複樣本：忽略，維持現狀
        if let last = lastTimestamp, timestamp <= last { return isSuspected }
        lastTimestamp = timestamp

        guard let hr = heartRateBpm, hr > 0 else {
            release(at: timestamp)
            recentHR.removeAll()
            return false
        }
        recentHR.append((timestamp: timestamp, bpm: hr))
        recentHR.removeAll { timestamp.timeIntervalSince($0.timestamp) > Self.jumpWindowSec }

        guard let cad = cadenceSpm, cad.isFinite, cad > 0 else {
            release(at: timestamp)
            return false
        }
        let matches = abs(Double(hr) - cad) <= Double(Self.matchToleranceBpm)
        if !matches {
            release(at: timestamp)
            return false
        }
        if isSuspected { return true }

        let minRecent = recentHR.map { $0.bpm }.min() ?? hr
        if hr - minRecent > Self.jumpBpm {
            isSuspected = true
            let isReentry = lastReleasedAt.map {
                timestamp.timeIntervalSince($0) < Self.reentryDebounceSec
            } ?? false
            if !isReentry { suspectedCount += 1 }
        }
        return isSuspected
    }

    private mutating func release(at timestamp: Date) {
        if isSuspected { lastReleasedAt = timestamp }
        isSuspected = false
    }
}

// MARK: - Heart Rate Freshness

/// 跑步警報 / 統計用的心率有效性判斷（純函式）。
/// 感測器斷線或停止送值時，上層保存的心率數字不會歸零（BLE 斷線不回呼、HealthKit 停止後保留最後一筆），
/// 若直接沿用會讓高心率警報對著過期數值持續判定。因此以「最後一次收到 > 0 心率的時間」判斷新鮮度。
enum HeartRateFreshness {
    /// BLE 心率帶：1Hz 推送，超過 5 秒未收到封包視為無效
    static let bleMaxAgeSec: TimeInterval = 5
    /// Apple Watch（HealthKit）：取樣間隔不固定，沿用 HealthKit 查詢視窗 60 秒（TBD：實測後再調整）
    static let appleWatchMaxAgeSec: TimeInterval = 60

    static func maxAge(for source: HeartRateSourceKind) -> TimeInterval? {
        switch source {
        case .ble:        return bleMaxAgeSec
        case .appleWatch: return appleWatchMaxAgeSec
        case .none:       return nil
        }
    }

    /// - Returns: 有效心率；無來源、≤ 0、從未收到、時間戳在未來超過 1 秒（時鐘回撥）或過期時為 nil
    static func validBpm(_ bpm: Int,
                         source: HeartRateSourceKind,
                         lastReceivedAt: Date?,
                         now: Date) -> Int? {
        guard bpm > 0, let maxAge = maxAge(for: source), let at = lastReceivedAt else { return nil }
        let age = now.timeIntervalSince(at)
        guard age.isFinite, age >= -1, age <= maxAge else { return nil }
        return bpm
    }
}

/// 心率來源種類（`LocationManager.HeartRateSource` 為其別名；獨立宣告以便純邏輯測試不依賴 CoreLocation）
enum HeartRateSourceKind: Equatable {
    case ble, appleWatch, none
}
