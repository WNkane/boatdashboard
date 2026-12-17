import Foundation

// MARK: - Effective Distance

enum RunDistance {
    /// 有效距離 = 原始累計距離 − 起跑歸零 offset + 里程牌校正 offset
    static func effective(rawDistanceMeters: Double,
                          startOffsetMeters: Double,
                          calibrationOffsetMeters: Double) -> Double {
        rawDistanceMeters - startOffsetMeters + calibrationOffsetMeters
    }
}

// MARK: - Calibration Event

struct CalibrationEvent: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case apply
        case undo
    }

    var id = UUID()
    var timestamp: Date
    var kind: Kind
    /// 對齊的整數公里（undo 事件為被復原那次的目標）
    var targetKm: Int
    /// 校正前的有效距離（公尺）
    var effectiveDistanceBefore: Double
    /// 本次 offset 變化量（undo 事件為反向值）
    var deltaMeters: Double
    var offsetBefore: Double
    var offsetAfter: Double
    /// 是否突破 ±350m 限幅（經使用者確認）
    var isLimitOverride: Bool
}

// MARK: - Undo Snapshot

struct UndoableCalibration: Codable, Equatable {
    var previousOffsetMeters: Double
    var previousStationStates: [UUID: AidStationRuntimeState]
    var expiresAt: Date
    /// 被復原的那次校正事件，供寫入 undo 紀錄
    var appliedEventID: UUID
    var targetKm: Int
    var appliedDeltaMeters: Double
    var isLimitOverride: Bool
}

// MARK: - Targets & Risk

/// 前後整數公里候選
struct CalibrationTargets: Equatable {
    /// 主按鈕：距離較近的整數公里
    var nearestKm: Int
    var nearestDeltaMeters: Double
    /// 次按鈕：另一側整數公里（有效距離 < 1km 時為 nil，只顯示 1 km）
    var otherKm: Int?
    var otherDeltaMeters: Double?
}

enum CalibrationRisk: Equatable {
    /// |delta| ≤ 350m：單鍵立即套用
    case normal
    /// 350m < |delta| ≤ 1500m：需確認對話框後才能套用
    case needsConfirmation
    /// |delta| > 1500m：主畫面快捷鍵阻擋，僅允許自訂 km + 二次確認
    case blocked
}

enum CalibrationEntry: Equatable {
    /// 儀表板主 / 次按鈕
    case quickButton
    /// [自訂 km] 入口
    case customKm
}

enum CalibrationResult: Equatable {
    case applied(CalibrationEvent)
    /// 需要使用者確認（UI 應以「取消」為安全預設）
    case requiresConfirmation(deltaMeters: Double, risk: CalibrationRisk)
    /// 快捷鍵不可突破極端異常
    case rejected(deltaMeters: Double)
    /// 目標公里數無效（< 1 或 > `DistanceCalibrator.maxTargetKm`）
    case invalidTarget
    /// 目前有效距離非有限值（NaN / ±∞），拒絕套用以免污染 offset 與 checkpoint
    case invalidDistance
}

// MARK: - Distance Calibrator

/// 人工里程牌校正（純邏輯）。持有 calibrationOffset、事件紀錄與 8 秒 Undo 快照；
/// 水站狀態重導由呼叫端在套用 / Undo 後呼叫 `AidStationAlertEngine`。
struct DistanceCalibrator: Codable, Equatable {
    static let normalLimitMeters: Double  = 350
    static let extremeLimitMeters: Double = 1500
    static let undoWindowSec: Double      = 8
    /// 自訂 km 的合理上限（防止輸入錯誤 / 溢位造成 offset 暴增）
    static let maxTargetKm                = 1_000

    private(set) var offsetMeters: Double
    private(set) var events: [CalibrationEvent]
    private(set) var pendingUndo: UndoableCalibration?

    init(offsetMeters: Double = 0,
         events: [CalibrationEvent] = [],
         pendingUndo: UndoableCalibration? = nil) {
        self.offsetMeters = offsetMeters
        self.events       = events
        self.pendingUndo  = pendingUndo
    }

    // MARK: Targets

    /// 前後整數公里：floorKm = max(1, ⌊d⌋)、ceilKm = ⌊d⌋ + 1；d < 1km 時只有 1 km。
    /// 兩者 |delta| 相同時以 ceilKm 為主按鈕。
    /// 有效距離非有限值或超出 `maxTargetKm` 時回傳 nil（UI 應隱藏校正按鈕），避免 `Int(NaN)` crash。
    static func targets(effectiveDistance: Double) -> CalibrationTargets? {
        guard effectiveDistance.isFinite,
              effectiveDistance < Double(maxTargetKm) * 1000 else { return nil }
        let dKm     = effectiveDistance / 1000
        let base    = Int(floor(max(dKm, 0)))
        let floorKm = max(1, base)
        let ceilKm  = base + 1

        if floorKm == ceilKm {
            return CalibrationTargets(nearestKm: ceilKm,
                                      nearestDeltaMeters: delta(targetKm: ceilKm, effectiveDistance: effectiveDistance),
                                      otherKm: nil, otherDeltaMeters: nil)
        }
        let dFloor = delta(targetKm: floorKm, effectiveDistance: effectiveDistance)
        let dCeil  = delta(targetKm: ceilKm, effectiveDistance: effectiveDistance)
        if abs(dFloor) < abs(dCeil) {
            return CalibrationTargets(nearestKm: floorKm, nearestDeltaMeters: dFloor,
                                      otherKm: ceilKm, otherDeltaMeters: dCeil)
        }
        return CalibrationTargets(nearestKm: ceilKm, nearestDeltaMeters: dCeil,
                                  otherKm: floorKm, otherDeltaMeters: dFloor)
    }

