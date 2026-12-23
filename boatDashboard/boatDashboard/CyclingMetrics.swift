import Foundation

// MARK: - Cycling Preferences

/// 公路車偏好設定（UserDefaults 單一 key，JSON 編碼；新增欄位一律 `decodeIfPresent` 帶預設值）。
/// 預設值中標示 TBD 者為暫定值，待使用者實測後調整。
struct CyclingPreferences: Codable, Equatable {
    static let defaultFTPWatts = 180
    static let ftpRange        = 50...600

    /// 爬坡超功率警戒（暫定：110% FTP、持續 30 秒、冷卻 180 秒，TBD）
    static let defaultOverPowerPercentFTP = 110
    static let overPowerPercentRange      = 80...200
    static let defaultOverPowerSustainSec = 30
    static let overPowerSustainRange      = 5...300
    static let defaultOverPowerCooldownSec = 180
    static let overPowerCooldownRange      = 30...900

    /// 定時補給（暫定：補水每 15 分鐘、能量膠每 45 分鐘，TBD）
    static let defaultDrinkIntervalMin = 15
    static let drinkIntervalRange      = 5...120
    static let defaultGelIntervalMin   = 45
    static let gelIntervalRange        = 10...180

    var ftpWatts: Int
    var overPowerAlertEnabled: Bool
    var overPowerPercentFTP: Int
    var overPowerSustainSec: Int
    var overPowerCooldownSec: Int
    var drinkReminderEnabled: Bool
    var drinkIntervalMin: Int
    var gelReminderEnabled: Bool
    var gelIntervalMin: Int
    /// 輸出甜蜜點超限語音提醒（可關，下一場生效）
    var sweetSpotAlertEnabled: Bool
    /// 自動暫停 / 恢復（依有效 GPS 速度；門檻見 `AutoPauseConfig`）。預設開，可於設定頁關閉，下一場生效。
    /// 舊 JSON 無此欄位時解碼為預設值（key 不遞增）。
    var autoPauseEnabled: Bool

    init(ftpWatts: Int = CyclingPreferences.defaultFTPWatts,
         overPowerAlertEnabled: Bool = true,
         overPowerPercentFTP: Int = CyclingPreferences.defaultOverPowerPercentFTP,
         overPowerSustainSec: Int = CyclingPreferences.defaultOverPowerSustainSec,
         overPowerCooldownSec: Int = CyclingPreferences.defaultOverPowerCooldownSec,
         drinkReminderEnabled: Bool = true,
         drinkIntervalMin: Int = CyclingPreferences.defaultDrinkIntervalMin,
         gelReminderEnabled: Bool = true,
         gelIntervalMin: Int = CyclingPreferences.defaultGelIntervalMin,
         sweetSpotAlertEnabled: Bool = true,
         autoPauseEnabled: Bool = true) {
        self.ftpWatts              = Self.clamp(ftpWatts, Self.ftpRange)
        self.overPowerAlertEnabled = overPowerAlertEnabled
        self.overPowerPercentFTP   = Self.clamp(overPowerPercentFTP, Self.overPowerPercentRange)
        self.overPowerSustainSec   = Self.clamp(overPowerSustainSec, Self.overPowerSustainRange)
        self.overPowerCooldownSec  = Self.clamp(overPowerCooldownSec, Self.overPowerCooldownRange)
        self.drinkReminderEnabled  = drinkReminderEnabled
        self.drinkIntervalMin      = Self.clamp(drinkIntervalMin, Self.drinkIntervalRange)
        self.gelReminderEnabled    = gelReminderEnabled
        self.gelIntervalMin        = Self.clamp(gelIntervalMin, Self.gelIntervalRange)
        self.sweetSpotAlertEnabled = sweetSpotAlertEnabled
        self.autoPauseEnabled      = autoPauseEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case ftpWatts, overPowerAlertEnabled, overPowerPercentFTP, overPowerSustainSec, overPowerCooldownSec
        case drinkReminderEnabled, drinkIntervalMin, gelReminderEnabled, gelIntervalMin
        case sweetSpotAlertEnabled
        case autoPauseEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CyclingPreferences()
        self.init(
            ftpWatts:              try c.decodeIfPresent(Int.self,  forKey: .ftpWatts) ?? d.ftpWatts,
            overPowerAlertEnabled: try c.decodeIfPresent(Bool.self, forKey: .overPowerAlertEnabled) ?? d.overPowerAlertEnabled,
            overPowerPercentFTP:   try c.decodeIfPresent(Int.self,  forKey: .overPowerPercentFTP) ?? d.overPowerPercentFTP,
            overPowerSustainSec:   try c.decodeIfPresent(Int.self,  forKey: .overPowerSustainSec) ?? d.overPowerSustainSec,
            overPowerCooldownSec:  try c.decodeIfPresent(Int.self,  forKey: .overPowerCooldownSec) ?? d.overPowerCooldownSec,
            drinkReminderEnabled:  try c.decodeIfPresent(Bool.self, forKey: .drinkReminderEnabled) ?? d.drinkReminderEnabled,
            drinkIntervalMin:      try c.decodeIfPresent(Int.self,  forKey: .drinkIntervalMin) ?? d.drinkIntervalMin,
            gelReminderEnabled:    try c.decodeIfPresent(Bool.self, forKey: .gelReminderEnabled) ?? d.gelReminderEnabled,
            gelIntervalMin:        try c.decodeIfPresent(Int.self,  forKey: .gelIntervalMin) ?? d.gelIntervalMin,
            sweetSpotAlertEnabled: (try? c.decodeIfPresent(Bool.self, forKey: .sweetSpotAlertEnabled)) ?? d.sweetSpotAlertEnabled,
            autoPauseEnabled:      (try? c.decodeIfPresent(Bool.self, forKey: .autoPauseEnabled)) ?? d.autoPauseEnabled
        )
    }

