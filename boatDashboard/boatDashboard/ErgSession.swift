import Foundation

// MARK: - 室內測功儀：場次純邏輯模組（Foundation only）
//
// 包含：偏好設定、防漂移節拍器、距離追蹤器（估算 / 手動校正 / FTMS）、
// 手動點按計槳、多來源槳頻仲裁器，以及場次摘要模型。

// MARK: - Preferences

/// 室內測功儀使用者偏好設定（持久化於 UserDefaults，缺欄或損毀自動退回預設值）
struct ErgPreferences: Codable, Equatable {
    static let storageKey = "ergPreferences_v1"
    static let defaultMetersPerStroke: Double = 2.5
    static let metersPerStrokeRange: ClosedRange<Double> = 1.0...5.0
    static let defaultMetronomeSPM: Int = 70
    static let metronomeSPMRange: ClosedRange<Int> = 30...120
    static let maxTargetDistanceMeters: Double = 500_000
    static let maxTargetDurationSec: Double = 86_400

    var sensitivityRaw: String
    var wristRaw: String
    var paddleSideRaw: String
    var metersPerStroke: Double
    var metronomeEnabled: Bool
    var metronomeSPM: Int
    var metronomeHaptic: Bool
    var targetDistanceMeters: Double?
    var targetDurationSec: Double?

    init(sensitivityRaw: String = ErgSensitivity.medium.rawValue,
         wristRaw: String = ErgWristSide.left.rawValue,
         paddleSideRaw: String = ErgPaddleSide.left.rawValue,
         metersPerStroke: Double = ErgPreferences.defaultMetersPerStroke,
         metronomeEnabled: Bool = false,
         metronomeSPM: Int = ErgPreferences.defaultMetronomeSPM,
         metronomeHaptic: Bool = true,
         targetDistanceMeters: Double? = nil,
         targetDurationSec: Double? = nil) {
        self.sensitivityRaw       = sensitivityRaw
        self.wristRaw             = wristRaw
        self.paddleSideRaw        = paddleSideRaw
        self.metersPerStroke      = metersPerStroke
        self.metronomeEnabled     = metronomeEnabled
        self.metronomeSPM         = metronomeSPM
        self.metronomeHaptic      = metronomeHaptic
        self.targetDistanceMeters = targetDistanceMeters
        self.targetDurationSec    = targetDurationSec
    }

    private enum CodingKeys: String, CodingKey {
        case sensitivityRaw
        case wristRaw
        case paddleSideRaw
        case metersPerStroke
        case metronomeEnabled
        case metronomeSPM
        case metronomeHaptic
        case targetDistanceMeters
        case targetDurationSec
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = ErgPreferences(
            sensitivityRaw: try c.decodeIfPresent(String.self, forKey: .sensitivityRaw)
                ?? ErgSensitivity.medium.rawValue,
            wristRaw: try c.decodeIfPresent(String.self, forKey: .wristRaw)
                ?? ErgWristSide.left.rawValue,
            paddleSideRaw: try c.decodeIfPresent(String.self, forKey: .paddleSideRaw)
                ?? ErgPaddleSide.left.rawValue,
            metersPerStroke: try c.decodeIfPresent(Double.self, forKey: .metersPerStroke)
                ?? Self.defaultMetersPerStroke,
            metronomeEnabled: try c.decodeIfPresent(Bool.self, forKey: .metronomeEnabled)
                ?? false,
            metronomeSPM: try c.decodeIfPresent(Int.self, forKey: .metronomeSPM)
                ?? Self.defaultMetronomeSPM,
            metronomeHaptic: try c.decodeIfPresent(Bool.self, forKey: .metronomeHaptic)
                ?? true,
            targetDistanceMeters: try c.decodeIfPresent(Double.self, forKey: .targetDistanceMeters),
            targetDurationSec: try c.decodeIfPresent(Double.self, forKey: .targetDurationSec)
        )
        self = raw.clamped()
    }

    var sensitivity: ErgSensitivity {
        get { ErgSensitivity(rawValue: sensitivityRaw) ?? .medium }
        set { sensitivityRaw = newValue.rawValue }
    }

    var wrist: ErgWristSide {
        get { ErgWristSide(rawValue: wristRaw) ?? .left }
        set { wristRaw = newValue.rawValue }
    }

    var paddleSide: ErgPaddleSide {
        get { ErgPaddleSide(rawValue: paddleSideRaw) ?? .left }
        set { paddleSideRaw = newValue.rawValue }
    }

