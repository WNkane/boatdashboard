import Foundation

// MARK: - Workout Interval Engine
// 跑步 / 公路車共用的課表間歇狀態機（純邏輯，Foundation only，可單元測試）。
//
// - 輸入：移動時間（秒，暫停期間由呼叫端凍結）與累計距離（公尺）。兩者皆由呼叫端提供，引擎不讀時鐘。
// - 每段依觸發型別切換：`targetDistanceMeters > 0` → 距離觸發；否則 → 時間觸發（`durationSeconds`）。
// - 一次跨越多段時 carry-over：下一段錨點 = 前段錨點 + 門檻（另一軸以線性內插估算越線點），超額帶入下一段。
// - 完整狀態可 Codable snapshot / restore（崩潰復原後接續同一段的剩餘量）。
// - 龍舟執行流程不使用本引擎。

/// 段落觸發型別
enum WorkoutSegmentTrigger: String, Codable, Equatable {
    case time
    case distance
}

/// 段落執行結果（未執行的段落不記錄）
enum WorkoutSegmentResult: String, Codable, Equatable {
    case completed
    case skipped
    case endedEarly

    var label: String {
        switch self {
        case .completed:  return "完成"
        case .skipped:    return "跳過"
        case .endedEarly: return "提前結束"
        }
    }
}

/// 單段執行紀錄
struct WorkoutSegmentRecord: Codable, Equatable {
    /// 0-based 段落索引
    var index: Int
    var trigger: WorkoutSegmentTrigger
    /// 目標秒數（時間觸發）；距離觸發為 nil
    var targetSeconds: Int?
    /// 目標公尺（距離觸發）；時間觸發為 nil
    var targetMeters: Double?
    var targetHeartRate: Int
    var actualSeconds: Double
    var actualMeters: Double
    var result: WorkoutSegmentResult
}

/// 課表執行整體摘要（JSON 寫入 `DragonBoatActivity.workoutSummaryJSON`）
struct WorkoutExecutionSummary: Codable, Equatable {
    var planId: UUID
    var planName: String
    var totalSegments: Int
    var completedSegments: Int
    var isCompleted: Bool
    var isEndedEarly: Bool
    var segments: [WorkoutSegmentRecord]

    func encodedJSON() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data?) -> WorkoutExecutionSummary? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(WorkoutExecutionSummary.self, from: data)
    }
}

/// 課表快照（開始執行時凍結；之後編輯 / 刪除課表不影響進行中的場次）
struct WorkoutPlanSnapshot: Codable, Equatable {
    var planId: UUID
    var planName: String
    var sportModeRaw: String?
    var intervals: [WorkoutInterval]

    init(planId: UUID, planName: String, sportModeRaw: String?, intervals: [WorkoutInterval]) {
        self.planId       = planId
        self.planName     = planName
        self.sportModeRaw = sportModeRaw
        self.intervals    = intervals
    }

    init(plan: WorkoutPlan) {
        self.init(planId: plan.id, planName: plan.name,
                  sportModeRaw: plan.sportModeRaw, intervals: plan.intervals)
    }
}

/// 引擎完整狀態（寫入 checkpoint）
struct WorkoutIntervalEngineSnapshot: Codable, Equatable {
    var plan: WorkoutPlanSnapshot
    /// 目前段落（0-based）；完成時等於段數
    var currentIndex: Int
    /// 目前段起點的移動時間錨點（秒）
    var segmentStartMovingSec: Double
    /// 目前段起點的累計距離錨點（公尺）
    var segmentStartDistanceMeters: Double
    /// 最近一次輸入（單調不倒退），供越線內插與 restore 後接續
    var lastMovingSec: Double
    var lastDistanceMeters: Double
    var records: [WorkoutSegmentRecord]
    var isCompleted: Bool
    var isEndedEarly: Bool
}

