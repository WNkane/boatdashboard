import Foundation
import Combine

// MARK: - Running Preferences

/// 跑步模式偏好設定（UserDefaults 單一 key，JSON 編碼）。
/// 新增欄位時解碼一律以 `decodeIfPresent` 帶預設值，舊資料可直接讀取，不需遞增 key 版本。
struct RunningPreferences: Codable, Equatable {
    /// 高心率警報門檻預設值。規劃文件定義為「LTHR + 3 bpm」但未給定數值，暫定 175 bpm（TBD，待使用者以實測 LTHR 校正）。
    static let defaultHighHRThresholdBpm = 175
    static let highHRThresholdRange      = 120...220
    /// 半馬目標配速 4:58/km（供心率漂移 Shadow 計算排除低速樣本）
    static let defaultTargetPaceSecPerKm = 298

    var highHRThresholdBpm: Int
    /// 每公里報時（可關）
    var kmSplitAnnouncementEnabled: Bool
    var targetPaceSecPerKm: Int
    /// 跑步儀表板選用的補給計畫；nil = 不使用
    var selectedFuelingPlanID: UUID?

    init(highHRThresholdBpm: Int = RunningPreferences.defaultHighHRThresholdBpm,
         kmSplitAnnouncementEnabled: Bool = true,
         targetPaceSecPerKm: Int = RunningPreferences.defaultTargetPaceSecPerKm,
         selectedFuelingPlanID: UUID? = nil) {
        self.highHRThresholdBpm         = RunningPreferences.clampedThreshold(highHRThresholdBpm)
        self.kmSplitAnnouncementEnabled = kmSplitAnnouncementEnabled
        self.targetPaceSecPerKm         = targetPaceSecPerKm
        self.selectedFuelingPlanID      = selectedFuelingPlanID
    }

    private enum CodingKeys: String, CodingKey {
        case highHRThresholdBpm, kmSplitAnnouncementEnabled, targetPaceSecPerKm, selectedFuelingPlanID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let threshold = try c.decodeIfPresent(Int.self, forKey: .highHRThresholdBpm)
            ?? RunningPreferences.defaultHighHRThresholdBpm
        self.highHRThresholdBpm         = RunningPreferences.clampedThreshold(threshold)
        self.kmSplitAnnouncementEnabled = try c.decodeIfPresent(Bool.self, forKey: .kmSplitAnnouncementEnabled) ?? true
        self.targetPaceSecPerKm         = try c.decodeIfPresent(Int.self, forKey: .targetPaceSecPerKm)
            ?? RunningPreferences.defaultTargetPaceSecPerKm
        self.selectedFuelingPlanID      = try c.decodeIfPresent(UUID.self, forKey: .selectedFuelingPlanID)
    }

    static func clampedThreshold(_ value: Int) -> Int {
        min(max(value, highHRThresholdRange.lowerBound), highHRThresholdRange.upperBound)
    }
}

// MARK: - Sport Settings Store

/// 運動模式與跑步 / 公路車偏好設定的持久化（UserDefaults）。
/// - 預設模式為 `.dragonBoat`，維持既有行為。
/// - 龍舟 / 跑步 / 公路車皆可選取。
/// - 運動進行中鎖定切換（由呼叫端傳入 `isSessionActive`）。
/// - 執行緒：主執行緒專用（策略見 `LocationManager` 型別說明）。
final class SportSettingsStore: ObservableObject {
    static let sportModeKey   = "selectedSportMode_v1"
    static let preferencesKey = "runningPreferences_v1"
    static let cyclingPreferencesKey = "cyclingPreferences_v1"

    @Published private(set) var sportMode: SportMode
    @Published var running: RunningPreferences {
        didSet { persistPreferences() }
    }
    @Published var cycling: CyclingPreferences {
        didSet { persistCyclingPreferences() }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let raw  = defaults.string(forKey: Self.sportModeKey) ?? ""
        let mode = SportMode(rawValue: raw) ?? .dragonBoat
        self.sportMode = Self.isSelectable(mode) ? mode : .dragonBoat
        if let data = defaults.data(forKey: Self.preferencesKey),
           let prefs = try? JSONDecoder().decode(RunningPreferences.self, from: data) {
            self.running = prefs
        } else {
            self.running = RunningPreferences()
        }
        if let data = defaults.data(forKey: Self.cyclingPreferencesKey),
           let prefs = try? JSONDecoder().decode(CyclingPreferences.self, from: data) {
            self.cycling = prefs
        } else {
            self.cycling = CyclingPreferences()
        }
    }

