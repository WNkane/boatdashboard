import Foundation
import Combine

// MARK: - Session Stats

/// 跑步場次累計統計（極速 / 心率）。由控制器在「移動中」累計，暫停期間不累計；
/// 寫入 checkpoint，崩潰復原後延續，不依賴 `LocationManager.startRide()` 會清空的累計器。
struct RunningSessionStats: Codable, Equatable {
    /// 僅取通過距離管線（`.accepted`）定位的裝置速度，並以運動模式的合理上限截頂
    var maxSpeedMps: Double = 0
    var heartRateSum: Int = 0
    var heartRateSampleCount: Int = 0
    var maxHeartRate: Int = 0

    var maxSpeedKmh: Double { maxSpeedMps * 3.6 }
    var averageHeartRate: Int { heartRateSampleCount > 0 ? heartRateSum / heartRateSampleCount : 0 }

    mutating func recordSpeed(_ mps: Double, cap: Double) {
        guard mps.isFinite, mps >= 0 else { return }
        maxSpeedMps = max(maxSpeedMps, min(mps, cap))
    }

    mutating func recordHeartRate(_ bpm: Int) {
        guard bpm > 0 else { return }
        heartRateSum         += bpm
        heartRateSampleCount += 1
        maxHeartRate          = max(maxHeartRate, bpm)
    }
}

// MARK: - Km Split State

/// 每公里報時簿記（寫入 checkpoint，復原後延續）
struct KmSplitState: Codable, Equatable {
    /// 最後已播報（或已靜默同步）的整數公里
    var lastAnnouncedKm: Int = 0
    /// 該整數公里點對應的移動時間（秒）
    var lastSplitMovingSec: Double = 0
    /// false：本公里的單圈時間跨越未量測區段（崩潰停機、無法還原的 Undo、一次跨越多公里），
    /// 下一次報時省略「本公里」只報總時間，不播報失真的單圈
    var isReliable: Bool = true
}

// MARK: - Summary

/// 跑步結束（或由 checkpoint 補結案）時寫入 SwiftData 的摘要
struct RunningSessionSummary: Equatable {
    var activityUUID: UUID
    var startedAt: Date
    var endedAt: Date
    var effectiveDistanceMeters: Double
    var movingDurationSec: Double
    var elapsedDurationSec: Double
    var gpsGapTotalSec: Double
    var calibrationEventsJSON: Data?
    var fuelingPlanSnapshotJSON: Data?
    var fuelingPlanName: String?
    var cardiacDriftPercent: Double?
    var cadenceLockSuspectedCount: Int
    var isRecoveredFromCrash: Bool
    /// 累計極值 / 心率統計（來自 `RunningSessionStats`，跨崩潰復原延續）
    var maxSpeedKmh: Double
    var averageHeartRate: Int
    var maxHeartRate: Int
    /// GPX 路線投影 Shadow 統計（`RouteShadowSummary` JSON）；計畫未附路線時為 nil
    var routeShadowSummaryJSON: Data? = nil
    /// 依課表執行時的課表名稱與執行摘要（`WorkoutExecutionSummary` JSON）；未依課表執行為 nil
    var workoutPlanName: String? = nil
    var workoutSummaryJSON: Data? = nil
    /// 主距離來源標註。跑步新場次一律有值（關閉 / 無路線 = .gps）；
    /// 由舊版 checkpoint 補結案（或路線校正狀態損毀無法判定）為 nil = 未標註
    var distanceSourceKind: DistanceSourceKind? = nil

    /// 由 checkpoint 補結案（「結束並儲存目前進度」/「補結案封存」）
    static func fromCheckpoint(_ cp: ActiveSessionCheckpoint, now: Date) -> RunningSessionSummary {
        let plan  = cp.fuelingPlanSnapshotJSON.flatMap(FuelingPlan.fromSnapshotJSON)
        let end   = max(cp.lastCheckpointAt, cp.startedAt)
        let stats = cp.sessionStats ?? RunningSessionStats()
        // 有效距離 = 主距離（路線校正時為 checkpoint 的 mainBase）+ 校正 offset
        let distance = cp.effectiveDistanceMeters
        // 課表：以 checkpoint 當下的進度結案（未結束的目前段記為提前結束）
        let workout = cp.workoutState.flatMap { WorkoutIntervalEngine(snapshot: $0) }
        let workoutSummary = workout.map {
            $0.finalSummary(movingSec: $0.snapshot.lastMovingSec,
                            totalDistanceMeters: $0.snapshot.lastDistanceMeters)
        }
        return RunningSessionSummary(
            activityUUID:              cp.activityUUID,
            startedAt:                 cp.startedAt,
            endedAt:                   end,
            effectiveDistanceMeters:   distance.isFinite ? max(0, distance) : 0,
            movingDurationSec:         max(0, cp.movingDurationSec),
            elapsedDurationSec:        max(0, end.timeIntervalSince(cp.startedAt)),
            gpsGapTotalSec:            cp.gpsGapTotalSec,
            calibrationEventsJSON:     try? JSONEncoder().encode(cp.calibrationEvents),
            fuelingPlanSnapshotJSON:   cp.fuelingPlanSnapshotJSON,
            fuelingPlanName:           plan?.name,
            cardiacDriftPercent:       cp.cardiacDriftBaseline.isEstablished
                                           ? cp.cardiacDriftBaseline.latestDriftPercent : nil,
            cadenceLockSuspectedCount: cp.cadenceLockSuspectedCount,
            isRecoveredFromCrash:      true,
            maxSpeedKmh:               stats.maxSpeedKmh,
            averageHeartRate:          stats.averageHeartRate,
            maxHeartRate:              stats.maxHeartRate,
            routeShadowSummaryJSON:    cp.routeShadowState.flatMap { $0.summary.encodedJSON() },
            workoutPlanName:           workout?.planName,
            workoutSummaryJSON:        workoutSummary?.encodedJSON(),
            distanceSourceKind:        cp.distanceSourceKind
        )
    }
}

// MARK: - Running Session Controller

/// 跑步場次控制器：把純邏輯引擎（距離管線、校正、水站、心率警報、漂移）接到 1Hz tick 與 GPS 定位上。
///
/// - 距離：`DistancePipeline`（四道濾網）→ rawDistance；主距離（mainBase）= raw，
///   路線校正模式且計畫有 GPX 路線時改由 `RouteDistanceArbiter` 仲裁（鎖定路線時跟投影走）；
///   有效距離 = mainBase + `DistanceCalibrator.offsetMeters`
/// - 每秒：`AidStationAlertEngine` / `HighHeartRateAlertEngine` / `CadenceLockDetector` / `CardiacDriftTracker`
///   → 每 60 秒滾動評估交給 `CardiacDriftAlertEngine`（medium 播報；高心率警報優先，互斥抑制）
/// - checkpoint：每 30 秒、狀態轉換、校正 / Undo、水站狀態變更時寫入
///
/// 執行緒：主執行緒專用（主執行緒限定約定，見 `LocationManager` 說明）。由 `LocationManager` 擁有並驅動；
/// Timer 與 CLLocationManager delegate 皆於主 RunLoop 回呼。
/// 龍舟模式不會啟動本控制器（`isActive == false` 時 LocationManager 走原路徑）。
final class RunningSessionController: ObservableObject {

    enum Phase: Equatable {
        case idle
        case running
        case paused
    }

    struct NextStationInfo: Equatable {
        var station: AidStation
        var remainMeters: Double
        var status: AidStationStatus
        /// 以平均速度（無則即時速度）估算抵達時間（秒）
        var etaSec: Double?
    }

    static let paceWindowSec: Double = 30
    static let minMovingSpeedMps: Double = 0.5
    /// 復原時若場次停在「跑步中」且停機超過此秒數，停機期間的距離無法補算，下一公里單圈視為不可靠
    static let splitReliableDowntimeSec: Double = 15

