import Foundation

// MARK: - Session State

/// 進行中場次狀態（寫入 checkpoint 的 `state` 欄位，以字串編碼）
enum CheckpointSessionState: String, Codable {
    case running
    case paused
    case autoPaused
}

struct CheckpointLocation: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var timestamp: Date
    var horizontalAccuracy: Double

    init(latitude: Double, longitude: Double, timestamp: Date, horizontalAccuracy: Double) {
        self.latitude           = latitude
        self.longitude          = longitude
        self.timestamp          = timestamp
        self.horizontalAccuracy = horizontalAccuracy
    }

    init(fix: DistanceFix) {
        self.init(latitude: fix.latitude, longitude: fix.longitude,
                  timestamp: fix.timestamp, horizontalAccuracy: fix.horizontalAccuracy)
    }

    /// 轉回距離管線樣本（速度未知）
    var asDistanceFix: DistanceFix {
        DistanceFix(timestamp: timestamp, latitude: latitude, longitude: longitude,
                    horizontalAccuracy: horizontalAccuracy, speedMps: -1)
    }
}

// MARK: - Active Session Checkpoint

/// 進行中場次的完整 checkpoint。
/// 寫入時機（由呼叫端驅動）：每 30 秒、每次狀態轉換、起跑歸零、里程牌校正 / Undo、水站狀態變更。
struct ActiveSessionCheckpoint: Codable, Equatable {
    static let currentSchemaVersion = 1

    // 場次識別
    var schemaVersion: Int
    var activityUUID: UUID
    var sportModeRaw: String
    var state: CheckpointSessionState
    var startedAt: Date
    var lastCheckpointAt: Date

    // 時間與暫停累計
    var movingDurationSec: Double
    var pausedAccumulatedSec: Double
    var currentPauseStartedAt: Date?

    // 距離與起跑 / 定位狀態
    var startOffsetMeters: Double
    var startLineZeroedAt: Date?
    var rawDistanceMeters: Double
    var calibrationOffsetMeters: Double
    var gpsGapTotalSec: Double
    /// 重啟後僅供計算中斷時長並累計 gpsGapTotalSec，禁止用來直線補距
    var lastValidLocation: CheckpointLocation?

    // 補給計畫與水站 / 校正狀態
    var fuelingPlanSnapshotJSON: Data?
    var aidStationStates: [UUID: AidStationRuntimeState]
    var calibrationEvents: [CalibrationEvent]
    var lastUndoableCalibration: UndoableCalibration?

    // 心率警報與漂移基準狀態
    var highHRAlertState: HighHRAlertPersistedState
    var cadenceLockSuspectedCount: Int
    var cardiacDriftBaseline: CardiacDriftBaselineState

    // Flush 游標（-1 = 尚未落盤任何資料點）
    var lastFlushedSequenceIndex: Int

    // 累計統計與每公里報時簿記。Optional：舊版 checkpoint 無此欄位時 decode 為 nil（不需遞增 schemaVersion）
    var sessionStats: RunningSessionStats?
    var kmSplitState: KmSplitState?
    /// GPX 路線投影 Shadow 狀態。Optional：無路線或舊版 checkpoint 為 nil
    var routeShadowState: RouteShadowCheckpointState?
    /// 課表間歇引擎狀態。Optional：未依課表執行或舊版 checkpoint 為 nil
    var workoutState: WorkoutIntervalEngineSnapshot?
    /// 心率漂移提醒冷卻 / 高心率抑制窗（移動時間）。Optional：舊版 checkpoint 或公路車為 nil
    var cardiacDriftAlertState: CardiacDriftAlertPersistedState?
    /// 本場是否以路線校正模式開始（開始時的偏好快照，復原時以此為準，不看復原當下的偏好）。
    /// nil = 舊版 checkpoint（未標註，復原為 Shadow / GPS 主距離）
    var routeCorrectionEnabled: Bool?
    /// 路線校正仲裁器狀態。Optional：未啟用路線校正（含開啟但無路線）或舊版 checkpoint 為 nil
    var routeCorrectionState: RouteArbiterPersistedState?
    /// 寫入當下的主距離（未含手動校正 offset）。僅路線校正仲裁器啟用時寫入；
    /// 用途：仲裁器狀態欄位損毀時，有效距離 / 補結案 / 繼續記錄仍以此延續，不退回 raw 造成倒退
    var mainBaseDistanceMeters: Double?