    /// 配戴手腕 × 槳側偵測校準
    var calibration: ErgStrokeCalibration {
        ErgStrokeCalibration(wrist: wrist, paddleSide: paddleSide)
    }

    /// 夾到合法範圍並消毒非法 rawValue / 非有限數值
    func clamped() -> ErgPreferences {
        let safeSens = (ErgSensitivity(rawValue: sensitivityRaw) ?? .medium).rawValue
        let safeWrist = (ErgWristSide(rawValue: wristRaw) ?? .left).rawValue
        let safePaddleSide = (ErgPaddleSide(rawValue: paddleSideRaw) ?? .left).rawValue
        let safeMPS: Double
        if metersPerStroke.isFinite {
            safeMPS = min(max(metersPerStroke, Self.metersPerStrokeRange.lowerBound),
                          Self.metersPerStrokeRange.upperBound)
        } else {
            safeMPS = Self.defaultMetersPerStroke
        }
        let safeSPM = min(max(metronomeSPM, Self.metronomeSPMRange.lowerBound),
                          Self.metronomeSPMRange.upperBound)
        let safeDist: Double? = targetDistanceMeters.flatMap { v in
            (v.isFinite && v > 0) ? min(v, Self.maxTargetDistanceMeters) : nil
        }
        let safeDur: Double? = targetDurationSec.flatMap { v in
            (v.isFinite && v > 0) ? min(v, Self.maxTargetDurationSec) : nil
        }
        return ErgPreferences(
            sensitivityRaw: safeSens,
            wristRaw: safeWrist,
            paddleSideRaw: safePaddleSide,
            metersPerStroke: safeMPS,
            metronomeEnabled: metronomeEnabled,
            metronomeSPM: safeSPM,
            metronomeHaptic: metronomeHaptic,
            targetDistanceMeters: safeDist,
            targetDurationSec: safeDur
        )
    }