    // MARK: Published UI state

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var effectiveDistanceMeters: Double = 0
    @Published private(set) var movingDurationSec: Double = 0
    @Published private(set) var elapsedDurationSec: Double = 0
    @Published private(set) var currentPaceSecPerKm: Double?
    @Published private(set) var averagePaceSecPerKm: Double?
    @Published private(set) var nextStation: NextStationInfo?
    @Published private(set) var stationStates: [UUID: AidStationRuntimeState] = [:]
    @Published private(set) var calibrationTargets: CalibrationTargets?
    @Published private(set) var undoExpiresAt: Date?
    @Published private(set) var gpsGapNoticePending = false
    @Published private(set) var cadenceLockSuspected = false
    @Published private(set) var isHighHeartRateSustained = false
    @Published private(set) var fuelingPlan: FuelingPlan?
    @Published private(set) var highHRThresholdBpm: Int = RunningPreferences.defaultHighHRThresholdBpm
    /// 課表進度；nil = 本場未依課表執行
    @Published private(set) var workoutProgress: WorkoutProgress?
    /// 本場完賽目標（start / restore 時由當下的偏好設定與計畫決定）；未進行時為 nil
    @Published private(set) var finishTarget: FinishTimeTarget?
    /// 預估完賽時間與目標差值；不可用時 UI 顯示「計算中」
    @Published private(set) var finishEstimate: FinishTimeEstimate = .unavailable(.notActive)
    /// 路線校正狀態；未進行中（待機）一律 .off（待機提示由 View 依偏好 + 計畫判斷）
    @Published private(set) var routeCorrectionStatus: RouteCorrectionStatus = .off
    /// 靜音：切到 true 時立即停止目前播報並清空佇列（不會為此初始化語音引擎）
    @Published var isMuted = false {
        didSet { if isMuted && !oldValue { stopAnnouncements() } }
    }

    var isActive: Bool { phase != .idle }
    var isPaused: Bool { phase == .paused }

    // MARK: Session state

    private(set) var activityUUID = UUID()
    private(set) var startedAt = Date()
    /// 累計極速 / 心率（移動中才累計）
    private(set) var stats = RunningSessionStats()
    private var pausedAccumulatedSec: Double = 0
    private var currentPauseStartedAt: Date?
    private var isRecoveredFromCrash = false
    private var kmSplitEnabled = true
    private var preferences = RunningPreferences()
    private var isFinishing = false

