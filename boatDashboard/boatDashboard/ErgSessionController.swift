import Combine
import Foundation

// MARK: - 室內測功儀：場次控制器
//
// 協調手錶感應、手動點按、BLE FTMS、心率多來源、距離估算 / 校正、課表間歇、
// 目標達成播報、節拍器與逐秒點位（PendingDataPoint）。
// 所有時間皆由呼叫端注入（Date），內部轉為 Double 秒計算，方便決定性單元測試。

/// 室內測功儀場次狀態
enum ErgSessionState: Equatable {
    case idle
    case running
    case paused
    case finished
}

/// 室內測功儀心率來源（優先序：`watch > ftms > healthKit`，皆須於新鮮度內）
enum ErgHeartRateSource: String, Codable, Equatable, CaseIterable {
    case watch
    case ftms
    case healthKit

    /// 來源新鮮度逾時（秒）：手錶 / FTMS 10 秒、HealthKit 60 秒
    var freshnessTimeoutSec: Double {
        switch self {
        case .watch:     return 10.0
        case .ftms:      return 10.0
        case .healthKit: return 60.0
        }
    }
}

@MainActor
final class ErgSessionController: ObservableObject {

    typealias State = ErgSessionState

    /// FTMS 功率 / 500m 配速新鮮度逾時（秒）
    static let ftmsMetricStaleSec: Double = 5.0
    /// 單次 tick 最多補發逐秒點位上限（防禦異常大時間跳躍造成記憶體暴衝）
    private static let maxPointsPerTick = 86_400

    // MARK: - Published State

    @Published private(set) var state: ErgSessionState = .idle
    @Published private(set) var movingSec: Double = 0
    @Published private(set) var elapsedSec: Double = 0
    @Published private(set) var displaySPM: Double? = nil
    @Published private(set) var displayCount: Int = 0
    @Published private(set) var distanceMeters: Double = 0
    @Published private(set) var distanceSource: ErgDistanceSource = .estimated
    /// 目前有效心率（bpm）；所有來源過期或無資料時為 nil
    @Published private(set) var heartRateBpm: Int? = nil
    @Published private(set) var activeStrokeSource: ErgStrokeSource? = nil
    @Published private(set) var workoutProgress: WorkoutProgress? = nil
    @Published private(set) var targetDistanceReached: Bool = false
    @Published private(set) var targetDurationReached: Bool = false
    /// FTMS 瞬時功率（W）；無 FTMS 或逾時為 nil
    @Published private(set) var powerWatts: Int? = nil
    /// FTMS 500m 配速（秒/500m）；無 FTMS 或逾時為 nil
    @Published private(set) var paceSecPer500m: Double? = nil
    /// 手錶端存在非本機目前場次的進行中紀錄（供 UI 提示）
    @Published private(set) var foreignWatchSessionActive: Bool = false
    @Published private(set) var preferences: ErgPreferences
    @Published private(set) var lastSummary: ErgSessionSummary? = nil

    // MARK: - Session Artifacts（唯讀）

    /// 目前或最近一場次的活動 UUID（同步至手錶並作為儲存冪等鍵）
    private(set) var sessionID: UUID? = nil
    private(set) var startedAt: Date? = nil
    /// 移動期間逐秒產生的資料點（暫停期間不產點）
    private(set) var points: [PendingDataPoint] = []
    /// 場次結束時的課表執行摘要 JSON（無課表時為 nil）
    private(set) var workoutSummaryJSON: Data? = nil

    // MARK: - Callbacks

    /// 語音播報回呼（課表段落 / 完成 / 提前結束 / 目標達成皆為 `.high`）
    var onAnnouncement: ((String, AnnouncementPriority) -> Void)?
    /// 節拍器到期回呼（由 View 播放 880Hz 嗶聲 / 震動）
    var onMetronomeBeat: (() -> Void)?

    // MARK: - Internal Subsystems

