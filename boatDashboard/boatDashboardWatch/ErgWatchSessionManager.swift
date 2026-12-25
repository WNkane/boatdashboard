import Foundation
import Combine
import CoreMotion
import HealthKit
import WatchConnectivity
import WatchKit

// MARK: - 室內測功儀：手錶感測與同步管理器（watchOS 10+）
//
// 職責：
// 1. CoreMotion（50Hz CMDeviceMotion）：取 userAcceleration + rotationRate，以 sample.timestamp
//    餵入共用純邏輯 ErgStrokeDetector（左右手鏡像不變）。
// 2. HealthKit（HKWorkoutSession + HKLiveWorkoutBuilder，.paddleSports / .indoor）：
//    申請寫入體能訓練與讀取心率，透過 builder delegate 接收即時心率並維持背景感測。
//    HealthKit 不可用、未授權或啟動失敗時僅顯示提示，絕不阻斷動作計槳。
// 3. WatchConnectivity（WCSession）：
//    - 接收手機 ErgWatchCommandMessage（start / pause / resume / stop / setSensitivity / setWrist），
//      過濾場次不符的 pause/resume/stop 與早於目前場次開始的 start。
//    - 回傳 ErgWatchUpdateMessage：每槳節流最小 0.5 秒，其餘每秒定期更新；
//      不可達改用 applicationContext，結束時送最終狀態加 transferUserInfo，恢復可達立即補送。

/// 手錶場次狀態
enum ErgWatchSessionState: Equatable {
    case idle
    case running
    case paused
}

@MainActor
final class ErgWatchSessionManager: NSObject, ObservableObject {

    // MARK: Constants

    /// CoreMotion 取樣率（50Hz）
    static let motionSampleIntervalSec: TimeInterval = 1.0 / 50.0
    /// 觸發新槳時送出更新的最小間隔（秒）
    static let minStrokeSendIntervalSec: TimeInterval = 0.5
    /// 無新槳時的定期回傳間隔（秒）
    static let periodicSendIntervalSec: TimeInterval = 1.0
    /// 定期更新 elapsedSec / SPM 過期 / 節流補送的計時器間隔（秒）
    static let tickIntervalSec: TimeInterval = 0.5
    /// applicationContext 內過舊的 start 指令忽略門檻（秒）
    static let staleContextStartSec: TimeInterval = 60.0

    private static let sensitivityDefaultsKey = "ergWatchSensitivity_v1"
    private static let wristDefaultsKey       = "ergWatchWrist_v1"
    private static let paddleSideDefaultsKey  = "ergWatchPaddleSide_v1"

    // MARK: Published State

    @Published private(set) var state: ErgWatchSessionState = .idle
    @Published private(set) var sessionID: UUID? = nil
    @Published private(set) var strokeCount: Int = 0
    @Published private(set) var currentSPM: Double? = nil
    @Published private(set) var heartRateBpm: Int? = nil
    @Published private(set) var elapsedSec: Double = 0
    @Published private(set) var isSessionActivated: Bool = false
    @Published private(set) var isPhoneReachable: Bool = false
    @Published private(set) var motionWarning: String? = nil
    @Published private(set) var healthKitWarning: String? = nil

    @Published var sensitivity: ErgSensitivity {
        didSet {
            guard sensitivity != oldValue else { return }
            UserDefaults.standard.set(sensitivity.rawValue, forKey: Self.sensitivityDefaultsKey)
            detector.setSensitivity(sensitivity)
        }
    }

    @Published var wrist: ErgWristSide {
        didSet {
            guard wrist != oldValue else { return }
            UserDefaults.standard.set(wrist.rawValue, forKey: Self.wristDefaultsKey)
            applyCalibration()
        }
    }

    @Published var paddleSide: ErgPaddleSide {
        didSet {
            guard paddleSide != oldValue else { return }
            UserDefaults.standard.set(paddleSide.rawValue, forKey: Self.paddleSideDefaultsKey)
            applyCalibration()
        }
    }

    /// 配戴手腕 × 槳側組合（顯示與偵測校準共用）
    var calibration: ErgStrokeCalibration {
        ErgStrokeCalibration(wrist: wrist, paddleSide: paddleSide)
    }

    private func applyCalibration() {
        detector.setCalibration(calibration)
    }

    // MARK: Private Properties

    private var detector: ErgStrokeDetector
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.boatDashboard.ergWatch.motion"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()

    private let healthStore = HKHealthStore()
    private var workoutSession: HKWorkoutSession?
    private var workoutBuilder: HKLiveWorkoutBuilder?
    private var didRequestInitialHealthAuth = false