/// 引擎事件（供 controller 轉成播報）
enum WorkoutEngineEvent: Equatable {
    /// 進入第 index 段（0-based）
    case segmentStarted(index: Int)
    case workoutCompleted
    case workoutEndedEarly
}

/// 對外進度值（UI / 播報用）
struct WorkoutProgress: Equatable {
    var planName: String
    /// 目前段（0-based）；已完成時為最後一段索引
    var currentIndex: Int
    var totalSegments: Int
    var completedSegments: Int
    /// 目前段；課表已完成或提前結束時為 nil
    var currentInterval: WorkoutInterval?
    var nextInterval: WorkoutInterval?
    /// 時間觸發段的剩餘秒數；距離觸發段為 nil
    var remainingSeconds: Double?
    /// 距離觸發段的剩餘公尺；時間觸發段為 nil
    var remainingMeters: Double?
    var isCompleted: Bool
    var isEndedEarly: Bool

    /// 1-based 顯示用段號
    var displayIndex: Int { currentIndex + 1 }
    /// 課表已結束（完成或提前結束）
    var isFinished: Bool { isCompleted || isEndedEarly }
}

/// 課表段落播報文案（跑步 / 公路車共用，純函式）
enum WorkoutAnnouncementText {
    /// 「第2段，共5段，目標心率160，3分鐘」/「第2段，共5段，目標心率160，800公尺」
    static func segment(index: Int, total: Int, interval: WorkoutInterval) -> String {
        "第\(index)段，共\(total)段，目標心率\(interval.targetHeartRate)，\(target(of: interval))"
    }

    static let completed  = "課表完成，做得好"
    static let endedEarly = "課表提前結束"

    /// 段落目標：距離段「800公尺」/「2公里」；時間段「3分鐘」/「1分30秒」/「45秒」
    static func target(of interval: WorkoutInterval) -> String {
        if interval.isDistanceBased, let m = interval.targetDistanceMeters {
            return spokenDistance(m)
        }
        return spokenDuration(interval.durationSeconds)
    }

    /// 播報上限（公尺）：超過時 clamp，避免 `Int(Double)` 溢位崩潰
    static let maxSpokenMeters = 1_000_000_000

    /// 0 < meters < 0.5 至少播「1公尺」（不播「0公尺」）；極大值 clamp 至 `maxSpokenMeters`
    static func spokenDistance(_ meters: Double) -> String {
        guard meters.isFinite, meters > 0 else { return "0公尺" }
        let clamped = min(meters.rounded(), Double(maxSpokenMeters))
        let m = max(1, Int(clamped))
        if m >= 1000 && m % 1000 == 0 { return "\(m / 1000)公里" }
        return "\(m)公尺"
    }

    static func spokenDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let m = s / 60, sec = s % 60
        if m > 0 && sec > 0 { return "\(m)分\(sec)秒" }
        if m > 0            { return "\(m)分鐘" }
        return "\(sec)秒"
    }
}

/// 間歇狀態機
struct WorkoutIntervalEngine: Equatable {

    private(set) var state: WorkoutIntervalEngineSnapshot

    /// 以課表建立引擎；段落為空時回傳 nil（呼叫端視為無課表）。
    /// 起始錨點為傳入的目前移動時間與距離。
    init?(plan: WorkoutPlanSnapshot, movingSec: Double, totalDistanceMeters: Double) {
        guard !plan.intervals.isEmpty else { return nil }
        let t = Self.finiteNonNegative(movingSec) ?? 0
        let d = Self.finiteNonNegative(totalDistanceMeters) ?? 0
        state = WorkoutIntervalEngineSnapshot(plan: plan,
                                              currentIndex: 0,
                                              segmentStartMovingSec: t,
                                              segmentStartDistanceMeters: d,
                                              lastMovingSec: t,
                                              lastDistanceMeters: d,
                                              records: [],
                                              isCompleted: false,
                                              isEndedEarly: false)
    }

