import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

// MARK: - Snapshot（純值型別，負責原始數據映射與消毒）

/// 跑步 Live Activity 的消毒後狀態快照（純值型別，可在不依賴 ActivityKit 的環境單元測試）。
struct RunningLiveActivitySnapshot: Equatable {
    /// 合理配速範圍：1:00/km（60 秒）～ 60:00/km（3600 秒）；範圍外視為無有效配速
    static let validPaceRangeSecPerKm: ClosedRange<Double> = 60...3600
    /// 合理心率上限（bpm）；<= 0 或超過上限視為無有效心率（0）
    static let maxValidHeartRate: Int = 250

    var paceSecPerKm: Double?
    var distanceMeters: Double
    var heartRate: Int
    var nextStationRemainMeters: Double?
    var nextStationName: String?
    var isPaused: Bool
    var movingDurationSec: Int

    /// 從原始場次指標映射並消毒所有欄位：
    /// - distanceMeters：NaN / inf → 0，負值夾為 0
    /// - paceSecPerKm：nil / NaN / inf / 超出 `validPaceRangeSecPerKm` → nil
    /// - heartRate：nil / <= 0 / > `maxValidHeartRate` → 0
    /// - nextStationRemainMeters：nil / NaN / inf → nil，負值夾為 0
    /// - nextStationName：僅在剩餘距離有效時保留，去除前後空白；空白或無下一水站時為 nil
    /// - movingDurationSec：NaN / inf / <= 0 → 0，過大有限值安全截頂後取整數秒
    /// - isPaused：直通
    static func make(
        paceSecPerKm: Double?,
        distanceMeters: Double,
        heartRate: Int?,
        nextStationRemainMeters: Double?,
        nextStationName: String?,
        isPaused: Bool,
        movingDurationSec: Double
    ) -> RunningLiveActivitySnapshot {
        let safeDistance: Double = distanceMeters.isFinite ? max(0, distanceMeters) : 0

        let safePace: Double?
        if let pace = paceSecPerKm, pace.isFinite, validPaceRangeSecPerKm.contains(pace) {
            safePace = pace
        } else {
            safePace = nil
        }

        let safeHeartRate: Int
        if let hr = heartRate, hr > 0, hr <= maxValidHeartRate {
            safeHeartRate = hr
        } else {
            safeHeartRate = 0
        }

        let safeRemain: Double?
        if let remain = nextStationRemainMeters, remain.isFinite {
            safeRemain = max(0, remain)
        } else {
            safeRemain = nil
        }

        let safeStationName: String?
        if safeRemain != nil, let rawName = nextStationName {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            safeStationName = trimmed.isEmpty ? nil : trimmed
        } else {
            safeStationName = nil
        }

        let safeMovingSec: Int
        if movingDurationSec.isFinite, movingDurationSec > 0 {
            safeMovingSec = Int(min(movingDurationSec, Double(Int32.max)))
        } else {
            safeMovingSec = 0
        }

        return RunningLiveActivitySnapshot(
            paceSecPerKm: safePace,
            distanceMeters: safeDistance,
            heartRate: safeHeartRate,
            nextStationRemainMeters: safeRemain,
            nextStationName: safeStationName,
            isPaused: isPaused,
            movingDurationSec: safeMovingSec
        )
    }

    /// 清理補給計畫名稱：去除前後空白，空字串視為 nil
    static func sanitizedPlanName(_ name: String?) -> String? {
        guard let raw = name else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    #if canImport(ActivityKit)
    var contentState: RunningActivityAttributes.ContentState {
        RunningActivityAttributes.ContentState(
            paceSecPerKm: paceSecPerKm,
            distanceMeters: distanceMeters,
            heartRate: heartRate,
            nextStationRemainMeters: nextStationRemainMeters,
            nextStationName: nextStationName,
            isPaused: isPaused,
            movingDurationSec: movingDurationSec
        )
    }
    #endif
}

// MARK: - Throttle（純邏輯節流器）

/// 跑步 Live Activity 更新節流器：降低 ActivityKit 更新頻率以節省背景電量並避免系統限流。
///
/// 規則：
/// 1. `force == true`（開始 / 暫停 / 繼續 / 結束前最終狀態 / 復原）立即允許，不受時間間隔或時鐘回撥限制。
/// 2. 尚未記錄任何已送快照時立即允許。
/// 3. 時鐘回撥（`now < lastUpdateAt`）或距上次送出未滿 5 秒，一律不允許（等下一個 tick）。
/// 4. 距上次送出 >= 5 秒時，僅在與上次已送快照存在「實質變化」時允許。
struct RunningLiveActivityThrottle: Equatable {
    static let minIntervalSec: TimeInterval = 5
    static let heartRateDeltaThreshold: Int = 2
    static let distanceDeltaThresholdMeters: Double = 10
    static let paceDeltaThresholdSecPerKm: Double = 3
    static let nextStationRemainDeltaThresholdMeters: Double = 10
    static let movingDurationDeltaThresholdSec: Int = 15

