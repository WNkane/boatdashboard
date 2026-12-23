import Foundation

// MARK: - 車表欄位

/// 臨時車表模式（公路車）可顯示的欄位。rawValue 會持久化（UserDefaults），不可更改既有 case 名稱。
enum CyclingComputerField: String, CaseIterable, Codable, Identifiable {
    case power3s
    case speed
    case heartRate
    case movingTime
    case cadence
    case distance
    case normalizedPower
    case averagePower
    case elapsedTime
    case percentFTP
    case intensityFactor
    case trainingStressScore
    case averageSpeed

    var id: String { rawValue }

    /// 格子標籤
    var title: String {
        switch self {
        case .power3s:             return "功率（3 秒）"
        case .speed:               return "速度"
        case .heartRate:           return "心率"
        case .movingTime:          return "移動時間"
        case .cadence:             return "踏頻"
        case .distance:            return "距離"
        case .normalizedPower:     return "NP"
        case .averagePower:        return "平均功率"
        case .elapsedTime:         return "總經過"
        case .percentFTP:          return "%FTP"
        case .intensityFactor:     return "IF"
        case .trainingStressScore: return "TSS"
        case .averageSpeed:        return "平均速度"
        }
    }

    var unit: String {
        switch self {
        case .power3s, .normalizedPower, .averagePower: return "W"
        case .speed, .averageSpeed:                     return "km/h"
        case .heartRate:                                return "bpm"
        case .cadence:                                  return "rpm"
        case .distance:                                 return "km"
        case .percentFTP:                               return "%"
        case .movingTime, .elapsedTime,
             .intensityFactor, .trainingStressScore:    return ""
        }
    }

    /// 欄位值文字；缺值一律 `--`（不以 0 冒充）
    func formattedValue(_ s: CyclingComputerSnapshot) -> String {
        switch self {
        case .power3s:             return CyclingFormat.watts(s.threeSecPowerWatts)
        case .speed:               return Self.speed(s.speedKmh)
        case .heartRate:
            guard let bpm = s.heartRateBpm, bpm > 0 else { return "--" }
            return "\(bpm)"
        case .movingTime:          return Self.duration(s.movingDurationSec)
        case .cadence:
            // 0 rpm 為真實值（滑行）；nil = 無踏頻來源
            guard let rpm = s.cadenceRpm, rpm >= 0 else { return "--" }
            return "\(rpm)"
        case .distance:
            guard let m = s.distanceMeters, m.isFinite, m >= 0 else { return "--" }
            return RunFormat.km(m)
        case .normalizedPower:     return CyclingFormat.watts(s.normalizedPowerWatts)
        case .averagePower:        return CyclingFormat.watts(s.averagePowerWatts)
        case .elapsedTime:         return Self.duration(s.elapsedDurationSec)
        case .percentFTP:
            guard let p = s.percentFTP, p.isFinite else { return "--" }
            return "\(Int(p.rounded()))"
        case .intensityFactor:     return CyclingFormat.intensity(s.intensityFactor)
        case .trainingStressScore: return CyclingFormat.tss(s.trainingStressScore)
        case .averageSpeed:        return Self.speed(s.averageSpeedKmh)
        }
    }

    private static func speed(_ kmh: Double?) -> String {
        guard let kmh, kmh.isFinite, kmh >= 0 else { return "--" }
        return String(format: "%.1f", kmh)
    }

    private static func duration(_ sec: Double?) -> String {
        guard let sec, sec.isFinite, sec >= 0 else { return "--" }
        return RunFormat.duration(sec)
    }
}

/// 車表顯示用的數值快照（純值型別；由 View 從控制器與定位組出，可單元測試格式化）。
/// nil = 無資料（顯示 `--`）。
struct CyclingComputerSnapshot: Equatable {
    var threeSecPowerWatts: Double?
    /// 有效 GPS 速度（`EffectiveGPSSpeed`）；GPS 不可用 / 過期為 nil
    var speedKmh: Double?
    var heartRateBpm: Int?
    var movingDurationSec: Double?
    var elapsedDurationSec: Double?
    var cadenceRpm: Int?
    var distanceMeters: Double?
    var normalizedPowerWatts: Double?
    var averagePowerWatts: Double?
    var percentFTP: Double?
    var intensityFactor: Double?
    var trainingStressScore: Double?

    /// 平均速度 = 距離 / 移動時間（移動時間 < 1 秒時為 nil）
    var averageSpeedKmh: Double? {
        guard let d = distanceMeters, let t = movingDurationSec,
              d.isFinite, t.isFinite, d >= 0, t >= 1 else { return nil }
        return d / t * 3.6
    }

