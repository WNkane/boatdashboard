import Foundation
import SwiftUI
import SwiftData

// MARK: - SwiftData Models

@Model
class ActivityDataPoint {
    var timestamp: Date
    var speedKmh: Double
    var cadenceSpm: Int
    var heartRateBpm: Int
    var latitude: Double
    var longitude: Double
    var altitudeMeters: Double
    var activity: DragonBoatActivity?
    /// 公路車逐秒功率（W）。Optional：既有資料讀出為 nil（輕量遷移）；nil = 該秒無功率計
    var powerWatts: Int? = nil
    /// 跑步 GPX 路線投影距離（Shadow，公尺，已乘 scaleFactor）。Optional：無路線 / 既有資料為 nil
    var routeMatchedDistanceMeters: Double? = nil

    init(timestamp: Date, speedKmh: Double, cadenceSpm: Int,
         heartRateBpm: Int, latitude: Double, longitude: Double,
         altitudeMeters: Double) {
        self.timestamp      = timestamp
        self.speedKmh       = speedKmh
        self.cadenceSpm     = cadenceSpm
        self.heartRateBpm   = heartRateBpm
        self.latitude       = latitude
        self.longitude      = longitude
        self.altitudeMeters = altitudeMeters
    }
}

@Model
class DragonBoatActivity {
    var id: UUID
    var name: String
    var startTime: Date
    var endTime: Date?
    var totalDistanceMeters: Double
    var averageSpeedKmh: Double
    var maxSpeedKmh: Double
    var averageCadence: Double
    var maxCadence: Int
    var averageHeartRate: Int
    var maxHeartRate: Int
    var workoutName: String?
    @Relationship(deleteRule: .cascade, inverse: \ActivityDataPoint.activity)
    var dataPoints: [ActivityDataPoint] = []

    // ── 多運動欄位（全部 Optional，既有紀錄讀出為 nil，走 SwiftData 自動輕量遷移）──
    // nil 一律視為龍舟（既有紀錄）。不使用非 Optional + 預設值，避免舊 store 新增欄位時遷移失敗。
    var sportModeRaw: String? = nil
    var movingDurationSec: Double? = nil
    var gpsGapTotalSec: Double? = nil
    var calibrationEventsJSON: Data? = nil
    var fuelingPlanSnapshotJSON: Data? = nil
    /// 心率漂移 Shadow Mode（只記錄不播報）
    var cardiacDriftPercent: Double? = nil
    var cadenceLockSuspectedCount: Int? = nil
    var isRecoveredFromCrash: Bool? = nil
    /// GPX 路線投影 Shadow 統計（`RouteShadowSummary` JSON）；未附路線或非跑步紀錄為 nil
    var routeShadowSummaryJSON: Data? = nil

    // ── 公路車功率摘要（全部 Optional；無功率計或非公路車紀錄為 nil）──
    var averagePowerWatts: Double? = nil
    var maxPowerWatts: Int? = nil
    var normalizedPowerWatts: Double? = nil
    var intensityFactor: Double? = nil
    var trainingStressScore: Double? = nil
    /// 計算 IF / TSS 時使用的 FTP 快照
    var ftpWattsSnapshot: Int? = nil

    /// 課表執行摘要（`WorkoutExecutionSummary` JSON）；未依課表執行或既有紀錄為 nil（輕量遷移）
    var workoutSummaryJSON: Data? = nil

    /// 輸出甜蜜點單場樣本快取（`SweetSpotSampleEnvelope` JSON）；
    /// nil = 尚未計算，envelope.sample == nil = 已計算但不合格（輕量遷移）
    var sweetSpotSampleJSON: Data? = nil

    /// 主距離來源（`DistanceSourceKind.rawValue`：GPS / 路線校正 / 混合）；
    /// 既有紀錄、非跑步紀錄或舊 checkpoint 補結案為 nil = 未標註（輕量遷移）
    var distanceSourceRaw: String? = nil