    init(activityUUID: UUID,
         sportMode: SportMode,
         startedAt: Date,
         state: CheckpointSessionState = .running,
         fuelingPlanSnapshotJSON: Data? = nil) {
        self.schemaVersion             = Self.currentSchemaVersion
        self.activityUUID              = activityUUID
        self.sportModeRaw              = sportMode.rawValue
        self.state                     = state
        self.startedAt                 = startedAt
        self.lastCheckpointAt          = startedAt
        self.movingDurationSec         = 0
        self.pausedAccumulatedSec      = 0
        self.currentPauseStartedAt     = nil
        self.startOffsetMeters         = 0
        self.startLineZeroedAt         = nil
        self.rawDistanceMeters         = 0
        self.calibrationOffsetMeters   = 0
        self.gpsGapTotalSec            = 0
        self.lastValidLocation         = nil
        self.fuelingPlanSnapshotJSON   = fuelingPlanSnapshotJSON
        self.aidStationStates          = [:]
        self.calibrationEvents         = []
        self.lastUndoableCalibration   = nil
        self.highHRAlertState          = HighHRAlertPersistedState()
        self.cadenceLockSuspectedCount = 0
        self.cardiacDriftBaseline      = CardiacDriftBaselineState()
        self.lastFlushedSequenceIndex  = -1
        self.sessionStats              = nil
        self.kmSplitState              = nil
        self.routeShadowState          = nil
        self.workoutState              = nil
        self.cardiacDriftAlertState    = nil
        self.routeCorrectionEnabled    = nil
        self.routeCorrectionState      = nil
        self.mainBaseDistanceMeters    = nil
    }