    init?(plan: WorkoutPlan, movingSec: Double, totalDistanceMeters: Double) {
        self.init(plan: WorkoutPlanSnapshot(plan: plan), movingSec: movingSec,
                  totalDistanceMeters: totalDistanceMeters)
    }

    /// 由 snapshot 還原；內容不合法時回傳 nil（呼叫端捨棄課表狀態）：
    /// 無段落、索引越界、錨點 / 最近輸入非有限或為負、最近輸入早於目前段錨點。
    init?(snapshot: WorkoutIntervalEngineSnapshot) {
        let count = snapshot.plan.intervals.count
        guard count > 0,
              (0...count).contains(snapshot.currentIndex),
              Self.finiteNonNegative(snapshot.segmentStartMovingSec) != nil,
              Self.finiteNonNegative(snapshot.segmentStartDistanceMeters) != nil,
              Self.finiteNonNegative(snapshot.lastMovingSec) != nil,
              Self.finiteNonNegative(snapshot.lastDistanceMeters) != nil,
              snapshot.lastMovingSec >= snapshot.segmentStartMovingSec,
              snapshot.lastDistanceMeters >= snapshot.segmentStartDistanceMeters else { return nil }
        var s = snapshot
        // 索引已到底但未標記完成（不應發生）：視為完成，避免越界
        if s.currentIndex == count && !s.isEndedEarly { s.isCompleted = true }
        state = s
    }

    // MARK: Accessors

    var snapshot: WorkoutIntervalEngineSnapshot { state }
    var planId: UUID { state.plan.planId }
    var planName: String { state.plan.planName }
    var intervals: [WorkoutInterval] { state.plan.intervals }
    var currentIndex: Int { state.currentIndex }
    var isCompleted: Bool { state.isCompleted }
    var isEndedEarly: Bool { state.isEndedEarly }
    var isFinished: Bool { state.isCompleted || state.isEndedEarly }
    var records: [WorkoutSegmentRecord] { state.records }

    var currentInterval: WorkoutInterval? {
        guard !isFinished, intervals.indices.contains(state.currentIndex) else { return nil }
        return intervals[state.currentIndex]
    }

    // MARK: Lifecycle

    /// 開始執行：回傳第 1 段開始事件（若首段為 0 秒且無距離，接著立即推進）
    mutating func begin() -> [WorkoutEngineEvent] {
        guard !isFinished, state.currentIndex == 0, state.records.isEmpty else { return [] }
        var events: [WorkoutEngineEvent] = [.segmentStarted(index: 0)]
        events += advance(movingSec: state.lastMovingSec, totalDistanceMeters: state.lastDistanceMeters)
        return events
    }

    /// 依目前移動時間與距離推進。輸入非有限 / 負值 / 倒退時視為未前進。
    /// 一次跨越多段時逐段完成並 carry-over；迴圈以段數為上限。
    mutating func advance(movingSec: Double, totalDistanceMeters: Double) -> [WorkoutEngineEvent] {
        guard !isFinished else { return [] }
        let prevT = state.lastMovingSec
        let prevD = state.lastDistanceMeters
        let t = sanitizedTime(movingSec)
        let d = sanitizedDistance(totalDistanceMeters)
        state.lastMovingSec      = t
        state.lastDistanceMeters = d

        var events: [WorkoutEngineEvent] = []
        var steps = 0
        let maxSteps = intervals.count + 1
        while !isFinished, steps < maxSteps, intervals.indices.contains(state.currentIndex) {
            steps += 1
            let interval = intervals[state.currentIndex]
            let crossT: Double
            let crossD: Double
            if interval.isDistanceBased, let target = interval.targetDistanceMeters {
                let threshold = state.segmentStartDistanceMeters + target
                guard d >= threshold else { break }
                crossD = threshold
                crossT = Self.interpolate(from: prevT, to: t, at: crossD, between: prevD, and: d,
                                          floor: state.segmentStartMovingSec)
            } else {
                let duration = Double(max(0, interval.durationSeconds))
                let threshold = state.segmentStartMovingSec + duration
                guard t >= threshold else { break }
                crossT = threshold
                crossD = Self.interpolate(from: prevD, to: d, at: crossT, between: prevT, and: t,
                                          floor: state.segmentStartDistanceMeters)
            }
            events += finishCurrentSegment(result: .completed, atMovingSec: crossT, distance: crossD)
        }
        return events
    }