    /// 自訂 km 表單的預設公里數：四捨五入到最近整數公里並夾在 1…maxTargetKm。
    /// 非有限距離回傳 1（避免 `Int(NaN)` / 溢位 crash）。
    static func suggestedCustomKm(effectiveDistance: Double) -> Int {
        guard effectiveDistance.isFinite else { return 1 }
        let km = (effectiveDistance / 1000).rounded()
        guard km >= 1 else { return 1 }
        guard km <= Double(maxTargetKm) else { return maxTargetKm }
        return Int(km)
    }

    static func delta(targetKm: Int, effectiveDistance: Double) -> Double {
        Double(targetKm) * 1000 - effectiveDistance
    }

    static func risk(forDelta delta: Double) -> CalibrationRisk {
        let m = abs(delta)
        if m <= normalLimitMeters { return .normal }
        if m <= extremeLimitMeters { return .needsConfirmation }
        return .blocked
    }

    // MARK: Apply

    /// 套用校正。
    /// - normal：直接套用
    /// - needsConfirmation：`confirmed == true` 才套用
    /// - blocked：快捷鍵一律拒絕；自訂 km 需 `confirmed == true`（二次輸入確認由 UI 負責）
    /// 套用成功後建立 8 秒 Undo 快照（覆蓋前一次）。
    mutating func apply(targetKm: Int,
                        effectiveDistance: Double,
                        entry: CalibrationEntry,
                        confirmed: Bool,
                        currentStationStates: [UUID: AidStationRuntimeState],
                        now: Date) -> CalibrationResult {
        guard targetKm >= 1, targetKm <= Self.maxTargetKm else { return .invalidTarget }
        guard effectiveDistance.isFinite, offsetMeters.isFinite else { return .invalidDistance }

        let d    = Self.delta(targetKm: targetKm, effectiveDistance: effectiveDistance)
        guard d.isFinite else { return .invalidDistance }
        let risk = Self.risk(forDelta: d)

        switch (risk, entry) {
        case (.normal, _):
            break
        case (.needsConfirmation, _):
            guard confirmed else { return .requiresConfirmation(deltaMeters: d, risk: risk) }
        case (.blocked, .quickButton):
            return .rejected(deltaMeters: d)
        case (.blocked, .customKm):
            guard confirmed else { return .requiresConfirmation(deltaMeters: d, risk: risk) }
        }

        let before = offsetMeters
        offsetMeters += d
        let event = CalibrationEvent(timestamp: now,
                                     kind: .apply,
                                     targetKm: targetKm,
                                     effectiveDistanceBefore: effectiveDistance,
                                     deltaMeters: d,
                                     offsetBefore: before,
                                     offsetAfter: offsetMeters,
                                     isLimitOverride: risk != .normal)
        events.append(event)
        pendingUndo = UndoableCalibration(previousOffsetMeters: before,
                                          previousStationStates: currentStationStates,
                                          expiresAt: now.addingTimeInterval(Self.undoWindowSec),
                                          appliedEventID: event.id,
                                          targetKm: targetKm,
                                          appliedDeltaMeters: d,
                                          isLimitOverride: event.isLimitOverride)
        return .applied(event)
    }

    // MARK: Undo

    /// Undo 是否仍在 8 秒視窗內。剩餘時間大於視窗本身代表時鐘回撥（或快照來自回撥前的 checkpoint），
    /// 視為失效——否則回撥多久 Undo 就會開放多久
    static func isUndoWindowOpen(_ u: UndoableCalibration, now: Date) -> Bool {
        let remain = u.expiresAt.timeIntervalSince(now)
        return remain > 0 && remain <= undoWindowSec
    }

    func canUndo(now: Date) -> Bool {
        guard let u = pendingUndo else { return false }
        return Self.isUndoWindowOpen(u, now: now)
    }

    /// Undo 剩餘秒數（供浮動條倒數），無可復原時為 0
    func undoRemainingSec(now: Date) -> Double {
        guard let u = pendingUndo, Self.isUndoWindowOpen(u, now: now) else { return 0 }
        return u.expiresAt.timeIntervalSince(now)
    }

    /// 8 秒內復原上一次校正：還原 offset、寫入 undo 事件，並回傳需還原的水站狀態快照。
    /// 逾時或無可復原時回傳 nil（並清除過期快照）。
    mutating func undo(effectiveDistance: Double, now: Date) -> UndoableCalibration? {
        guard let u = pendingUndo else { return nil }
        guard Self.isUndoWindowOpen(u, now: now) else {
            pendingUndo = nil
            return nil
        }
        let before = offsetMeters
        offsetMeters = u.previousOffsetMeters
        // 事件紀錄需可 JSON 編碼（NaN 會使 checkpoint 寫入失敗）；Undo 為安全操作，非有限值時仍允許復原，紀錄的校正前距離記為 0
        let recordedDistance = effectiveDistance.isFinite ? effectiveDistance : 0
        events.append(CalibrationEvent(timestamp: now,
                                       kind: .undo,
                                       targetKm: u.targetKm,
                                       effectiveDistanceBefore: recordedDistance,
                                       deltaMeters: offsetMeters - before,
                                       offsetBefore: before,
                                       offsetAfter: offsetMeters,
                                       isLimitOverride: u.isLimitOverride))
        pendingUndo = nil
        return u
    }

    /// 清除已過期的 Undo 快照（呼叫端可於每秒 tick 呼叫）
    mutating func expireUndoIfNeeded(now: Date) {
        if let u = pendingUndo, !Self.isUndoWindowOpen(u, now: now) { pendingUndo = nil }
    }

    /// 起跑線歸零時一併清空校正 offset（事件紀錄保留）
    mutating func resetOffsetForStartLineZero() {
        offsetMeters = 0
        pendingUndo  = nil
    }
}