    private var pipeline   = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
    private var calibrator = DistanceCalibrator()
    private var aidEngine: AidStationAlertEngine?
    private var hrEngine   = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(
                                 thresholdBpm: RunningPreferences.defaultHighHRThresholdBpm))
    private var cadenceDetector = CadenceLockDetector()
    private var drift      = CardiacDriftTracker()
    /// 心率漂移語音提醒（輸入為 drift 每 60 秒的滾動評估）
    private var driftAlert = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig())
    /// 輸出甜蜜點超限提醒（場次開始 / 復原時快照歷史推估，場次中不變）
    private var sweetSpotAlert = SweetSpotAlertEngine(config: SweetSpotAlertConfig(), estimate: nil)
    /// 心率漂移 / 輸出甜蜜點共用 300 秒同窗仲裁
    private var advisoryArbiter = AdvisoryArbiter()
    private var schedule   = CheckpointWriteSchedule()
    private var planSnapshotJSON: Data?

    /// GPX 路線投影引擎。路線校正關閉時為 Shadow：只記錄，不得影響水站 / 校正 / 報時 / UI 主距離；
    /// 開啟時由 `routeArbiter` 取其投影距離仲裁主距離（引擎本身不變，Shadow 統計照常記錄）
    private var routeEngine: RouteProjectionEngine?
    private(set) var routeShadowSummary: RouteShadowSummary?
    /// 本場是否要求路線校正（start 時取偏好快照；restore 時取 checkpoint，不看復原當下的偏好）
    private var routeCorrectionRequested = false
    /// 路線校正仲裁器；nil = 主距離走 GPS raw（關閉，或開啟但計畫無可用路線）
    private var routeArbiter: RouteDistanceArbiter?

    /// 課表間歇引擎。距離段以主距離 mainBase 計算（不含里程牌校正 offset），
    /// 避免校正 / Undo 的距離跳變誤觸發換段。路線校正模式下 mainBase 為仲裁後距離，
    /// 投影增量會推進距離段（與舊版「只吃 GPS raw」的差異：段落距離改以路線為準）。
    private(set) var workoutEngine: WorkoutIntervalEngine?
    /// 目前路線投影距離（公尺，已乘 scaleFactor）；計畫未附可用路線時為 nil。刻意不 `@Published`，不驅動 UI
    var routeShadowDistanceMeters: Double? { routeEngine?.distanceMeters }
    var routeShadowMode: RouteMatchMode? { routeEngine?.mode }
    /// 本場主距離來源標註（未進行中為上一場殘值或 .gps，僅供測試 / 除錯）
    var distanceSourceKind: DistanceSourceKind { routeArbiter?.distanceSourceKind ?? .gps }

    /// 每公里報時簿記
    private(set) var split = KmSplitState()
    /// 最近一次已套用校正前的報時簿記；Undo 成功時還原，避免單圈從 Undo 當下重算
    private var splitBeforeCalibration: KmSplitState?
    /// 即時配速視窗（移動時間, 主距離 mainBase）；不含校正 offset，避免校正跳變污染配速。
    /// 路線校正時配速跟投影距離走（與水站 / 預估完賽同一把尺）
    private var paceSamples: [(t: Double, d: Double)] = []
    /// 預估完賽的近期配速視窗（移動時間, 校正後距離）。校正 / Undo 成功時整體平移，resume 時清空。
    /// 不寫入 checkpoint：復原後重新累積，累積足夠前顯示「計算中」
    private var finishEstimator = FinishTimeEstimator()
    /// 心率漂移用的逐秒速度
    private var lastTickRaw: Double?
    private var lastTickMoving: Double?

    private let checkpointStore: SessionCheckpointStore

    /// 播報出口。預設送進動態壓低的 TTS；測試可替換以擷取事件。
    var onAnnouncement: ((RunningAnnouncement) -> Void)?
    /// 停止播報出口（靜音 / 放棄 / 結束前清舊佇列）。預設只在語音引擎已建立時才呼叫 `stopSpeaking()`。
    var onStopAnnouncements: (() -> Void)?

    /// 語音引擎延遲到第一次實際播報才建立（避免提早設定 AVAudioSession）
    private var audioStorage: TrainingAudioManager?
    private var audio: TrainingAudioManager {
        if let a = audioStorage { return a }
        let a = TrainingAudioManager(dynamicDucking: true)
        audioStorage = a
        return a
    }
    /// 測試用：語音引擎是否已建立
    var isAudioInitialized: Bool { audioStorage != nil }

    init(checkpointStore: SessionCheckpointStore = SessionCheckpointStore()) {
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

    /// 是否已有未處理的 checkpoint（未保存的上一場紀錄）
    var hasPendingCheckpoint: Bool { checkpointStore.hasStoredData }

    /// 開始新場次。已在進行中，或存在未處理的 checkpoint（避免覆寫未保存紀錄）時回傳 false 且不變更狀態。
    /// - Parameter workoutPlan: 依課表執行（間歇段落切換與語音）。課表所屬模式不是跑步時忽略課表：
    ///   場次照常開始，但不執行其他模式的課表（避免把龍舟 / 公路車課表套到跑步上）。
    @discardableResult
    func start(plan: FuelingPlan?, preferences: RunningPreferences, now: Date,
               workoutPlan: WorkoutPlan? = nil,
               sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isActive, !checkpointStore.hasStoredData else { return false }
        resetSessionState(preferences: preferences)
        sweetSpotAlert = SweetSpotAlertEngine(
            config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
            estimate: sweetSpotEstimate
        )
        activityUUID          = UUID()
        startedAt             = now
        let runPlan           = plan.flatMap { p -> FuelingPlan? in p.stations.isEmpty ? nil : p }
        fuelingPlan           = plan
        planSnapshotJSON      = plan?.snapshotJSON()
        aidEngine             = runPlan.map { AidStationAlertEngine(plan: $0) }
        // 目標為開始時的快照：場次進行中改設定不影響本場（與其他偏好設定語意一致）
        finishTarget          = FinishTimeTarget.resolve(planOfficialDistanceMeters: plan?.officialDistanceMeters,
                                                         preferences: preferences)
        setUpRouteShadow(plan: plan, restored: nil)
        // 路線校正為開始時的偏好快照（場次中改設定從下一場生效）；計畫無可用路線時主距離走 GPS
        routeCorrectionRequested = preferences.routeCorrectionEnabled
        setUpRouteCorrection(checkpoint: nil)
        // 模式不符（含舊資料 nil = 龍舟）的課表不執行
        workoutEngine         = workoutPlan
            .flatMap { p -> WorkoutPlan? in p.sportMode == .running ? p : nil }
            .flatMap { p -> WorkoutIntervalEngine? in
                WorkoutIntervalEngine(plan: p, movingSec: 0, totalDistanceMeters: 0)
            }
        phase                 = .running
        var workoutEvents: [WorkoutEngineEvent] = []
        if var engine = workoutEngine {
            workoutEvents = engine.begin()
            workoutEngine = engine
        }
        refreshPublished(now: now)
        writeCheckpoint(now: now)
        if workoutEngine != nil {
            // 合併「開始跑步」與第 1 段（避免高優先級段落播報打斷低優先級開始播報）
            announceWorkout(workoutEvents, isStart: true)
        } else {
            announce(.start)
        }
        return true
    }

    /// 由 checkpoint 復原（「繼續記錄」）：還原距離、offset、水站狀態、警報狀態、漂移基準、累計統計與報時簿記。
    /// 已在進行中或 checkpoint 不是跑步模式時回傳 false。
    @discardableResult
    func restore(from cp: ActiveSessionCheckpoint, preferences: RunningPreferences, now: Date,
                 sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isActive, cp.sportMode == .running else { return false }
        resetSessionState(preferences: preferences)
        activityUUID          = cp.activityUUID
        startedAt             = cp.startedAt
        pausedAccumulatedSec  = max(0, cp.pausedAccumulatedSec)
        currentPauseStartedAt = cp.currentPauseStartedAt
        isRecoveredFromCrash  = true
        planSnapshotJSON      = cp.fuelingPlanSnapshotJSON
        let plan              = cp.fuelingPlanSnapshotJSON.flatMap(FuelingPlan.fromSnapshotJSON)
        fuelingPlan           = plan
        aidEngine             = plan.flatMap { p -> FuelingPlan? in p.stations.isEmpty ? nil : p }
                                    .map { AidStationAlertEngine(plan: $0, restoredStates: cp.aidStationStates) }
        // 計畫距離取自 checkpoint 快照；目標時間 / 設定距離取自復原當下傳入的偏好設定（checkpoint 不存目標）
        finishTarget          = FinishTimeTarget.resolve(planOfficialDistanceMeters: plan?.officialDistanceMeters,
                                                         preferences: preferences)
        setUpRouteShadow(plan: plan, restored: cp.routeShadowState)
        pipeline = DistancePipeline.restored(config: DistancePipelineConfig(sportMode: .running),
                                             rawDistanceMeters: max(0, cp.rawDistanceMeters - cp.startOffsetMeters),
                                             gpsGapTotalSec: cp.gpsGapTotalSec,
                                             lastValidFix: cp.lastValidLocation?.asDistanceFix)
        calibrator      = cp.restoredCalibrator
        // 路線校正模式取自 checkpoint（開始時的快照），不看復原當下的偏好：
        // 舊版 checkpoint 無此欄位 → 關閉（維持 Shadow），即使目前偏好已開啟；
        // 反之偏好已關閉也延續本場的路線校正。需在距離管線還原之後（降級時以 GPS raw 錨定）
        routeCorrectionRequested = cp.isRouteCorrectionSession
        setUpRouteCorrection(checkpoint: cp)
        hrEngine        = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: preferences.highHRThresholdBpm),
                                                   restored: cp.highHRAlertState)
        cadenceDetector = CadenceLockDetector(restoredCount: cp.cadenceLockSuspectedCount)
        drift           = CardiacDriftTracker(targetPaceSecPerKm: preferences.targetPaceSecPerKm,
                                              restored: cp.cardiacDriftBaseline)
        // 冷卻與高心率抑制窗由 checkpoint 還原（避免復原後立即重播）；連續計數不持久化，復原後重新累積
        driftAlert      = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(preferences: preferences),
                                                  restored: cp.cardiacDriftAlertState)
        advisoryArbiter = AdvisoryArbiter(lastAdvisoryMovingSec: cp.cardiacDriftAlertState?.lastAdvisoryMovingSec,
                                          lastAdvisoryKind: cp.cardiacDriftAlertState?.lastAdvisoryKind)
        sweetSpotAlert  = SweetSpotAlertEngine(
            config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
            estimate: sweetSpotEstimate,
            restored: SweetSpotAlertPersistedState(
                lastAlertMovingSec: cp.cardiacDriftAlertState?.lastSweetSpotAlertMovingSec,
                lastSafetyAlertMovingSec: cp.cardiacDriftAlertState?.lastHighHeartRateAlertMovingSec,
                lastAdvisoryMovingSec: cp.cardiacDriftAlertState?.lastAdvisoryMovingSec,
                lastAdvisoryKind: cp.cardiacDriftAlertState?.lastAdvisoryKind
            )
        )
        stats           = cp.sessionStats ?? RunningSessionStats()
        // 課表：由 checkpoint 錨點接續同一段（快照內容不合法時捨棄課表，場次照常復原）。restore 本身不播段落。
        // 注意：checkpoint 狀態為 .running（崩潰時正在跑）時，依既有決策停機時間計入移動時間
        // （movingDuration = 經過時間 − 暫停累計，停機期間不算暫停），課表進度也隨之推進：
        // 復原後第一個 tick 可能一次跨越一或多段，並照常播報最後進入的段落 / 課表完成。
        // 狀態為 .paused 時移動時間凍結，接續同一段的剩餘量。
        workoutEngine   = cp.workoutState.flatMap { WorkoutIntervalEngine(snapshot: $0) }
        phase           = cp.state == .running ? .running : .paused
        if phase == .paused && currentPauseStartedAt == nil { currentPauseStartedAt = cp.lastCheckpointAt }
        // 復原後不補播已越過的整數公里；單圈起點沿用 checkpoint，停機造成距離缺口時標記不可靠
        split = Self.restoredSplit(from: cp, effectiveDistance: currentEffectiveDistance, now: now)
        refreshPublished(now: now)
        writeCheckpoint(now: now)
        return true
    }

    func pause(now: Date) {
        guard phase == .running else { return }
        phase                 = .paused
        currentPauseStartedAt = now
        clearAlertFlags()
        driftAlert.resetConsecutive()
        sweetSpotAlert.resetForPause()
        refreshPublished(now: now)
        writeCheckpoint(now: now)
    }

    func resume(now: Date) {
        guard phase == .paused else { return }
        if let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
        }
        currentPauseStartedAt = nil
        phase = .running
        // 暫停期間的位移不得一次灌入里程；警報視窗與漂移速度 buffer 不跨暫停
        pipeline.resetReference()
        hrEngine.resetWindow()
        drift.resumeAfterPause()
        // 漂移提醒的連續計數不跨暫停（暫停前的評估不代表恢復後仍持續漂移）
        driftAlert.resetConsecutive()
        sweetSpotAlert.resetForPause()
        routeEngine?.resetMotionHistory()
        // 暫停期間的投影 / GPS 位移不灌入主距離：下一筆定位只重新錨定，並重新防抖
        routeArbiter?.noteResumeOrRestore()
        clearAlertFlags()
        paceSamples.removeAll()
        // 預估視窗不跨暫停：重新累積，足夠前顯示「計算中」
        finishEstimator.reset()
        lastTickRaw = nil
        lastTickMoving = nil
        refreshPublished(now: now)
        writeCheckpoint(now: now)
    }

    /// 結束：以最終時間刷新並寫入最後一次 checkpoint 後回傳摘要。
    /// checkpoint 保留至呼叫端 SwiftData `save()` 成功後才 `clearCheckpoint()`。
    /// 未在進行中（含重複呼叫）時回傳 nil。
    func finish(now: Date) -> RunningSessionSummary? {
        guard isActive, !isFinishing else { return nil }
        isFinishing = true
        defer { isFinishing = false }

        if phase == .paused, let start = currentPauseStartedAt {
            pausedAccumulatedSec += max(0, now.timeIntervalSince(start))
            currentPauseStartedAt = nil
        }
        // 仍為 active 時刷新，使 elapsed / moving 等 Published 值停在最終時間
        refreshPublished(now: now)
        // 最後一次 checkpoint 以「自結束時刻起暫停」寫入：若 SwiftData 儲存失敗、下次啟動選「繼續記錄」，
        // 結束到復原之間的停機時間計為暫停，不會被當成移動時間灌入配速，也不會以跑步中狀態強制補中斷
        phase                 = .paused
        currentPauseStartedAt = now
        writeCheckpoint(now: now)
        currentPauseStartedAt = nil
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        // 課表尚未結束時，目前段以實際量記為提前結束
        let workoutSummary = workoutEngine?.finalSummary(movingSec: movingDurationSec,
                                                         totalDistanceMeters: mainBaseDistanceMeters)
        let summary = RunningSessionSummary(
            activityUUID:              activityUUID,
            startedAt:                 startedAt,
            endedAt:                   now,
            effectiveDistanceMeters:   max(0, currentEffectiveDistance),
            movingDurationSec:         max(0, elapsed - pausedAccumulatedSec),
            elapsedDurationSec:        elapsed,
            gpsGapTotalSec:            pipeline.gpsGapTotalSec,
            calibrationEventsJSON:     try? JSONEncoder().encode(calibrator.events),
            fuelingPlanSnapshotJSON:   planSnapshotJSON,
            fuelingPlanName:           fuelingPlan?.name,
            cardiacDriftPercent:       drift.summaryDriftPercent,
            cadenceLockSuspectedCount: cadenceDetector.suspectedCount,
            isRecoveredFromCrash:      isRecoveredFromCrash,
            maxSpeedKmh:               stats.maxSpeedKmh,
            averageHeartRate:          stats.averageHeartRate,
            maxHeartRate:              stats.maxHeartRate,
            routeShadowSummaryJSON:    routeShadowSummary?.encodedJSON(),
            workoutPlanName:           workoutEngine?.planName,
            workoutSummaryJSON:        workoutSummary?.encodedJSON(),
            distanceSourceKind:        distanceSourceKind
        )
        phase = .idle
        refreshRouteCorrectionStatus()
        clearTransientFlags()
        // 結束後不殘留預估，避免待機畫面顯示上一場的數字
        clearFinishEstimate()
        // 清掉佇列中過期的水站 / 報時播報，再播「跑步結束」
        stopAnnouncements()
        announce(.finish)
        return summary
    }

    /// 放棄：停止播報、清除 checkpoint 並重置場次狀態。
    /// 目前不在開跑時建立 SwiftData 紀錄（inProgress 生命週期尚未實作），因此不需刪除資料庫物件。
    func discard() {
        stopAnnouncements()
        phase = .idle
        clearCheckpoint()
        resetSessionState(preferences: preferences)
    }

    func clearCheckpoint() {
        checkpointStore.clear()
    }

    // MARK: - Inputs

    /// GPS 定位（暫停中 / 未進行時不輸入，回傳 nil）。回傳管線判定，供呼叫端決定是否記錄軌跡。
    /// - Parameter course: 裝置航向（僅供路線投影 Shadow 使用，不影響距離管線）
    @discardableResult
    func ingest(fix: DistanceFix, course: RouteCourse? = nil, now: Date) -> DistanceFixOutcome? {
        guard phase == .running else { return nil }
        let outcome = pipeline.process(fix)
        if pipeline.gpsGapNoticePending != gpsGapNoticePending {
            gpsGapNoticePending = pipeline.gpsGapNoticePending
        }
        // 路線投影 + 仲裁（路線校正時更新主距離）需在水站 / 距離刷新之前
        feedRouteShadow(fix: fix, course: course, outcome: outcome, now: now)
        if case .accepted = outcome {
            if fix.hasValidSpeed {
                stats.recordSpeed(fix.speedMps, cap: pipeline.config.maxReasonableSpeedMps)
            }
            evaluateAidStations(now: now)
            refreshDistance()
            advanceWorkout(now: now)
        }
        return outcome
    }

    /// 1Hz tick
    /// - Parameters:
    ///   - heartRateBpm: nil = 無有效心率（未連線）
    ///   - cadenceSpm: nil = 步頻無效
    func tick(now: Date, heartRateBpm: Int?, cadenceSpm: Double?) {
        guard isActive else { return }
        calibrator.expireUndoIfNeeded(now: now)

        let moving = movingDuration(at: now)

        if phase == .paused {
            // 暫停中不餵漂移提醒（移動時間凍結；連續計數已於 pause() 重置）
            drift.ingest(CardiacDriftSample(movingElapsedSec: moving, speedMps: 0,
                                            heartRateBpm: heartRateBpm, isPaused: true))
            refreshPublished(now: now)
            writeCheckpointIfDue(now: now)
            return
        }

        evaluateAidStations(now: now)

        let validHR: Int? = heartRateBpm.flatMap { $0 > 0 ? $0 : nil }
        if let hr = validHR { stats.recordHeartRate(hr) }

        // Cadence lock → 高心率警報
        let lock = cadenceDetector.ingest(timestamp: now, heartRateBpm: heartRateBpm, cadenceSpm: cadenceSpm)
        let decision = hrEngine.ingest(HeartRateAlertSample(timestamp: now,
                                                            heartRateBpm: heartRateBpm,
                                                            gradePercent: nil,
                                                            cadenceLockSuspected: lock))
        if validHR == nil {
            // 心率斷線：不得沿用斷線前的持續高心率 / 步頻鎖定狀態
            clearAlertFlags()
        } else if !decision.sampleIgnored {
            cadenceLockSuspected     = lock || decision.suppressedByCadenceLock
            isHighHeartRateSustained = decision.isSustainedHigh
        }
        if decision.shouldAnnounce, let hr = validHR {
            announce(.highHeartRate(bpm: hr))
            // 高心率為安全警報：開啟漂移提醒與甜蜜點提醒的抑制窗（同一 checkpoint 一併持久化）
            driftAlert.noteHighHeartRateAlert(atMovingSec: moving)
            sweetSpotAlert.noteSafetyAlert(atMovingSec: moving)
            writeCheckpoint(now: now)    // 冷卻時間戳需持久化
        }

        // 心率漂移：每秒記錄，每 60 秒的滾動評估交給漂移提醒引擎。
        // 逐秒速度刻意維持 GPS raw（不吃路線校正）：投影增量逐秒量化較粗（鎖定 / 防抖期會停頓再追趕），
        // 會讓速度樣本忽快忽慢、誤判為配速不穩
        let raw = pipeline.rawDistanceMeters
        var instantSpeed = 0.0
        if let r0 = lastTickRaw, let t0 = lastTickMoving, moving > t0 {
            instantSpeed = max(0, (raw - r0) / (moving - t0))
        }
        lastTickRaw = raw
        lastTickMoving = moving
        let evaluation = drift.ingest(CardiacDriftSample(movingElapsedSec: moving, speedMps: instantSpeed,
                                                         heartRateBpm: heartRateBpm, gradePercent: nil,
                                                         cadenceLockSuspected: lock, isPaused: false))
        if let evaluation {
            // 樣本被忽略時 decision 沿用上一筆判定，仍以其持續高心率狀態抑制（安全側）
            let driftDecision = driftAlert.evaluate(
                evaluation,
                isHighHeartRateSustained: decision.isSustainedHigh,
                isSuppressedByOtherAdvisory: advisoryArbiter.isSuppressed(.cardiacDrift, atMovingSec: moving)
            )
            if driftDecision.shouldAnnounce, let bpm = driftDecision.driftBpm {
                advisoryArbiter.recordAnnounced(.cardiacDrift, atMovingSec: moving)
                announce(.cardiacDrift(driftBpm: RunningAnnouncementText.spokenDriftBpm(bpm)))
                writeCheckpoint(now: now)    // 漂移提醒冷卻與共用仲裁窗需持久化
            }
        }

        // 輸出甜蜜點超限提醒：每 30 秒以近 60 秒有效心率滾動平均評估（與心率漂移共用 300 秒仲裁窗）
        // 僅在真的選用賽事補給計畫（distanceSource == .fuelingPlan）時傳 plannedTotalSec；
        // 日常無計畫跑步傳 nil，讓 horizon 走無計畫預設路徑，避免誤進 finalStretch 或短跑失準。
        let plannedTotalSec: Double? = (finishTarget?.distanceSource == .fuelingPlan) ? finishTarget?.timeSec : nil
        let ssDecision = sweetSpotAlert.ingest(
            movingSec: moving,
            heartRateBpm: validHR,
            plannedTotalSec: plannedTotalSec,
            isSafetyAlertSustained: decision.isSustainedHigh,
            isSuppressedByOtherAdvisory: advisoryArbiter.isSuppressed(.sweetSpot, atMovingSec: moving)
        )
        if ssDecision.shouldAnnounce, let cur = ssDecision.rollingAvgHR, let cap = ssDecision.capBpm {
            advisoryArbiter.recordAnnounced(.sweetSpot, atMovingSec: moving)
            announce(.sweetSpot(currentBpm: RunningAnnouncementText.spokenHeartRateBpm(cur),
                                capBpm: RunningAnnouncementText.spokenHeartRateBpm(cap)))
            writeCheckpoint(now: now)
        }

        // 配速視窗（主距離，不含校正 offset）
        paceSamples.append((t: moving, d: mainBaseDistanceMeters))
        paceSamples.removeAll { moving - $0.t > Self.paceWindowSec }
        // 預估完賽視窗（校正後距離；校正 / Undo 時另行平移）
        finishEstimator.record(movingSec: moving, distanceMeters: currentEffectiveDistance)

        // 路線投影 Shadow：只記錄偏差，不回寫任何主距離狀態。
        // 路線校正開啟時仍照常記錄（偏差 = 引擎距離 vs 校正後有效距離），供賽後比對
        if let engine = routeEngine {
            routeShadowSummary?.record(routeMatchedMeters: engine.distanceMeters,
                                       effectiveMeters: currentEffectiveDistance,
                                       mode: engine.mode)
        }

        announceKmSplitIfNeeded(moving: moving)
        advanceWorkout(now: now)
        refreshPublished(now: now)
        writeCheckpointIfDue(now: now)
    }

    func acknowledgeGpsGapNotice() {
        pipeline.acknowledgeGapNotice()
        gpsGapNoticePending = false
    }

    // MARK: - Workout

    /// 跳過目前課表段（跳最後一段 = 課表完成）。暫停中亦可操作（移動時間凍結，不影響下一段剩餘量）。
    func skipWorkoutSegment(now: Date) {
        guard isActive, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.skip(movingSec: movingDuration(at: now),
                                 totalDistanceMeters: mainBaseDistanceMeters)
        workoutEngine = engine
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    /// 提前結束課表（場次繼續記錄）
    func endWorkoutEarly(now: Date) {
        guard isActive, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.endEarly(movingSec: movingDuration(at: now),
                                     totalDistanceMeters: mainBaseDistanceMeters)
        workoutEngine = engine
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    // MARK: - Calibration

    /// 使用者「經過里程牌」當下的距離快照。確認對話框 / 自訂 km 表單開著時使用者仍在前進，
    /// 若以按下確認時的距離計算修正量，會把這段期間跑的距離（常見 10–40 m）吃掉。
    struct CalibrationReference: Equatable {
        var activityUUID: UUID
        var effectiveDistanceMeters: Double
        /// 擷取當下的校正 offset；之後若又校正 / Undo，快照即失效
        var calibrationOffsetMeters: Double
        var capturedAt: Date
    }

    /// 擷取里程牌快照（點校正按鈕 / 開啟自訂 km 時呼叫）。未進行中時為 nil。
    func calibrationReference(now: Date) -> CalibrationReference? {
        guard isActive else { return nil }
        return CalibrationReference(activityUUID: activityUUID,
                                    effectiveDistanceMeters: currentEffectiveDistance,
                                    calibrationOffsetMeters: calibrator.offsetMeters,
                                    capturedAt: now)
    }

    /// 快照仍屬於本場次、offset 未變、時間未倒退且距離有限時才採用；否則退回目前距離
    private func usableReference(_ ref: CalibrationReference?, now: Date) -> CalibrationReference? {
        guard let ref,
              ref.activityUUID == activityUUID,
              ref.calibrationOffsetMeters == calibrator.offsetMeters,
              ref.capturedAt <= now,
              ref.effectiveDistanceMeters.isFinite,
              ref.effectiveDistanceMeters <= currentEffectiveDistance + 0.001 else { return nil }
        return ref
    }

    /// 里程牌校正。`.applied` 後已完成水站狀態重導與 checkpoint 寫入。
    /// - Parameter reference: 經過里程牌當下的快照（`calibrationReference(now:)`）；
    ///   修正量以快照距離計算，快照後已前進的距離保留在有效距離中
    @discardableResult
    func calibrate(targetKm: Int, entry: CalibrationEntry, confirmed: Bool, now: Date,
                   reference: CalibrationReference? = nil) -> CalibrationResult {
        guard isActive else { return .invalidDistance }
        let ref = usableReference(reference, now: now)
        let before = ref?.effectiveDistanceMeters ?? currentEffectiveDistance
        let splitBefore = split
        let offsetBefore = calibrator.offsetMeters
        let result = calibrator.apply(targetKm: targetKm,
                                      effectiveDistance: before,
                                      entry: entry,
                                      confirmed: confirmed,
                                      currentStationStates: aidEngine?.states ?? [:],
                                      now: now)
        if case .applied = result {
            // 校正跳變不得進入預估視窗：既有樣本整體平移同一 offset 變化量
            finishEstimator.shiftDistances(by: calibrator.offsetMeters - offsetBefore)
            if var engine = aidEngine {
                let events = engine.redirectAfterCalibration(effectiveDistance: currentEffectiveDistance, now: now)
                aidEngine = engine
                handle(events)
            }
            // 校正 = 使用者經過實體里程牌（整數公里）的時刻為單圈起點（有快照時取快照時間）
            splitBeforeCalibration = splitBefore
            // 快照後已跑過下一個整公里：單圈起點不明，標記不可靠並以現在為起點，避免把 >1km 時間當 1km 配速
            let crossedNextKm = Self.wholeKm(currentEffectiveDistance) > targetKm
            split = KmSplitState(lastAnnouncedKm: Self.wholeKm(currentEffectiveDistance),
                                 lastSplitMovingSec: movingDuration(at: crossedNextKm ? now : (ref?.capturedAt ?? now)),
                                 isReliable: !crossedNextKm)
            refreshPublished(now: now)
            writeCheckpoint(now: now)
        }
        return result
    }

    func canUndoCalibration(now: Date) -> Bool { calibrator.canUndo(now: now) }

    func undoRemainingSec(now: Date) -> Double { calibrator.undoRemainingSec(now: now) }

    @discardableResult
    func undoCalibration(now: Date) -> Bool {
        let offsetBefore = calibrator.offsetMeters
        guard let undo = calibrator.undo(effectiveDistance: currentEffectiveDistance, now: now) else {
            refreshPublished(now: now)
            return false
        }
        // Undo 的距離跳變同樣平移預估視窗樣本
        finishEstimator.shiftDistances(by: calibrator.offsetMeters - offsetBefore)
        if var engine = aidEngine {
            let events = engine.restoreAfterUndo(previousStates: undo.previousStationStates,
                                                 effectiveDistance: currentEffectiveDistance,
                                                 now: now)
            aidEngine = engine
            handle(events)
        }
        // 還原校正前的報時簿記；無法還原（例如復原後才 Undo）時本公里單圈標記不可靠
        if let previous = splitBeforeCalibration {
            split = previous
        } else {
            split = KmSplitState(lastAnnouncedKm: Self.wholeKm(currentEffectiveDistance),
                                 lastSplitMovingSec: movingDuration(at: now),
                                 isReliable: false)
        }
        splitBeforeCalibration = nil
        refreshPublished(now: now)
        writeCheckpoint(now: now)
        return true
    }

    /// 自訂 km 的修正量與風險（供 UI 顯示與二次確認判斷）
    func calibrationPreview(targetKm: Int, reference: CalibrationReference? = nil,
                            now: Date = Date()) -> (delta: Double, risk: CalibrationRisk)? {
        let base = usableReference(reference, now: now)?.effectiveDistanceMeters ?? currentEffectiveDistance
        let d = DistanceCalibrator.delta(targetKm: targetKm, effectiveDistance: base)
        guard d.isFinite else { return nil }
        return (d, DistanceCalibrator.risk(forDelta: d))
    }

    // MARK: - Km split helpers (純函式，可單元測試)

    /// 整數公里（容許 1 mm 浮點誤差，避免校正到 5000 m 時被算成 4 km）
    static func wholeKm(_ meters: Double) -> Int {
        guard meters.isFinite, meters > 0 else { return 0 }
        return Int(floor((meters + 0.001) / 1000))
    }

    /// 由 checkpoint 還原報時簿記
    static func restoredSplit(from cp: ActiveSessionCheckpoint, effectiveDistance: Double, now: Date) -> KmSplitState {
        let km     = wholeKm(effectiveDistance)
        let moving = max(0, cp.movingDurationSec)
        guard let saved = cp.kmSplitState, saved.lastAnnouncedKm == km,
              saved.lastSplitMovingSec.isFinite else {
            return KmSplitState(lastAnnouncedKm: km, lastSplitMovingSec: moving, isReliable: false)
        }
        // 停在跑步中且停機過久：停機期間的距離不補算，下一公里單圈會被灌水
        let downtime = max(0, now.timeIntervalSince(cp.lastCheckpointAt))
        let lostDistance = cp.state == .running && downtime > splitReliableDowntimeSec
        return KmSplitState(lastAnnouncedKm: km,
                            lastSplitMovingSec: min(max(0, saved.lastSplitMovingSec), moving),
                            isReliable: saved.isReliable && !lostDistance)
    }

    // MARK: - Private

    /// 主距離（未含手動校正 offset）：路線校正仲裁器啟用時為仲裁後距離，否則為距離管線 raw（與舊版一致）
    private var mainBaseDistanceMeters: Double {
        routeArbiter?.mainDistanceMeters ?? pipeline.rawDistanceMeters
    }

    /// 有效距離 = mainBase + 校正 offset。手動校正 / Undo 語意不變：offset 疊加在 mainBase 上，
    /// 校正後以覆寫值為基準，之後的投影 / GPS 增量繼續累計
    private var currentEffectiveDistance: Double {
        RunDistance.effective(rawDistanceMeters: mainBaseDistanceMeters,
                              startOffsetMeters: 0,
                              calibrationOffsetMeters: calibrator.offsetMeters)
    }

    private func movingDuration(at now: Date) -> Double {
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        var paused  = pausedAccumulatedSec
        if let start = currentPauseStartedAt { paused += max(0, now.timeIntervalSince(start)) }
        return max(0, elapsed - paused)
    }

    private func resetEngines(preferences: RunningPreferences) {
        self.preferences = preferences
        pipeline        = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        calibrator      = DistanceCalibrator()
        aidEngine       = nil
        hrEngine        = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: preferences.highHRThresholdBpm))
        cadenceDetector = CadenceLockDetector()
        drift           = CardiacDriftTracker(targetPaceSecPerKm: preferences.targetPaceSecPerKm)
        // 開關與門檻為場次開始（或復原）時的快照，場次中改設定從下一場生效
        driftAlert      = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(preferences: preferences))
        sweetSpotAlert  = SweetSpotAlertEngine(config: SweetSpotAlertConfig(isEnabled: preferences.sweetSpotAlertEnabled),
                                               estimate: nil)
        advisoryArbiter = AdvisoryArbiter()
        schedule        = CheckpointWriteSchedule()
        kmSplitEnabled  = preferences.kmSplitAnnouncementEnabled
        highHRThresholdBpm = preferences.highHRThresholdBpm
        split                  = KmSplitState()
        splitBeforeCalibration = nil
        routeEngine            = nil
        routeShadowSummary     = nil
        routeCorrectionRequested = false
        routeArbiter           = nil
        if routeCorrectionStatus != .off { routeCorrectionStatus = .off }
        paceSamples.removeAll()
        lastTickRaw    = nil
        lastTickMoving = nil
        clearTransientFlags()
    }

    /// 引擎與所有場次 / UI 狀態歸零（start / restore 前、discard 後）
    private func resetSessionState(preferences: RunningPreferences) {
        resetEngines(preferences: preferences)
        activityUUID            = UUID()
        pausedAccumulatedSec    = 0
        currentPauseStartedAt   = nil
        isRecoveredFromCrash    = false
        stats                   = RunningSessionStats()
        fuelingPlan             = nil
        planSnapshotJSON        = nil
        effectiveDistanceMeters = 0
        movingDurationSec       = 0
        elapsedDurationSec      = 0
        currentPaceSecPerKm     = nil
        averagePaceSecPerKm     = nil
        nextStation             = nil
        stationStates           = [:]
        workoutEngine           = nil
        workoutProgress         = nil
        clearFinishEstimate()
    }

    /// 預估完賽狀態歸零（start / restore 前、finish / discard 後）
    private func clearFinishEstimate() {
        finishEstimator.reset()
        finishTarget   = nil
        finishEstimate = .unavailable(.notActive)
    }

    /// 心率警報暫態（暫停 / 繼續 / 心率斷線時重設）
    private func clearAlertFlags() {
        if cadenceLockSuspected { cadenceLockSuspected = false }
        if isHighHeartRateSustained { isHighHeartRateSustained = false }
    }

    /// 結束 / 重置時清除所有暫態旗標
    private func clearTransientFlags() {
        clearAlertFlags()
        gpsGapNoticePending    = false
        undoExpiresAt          = nil
        calibrationTargets     = nil
        splitBeforeCalibration = nil
    }

    private func evaluateAidStations(now: Date) {
        guard var engine = aidEngine else { return }
        let events = engine.update(effectiveDistance: currentEffectiveDistance, now: now)
        aidEngine = engine
        guard !events.isEmpty else { return }
        handle(events)
        refreshStations(now: now)
        writeCheckpoint(now: now)    // 水站狀態變更即落盤
    }

    private func handle(_ events: [AidStationAlertEvent]) {
        guard let engine = aidEngine else { return }
        for event in events {
            guard let station = engine.stations.first(where: { $0.id == event.stationID }) else { continue }
            switch event {
            case let .preAlert(_, remain, kind, shouldAnnounce):
                guard shouldAnnounce else { continue }
                // 正常前進播報 preAlertMeters；校正補播依實際剩餘距離
                let meters = kind == .normal ? engine.preAlertTriggerMeters : remain
                announce(.aidPreAlert(station: station, remainMeters: meters, kind: kind))
            case let .arrived(_, _, shouldAnnounce):
                if shouldAnnounce { announce(.aidArrival(station: station)) }
            case .passed, .skippedByCalibration, .rearmed:
                break
            }
        }
    }

    // MARK: Route shadow

    /// 依計畫路線建立投影引擎（start / restore）。scaleFactor = official / gpxTotal（無公告距離為 1）
    private func setUpRouteShadow(plan: FuelingPlan?, restored: RouteShadowCheckpointState?) {
        guard let plan, let route = plan.gpxRoute, route.isUsable else {
            routeEngine = nil
            routeShadowSummary = nil
            return
        }
        let scale = GPXRouteScale.factor(officialMeters: plan.officialDistanceMeters,
                                         routeMeters: route.totalDistanceMeters)
        routeEngine = RouteProjectionEngine(route: route, scaleFactor: scale, restored: restored?.engine)
        guard let engine = routeEngine else {
            routeShadowSummary = nil
            return
        }
        routeShadowSummary = restored?.summary
            ?? RouteShadowSummary(routeName: route.name,
                                  routeLengthMeters: engine.routeLengthMeters,
                                  scaleFactor: engine.scaleFactor)
    }

    /// 建立路線校正仲裁器（start / restore；需在 `setUpRouteShadow` 與距離管線還原之後呼叫）。
    ///
    /// - 未要求路線校正 → 無仲裁器（主距離 = GPS raw，與舊版完全一致）
    /// - start：有引擎 → 新仲裁器（搜尋中）；無可用路線 → 無仲裁器，狀態 `.unavailableNoRoute`
    /// - restore（`checkpoint` 非 nil）：
    ///   1. 有仲裁器狀態 → 還原（下一筆只重新錨定）；路線 / 引擎無法建立（快照損毀）→ 降級為只走 GPS，
    ///      以 lastMain 錨定 GPS raw 續算，曾鎖定則標為混合
    ///   2. 仲裁器狀態損毀（無法解碼，或 lastMain 不合理將被消毒歸 0）但有合理 mainBase
    ///      → 以 mainBase 為起點重新搜尋（有引擎仍可重鎖），
    ///      是否曾鎖定不明 → 保守標為混合（曾退回 GPS）；有效距離不會退回 raw + offset 而倒退
    ///   3. 兩者皆無（開啟但開始時無路線）→ 維持無仲裁器
    private func setUpRouteCorrection(checkpoint cp: ActiveSessionCheckpoint?) {
        routeArbiter = nil
        guard routeCorrectionRequested else {
            refreshRouteCorrectionStatus()
            return
        }
        if let cp {
            // 狀態可解碼但 lastMain 不合理（將被仲裁器消毒歸 0）而 mainBase 合理 → 視同狀態損毀走 mainBase 延續，
            // 避免復原後主距離歸 0（與復原提示的距離不一致）。判斷與補結案標註共用（見 checkpoint
            // `restorableRouteCorrectionState`）。錨點欄位不需檢查：還原後下一筆一律以 lastMain 重新錨定。
            // 標註差異：此處損毀路徑標 mixedFallback，補結案標 nil，理由見 checkpoint `distanceSourceKind`
            if let saved = cp.restorableRouteCorrectionState {
                var arbiter = RouteDistanceArbiter(restored: saved)
                if routeEngine == nil { arbiter.degradeToGpsOnly() }
                arbiter.noteResumeOrRestore()
                routeArbiter = arbiter
            } else if let mainBase = cp.plausibleMainBaseMeters {
                var arbiter = RouteDistanceArbiter(restored: RouteArbiterPersistedState(
                    state: .searching,
                    anchorMainMeters: mainBase,
                    anchorSourceMeters: pipeline.rawDistanceMeters,
                    lastMainMeters: mainBase,
                    everLocked: true,
                    everUnlocked: true))
                // 狀態不明：不論有無引擎都從搜尋重新開始（有引擎時可再鎖定路線）
                if routeEngine == nil { arbiter.degradeToGpsOnly() }
                arbiter.noteResumeOrRestore()
                routeArbiter = arbiter
            }
        } else if routeEngine != nil {
            routeArbiter = RouteDistanceArbiter()
        }
        refreshRouteCorrectionStatus()
    }

    /// 只輸入通過座標 / 時間 / 跳點驗證的定位；GPS 增量取距離管線實際累加的 Δd（參考點重設 / 中斷為 0）。
    /// 同一批定位同時餵給路線校正仲裁器（rejected 不餵，語意與 Shadow 一致）
    private func feedRouteShadow(fix: DistanceFix, course: RouteCourse?, outcome: DistanceFixOutcome, now: Date) {
        guard routeEngine != nil || routeArbiter != nil else { return }
        let delta: Double
        switch outcome {
        case let .accepted(d, _):
            delta = d
        case .gpsGap:
            // 長中斷前後的定位不可拿來推算位移航向
            routeEngine?.resetMotionHistory()
            // 長中斷（> 15 秒）不補距：引擎照常以復訊點匹配路線（維持鎖定、單調視窗跟上），
            // 但仲裁器於復訊點只重新錨定，不把中斷期間的投影增量（最多視窗 250 m）一次灌入主距離。
            // 與距離管線「長中斷不補距」及「GPS 曾中斷，建議下一里程牌校正」提示一致，也避免即時配速被污染
            routeArbiter?.noteResumeOrRestore()
            delta = 0
        case .referenceSet, .shortGapNotInterpolated:
            delta = 0
        case .rejectedInvalidCoordinate, .rejectedAccuracy, .rejectedTimestamp,
             .rejectedOutlier, .rejectedStationary:
            return
        }
        let step = routeEngine?.ingest(RouteMatchInput(timestamp: fix.timestamp,
                                                       latitude: fix.latitude,
                                                       longitude: fix.longitude,
                                                       course: course,
                                                       gpsDeltaMeters: delta))
        feedRouteArbiter(timestamp: fix.timestamp, step: step, now: now)
    }

    /// 仲裁器輸入：投影距離用 lastMatchedAlong × scale（不用含 GPS fallback 的 engine.distanceMeters）。
    /// 無引擎（降級）時投影 / 模式皆為 nil，只走 GPS 增量且不會產生鎖定事件
    private func feedRouteArbiter(timestamp: Date, step: RouteMatchStep?, now: Date) {
        guard var arbiter = routeArbiter else { return }
        let projected: Double? = step == nil ? nil : routeEngine?.projectedDistanceMeters
        let event = arbiter.ingest(RouteArbiterInput(timestamp: timestamp,
                                                     engineMode: step?.mode,
                                                     crossTrackMeters: step?.crossTrackMeters,
                                                     projectedDistanceMeters: projected,
                                                     gpsRawDistanceMeters: pipeline.rawDistanceMeters))
        routeArbiter = arbiter
        refreshRouteCorrectionStatus()
        guard let event else { return }
        switch event {
        case .firstLocked:
            // 首次鎖定不播報：開跑前後播報已多（開始 / 課表段落），畫面狀態列即可
            break
        case .unlocked:
            announce(.routeCorrectionUnlocked)
        case .relocked:
            announce(.routeCorrectionRelocked)
        }
        // 來源切換立即落盤（崩潰復原後狀態與錨點一致）
        writeCheckpoint(now: now)
    }

    private func refreshRouteCorrectionStatus() {
        let status: RouteCorrectionStatus
        if !isActive {
            status = .off
        } else if let arbiter = routeArbiter {
            // 無引擎（復原時路線無法重建）且從未鎖定：永遠不可能鎖定，顯示「無可用路線」而非整場「搜尋路線中」。
            // 曾鎖定的降級為 fallback，維持「已退回 GPS」顯示；start 時一定有引擎，不受影響
            if routeEngine == nil, arbiter.status == .searching {
                status = .unavailableNoRoute
            } else {
                status = arbiter.status
            }
        } else {
            status = routeCorrectionRequested ? .unavailableNoRoute : .off
        }
        if status != routeCorrectionStatus { routeCorrectionStatus = status }
    }

    private func announceKmSplitIfNeeded(moving: Double) {
        let km = Self.wholeKm(currentEffectiveDistance)
        guard km > split.lastAnnouncedKm else { return }
        // 一次跨越多公里（理論上只會因校正發生，校正已同步）時單圈不具意義
        let reliable = split.isReliable && km == split.lastAnnouncedKm + 1
        let splitSec: Double? = reliable ? max(0, moving - split.lastSplitMovingSec) : nil
        split = KmSplitState(lastAnnouncedKm: km, lastSplitMovingSec: max(0, moving), isReliable: true)
        if kmSplitEnabled {
            announce(.kmSplit(km: km, splitSec: splitSec, totalSec: max(0, moving)))
        }
    }

    private func announce(_ a: RunningAnnouncement) {
        onAnnouncement?(a)
    }

    /// 隊友排名播報（車隊控制器經 App 層轉入）：與水站 / 課表 / 每公里報時同一個動態壓低佇列，
    /// low / medium 不打斷 high。場次靜音時不播（不繞過靜音）。
    func speakTeamRanking(_ text: String, priority: AnnouncementPriority) {
        guard !isMuted, !text.isEmpty else { return }
        audio.speak(text, priority: priority)
    }

    // MARK: Workout

    /// 僅跑步中推進（暫停時移動時間凍結且不推進，段落剩餘量不流失）。有事件時立即落盤。
    private func advanceWorkout(now: Date) {
        guard phase == .running, var engine = workoutEngine, !engine.isFinished else { return }
        let events = engine.advance(movingSec: movingDuration(at: now),
                                    totalDistanceMeters: mainBaseDistanceMeters)
        workoutEngine = engine
        guard !events.isEmpty else { return }
        announceWorkout(events, isStart: false)
        refreshWorkoutProgress(now: now)
        writeCheckpoint(now: now)
    }

    /// 引擎事件轉播報。一次跨越多段時只播最後進入的段落；課表完成 / 提前結束優先於段落播報。
    /// 開始時（isStart）若首段為 0 秒立即推進，只播高優先級的段落 / 完成文案，
    /// 不先播低優先級「開始跑步」再被打斷。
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
                                totalDistanceMeters: mainBaseDistanceMeters)
        if p != workoutProgress { workoutProgress = p }
    }

    private func stopAnnouncements() {
        onStopAnnouncements?()
    }

    // MARK: Published refresh

    private func refreshDistance() {
        effectiveDistanceMeters = currentEffectiveDistance
        calibrationTargets      = isActive ? DistanceCalibrator.targets(effectiveDistance: currentEffectiveDistance) : nil
    }

    private func refreshStations(now: Date) {
        stationStates = aidEngine?.states ?? [:]
        guard let engine = aidEngine,
              let next = engine.nextStation(effectiveDistance: currentEffectiveDistance) else {
            nextStation = nil
            return
        }
        var speed: Double?
        if let avg = averagePaceSecPerKm, avg > 0 { speed = 1000 / avg }
        else if let cur = currentPaceSecPerKm, cur > 0 { speed = 1000 / cur }
        let eta: Double? = speed.map { v -> Double in next.remainMeters > 0 ? next.remainMeters / v : 0 }
        nextStation = NextStationInfo(station: next.station,
                                      remainMeters: next.remainMeters,
                                      status: engine.state(for: next.station.id).status,
                                      etaSec: eta)
    }

    private func refreshPublished(now: Date) {
        elapsedDurationSec = isActive ? max(0, now.timeIntervalSince(startedAt)) : elapsedDurationSec
        movingDurationSec  = isActive ? movingDuration(at: now) : movingDurationSec
        refreshRouteCorrectionStatus()
        refreshDistance()

        // 即時配速：最近 30 秒主距離增量（不含校正 offset）
        if phase == .running, let first = paceSamples.first, let last = paceSamples.last, last.t > first.t {
            let v = max(0, last.d - first.d) / (last.t - first.t)
            currentPaceSecPerKm = v >= Self.minMovingSpeedMps ? 1000 / v : nil
        } else {
            currentPaceSecPerKm = nil
        }
        // 平均配速：有效距離 / 移動時間（50m 以下不顯示）
        let eff = currentEffectiveDistance
        averagePaceSecPerKm = (eff > 50 && movingDurationSec > 0) ? movingDurationSec / (eff / 1000) : nil

        refreshFinishEstimate(effectiveDistance: eff)
        refreshStations(now: now)
        refreshWorkoutProgress(now: now)
        let newUndo = calibrator.pendingUndo.flatMap {
            DistanceCalibrator.isUndoWindowOpen($0, now: now) ? $0.expiresAt : nil
        }
        if newUndo != undoExpiresAt { undoExpiresAt = newUndo }
    }

    /// 預估完賽：暫停 / 未進行時為「計算中」（由估算器依 isActive / isPaused 判定）
    private func refreshFinishEstimate(effectiveDistance: Double) {
        let estimate: FinishTimeEstimate
        if let target = finishTarget {
            estimate = finishEstimator.estimate(FinishTimeEstimator.Input(
                effectiveDistanceMeters: effectiveDistance,
                movingSec: movingDurationSec,
                targetDistanceMeters: target.distanceMeters,
                targetTimeSec: target.timeSec,
                isActive: isActive,
                isPaused: isPaused))
        } else {
            estimate = .unavailable(.notActive)
        }
        if estimate != finishEstimate { finishEstimate = estimate }
    }

    // MARK: Checkpoint

    private func makeCheckpoint(now: Date) -> ActiveSessionCheckpoint {
        var cp = ActiveSessionCheckpoint(activityUUID: activityUUID,
                                         sportMode: .running,
                                         startedAt: startedAt,
                                         state: phase == .paused ? .paused : .running,
                                         fuelingPlanSnapshotJSON: planSnapshotJSON)
        cp.movingDurationSec         = movingDuration(at: now)
        cp.pausedAccumulatedSec      = pausedAccumulatedSec
        cp.currentPauseStartedAt     = currentPauseStartedAt
        cp.rawDistanceMeters         = pipeline.rawDistanceMeters
        cp.gpsGapTotalSec            = pipeline.gpsGapTotalSec
        cp.lastValidLocation         = pipeline.lastValidFix.map { CheckpointLocation(fix: $0) }
        cp.aidStationStates          = aidEngine?.states ?? [:]
        cp.apply(calibrator: calibrator)
        cp.highHRAlertState          = hrEngine.persistedState
        cp.cadenceLockSuspectedCount = cadenceDetector.suspectedCount
        cp.cardiacDriftBaseline      = drift.persistedState
        var driftState = driftAlert.persistedState
        driftState.lastSweetSpotAlertMovingSec = sweetSpotAlert.lastAlertMovingSec
        driftState.lastAdvisoryMovingSec       = advisoryArbiter.lastAdvisoryMovingSec
        driftState.lastAdvisoryKind            = advisoryArbiter.lastAdvisoryKind
        cp.cardiacDriftAlertState              = driftState
        cp.sessionStats              = stats
        cp.kmSplitState              = split
        if let engine = routeEngine, let summary = routeShadowSummary {
            cp.routeShadowState = RouteShadowCheckpointState(engine: engine.persistedState, summary: summary)
        }
        cp.workoutState              = workoutEngine?.snapshot
        // 路線校正：一律寫入開始時的模式（新版 checkpoint 可區分「關閉」與「舊版未標註」）；
        // 仲裁器啟用時另存其狀態與主距離（狀態欄位損毀時以 mainBase 延續，見 setUpRouteCorrection）
        cp.routeCorrectionEnabled    = routeCorrectionRequested
        if let arbiter = routeArbiter {
            cp.routeCorrectionState   = arbiter.persistedState
            cp.mainBaseDistanceMeters = arbiter.mainDistanceMeters
        }
        return cp
    }

    private func writeCheckpoint(now: Date) {
        guard isActive else { return }
        do {
            try checkpointStore.save(makeCheckpoint(now: now), now: now)
            schedule.markWritten(at: now)
        } catch {
            // encode 失敗時保留舊 checkpoint；下一個 tick 會再嘗試
            print("Checkpoint write failed: \(error.localizedDescription)")
        }
    }

    private func writeCheckpointIfDue(now: Date) {
        if schedule.isDue(now: now) { writeCheckpoint(now: now) }
    }
}