    /// 跳過目前段：記為 skipped 後進入下一段；跳最後一段 = 課表完成
    mutating func skip(movingSec: Double, totalDistanceMeters: Double) -> [WorkoutEngineEvent] {
        guard !isFinished, intervals.indices.contains(state.currentIndex) else { return [] }
        let t = sanitizedTime(movingSec)
        let d = sanitizedDistance(totalDistanceMeters)
        state.lastMovingSec      = t
        state.lastDistanceMeters = d
        var events = finishCurrentSegment(result: .skipped, atMovingSec: t, distance: d)
        // 跳到的新段若為 0 秒且無距離，立即推進
        events += advance(movingSec: t, totalDistanceMeters: d)
        return events
    }

    /// 提前結束課表：目前段記為 endedEarly，剩餘段不記錄；場次本身繼續
    mutating func endEarly(movingSec: Double, totalDistanceMeters: Double) -> [WorkoutEngineEvent] {
        guard !isFinished, intervals.indices.contains(state.currentIndex) else { return [] }
        let t = sanitizedTime(movingSec)
        let d = sanitizedDistance(totalDistanceMeters)
        state.lastMovingSec      = t
        state.lastDistanceMeters = d
        state.records.append(record(for: state.currentIndex, result: .endedEarly,
                                    actualSeconds: t - state.segmentStartMovingSec,
                                    actualMeters: d - state.segmentStartDistanceMeters))
        state.isEndedEarly = true
        return [.workoutEndedEarly]
    }

    // MARK: Progress / Summary

    /// 目前進度（不改變狀態）。輸入倒退 / 非有限時以最近一次輸入計算。
    func progress(movingSec: Double, totalDistanceMeters: Double) -> WorkoutProgress {
        let count = intervals.count
        let idx = min(state.currentIndex, max(0, count - 1))
        let current = currentInterval
        var remainSec: Double?
        var remainMeters: Double?
        if let current {
            let t = sanitizedTime(movingSec)
            let d = sanitizedDistance(totalDistanceMeters)
            if current.isDistanceBased, let target = current.targetDistanceMeters {
                remainMeters = max(0, target - (d - state.segmentStartDistanceMeters))
            } else {
                remainSec = max(0, Double(max(0, current.durationSeconds)) - (t - state.segmentStartMovingSec))
            }
        }
        let next: WorkoutInterval? = isFinished || !intervals.indices.contains(idx + 1) ? nil : intervals[idx + 1]
        return WorkoutProgress(planName: planName,
                               currentIndex: idx,
                               totalSegments: count,
                               completedSegments: completedCount,
                               currentInterval: current,
                               nextInterval: next,
                               remainingSeconds: remainSec,
                               remainingMeters: remainMeters,
                               isCompleted: isCompleted,
                               isEndedEarly: isEndedEarly)
    }

    /// 目前已記錄的摘要
    var summary: WorkoutExecutionSummary {
        WorkoutExecutionSummary(planId: planId,
                                planName: planName,
                                totalSegments: intervals.count,
                                completedSegments: completedCount,
                                isCompleted: isCompleted,
                                isEndedEarly: isEndedEarly,
                                segments: state.records)
    }