    private var tickTimer: Timer?
    private var didActivateWCSession = false

    /// 目前場次開始時間（供過濾 sentAt 早於目前場次開始的過期 start 指令）
    private var sessionStartedAt: Date?
    /// 累計進行秒數（不含暫停）
    private var accumulatedActiveSec: Double = 0
    /// 本段進行開始時間（暫停或待機為 nil）
    private var segmentStartDate: Date?

    /// 最近一筆動作樣本時間戳與對應系統時間（供停划過期推算，與 sample.timestamp 同時基）
    private var lastMotionTimestamp: Double?
    private var lastMotionWallDate: Date?

    /// 傳輸節流狀態
    private var lastUpdateSentAt: Date?
    private var pendingStrokeSend = false

    /// 已結束場次集合（防止舊 applicationContext 重複開啟已結束場次）
    private var endedSessionIDs: Set<UUID> = []

    // MARK: Init

    override init() {
        let savedSensitivity = UserDefaults.standard.string(forKey: Self.sensitivityDefaultsKey)
            .flatMap(ErgSensitivity.init(rawValue:)) ?? .medium
        let savedWrist = UserDefaults.standard.string(forKey: Self.wristDefaultsKey)
            .flatMap(ErgWristSide.init(rawValue:)) ?? .left
        let savedPaddleSide = UserDefaults.standard.string(forKey: Self.paddleSideDefaultsKey)
            .flatMap(ErgPaddleSide.init(rawValue:)) ?? .left
        self.sensitivity = savedSensitivity
        self.wrist = savedWrist
        self.paddleSide = savedPaddleSide
        self.detector = ErgStrokeDetector(
            sensitivity: savedSensitivity,
            calibration: ErgStrokeCalibration(wrist: savedWrist, paddleSide: savedPaddleSide))
        super.init()
    }

    // MARK: Lifecycle

    /// 啟用 WCSession 並預先請求 HealthKit 權限（可重複呼叫）
    func activate() {
        activateWCSessionIfNeeded()
        requestHealthKitAuthorizationIfNeeded()
    }

    // MARK: User / Remote Session Actions

    /// 手錶端手動開始（獨立開始自產 sessionID）
    func startStandalone() {
        guard state == .idle else { return }
        startSession(sessionID: nil, remoteSentAt: nil)
    }

    /// 暫停：停止 CoreMotion、暫停 HKWorkoutSession、通知手機
    func pauseSession() {
        guard state == .running else { return }
        let now = Date()
        let activeSec = currentElapsedSec(at: now)
        accumulatedActiveSec = activeSec
        segmentStartDate = nil
        elapsedSec = activeSec
        state = .paused
        currentSPM = nil

        stopMotionUpdates()
        stopTickTimer()
        workoutSession?.pause()
        WKInterfaceDevice.current().play(.click)

        sendUpdate(isFinal: false, now: now)
    }

    /// 繼續：重置偵測器濾波保留計數與主軸、重啟 CoreMotion、恢復 HKWorkoutSession
    func resumeSession() {
        guard state == .paused else { return }
        let now = Date()
        segmentStartDate = now
        state = .running
        detector.rearm()
        lastMotionTimestamp = nil
        lastMotionWallDate = nil

        startMotionUpdates()
        startTickTimer()
        workoutSession?.resume()
        WKInterfaceDevice.current().play(.start)

        sendUpdate(isFinal: false, now: now)
    }

    /// 結束場次：停止感測與體能訓練，並傳送最終封包 + transferUserInfo
    func stopSession() {
        guard state == .running || state == .paused, let activeID = sessionID else { return }
        let now = Date()
        let finalElapsed = currentElapsedSec(at: now)
        elapsedSec = finalElapsed
        accumulatedActiveSec = finalElapsed
        segmentStartDate = nil

        stopMotionUpdates()
        stopTickTimer()
        endWorkout(endDate: now)

        sendUpdate(isFinal: true,
                   overrideSessionID: activeID,
                   overrideIsRunning: false,
                   overrideElapsedSec: finalElapsed,
                   now: now)

        endedSessionIDs.insert(activeID)
        if endedSessionIDs.count > 32 {
            endedSessionIDs.removeFirst()
        }

        state = .idle
        sessionID = nil
        sessionStartedAt = nil
        currentSPM = nil
        lastMotionTimestamp = nil
        lastMotionWallDate = nil
        pendingStrokeSend = false
        WKInterfaceDevice.current().play(.stop)
    }

    // MARK: Internal Session Start