    /// 超功率門檻（W）
    var overPowerThresholdWatts: Double { Double(ftpWatts) * Double(overPowerPercentFTP) / 100 }

    var overPowerAlertConfig: PowerOverThresholdAlertConfig {
        PowerOverThresholdAlertConfig(thresholdWatts: overPowerThresholdWatts,
                                      sustainSec: Double(overPowerSustainSec),
                                      cooldownSec: Double(overPowerCooldownSec))
    }

    var fuelingReminderConfig: CyclingFuelingReminderConfig {
        CyclingFuelingReminderConfig(drinkIntervalSec: drinkReminderEnabled ? Double(drinkIntervalMin) * 60 : nil,
                                     gelIntervalSec: gelReminderEnabled ? Double(gelIntervalMin) * 60 : nil)
    }

    static func clamp(_ v: Int, _ r: ClosedRange<Int>) -> Int { min(max(v, r.lowerBound), r.upperBound) }
}

// MARK: - Sensor Fusion（功率 / 踏頻來源與新鮮度）

enum CyclingCadenceSource: String, Equatable {
    /// 獨立 CSC 踏頻器（0x1816）
    case csc
    /// 功率計內建曲柄資料（0x2A63 bit5）
    case powerMeter

    var label: String {
        switch self {
        case .csc:        return "踏頻器"
        case .powerMeter: return "功率計"
        }
    }
}

struct CyclingCadenceReading: Equatable {
    var rpm: Int
    var source: CyclingCadenceSource
}

/// 每秒 tick 時決定採用的功率 / 踏頻值（純函式）。
/// - 功率：功率計連線且 < 3 秒內有封包 → 最新瞬時功率（負值以 0 計）；連線但 ≥ 3 秒無封包 → 0；未連線 → nil
/// - 踏頻：獨立 CSC（已連線且送過曲柄資料）優先；否則才用功率計內建曲柄資料。
///   同一秒只採用單一來源，CSC 失去新鮮度時歸零而不改用功率計數值（禁止兩來源混寫）。
enum CyclingSensorFusion {
    static let staleAfterSec: TimeInterval = 3