    /// 目前所有模式皆可選；保留此閘門供未來新增實驗模式使用
    static func isSelectable(_ mode: SportMode) -> Bool { true }

    /// 切換運動模式。運動進行中或模式不可選時回傳 false 且不變更。
    @discardableResult
    func select(_ mode: SportMode, isSessionActive: Bool) -> Bool {
        guard !isSessionActive, Self.isSelectable(mode) else { return false }
        guard mode != sportMode else { return true }
        sportMode = mode
        defaults.set(mode.rawValue, forKey: Self.sportModeKey)
        return true
    }

    /// 崩潰復原「繼續記錄」時強制切到 checkpoint 的模式（不受進行中鎖定限制）
    func forceSelectForRecovery(_ mode: SportMode) {
        guard Self.isSelectable(mode) else { return }
        sportMode = mode
        defaults.set(mode.rawValue, forKey: Self.sportModeKey)
    }

    private func persistPreferences() {
        if let data = try? JSONEncoder().encode(running) {
            defaults.set(data, forKey: Self.preferencesKey)
        }
    }

    private func persistCyclingPreferences() {
        if let data = try? JSONEncoder().encode(cycling) {
            defaults.set(data, forKey: Self.cyclingPreferencesKey)
        }
    }
}

// MARK: - Built-in Fueling Plan Template

extension FuelingPlan {
    static let templateNotice = "示意範本，賽前請依大會最新公告手冊核對水站公里數"

    /// 國道馬拉松半馬示意範本：5 / 10 / 15 km 能量膠 + 水、17.5 km 水 + 鹽錠，預告 200m。
    /// 水站距離為規劃示意值，必須依 2027 大會最新公告核對。
    static func nationalHighwayHalfMarathonTemplate() -> FuelingPlan {
        FuelingPlan(
            name: "國道馬半馬（示意範本）",
            sportMode: .running,
            officialDistanceMeters: 21_097.5,
            preAlertMeters: 200,
            stations: [
                AidStation(name: "5公里水站",    distanceMeters: 5_000,  actions: [.gel, .water], note: templateNotice),
                AidStation(name: "10公里水站",   distanceMeters: 10_000, actions: [.gel, .water], note: templateNotice),
                AidStation(name: "15公里水站",   distanceMeters: 15_000, actions: [.gel, .water], note: templateNotice),
                AidStation(name: "17.5公里水站", distanceMeters: 17_500, actions: [.water, .salt], note: templateNotice),
            ]
        )
    }
}

// MARK: - Formatting

enum RunFormat {
    /// 秒 → "h:mm:ss" 或 "m:ss"
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let s = Int(seconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// 配速（秒/公里）→ "m:ss"；nil / 非有限 / 超過 30 分鐘視為無效
    static func pace(_ secPerKm: Double?) -> String {
        guard let p = secPerKm, p.isFinite, p > 0, p < 30 * 60 else { return "--:--" }
        let s = Int(p.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 公尺 → "10.23"（公里，兩位小數）
    static func km(_ meters: Double) -> String {
        guard meters.isFinite else { return "--" }
        return String(format: "%.2f", meters / 1000)
    }

    /// 公里數顯示：整數不帶小數（"10"），否則最多兩位（"17.5"）
    static func kmLabel(_ meters: Double) -> String {
        guard meters.isFinite else { return "--" }
        let km = meters / 1000
        if abs(km - km.rounded()) < 0.0005 { return String(format: "%.0f", km) }
        var s = String(format: "%.2f", km)
        while s.hasSuffix("0") { s.removeLast() }
        return s
    }

    /// 校正修正量 "+180 m" / "-550 m"
    static func signedMeters(_ delta: Double) -> String {
        guard delta.isFinite else { return "--" }
        return String(format: "%+.0f m", delta)
    }
}
