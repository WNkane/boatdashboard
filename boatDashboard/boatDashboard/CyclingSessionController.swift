import Foundation
import Combine

// MARK: - Summary

/// 公路車結束時寫入 SwiftData 的摘要
struct CyclingSessionSummary: Equatable {
    var activityUUID: UUID
    var startedAt: Date
    var endedAt: Date
    var distanceMeters: Double
    var movingDurationSec: Double
    var elapsedDurationSec: Double
    var gpsGapTotalSec: Double
    var maxSpeedKmh: Double
    var averageHeartRate: Int
    var maxHeartRate: Int
    /// 開始時的 FTP 快照（IF / TSS 依此計算）
    var ftpWatts: Int
    /// 以下功率欄位在整場沒有功率計資料時為 nil
    var averagePowerWatts: Double?
    var maxPowerWatts: Int?
    var normalizedPowerWatts: Double?
    var intensityFactor: Double?
    var trainingStressScore: Double?
    /// 有功率資料的秒數（TSS 以此為時長）
    var powerSampleSec: Int
    /// 依課表執行時的課表名稱與執行摘要（`WorkoutExecutionSummary` JSON）；未依課表執行為 nil
    var workoutPlanName: String? = nil
    var workoutSummaryJSON: Data? = nil
}

/// 每秒 tick 輸入（由 `LocationManager` 依感測器狀態組出）
struct CyclingTickInput: Equatable {
    /// nil = 未連接功率計；連線但 ≥ 3 秒無封包時呼叫端傳 0
    var powerWatts: Int?
    var cadence: CyclingCadenceReading?
    /// nil = 無有效心率
    var heartRateBpm: Int?
    /// 有效 GPS 速度（km/h，`EffectiveGPSSpeed`）；nil = 不可用 / 過期。自動暫停判斷用。
    var gpsSpeedKmh: Double? = nil
}

/// 暫停原因：只有自動暫停可被速度自動恢復；手動暫停永不自動恢復
enum CyclingPauseReason: Equatable {
    case none
    case manual
    case auto
}

// MARK: - Cycling Session Controller

/// 公路車場次控制器：距離（`DistancePipeline` roadCycling 設定）、移動時間、功率指標（3 秒平均 / NP / IF / TSS）、
/// 爬坡超功率警戒與定時補給提醒。
///
/// - checkpoint：輕量 `CyclingSessionCheckpoint`（距離 / 移動時間 / 累計統計 / 課表段落），
///   於開始、暫停、繼續、跳段、提前結束課表、結束時與 tick 每 30 秒寫入；功率累計（NP / TSS）不保存。
/// - 執行緒：主執行緒專用（見 `LocationManager` 說明）。由 `LocationManager` 擁有並以 1Hz tick 驅動。
final class CyclingSessionController: ObservableObject {

    enum Phase: Equatable {
        case idle
        case running
        case paused
    }

    // MARK: Published UI state

    /// 公路車 GPS 中斷提示。公路車沒有里程牌校正流程，不沿用跑步的「建議下一里程牌校正」文案；
    /// 中斷 > 15 秒的區段不累加距離（短中斷以直線插補），故提示距離可能少計。
    static let gpsGapNoticeText = "GPS 曾中斷，中斷期間距離可能少計"