    private(set) var lastUpdateAt: Date?
    private(set) var lastSnapshot: RunningLiveActivitySnapshot?

    func shouldUpdate(now: Date, snapshot: RunningLiveActivitySnapshot, force: Bool = false) -> Bool {
        if force { return true }
        guard let lastTime = lastUpdateAt, let previous = lastSnapshot else { return true }
        let elapsed = now.timeIntervalSince(lastTime)
        // 時鐘回撥（now < last）或未達最小間隔皆不送出
        guard elapsed >= Self.minIntervalSec else { return false }
        return Self.hasMeaningfulChange(from: previous, to: snapshot)
    }

    /// 判斷兩筆快照間是否達到推送 Live Activity 的實質變化門檻
    static func hasMeaningfulChange(
        from previous: RunningLiveActivitySnapshot,
        to current: RunningLiveActivitySnapshot
    ) -> Bool {
        if previous.isPaused != current.isPaused { return true }

        // 心率：0 <-> 有值，或變化 >= 2 bpm
        if (previous.heartRate == 0) != (current.heartRate == 0) { return true }
        if abs(current.heartRate - previous.heartRate) >= heartRateDeltaThreshold { return true }

        // 距離：變化 >= 10 m
        if abs(current.distanceMeters - previous.distanceMeters) >= distanceDeltaThresholdMeters { return true }

        // 配速：nil <-> 有值，或變化 >= 3 sec/km
        switch (previous.paceSecPerKm, current.paceSecPerKm) {
        case (nil, nil):
            break
        case (nil, .some), (.some, nil):
            return true
        case let (.some(prevPace), .some(currPace)):
            if abs(currPace - prevPace) >= paceDeltaThresholdSecPerKm { return true }
        }

        // 下一水站：站名改變、nil <-> 有值，或剩餘距離變化 >= 10 m
        if previous.nextStationName != current.nextStationName { return true }
        switch (previous.nextStationRemainMeters, current.nextStationRemainMeters) {
        case (nil, nil):
            break
        case (nil, .some), (.some, nil):
            return true
        case let (.some(prevRemain), .some(currRemain)):
            if abs(currRemain - prevRemain) >= nextStationRemainDeltaThresholdMeters { return true }
        }

        // 移動時間：變化 >= 15 秒（確保即使靜止或微幅變動，鎖屏計時仍會定期推進）
        if abs(current.movingDurationSec - previous.movingDurationSec) >= movingDurationDeltaThresholdSec {
            return true
        }

        return false
    }

    mutating func record(now: Date, snapshot: RunningLiveActivitySnapshot) {
        lastUpdateAt = now
        lastSnapshot = snapshot
    }

    mutating func reset() {
        lastUpdateAt = nil
        lastSnapshot = nil
    }
}

// MARK: - Reconciler（孤兒清理與接續決策純函式）

/// 決定既有跑步 Live Activity 哪些該接續（adopt）、哪些該結束（孤兒 / 重複）。
enum RunningLiveActivityReconciler {
    struct Plan: Equatable {
        /// 應保留並接續的 activity ID；nil 表示無符合者（應新建或無進行中場次）
        let adoptActivityID: String?
        /// 應立即結束的孤兒或重複 activity ID 清單（保留原始順序）
        let endActivityIDs: [String]
    }