    static func isFresh(lastPacketAt: Date?, now: Date) -> Bool {
        guard let at = lastPacketAt else { return false }
        let age = now.timeIntervalSince(at)
        return age.isFinite && age >= -1 && age < staleAfterSec
    }

    static func powerWatts(isConnected: Bool, lastPacketAt: Date?, latestWatts: Int?, now: Date) -> Int? {
        guard isConnected else { return nil }
        guard isFresh(lastPacketAt: lastPacketAt, now: now), let w = latestWatts else { return 0 }
        return CyclingPowerParser.clampedPowerWatts(w)
    }

    struct CadenceInput {
        var isConnected: Bool
        var lastPacketAt: Date?
        var calculator: CrankCadenceCalculator
    }

    static func cadence(csc: CadenceInput, powerMeter: CadenceInput, now: Date) -> CyclingCadenceReading? {
        if csc.isConnected && csc.calculator.hasReceivedData {
            let rpm = isFresh(lastPacketAt: csc.lastPacketAt, now: now) ? csc.calculator.rpm(now: now) : 0
            return CyclingCadenceReading(rpm: rpm, source: .csc)
        }
        if powerMeter.isConnected && powerMeter.calculator.hasReceivedData {
            let rpm = isFresh(lastPacketAt: powerMeter.lastPacketAt, now: now) ? powerMeter.calculator.rpm(now: now) : 0
            return CyclingCadenceReading(rpm: rpm, source: .powerMeter)
        }
        return nil
    }
}

// MARK: - 3 秒平均功率

/// 最近 N 個逐秒功率樣本的平均（含 0 W，滑行 / 斷訊歸零的秒數一併計入）
struct RollingPowerAverage: Equatable {
    let windowSize: Int
    private(set) var samples: [Int] = []

    init(windowSize: Int = 3) { self.windowSize = max(1, windowSize) }

    mutating func add(_ watts: Int) {
        samples.append(max(0, watts))
        if samples.count > windowSize { samples.removeFirst(samples.count - windowSize) }
    }

    mutating func reset() { samples.removeAll() }

    /// 尚無樣本時為 nil
    var average: Double? {
        guard !samples.isEmpty else { return nil }
        return Double(samples.reduce(0, +)) / Double(samples.count)
    }
}

// MARK: - Normalized Power / IF / TSS

/// Coggan Normalized Power：逐秒功率 → 30 秒滑動平均 → 四次方 → 平均 → 開四次方根。
/// - 只輸入「有功率計資料」的移動秒數（含 0 W）；暫停期間不輸入，暫停前後的樣本視為連續（不重設 30 秒視窗）。
/// - 樣本數未滿 30 秒時 NP 為 nil。
struct NormalizedPowerCalculator: Equatable {
    static let rollingWindowSec = 30

    private var window: [Int] = []
    private var windowSum = 0
    private var fourthPowerSum: Double = 0
    private var fourthPowerCount = 0

    private(set) var sampleCount = 0
    private(set) var powerSum = 0
    private(set) var maxPower = 0

    mutating func add(_ watts: Int) {
        let w = max(0, watts)
        sampleCount += 1
        powerSum    += w
        maxPower     = max(maxPower, w)

        window.append(w)
        windowSum += w
        if window.count > Self.rollingWindowSec {
            windowSum -= window.removeFirst()
        }
        if window.count == Self.rollingWindowSec {
            let avg = Double(windowSum) / Double(Self.rollingWindowSec)
            fourthPowerSum   += avg * avg * avg * avg
            fourthPowerCount += 1
        }
    }

    var normalizedPower: Double? {
        guard fourthPowerCount > 0 else { return nil }
        return pow(fourthPowerSum / Double(fourthPowerCount), 0.25)
    }

    /// 平均功率（含 0 W）
    var averagePower: Double? {
        sampleCount > 0 ? Double(powerSum) / Double(sampleCount) : nil
    }
}