    /// 室內測功儀場次摘要（`ErgSessionSummary` JSON）。
    /// 測功儀紀錄沿用 `sportModeRaw = "dragonBoat"`（不新增 SportMode），以此欄位非 nil 區分；
    /// 既有紀錄與水上龍舟紀錄為 nil（輕量遷移）
    var ergSummaryJSON: Data? = nil

    init(id: UUID = UUID(), name: String, startTime: Date,
         endTime: Date? = nil, totalDistanceMeters: Double,
         averageSpeedKmh: Double, maxSpeedKmh: Double,
         averageCadence: Double, maxCadence: Int,
         averageHeartRate: Int, maxHeartRate: Int,
         workoutName: String? = nil) {
        self.id                   = id
        self.name                 = name
        self.startTime            = startTime
        self.endTime              = endTime
        self.totalDistanceMeters  = totalDistanceMeters
        self.averageSpeedKmh      = averageSpeedKmh
        self.maxSpeedKmh          = maxSpeedKmh
        self.averageCadence       = averageCadence
        self.maxCadence           = maxCadence
        self.averageHeartRate     = averageHeartRate
        self.maxHeartRate         = maxHeartRate
        self.workoutName          = workoutName
    }

    var distanceKm: Double { totalDistanceMeters / 1000 }

    /// 主距離來源；未標註或值無法辨識為 nil
    var distanceSourceKind: DistanceSourceKind? {
        distanceSourceRaw.flatMap(DistanceSourceKind.init(rawValue:))
    }

    /// 運動模式：既有紀錄（sportModeRaw == nil）視為龍舟
    var sportMode: SportMode {
        sportModeRaw.flatMap(SportMode.init(rawValue:)) ?? .dragonBoat
    }

    /// 是否為室內測功儀紀錄（無 GPS 路線、距離多為估算）
    var isIndoorErg: Bool { ergSummaryJSON != nil }

    /// 室內測功儀摘要；非測功儀紀錄或 JSON 損毀為 nil
    var ergSummary: ErgSessionSummary? {
        ErgSessionSummary.decode(ergSummaryJSON)
    }

    /// 平均配速（秒/公里），優先使用移動時間；距離不足 50m 時為 nil
    var averagePaceSecPerKm: Double? {
        guard totalDistanceMeters > 50 else { return nil }
        let sec = movingDurationSec ?? Double(durationSeconds)
        guard sec > 0 else { return nil }
        return sec / (totalDistanceMeters / 1000)
    }

    var durationSeconds: Int {
        guard let end = endTime else { return 0 }
        return Int(end.timeIntervalSince(startTime))
    }

    var durationFormatted: String {
        let s = durationSeconds
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, sec)
            : String(format: "%d:%02d", m, sec)
    }

    var dateFormatted: String {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        return fmt.string(from: startTime)
    }
}

// MARK: - HRZone hex helper

extension HRZone {
    var colorHex: String {
        switch self {
        case .zone1: return "#999999"
        case .zone2: return "#3399FF"
        case .zone3: return "#33CC66"
        case .zone4: return "#FF8800"
        case .zone5: return "#FF2233"
        }
    }
}

// MARK: - Pending DataPoint (value type for in-memory accumulation)

struct PendingDataPoint {
    let timestamp: Date
    let speedKmh: Double
    let cadenceSpm: Int
    let heartRateBpm: Int
    let latitude: Double
    let longitude: Double
    let altitudeMeters: Double
    /// 公路車逐秒功率；其他模式為 nil
    var powerWatts: Int? = nil
    /// 跑步 GPX 路線投影距離（Shadow）；無路線或其他模式為 nil
    var routeMatchedDistanceMeters: Double? = nil
}

// MARK: - Heart Rate Zone

enum HRZone: Int {
    case zone1 = 1, zone2, zone3, zone4, zone5

    static func zone(for bpm: Int) -> HRZone {
        guard bpm > 0 else { return .zone1 }
        switch bpm {
        case ..<115: return .zone1
        case ..<138: return .zone2
        case ..<155: return .zone3
        case ..<171: return .zone4
        default:     return .zone5
        }
    }

    var label: String { "Z\(rawValue)" }