    private var distanceTracker: ErgDistanceTracker
    private var manualTracker = ManualStrokeTracker()
    private var strokeArbiter = ErgStrokeSourceArbiter()
    private var metronome: ErgMetronomeEngine
    private var metronomePaused: Bool = false
    private var watchGate = ErgWatchUpdateGate()
    private var workoutEngine: WorkoutIntervalEngine?

    private struct HeartRateSample {
        var bpm: Int
        var at: Double
    }
    private var heartRateSamples: [ErgHeartRateSource: HeartRateSample] = [:]

    private var ftmsStrokeCountBaseline: Int?
    private var ftmsStrokeCount: Int = 0
    private var lastDistanceStrokeSource: ErgStrokeSource?

    private var latestFTMSPowerWatts: Int?
    private var latestFTMSPowerAt: Double?
    private var latestFTMSPaceSecPer500m: Double?
    private var latestFTMSPaceAt: Double?

    private var startedAtSec: Double?
    private var lastTickSec: Double?
    private var emittedMovingSeconds: Int = 0

    // MARK: - Init

    init(preferences: ErgPreferences = ErgPreferences()) {
        let clamped = preferences.clamped()
        self.preferences = clamped
        self.distanceTracker = ErgDistanceTracker(metersPerStroke: clamped.metersPerStroke)
        self.metronome = ErgMetronomeEngine(spm: clamped.metronomeSPM)
    }

    // MARK: - Lifecycle

    /// 開始新場次。已在進行中或暫停中時忽略（防重複 start）。
    /// `plan` 須為龍舟模式且至少含一個段落才會建立 `WorkoutIntervalEngine` 並播報第 1 段。
    @discardableResult
    func start(plan: WorkoutPlan? = nil, now: Date = Date()) -> Bool {
        guard state == .idle || state == .finished else { return false }
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return false }

        resetInternalState()
        sessionID = UUID()
        startedAt = now
        startedAtSec = nowSec
        lastTickSec = nowSec

        var initialWorkoutEvents: [WorkoutEngineEvent] = []
        if let plan, plan.sportMode == .dragonBoat, !plan.intervals.isEmpty,
           var engine = WorkoutIntervalEngine(plan: plan, movingSec: 0, totalDistanceMeters: 0) {
            initialWorkoutEvents = engine.begin()
            workoutEngine = engine
            workoutProgress = engine.progress(movingSec: 0, totalDistanceMeters: 0)
        }

        state = .running
        metronomePaused = false
        if preferences.metronomeEnabled {
            metronome.start(at: nowSec, spm: preferences.metronomeSPM)
        } else {
            metronome.setSPM(preferences.metronomeSPM, at: nowSec)
        }
        refreshPublished(at: nowSec)