enum TrainingLoad {
    /// IF = NP / FTP
    static func intensityFactor(normalizedPower: Double?, ftpWatts: Int) -> Double? {
        guard let np = normalizedPower, np.isFinite, ftpWatts > 0 else { return nil }
        return np / Double(ftpWatts)
    }

    /// TSS = (秒數 × NP × IF) / (FTP × 3600) × 100
    static func trainingStressScore(durationSec: Double, normalizedPower: Double?, ftpWatts: Int) -> Double? {
        guard let np = normalizedPower, durationSec.isFinite, durationSec >= 0,
              let intensity = intensityFactor(normalizedPower: np, ftpWatts: ftpWatts) else { return nil }
        return (durationSec * np * intensity) / (Double(ftpWatts) * 3600) * 100
    }

    /// %FTP
    static func percentFTP(watts: Double?, ftpWatts: Int) -> Double? {
        guard let w = watts, w.isFinite, ftpWatts > 0 else { return nil }
        return w / Double(ftpWatts) * 100
    }
}

// MARK: - Power Zone（Coggan 7 區，以 %FTP 判定）

enum PowerZone: Int, CaseIterable, Equatable {
    case z1 = 1, z2, z3, z4, z5, z6, z7

    /// 各區上限（%FTP，含）。Z7 無上限。
    static let upperBoundsPercent: [Double] = [55, 75, 90, 105, 120, 150]

    static func zone(percentFTP: Double) -> PowerZone {
        guard percentFTP.isFinite else { return .z1 }
        for (i, upper) in upperBoundsPercent.enumerated() where percentFTP <= upper {
            return PowerZone(rawValue: i + 1)!
        }
        return .z7
    }

    static func zone(watts: Double?, ftpWatts: Int) -> PowerZone? {
        TrainingLoad.percentFTP(watts: watts, ftpWatts: ftpWatts).map { zone(percentFTP: $0) }
    }

    var label: String { "Z\(rawValue)" }

    var name: String {
        switch self {
        case .z1: return "恢復"
        case .z2: return "耐力"
        case .z3: return "節奏"
        case .z4: return "閾值"
        case .z5: return "最大攝氧"
        case .z6: return "無氧"
        case .z7: return "神經肌肉"
        }
    }
}

// MARK: - 爬坡超功率警戒

struct PowerOverThresholdAlertConfig: Equatable {
    var thresholdWatts: Double
    var sustainSec: Double
    var cooldownSec: Double
    /// 樣本最小間隔（秒）：小於此值（含倒序 / 重複）忽略；0.8 容許 1Hz timer 抖動
    var minSampleIntervalSec: Double = 0.8
    /// 兩個超標樣本間隔超過此值即重新計數（暫停、復原、時鐘跳動）
    var consecutiveMaxGapSec: Double = 2
    /// 時鐘大幅回撥（早於上一樣本超過此秒數）：重設後重新累計
    var clockRollbackResetSec: Double = 60
}

struct PowerOverThresholdDecision: Equatable {
    var shouldAnnounce: Bool
    /// 已持續超標達 sustainSec
    var isSustainedOver: Bool
    /// 目前連續超標秒數
    var consecutiveOverSec: Int
    var sampleIgnored: Bool = false
}

/// 以 3 秒平均功率判斷持續超過門檻（純邏輯，1Hz 輸入）。
/// - 連續 sustainSec 秒 > 門檻 → 播報；之後冷卻 cooldownSec 秒內不重複播報
/// - 功率無效（nil：無功率計）→ 連續計數歸零
/// - 不以坡度作為條件（坡度來源 GPS 高度雜訊大；規劃僅定義門檻 / 持續秒數 / 冷卻）
struct PowerOverThresholdAlertEngine: Equatable {
    let config: PowerOverThresholdAlertConfig

    private(set) var consecutiveOverSec = 0
    private(set) var lastAlertAt: Date?
    private var lastOverAt: Date?
    private var lastSampleAt: Date?
    private var lastDecision = PowerOverThresholdDecision(shouldAnnounce: false, isSustainedOver: false,
                                                          consecutiveOverSec: 0)