    // MARK: Codable（routeShadowState / workoutState 損毀時僅捨棄，不影響主場次復原）

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, activityUUID, sportModeRaw, state, startedAt, lastCheckpointAt
        case movingDurationSec, pausedAccumulatedSec, currentPauseStartedAt
        case startOffsetMeters, startLineZeroedAt, rawDistanceMeters, calibrationOffsetMeters
        case gpsGapTotalSec, lastValidLocation
        case fuelingPlanSnapshotJSON, aidStationStates, calibrationEvents, lastUndoableCalibration
        case highHRAlertState, cadenceLockSuspectedCount, cardiacDriftBaseline
        case lastFlushedSequenceIndex
        case sessionStats, kmSplitState, routeShadowState
        case workoutState
        case cardiacDriftAlertState
        case routeCorrectionEnabled, routeCorrectionState, mainBaseDistanceMeters
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion             = try c.decode(Int.self, forKey: .schemaVersion)
        self.activityUUID              = try c.decode(UUID.self, forKey: .activityUUID)
        self.sportModeRaw              = try c.decode(String.self, forKey: .sportModeRaw)
        self.state                     = try c.decode(CheckpointSessionState.self, forKey: .state)
        self.startedAt                 = try c.decode(Date.self, forKey: .startedAt)
        self.lastCheckpointAt          = try c.decode(Date.self, forKey: .lastCheckpointAt)
        self.movingDurationSec         = try c.decode(Double.self, forKey: .movingDurationSec)
        self.pausedAccumulatedSec      = try c.decode(Double.self, forKey: .pausedAccumulatedSec)
        self.currentPauseStartedAt     = try c.decodeIfPresent(Date.self, forKey: .currentPauseStartedAt)
        self.startOffsetMeters         = try c.decode(Double.self, forKey: .startOffsetMeters)
        self.startLineZeroedAt         = try c.decodeIfPresent(Date.self, forKey: .startLineZeroedAt)
        self.rawDistanceMeters         = try c.decode(Double.self, forKey: .rawDistanceMeters)
        self.calibrationOffsetMeters   = try c.decode(Double.self, forKey: .calibrationOffsetMeters)
        self.gpsGapTotalSec            = try c.decode(Double.self, forKey: .gpsGapTotalSec)
        self.lastValidLocation         = try c.decodeIfPresent(CheckpointLocation.self, forKey: .lastValidLocation)
        self.fuelingPlanSnapshotJSON   = try c.decodeIfPresent(Data.self, forKey: .fuelingPlanSnapshotJSON)
        self.aidStationStates          = try c.decode([UUID: AidStationRuntimeState].self, forKey: .aidStationStates)
        self.calibrationEvents         = try c.decode([CalibrationEvent].self, forKey: .calibrationEvents)
        self.lastUndoableCalibration   = try c.decodeIfPresent(UndoableCalibration.self, forKey: .lastUndoableCalibration)
        self.highHRAlertState          = try c.decode(HighHRAlertPersistedState.self, forKey: .highHRAlertState)
        self.cadenceLockSuspectedCount = try c.decode(Int.self, forKey: .cadenceLockSuspectedCount)
        self.cardiacDriftBaseline      = try c.decode(CardiacDriftBaselineState.self, forKey: .cardiacDriftBaseline)
        self.lastFlushedSequenceIndex  = try c.decode(Int.self, forKey: .lastFlushedSequenceIndex)
        self.sessionStats              = try c.decodeIfPresent(RunningSessionStats.self, forKey: .sessionStats)
        self.kmSplitState              = try c.decodeIfPresent(KmSplitState.self, forKey: .kmSplitState)
        // Shadow 狀態僅供背景比對；欄位損毀時以 try? 捨棄，不可拖垮主場次崩潰復原
        self.routeShadowState          = try? c.decodeIfPresent(RouteShadowCheckpointState.self, forKey: .routeShadowState)
        // 課表狀態同理：損毀時只捨棄課表進度（場次照常復原，之後不再執行課表）
        self.workoutState              = try? c.decodeIfPresent(WorkoutIntervalEngineSnapshot.self, forKey: .workoutState)
        // 漂移提醒狀態損毀時捨棄（等同無冷卻紀錄），不影響主場次復原
        self.cardiacDriftAlertState    = try? c.decodeIfPresent(CardiacDriftAlertPersistedState.self,
                                                                forKey: .cardiacDriftAlertState)
        // 路線校正三個欄位各自容錯：仲裁器狀態損毀時只捨棄它，mainBaseDistanceMeters 仍可延續主距離
        // （復原邏輯見 RunningSessionController.setUpRouteCorrection）
        self.routeCorrectionEnabled    = try? c.decodeIfPresent(Bool.self, forKey: .routeCorrectionEnabled)
        self.routeCorrectionState      = try? c.decodeIfPresent(RouteArbiterPersistedState.self,
                                                                forKey: .routeCorrectionState)
        self.mainBaseDistanceMeters    = try? c.decodeIfPresent(Double.self, forKey: .mainBaseDistanceMeters)
    }

    var sportMode: SportMode? { SportMode(rawValue: sportModeRaw) }

    /// 是否需要以路線校正模式復原：開始時偏好已開啟，或留有仲裁器狀態 / 主距離（欄位部分損毀時仍延續模式）
    var isRouteCorrectionSession: Bool {
        routeCorrectionEnabled == true || routeCorrectionState != nil || mainBaseDistanceMeters != nil
    }

    /// 合理的 mainBase（有限、非負、未超過仲裁器持久化上限）；損毀為 nil
    var plausibleMainBaseMeters: Double? {
        mainBaseDistanceMeters.flatMap { RouteDistanceArbiter.isPlausiblePersistedMeters($0) ? $0 : nil }
    }

    /// 可用於還原的仲裁器狀態：可解碼，且 lastMain 合理（否則還原會被消毒歸 0）或沒有合理 mainBase 可替代。
    /// lastMain 不合理但 mainBase 合理時視同狀態損毀（nil），由 mainBase 延續主距離。
    /// 補結案（`distanceSourceKind`）與繼續記錄（controller `setUpRouteCorrection`）共用此判斷
    var restorableRouteCorrectionState: RouteArbiterPersistedState? {
        guard let s = routeCorrectionState else { return nil }
        if RouteDistanceArbiter.isPlausiblePersistedMeters(s.lastMainMeters) || plausibleMainBaseMeters == nil {
            return s
        }
        return nil
    }

    /// 寫入當下的主距離（未含校正 offset）：路線校正時取 mainBaseDistanceMeters，否則（含舊版）為 raw − 起跑 offset。
    /// mainBase 不合理（損毀）時退回 raw 公式
    var mainBaseMeters: Double {
        plausibleMainBaseMeters ?? (rawDistanceMeters - startOffsetMeters)
    }

    var effectiveDistanceMeters: Double {
        let d = mainBaseMeters + calibrationOffsetMeters
        return d.isFinite ? d : 0
    }

    /// 補結案的距離來源標註：
    /// - 舊版 checkpoint（routeCorrectionEnabled == nil 且無路線校正欄位）→ nil（未標註）
    /// - 仲裁器狀態存在 → 依其曾鎖定 / 失鎖分類
    /// - 開啟但無路線（未寫入 mainBase）或關閉 → .gps
    /// - 仲裁器狀態損毀（含 lastMain 不合理，見 `restorableRouteCorrectionState`）但留有 mainBase → nil（不明，不猜測）
    ///
    /// 與 controller 降級標註的差異（同一損毀狀態，兩條路徑結果不同，皆為刻意）：
    /// 補結案時場次已結束、無後續資料，「不明」即如實留空 nil；
    /// 繼續記錄（`RunningSessionController.setUpRouteCorrection`）則需一個仲裁器繼續跑，
    /// 從搜尋重新開始、後段可能改走 GPS，故保守標為 `.mixedFallback`（曾退回 GPS）
    var distanceSourceKind: DistanceSourceKind? {
        if let s = restorableRouteCorrectionState { return RouteDistanceArbiter(restored: s).distanceSourceKind }
        if mainBaseDistanceMeters != nil { return nil }
        return routeCorrectionEnabled == nil ? nil : .gps
    }

    /// 重啟時若於暫停中遭終止，將暫停段結算到 `now`
    func pausedAccumulated(asOf now: Date) -> Double {
        guard let start = currentPauseStartedAt else { return pausedAccumulatedSec }
        return pausedAccumulatedSec + max(0, now.timeIntervalSince(start))
    }

    /// 寫入校正器狀態
    mutating func apply(calibrator: DistanceCalibrator) {
        calibrationOffsetMeters = calibrator.offsetMeters
        calibrationEvents       = calibrator.events
        lastUndoableCalibration = calibrator.pendingUndo
    }

    /// 由 checkpoint 還原校正器
    var restoredCalibrator: DistanceCalibrator {
        DistanceCalibrator(offsetMeters: calibrationOffsetMeters,
                           events: calibrationEvents,
                           pendingUndo: lastUndoableCalibration)
    }
}