    static func load(from defaults: UserDefaults = .standard) -> ErgPreferences {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(ErgPreferences.self, from: data) else {
            return ErgPreferences()
        }
        return decoded.clamped()
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(clamped()) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

// MARK: - Metronome Engine

/// 絕對拍序防漂移節拍器（純邏輯，時間由呼叫端注入）。
///
/// 設計規則：
/// - 首拍在 `start(at:spm:)` 之後一個完整間隔（`t + 60 / spm`），避免開始瞬間突兀響一聲。
/// - 以錨點時間 + 絕對拍序計算每拍時刻，不因 tick 抖動累積漂移。
/// - 落後多拍時（例如系統延遲）只回傳最新一拍，避免連珠砲補響。
/// - `setSPM(_:at:)` 執行中改速時以 `at` 重新定錨，新節奏於下一拍生效且不跳拍。
struct ErgMetronomeEngine: Equatable {
    private(set) var isRunning: Bool = false
    private(set) var spm: Int = ErgPreferences.defaultMetronomeSPM

    /// 目前速率段的起始錨點時間（秒）
    private var anchorTime: Double?
    /// 錨點當下已播出的絕對拍序（下一拍為 `anchorBeatIndex + 1`）
    private var anchorBeatIndex: Int = 0
    /// 累計已播出的最新絕對拍序
    private var emittedBeatIndex: Int = 0

    init(spm: Int = ErgPreferences.defaultMetronomeSPM) {
        self.spm = Self.clampedSPM(spm)
    }

    static func clampedSPM(_ value: Int) -> Int {
        min(max(value, ErgPreferences.metronomeSPMRange.lowerBound),
            ErgPreferences.metronomeSPMRange.upperBound)
    }

    var intervalSec: Double {
        60.0 / Double(spm)
    }

    /// 下一拍預計時間（秒）；未執行時為 nil
    var nextBeatTime: Double? {
        guard isRunning, let anchor = anchorTime else { return nil }
        let nextStep = (emittedBeatIndex - anchorBeatIndex) + 1
        return anchor + Double(nextStep) * intervalSec
    }

    /// 開始節拍器；首拍排在 `t + 60 / spm`
    mutating func start(at t: Double, spm: Int) {
        self.spm = Self.clampedSPM(spm)
        guard t.isFinite else {
            stop()
            return
        }
        isRunning = true
        anchorTime = t
        anchorBeatIndex = 0
        emittedBeatIndex = 0
    }

    /// 暫停（保留 `emittedBeatIndex` 與 `spm`，恢復後拍序接續且不補發暫停期間漏拍）
    mutating func pause() {
        isRunning = false
        anchorTime = nil
    }

    /// 暫停後以 `t` 重新定錨恢復；下一拍排在 `t + 60 / spm`
    mutating func resume(at t: Double) {
        guard t.isFinite else { return }
        isRunning = true
        anchorTime = t
        anchorBeatIndex = emittedBeatIndex
    }

    /// 停止並歸零
    mutating func stop() {
        isRunning = false
        anchorTime = nil
        anchorBeatIndex = 0
        emittedBeatIndex = 0
    }

    /// 變更節拍速度；執行中改速時以 `t` 重新定錨，下一拍起套用新間隔且不立即跳拍。
    /// 若新 SPM 與目前相同則不重錨，保留原有相位。
    mutating func setSPM(_ newSPM: Int, at t: Double) {
        let clamped = Self.clampedSPM(newSPM)
        guard clamped != spm else { return }
        spm = clamped
        guard isRunning, t.isFinite else { return }
        anchorTime = t
        anchorBeatIndex = emittedBeatIndex
    }

    /// 查詢截至 `now` 是否有拍子到期。若一次跨越多拍，只回報最新一拍並推進 `emittedBeatIndex`。
    mutating func beatsDue(upTo now: Double) -> (shouldBeep: Bool, beatIndex: Int) {
        guard isRunning, now.isFinite, let anchor = anchorTime else {
            return (false, emittedBeatIndex)
        }
        let elapsed = now - anchor
        guard elapsed > 0 else {
            return (false, emittedBeatIndex)
        }
        let rawSteps = (elapsed + 1e-9) / intervalSec
        guard rawSteps.isFinite, rawSteps >= 1, rawSteps < Double(Int.max / 2) else {
            return (false, emittedBeatIndex)
        }
        let steps = Int(floor(rawSteps))
        let dueIndex = anchorBeatIndex + steps
        if dueIndex > emittedBeatIndex {
            emittedBeatIndex = dueIndex
            return (true, dueIndex)
        }
        return (false, emittedBeatIndex)
    }
}

// MARK: - Distance Source & Tracker

/// 室內測功儀距離資料來源
enum ErgDistanceSource: String, Codable, Equatable, CaseIterable {
    case estimated
    case manualCorrected
    case ftms

    var label: String {
        switch self {
        case .estimated:       return "估算"
        case .manualCorrected: return "手動校正＋估算"
        case .ftms:            return "測功儀（FTMS）"
        }
    }

    var isEstimated: Bool {
        self != .ftms
    }
}

/// 距離追蹤器：
/// - 估算模式以錨點法累計距離，修改 `metersPerStroke` 時重新定錨，只影響之後的增量、絕不跳變。
/// - 手動校正設定新距離與當下槳數錨點，來源標記為 `.manualCorrected`。
/// - FTMS 距離以首筆讀數作為起點 offset、只增不減（倒退忽略），並將來源切換為 `.ftms` 優先。
struct ErgDistanceTracker: Equatable {
    private(set) var metersPerStroke: Double
    private(set) var distanceMeters: Double = 0
    private(set) var source: ErgDistanceSource = .estimated

    private var baseDistanceMeters: Double = 0
    private var baseStrokes: Int = 0
    private var currentStrokes: Int = 0

    private var ftmsBaselineMeters: Double?
    private var ftmsDistanceMeters: Double = 0

    init(metersPerStroke: Double = ErgPreferences.defaultMetersPerStroke) {
        self.metersPerStroke = Self.clampedMPS(metersPerStroke)
    }

    private static func clampedMPS(_ value: Double) -> Double {
        guard value.isFinite else { return ErgPreferences.defaultMetersPerStroke }
        return min(max(value, ErgPreferences.metersPerStrokeRange.lowerBound),
                   ErgPreferences.metersPerStrokeRange.upperBound)
    }

    /// 餵入最新累計槳數（忽略負值或倒退）；FTMS 優先時不覆蓋 FTMS 距離
    mutating func updateStrokes(_ count: Int) {
        guard count >= 0, count >= currentStrokes else { return }
        currentStrokes = count
        guard source != .ftms else { return }
        let deltaStrokes = max(0, currentStrokes - baseStrokes)
        distanceMeters = baseDistanceMeters + Double(deltaStrokes) * metersPerStroke
    }

    /// 手動校正距離（錨定目前距離與槳數，後續依槳數增量估算）
    mutating func setManualDistance(_ meters: Double, atStrokes strokes: Int) {
        guard meters.isFinite, meters >= 0 else { return }
        let safeStrokes = max(0, strokes)
        baseDistanceMeters = meters
        baseStrokes = safeStrokes
        currentStrokes = safeStrokes
        distanceMeters = meters
        source = .manualCorrected
    }

    /// 修改每槳距離：先將既有累計距離定錨於目前槳數，再套用新係數，確保當下距離不跳變
    mutating func setMetersPerStroke(_ value: Double) {
        guard value.isFinite else { return }
        let clamped = Self.clampedMPS(value)
        let currentEstimated = baseDistanceMeters + Double(max(0, currentStrokes - baseStrokes)) * metersPerStroke
        baseDistanceMeters = currentEstimated
        baseStrokes = currentStrokes
        metersPerStroke = clamped
        if source != .ftms {
            distanceMeters = currentEstimated
        }
    }

    /// 切換計槳來源時重錨：保留既有累計距離，將槳數基準重設為新來源當下槳數，避免來源切換後計數較小而凍結距離
    mutating func reanchor(atStrokes strokes: Int) {
        guard strokes >= 0 else { return }
        if source != .ftms {
            let currentEstimated = baseDistanceMeters + Double(max(0, currentStrokes - baseStrokes)) * metersPerStroke
            baseDistanceMeters = currentEstimated
            distanceMeters = currentEstimated
        }
        baseStrokes = strokes
        currentStrokes = strokes
    }

    /// 餵入 FTMS 累計距離（公尺）：首值作為起點 offset，只增不減、倒退忽略，來源切為 `.ftms` 優先
    mutating func ingestFTMSDistance(_ totalMeters: Double) {
        guard totalMeters.isFinite, totalMeters >= 0 else { return }
        source = .ftms
        guard let baseline = ftmsBaselineMeters else {
            ftmsBaselineMeters = totalMeters
            ftmsDistanceMeters = 0
            distanceMeters = 0
            return
        }
        let delta = totalMeters - baseline
        guard delta.isFinite, delta >= ftmsDistanceMeters else { return }
        ftmsDistanceMeters = delta
        distanceMeters = delta
    }
}

// MARK: - Stroke Source & Manual Tracker

/// 槳頻 / 計槳來源
enum ErgStrokeSource: String, Codable, Equatable, CaseIterable {
    case watch
    case manual
    case ftms

    var displayName: String {
        switch self {
        case .watch:  return "手錶感應"
        case .manual: return "手動點按"
        case .ftms:   return "測功儀（FTMS）"
        }
    }
}

/// 手機手動點按計槳（共用 `ErgStrokeIntervalTracker` 計算中位數槳頻與停划過期）
/// 註：室內測功儀手機多置於支架觀看儀表板，不採手機揮動加速度偵測，改以手動點按作為無手錶 / 無 FTMS 備案。
struct ManualStrokeTracker: Equatable {
    private var tracker = ErgStrokeIntervalTracker()

    var count: Int { tracker.count }
    var lastTapTime: Double? { tracker.lastStrokeTime }

    @discardableResult
    mutating func tap(at t: Double) -> Bool {
        tracker.register(at: t)
    }

    func spm(at t: Double) -> Double? {
        tracker.currentSPM(at: t)
    }

    mutating func reset() {
        tracker.reset()
    }
}

// MARK: - Stroke Source Arbiter

/// 多來源槳頻仲裁器（純邏輯）：
/// - 各來源獨立保存 `(count, spm, lastUpdate)`。
/// - 優先序：`ftms > watch > manual`。
/// - `ftms` / `watch` 超過 5 秒無更新視為失效，自動退回下一來源；`manual` 只要曾點按過即永遠可用。
/// - 手錶 / FTMS 新鮮時，手動點按不覆蓋顯示（由仲裁自然達成）。
struct ErgStrokeSourceArbiter: Equatable {
    /// 感測器來源新鮮度逾時（秒）
    static let staleAfterSec: Double = 5.0

    struct SourceReading: Equatable {
        var count: Int
        var spm: Double?
        var lastUpdate: Double
    }

    private(set) var readings: [ErgStrokeSource: SourceReading] = [:]

    /// 餵入單一來源最新狀態；忽略非有限時間或倒退時間
    mutating func ingest(source: ErgStrokeSource, count: Int, spm: Double?, at t: Double) {
        guard t.isFinite else { return }
        if let existing = readings[source], t < existing.lastUpdate {
            return
        }
        let safeCount = max(0, count)
        let safeSPM: Double? = spm.flatMap { value in
            (value.isFinite && ErgWatchProtocol.validSPMRange.contains(value)) ? value : nil
        }
        readings[source] = SourceReading(count: safeCount, spm: safeSPM, lastUpdate: t)
    }

    /// 僅更新指定來源的 SPM（不更動 `lastUpdate` 與 `count`），供手動模式同步 `ManualStrokeTracker` 過期狀態
    mutating func refreshSPM(for source: ErgStrokeSource, spm: Double?) {
        guard var existing = readings[source] else { return }
        existing.spm = spm.flatMap { value in
            (value.isFinite && ErgWatchProtocol.validSPMRange.contains(value)) ? value : nil
        }
        readings[source] = existing
    }

    func reading(for source: ErgStrokeSource) -> SourceReading? {
        readings[source]
    }

    /// 依優先序 `ftms > watch > manual` 回傳目前有效來源；全無有效來源時回 nil
    func activeSource(at t: Double) -> ErgStrokeSource? {
        guard t.isFinite else { return nil }
        let priority: [ErgStrokeSource] = [.ftms, .watch, .manual]
        for src in priority {
            guard let r = readings[src] else { continue }
            if src == .manual {
                return .manual
            }
            let age = t - r.lastUpdate
            if age >= 0 && age <= Self.staleAfterSec {
                return src
            }
        }
        return nil
    }

    /// 取得顯示 / 結算用來源：優先 `activeSource(at:)`，若感測器剛停划逾時且無手動紀錄則退回曾出現的最高優先來源
    func resolvedSource(at t: Double) -> ErgStrokeSource? {
        if let active = activeSource(at: t) {
            return active
        }
        let priority: [ErgStrokeSource] = [.ftms, .watch, .manual]
        for src in priority where readings[src] != nil {
            return src
        }
        return nil
    }

    /// 目前顯示槳數（有有效來源時取其計數；感測器剛逾時且無備援來源時保留最後已知計數不歸零）
    func displayCount(at t: Double) -> Int {
        guard let src = resolvedSource(at: t), let r = readings[src] else { return 0 }
        return r.count
    }

    /// 目前顯示槳頻（超過 5 秒未更新回 nil；手動來源由呼叫端傳入 tracker 計算結果，可能已過期為 nil）
    func displaySPM(at t: Double) -> Double? {
        guard t.isFinite, let src = activeSource(at: t), let r = readings[src] else { return nil }
        let age = t - r.lastUpdate
        guard age >= 0, age <= Self.staleAfterSec else { return nil }
        return r.spm
    }

    mutating func reset() {
        readings.removeAll()
    }
}

// MARK: - Session Summary

/// 室內測功儀場次結束摘要（JSON 序列化寫入 `DragonBoatActivity.ergSummaryJSON`）
struct ErgSessionSummary: Codable, Equatable {
    var activityUUID: UUID
    var startedAt: Date
    var endedAt: Date
    var movingSec: Double
    var strokeCount: Int
    var averageSPM: Double?
    var maxSPM: Int
    var distanceMeters: Double
    var distanceSourceRaw: String
    var metersPerStroke: Double
    var strokeSourceRaw: String
    var averageHeartRate: Int
    var maxHeartRate: Int
    var averagePowerWatts: Double?
    var maxPowerWatts: Int?
    var workoutName: String?
    var decouplingPercent: Double?
    var sensitivityRaw: String
    var wristRaw: String
    /// 槳側（舊紀錄無此欄為 nil）
    var paddleSideRaw: String? = nil

    var distanceSource: ErgDistanceSource {
        ErgDistanceSource(rawValue: distanceSourceRaw) ?? .estimated
    }

    var strokeSource: ErgStrokeSource {
        ErgStrokeSource(rawValue: strokeSourceRaw) ?? .watch
    }

    var isEstimatedDistance: Bool {
        distanceSource.isEstimated
    }

    var sensitivity: ErgSensitivity {
        ErgSensitivity(rawValue: sensitivityRaw) ?? .medium
    }

    var wrist: ErgWristSide {
        ErgWristSide(rawValue: wristRaw) ?? .left
    }

    var paddleSide: ErgPaddleSide? {
        paddleSideRaw.flatMap(ErgPaddleSide.init(rawValue:))
    }

    func encodedJSON() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data?) -> ErgSessionSummary? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(ErgSessionSummary.self, from: data)
    }
}