    /// 待機預覽：全部無資料
    static let empty = CyclingComputerSnapshot()
}

// MARK: - 車表版面（2x2）

/// 四格欄位配置。不允許重複：指定的欄位已在其他格時兩格交換。
struct CyclingComputerLayout: Equatable {
    static let slotCount = 4
    static let defaultFields: [CyclingComputerField] = [.power3s, .speed, .heartRate, .movingTime]
    static let `default` = CyclingComputerLayout(validatedFields: defaultFields)

    private(set) var fields: [CyclingComputerField]

    private init(validatedFields: [CyclingComputerField]) {
        self.fields = validatedFields
    }

    /// 欄位數不為 4 或有重複時退回預設版面
    init(fields: [CyclingComputerField]) {
        self.fields = Self.isValid(fields) ? fields : Self.defaultFields
    }

    static func isValid(_ fields: [CyclingComputerField]) -> Bool {
        fields.count == slotCount && Set(fields).count == slotCount
    }

    /// 將 field 指定到 slot；該欄位已在其他格時兩格交換（維持不重複）。slot 越界時不變更。
    mutating func assign(_ field: CyclingComputerField, toSlot slot: Int) {
        guard fields.indices.contains(slot) else { return }
        if let other = fields.firstIndex(of: field), other != slot {
            fields.swapAt(other, slot)
        } else {
            fields[slot] = field
        }
    }

    // MARK: 持久化（rawValue 字串陣列 JSON）

    /// 損毀、未知欄位值、數量不符或重複 → 預設版面
    static func decode(_ data: Data?) -> CyclingComputerLayout {
        guard let data,
              let raws = try? JSONDecoder().decode([String].self, from: data) else { return .default }
        let parsed = raws.compactMap(CyclingComputerField.init(rawValue:))
        guard parsed.count == raws.count, isValid(parsed) else { return .default }
        return CyclingComputerLayout(validatedFields: parsed)
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(fields.map(\.rawValue))
    }
}