// MARK: - Recovery Decision

enum CheckpointRecoveryDecision: Equatable {
    /// 無 checkpoint
    case none
    /// 未逾期（now − lastCheckpointAt < 4 小時）：提示「繼續記錄 / 結束並儲存 / 放棄」
    case resumable(ActiveSessionCheckpoint)
    /// 已逾期：引導「補結案封存 / 刪除清理」
    case stale(ActiveSessionCheckpoint)
    /// 資料存在但無法解碼、schema 版本非法（< 1 或較新），或 sportMode 不是已知模式
    case unreadable
}

// MARK: - Checkpoint Store (UserDefaults)

/// checkpoint 讀寫。整份 checkpoint 先完整 encode 成 Data，再以單一 key 一次寫入，
/// 避免寫到一半的部分狀態；encode 失敗時不覆寫既有資料。
final class SessionCheckpointStore {
    static let storageKey = "activeSessionCheckpoint_v1"
    static let staleInterval: TimeInterval = 4 * 60 * 60

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = SessionCheckpointStore.storageKey) {
        self.defaults = defaults
        self.key      = key
    }

    /// 寫入 checkpoint，並將 `lastCheckpointAt` 更新為 `now`。回傳實際寫入的內容。
    @discardableResult
    func save(_ checkpoint: ActiveSessionCheckpoint, now: Date = Date()) throws -> ActiveSessionCheckpoint {
        var cp = checkpoint
        cp.lastCheckpointAt = now
        let data = try Self.makeEncoder().encode(cp)
        defaults.set(data, forKey: key)
        return cp
    }

    func load() -> ActiveSessionCheckpoint? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? Self.makeDecoder().decode(ActiveSessionCheckpoint.self, from: data)
    }

    var hasStoredData: Bool { defaults.data(forKey: key) != nil }

    /// 僅在 SwiftData `save()` 成功後呼叫
    func clear() {
        defaults.removeObject(forKey: key)
    }

    func recoveryDecision(now: Date = Date()) -> CheckpointRecoveryDecision {
        guard hasStoredData else { return .none }
        guard let cp = load(), Self.isRecoverable(cp) else { return .unreadable }
        return Self.isStale(cp, now: now) ? .stale(cp) : .resumable(cp)
    }

    /// 可復原條件：schemaVersion 介於 1 與目前版本之間（拒絕 0 / 負數 / 較新版本），
    /// 且 sportModeRaw 為已知 `SportMode`（未知模式無法決定距離濾波上限與 UI）。
    static func isRecoverable(_ cp: ActiveSessionCheckpoint) -> Bool {
        guard (1...ActiveSessionCheckpoint.currentSchemaVersion).contains(cp.schemaVersion) else { return false }
        guard cp.sportMode != nil else { return false }
        return true
    }

    static func isStale(_ cp: ActiveSessionCheckpoint, now: Date) -> Bool {
        now.timeIntervalSince(cp.lastCheckpointAt) >= staleInterval
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }
}