    init(config: PowerOverThresholdAlertConfig) {
        self.config = config
    }

    /// 暫停 / 繼續時重設連續計數（冷卻時間戳保留）
    mutating func resetWindow() {
        consecutiveOverSec = 0
        lastOverAt   = nil
        lastSampleAt = nil
        lastDecision = PowerOverThresholdDecision(shouldAnnounce: false, isSustainedOver: false, consecutiveOverSec: 0)
    }

    mutating func ingest(timestamp now: Date, threeSecPowerWatts: Double?) -> PowerOverThresholdDecision {
        if let last = lastSampleAt, now.timeIntervalSince(last) < -config.clockRollbackResetSec {
            resetWindow()
        }
        if let last = lastSampleAt, now.timeIntervalSince(last) < config.minSampleIntervalSec {
            var ignored = lastDecision
            ignored.shouldAnnounce = false
            ignored.sampleIgnored  = true
            return ignored
        }
        lastSampleAt = now

        if let p = threeSecPowerWatts, p.isFinite, p > config.thresholdWatts {
            var continues = false
            if consecutiveOverSec > 0, let prev = lastOverAt {
                let gap = now.timeIntervalSince(prev)
                continues = gap > 0 && gap <= config.consecutiveMaxGapSec
            }
            consecutiveOverSec = continues ? consecutiveOverSec + 1 : 1
            lastOverAt = now
        } else {
            consecutiveOverSec = 0
            lastOverAt = nil
        }

        let sustained = Double(consecutiveOverSec) >= config.sustainSec
        var decision = PowerOverThresholdDecision(shouldAnnounce: false, isSustainedOver: sustained,
                                                  consecutiveOverSec: consecutiveOverSec)
        if sustained {
            if let last = lastAlertAt {
                let since = now.timeIntervalSince(last)
                // since < 0：時鐘回撥使冷卻時間戳落在未來，視為無有效冷卻
                decision.shouldAnnounce = since < 0 || since >= config.cooldownSec
            } else {
                decision.shouldAnnounce = true
            }
            if decision.shouldAnnounce { lastAlertAt = now }
        }
        lastDecision = decision
        return decision
    }
}

// MARK: - 定時補水 / 吃膠提醒

enum CyclingFuelingKind: String, Equatable, CaseIterable {
    case drink
    case gel

    var label: String {
        switch self {
        case .drink: return "補水"
        case .gel:   return "能量膠"
        }
    }
}

struct CyclingFuelingReminderConfig: Equatable {
    /// nil = 關閉
    var drinkIntervalSec: Double?
    var gelIntervalSec: Double?
}

/// 依移動時間定時提醒（純邏輯）。
/// - 第一次提醒在移動時間達到一個間隔時；之後每隔一個間隔
/// - 一次跨越多個間隔（例如 tick 延遲）只提醒一次，下次時間推進到第一個尚未到達的倍數
/// - 移動時間倒退或非有限值時忽略
struct CyclingFuelingReminder: Equatable {
    let config: CyclingFuelingReminderConfig
    private(set) var nextDrinkAtSec: Double?
    private(set) var nextGelAtSec: Double?
    private var lastMovingSec: Double = 0

    init(config: CyclingFuelingReminderConfig) {
        self.config = config
        nextDrinkAtSec = config.drinkIntervalSec.flatMap { $0 > 0 ? $0 : nil }
        nextGelAtSec   = config.gelIntervalSec.flatMap { $0 > 0 ? $0 : nil }
    }

    mutating func ingest(movingSec: Double) -> [CyclingFuelingKind] {
        guard movingSec.isFinite, movingSec >= lastMovingSec else { return [] }
        lastMovingSec = movingSec
        var due: [CyclingFuelingKind] = []
        if let next = nextDrinkAtSec, let interval = config.drinkIntervalSec, movingSec >= next {
            due.append(.drink)
            nextDrinkAtSec = Self.advance(next, interval: interval, past: movingSec)
        }
        if let next = nextGelAtSec, let interval = config.gelIntervalSec, movingSec >= next {
            due.append(.gel)
            nextGelAtSec = Self.advance(next, interval: interval, past: movingSec)
        }
        return due
    }