/// 車表版面的 UserDefaults 儲存
struct CyclingComputerLayoutStore {
    static let storageKey = "cyclingComputerLayout_v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> CyclingComputerLayout {
        CyclingComputerLayout.decode(defaults.data(forKey: Self.storageKey))
    }

    func save(_ layout: CyclingComputerLayout) {
        guard let data = layout.encoded() else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

// MARK: - 有效 GPS 速度

/// 定位速度樣本（`CLLocation` 的必要欄位，與 CoreLocation 解耦以便測試）
struct GPSSpeedSample: Equatable {
    /// m/s；< 0 = 無效（CoreLocation 慣例）
    var speedMps: Double
    var horizontalAccuracy: Double
    var timestamp: Date
}

/// 自動暫停與車表速度顯示用的「有效 GPS 速度」（純函式）。
/// 速度 ≥ 0、水平精度 0...65 m、定位時間距今 ≤ 5 秒（容許 1 秒時鐘抖動的未來值）且不早於場次開始，
/// 否則為 nil。不使用 `LocationManager.speed`（速度 < 0 時寫 0、無新定位時殘留舊值）。
enum EffectiveGPSSpeed {
    static let maxHorizontalAccuracyMeters: Double = 65
    static let maxAgeSec: TimeInterval = 5
    static let maxFutureSkewSec: TimeInterval = 1

    static func kmh(sample: GPSSpeedSample?, now: Date, notBefore: Date?) -> Double? {
        guard let s = sample else { return nil }
        guard s.speedMps.isFinite, s.speedMps >= 0 else { return nil }
        guard s.horizontalAccuracy.isFinite, s.horizontalAccuracy >= 0,
              s.horizontalAccuracy <= maxHorizontalAccuracyMeters else { return nil }
        let age = now.timeIntervalSince(s.timestamp)
        guard age.isFinite, age <= maxAgeSec, age >= -maxFutureSkewSec else { return nil }
        if let notBefore, s.timestamp < notBefore { return nil }
        return s.speedMps * 3.6
    }
}

// MARK: - 自動暫停 / 恢復引擎

struct AutoPauseConfig: Equatable {
    /// 低於此速度（km/h，不含）持續 `pauseAfterSec` 秒 → 自動暫停
    static let defaultPauseBelowKmh: Double = 3
    static let defaultPauseAfterSec: Double = 5
    /// 高於此速度（km/h，不含）持續 `resumeAfterSec` 秒 → 自動恢復；同條件亦用於「武裝」
    static let defaultResumeAboveKmh: Double = 5
    static let defaultResumeAfterSec: Double = 2
    /// 兩個樣本間隔超過此秒數視為不連續（背景延遲 / 時鐘跳動），計時重置
    static let defaultMaxSampleGapSec: Double = 3

    var pauseBelowKmh  = Self.defaultPauseBelowKmh
    var pauseAfterSec  = Self.defaultPauseAfterSec
    var resumeAboveKmh = Self.defaultResumeAboveKmh
    var resumeAfterSec = Self.defaultResumeAfterSec
    var maxSampleGapSec = Self.defaultMaxSampleGapSec
}

/// 引擎判斷時的場次狀態（由控制器依 phase + pauseReason 提供）
enum AutoPauseSessionState: Equatable {
    case running
    case autoPaused
    /// 手動暫停：永不自動恢復
    case manuallyPaused
}

enum AutoPauseAction: Equatable {
    case none
    case pause
    case resume
}

/// 自動暫停 / 恢復（純邏輯，1Hz 輸入）。
///
/// - 武裝：開始後須先「高於恢復門檻持續 resumeAfterSec 秒」才會啟用自動暫停（避免停在起點就被暫停）；
///   本場武裝後持續有效。
/// - 騎乘中：速度 < pauseBelowKmh 連續 pauseAfterSec 秒 → `.pause`（第一個低速樣本起算，1Hz 為第 6 個樣本）。
/// - 自動暫停中：速度 > resumeAboveKmh 連續 resumeAfterSec 秒 → `.resume`（1Hz 為第 3 個樣本）。
/// - 遲滯區間（pauseBelow...resumeAbove，含端點）：兩邊計時皆重置，不觸發任一邊。
/// - 手動暫停中：計時清空、不做任何動作。
/// - 速度 nil（GPS 不可用 / 過期）：不暫停也不恢復，計時重置，`isSpeedUnavailable = true`。
/// - 時間戳重複或倒退：忽略該樣本；大幅倒退（> maxSampleGap 秒）或間隔過大：計時重置後以此樣本重新起算。
struct AutoPauseEngine: Equatable {
    let config: AutoPauseConfig
    let isEnabled: Bool

    private(set) var isArmed = false
    private(set) var isSpeedUnavailable = false
    private(set) var lowSpeedSince: Date?
    private(set) var highSpeedSince: Date?
    private(set) var lastSampleAt: Date?

    init(config: AutoPauseConfig = AutoPauseConfig(), isEnabled: Bool) {
        self.config = config
        self.isEnabled = isEnabled
    }

    /// 清除計時（武裝狀態保留）。手動暫停 / 手動繼續 / 自動動作後呼叫。
    mutating func resetTimers() {
        lowSpeedSince  = nil
        highSpeedSince = nil
    }

    mutating func ingest(now: Date, speedKmh: Double?, state: AutoPauseSessionState) -> AutoPauseAction {
        guard isEnabled else {
            resetTimers()
            isSpeedUnavailable = false
            return .none
        }

        if let last = lastSampleAt {
            let dt = now.timeIntervalSince(last)
            guard dt.isFinite else { return .none }
            if dt < -config.maxSampleGapSec {
                // 時鐘大幅回撥：重新起算
                resetTimers()
            } else if dt <= 0 {
                // 重複或小幅倒退：忽略
                return .none
            } else if dt > config.maxSampleGapSec {
                resetTimers()
            }
        }
        lastSampleAt = now

        guard let v = speedKmh, v.isFinite, v >= 0 else {
            resetTimers()
            isSpeedUnavailable = true
            return .none
        }
        isSpeedUnavailable = false

        switch state {
        case .manuallyPaused:
            resetTimers()
            return .none

        case .running:
            if v < config.pauseBelowKmh {
                highSpeedSince = nil
                guard isArmed else { lowSpeedSince = nil; return .none }
                let since = lowSpeedSince ?? now
                lowSpeedSince = since
                if now.timeIntervalSince(since) >= config.pauseAfterSec {
                    resetTimers()
                    return .pause
                }
                return .none
            } else if v > config.resumeAboveKmh {
                lowSpeedSince = nil
                let since = highSpeedSince ?? now
                highSpeedSince = since
                if !isArmed, now.timeIntervalSince(since) >= config.resumeAfterSec {
                    isArmed = true
                }
                return .none
            } else {
                resetTimers()
                return .none
            }

        case .autoPaused:
            lowSpeedSince = nil
            guard v > config.resumeAboveKmh else {
                highSpeedSince = nil
                return .none
            }
            let since = highSpeedSince ?? now
            highSpeedSince = since
            if now.timeIntervalSince(since) >= config.resumeAfterSec {
                resetTimers()
                return .resume
            }
            return .none
        }
    }
}