// MARK: - Cycling Session Checkpoint

/// 公路車進行中場次的輕量 checkpoint（與跑步分開存放，互不影響）。
/// 只保存可接續的距離 / 移動時間 / 累計統計 / 課表段落；功率累計（3 秒視窗、NP、TSS）不保存，
/// 復原後功率指標從復原時刻重新累計。
struct CyclingSessionCheckpoint: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var activityUUID: UUID
    var startedAt: Date
    var state: CheckpointSessionState
    var movingDurationSec: Double
    var pausedAccumulatedSec: Double
    var distanceMeters: Double
    /// 課表間歇引擎狀態；未依課表執行為 nil。損毀時僅捨棄此欄位
    var workoutState: WorkoutIntervalEngineSnapshot?
    var lastCheckpointAt: Date
    /// 累計極速 / 心率統計與 GPS 中斷總秒數（Optional：缺少時復原後從 0 累計）
    var sessionStats: RunningSessionStats?
    var gpsGapTotalSec: Double?
    /// 輸出甜蜜點提醒冷卻 / 超功率抑制窗（移動時間）。Optional：舊版 checkpoint 為 nil
    var sweetSpotAlertState: SweetSpotAlertPersistedState?

    init(activityUUID: UUID, startedAt: Date, state: CheckpointSessionState = .running) {
        self.schemaVersion        = Self.currentSchemaVersion
        self.activityUUID         = activityUUID
        self.startedAt            = startedAt
        self.state                = state
        self.movingDurationSec    = 0
        self.pausedAccumulatedSec = 0
        self.distanceMeters       = 0
        self.workoutState         = nil
        self.lastCheckpointAt     = startedAt
        self.sessionStats         = nil
        self.gpsGapTotalSec       = nil
        self.sweetSpotAlertState  = nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, activityUUID, startedAt, state
        case movingDurationSec, pausedAccumulatedSec, distanceMeters
        case workoutState, lastCheckpointAt, sessionStats, gpsGapTotalSec
        case sweetSpotAlertState
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion        = try c.decode(Int.self, forKey: .schemaVersion)
        self.activityUUID         = try c.decode(UUID.self, forKey: .activityUUID)
        self.startedAt            = try c.decode(Date.self, forKey: .startedAt)
        self.state                = try c.decode(CheckpointSessionState.self, forKey: .state)
        self.movingDurationSec    = try c.decode(Double.self, forKey: .movingDurationSec)
        self.pausedAccumulatedSec = try c.decode(Double.self, forKey: .pausedAccumulatedSec)
        self.distanceMeters       = try c.decode(Double.self, forKey: .distanceMeters)
        self.lastCheckpointAt     = try c.decode(Date.self, forKey: .lastCheckpointAt)
        // 附屬狀態損毀時只捨棄該欄位，不拖垮主場次復原
        self.workoutState         = try? c.decodeIfPresent(WorkoutIntervalEngineSnapshot.self, forKey: .workoutState)
        self.sessionStats         = try? c.decodeIfPresent(RunningSessionStats.self, forKey: .sessionStats)
        self.gpsGapTotalSec       = try? c.decodeIfPresent(Double.self, forKey: .gpsGapTotalSec)
        self.sweetSpotAlertState  = try? c.decodeIfPresent(SweetSpotAlertPersistedState.self,
                                                           forKey: .sweetSpotAlertState)
    }
}