    /// 場次結束時的摘要（不改變引擎狀態）：
    /// 1. 先以結束時的移動時間 / 距離推進一次（最後一次 tick 後 sub-second 內剛好越線的段落記為 completed）；
    /// 2. 推進後課表仍未結束 → 目前段以實際量記為 endedEarly；
    ///    但若目前段實際 0 秒且 0 公尺（剛進入就結束），不寫入空段落，只標記課表提前結束。
    func finalSummary(movingSec: Double, totalDistanceMeters: Double) -> WorkoutExecutionSummary {
        var copy = self
        guard !copy.isFinished else { return copy.summary }
        _ = copy.advance(movingSec: movingSec, totalDistanceMeters: totalDistanceMeters)
        guard !copy.isFinished else { return copy.summary }
        let s = copy.state
        let elapsedSec    = s.lastMovingSec - s.segmentStartMovingSec
        let elapsedMeters = s.lastDistanceMeters - s.segmentStartDistanceMeters
        if elapsedSec > 0 || elapsedMeters > 0 {
            _ = copy.endEarly(movingSec: s.lastMovingSec, totalDistanceMeters: s.lastDistanceMeters)
        } else {
            copy.state.isEndedEarly = true
        }
        return copy.summary
    }

    // MARK: Private

    private var completedCount: Int {
        state.records.filter { $0.result == .completed }.count
    }

    /// 記錄目前段並前進到下一段（錨點 = 越線點，超額帶入下一段）
    private mutating func finishCurrentSegment(result: WorkoutSegmentResult,
                                               atMovingSec t: Double,
                                               distance d: Double) -> [WorkoutEngineEvent] {
        state.records.append(record(for: state.currentIndex, result: result,
                                    actualSeconds: t - state.segmentStartMovingSec,
                                    actualMeters: d - state.segmentStartDistanceMeters))
        state.currentIndex += 1
        if state.currentIndex >= intervals.count {
            state.isCompleted = true
            return [.workoutCompleted]
        }
        state.segmentStartMovingSec      = t
        state.segmentStartDistanceMeters = d
        return [.segmentStarted(index: state.currentIndex)]
    }

    private func record(for index: Int, result: WorkoutSegmentResult,
                        actualSeconds: Double, actualMeters: Double) -> WorkoutSegmentRecord {
        let interval = intervals[index]
        let distanceBased = interval.isDistanceBased
        return WorkoutSegmentRecord(index: index,
                                    trigger: distanceBased ? .distance : .time,
                                    targetSeconds: distanceBased ? nil : max(0, interval.durationSeconds),
                                    targetMeters: distanceBased ? interval.targetDistanceMeters : nil,
                                    targetHeartRate: interval.targetHeartRate,
                                    actualSeconds: Self.finiteNonNegative(actualSeconds) ?? 0,
                                    actualMeters: Self.finiteNonNegative(actualMeters) ?? 0,
                                    result: result)
    }

    /// 移動時間：非有限 / 負值 / 倒退 → 沿用最近一次輸入
    private func sanitizedTime(_ v: Double) -> Double {
        guard let x = Self.finiteNonNegative(v) else { return state.lastMovingSec }
        return max(x, state.lastMovingSec)
    }

    /// 距離：非有限 / 負值 / 倒退 → 沿用最近一次輸入
    private func sanitizedDistance(_ v: Double) -> Double {
        guard let x = Self.finiteNonNegative(v) else { return state.lastDistanceMeters }
        return max(x, state.lastDistanceMeters)
    }

    private static func finiteNonNegative(_ v: Double) -> Double? {
        guard v.isFinite, v >= 0 else { return nil }
        return v
    }

    /// 由主軸越線值 `at`（落在 [a0, a1]）線性內插另一軸的值；結果不早於 `floor`（目前段錨點）
    private static func interpolate(from v0: Double, to v1: Double, at x: Double,
                                    between a0: Double, and a1: Double, floor: Double) -> Double {
        let span = a1 - a0
        let value: Double
        if span > 0, span.isFinite {
            let f = min(1, max(0, (x - a0) / span))
            value = v0 + (v1 - v0) * f
        } else {
            value = v1
        }
        return max(floor, value)
    }
}
