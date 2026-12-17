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
}

/// 每秒 tick 輸入（由 `LocationManager` 依感測器狀態組出）
struct CyclingTickInput: Equatable {
    /// nil = 未連接功率計；連線但 ≥ 3 秒無封包時呼叫端傳 0
    var powerWatts: Int?
    var cadence: CyclingCadenceReading?
    /// nil = 無有效心率
    var heartRateBpm: Int?
}

// MARK: - Cycling Session Controller

/// 公路車場次控制器：距離（`DistancePipeline` roadCycling 設定）、移動時間、功率指標（3 秒平均 / NP / IF / TSS）、
/// 爬坡超功率警戒與定時補給提醒。
///
/// - 不寫 checkpoint（崩潰復原僅跑步模式支援；公路車未在本次範圍）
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
    /// 靜音：切到 true 時立即停止目前播報並清空佇列
    @Published var isMuted = false {
        didSet { if isMuted && !oldValue { stopAnnouncements() } }
    }

    var isActive: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }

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

    init() {
        self.onAnnouncement = { [weak self] announcement in
            guard let self, !self.isMuted else { return }
            self.audio.announce(announcement)
        }
        self.onStopAnnouncements = { [weak self] in
            self?.audioStorage?.stopSpeaking()
        }
    }

    // MARK: - Lifecycle

    @discardableResult
    func start(preferences: CyclingPreferences, now: Date) -> Bool {
        guard !isActive else { return false }
        resetSessionState(preferences: preferences)
        activityUUID = UUID()
        startedAt    = now
        phase        = .running
        refreshPublished(now: now)
        announce(.start)
        return true
    }

    func pause(now: Date) {
        guard phase == .running else { return }
        phase                 = .paused
        currentPauseStartedAt = now
        overPower.resetWindow()
        threeSec.reset()
        isOverPowerSustained  = false
        refreshPublished(now: now)
    }

    func resume(now: Date) {
        guard phase == .paused else { return }
        if let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
        }
        currentPauseStartedAt = nil
        phase = .running
        // 暫停期間的位移不灌入里程；警戒視窗不跨暫停
        pipeline.resetReference()
        overPower.resetWindow()
        threeSec.reset()
        refreshPublished(now: now)
    }

    /// 結束並回傳摘要。未在進行中（含重複呼叫）時回傳 nil。
    func finish(now: Date) -> CyclingSessionSummary? {
        guard isActive, !isFinishing else { return nil }
        isFinishing = true
        defer { isFinishing = false }

        if phase == .paused, let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
            currentPauseStartedAt = nil
        }
        refreshPublished(now: now)
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        let summary = makeSummary(endedAt: now, elapsed: elapsed)
        phase = .idle
        isOverPowerSustained = false
        gpsGapNoticePending  = false
        stopAnnouncements()
        announce(.finish)
        return summary
    }

    func discard() {
        stopAnnouncements()
        phase = .idle
        resetSessionState(preferences: preferences)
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
        }
        return outcome
    }

    /// 1Hz tick
    func tick(now: Date, input: CyclingTickInput) {
        guard isActive else { return }
        cadence      = input.cadence
        heartRateBpm = input.heartRateBpm.flatMap { $0 > 0 ? $0 : nil }
        powerMeterInputAvailable = input.powerWatts != nil

        guard phase == .running else {
            refreshPublished(now: now)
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

        if overPowerAlertEnabled {
            let avg = input.powerWatts == nil ? nil : threeSec.average
            let decision = overPower.ingest(timestamp: now, threeSecPowerWatts: avg)
            if !decision.sampleIgnored { isOverPowerSustained = decision.isSustainedOver }
            if decision.shouldAnnounce, let avg {
                announce(.overPower(watts: Int(avg.rounded()), thresholdWatts: Int(overPowerThresholdWatts.rounded())))
            }
        }

        let due = fueling.ingest(movingSec: movingDuration(at: now))
        if !due.isEmpty { announce(.fueling(due)) }

        refreshPublished(now: now)
    }

    func acknowledgeGpsGapNotice() {
        pipeline.acknowledgeGapNotice()
        gpsGapNoticePending = false
    }

    // MARK: - Private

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
    }

    private func makeSummary(endedAt: Date, elapsed: Double) -> CyclingSessionSummary {
        let npValue = np.normalizedPower
        let hasPower = np.sampleCount > 0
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
            powerSampleSec:       np.sampleCount
        )
    }

    private func announce(_ a: CyclingAnnouncement) {
        onAnnouncement?(a)
    }

    private func stopAnnouncements() {
        onStopAnnouncements?()
    }
}
