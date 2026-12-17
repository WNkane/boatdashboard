import Foundation
import SwiftData

class DataStore: ObservableObject {
    @Published var workouts: [WorkoutPlan] = []
    @Published var records: [TrainingRecord] = []

    let locationManager = LocationManager()

    // SwiftData context — injected after ModelContainer is available
    var modelContext: ModelContext?

    private let workoutsKey = "savedWorkouts_v3"   // HR-based intervals
    private let recordsKey  = "savedRecords_v2"    // HR fields added

    init() {
        loadWorkouts()
        loadRecords()
        if workouts.isEmpty { seedDefaultWorkouts() }
    }

    // MARK: - SwiftData Activity

    func saveActivity(points: [PendingDataPoint],
                      startTime: Date,
                      endTime: Date,
                      totalDistanceMeters: Double,
                      averageSpeedKmh: Double,
                      maxSpeedKmh: Double,
                      averageHeartRate: Int,
                      maxHeartRate: Int,
                      workoutName: String?) {
        guard let context = modelContext else { return }

        // Compute cadence stats from points
        let cadenceValues = points.map { $0.cadenceSpm }.filter { $0 > 0 }
        let avgCadence  = cadenceValues.isEmpty ? 0.0 : Double(cadenceValues.reduce(0, +)) / Double(cadenceValues.count)
        let maxCadence  = cadenceValues.max() ?? 0

        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        let name = workoutName ?? fmt.string(from: startTime)

        let activity = DragonBoatActivity(
            name:                 name,
            startTime:            startTime,
            endTime:              endTime,
            totalDistanceMeters:  totalDistanceMeters,
            averageSpeedKmh:      averageSpeedKmh,
            maxSpeedKmh:          maxSpeedKmh,
            averageCadence:       avgCadence,
            maxCadence:           maxCadence,
            averageHeartRate:     averageHeartRate,
            maxHeartRate:         maxHeartRate,
            workoutName:          workoutName
        )

        for p in points {
            let dp = ActivityDataPoint(
                timestamp:      p.timestamp,
                speedKmh:       p.speedKmh,
                cadenceSpm:     p.cadenceSpm,
                heartRateBpm:   p.heartRateBpm,
                latitude:       p.latitude,
                longitude:      p.longitude,
                altitudeMeters: p.altitudeMeters
            )
            dp.activity = activity
            activity.dataPoints.append(dp)
            context.insert(dp)
        }

        context.insert(activity)
        try? context.save()
    }

    // MARK: - SwiftData Running Activity

    /// 儲存跑步活動。成功（或同一 activityUUID 已存在）回傳 true；
    /// 呼叫端僅在回傳 true 後才清除 checkpoint（先持久化再清檔）。
    /// 極速 / 心率統計取自 `summary`（控制器過濾後累計、跨崩潰復原延續），不讀 LocationManager 的龍舟累計器。
    @discardableResult
    func saveRunningActivity(points: [PendingDataPoint],
                             summary: RunningSessionSummary) -> Bool {
        guard let context = modelContext else { return false }
        return Self.insertRunningActivity(points: points, summary: summary, into: context)
    }