    /// 距下一次提醒的秒數；關閉時為 nil
    func remainingSec(_ kind: CyclingFuelingKind, movingSec: Double) -> Double? {
        let next = kind == .drink ? nextDrinkAtSec : nextGelAtSec
        return next.map { max(0, $0 - movingSec) }
    }

    private static func advance(_ next: Double, interval: Double, past moving: Double) -> Double {
        let steps = floor((moving - next) / interval) + 1
        return next + interval * steps
    }
}

// MARK: - Announcements

enum CyclingAnnouncement: Equatable {
    case start
    case finish
    case overPower(watts: Int, thresholdWatts: Int)
    case fueling([CyclingFuelingKind])
    /// 依課表開始騎乘：取代 `.start`，合併「開始騎乘」與第 1 段說明（避免高優先級打斷低優先級開始播報）
    case workoutStarted(total: Int, first: WorkoutInterval)
    /// 進入課表第 index 段（1-based）
    case workoutSegment(index: Int, total: Int, interval: WorkoutInterval)
    case workoutCompleted
    case workoutEndedEarly
    /// 輸出甜蜜點超限提醒：目前近 1 分鐘平均心率與對應時長推估上限（數字夾合法範圍）
    case sweetSpot(currentBpm: Int, capBpm: Int)
    /// 自動暫停 / 自動繼續（低優先級，不蓋過超功率 / 補給 / 課表播報）
    case autoPaused
    case autoResumed

    var priority: AnnouncementPriority {
        switch self {
        case .overPower, .fueling:                  return .high
        case .workoutStarted, .workoutSegment,
             .workoutCompleted, .workoutEndedEarly: return .high
        case .sweetSpot:                            return InRaceAdvisoryKind.sweetSpot.priority
        case .start, .finish:                       return .low
        case .autoPaused, .autoResumed:             return .low
        }
    }

    var text: String {
        switch self {
        case .start:
            return "開始騎乘"
        case .finish:
            return "騎乘結束"
        case let .overPower(watts, threshold):
            return "功率過高，目前\(watts)瓦，超過門檻\(threshold)瓦，請降低強度"
        case let .fueling(kinds):
            let hasDrink = kinds.contains(.drink), hasGel = kinds.contains(.gel)
            switch (hasDrink, hasGel) {
            case (true, true):  return "補給時間，請吃能量膠並補水"
            case (false, true): return "補給時間，請吃能量膠"
            case (true, false): return "補水時間，請喝水"
            default:            return ""
            }
        case let .workoutStarted(total, first):
            return "開始騎乘，" + WorkoutAnnouncementText.segment(index: 1, total: total, interval: first)
        case let .workoutSegment(index, total, interval):
            return WorkoutAnnouncementText.segment(index: index, total: total, interval: interval)
        case .workoutCompleted:
            return WorkoutAnnouncementText.completed
        case .workoutEndedEarly:
            return WorkoutAnnouncementText.endedEarly
        case let .sweetSpot(currentBpm, capBpm):
            let cur = RunningAnnouncementText.clampedHeartRateBpm(currentBpm)
            let cap = RunningAnnouncementText.clampedHeartRateBpm(capBpm)
            return "心率已超過甜蜜點上限，目前約\(cur)，上限約\(cap)，建議降一點功率"
        case .autoPaused:
            return "已自動暫停"
        case .autoResumed:
            return "已自動繼續"
        }
    }
}

extension TrainingAudioManager {
    /// 公路車播報：與跑步共用動態壓低與優先佇列
    func announce(_ announcement: CyclingAnnouncement) {
        let text = announcement.text
        guard !text.isEmpty else { return }
        speak(text, priority: announcement.priority)
    }
}
