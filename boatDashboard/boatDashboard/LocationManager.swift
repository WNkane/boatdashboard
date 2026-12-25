import Foundation
import CoreLocation
import Combine

/// 執行緒策略（全專案一致）：專案為 Swift 5 語言模式、未開啟嚴格並行檢查、未設定預設 actor 隔離，
/// 且本類別與 BLE / TTS 管理器皆為 ObjC delegate（回呼於主 RunLoop），因此不在型別上標註 `@MainActor`，
/// 採「主執行緒限定」約定：所有狀態只在主執行緒讀寫，可能於背景執行緒送達的回呼（HealthKit、
/// AVAudioSession 通知、天氣 API）一律先切回主執行緒。
class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    // MARK: - Live metrics
    @Published var speed: Double = 0.0         // km/h
    @Published var cadence: Int = 0            // spm  (Bluetooth stub)
    @Published var heartRate: Int = 0          // bpm  (Bluetooth stub)
    @Published var heading: Double = -1        // degrees true north; -1 = unavailable
    @Published var stationWeather: StationWeather? = nil
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private var lastWeatherFetch: Date?

    // MARK: - Bluetooth sensors
    let hrManager        = BluetoothHeartRateManager()
    let cadenceManager   = BluetoothCadenceManager()
    /// 公路車功率計（BLE Cycling Power 0x1818）
    let powerManager     = BluetoothPowerManager()

    /// 公路車用：獨立 CSC 踏頻器的曲柄踏頻推算（與功率計內建曲柄資料各自獨立，不混寫）
    private var cscCrankCalculator = CrankCadenceCalculator()
    private var cscLastCrankPacketAt: Date?

    // MARK: - HealthKit sensor (Apple Watch fallback)
    let healthKitManager = HealthKitHeartRateManager()

    // MARK: - Heart rate source
    typealias HeartRateSource = HeartRateSourceKind
    /// 最後一次收到 > 0 心率的時間（BLE 或 HealthKit）。感測器斷線時 `heartRate` 不會歸零，
    /// 跑步警報 / 統計以此判斷新鮮度（`HeartRateFreshness`），不沿用過期數值。
    private var lastBleHeartRate: (bpm: Int, receivedAt: Date)?
    private var lastHealthKitHeartRate: (bpm: Int, receivedAt: Date)?
    var heartRateSource: HeartRateSource {
        if hrManager.connectionState.isConnected { return .ble }
        if healthKitManager.heartRate > 0 { return .appleWatch }
        return .none
    }

    // MARK: - Session state
    @Published var isRiding: Bool = false

    // MARK: - Running session（跑步模式專用；龍舟模式不啟動，isActive 恆為 false）
    let runningSession = RunningSessionController()
    let runningLiveActivity = RunningLiveActivityManager()

    // MARK: - Cycling session（公路車模式專用；其他模式不啟動，isActive 恆為 false）
    let cyclingSession = CyclingSessionController()

    /// 跑步 / 公路車開始（或復原）的時間點：早於此時間的定位（CLLocationManager 快取）不採用
    private var sessionFixNotBefore: Date?

    /// 最近一筆定位的速度樣本（暫停中也更新，供自動恢復判斷）。不同於 `speed`：保留原始負值與時間戳，
    /// 由 `EffectiveGPSSpeed` 判定有效性，避免吃到殘留值或 speed < 0 寫成的假 0。
    private var lastGPSSpeedSample: GPSSpeedSample?
    /// 公路車用有效 GPS 速度（km/h）；GPS 不可用 / 過期為 nil。車表速度顯示與自動暫停共用。
    @Published private(set) var effectiveGPSSpeedKmh: Double?
    /// 預設定位距離過濾（公尺）。公路車進行中改為不過濾，停車時仍持續收到定位以判斷自動暫停。
    private static let defaultDistanceFilterMeters: CLLocationDistance = 2

    /// 跑步或公路車場次進行中（兩者都走過濾後的距離管線）
    private var isFilteredSessionActive: Bool { runningSession.isActive || cyclingSession.isActive }

    #if targetEnvironment(simulator)
    /// 模擬器跑步 / 騎乘：向北移動產生定位
    private var simulatedRunCoordinate: CLLocationCoordinate2D?
    #endif

    // MARK: - Session accumulators (reset on startRide)
    @Published var routeCoordinates: [CLLocationCoordinate2D] = []
    @Published var speedHistory: [Double] = []
    @Published var heartRateHistory: [Int] = []
    @Published var maxSpeed: Double = 0.0
    @Published var averageSpeed: Double = 0.0
    @Published var totalDistance: Double = 0.0       // metres
    @Published var totalElevationGain: Double = 0.0  // metres
    @Published var maxHeartRate: Int = 0
    @Published var averageHeartRate: Int = 0

    // MARK: - DataPoint accumulation
    private(set) var pendingDataPoints: [PendingDataPoint] = []
    private var dataPointTimer: Timer?
    private var lastKnownLocation: CLLocation?

    private var cancellables = Set<AnyCancellable>()

    private var previousLocation: CLLocation?

    // MARK: - Init

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = Self.defaultDistanceFilterMeters
        manager.requestAlwaysAuthorization()
        manager.startUpdatingLocation()

        // Forward BLE sensors to published properties
        hrManager.onHeartRateUpdate = { [weak self] bpm in
            guard let self else { return }
            self.heartRate = bpm
            self.lastBleHeartRate = bpm > 0 ? (bpm, Date()) : nil
        }
        cadenceManager.onCadenceUpdate = { [weak self] spm in
            self?.cadence = spm
        }
        cadenceManager.onCrankData = { [weak self] revs, time, receivedAt in
            guard let self else { return }
            self.cscCrankCalculator.ingest(revolutions: revs, eventTime: time, receivedAt: receivedAt)
            self.cscLastCrankPacketAt = receivedAt
        }
        // CSC 斷線：清除踏頻基準，重連後重新建立（避免跨斷線推算）
        cadenceManager.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, !state.isConnected else { return }
                self.cscCrankCalculator.reset()
                self.cscLastCrankPacketAt = nil
            }
            .store(in: &cancellables)

        // HealthKit Apple Watch fallback — update heartRate when BLE not connected
        healthKitManager.$heartRate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] bpm in
                guard let self, !self.hrManager.connectionState.isConnected else { return }
                self.heartRate = bpm
                if bpm > 0 { self.lastHealthKitHeartRate = (bpm, Date()) }
            }
            .store(in: &cancellables)

        healthKitManager.requestAuthorization()

        #if targetEnvironment(simulator)
        injectBitanLocation()
        #endif
    }

    // MARK: - Session control

    /// 龍舟開始記錄。已有進行中的龍舟、跑步或公路車場次時回傳 false（三者互斥）。
    @discardableResult
    func startRide() -> Bool {
        guard !isRiding, !runningSession.isActive, !cyclingSession.isActive else { return false }
        beginRecording()
        return true
    }

    /// 重置累計器並啟動 1Hz DataPoint timer 與 HealthKit 背景傳遞（龍舟 / 跑步共用）
    private func beginRecording() {
        routeCoordinates = []
        speedHistory = []
        heartRateHistory = []
        maxSpeed = 0
        averageSpeed = 0
        totalDistance = 0
        totalElevationGain = 0
        maxHeartRate = 0
        averageHeartRate = 0
        previousLocation = nil
        pendingDataPoints = []
        isRiding = true
        startDataPointTimer()
        // stopRide() 會 stop() 掉 HealthKit observer；未重新啟動時第二場起 Apple Watch 心率不再更新
        if healthKitManager.isAuthorized { healthKitManager.startObserving() }
        healthKitManager.enableBackgroundDelivery()
    }

    func stopRide() -> [PendingDataPoint] {
        isRiding = false
        stopDataPointTimer()
        healthKitManager.disableBackgroundDelivery()
        healthKitManager.stop()
        let points = pendingDataPoints
        pendingDataPoints = []
        return points
    }

    // MARK: - Running session control
    // 跑步沿用龍舟的 1Hz DataPoint timer、軌跡與 HealthKit 背景傳遞；
    // 距離 / 極速 / 心率統計以 RunningSessionController 為準（DistancePipeline 過濾後），
    // 龍舟用的未過濾累計器（totalDistance / maxSpeed / heartRateHistory）在跑步中只鏡像控制器的值。

    /// 開始跑步。下列情況回傳 false 且不啟動：已有進行中的龍舟 / 跑步場次（互斥），
    /// 或存在未處理的 checkpoint（避免覆寫未保存紀錄，呼叫端應改顯示復原提示）。
    /// - Parameter workoutPlan: 依課表執行；非跑步模式的課表由控制器忽略
    @discardableResult
    func startRun(plan: FuelingPlan?, preferences: RunningPreferences,
                  workoutPlan: WorkoutPlan? = nil,
                  sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isRiding, !runningSession.isActive, !cyclingSession.isActive,
              !runningSession.hasPendingCheckpoint else { return false }
        let now = Date()
        guard runningSession.start(plan: plan, preferences: preferences, now: now,
                                   workoutPlan: workoutPlan,
                                   sweetSpotEstimate: sweetSpotEstimate) else { return false }
        beginRunRecording(now: now)
        return true
    }

    /// 崩潰復原「繼續記錄」。已有進行中場次或 checkpoint 非跑步模式時回傳 false。
    @discardableResult
    func resumeRun(from checkpoint: ActiveSessionCheckpoint, preferences: RunningPreferences,
                   sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isRiding, !runningSession.isActive, !cyclingSession.isActive else { return false }
        let now = Date()
        guard runningSession.restore(from: checkpoint, preferences: preferences, now: now,
                                     sweetSpotEstimate: sweetSpotEstimate) else { return false }
        beginRunRecording(now: now)
        return true
    }

    private func beginRunRecording(now: Date) {
        beginRecording()
        sessionFixNotBefore = now
        mirrorRunningStats()
        runningLiveActivity.startOrAdopt(
            sessionID: runningSession.activityUUID.uuidString,
            planName: runningSession.fuelingPlan?.name,
            startTime: runningSession.startedAt,
            snapshot: runningLiveActivitySnapshot(heartRate: validHeartRate(now: now)),
            now: now
        )
        #if targetEnvironment(simulator)
        simulatedRunCoordinate = Self.bitanCoordinate
        #endif
    }

    func pauseRun() {
        guard runningSession.phase == .running else { return }
        let now = Date()
        runningSession.pause(now: now)
        runningLiveActivity.update(
            snapshot: runningLiveActivitySnapshot(heartRate: validHeartRate(now: now)),
            now: now,
            force: true
        )
    }

    func resumeRunAfterPause() {
        guard runningSession.isPaused else { return }
        previousLocation = nil   // 爬升累計同樣不跨暫停
        let now = Date()
        runningSession.resume(now: now)
        runningLiveActivity.update(
            snapshot: runningLiveActivitySnapshot(heartRate: validHeartRate(now: now)),
            now: now,
            force: true
        )
    }

    /// 結束跑步：回傳資料點與摘要；checkpoint 由呼叫端於 SwiftData 儲存成功後清除。
    /// 重複呼叫（控制器已非進行中）回傳 nil。
    func finishRun() -> (points: [PendingDataPoint], summary: RunningSessionSummary)? {
        let now = Date()
        guard let summary = runningSession.finish(now: now) else { return nil }
        let finalSnapshot = runningLiveActivitySnapshot(summary: summary, heartRate: validHeartRate(now: now))
        runningLiveActivity.end(finalSnapshot: finalSnapshot, now: now)
        let points = stopRide()
        sessionFixNotBefore = nil
        return (points, summary)
    }

    func discardRun() {
        guard runningSession.isActive else { return }
        let now = Date()
        runningSession.discard()
        runningLiveActivity.end(finalSnapshot: nil, now: now)
        _ = stopRide()
        sessionFixNotBefore = nil
    }

    /// 清理無對應進行中場次的殘留 Live Activity（例如啟動無 checkpoint、或復原提示選儲存/清除後）。
    func cleanupOrphanLiveActivities(includeDragonBoat: Bool = false) {
        guard !runningSession.isActive else { return }
        runningLiveActivity.endAllOrphans(includeDragonBoat: includeDragonBoat && !isRiding)
    }

    /// 組裝進行中跑步 Live Activity 快照。
    /// 配速取 `currentPaceSecPerKm ?? averagePaceSecPerKm`：
    /// `RunningSessionController.refreshPublished` 在暫停時已將 `currentPaceSecPerKm` 清為 nil，
    /// 故暫停期間鎖屏自動退回顯示全程平均配速（未滿 50 m 則為 `--:--`），不會殘留暫停前瞬間配速。
    func runningLiveActivitySnapshot(heartRate: Int?) -> RunningLiveActivitySnapshot {
        RunningLiveActivitySnapshot.make(
            paceSecPerKm: runningSession.currentPaceSecPerKm ?? runningSession.averagePaceSecPerKm,
            distanceMeters: runningSession.effectiveDistanceMeters,
            heartRate: heartRate,
            nextStationRemainMeters: runningSession.nextStation?.remainMeters,
            nextStationName: runningSession.nextStation?.station.name,
            isPaused: runningSession.isPaused,
            movingDurationSec: runningSession.movingDurationSec
        )
    }

    /// 組裝跑步結束前最終 Live Activity 快照（以結案摘要的最終距離與移動時間為準）。
    func runningLiveActivitySnapshot(
        summary: RunningSessionSummary,
        heartRate: Int?
    ) -> RunningLiveActivitySnapshot {
        let avgPace: Double? = (summary.effectiveDistanceMeters > 50 && summary.movingDurationSec > 0)
            ? summary.movingDurationSec / (summary.effectiveDistanceMeters / 1000)
            : nil
        return RunningLiveActivitySnapshot.make(
            paceSecPerKm: avgPace,
            distanceMeters: summary.effectiveDistanceMeters,
            heartRate: heartRate,
            nextStationRemainMeters: runningSession.nextStation?.remainMeters,
            nextStationName: runningSession.nextStation?.station.name,
            isPaused: false,
            movingDurationSec: summary.movingDurationSec
        )
    }

    // MARK: - Cycling session control
    // 公路車沿用 1Hz DataPoint timer、軌跡與 HealthKit 背景傳遞；距離 / 極速 / 心率統計以 CyclingSessionController 為準。

    /// 開始騎乘。下列情況回傳 false 且不啟動：已有進行中的龍舟 / 跑步 / 公路車場次（互斥），
    /// 或存在未處理的公路車 checkpoint（避免覆寫未保存紀錄，呼叫端應改顯示復原提示）。
    /// - Parameter workoutPlan: 依課表執行；非公路車模式的課表由控制器忽略
    @discardableResult
    func startCycling(preferences: CyclingPreferences, workoutPlan: WorkoutPlan? = nil,
                      sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isRiding, !runningSession.isActive, !cyclingSession.isActive,
              !cyclingSession.hasPendingCheckpoint else { return false }
        let now = Date()
        guard cyclingSession.start(preferences: preferences, now: now,
                                   workoutPlan: workoutPlan,
                                   sweetSpotEstimate: sweetSpotEstimate) else { return false }
        beginCyclingRecording(now: now)
        return true
    }

    /// 公路車 checkpoint 復原「繼續記錄」：復原後為暫停狀態。已有進行中場次時回傳 false。
    @discardableResult
    func resumeCycling(from checkpoint: CyclingSessionCheckpoint, preferences: CyclingPreferences,
                       sweetSpotEstimate: SweetSpotEstimate? = nil) -> Bool {
        guard !isRiding, !runningSession.isActive, !cyclingSession.isActive else { return false }
        let now = Date()
        guard cyclingSession.restore(from: checkpoint, preferences: preferences, now: now,
                                     sweetSpotEstimate: sweetSpotEstimate) else { return false }
        beginCyclingRecording(now: now)
        return true
    }

    private func beginCyclingRecording(now: Date) {
        beginRecording()
        sessionFixNotBefore = now
        // 停車時 distanceFilter 會擋下定位更新，有效速度過期即無法判斷自動暫停；騎乘中改為不過濾
        manager.distanceFilter = kCLDistanceFilterNone
        effectiveGPSSpeedKmh = effectiveGPSSpeed(now: now)
        mirrorCyclingStats()
        #if targetEnvironment(simulator)
        simulatedRunCoordinate = Self.bitanCoordinate
        #endif
    }

    func pauseCycling() {
        cyclingSession.pause(now: Date())
    }

    func resumeCyclingAfterPause() {
        previousLocation = nil   // 爬升累計不跨暫停
        cyclingSession.resume(now: Date())
    }

    /// 結束騎乘：回傳資料點與摘要。重複呼叫（控制器已非進行中）回傳 nil。
    func finishCycling() -> (points: [PendingDataPoint], summary: CyclingSessionSummary)? {
        guard let summary = cyclingSession.finish(now: Date()) else { return nil }
        let points = stopRide()
        endCyclingRecording()
        return (points, summary)
    }

    func discardCycling() {
        guard cyclingSession.isActive else { return }
        cyclingSession.discard()
        _ = stopRide()
        endCyclingRecording()
    }

    private func endCyclingRecording() {
        sessionFixNotBefore = nil
        manager.distanceFilter = Self.defaultDistanceFilterMeters
        effectiveGPSSpeedKmh = nil
    }

    /// 有效 GPS 速度（km/h）：公路車進行中以場次開始 / 復原時間為下限；不可用時為 nil
    func effectiveGPSSpeed(now: Date = Date()) -> Double? {
        EffectiveGPSSpeed.kmh(sample: lastGPSSpeedSample, now: now,
                              notBefore: cyclingSession.isActive ? sessionFixNotBefore : nil)
    }

    /// 公路車中把控制器的過濾後統計鏡像到既有 Published 欄位
    private func mirrorCyclingStats() {
        let stats = cyclingSession.stats
        totalDistance    = cyclingSession.distanceMeters
        maxSpeed         = stats.maxSpeedKmh
        maxHeartRate     = stats.maxHeartRate
        averageHeartRate = stats.averageHeartRate
        let moving = cyclingSession.movingDurationSec
        averageSpeed = moving > 0 ? cyclingSession.distanceMeters / moving * 3.6 : 0
    }

    /// 公路車每秒的感測器輸入：功率（≥ 3 秒無封包歸零）、踏頻（CSC 優先於功率計，單一來源）、有效心率
    func cyclingTickInput(now: Date = Date()) -> CyclingTickInput {
        let power = CyclingSensorFusion.powerWatts(isConnected: powerManager.connectionState.isConnected,
                                                   lastPacketAt: powerManager.lastPacketAt,
                                                   latestWatts: powerManager.latestPowerWatts,
                                                   now: now)
        let csc = CyclingSensorFusion.CadenceInput(isConnected: cadenceManager.connectionState.isConnected,
                                                   lastPacketAt: cscLastCrankPacketAt,
                                                   calculator: cscCrankCalculator)
        let pm  = CyclingSensorFusion.CadenceInput(isConnected: powerManager.connectionState.isConnected,
                                                   lastPacketAt: powerManager.lastPacketAt,
                                                   calculator: powerManager.crankCalculator)
        return CyclingTickInput(powerWatts: power,
                                cadence: CyclingSensorFusion.cadence(csc: csc, powerMeter: pm, now: now),
                                heartRateBpm: validHeartRate(now: now),
                                gpsSpeedKmh: effectiveGPSSpeed(now: now))
    }

    /// 隊友追蹤分享用的感測器讀值（主執行緒呼叫）：
    /// - 心率：`validHeartRate`（BLE 心率帶優先、Apple Watch 備援，含新鮮度判斷；無資料 nil）。
    /// - 功率：功率計未連線 → nil；連線中 → 公路車場次有 3 秒平均時用 3 秒平均（瞬時值跳動大，
    ///   會讓 ±50 W 提前送門檻頻繁觸發），否則用瞬時功率（連線但 ≥ 3 秒無封包為 0，視為真值）。
    func teamSensorReading(now: Date = Date()) -> TeamSensorReading {
        let instant = CyclingSensorFusion.powerWatts(isConnected: powerManager.connectionState.isConnected,
                                                     lastPacketAt: powerManager.lastPacketAt,
                                                     latestWatts: powerManager.latestPowerWatts,
                                                     now: now)
        var power = instant
        if instant != nil, cyclingSession.isActive,
           let avg = cyclingSession.threeSecPowerWatts, avg.isFinite, avg >= 0 {
            power = Int(avg.rounded())
        }
        return TeamSensorReading(heartRateBpm: validHeartRate(now: now), powerWatts: power)
    }

    /// 跑步中把控制器的過濾後統計鏡像到既有 Published 欄位（供共用 UI 讀取），不使用未過濾的龍舟累計
    private func mirrorRunningStats() {
        let stats = runningSession.stats
        totalDistance    = runningSession.effectiveDistanceMeters
        maxSpeed         = stats.maxSpeedKmh
        maxHeartRate     = stats.maxHeartRate
        averageHeartRate = stats.averageHeartRate
        let moving = runningSession.movingDurationSec
        averageSpeed = moving > 0 ? runningSession.effectiveDistanceMeters / moving * 3.6 : 0
    }

    /// 跑步警報 / 統計 / UI 用的有效心率：無來源、0 或超過新鮮度上限（斷線後殘留值）視為無效
    func validHeartRate(now: Date = Date()) -> Int? {
        // 值與時間戳依來源成對讀取：BLE 斷線切回 Apple Watch 時，
        // 不可把 BLE 殘留值套用 Apple Watch 的 60 秒新鮮度
        let source = heartRateSource
        let sample = source == .ble ? lastBleHeartRate : lastHealthKitHeartRate
        guard let sample else { return nil }
        return HeartRateFreshness.validBpm(sample.bpm, source: source,
                                           lastReceivedAt: sample.receivedAt, now: now)
    }

    // MARK: - DataPoint Timer

    private func startDataPointTimer() {
        dataPointTimer?.invalidate()
        dataPointTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.appendDataPoint(now: Date())
        }
    }

    private func stopDataPointTimer() {
        dataPointTimer?.invalidate()
        dataPointTimer = nil
    }

    /// - Parameter now: 同一個 tick 內所有時間戳（模擬定位、控制器 tick、資料點）共用此值
    private func appendDataPoint(now: Date) {
        // 龍舟沿用既有行為（原始 heartRate）；跑步 / 公路車只寫入有效心率，斷線殘留值記為 0
        var pointHeartRate = heartRate
        var pointCadence   = cadence
        var pointPower: Int? = nil
        var pointRouteMatched: Double? = nil
        if cyclingSession.isActive {
            #if targetEnvironment(simulator)
            if !cyclingSession.isPaused { injectSimulatedFix(now: now, stepMeters: 8.33) }   // ≈ 30 km/h
            #endif
            let input = cyclingTickInput(now: now)
            if effectiveGPSSpeedKmh != input.gpsSpeedKmh { effectiveGPSSpeedKmh = input.gpsSpeedKmh }
            let wasPaused = cyclingSession.isPaused
            cyclingSession.tick(now: now, input: input)
            // tick 內自動恢復：比照手動繼續，爬升累計不跨暫停
            if wasPaused && !cyclingSession.isPaused { previousLocation = nil }
            mirrorCyclingStats()
            if cyclingSession.isPaused { return }
            pointHeartRate = input.heartRateBpm ?? 0
            // 踏頻只寫入本秒選定的單一來源（CSC 或功率計）
            pointCadence   = input.cadence?.rpm ?? 0
            pointPower     = input.powerWatts
        } else if runningSession.isActive {
            #if targetEnvironment(simulator)
            if !runningSession.isPaused { injectSimulatedFix(now: now, stepMeters: 3.39) }   // ≈ 4:55/km
            #endif
            let cadenceValue: Double? = cadenceManager.connectionState.isConnected && cadence > 0
                ? Double(cadence) : nil
            let runHeartRate = validHeartRate(now: now)
            pointHeartRate = runHeartRate ?? 0
            // 心率統計只在控制器「移動中」累計；暫停期間不累計
            runningSession.tick(now: now, heartRateBpm: runHeartRate, cadenceSpm: cadenceValue)
            mirrorRunningStats()
            // 暫停期間亦節流更新 Live Activity（例如心率變動），故於 paused early return 前呼叫
            runningLiveActivity.update(
                snapshot: runningLiveActivitySnapshot(heartRate: runHeartRate),
                now: now,
                force: false
            )
            // 暫停期間不寫入資料點
            if runningSession.isPaused { return }
            // 路線投影 Shadow（只記錄；無路線為 nil）
            pointRouteMatched = runningSession.routeShadowDistanceMeters
        }

        let loc = lastKnownLocation
        let point = PendingDataPoint(
            timestamp:      now,
            speedKmh:       speed,   // already 0.0 when GPS speed < 0 (see processLocation)
            cadenceSpm:     pointCadence,
            heartRateBpm:   pointHeartRate,
            latitude:       loc?.coordinate.latitude  ?? 0,
            longitude:      loc?.coordinate.longitude ?? 0,
            altitudeMeters: loc?.altitude             ?? 0,
            powerWatts:     pointPower,
            routeMatchedDistanceMeters: pointRouteMatched
        )
        pendingDataPoints.append(point)
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        #if !targetEnvironment(simulator)
        // 跑步 / 公路車：iOS 於背景 / 喚醒時可能一次送達多筆定位，需依序全部輸入距離管線，
        // 只取最後一筆會漏掉中間轉彎的距離並被誤判為短中斷。龍舟維持既有「只取最後一筆」行為。
        let batch = Self.locationsToProcess(locations, isRunning: isRiding && isFilteredSessionActive)
        let now = Date()
        for location in batch { processLocation(location, now: now) }
        #endif
    }

    /// 一次送達多筆定位時要處理哪些（純函式，可單元測試）：跑步依序全部；龍舟只取最後一筆（既有行為）
    static func locationsToProcess<T>(_ locations: [T], isRunning: Bool) -> [T] {
        if isRunning { return locations }
        return locations.last.map { [$0] } ?? []
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingLocation()
            enableBackgroundUpdatesIfPossible()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("LocationManager error: \(error.localizedDescription)")
    }

    // MARK: - Core location processing (shared by real GPS and simulator mock)

    /// - Parameter now: 呼叫端時間（模擬器跑步由 1Hz tick 傳入，與資料點 / tick 共用同一時間戳）
    private func processLocation(_ location: CLLocation, now: Date = Date()) {
        // 跑步 / 公路車中：開始前的快取定位或過舊定位一律不採用（含即時速度與資料點座標）
        if isRiding && isFilteredSessionActive {
            guard RunFixFreshness.isFresh(fixTimestamp: location.timestamp,
                                          now: now,
                                          notBefore: sessionFixNotBefore) else { return }
        }

        lastKnownLocation = location
        // 暫停中亦更新（公路車暫停時 processCyclingLocation 直接 return，但自動恢復仍需速度樣本）
        lastGPSSpeedSample = GPSSpeedSample(speedMps: location.speed,
                                            horizontalAccuracy: location.horizontalAccuracy,
                                            timestamp: location.timestamp)
        if cyclingSession.isActive {
            let effective = effectiveGPSSpeed(now: now)
            if effectiveGPSSpeedKmh != effective { effectiveGPSSpeedKmh = effective }
        }
        let rawSpeed = location.speed
        let kmh = rawSpeed >= 0 ? rawSpeed * 3.6 : 0   // Task 2.4: speed < 0 → 0.0
        speed = kmh
        heading = location.course  // -1 when unavailable

        // (功率計算已移除，改以心率為訓練指標)

        // Refresh CWA weather at most once every 10 minutes
        if lastWeatherFetch == nil || now.timeIntervalSince(lastWeatherFetch!) > 600 {
            lastWeatherFetch = now
            fetchWeather(location)
        }

        guard isRiding else { return }

        if runningSession.isActive {
            processRunningLocation(location, now: now)
            return
        }
        if cyclingSession.isActive {
            processCyclingLocation(location, now: now)
            return
        }

        // ── 以下為龍舟路徑（維持既有行為）──
        routeCoordinates.append(location.coordinate)

        if let prev = previousLocation {
            let delta = location.distance(from: prev)
            totalDistance += delta
            let gain = location.altitude - prev.altitude
            if gain > 0 { totalElevationGain += gain }
        }
        previousLocation = location

        speedHistory.append(kmh)
        if kmh > maxSpeed { maxSpeed = kmh }
        averageSpeed = speedHistory.reduce(0, +) / Double(speedHistory.count)

        // Track HR history
        if heartRate > 0 {
            heartRateHistory.append(heartRate)
            if heartRate > maxHeartRate { maxHeartRate = heartRate }
            averageHeartRate = heartRateHistory.reduce(0, +) / heartRateHistory.count
        }
    }

    /// 跑步定位：只依 DistancePipeline 的判定記錄軌跡與爬升；距離 / 極速由控制器累計。
    /// 暫停中不輸入（控制器亦會拒收）。
    private func processRunningLocation(_ location: CLLocation, now: Date) {
        guard !runningSession.isPaused else { return }
        let fix = DistanceFix(timestamp:          location.timestamp,
                              latitude:           location.coordinate.latitude,
                              longitude:          location.coordinate.longitude,
                              horizontalAccuracy: location.horizontalAccuracy,
                              speedMps:           location.speed)
        // 航向僅供路線投影 Shadow；course / courseAccuracy < 0 由引擎判為無效
        let course = RouteCourse(degrees: location.course, accuracyDegrees: location.courseAccuracy)
        guard let outcome = runningSession.ingest(fix: fix, course: course, now: now) else { return }

        switch outcome {
        case .accepted:
            if let prev = previousLocation {
                let gain = location.altitude - prev.altitude
                if gain > 0 { totalElevationGain += gain }
            }
            previousLocation = location
            routeCoordinates.append(location.coordinate)
        case .referenceSet, .gpsGap, .shortGapNotInterpolated:
            // 新參考點：記入軌跡，但爬升不跨缺口累計
            previousLocation = location
            routeCoordinates.append(location.coordinate)
        case .rejectedInvalidCoordinate, .rejectedAccuracy, .rejectedTimestamp,
             .rejectedOutlier, .rejectedStationary:
            break
        }
        mirrorRunningStats()
    }

    /// 公路車定位：同跑步，依 DistancePipeline（roadCycling 跳點上限）判定記錄軌跡與爬升
    private func processCyclingLocation(_ location: CLLocation, now: Date) {
        guard !cyclingSession.isPaused else { return }
        let fix = DistanceFix(timestamp:          location.timestamp,
                              latitude:           location.coordinate.latitude,
                              longitude:          location.coordinate.longitude,
                              horizontalAccuracy: location.horizontalAccuracy,
                              speedMps:           location.speed)
        guard let outcome = cyclingSession.ingest(fix: fix, now: now) else { return }

        switch outcome {
        case .accepted:
            if let prev = previousLocation {
                let gain = location.altitude - prev.altitude
                if gain > 0 { totalElevationGain += gain }
            }
            previousLocation = location
            routeCoordinates.append(location.coordinate)
        case .referenceSet, .gpsGap, .shortGapNotInterpolated:
            previousLocation = location
            routeCoordinates.append(location.coordinate)
        case .rejectedInvalidCoordinate, .rejectedAccuracy, .rejectedTimestamp,
             .rejectedOutlier, .rejectedStationary:
            break
        }
        mirrorCyclingStats()
    }

    // MARK: - Simulator: inject 碧潭 mock location

    #if targetEnvironment(simulator)
    /// 碧潭 (Bitan), 新店區, 新北市 — used as the default dev location.
    private static let bitanCoordinate = CLLocationCoordinate2D(
        latitude:  24.9603,
        longitude: 121.5399
    )

    private func injectBitanLocation() {
        let mock = CLLocation(
            coordinate:         Self.bitanCoordinate,
            altitude:           12,
            horizontalAccuracy: 5,
            verticalAccuracy:   5,
            course:             0,      // heading north
            speed:              0,
            timestamp:          Date()
        )
        // Trigger weather fetch immediately on launch
        fetchWeather(mock)
    }

    /// Call from preview / debug UI to simulate active paddling at Bitan.
    func simulatePaddling(speedKmh: Double = 8.0, courseAngle: Double = 45) {
        let mock = CLLocation(
            coordinate:         Self.bitanCoordinate,
            altitude:           12,
            horizontalAccuracy: 5,
            verticalAccuracy:   5,
            course:             courseAngle,
            speed:              speedKmh / 3.6,
            timestamp:          Date()
        )
        processLocation(mock)
    }

    /// 模擬器跑步 / 騎乘：每秒向北前進 stepMeters（跑步 3.39 m ≈ 4:55/km；騎乘 8.33 m ≈ 30 km/h）
    private func injectSimulatedFix(now: Date, stepMeters: Double) {
        guard var coord = simulatedRunCoordinate else { return }
        coord.latitude += stepMeters / 111_195.0
        simulatedRunCoordinate = coord
        let mock = CLLocation(
            coordinate:         coord,
            altitude:           12,
            horizontalAccuracy: 5,
            verticalAccuracy:   5,
            course:             0,
            speed:              stepMeters,
            timestamp:          now
        )
        processLocation(mock, now: now)
    }
    #endif

    // MARK: - Weather announcement coordinate (read-only)

    /// 首頁天氣公告用的唯讀座標（主執行緒呼叫；不觸發任何授權請求）：
    /// 最後處理的定位 → CLLocationManager 快取定位；模擬器皆無時退回碧潭預設座標。
    /// 是否已授權由呼叫端以 `authorizationStatus` 判斷。
    var currentCoordinateForWeather: CLLocationCoordinate2D? {
        if let location = lastKnownLocation { return location.coordinate }
        if let location = manager.location { return location.coordinate }
        #if targetEnvironment(simulator)
        return Self.bitanCoordinate
        #else
        return nil
        #endif
    }

    // MARK: - Weather (CWA — nearest station)

    private func fetchWeather(_ location: CLLocation) {
        let lat = location.coordinate.latitude
        let lon = location.coordinate.longitude
        Task {
            do {
                let wx = try await WeatherService.shared.fetchNearest(latitude: lat, longitude: lon)
                await MainActor.run { self.stationWeather = wx }
            } catch {
                print("WeatherService error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Background location guard

    private func enableBackgroundUpdatesIfPossible() {
        guard manager.authorizationStatus == .authorizedAlways else { return }
        let modes = Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String]
        guard modes?.contains("location") == true else { return }
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
    }
}