    /// - Parameters:
    ///   - existing: 系統目前列出的跑步 Live Activity（activityID 與 attributes.sessionID）
    ///   - currentSessionID: 目前進行中跑步場次的 `activityUUID.uuidString`；nil（或空字串）表示無進行中場次
    static func plan(
        existing: [(activityID: String, sessionID: String)],
        currentSessionID: String?
    ) -> Plan {
        guard let currentSessionID, !currentSessionID.isEmpty else {
            return Plan(adoptActivityID: nil, endActivityIDs: existing.map(\.activityID))
        }

        var adoptID: String?
        var endIDs: [String] = []
        for entry in existing {
            if entry.sessionID == currentSessionID, adoptID == nil {
                adoptID = entry.activityID
            } else {
                endIDs.append(entry.activityID)
            }
        }
        return Plan(adoptActivityID: adoptID, endActivityIDs: endIDs)
    }
}

// MARK: - Manager（主執行緒限定，負責 ActivityKit 生命週期與互斥）

/// 跑步 Live Activity 管理器。
///
/// 執行緒策略：比照 `LocationManager` 採「主執行緒限定」約定，所有公開方法僅於主執行緒呼叫。
/// ActivityKit 的 async `update` / `end` 透過單一序列 Task 鏈依序執行，避免 `end` 與先前 `update` 競態。
final class RunningLiveActivityManager {
    /// 跑步進行中 staleDate 展延秒數（10 分鐘）：每次更新同步展延；
    /// 若 App 異常中斷且超過 10 分鐘未更新，系統可將畫面標示為過期，避免凍結配速被誤認即時值。
    static let activeStaleIntervalSec: TimeInterval = 600

    /// 決定本筆更新的 staleDate：
    /// - 跑步中：`now + 10 分鐘`，隨每次節流更新展延。
    /// - 暫停中：`nil`——暫停期間數值本應凍結顯示「已暫停」，不設 staleDate 以免在補給站休息超過 10 分鐘時
    ///   被系統標為過期；恢復跑步時會以 `force: true` 立即恢復 10 分鐘 staleDate。
    static func staleDate(for snapshot: RunningLiveActivitySnapshot, now: Date) -> Date? {
        snapshot.isPaused ? nil : now.addingTimeInterval(activeStaleIntervalSec)
    }

    private struct SessionContext {
        let sessionID: String
        let planName: String?
        let startTime: Date
    }

    private var activeSession: SessionContext?
    /// 使用者手動滑掉（dismiss）本場次 Live Activity 後記錄其 sessionID，本場次不再重建，尊重使用者選擇
    private var userDismissedSessionID: String?
    /// 本管理器自己呼叫 end(.immediate) 結束的 activity ID：其狀態會轉為 .dismissed，
    /// 不可誤判為使用者手動滑掉而封鎖本場次重建
    private var selfEndedActivityIDs: Set<String> = []
    private var throttle = RunningLiveActivityThrottle()
    private var lastRequestAttemptAt: Date?
    /// 序列化的 async 作業鏈，確保先前的 update 不會與後來的 end（或最終狀態更新）交錯競態
    private var pendingTask: Task<Void, Never>?

    #if canImport(ActivityKit)
    private var activity: Activity<RunningActivityAttributes>?
    #endif

    /// 啟動或接續指定場次的跑步 Live Activity。
    /// - 互斥：先清理任何殘留的龍舟 Live Activity。
    /// - 清理 / 接續：依 `RunningLiveActivityReconciler` 結束孤兒與重複項目；若有同 `sessionID` 者則接續並強制更新，否則新建。
    /// - 失敗或 `areActivitiesEnabled == false` 時靜默略過，保留場次資訊供後續 tick 在條件恢復時重建。
    func startOrAdopt(
        sessionID: String,
        planName: String?,
        startTime: Date,
        snapshot: RunningLiveActivitySnapshot,
        now: Date = Date()
    ) {
        let cleanPlanName = RunningLiveActivitySnapshot.sanitizedPlanName(planName)
        if userDismissedSessionID != sessionID { userDismissedSessionID = nil }
        activeSession = SessionContext(sessionID: sessionID, planName: cleanPlanName, startTime: startTime)

        #if canImport(ActivityKit)
        // 互斥保險：開始跑步前清除任何殘留的龍舟 Live Activity
        let dragonBoatOrphans = Activity<DragonBoatActivityAttributes>.activities
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            // 結束既有 activity 不需要授權：即時動態被關閉時一併清掉龍舟與跑步殘留
            let runningOrphans = Activity<RunningActivityAttributes>.activities
            selfEndedActivityIDs.formUnion(runningOrphans.map(\.id))
            activity = nil
            throttle.reset()
            if !dragonBoatOrphans.isEmpty || !runningOrphans.isEmpty {
                enqueue {
                    for orphan in dragonBoatOrphans {
                        await orphan.end(.init(state: orphan.content.state, staleDate: nil), dismissalPolicy: .immediate)
                    }
                    for orphan in runningOrphans {
                        await orphan.end(.init(state: orphan.content.state, staleDate: nil), dismissalPolicy: .immediate)
                    }
                }
            }
            return
        }