    @Published private(set) var phase: Phase = .idle
    /// 最近一次 tick 是否有功率計輸入（nil = 本場尚未收到第一個 tick，狀態未知）
    @Published private(set) var powerMeterInputAvailable: Bool?
    @Published private(set) var distanceMeters: Double = 0
    @Published private(set) var movingDurationSec: Double = 0
    @Published private(set) var elapsedDurationSec: Double = 0
    /// 3 秒平均功率；無功率計時為 nil
    @Published private(set) var threeSecPowerWatts: Double?
    @Published private(set) var percentFTP: Double?
    @Published private(set) var powerZone: PowerZone?
    @Published private(set) var cadence: CyclingCadenceReading?
    @Published private(set) var heartRateBpm: Int?
    @Published private(set) var normalizedPowerWatts: Double?
    @Published private(set) var intensityFactor: Double?
    @Published private(set) var trainingStressScore: Double?
    @Published private(set) var averagePowerWatts: Double?
    @Published private(set) var isOverPowerSustained = false
    @Published private(set) var nextDrinkInSec: Double?
    @Published private(set) var nextGelInSec: Double?
    @Published private(set) var gpsGapNoticePending = false
    @Published private(set) var ftpWatts: Int = CyclingPreferences.defaultFTPWatts
    @Published private(set) var overPowerThresholdWatts: Double = 0
    @Published private(set) var overPowerAlertEnabled = true
    /// 課表進度；nil = 本場未依課表執行
    @Published private(set) var workoutProgress: WorkoutProgress?
    /// 暫停原因（騎乘中 / 待機為 .none）；不持久化，checkpoint 復原後一律為 .manual
    @Published private(set) var pauseReason: CyclingPauseReason = .none
    /// 本場是否啟用自動暫停（開始 / 復原時取自偏好設定）
    @Published private(set) var autoPauseEnabled = true
    /// 自動暫停已武裝（或自動暫停中）但 GPS 速度不可用：暫停 / 恢復判斷暫停，UI 顯示降級說明
    @Published private(set) var autoPauseSpeedUnavailable = false
    /// 靜音：切到 true 時立即停止目前播報並清空佇列
    @Published var isMuted = false {
        didSet { if isMuted && !oldValue { stopAnnouncements() } }
    }