    /// 寫入邏輯（可用 in-memory ModelContainer 單元測試）。
    /// - 先 insert 活動，再逐筆 insert 資料點並只設定單邊關聯 `dp.activity`（反向由 SwiftData 維護，避免重複加入）。
    /// - 失敗時只刪除本次插入的物件，不 `rollback()`，以免連帶丟棄 context 中其他未保存變更。
    @discardableResult
    static func insertRunningActivity(points: [PendingDataPoint],
                                      summary: RunningSessionSummary,
                                      into context: ModelContext) -> Bool {

        // 冪等：同一場次若已寫入（例如上次 save 成功但清除 checkpoint 前被終止），不重複建立
        let uuid = summary.activityUUID
        let existing = FetchDescriptor<DragonBoatActivity>(
            predicate: #Predicate<DragonBoatActivity> { $0.id == uuid })
        if let count = try? context.fetchCount(existing), count > 0 { return true }

        let cadenceValues = points.map { $0.cadenceSpm }.filter { $0 > 0 }
        let avgCadence = cadenceValues.isEmpty ? 0.0 : Double(cadenceValues.reduce(0, +)) / Double(cadenceValues.count)
        let maxCadence = cadenceValues.max() ?? 0

        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        let name = "跑步 " + fmt.string(from: summary.startedAt)

        let distance = summary.effectiveDistanceMeters.isFinite ? max(0, summary.effectiveDistanceMeters) : 0
        let avgSpeed = summary.movingDurationSec > 0 ? distance / summary.movingDurationSec * 3.6 : 0

        let activity = DragonBoatActivity(
            id:                  summary.activityUUID,
            name:                name,
            startTime:           summary.startedAt,
            endTime:             summary.endedAt,
            totalDistanceMeters: distance,
            averageSpeedKmh:     avgSpeed,
            maxSpeedKmh:         summary.maxSpeedKmh,
            averageCadence:      avgCadence,
            maxCadence:          maxCadence,
            averageHeartRate:    summary.averageHeartRate,
            maxHeartRate:        summary.maxHeartRate,
            workoutName:         summary.fuelingPlanName
        )
        activity.sportModeRaw              = SportMode.running.rawValue
        activity.movingDurationSec         = summary.movingDurationSec
        activity.gpsGapTotalSec            = summary.gpsGapTotalSec
        activity.calibrationEventsJSON     = summary.calibrationEventsJSON
        activity.fuelingPlanSnapshotJSON   = summary.fuelingPlanSnapshotJSON
        activity.cardiacDriftPercent       = summary.cardiacDriftPercent
        activity.cadenceLockSuspectedCount = summary.cadenceLockSuspectedCount
        activity.isRecoveredFromCrash      = summary.isRecoveredFromCrash
        activity.routeShadowSummaryJSON    = summary.routeShadowSummaryJSON

        context.insert(activity)
        var inserted: [ActivityDataPoint] = []
        inserted.reserveCapacity(points.count)
        for p in points {
            let dp = ActivityDataPoint(
                timestamp:      p.timestamp,
                speedKmh:       p.speedKmh,
                cadenceSpm:     p.cadenceSpm,
                heartRateBpm:   p.heartRateBpm,
                latitude:       p.latitude,
                longitude:      p.longitude,
                altitudeMeters: p.altitudeMeters
            )
            dp.routeMatchedDistanceMeters = p.routeMatchedDistanceMeters
            context.insert(dp)
            dp.activity = activity
            inserted.append(dp)
        }

        do {
            try context.save()
            return true
        } catch {
            // 只撤銷本次插入（CASCADE 亦會帶走資料點；逐筆刪除以防關聯尚未建立）
            for dp in inserted { context.delete(dp) }
            context.delete(activity)
            print("saveRunningActivity failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - SwiftData Cycling Activity

    /// 儲存公路車活動。成功（或同一 activityUUID 已存在）回傳 true。
    @discardableResult
    func saveCyclingActivity(points: [PendingDataPoint], summary: CyclingSessionSummary) -> Bool {
        guard let context = modelContext else { return false }
        return Self.insertCyclingActivity(points: points, summary: summary, into: context)
    }

    /// 寫入邏輯（可用 in-memory ModelContainer 單元測試）；關聯與失敗處理同 `insertRunningActivity`。
    /// 逐秒功率寫入 `ActivityDataPoint.powerWatts`，功率摘要寫入活動的 Optional 欄位。
    @discardableResult
    static func insertCyclingActivity(points: [PendingDataPoint],
                                      summary: CyclingSessionSummary,
                                      into context: ModelContext) -> Bool {
        let uuid = summary.activityUUID
        let existing = FetchDescriptor<DragonBoatActivity>(
            predicate: #Predicate<DragonBoatActivity> { $0.id == uuid })
        if let count = try? context.fetchCount(existing), count > 0 { return true }

        let cadenceValues = points.map { $0.cadenceSpm }.filter { $0 > 0 }
        let avgCadence = cadenceValues.isEmpty ? 0.0 : Double(cadenceValues.reduce(0, +)) / Double(cadenceValues.count)
        let maxCadence = cadenceValues.max() ?? 0

        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        let name = "公路車 " + fmt.string(from: summary.startedAt)

        let distance = summary.distanceMeters.isFinite ? max(0, summary.distanceMeters) : 0
        let avgSpeed = summary.movingDurationSec > 0 ? distance / summary.movingDurationSec * 3.6 : 0

        let activity = DragonBoatActivity(
            id:                  summary.activityUUID,
            name:                name,
            startTime:           summary.startedAt,
            endTime:             summary.endedAt,
            totalDistanceMeters: distance,
            averageSpeedKmh:     avgSpeed,
            maxSpeedKmh:         summary.maxSpeedKmh,
            averageCadence:      avgCadence,
            maxCadence:          maxCadence,
            averageHeartRate:    summary.averageHeartRate,
            maxHeartRate:        summary.maxHeartRate,
            workoutName:         nil
        )
        activity.sportModeRaw         = SportMode.roadCycling.rawValue
        activity.movingDurationSec    = summary.movingDurationSec
        activity.gpsGapTotalSec       = summary.gpsGapTotalSec
        activity.averagePowerWatts    = summary.averagePowerWatts
        activity.maxPowerWatts        = summary.maxPowerWatts
        activity.normalizedPowerWatts = summary.normalizedPowerWatts
        activity.intensityFactor      = summary.intensityFactor
        activity.trainingStressScore  = summary.trainingStressScore
        activity.ftpWattsSnapshot     = summary.ftpWatts

        context.insert(activity)
        var inserted: [ActivityDataPoint] = []
        inserted.reserveCapacity(points.count)
        for p in points {
            let dp = ActivityDataPoint(
                timestamp:      p.timestamp,
                speedKmh:       p.speedKmh,
                cadenceSpm:     p.cadenceSpm,
                heartRateBpm:   p.heartRateBpm,
                latitude:       p.latitude,
                longitude:      p.longitude,
                altitudeMeters: p.altitudeMeters
            )
            dp.powerWatts = p.powerWatts
            context.insert(dp)
            dp.activity = activity
            inserted.append(dp)
        }

        do {
            try context.save()
            return true
        } catch {
            for dp in inserted { context.delete(dp) }
            context.delete(activity)
            print("saveCyclingActivity failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Workouts

    func saveWorkout(_ plan: WorkoutPlan) {
        if let idx = workouts.firstIndex(where: { $0.id == plan.id }) {
            workouts[idx] = plan
        } else {
            workouts.append(plan)
        }
        persist(workouts, key: workoutsKey)
    }

    func deleteWorkout(_ plan: WorkoutPlan) {
        workouts.removeAll { $0.id == plan.id }
        persist(workouts, key: workoutsKey)
    }

    // MARK: - Records

    func saveRecord(_ record: TrainingRecord) {
        records.insert(record, at: 0)
        persist(records, key: recordsKey)
    }

    // MARK: - Persistence

    private func persist<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func loadWorkouts() {
        guard let data = UserDefaults.standard.data(forKey: workoutsKey),
              let decoded = try? JSONDecoder().decode([WorkoutPlan].self, from: data)
        else { return }
        workouts = decoded
    }

    private func loadRecords() {
        guard let data = UserDefaults.standard.data(forKey: recordsKey),
              let decoded = try? JSONDecoder().decode([TrainingRecord].self, from: data)
        else { return }
        records = decoded
    }

    private func seedDefaultWorkouts() {
        workouts = [
            // ── 200m 衝刺 (3組) ─────────────────────────────────────────
            // Z1 暖身 → Z5 衝刺30s × 3（中間 Z1 恢復）→ Z1 緩和
            WorkoutPlan(name: "200m 衝刺 (3組)", intervals: [
                WorkoutInterval(durationSeconds: 300, targetHeartRate: 110), // 暖身 5min  Z1
                WorkoutInterval(durationSeconds:  30, targetHeartRate: 178), // 衝刺 #1   Z5
                WorkoutInterval(durationSeconds: 120, targetHeartRate: 100), // 恢復 2min  Z1
                WorkoutInterval(durationSeconds:  30, targetHeartRate: 178), // 衝刺 #2   Z5
                WorkoutInterval(durationSeconds: 120, targetHeartRate: 100), // 恢復 2min  Z1
                WorkoutInterval(durationSeconds:  30, targetHeartRate: 178), // 衝刺 #3   Z5
                WorkoutInterval(durationSeconds: 300, targetHeartRate: 108), // 緩和 5min  Z1
            ]),

            // ── 1000m 耐力划 ────────────────────────────────────────────
            // Z1 暖身 → Z3 穩定有氧 → Z4 衝刺收尾 → Z1 緩和
            WorkoutPlan(name: "1000m 耐力划", intervals: [
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 110), // 暖身 5min   Z1
                WorkoutInterval(durationSeconds: 1200, targetHeartRate: 148), // 穩定 20min  Z3
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 163), // 收尾 5min   Z4
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 108), // 緩和 5min   Z1
            ]),

            // ── 3-2-1 金字塔訓練 ────────────────────────────────────────
            // 強度逐步上升再下降，訓練乳酸耐受力
            WorkoutPlan(name: "3-2-1 金字塔訓練", intervals: [
                WorkoutInterval(durationSeconds: 300, targetHeartRate: 110), // 暖身 5min  Z1
                WorkoutInterval(durationSeconds: 180, targetHeartRate: 158), // 3min       Z4
                WorkoutInterval(durationSeconds:  60, targetHeartRate:  95), // 休息 1min
                WorkoutInterval(durationSeconds: 120, targetHeartRate: 168), // 2min       Z4/5
                WorkoutInterval(durationSeconds:  60, targetHeartRate:  95), // 休息 1min
                WorkoutInterval(durationSeconds:  60, targetHeartRate: 180), // 1min 衝刺  Z5
                WorkoutInterval(durationSeconds:  60, targetHeartRate:  95), // 休息 1min
                WorkoutInterval(durationSeconds: 120, targetHeartRate: 168), // 2min       Z4/5
                WorkoutInterval(durationSeconds:  60, targetHeartRate:  95), // 休息 1min
                WorkoutInterval(durationSeconds: 180, targetHeartRate: 158), // 3min       Z4
                WorkoutInterval(durationSeconds: 300, targetHeartRate: 108), // 緩和 5min  Z1
            ]),
        ]
        persist(workouts, key: workoutsKey)
    }
}