        if let engine = workoutEngine, !initialWorkoutEvents.isEmpty {
            handleWorkoutEvents(initialWorkoutEvents, engine: engine)
        }
        return true
    }

    /// 暫停場次（先結算至 `now` 的移動時間與逐秒點，再凍結移動時間、逐秒點位、課表推進與節拍器）
    func pause(now: Date = Date()) {
        guard state == .running else { return }
        let nowSec = now.timeIntervalSinceReferenceDate
        if nowSec.isFinite {
            if let prev = lastTickSec, nowSec > prev {
                movingSec += (nowSec - prev)
                lastTickSec = nowSec
            }
            let effectiveNowSec = max(nowSec, lastTickSec ?? nowSec)
            if let startSec = startedAtSec {
                elapsedSec = max(elapsedSec, effectiveNowSec - startSec)
            }
            refreshPublished(at: effectiveNowSec)
            emitPerSecondPoints(upTo: now)
            if var engine = workoutEngine {
                let events = engine.advance(movingSec: movingSec, totalDistanceMeters: distanceMeters)
                workoutEngine = engine
                workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
                handleWorkoutEvents(events, engine: engine)
            }
            checkTargets()
        }
        state = .paused
        if metronome.isRunning {
            metronome.pause()
            metronomePaused = true
        }
    }

    /// 恢復暫停中的場次；結束後不可 resume
    func resume(now: Date = Date()) {
        guard state == .paused else { return }
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return }

        let anchor = max(lastTickSec ?? nowSec, nowSec)
        lastTickSec = anchor
        if let startSec = startedAtSec {
            elapsedSec = max(elapsedSec, anchor - startSec)
        }
        state = .running
        if preferences.metronomeEnabled {
            metronome.setSPM(preferences.metronomeSPM, at: anchor)
            if metronomePaused {
                metronome.resume(at: anchor)
            } else if !metronome.isRunning {
                metronome.start(at: anchor, spm: preferences.metronomeSPM)
            }
            metronomePaused = false
        }
        refreshPublished(at: anchor)
    }

    /// 結束場次並產生摘要；待機或已結束時回 nil
    func finish(now: Date = Date()) -> ErgSessionSummary? {
        guard state == .running || state == .paused else { return nil }
        let nowSec = now.timeIntervalSinceReferenceDate

        if state == .running {
            tick(now: now)
        } else if nowSec.isFinite, let startSec = startedAtSec {
            elapsedSec = max(elapsedSec, nowSec - startSec)
        }

        metronome.stop()
        metronomePaused = false

        let effectiveNowSec = nowSec.isFinite ? max(nowSec, lastTickSec ?? nowSec) : (lastTickSec ?? 0)
        refreshPublished(at: effectiveNowSec)

        if let engine = workoutEngine {
            let finalSum = engine.finalSummary(movingSec: movingSec, totalDistanceMeters: distanceMeters)
            workoutSummaryJSON = finalSum.encodedJSON()
            workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        } else {
            workoutSummaryJSON = nil
        }

        let activityUUID = sessionID ?? UUID()
        let start = startedAt ?? now
        let end = max(now, start)

        let strokeCount = strokeArbiter.displayCount(at: effectiveNowSec)
        let averageSPM: Double? = movingSec >= 10.0
            ? Double(strokeCount) / (movingSec / 60.0)
            : nil
        let maxSPM = points.map(\.cadenceSpm).max() ?? 0

        let validHRs = points.map(\.heartRateBpm).filter { $0 > 0 }
        let averageHeartRate = validHRs.isEmpty
            ? 0
            : Int((Double(validHRs.reduce(0, +)) / Double(validHRs.count)).rounded())
        let maxHeartRate = validHRs.max() ?? 0

        let validPowers = points.compactMap(\.powerWatts)
        let averagePowerWatts: Double? = validPowers.isEmpty
            ? nil
            : Double(validPowers.reduce(0, +)) / Double(validPowers.count)
        let maxPowerWatts: Int? = validPowers.max()

        let decouplingPercent: Double?
        if !validPowers.isEmpty && !validHRs.isEmpty {
            // 僅借用 SweetSpotSample 的功率—心率解耦計算器取得 decouplingPercent 存入 summary；
            // 不寫入公路車甜蜜點樣本（DataStore 儲存時 sweetSpotSampleJSON 一律為 sample: nil），避免污染公路車曲線。
            decouplingPercent = SweetSpotSample.extract(
                mode: .roadCycling,
                startedAt: start,
                pendingPoints: points
            )?.decouplingPercent
        } else {
            decouplingPercent = nil
        }

        let resolvedSource = strokeArbiter.resolvedSource(at: effectiveNowSec) ?? .manual
        let summary = ErgSessionSummary(
            activityUUID: activityUUID,
            startedAt: start,
            endedAt: end,
            movingSec: movingSec,
            strokeCount: strokeCount,
            averageSPM: averageSPM,
            maxSPM: maxSPM,
            distanceMeters: distanceTracker.distanceMeters,
            distanceSourceRaw: distanceTracker.source.rawValue,
            metersPerStroke: distanceTracker.metersPerStroke,
            strokeSourceRaw: resolvedSource.rawValue,
            averageHeartRate: averageHeartRate,
            maxHeartRate: maxHeartRate,
            averagePowerWatts: averagePowerWatts,
            maxPowerWatts: maxPowerWatts,
            workoutName: workoutEngine?.planName,
            decouplingPercent: decouplingPercent,
            sensitivityRaw: preferences.sensitivityRaw,
            wristRaw: preferences.wristRaw,
            paddleSideRaw: preferences.paddleSideRaw
        )

        state = .finished
        lastSummary = summary
        return summary
    }

    /// 放棄並重置回待機狀態（保留使用者偏好設定）
    func discard() {
        resetInternalState()
        state = .idle
        lastSummary = nil
        foreignWatchSessionActive = false
    }

    // MARK: - Tick

    /// 時間驅動：累計移動時間、產出逐秒點、推進課表、檢查目標達成、驅動節拍器與更新 SPM/HR/FTMS 過期狀態。
    /// 若 `now` 倒退則忽略移動時間增量。
    func tick(now: Date) {
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return }

        switch state {
        case .idle, .finished:
            heartRateBpm = resolveHeartRate(at: nowSec)
            return

        case .paused:
            if let startSec = startedAtSec {
                elapsedSec = max(elapsedSec, nowSec - startSec)
            }
            refreshPublished(at: max(nowSec, lastTickSec ?? nowSec))
            return

        case .running:
            break
        }

        let prevSec = lastTickSec ?? nowSec
        let dt = nowSec - prevSec
        if dt > 0 {
            movingSec += dt
            lastTickSec = nowSec
        }
        let effectiveNowSec = max(nowSec, lastTickSec ?? nowSec)
        if let startSec = startedAtSec {
            elapsedSec = max(elapsedSec, effectiveNowSec - startSec)
        }

        refreshPublished(at: effectiveNowSec)
        emitPerSecondPoints(upTo: now)

        if var engine = workoutEngine {
            let events = engine.advance(movingSec: movingSec, totalDistanceMeters: distanceMeters)
            workoutEngine = engine
            workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
            handleWorkoutEvents(events, engine: engine)
        }

        checkTargets()

        if metronome.isRunning {
            let beat = metronome.beatsDue(upTo: effectiveNowSec)
            if beat.shouldBeep {
                onMetronomeBeat?()
            }
        }
    }

    // MARK: - Sensor & Manual Inputs

    /// 手動點按計一槳（僅進行中有效）
    @discardableResult
    func tapManualStroke(now: Date = Date()) -> Bool {
        guard state == .running else { return false }
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return false }

        let previousCount = manualTracker.count
        let accepted = manualTracker.tap(at: nowSec)
        if accepted {
            let spm = manualTracker.spm(at: nowSec)
            strokeArbiter.ingest(source: .manual, count: manualTracker.count, spm: spm, at: nowSec)
            advanceDistanceForSource(.manual, previousCount: previousCount, newCount: manualTracker.count, at: nowSec)
            refreshPublished(at: max(nowSec, lastTickSec ?? nowSec))
        }
        return accepted
    }

    /// 餵入手錶更新封包（經 `ErgWatchUpdateGate` 驗證場次與計數單調性）
    @discardableResult
    func ingestWatchUpdate(_ msg: ErgWatchUpdateMessage, now: Date = Date()) -> ErgWatchUpdateGateResult {
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return .foreignSession }

        let sanitized = msg.sanitized()
        let activeID: UUID? = (state == .running || state == .paused) ? sessionID : nil
        let gateResult = watchGate.evaluate(sanitized, activeSessionID: activeID)
        foreignWatchSessionActive = (watchGate.lastForeignRunningSessionID != nil)
        guard gateResult == .accepted else { return gateResult }

        if state == .running {
            let previousCount = strokeArbiter.reading(for: .watch)?.count ?? 0
            strokeArbiter.ingest(source: .watch,
                                 count: sanitized.strokeCount,
                                 spm: sanitized.spm,
                                 at: nowSec)
            advanceDistanceForSource(.watch, previousCount: previousCount, newCount: sanitized.strokeCount, at: nowSec)
        }
        if let hr = sanitized.heartRateBpm {
            ingestHeartRate(bpm: hr, source: .watch, at: now)
        }
        refreshPublished(at: max(nowSec, lastTickSec ?? nowSec))
        return .accepted
    }

    /// 餵入 BLE FTMS Rower Data 封包
    func ingestFTMS(_ data: ErgFTMSData, now: Date = Date()) {
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite else { return }

        if let hr = data.heartRateBpm {
            ingestHeartRate(bpm: hr, source: .ftms, at: now)
        }
        guard state == .running else { return }

        let previousCount = strokeArbiter.reading(for: .ftms)?.count ?? 0
        if let rawCount = data.strokeCount, rawCount >= 0 {
            if let baseline = ftmsStrokeCountBaseline {
                let delta = rawCount - baseline
                if delta >= ftmsStrokeCount {
                    ftmsStrokeCount = delta
                }
            } else {
                ftmsStrokeCountBaseline = rawCount
                ftmsStrokeCount = 0
            }
        }

        if data.strokeCount != nil || data.strokeRateSPM != nil {
            strokeArbiter.ingest(source: .ftms, count: ftmsStrokeCount, spm: data.strokeRateSPM, at: nowSec)
        }

        if let totalDist = data.totalDistanceMeters {
            distanceTracker.ingestFTMSDistance(totalDist)
        } else if data.strokeCount != nil || data.strokeRateSPM != nil {
            advanceDistanceForSource(.ftms, previousCount: previousCount, newCount: ftmsStrokeCount, at: nowSec)
        }

        if let rawPower = data.instantaneousPowerWatts {
            latestFTMSPowerWatts = max(0, rawPower)
            latestFTMSPowerAt = nowSec
        }
        if let pace = data.instantaneousPaceSecPer500m, pace.isFinite, pace > 0 {
            latestFTMSPaceSecPer500m = pace
            latestFTMSPaceAt = nowSec
        }

        refreshPublished(at: max(nowSec, lastTickSec ?? nowSec))
    }

    /// 餵入心率樣本；多來源優先序 `watch > ftms > healthKit`，新鮮度分別為 10 / 10 / 60 秒
    func ingestHeartRate(bpm: Int, source: ErgHeartRateSource, at now: Date = Date()) {
        let nowSec = now.timeIntervalSinceReferenceDate
        guard nowSec.isFinite, ErgWatchProtocol.validHeartRateRange.contains(bpm) else { return }
        if let existing = heartRateSamples[source], nowSec < existing.at {
            return
        }
        heartRateSamples[source] = HeartRateSample(bpm: bpm, at: nowSec)
        heartRateBpm = resolveHeartRate(at: max(nowSec, lastTickSec ?? nowSec))
    }

    // MARK: - Live Controls & Preferences

    /// 更新使用者偏好（待機設定變更或進行中調整皆可）
    func updatePreferences(_ newPreferences: ErgPreferences, now: Date = Date()) {
        let clamped = newPreferences.clamped()
        let oldMetronomeEnabled = preferences.metronomeEnabled
        let oldMetronomeSPM = preferences.metronomeSPM
        preferences = clamped
        distanceTracker.setMetersPerStroke(clamped.metersPerStroke)
        distanceMeters = distanceTracker.distanceMeters
        distanceSource = distanceTracker.source
        if clamped.metronomeSPM != oldMetronomeSPM {
            setMetronomeSPM(clamped.metronomeSPM, now: now)
        }
        if clamped.metronomeEnabled != oldMetronomeEnabled {
            setMetronomeEnabled(clamped.metronomeEnabled, now: now)
        }
    }

    /// 手動校正累計距離（錨定於目前顯示槳數）
    func setManualDistance(_ meters: Double, now: Date = Date()) {
        guard state == .running || state == .paused else { return }
        let nowSec = now.timeIntervalSinceReferenceDate
        let effectiveNow = nowSec.isFinite ? max(nowSec, lastTickSec ?? nowSec) : (lastTickSec ?? 0)
        let currentStrokes = strokeArbiter.displayCount(at: effectiveNow)
        distanceTracker.setManualDistance(meters, atStrokes: currentStrokes)
        lastDistanceStrokeSource = strokeArbiter.resolvedSource(at: effectiveNow)
        distanceMeters = distanceTracker.distanceMeters
        distanceSource = distanceTracker.source
        if let engine = workoutEngine {
            workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        }
        if state == .running {
            checkTargets()
        }
    }

    /// 即時調整節拍器 SPM（下一拍生效、不跳拍）
    func setMetronomeSPM(_ spm: Int, now: Date = Date()) {
        let clamped = ErgMetronomeEngine.clampedSPM(spm)
        preferences.metronomeSPM = clamped
        metronome.setSPM(clamped, at: now.timeIntervalSinceReferenceDate)
    }

    /// 即時開關節拍器
    func setMetronomeEnabled(_ enabled: Bool, now: Date = Date()) {
        preferences.metronomeEnabled = enabled
        guard state == .running else {
            if !enabled {
                metronome.stop()
                metronomePaused = false
            }
            return
        }
        if enabled {
            if !metronome.isRunning {
                metronome.start(at: now.timeIntervalSinceReferenceDate, spm: preferences.metronomeSPM)
                metronomePaused = false
            }
        } else {
            metronome.stop()
            metronomePaused = false
        }
    }

    /// 跳過目前課表段落
    func skipWorkoutSegment(now: Date = Date()) {
        guard state == .running || state == .paused, var engine = workoutEngine else { return }
        let events = engine.skip(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        workoutEngine = engine
        workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        handleWorkoutEvents(events, engine: engine)
    }

    /// 提前結束課表（場次本身繼續）
    func endWorkoutEarly(now: Date = Date()) {
        guard state == .running || state == .paused, var engine = workoutEngine else { return }
        let events = engine.endEarly(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        workoutEngine = engine
        workoutProgress = engine.progress(movingSec: movingSec, totalDistanceMeters: distanceMeters)
        handleWorkoutEvents(events, engine: engine)
    }

    // MARK: - Private Helpers

    private func resetInternalState() {
        sessionID = nil
        startedAt = nil
        startedAtSec = nil
        lastTickSec = nil
        emittedMovingSeconds = 0
        movingSec = 0
        elapsedSec = 0
        displaySPM = nil
        displayCount = 0
        distanceTracker = ErgDistanceTracker(metersPerStroke: preferences.metersPerStroke)
        distanceMeters = 0
        distanceSource = distanceTracker.source
        activeStrokeSource = nil
        workoutEngine = nil
        workoutProgress = nil
        workoutSummaryJSON = nil
        targetDistanceReached = false
        targetDurationReached = false
        powerWatts = nil
        paceSecPer500m = nil
        latestFTMSPowerWatts = nil
        latestFTMSPowerAt = nil
        latestFTMSPaceSecPer500m = nil
        latestFTMSPaceAt = nil
        ftmsStrokeCountBaseline = nil
        ftmsStrokeCount = 0
        lastDistanceStrokeSource = nil
        manualTracker.reset()
        strokeArbiter.reset()
        metronome.stop()
        metronomePaused = false
        watchGate.reset()
        heartRateSamples.removeAll()
        heartRateBpm = nil
        points.removeAll()
    }

    private func refreshPublished(at t: Double) {
        if manualTracker.count > 0 {
            strokeArbiter.refreshSPM(for: .manual, spm: manualTracker.spm(at: t))
        }
        activeStrokeSource = strokeArbiter.activeSource(at: t)
        displayCount = strokeArbiter.displayCount(at: t)
        displaySPM = strokeArbiter.displaySPM(at: t)
        distanceMeters = distanceTracker.distanceMeters
        distanceSource = distanceTracker.source
        heartRateBpm = resolveHeartRate(at: t)

        if let pAt = latestFTMSPowerAt, (t - pAt) >= 0, (t - pAt) <= Self.ftmsMetricStaleSec {
            powerWatts = latestFTMSPowerWatts
        } else {
            powerWatts = nil
        }

        if let paceAt = latestFTMSPaceAt, (t - paceAt) >= 0, (t - paceAt) <= Self.ftmsMetricStaleSec {
            paceSecPer500m = latestFTMSPaceSecPer500m
        } else {
            paceSecPer500m = nil
        }
    }

    /// 依目前有效計槳來源推進估算距離；來源切換時先重錨再推進，避免計數較小的新來源被忽略而凍結距離
    private func advanceDistanceForSource(_ source: ErgStrokeSource,
                                          previousCount: Int,
                                          newCount: Int,
                                          at t: Double) {
        guard strokeArbiter.activeSource(at: t) == source else { return }
        if let lastSource = lastDistanceStrokeSource, lastSource != source {
            distanceTracker.reanchor(atStrokes: previousCount)
        }
        distanceTracker.updateStrokes(newCount)
        lastDistanceStrokeSource = source
    }

    private func resolveHeartRate(at t: Double) -> Int? {
        guard t.isFinite else { return nil }
        let priority: [ErgHeartRateSource] = [.watch, .ftms, .healthKit]
        for source in priority {
            guard let sample = heartRateSamples[source] else { continue }
            let age = t - sample.at
            if age >= 0 && age <= source.freshnessTimeoutSec {
                return sample.bpm
            }
        }
        return nil
    }

    private func emitPerSecondPoints(upTo now: Date) {
        let targetWholeSeconds = Int(floor(movingSec + 1e-9))
        guard targetWholeSeconds > emittedMovingSeconds else { return }

        let countToEmit = min(targetWholeSeconds - emittedMovingSeconds, Self.maxPointsPerTick)
        let startWholeSec = targetWholeSeconds - countToEmit + 1

        let speedKmh: Double
        if let pace = paceSecPer500m, pace.isFinite, pace > 0 {
            speedKmh = 1800.0 / pace
        } else if let spm = displaySPM, spm.isFinite, spm > 0 {
            speedKmh = spm * distanceTracker.metersPerStroke * 3.6 / 60.0
        } else {
            speedKmh = 0
        }

        let cadenceSpm: Int
        if let spm = displaySPM, spm.isFinite, spm > 0 {
            cadenceSpm = Int(spm.rounded())
        } else {
            cadenceSpm = 0
        }

        let hr = heartRateBpm ?? 0
        let watts = powerWatts

        for wholeSec in startWholeSec...targetWholeSeconds {
            let offsetBack = Double(targetWholeSeconds - wholeSec)
            let pointTimestamp = offsetBack == 0 ? now : now.addingTimeInterval(-offsetBack)
            points.append(PendingDataPoint(
                timestamp: pointTimestamp,
                speedKmh: speedKmh,
                cadenceSpm: cadenceSpm,
                heartRateBpm: hr,
                latitude: 0,
                longitude: 0,
                altitudeMeters: 0,
                powerWatts: watts
            ))
        }
        emittedMovingSeconds = targetWholeSeconds
    }

    private func checkTargets() {
        if !targetDistanceReached,
           let targetDist = preferences.targetDistanceMeters,
           targetDist.isFinite, targetDist > 0,
           distanceMeters >= targetDist {
            targetDistanceReached = true
            onAnnouncement?("已達成目標距離\(WorkoutAnnouncementText.spokenDistance(targetDist))", .high)
        }
        if !targetDurationReached,
           let targetDur = preferences.targetDurationSec,
           targetDur.isFinite, targetDur > 0,
           movingSec >= targetDur {
            targetDurationReached = true
            onAnnouncement?("已達成目標時間\(WorkoutAnnouncementText.spokenDuration(Int(targetDur.rounded())))", .high)
        }
    }

    private func handleWorkoutEvents(_ events: [WorkoutEngineEvent], engine: WorkoutIntervalEngine) {
        for event in events {
            switch event {
            case let .segmentStarted(index):
                guard engine.intervals.indices.contains(index) else { continue }
                let text = WorkoutAnnouncementText.segment(
                    index: index + 1,
                    total: engine.intervals.count,
                    interval: engine.intervals[index]
                )
                onAnnouncement?(text, .high)
            case .workoutCompleted:
                onAnnouncement?(WorkoutAnnouncementText.completed, .high)
            case .workoutEndedEarly:
                onAnnouncement?(WorkoutAnnouncementText.endedEarly, .high)
            }
        }
    }
}
