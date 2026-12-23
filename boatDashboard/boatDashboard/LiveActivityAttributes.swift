import Foundation
#if canImport(ActivityKit)
import ActivityKit

// MARK: - Dragon Boat Live Activity Attributes

struct DragonBoatActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var speedKmh: Double
        var heartRate: Int
        var hrZoneName: String
        var hrZoneColorHex: String   // hex string, e.g. "#FF3366"
        var cadenceSpm: Int
        var elapsedSeconds: Int
        var distanceKm: Double
        var intervalIndex: Int       // 0 = 無課表
        var totalIntervals: Int
        var intervalRemainingSeconds: Int
    }

    var workoutName: String?
    var startTime: Date
}

// MARK: - Running Live Activity Attributes

struct RunningActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 配速（秒/公里）；nil = 無配速
        var paceSecPerKm: Double?
        /// 有效距離（公尺，>= 0）
        var distanceMeters: Double
        /// 即時心率（bpm）；0 = 無有效心率
        var heartRate: Int
        /// 距離下一水站剩餘公尺數；nil = 無下一水站
        var nextStationRemainMeters: Double?
        /// 下一水站名稱；無下一水站時為 nil
        var nextStationName: String?
        /// 場次是否暫停中
        var isPaused: Bool
        /// 累計移動時間（秒，>= 0）
        var movingDurationSec: Int
    }

    /// 對應 `RunningSessionController.activityUUID.uuidString`，供崩潰復原時比對接續（adopt）
    var sessionID: String
    /// 選用的補給計畫名稱（無則 nil）
    var planName: String?
    /// 場次開始時間
    var startTime: Date
}
#endif