/// 公路車 checkpoint 讀寫（獨立 UserDefaults key；整份 encode 後單一 key 寫入，encode 失敗不覆寫既有資料）
final class CyclingCheckpointStore {
    static let storageKey = "cyclingSessionCheckpoint_v1"

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = CyclingCheckpointStore.storageKey) {
        self.defaults = defaults
        self.key      = key
    }

    /// 寫入 checkpoint，並將 `lastCheckpointAt` 更新為 `now`。回傳實際寫入的內容。
    @discardableResult
    func save(_ checkpoint: CyclingSessionCheckpoint, now: Date = Date()) throws -> CyclingSessionCheckpoint {
        var cp = checkpoint
        cp.lastCheckpointAt = now
        let data = try Self.makeEncoder().encode(cp)
        defaults.set(data, forKey: key)
        return cp
    }

    /// 無資料、無法解碼或 schema 版本不合法時為 nil（可用 `hasStoredData` 區分「無資料」與「無法讀取」）
    func load() -> CyclingSessionCheckpoint? {
        guard let data = defaults.data(forKey: key),
              let cp = try? Self.makeDecoder().decode(CyclingSessionCheckpoint.self, from: data),
              (1...CyclingSessionCheckpoint.currentSchemaVersion).contains(cp.schemaVersion) else { return nil }
        return cp
    }

    var hasStoredData: Bool { defaults.data(forKey: key) != nil }

    /// 僅在 SwiftData `save()` 成功後或使用者放棄時呼叫
    func clear() {
        defaults.removeObject(forKey: key)
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }
}

// MARK: - Checkpoint Write Schedule

/// 30 秒週期落盤排程（由呼叫端的 1Hz tick 驅動）。
/// 狀態轉換、起跑歸零、校正 / Undo、水站狀態變更等事件應直接寫入，不受此節流限制。
struct CheckpointWriteSchedule {
    static let defaultInterval: TimeInterval = 30

    let interval: TimeInterval
    private(set) var lastWrittenAt: Date?

    init(interval: TimeInterval = CheckpointWriteSchedule.defaultInterval, lastWrittenAt: Date? = nil) {
        self.interval      = interval
        self.lastWrittenAt = lastWrittenAt
    }

    /// 時鐘回撥（now 早於上次寫入）視為到期：否則回撥多久就會停止週期落盤多久
    func isDue(now: Date) -> Bool {
        guard let last = lastWrittenAt else { return true }
        let since = now.timeIntervalSince(last)
        return since < 0 || since >= interval
    }

    mutating func markWritten(at now: Date) {
        lastWrittenAt = now
    }
}
