import Foundation
import SwiftData

class DataStore: ObservableObject {
    /// 全部模式的課表（畫面請改用 `workoutPlans(for:)` 取得單一模式清單）
    @Published private(set) var workouts: [WorkoutPlan] = []
    @Published var records: [TrainingRecord] = []

    let locationManager = LocationManager()

    // SwiftData context — injected after ModelContainer is available
    var modelContext: ModelContext? {
        didSet {
            if (oldValue == nil) != (modelContext == nil) {
                objectWillChange.send()
            }
        }
    }

    private let recordsKey  = "savedRecords_v2"    // HR fields added

    /// 課表儲存與預設課表種子狀態（UserDefaults）。`workouts` 為其 `plans` 的發布鏡像。
    private var catalog = WorkoutCatalog()
    private let workoutDefaults: UserDefaults = .standard

    init() {
        catalog  = WorkoutCatalog.loadMigrating(from: workoutDefaults)
        workouts = catalog.plans
        loadRecords()
        // 維持既有行為：首次啟動即備妥龍舟預設課表；其他模式於課表頁切到該模式時才種子
        ensureDefaultWorkouts(for: .dragonBoat)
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
            // 依課表執行時以課表名稱為準；否則沿用補給計畫名稱（既有行為）
            workoutName:         summary.workoutPlanName ?? summary.fuelingPlanName
        )
        activity.sportModeRaw              = SportMode.running.rawValue
        activity.workoutSummaryJSON        = summary.workoutSummaryJSON
        activity.movingDurationSec         = summary.movingDurationSec
        activity.gpsGapTotalSec            = summary.gpsGapTotalSec
        activity.calibrationEventsJSON     = summary.calibrationEventsJSON
        activity.fuelingPlanSnapshotJSON   = summary.fuelingPlanSnapshotJSON
        activity.cardiacDriftPercent       = summary.cardiacDriftPercent
        activity.cadenceLockSuspectedCount = summary.cadenceLockSuspectedCount
        activity.isRecoveredFromCrash      = summary.isRecoveredFromCrash
        activity.routeShadowSummaryJSON    = summary.routeShadowSummaryJSON
        activity.distanceSourceRaw         = summary.distanceSourceKind?.rawValue
        let sweetSpotSample = SweetSpotSample.extract(mode: .running,
                                                      startedAt: summary.startedAt,
                                                      pendingPoints: points)
        activity.sweetSpotSampleJSON       = SweetSpotSampleEnvelope(sample: sweetSpotSample).encodedJSON()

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
            workoutName:         summary.workoutPlanName
        )
        activity.sportModeRaw         = SportMode.roadCycling.rawValue
        activity.workoutSummaryJSON   = summary.workoutSummaryJSON
        activity.movingDurationSec    = summary.movingDurationSec
        activity.gpsGapTotalSec       = summary.gpsGapTotalSec
        activity.averagePowerWatts    = summary.averagePowerWatts
        activity.maxPowerWatts        = summary.maxPowerWatts
        activity.normalizedPowerWatts = summary.normalizedPowerWatts
        activity.intensityFactor      = summary.intensityFactor
        activity.trainingStressScore  = summary.trainingStressScore
        activity.ftpWattsSnapshot     = summary.ftpWatts
        let sweetSpotSample = SweetSpotSample.extract(mode: .roadCycling,
                                                      startedAt: summary.startedAt,
                                                      pendingPoints: points)
        activity.sweetSpotSampleJSON  = SweetSpotSampleEnvelope(sample: sweetSpotSample).encodedJSON()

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

    // MARK: - SwiftData Indoor Erg Activity

    /// 儲存室內測功儀活動。成功（或同一 activityUUID 已存在）回傳 true。
    @discardableResult
    func saveErgActivity(points: [PendingDataPoint],
                         summary: ErgSessionSummary,
                         workoutSummaryJSON: Data?) -> Bool {
        guard let context = modelContext else { return false }
        return Self.insertErgActivity(points: points,
                                      summary: summary,
                                      workoutSummaryJSON: workoutSummaryJSON,
                                      into: context)
    }

    /// 寫入邏輯（可用 in-memory ModelContainer 單元測試）；關聯與失敗處理同 `insertCyclingActivity`。
    /// - 不新增運動模式：`sportModeRaw = "dragonBoat"`，以 `ergSummaryJSON != nil` 區分室內測功儀，
    ///   水上龍舟統計（ActivityModeFilter）需排除此類紀錄。
    /// - 甜蜜點：`sweetSpotSampleJSON` 一律寫入 `sample: nil` envelope（已計算但不合格），
    ///   測功儀的功率—心率解耦只存於 `ErgSessionSummary.decouplingPercent`，不污染公路車 / 跑步樣本。
    @discardableResult
    static func insertErgActivity(points: [PendingDataPoint],
                                  summary: ErgSessionSummary,
                                  workoutSummaryJSON: Data?,
                                  into context: ModelContext) -> Bool {
        let uuid = summary.activityUUID
        let existing = FetchDescriptor<DragonBoatActivity>(
            predicate: #Predicate<DragonBoatActivity> { $0.id == uuid })
        if let count = try? context.fetchCount(existing), count > 0 { return true }

        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        let name = "室內測功儀 " + fmt.string(from: summary.startedAt)

        let distance: Double = summary.distanceMeters.isFinite ? max(0, summary.distanceMeters) : 0
        let movingSec: Double = summary.movingSec.isFinite ? max(0, summary.movingSec) : 0
        let avgSpeed: Double = movingSec > 0 ? distance / movingSec * 3.6 : 0
        let speedValues: [Double] = points.map { $0.speedKmh }.filter { $0.isFinite && $0 >= 0 }
        let maxSpeed: Double = speedValues.max() ?? 0
        let avgSPM: Double = summary.averageSPM.flatMap { $0.isFinite ? $0 : nil } ?? 0

        let activity = DragonBoatActivity(
            id:                  summary.activityUUID,
            name:                name,
            startTime:           summary.startedAt,
            endTime:             summary.endedAt,
            totalDistanceMeters: distance,
            averageSpeedKmh:     avgSpeed,
            maxSpeedKmh:         maxSpeed,
            averageCadence:      avgSPM,
            maxCadence:          max(0, summary.maxSPM),
            averageHeartRate:    summary.averageHeartRate,
            maxHeartRate:        summary.maxHeartRate,
            workoutName:         summary.workoutName
        )
        activity.sportModeRaw        = SportMode.dragonBoat.rawValue
        activity.ergSummaryJSON      = summary.encodedJSON()
        activity.workoutSummaryJSON  = workoutSummaryJSON
        activity.movingDurationSec   = movingSec
        activity.averagePowerWatts   = summary.averagePowerWatts
        activity.maxPowerWatts       = summary.maxPowerWatts
        activity.sweetSpotSampleJSON = SweetSpotSampleEnvelope(sample: nil).encodedJSON()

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
            print("saveErgActivity failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Sweet Spot Backfill & Estimate

    static let sweetSpotBackfillLimit = 80

    /// 補算指定模式最近 N 筆活動的甜蜜點樣本（僅限跑步 / 公路車；龍舟模式直接回空陣列）。
    /// - 只補算 `sweetSpotSampleJSON == nil` 或版本過舊、且移動時長（無則總時長）≥ 20 分鐘的活動。
    /// - 補算結果（含合格與不合格的 envelope）寫回活動並統一 `context.save()` 一次，避免重複計算。
    @discardableResult
    static func backfillSweetSpotSamples(for mode: SportMode,
                                         in context: ModelContext,
                                         limit: Int = DataStore.sweetSpotBackfillLimit) -> [SweetSpotSample] {
        guard mode == .running || mode == .roadCycling else { return [] }
        let modeRaw: String? = mode.rawValue
        var descriptor = FetchDescriptor<DragonBoatActivity>(
            predicate: #Predicate<DragonBoatActivity> { $0.sportModeRaw == modeRaw },
            sortBy: [SortDescriptor(\DragonBoatActivity.startTime, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        guard let recent = try? context.fetch(descriptor) else { return [] }

        var samples: [SweetSpotSample] = []
        var didMutate = false

        for activity in recent {
            if let data = activity.sweetSpotSampleJSON,
               let env = SweetSpotSampleEnvelope.decode(data),
               env.isCurrentVersion {
                if let sample = env.sample {
                    samples.append(sample)
                }
                continue
            }

            let durSec = activity.movingDurationSec ?? Double(activity.durationSeconds)
            guard durSec.isFinite, durSec >= SweetSpotSample.minMovingDurationSec else { continue }

            let sample = SweetSpotSample.extract(mode: mode,
                                                 startedAt: activity.startTime,
                                                 activityPoints: activity.dataPoints)
            activity.sweetSpotSampleJSON = SweetSpotSampleEnvelope(sample: sample).encodedJSON()
            didMutate = true
            if let sample {
                samples.append(sample)
            }
        }

        if didMutate {
            do {
                try context.save()
            } catch {
                print("backfillSweetSpotSamples save failed: \(error.localizedDescription)")
            }
        }
        return samples
    }

    /// 補算並推估指定模式的輸出甜蜜點結果（可用 in-memory ModelContainer 單元測試）。
    static func sweetSpotEstimateResult(for mode: SportMode,
                                        in context: ModelContext,
                                        now: Date = Date(),
                                        limit: Int = DataStore.sweetSpotBackfillLimit) -> SweetSpotEstimateResult {
        guard mode == .running || mode == .roadCycling else {
            return .insufficient(neededCount: SweetSpotEstimator.minSampleCount, currentCount: 0)
        }
        let samples = backfillSweetSpotSamples(for: mode, in: context, limit: limit)
        return SweetSpotEstimator.estimate(samples: samples, mode: mode, now: now)
    }

    /// 實例入口：補算並回傳最近 N 筆活動的甜蜜點樣本（請於 onAppear / .task 或開跑前呼叫，勿於 SwiftUI body 呼叫）。
    @discardableResult
    func backfillSweetSpotSamples(for mode: SportMode) -> [SweetSpotSample] {
        guard let context = modelContext else { return [] }
        return Self.backfillSweetSpotSamples(for: mode, in: context)
    }

    /// 實例入口：補算並推估完整結果（含不足場數）；`modelContext` 尚未注入時回傳 nil（讓卡片維持整理中待重試）
    func sweetSpotEstimateResult(for mode: SportMode, now: Date = Date()) -> SweetSpotEstimateResult? {
        guard let context = modelContext else { return nil }
        return Self.sweetSpotEstimateResult(for: mode, in: context, now: now)
    }

    /// 實例入口：開跑 / 復原前取推估快照；樣本不足或未注入 ModelContext 時回 nil
    func sweetSpotEstimate(for mode: SportMode, now: Date = Date()) -> SweetSpotEstimate? {
        sweetSpotEstimateResult(for: mode, now: now)?.estimate
    }

    // MARK: - Workouts

    /// 單一運動模式的課表清單（舊資料無模式標記者歸龍舟）
    func workoutPlans(for mode: SportMode) -> [WorkoutPlan] {
        catalog.filteredPlans(for: mode)
    }

    /// 新增或更新（以 id 比對）。所屬模式由呼叫端建立課表時決定，此處不改動。
    func saveWorkout(_ plan: WorkoutPlan) {
        catalog.upsert(plan)
        commitCatalog()
    }

    func deleteWorkout(_ plan: WorkoutPlan) {
        catalog.delete(id: plan.id)
        commitCatalog()
    }

    /// 該模式尚未種子過時加入預設課表（每個模式僅一次；使用者刪除後不會復活）
    func ensureDefaultWorkouts(for mode: SportMode) {
        guard catalog.seedDefaultsIfNeeded(for: mode) else { return }
        commitCatalog()
    }

    private func commitCatalog() {
        catalog.save(to: workoutDefaults)
        workouts = catalog.plans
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

    private func loadRecords() {
        guard let data = UserDefaults.standard.data(forKey: recordsKey),
              let decoded = try? JSONDecoder().decode([TrainingRecord].self, from: data)
        else { return }
        records = decoded
    }
}

// MARK: - Workout Catalog

/// 課表清單與「各模式預設課表是否已種子」的純值型別（可注入 UserDefaults 單元測試）。
///
/// - 課表沿用 `savedWorkouts_v3`：`WorkoutPlan` 新欄位皆為 Optional，舊 JSON 可直接解碼，不遞增 key 版本。
/// - 種子旗標 `seededWorkoutModes_v1`（`[String]` rawValue）：模式一旦種子過就不再加入預設課表，
///   使用者刪除的預設課表不會復活，也不會重複加入。
/// - 升級路徑：旗標尚不存在但舊課表成功解碼 → 舊版每次啟動都會確保龍舟預設課表存在，
///   因此將龍舟視為已種子（即使清單已被清空也不復活）；跑步 / 公路車首次進入課表頁時才種子。
struct WorkoutCatalog {
    static let storageKey     = "savedWorkouts_v3"   // HR-based intervals
    static let seededModesKey = "seededWorkoutModes_v1"

    private(set) var plans: [WorkoutPlan]
    private(set) var seededModes: Set<SportMode>

    init(plans: [WorkoutPlan] = [], seededModes: Set<SportMode> = []) {
        self.plans       = plans
        self.seededModes = seededModes
    }

    // MARK: Load / Save

    /// 讀取課表與種子旗標；旗標不存在時執行一次升級遷移並寫回旗標。
    static func loadMigrating(from defaults: UserDefaults) -> WorkoutCatalog {
        let decoded = defaults.data(forKey: storageKey).flatMap(decodePlans)
        let seeded: Set<SportMode>
        if let raw = defaults.stringArray(forKey: seededModesKey) {
            seeded = Set(raw.compactMap(SportMode.init(rawValue:)))
        } else {
            // 解碼失敗（資料損毀）時比照舊版：視為未種子，之後重新種子龍舟並覆寫
            seeded = decoded != nil ? [.dragonBoat] : []
            defaults.set(seeded.map(\.rawValue).sorted(), forKey: seededModesKey)
        }
        return WorkoutCatalog(plans: decoded ?? [], seededModes: seeded)
    }

    static func decodePlans(_ data: Data) -> [WorkoutPlan]? {
        try? JSONDecoder().decode([WorkoutPlan].self, from: data)
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(plans) {
            defaults.set(data, forKey: Self.storageKey)
        }
        defaults.set(seededModes.map(\.rawValue).sorted(), forKey: Self.seededModesKey)
    }

    // MARK: Query / Mutation

    func filteredPlans(for mode: SportMode) -> [WorkoutPlan] {
        plans.filter { $0.sportMode == mode }
    }

    mutating func upsert(_ plan: WorkoutPlan) {
        if let idx = plans.firstIndex(where: { $0.id == plan.id }) {
            plans[idx] = plan
        } else {
            plans.append(plan)
        }
    }

    mutating func delete(id: UUID) {
        plans.removeAll { $0.id == id }
    }

    /// 模式未種子過：標記已種子；若該模式目前沒有任何課表才加入預設課表。
    /// 回傳是否有變更（需持久化）。
    @discardableResult
    mutating func seedDefaultsIfNeeded(for mode: SportMode) -> Bool {
        guard !seededModes.contains(mode) else { return false }
        seededModes.insert(mode)
        if filteredPlans(for: mode).isEmpty {
            plans.append(contentsOf: Self.defaultPlans(for: mode))
        }
        return true
    }

    // MARK: Default Plans

    /// 各模式預設課表。區間僅能表達「時間 + 目標心率」，配速 / 功率 / 踏頻提示寫在名稱與備註。
    static func defaultPlans(for mode: SportMode) -> [WorkoutPlan] {
        switch mode {
        case .dragonBoat:  return dragonBoatDefaults()
        case .running:     return runningDefaults()
        case .roadCycling: return roadCyclingDefaults()
        }
    }

    private static func runningDefaults() -> [WorkoutPlan] {
        var intervals400: [WorkoutInterval] = [
            WorkoutInterval(durationSeconds: 600, targetHeartRate: 125),     // 暖身慢跑 10min  Z2
        ]
        for i in 0..<8 {
            intervals400.append(WorkoutInterval(durationSeconds: 95, targetHeartRate: 172))  // 400m ≈ 95s  Z5
            if i < 7 {
                intervals400.append(WorkoutInterval(durationSeconds: 90, targetHeartRate: 120)) // 組間慢跑 90s
            }
        }
        intervals400.append(WorkoutInterval(durationSeconds: 600, targetHeartRate: 118))     // 緩和 10min

        return [
            WorkoutPlan(name: "400m×8 間歇（3:50–4:00/km）",
                        intervals: intervals400,
                        sportMode: .running,
                        note: "每趟 400m 目標配速 3:50–4:00/km（約 92–96 秒），區間以 95 秒估算；組間慢跑 90 秒。距離請以跑道或手錶圈數為準。"),

            WorkoutPlan(name: "節奏跑 20 分鐘",
                        intervals: [
                            WorkoutInterval(durationSeconds: 600,  targetHeartRate: 125), // 暖身 10min  Z2
                            WorkoutInterval(durationSeconds: 1200, targetHeartRate: 160), // 節奏 20min  Z4
                            WorkoutInterval(durationSeconds: 600,  targetHeartRate: 118), // 緩和 10min
                        ],
                        sportMode: .running,
                        note: "節奏段配速約比半馬目標配速快 5–10 秒/km（例：半馬 4:58/km → 4:48–4:53/km），吃力但可維持。"),

            WorkoutPlan(name: "輕鬆跑 40 分鐘（Z2）",
                        intervals: [
                            WorkoutInterval(durationSeconds: 2400, targetHeartRate: 130), // 40min  Z2
                        ],
                        sportMode: .running,
                        note: "以心率為準，配速約比半馬目標配速慢 60–90 秒/km，可完整對話。"),
        ]
    }

    private static func roadCyclingDefaults() -> [WorkoutPlan] {
        var vo2: [WorkoutInterval] = [
            WorkoutInterval(durationSeconds: 900, targetHeartRate: 125),      // 暖身 15min
        ]
        for i in 0..<5 {
            vo2.append(WorkoutInterval(durationSeconds: 180, targetHeartRate: 172))           // 3min  106–120% FTP
            if i < 4 {
                vo2.append(WorkoutInterval(durationSeconds: 180, targetHeartRate: 118))       // 恢復 3min
            }
        }
        vo2.append(WorkoutInterval(durationSeconds: 600, targetHeartRate: 115))               // 緩和 10min

        return [
            WorkoutPlan(name: "2×20min FTP（91–100% FTP）",
                        intervals: [
                            WorkoutInterval(durationSeconds: 900,  targetHeartRate: 125), // 暖身 15min
                            WorkoutInterval(durationSeconds: 1200, targetHeartRate: 158), // 20min  91–100% FTP
                            WorkoutInterval(durationSeconds: 300,  targetHeartRate: 120), // 恢復 5min
                            WorkoutInterval(durationSeconds: 1200, targetHeartRate: 158), // 20min  91–100% FTP
                            WorkoutInterval(durationSeconds: 600,  targetHeartRate: 115), // 緩和 10min
                        ],
                        sportMode: .roadCycling,
                        note: "主課 91–100% FTP，踏頻 85–95 rpm；組間 5 分鐘輕踩（< 55% FTP）。功率以公路車設定的 FTP 換算。"),

            WorkoutPlan(name: "VO2max 5×3min（106–120% FTP）",
                        intervals: vo2,
                        sportMode: .roadCycling,
                        note: "每趟 3 分鐘 106–120% FTP，踏頻 95–105 rpm；組間 3 分鐘輕踩（< 55% FTP）。"),

            WorkoutPlan(name: "甜蜜點 3×12min（88–94% FTP）",
                        intervals: [
                            WorkoutInterval(durationSeconds: 600, targetHeartRate: 125), // 暖身 10min
                            WorkoutInterval(durationSeconds: 720, targetHeartRate: 152), // 12min  88–94% FTP
                            WorkoutInterval(durationSeconds: 240, targetHeartRate: 120), // 恢復 4min
                            WorkoutInterval(durationSeconds: 720, targetHeartRate: 152), // 12min
                            WorkoutInterval(durationSeconds: 240, targetHeartRate: 120), // 恢復 4min
                            WorkoutInterval(durationSeconds: 720, targetHeartRate: 152), // 12min
                            WorkoutInterval(durationSeconds: 600, targetHeartRate: 115), // 緩和 10min
                        ],
                        sportMode: .roadCycling,
                        note: "主課 88–94% FTP，踏頻 85–95 rpm；組間 4 分鐘輕踩（< 55% FTP）。"),
        ]
    }

    private static func dragonBoatDefaults() -> [WorkoutPlan] {
        [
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
            ], sportMode: .dragonBoat),

            // ── 1000m 耐力划 ────────────────────────────────────────────
            // Z1 暖身 → Z3 穩定有氧 → Z4 衝刺收尾 → Z1 緩和
            WorkoutPlan(name: "1000m 耐力划", intervals: [
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 110), // 暖身 5min   Z1
                WorkoutInterval(durationSeconds: 1200, targetHeartRate: 148), // 穩定 20min  Z3
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 163), // 收尾 5min   Z4
                WorkoutInterval(durationSeconds: 300,  targetHeartRate: 108), // 緩和 5min   Z1
            ], sportMode: .dragonBoat),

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
            ], sportMode: .dragonBoat),
        ]
    }
}