        lastRequestAttemptAt = now
        let existingActivities = Activity<RunningActivityAttributes>.activities
        // 修剪已被系統回收的自結束 ID（保留仍殘留在清單中的，避免誤判 dismissed；ID 為唯一 UUID 不跨場次碰撞）
        selfEndedActivityIDs.formIntersection(existingActivities.map(\.id))
        // 只有 active/stale 可接續；ended/dismissed 不可 adopt（否則重建會反覆接續已結束者、永遠建不出新的）
        // 已排入自結束佇列者即使狀態仍 active/stale 也不可 adopt（async end 完成後會變 dismissed）
        let adoptable = existingActivities.filter {
            ($0.activityState == .active || $0.activityState == .stale)
                && !selfEndedActivityIDs.contains($0.id)
        }
        let adoptableIDs = Set(adoptable.map(\.id))
        let nonAdoptable = existingActivities.filter { !adoptableIDs.contains($0.id) }
        // 同場次曾被使用者滑掉：本場次不再重建
        let hasAdoptableSameSession = adoptable.contains { $0.attributes.sessionID == sessionID }
        if !hasAdoptableSameSession,
           nonAdoptable.contains(where: {
               $0.activityState == .dismissed
                   && $0.attributes.sessionID == sessionID
                   && !selfEndedActivityIDs.contains($0.id)
           }) {
            userDismissedSessionID = sessionID
        }
        // 已被使用者滑掉時不 adopt 任何殘留：全部列入結束清單，避免孤懸
        let plan = RunningLiveActivityReconciler.plan(
            existing: adoptable.map { ($0.id, $0.attributes.sessionID) },
            currentSessionID: userDismissedSessionID == sessionID ? nil : sessionID
        )
        let byID = Dictionary(adoptable.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let runningOrphans = plan.endActivityIDs.compactMap { byID[$0] } + nonAdoptable
        selfEndedActivityIDs.formUnion(runningOrphans.map(\.id))
        let adopted = plan.adoptActivityID.flatMap { byID[$0] }
        let content = ActivityContent(
            state: snapshot.contentState,
            staleDate: Self.staleDate(for: snapshot, now: now)
        )

        if !dragonBoatOrphans.isEmpty || !runningOrphans.isEmpty {
            enqueue {
                for orphan in dragonBoatOrphans {
                    await orphan.end(.init(state: orphan.content.state, staleDate: nil), dismissalPolicy: .immediate)
                }
                for orphan in runningOrphans {
                    await orphan.end(.init(state: orphan.content.state, staleDate: nil), dismissalPolicy: .immediate)
                }
            }
        }

        if userDismissedSessionID == sessionID {
            activity = nil
            return
        }

        if let adopted {
            activity = adopted
            throttle.record(now: now, snapshot: snapshot)
            enqueue {
                await adopted.update(content)
            }
            return
        }

        let attrs = RunningActivityAttributes(
            sessionID: sessionID,
            planName: cleanPlanName,
            startTime: startTime
        )
        do {
            activity = try Activity.request(attributes: attrs, content: content)
            throttle.record(now: now, snapshot: snapshot)
        } catch {
            // 模擬器 / 系統限流 / 背景不允許建立時略過，後續 tick 可再嘗試重建；
            // 失敗原因寫入 log（Xcode console 搜尋 [LiveActivity]），避免無聲失敗難排查
            NSLog("[LiveActivity] running Activity.request failed: %@", String(describing: error))
            activity = nil
            throttle.reset()
        }
        #endif
    }