    private func startSession(sessionID explicitID: UUID?, remoteSentAt: Date?) {
        if state != .idle {
            stopSession()
        }

        let now = Date()
        let newID = explicitID ?? UUID()

        detector.reset()
        detector.setSensitivity(sensitivity)
        applyCalibration()

        sessionID = newID
        // 若由手機遠端啟動，取 now 與 sentAt 較晚者作為錨點，確保更早的舊 start 指令必被忽略
        sessionStartedAt = remoteSentAt.map { max(now, $0) } ?? now
        accumulatedActiveSec = 0
        segmentStartDate = now
        elapsedSec = 0
        strokeCount = 0
        currentSPM = nil
        heartRateBpm = nil
        motionWarning = nil
        lastMotionTimestamp = nil
        lastMotionWallDate = nil
        lastUpdateSentAt = nil
        pendingStrokeSend = false
        state = .running

        // CoreMotion 立即啟動，不受 HealthKit 結果阻塞
        startMotionUpdates()
        startTickTimer()
        startWorkoutIfPossible(for: newID, startDate: now)
        WKInterfaceDevice.current().play(.start)

        sendUpdate(isFinal: false, now: now)
    }

    private func currentElapsedSec(at now: Date) -> Double {
        guard state == .running, let start = segmentStartDate else {
            return accumulatedActiveSec
        }
        return accumulatedActiveSec + max(0, now.timeIntervalSince(start))
    }