    var name: String {
        switch self {
        case .zone1: return "恢復"
        case .zone2: return "有氧基礎"
        case .zone3: return "有氧"
        case .zone4: return "臨界"
        case .zone5: return "最大強度"
        }
    }

    var color: Color {
        switch self {
        case .zone1: return Color(white: 0.6)
        case .zone2: return .blue
        case .zone3: return .green
        case .zone4: return .orange
        case .zone5: return .red
        }
    }
}

// MARK: - Workout Models

struct WorkoutInterval: Identifiable, Codable, Equatable {
    var id = UUID()
    var durationSeconds: Int
    var targetHeartRate: Int   // bpm
    /// 距離觸發門檻（公尺）。> 0 表示本段依距離切換，否則依 `durationSeconds` 切換。
    /// Optional：舊 JSON 無此欄位時 decode 為 nil（時間觸發），不需遞增課表儲存 key 版本。
    /// 僅跑步 / 公路車使用；龍舟執行流程不讀取此欄位。
    var targetDistanceMeters: Double? = nil

    /// 本段是否依距離觸發
    var isDistanceBased: Bool {
        guard let d = targetDistanceMeters else { return false }
        return d.isFinite && d > 0
    }

    var durationFormatted: String {
        let m = durationSeconds / 60
        let s = durationSeconds % 60
        return s == 0 ? "\(m)分" : "\(m):\(String(format: "%02d", s))"
    }
}

struct WorkoutPlan: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var intervals: [WorkoutInterval]
    /// 所屬運動模式 rawValue（JSON key `sportMode`）。
    /// 舊資料（`savedWorkouts_v3` 無此欄位）解碼為 nil，一律視為龍舟；以 String 儲存而非 `SportMode?`，
    /// 未來出現未知模式值時只影響該筆的歸屬，不會讓整份課表清單解碼失敗。
    var sportModeRaw: String?
    /// 課表備註（配速 / 功率 / 踏頻等區間模型無法表達的提示）。舊資料為 nil。
    var note: String?

    init(id: UUID = UUID(),
         name: String,
         intervals: [WorkoutInterval],
         sportMode: SportMode? = nil,
         note: String? = nil) {
        self.id           = id
        self.name         = name
        self.intervals    = intervals
        self.sportModeRaw = sportMode?.rawValue
        self.note         = note
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, intervals
        case sportModeRaw = "sportMode"
        case note
    }

    /// 運動模式：未標記（舊資料）或無法辨識的值視為龍舟
    var sportMode: SportMode {
        get { sportModeRaw.flatMap(SportMode.init(rawValue:)) ?? .dragonBoat }
        set { sportModeRaw = newValue.rawValue }
    }

    /// 相等性只比 `id`（既有行為）：課表建立後不會變更所屬模式（編輯器沿用原課表模式），
    /// 因此 `sportMode` 不納入比較不會造成同 id 不同模式的歧義。
    static func == (lhs: WorkoutPlan, rhs: WorkoutPlan) -> Bool { lhs.id == rhs.id }

    var totalDurationSeconds: Int { intervals.reduce(0) { $0 + $1.durationSeconds } }

    var totalDurationFormatted: String {
        let total = totalDurationSeconds
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? "\(h)h \(m)min" : "\(m)min"
    }
}

// MARK: - Training Record

struct TrainingRecord: Identifiable, Codable {
    var id = UUID()
    var date: Date
    var durationSeconds: Int
    var totalDistanceMeters: Double
    var averageSpeedKmh: Double
    var maxSpeedKmh: Double
    var totalElevationGain: Double
    var speedHistory: [Double]
    var cadenceHistory: [Int]
    var averageCadence: Double
    var maxCadence: Int
    var workoutName: String?
    var heartRateHistory: [Int]
    var averageHeartRate: Int
    var maxHeartRate: Int

    var distanceKm: Double { totalDistanceMeters / 1000 }

    var dateFormatted: String {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        return fmt.string(from: date)
    }

    var durationFormatted: String {
        let h = durationSeconds / 3600
        let m = (durationSeconds % 3600) / 60
        let s = durationSeconds % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