    /// 依節流規則更新跑步 Live Activity。
    /// 若目前未持有有效 activity（例如開跑時 request 失敗或被系統結束），在保有場次資訊時會依節流間隔（或 `force`）嘗試重建。
    func update(snapshot: RunningLiveActivitySnapshot, now: Date = Date(), force: Bool = false) {
        #if canImport(ActivityKit)
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        if let current = activity,
           current.activityState != .active && current.activityState != .stale {
            if current.activityState == .dismissed, !selfEndedActivityIDs.contains(current.id) {
                userDismissedSessionID = current.attributes.sessionID
            }
            activity = nil
        }

        guard let current = activity else {
            guard let session = activeSession,
                  userDismissedSessionID != session.sessionID,
                  shouldAttemptRebuild(now: now, force: force) else { return }
            startOrAdopt(
                sessionID: session.sessionID,
                planName: session.planName,
                startTime: session.startTime,
                snapshot: snapshot,
                now: now
            )
            return
        }

        guard throttle.shouldUpdate(now: now, snapshot: snapshot, force: force) else { return }
        throttle.record(now: now, snapshot: snapshot)
        let content = ActivityContent(
            state: snapshot.contentState,
            staleDate: Self.staleDate(for: snapshot, now: now)
        )
        enqueue {
            await current.update(content)
        }
        #endif
    }

    /// 結束跑步 Live Activity：若提供 `finalSnapshot`，於同一序列化 Task 中先送最終狀態再立即結束（`.immediate`）；
    /// 同時清理任何殘留的跑步孤兒，並重置節流與場次狀態。
    func end(finalSnapshot: RunningLiveActivitySnapshot?, now: Date = Date()) {
        activeSession = nil
        userDismissedSessionID = nil
        lastRequestAttemptAt = nil
        throttle.reset()

        #if canImport(ActivityKit)
        let held = activity
        activity = nil

        let allRunning = Activity<RunningActivityAttributes>.activities
        selfEndedActivityIDs.formUnion(allRunning.map(\.id))
        let orphans = allRunning.filter { $0.id != held?.id }
        guard held != nil || !orphans.isEmpty else { return }

        let finalContent = finalSnapshot.map {
            ActivityContent(state: $0.contentState, staleDate: nil)
        }

        enqueue {
            if let held {
                if let finalContent {
                    await held.update(finalContent)
                    await held.end(finalContent, dismissalPolicy: .immediate)
                } else {
                    await held.end(.init(state: held.content.state, staleDate: nil), dismissalPolicy: .immediate)
                }
            }
            for orphan in orphans {
                await orphan.end(.init(state: orphan.content.state, staleDate: nil), dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    /// 無進行中跑步場次時，清理全部跑步 Live Activity 孤兒（可選一併清理龍舟孤兒）。
    func endAllOrphans(includeDragonBoat: Bool = false) {
        activeSession = nil
        userDismissedSessionID = nil
        lastRequestAttemptAt = nil
        throttle.reset()

        #if canImport(ActivityKit)
        activity = nil
        let runningActivities = Activity<RunningActivityAttributes>.activities
        selfEndedActivityIDs.formUnion(runningActivities.map(\.id))
        let dragonBoatActivities = includeDragonBoat ? Activity<DragonBoatActivityAttributes>.activities : []
        guard !runningActivities.isEmpty || !dragonBoatActivities.isEmpty else { return }

        enqueue {
            for item in runningActivities {
                await item.end(.init(state: item.content.state, staleDate: nil), dismissalPolicy: .immediate)
            }
            for item in dragonBoatActivities {
                await item.end(.init(state: item.content.state, staleDate: nil), dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    /// 僅清理殘留的龍舟 Live Activity 孤兒（App 啟動有待復原跑步 checkpoint 時保留跑步 activity、只清龍舟孤兒）。
    func endAllDragonBoatOrphans() {
        #if canImport(ActivityKit)
        let dragonBoatActivities = Activity<DragonBoatActivityAttributes>.activities
        guard !dragonBoatActivities.isEmpty else { return }
        enqueue {
            for item in dragonBoatActivities {
                await item.end(.init(state: item.content.state, staleDate: nil), dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    // MARK: - Private

    private func shouldAttemptRebuild(now: Date, force: Bool) -> Bool {
        if force { return true }
        guard let last = lastRequestAttemptAt else { return true }
        return now.timeIntervalSince(last) >= RunningLiveActivityThrottle.minIntervalSec
    }

    private func enqueue(_ operation: @escaping () async -> Void) {
        let previous = pendingTask
        pendingTask = Task {
            await previous?.value
            await operation()
        }
    }
}