    // MARK: CoreMotion (50Hz)

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else {
            motionWarning = "此裝置不支援動作感測"
            return
        }
        motionWarning = nil
        motionManager.stopDeviceMotionUpdates()
        motionManager.deviceMotionUpdateInterval = Self.motionSampleIntervalSec
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, error in
            if let error {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.motionWarning = "動作感測異常：\(message)"
                    }
                }
                return
            }
            guard let motion else { return }
            let sample = ErgMotionSample(
                t: motion.timestamp,
                ax: motion.userAcceleration.x,
                ay: motion.userAcceleration.y,
                az: motion.userAcceleration.z,
                gx: motion.rotationRate.x,
                gy: motion.rotationRate.y,
                gz: motion.rotationRate.z
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleMotionSample(sample)
                }
            }
        }
    }

    private func stopMotionUpdates() {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }

    private func handleMotionSample(_ sample: ErgMotionSample) {
        guard state == .running else { return }
        let now = Date()
        lastMotionTimestamp = sample.t
        lastMotionWallDate = now

        let triggered = detector.ingest(sample)
        let latestSPM = detector.currentSPM(at: sample.t)

        if triggered {
            strokeCount = detector.strokeCount
            currentSPM = latestSPM
            let sinceLast = lastUpdateSentAt.map { now.timeIntervalSince($0) } ?? .infinity
            if sinceLast >= Self.minStrokeSendIntervalSec {
                sendUpdate(isFinal: false, now: now)
            } else {
                pendingStrokeSend = true
            }
        } else if currentSPM != nil && latestSPM == nil {
            // 停划超時，及時清除畫面上過期槳頻
            currentSPM = nil
        }
    }

    // MARK: Tick Timer

    private func startTickTimer() {
        stopTickTimer()
        let timer = Timer(timeInterval: Self.tickIntervalSec, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTickTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func handleTick() {
        guard state == .running else { return }
        let now = Date()
        elapsedSec = currentElapsedSec(at: now)

        if let lastT = lastMotionTimestamp, let lastWall = lastMotionWallDate {
            let estimatedT = lastT + max(0, now.timeIntervalSince(lastWall))
            let latestSPM = detector.currentSPM(at: estimatedT)
            if latestSPM == nil && currentSPM != nil {
                currentSPM = nil
            }
        }

        let sinceLast = lastUpdateSentAt.map { now.timeIntervalSince($0) } ?? .infinity
        if pendingStrokeSend && sinceLast >= Self.minStrokeSendIntervalSec {
            sendUpdate(isFinal: false, now: now)
        } else if sinceLast >= Self.periodicSendIntervalSec {
            sendUpdate(isFinal: false, now: now)
        }
    }

    // MARK: HealthKit (HKWorkoutSession + HKLiveWorkoutBuilder)

    private func requestHealthKitAuthorizationIfNeeded() {
        guard !didRequestInitialHealthAuth else { return }
        didRequestInitialHealthAuth = true
        guard HKHealthStore.isHealthDataAvailable(),
              let heartRateType = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            return
        }
        let typesToShare: Set<HKSampleType> = [HKObjectType.workoutType()]
        let typesToRead: Set<HKObjectType> = [heartRateType]
        healthStore.requestAuthorization(toShare: typesToShare, read: typesToRead) { [weak self] success, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !success || error != nil {
                        self?.healthKitWarning = "HealthKit 未授權，僅計槳"
                    } else {
                        self?.healthKitWarning = nil
                    }
                }
            }
        }
    }

    /// 啟動室內划槳體能訓練階段以取得即時心率與背景運作；任何失敗都不中斷動作偵測
    private func startWorkoutIfPossible(for targetSessionID: UUID, startDate: Date) {
        guard HKHealthStore.isHealthDataAvailable(),
              let heartRateType = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            healthKitWarning = "無法使用 HealthKit，僅計槳"
            return
        }
        let typesToShare: Set<HKSampleType> = [HKObjectType.workoutType()]
        let typesToRead: Set<HKObjectType> = [heartRateType]

        healthStore.requestAuthorization(toShare: typesToShare, read: typesToRead) { [weak self] success, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard self.state != .idle, self.sessionID == targetSessionID else { return }
                    guard success, error == nil else {
                        self.healthKitWarning = "HealthKit 未授權，僅計槳"
                        return
                    }
                    self.beginWorkoutSession(startDate: startDate)
                }
            }
        }
    }

    private func beginWorkoutSession(startDate: Date) {
        let config = HKWorkoutConfiguration()
        config.activityType = .paddleSports
        config.locationType = .indoor

        do {
            let session = try HKWorkoutSession(healthStore: healthStore, configuration: config)
            let builder = session.associatedWorkoutBuilder()
            builder.dataSource = HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: config)
            session.delegate = self
            builder.delegate = self

            workoutSession = session
            workoutBuilder = builder
            healthKitWarning = nil

            session.startActivity(with: startDate)
            if state == .paused {
                session.pause()
            }
            builder.beginCollection(withStart: startDate) { [weak self] success, error in
                if !success || error != nil {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.healthKitWarning = "心率採集啟動失敗，持續計槳"
                        }
                    }
                }
            }
        } catch {
            healthKitWarning = "體能訓練啟動失敗，僅計槳"
        }
    }

    private func endWorkout(endDate: Date) {
        let session = workoutSession
        let builder = workoutBuilder
        workoutSession = nil
        workoutBuilder = nil

        session?.end()
        builder?.endCollection(withEnd: endDate) { _, _ in
            builder?.finishWorkout { _, _ in }
        }
    }

    // MARK: WatchConnectivity

    private func activateWCSessionIfNeeded() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        if session.activationState == .activated {
            refreshWCState(from: session)
            if !didActivateWCSession {
                didActivateWCSession = true
                let context = session.receivedApplicationContext
                if !context.isEmpty {
                    handleIncomingCommand(context, fromContext: true)
                }
            }
            return
        }
        guard !didActivateWCSession else { return }
        didActivateWCSession = true
        session.activate()
    }

    private func refreshWCState(from session: WCSession) {
        let activated = session.activationState == .activated
        let reachable = activated && session.isReachable
        let wasReachable = isPhoneReachable

        isSessionActivated = activated
        isPhoneReachable = reachable

        // 恢復可達且有進行中 / 暫停中場次時立即補送最新狀態
        if reachable && !wasReachable && (state == .running || state == .paused) {
            sendUpdate(isFinal: false)
        }
    }

    private func sendUpdate(isFinal: Bool,
                            overrideSessionID: UUID? = nil,
                            overrideIsRunning: Bool? = nil,
                            overrideElapsedSec: Double? = nil,
                            now: Date = Date()) {
        guard let targetID = overrideSessionID ?? sessionID else { return }
        let running = overrideIsRunning ?? (state == .running)
        let elapsed = overrideElapsedSec ?? currentElapsedSec(at: now)
        let msg = ErgWatchUpdateMessage(
            sessionID: targetID,
            strokeCount: strokeCount,
            spm: running ? currentSPM : nil,
            heartRateBpm: heartRateBpm,
            elapsedSec: elapsed,
            isRunning: running,
            sentAt: now
        )
        let payload = msg.dictionary()
        guard !payload.isEmpty else { return }

        lastUpdateSentAt = now
        pendingStrokeSend = false

        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        if isFinal {
            if session.isReachable {
                session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
            }
            try? session.updateApplicationContext(payload)
            // 保證送達最終槳數與停止狀態（即使結束當下暫時斷線）
            session.transferUserInfo(payload)
        } else if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { _ in
                try? WCSession.default.updateApplicationContext(payload)
            }
        } else {
            try? session.updateApplicationContext(payload)
        }
    }

    /// 處理來自手機的指令（含過期與場次不符過濾）
    private func handleIncomingCommand(_ dictionary: [String: Any], fromContext: Bool) {
        guard let cmd = ErgWatchCommandMessage(dictionary: dictionary),
              let kind = cmd.commandKind else { return }

        let now = Date()

        switch kind {
        case .start:
            // applicationContext 僅保存最後狀態，過舊的 start 不自動開場
            if fromContext, now.timeIntervalSince(cmd.sentAt) > Self.staleContextStartSec {
                return
            }
            if let cmdID = cmd.sessionID, endedSessionIDs.contains(cmdID) {
                return
            }
            if state != .idle {
                if let cmdID = cmd.sessionID, cmdID == sessionID {
                    // 同一場次的重複 start 指令：同步參數即可
                    if let s = cmd.sensitivity { sensitivity = s }
                    if let w = cmd.wrist { wrist = w }
                    if let side = cmd.paddleSide { paddleSide = side }
                    return
                }
                if let startedAt = sessionStartedAt, cmd.sentAt < startedAt {
                    // 早於目前場次開始的過期 start 指令直接忽略
                    return
                }
            }
            if let s = cmd.sensitivity { sensitivity = s }
            if let w = cmd.wrist { wrist = w }
            if let side = cmd.paddleSide { paddleSide = side }
            startSession(sessionID: cmd.sessionID, remoteSentAt: cmd.sentAt)

        case .pause:
            guard state == .running,
                  let activeID = sessionID,
                  let cmdID = cmd.sessionID,
                  cmdID == activeID else { return }
            pauseSession()

        case .resume:
            guard state == .paused,
                  let activeID = sessionID,
                  let cmdID = cmd.sessionID,
                  cmdID == activeID else { return }
            resumeSession()

        case .stop:
            guard state != .idle,
                  let activeID = sessionID,
                  let cmdID = cmd.sessionID,
                  cmdID == activeID else { return }
            stopSession()

        case .setSensitivity:
            if state != .idle, let cmdID = cmd.sessionID, let activeID = sessionID, cmdID != activeID {
                return
            }
            if let s = cmd.sensitivity {
                sensitivity = s
            }

        case .setWrist:
            if state != .idle, let cmdID = cmd.sessionID, let activeID = sessionID, cmdID != activeID {
                return
            }
            if let w = cmd.wrist {
                wrist = w
            }

        case .setPaddleSide:
            if state != .idle, let cmdID = cmd.sessionID, let activeID = sessionID, cmdID != activeID {
                return
            }
            if let side = cmd.paddleSide {
                paddleSide = side
            }
        }
    }
}

