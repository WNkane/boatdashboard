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
    }

    // MARK: Codable（routeShadowState 損毀時僅捨棄，不影響主場次復原）

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, activityUUID, sportModeRaw, state, startedAt, lastCheckpointAt
        case movingDurationSec, pausedAccumulatedSec, currentPauseStartedAt
        case startOffsetMeters, startLineZeroedAt, rawDistanceMeters, calibrationOffsetMeters
        case gpsGapTotalSec, lastValidLocation
        case fuelingPlanSnapshotJSON, aidStationStates, calibrationEvents, lastUndoableCalibration
        case highHRAlertState, cadenceLockSuspectedCount, cardiacDriftBaseline
        case lastFlushedSequenceIndex
        case sessionStats, kmSplitState, routeShadowState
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
    }

    var sportMode: SportMode? { SportMode(rawValue: sportModeRaw) }

    var effectiveDistanceMeters: Double {
        RunDistance.effective(rawDistanceMeters: rawDistanceMeters,
                              startOffsetMeters: startOffsetMeters,
                              calibrationOffsetMeters: calibrationOffsetMeters)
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