    var isActive: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }
    var isAutoPaused: Bool { phase == .paused && pauseReason == .auto }

    static let autoPauseSpeedUnavailableText = "GPS 速度不可用，自動暫停暫停判斷"

    /// 狀態標籤（儀表板標題 / 車表狀態列共用）
    var statusLabel: String {
        switch phase {
        case .idle:    return "待機"
        case .running: return "騎乘中"
        case .paused:  return pauseReason == .auto ? "自動暫停中" : "已暫停"
        }
    }

    /// 3 秒功率無數值時的說明文字；有數值時為 nil。
    /// 暫停（視窗清空）與開始後首個 tick 前不得誤報「未連接功率計」，只有 tick 明確回報無功率計輸入才顯示。
    var powerStatusHint: String? {
        guard isActive, threeSecPowerWatts == nil else { return nil }
        if isPaused { return "已暫停，功率暫停計算" }
        switch powerMeterInputAvailable {
        case false?: return "未連接功率計"
        case true?:  return "等待功率資料…"
        case nil:    return nil
        }
    }

    // MARK: Session state

    private(set) var activityUUID = UUID()
    private(set) var startedAt = Date()
    private(set) var stats = RunningSessionStats()
    private var pausedAccumulatedSec: Double = 0
    private var currentPauseStartedAt: Date?
    private var preferences = CyclingPreferences()
    private var isFinishing = false

    private var pipeline     = DistancePipeline(config: DistancePipelineConfig(sportMode: .roadCycling))
    private var threeSec     = RollingPowerAverage(windowSize: 3)
    private(set) var np      = NormalizedPowerCalculator()
    private var overPower    = PowerOverThresholdAlertEngine(config: CyclingPreferences().overPowerAlertConfig)
    private var fueling      = CyclingFuelingReminder(config: CyclingPreferences().fuelingReminderConfig)
    /// 輸出甜蜜點超限提醒（場次開始 / 復原時快照歷史推估，場次中不變）
    private var sweetSpotAlert = SweetSpotAlertEngine(config: SweetSpotAlertConfig(), estimate: nil)
    /// 建議型提醒共用同窗仲裁
    private var advisoryArbiter = AdvisoryArbiter()
    /// 課表間歇引擎（距離段以距離管線累計距離計算）
    private(set) var workoutEngine: WorkoutIntervalEngine?
    private var schedule     = CheckpointWriteSchedule()
    private var autoPause    = AutoPauseEngine(isEnabled: true)

    private let checkpointStore: CyclingCheckpointStore

    /// 播報出口。預設送進動態壓低的 TTS；測試可替換以擷取事件。
    var onAnnouncement: ((CyclingAnnouncement) -> Void)?
    var onStopAnnouncements: (() -> Void)?

    private var audioStorage: TrainingAudioManager?
    private var audio: TrainingAudioManager {
        if let a = audioStorage { return a }
        let a = TrainingAudioManager(dynamicDucking: true)
        audioStorage = a
        return a
    }

    init(checkpointStore: CyclingCheckpointStore = CyclingCheckpointStore()) {
        self.checkpointStore = checkpointStore
        self.onAnnouncement = { [weak self] announcement in
            guard let self, !self.isMuted else { return }
            self.audio.announce(announcement)
        }
        self.onStopAnnouncements = { [weak self] in
            self?.audioStorage?.stopSpeaking()
        }
    }

    // MARK: - Lifecycle

    /// 是否已有未處理的 checkpoint（未保存或未放棄的上一場騎乘）
    var hasPendingCheckpoint: Bool { checkpointStore.hasStoredData }

    /// 開始新場次。已在進行中，或存在未處理的 checkpoint（避免覆寫未保存紀錄）時回傳 false 且不變更狀態。
    /// - Parameter workoutPlan: 依課表執行。課表所屬模式不是公路車時忽略課表：
    ///   場次照常開始，但不執行其他模式的課表。
    @discardableResult
    func start(preferences: CyclingPreferences, now: Date, workoutPlan: WorkoutPlan? = nil,
               sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isActive, !checkpointStore.hasStoredData else { return false }
        resetSessionState(preferences: preferences)
        sweetSpotAlert = SweetSpotAlertEngine(
            config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
            estimate: sweetSpotEstimate
        )
        activityUUID = UUID()
        startedAt    = now
        // 模式不符（含舊資料 nil = 龍舟）的課表不執行
        workoutEngine = workoutPlan
            .flatMap { p -> WorkoutPlan? in p.sportMode == .roadCycling ? p : nil }
            .flatMap { p -> WorkoutIntervalEngine? in
                WorkoutIntervalEngine(plan: p, movingSec: 0, totalDistanceMeters: 0)
            }
        phase        = .running
        var workoutEvents: [WorkoutEngineEvent] = []
        if var engine = workoutEngine {
            workoutEvents = engine.begin()
            workoutEngine = engine
        }
        refreshPublished(now: now)
        writeCheckpoint(now: now)
        if workoutEngine != nil {
            // 合併「開始騎乘」與第 1 段（避免高優先級段落播報打斷低優先級開始播報）
            announceWorkout(workoutEvents, isStart: true)
        } else {
            announce(.start)
        }
        return true
    }

    /// 由 checkpoint 復原：距離、移動時間、累計統計與課表段落接續，復原後一律為暫停狀態
    /// （停機期間計為暫停，不灌入移動時間）。功率累計（3 秒視窗、NP / IF / TSS、平均 / 最大功率）不還原，
    /// 從復原時刻重新累計；定時補給提醒以復原的移動時間對齊下一次提醒，不補發已過期的提醒。
    /// 已在進行中時回傳 false。
    @discardableResult
    func restore(from cp: CyclingSessionCheckpoint, preferences: CyclingPreferences, now: Date,
                 sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isActive else { return false }
        resetSessionState(preferences: preferences)
        activityUUID = cp.activityUUID
        startedAt    = cp.startedAt
        let moving   = cp.movingDurationSec.isFinite ? max(0, cp.movingDurationSec) : 0
        let elapsed  = max(0, now.timeIntervalSince(cp.startedAt))
        // 以「復原時刻起暫停」重建：now 時的移動時間 = checkpoint 的移動時間
        pausedAccumulatedSec  = max(0, elapsed - moving)
        currentPauseStartedAt = now
        let distance = cp.distanceMeters.isFinite ? max(0, cp.distanceMeters) : 0
        pipeline = DistancePipeline.restored(config: DistancePipelineConfig(sportMode: .roadCycling),
                                             rawDistanceMeters: distance,
                                             gpsGapTotalSec: max(0, cp.gpsGapTotalSec ?? 0),
                                             lastValidFix: nil)
        stats = cp.sessionStats ?? RunningSessionStats()
        _ = fueling.ingest(movingSec: moving)
        advisoryArbiter = AdvisoryArbiter(lastAdvisoryMovingSec: cp.sweetSpotAlertState?.lastAdvisoryMovingSec,
                                          lastAdvisoryKind: cp.sweetSpotAlertState?.lastAdvisoryKind)
        sweetSpotAlert  = SweetSpotAlertEngine(
            config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
            estimate: sweetSpotEstimate,
            restored: cp.sweetSpotAlertState
        )
        workoutEngine = cp.workoutState.flatMap { WorkoutIntervalEngine(snapshot: $0) }
        phase = .paused
        // 復原後為手動暫停：不會被速度自動恢復
        pauseReason = .manual
        refreshPublished(now: now)
        writeCheckpoint(now: now)
        return true
    }

    /// 手動暫停（既有語意）。自動暫停中再按暫停 → 轉為手動暫停（不再被速度自動恢復）。
    func pause(now: Date) {
        if phase == .paused, pauseReason == .auto {
            pauseReason = .manual
            autoPause.resetTimers()
            autoPauseSpeedUnavailable = false
            return
        }
        performPause(now: now, reason: .manual)
    }

    /// 手動繼續（既有語意）。自動暫停中按繼續 = 轉手動控制：清除自動狀態並重置低速計時，
    /// 若仍低速需重新累計完整延遲才會再自動暫停。
    func resume(now: Date) {
        guard phase == .paused else { return }
        performResume(now: now)
    }

    /// 手動 / 自動暫停共用路徑（checkpoint、警戒視窗重置、課表凍結、資料點不寫入皆相同）
    private func performPause(now: Date, reason: CyclingPauseReason) {
        guard phase == .running else { return }
        phase                 = .paused
        pauseReason           = reason
        currentPauseStartedAt = now
        autoPause.resetTimers()
        // 手動暫停不顯示自動暫停降級說明（與 pause() 自動轉手動分支一致）
        if reason == .manual { autoPauseSpeedUnavailable = false }
        overPower.resetWindow()
        threeSec.reset()
        sweetSpotAlert.resetForPause()
        isOverPowerSustained  = false
        refreshPublished(now: now)
        writeCheckpoint(now: now)
    }

    private func performResume(now: Date) {
        guard phase == .paused else { return }
        pauseReason = .none
        autoPause.resetTimers()
        autoPauseSpeedUnavailable = false
        if let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
        }
        currentPauseStartedAt = nil
        phase = .running
        // 暫停期間的位移不灌入里程；警戒視窗不跨暫停
        pipeline.resetReference()
        overPower.resetWindow()
        threeSec.reset()
        sweetSpotAlert.resetForPause()
        refreshPublished(now: now)
        writeCheckpoint(now: now)
    }

    /// 結束並回傳摘要。未在進行中（含重複呼叫）時回傳 nil。
    /// checkpoint 保留至呼叫端 SwiftData `save()` 成功後才 `clearCheckpoint()`。
    func finish(now: Date) -> CyclingSessionSummary? {
        guard isActive, !isFinishing else { return nil }
        isFinishing = true
        defer { isFinishing = false }

        if phase == .paused, let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
            currentPauseStartedAt = nil
        }
        refreshPublished(now: now)
        // 最後一次 checkpoint 以「自結束時刻起暫停」寫入：儲存失敗後復原時，停機時間不計入移動時間
        phase                 = .paused
        currentPauseStartedAt = now
        writeCheckpoint(now: now)
        currentPauseStartedAt = nil
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        let summary = makeSummary(endedAt: now, elapsed: elapsed)
        phase = .idle
        pauseReason = .none
        autoPauseSpeedUnavailable = false
        isOverPowerSustained = false
        gpsGapNoticePending  = false
        stopAnnouncements()
        announce(.finish)
        return summary
    }

    /// 放棄：停止播報、清除 checkpoint 並重置場次狀態
    func discard() {
        stopAnnouncements()
        phase = .idle
        clearCheckpoint()
        resetSessionState(preferences: preferences)
    }

    func clearCheckpoint() {
        checkpointStore.clear()
    }

    // MARK: - Workout

    /// 跳過目前課表段（跳最後一段 = 課表完成）。暫停中亦可操作。
    func skipWorkoutSegment(now: Date) {
        guard isActive, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.skip(movingSec: movingDuration(at: now),
                                 totalDistanceMeters: pipeline.rawDistanceMeters)
        workoutEngine = engine
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    /// 提前結束課表（場次繼續記錄）
    func endWorkoutEarly(now: Date) {
        guard isActive, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.endEarly(movingSec: movingDuration(at: now),
                                     totalDistanceMeters: pipeline.rawDistanceMeters)
        workoutEngine = engine
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    // MARK: - Inputs

    @discardableResult
    func ingest(fix: DistanceFix, now: Date) -> DistanceFixOutcome? {
        guard phase == .running else { return nil }
        let outcome = pipeline.process(fix)
        if pipeline.gpsGapNoticePending != gpsGapNoticePending {
            gpsGapNoticePending = pipeline.gpsGapNoticePending
        }
        if case .accepted = outcome {
            if fix.hasValidSpeed {
                stats.recordSpeed(fix.speedMps, cap: pipeline.config.maxReasonableSpeedMps)
            }
            distanceMeters = pipeline.rawDistanceMeters
            advanceWorkout(now: now)
        }
        return outcome
    }

    /// 1Hz tick
    func tick(now: Date, input: CyclingTickInput) {
        guard isActive else { return }
        cadence      = input.cadence
        heartRateBpm = input.heartRateBpm.flatMap { $0 > 0 ? $0 : nil }
        powerMeterInputAvailable = input.powerWatts != nil

        // 自動暫停 / 恢復：暫停中也要餵速度樣本以判斷恢復，故在暫停 early return 之前
        evaluateAutoPause(now: now, speedKmh: input.gpsSpeedKmh)

        guard phase == .running else {
            refreshPublished(now: now)
            writeCheckpointIfDue(now: now)
            return
        }

        if let hr = heartRateBpm { stats.recordHeartRate(hr) }

        // 功率：有功率計時逐秒輸入（含 0 W）；無功率計時清空 3 秒視窗
        if let w = input.powerWatts {
            let watts = max(0, w)
            threeSec.add(watts)
            np.add(watts)
        } else {
            threeSec.reset()
        }

        let moving = movingDuration(at: now)

        if overPowerAlertEnabled {
            let avg = input.powerWatts == nil ? nil : threeSec.average
            let decision = overPower.ingest(timestamp: now, threeSecPowerWatts: avg)
            if !decision.sampleIgnored { isOverPowerSustained = decision.isSustainedOver }
            if decision.shouldAnnounce, let avg {
                announce(.overPower(watts: Int(avg.rounded()), thresholdWatts: Int(overPowerThresholdWatts.rounded())))
                sweetSpotAlert.noteSafetyAlert(atMovingSec: moving)
                writeCheckpoint(now: now)
            }
        }

        // 輸出甜蜜點超限提醒（公路車無計畫總時長，horizon 剩餘採預設 45 分鐘；超功率警戒優先抑制）
        let ssDecision = sweetSpotAlert.ingest(
            movingSec: moving,
            heartRateBpm: heartRateBpm,
            plannedTotalSec: nil,
            isSafetyAlertSustained: overPowerAlertEnabled && isOverPowerSustained,
            isSuppressedByOtherAdvisory: advisoryArbiter.isSuppressed(.sweetSpot, atMovingSec: moving)
        )
        if ssDecision.shouldAnnounce, let cur = ssDecision.rollingAvgHR, let cap = ssDecision.capBpm {
            advisoryArbiter.recordAnnounced(.sweetSpot, atMovingSec: moving)
            announce(.sweetSpot(currentBpm: RunningAnnouncementText.spokenHeartRateBpm(cur),
                                capBpm: RunningAnnouncementText.spokenHeartRateBpm(cap)))
            writeCheckpoint(now: now)
        }

        let due = fueling.ingest(movingSec: moving)
        if !due.isEmpty { announce(.fueling(due)) }

        advanceWorkout(now: now)
        refreshPublished(now: now)
        writeCheckpointIfDue(now: now)
    }

    func acknowledgeGpsGapNotice() {
        pipeline.acknowledgeGapNotice()
        gpsGapNoticePending = false
    }

    // MARK: - Private

    private func evaluateAutoPause(now: Date, speedKmh: Double?) {
        let state: AutoPauseSessionState
        switch (phase, pauseReason) {
        case (.running, _):      state = .running
        case (.paused, .auto):   state = .autoPaused
        case (.paused, _):       state = .manuallyPaused
        case (.idle, _):         return
        }
        let action = autoPause.ingest(now: now, speedKmh: speedKmh, state: state)
        // 降級說明只在判斷有意義時顯示（已武裝或自動暫停中）；手動暫停不顯示
        let degraded = autoPauseEnabled && autoPause.isSpeedUnavailable
            && state != .manuallyPaused && (autoPause.isArmed || state == .autoPaused)
        if degraded != autoPauseSpeedUnavailable { autoPauseSpeedUnavailable = degraded }

        switch action {
        case .none:
            break
        case .pause:
            performPause(now: now, reason: .auto)
            announce(.autoPaused)
        case .resume:
            performResume(now: now)
            announce(.autoResumed)
        }
    }

    private func movingDuration(at now: Date) -> Double {
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        var paused  = pausedAccumulatedSec
        if let start = currentPauseStartedAt { paused += max(0, now.timeIntervalSince(start)) }
        return max(0, elapsed - paused)
    }

    private func resetSessionState(preferences: CyclingPreferences) {
        self.preferences      = preferences
        ftpWatts              = preferences.ftpWatts
        overPowerThresholdWatts = preferences.overPowerThresholdWatts
        overPowerAlertEnabled = preferences.overPowerAlertEnabled
        pipeline              = DistancePipeline(config: DistancePipelineConfig(sportMode: .roadCycling))
        threeSec              = RollingPowerAverage(windowSize: 3)
        np                    = NormalizedPowerCalculator()
        overPower             = PowerOverThresholdAlertEngine(config: preferences.overPowerAlertConfig)
        fueling               = CyclingFuelingReminder(config: preferences.fuelingReminderConfig)
        sweetSpotAlert        = SweetSpotAlertEngine(config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
                                                     estimate: nil)
        advisoryArbiter       = AdvisoryArbiter()
        stats                 = RunningSessionStats()
        activityUUID          = UUID()
        pausedAccumulatedSec  = 0
        currentPauseStartedAt = nil
        distanceMeters        = 0
        movingDurationSec     = 0
        elapsedDurationSec    = 0
        threeSecPowerWatts    = nil
        powerMeterInputAvailable = nil
        percentFTP            = nil
        powerZone             = nil
        cadence               = nil
        heartRateBpm          = nil
        normalizedPowerWatts  = nil
        intensityFactor       = nil
        trainingStressScore   = nil
        averagePowerWatts     = nil
        isOverPowerSustained  = false
        nextDrinkInSec        = nil
        nextGelInSec          = nil
        gpsGapNoticePending   = false
        workoutEngine         = nil
        workoutProgress       = nil
        schedule              = CheckpointWriteSchedule()
        autoPauseEnabled      = preferences.autoPauseEnabled
        autoPause             = AutoPauseEngine(isEnabled: preferences.autoPauseEnabled)
        pauseReason           = .none
        autoPauseSpeedUnavailable = false
    }

    private func refreshPublished(now: Date) {
        guard isActive else { return }
        elapsedDurationSec = max(0, now.timeIntervalSince(startedAt))
        let moving = movingDuration(at: now)
        movingDurationSec  = moving
        distanceMeters     = pipeline.rawDistanceMeters

        threeSecPowerWatts = phase == .running ? threeSec.average : nil
        percentFTP         = TrainingLoad.percentFTP(watts: threeSecPowerWatts, ftpWatts: ftpWatts)
        powerZone          = PowerZone.zone(watts: threeSecPowerWatts, ftpWatts: ftpWatts)

        let npValue          = np.normalizedPower
        normalizedPowerWatts = npValue
        intensityFactor      = TrainingLoad.intensityFactor(normalizedPower: npValue, ftpWatts: ftpWatts)
        trainingStressScore  = TrainingLoad.trainingStressScore(durationSec: Double(np.sampleCount),
                                                                normalizedPower: npValue, ftpWatts: ftpWatts)
        averagePowerWatts    = np.averagePower

        nextDrinkInSec = fueling.remainingSec(.drink, movingSec: moving)
        nextGelInSec   = fueling.remainingSec(.gel, movingSec: moving)
        refreshWorkoutProgress(now: now)
    }

    private func makeSummary(endedAt: Date, elapsed: Double) -> CyclingSessionSummary {
        let npValue = np.normalizedPower
        let hasPower = np.sampleCount > 0
        // 課表尚未結束時，目前段以實際量記為提前結束
        let workoutSummary = workoutEngine?.finalSummary(movingSec: max(0, elapsed - pausedAccumulatedSec),
                                                         totalDistanceMeters: pipeline.rawDistanceMeters)
        return CyclingSessionSummary(
            activityUUID:         activityUUID,
            startedAt:            startedAt,
            endedAt:              endedAt,
            distanceMeters:       max(0, pipeline.rawDistanceMeters),
            movingDurationSec:    max(0, elapsed - pausedAccumulatedSec),
            elapsedDurationSec:   elapsed,
            gpsGapTotalSec:       pipeline.gpsGapTotalSec,
            maxSpeedKmh:          stats.maxSpeedKmh,
            averageHeartRate:     stats.averageHeartRate,
            maxHeartRate:         stats.maxHeartRate,
            ftpWatts:             ftpWatts,
            averagePowerWatts:    np.averagePower,
            maxPowerWatts:        hasPower ? np.maxPower : nil,
            normalizedPowerWatts: npValue,
            intensityFactor:      TrainingLoad.intensityFactor(normalizedPower: npValue, ftpWatts: ftpWatts),
            trainingStressScore:  TrainingLoad.trainingStressScore(durationSec: Double(np.sampleCount),
                                                                   normalizedPower: npValue, ftpWatts: ftpWatts),
            powerSampleSec:       np.sampleCount,
            workoutPlanName:      workoutEngine?.planName,
            workoutSummaryJSON:   workoutSummary?.encodedJSON()
        )
    }

    private func announce(_ a: CyclingAnnouncement) {
        onAnnouncement?(a)
    }

    /// 隊友排名播報（車隊控制器經 App 層轉入）：與補給 / 超功率 / 課表同一個動態壓低佇列，
    /// low / medium 不打斷 high。場次靜音時不播（不繞過靜音）。
    func speakTeamRanking(_ text: String, priority: AnnouncementPriority) {
        guard !isMuted, !text.isEmpty else { return }
        audio.speak(text, priority: priority)
    }

    // MARK: Workout

    /// 僅騎乘中推進（暫停時移動時間凍結且不推進，段落剩餘量不流失）。有事件時立即落盤。
    private func advanceWorkout(now: Date) {
        guard phase == .running, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.advance(movingSec: movingDuration(at: now),
                                    totalDistanceMeters: pipeline.rawDistanceMeters)
        workoutEngine = engine
        guard !events.isEmpty else { return }
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    /// 引擎事件轉播報。一次跨越多段時只播最後進入的段落；課表完成 / 提前結束優先於段落播報。
    /// 開始時（isStart）若首段為 0 秒立即推進，只播高優先級的段落 / 完成文案，
    /// 不先播低優先級「開始騎乘」再被打斷。
    private func announceWorkout(_ events: [WorkoutEngineEvent], isStart: Bool) {
        guard let engine = workoutEngine else { return }
        let total = engine.intervals.count
        if events.contains(.workoutEndedEarly) {
            announce(.workoutEndedEarly)
            return
        }
        if events.contains(.workoutCompleted) {
            announce(.workoutCompleted)
            return
        }
        let lastStarted = events.reversed().compactMap { event -> Int? in
            if case let .segmentStarted(index) = event { return index }
            return nil
        }.first
        guard let index = lastStarted, engine.intervals.indices.contains(index) else {
            if isStart { announce(.start) }
            return
        }
        let interval = engine.intervals[index]
        if isStart && index == 0 {
            announce(.workoutStarted(total: total, first: interval))
        } else {
            announce(.workoutSegment(index: index + 1, total: total, interval: interval))
        }
    }

    private func refreshWorkoutProgress(now: Date) {
        guard let engine = workoutEngine else {
            if workoutProgress != nil { workoutProgress = nil }
            return
        }
        let p = engine.progress(movingSec: movingDuration(at: now),
                                totalDistanceMeters: pipeline.rawDistanceMeters)
        if p != workoutProgress { workoutProgress = p }
    }

    // MARK: Checkpoint

    private func makeCheckpoint(now: Date) -> CyclingSessionCheckpoint {
        var cp = CyclingSessionCheckpoint(activityUUID: activityUUID,
                                          startedAt: startedAt,
                                          state: phase == .paused ? .paused : .running)
        cp.movingDurationSec    = movingDuration(at: now)
        cp.pausedAccumulatedSec = pausedAccumulatedSec
        cp.distanceMeters       = pipeline.rawDistanceMeters
        cp.workoutState         = workoutEngine?.snapshot
        cp.sessionStats         = stats
        cp.gpsGapTotalSec       = pipeline.gpsGapTotalSec
        cp.sweetSpotAlertState  = SweetSpotAlertPersistedState(
            lastAlertMovingSec: sweetSpotAlert.lastAlertMovingSec,
            lastSafetyAlertMovingSec: sweetSpotAlert.lastSafetyAlertMovingSec,
            lastAdvisoryMovingSec: advisoryArbiter.lastAdvisoryMovingSec,
            lastAdvisoryKind: advisoryArbiter.lastAdvisoryKind
        )
        return cp
    }

    private func writeCheckpoint(now: Date) {
        guard isActive else { return }
        do {
            try checkpointStore.save(makeCheckpoint(now: now), now: now)
            schedule.markWritten(at: now)
        } catch {
            // encode 失敗時保留舊 checkpoint；下一個 tick 會再嘗試
            print("Cycling checkpoint write failed: \(error.localizedDescription)")
        }
    }

    private func writeCheckpointIfDue(now: Date) {
        if schedule.isDue(now: now) { writeCheckpoint(now: now) }
    }

    private func stopAnnouncements() {
        onStopAnnouncements?()
    }
}