// MARK: - WCSessionDelegate（watchOS 不含 sessionDidBecomeInactive / sessionDidDeactivate）

extension ErgWatchSessionManager: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let context = (activationState == .activated) ? session.receivedApplicationContext : [:]
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if activationState != .activated {
                    self.didActivateWCSession = false
                }
                self.refreshWCState(from: session)
                if !context.isEmpty {
                    self.handleIncomingCommand(context, fromContext: true)
                }
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.refreshWCState(from: session)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.handleIncomingCommand(message, fromContext: false)
            }
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.handleIncomingCommand(message, fromContext: false)
            }
        }
        replyHandler([:])
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String: Any]) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.handleIncomingCommand(applicationContext, fromContext: true)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.handleIncomingCommand(userInfo, fromContext: false)
            }
        }
    }
}

// MARK: - HKWorkoutSessionDelegate

extension ErgWatchSessionManager: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {
        // 場次狀態由 ErgWatchSessionManager 主導，此處不額外覆寫
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didFailWithError error: Error) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.workoutSession === workoutSession else { return }
                self.workoutSession = nil
                self.workoutBuilder = nil
                self.healthKitWarning = "體能訓練中斷，持續計槳"
            }
        }
    }
}

// MARK: - HKLiveWorkoutBuilderDelegate

extension ErgWatchSessionManager: HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder,
                                    didCollectDataOf collectedTypes: Set<HKSampleType>) {
        guard let heartRateType = HKQuantityType.quantityType(forIdentifier: .heartRate),
              collectedTypes.contains(heartRateType),
              let statistics = workoutBuilder.statistics(for: heartRateType) else {
            return
        }
        let unit = HKUnit.count().unitDivided(by: HKUnit.minute())
        guard let value = statistics.mostRecentQuantity()?.doubleValue(for: unit),
              value.isFinite, value > 0 else {
            return
        }
        let bpm = Int(value.rounded())
        guard ErgWatchProtocol.validHeartRateRange.contains(bpm) else { return }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.state != .idle else { return }
                if self.heartRateBpm != bpm {
                    self.heartRateBpm = bpm
                }
            }
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        // 不需額外處理體能訓練事件
    }
}
