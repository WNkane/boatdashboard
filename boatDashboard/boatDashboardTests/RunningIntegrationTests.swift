import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private func makeDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "RunningIntegrationTests.\(name)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 以 3 m/s 向北前進的 1Hz 定位序列驅動控制器
private struct RunDriver {
    static let stepMeters = 3.0
    let t0: Date
    var lat = 25.0
    let lon = 121.5
    var second = 0

    init(t0: Date) { self.t0 = t0 }

    mutating func step(_ c: RunningSessionController, heartRate: Int? = nil) {
        second += 1
        lat += Self.stepMeters / 111_195.08
        let now = t0.addingTimeInterval(Double(second))
        c.ingest(fix: DistanceFix(timestamp: now, latitude: lat, longitude: lon,
                                  horizontalAccuracy: 5, speedMps: Self.stepMeters), now: now)
        c.tick(now: now, heartRateBpm: heartRate, cadenceSpm: nil)
    }

    var now: Date { t0.addingTimeInterval(Double(second)) }
}

// MARK: - Announcement Text

final class RunningAnnouncementTextTests: XCTestCase {

    func test_actionsPhrase_joinsWithEnumerationCommaAndConjunction() {
        XCTAssertEqual(RunningAnnouncementText.actionsPhrase([]), "")
        XCTAssertEqual(RunningAnnouncementText.actionsPhrase([.water]), "補水")
        XCTAssertEqual(RunningAnnouncementText.actionsPhrase([.gel, .water]), "吃能量膠並補水")
        XCTAssertEqual(RunningAnnouncementText.actionsPhrase([.gel, .water, .salt]), "吃能量膠、補水並補充鹽錠")
    }

    func test_preAlert_normal_includesDistanceStationAndActions() {
        let s = AidStation(name: "10公里水站", distanceMeters: 10_000, actions: [.gel, .water, .salt])
        XCTAssertEqual(RunningAnnouncementText.preAlert(station: s, remainMeters: 200, kind: .normal),
                       "前方200公尺，10公里水站，請吃能量膠、補水並補充鹽錠")
    }

    func test_preAlert_catchUp_roundsRemainToTenMeters() {
        let s = AidStation(name: "5公里水站", distanceMeters: 5_000, actions: [.water])
        XCTAssertEqual(RunningAnnouncementText.preAlert(station: s, remainMeters: 147, kind: .catchUp),
                       "前方150公尺，5公里水站，請補水")
    }

    func test_preAlert_reminder_isShort() {
        let s = AidStation(name: "5公里水站", distanceMeters: 5_000, actions: [.water])
        XCTAssertEqual(RunningAnnouncementText.preAlert(station: s, remainMeters: 120, kind: .reminder),
                       "前方約120公尺水站")
    }

    func test_arrival_and_kmSplit_and_highHR() {
        let s = AidStation(name: "x", distanceMeters: 1, actions: [.gel, .water])
        XCTAssertEqual(RunningAnnouncementText.arrival(station: s), "即將抵達水站，請吃能量膠並補水")
        XCTAssertEqual(RunningAnnouncementText.text(for: .kmSplit(km: 5, splitSec: 298, totalSec: 1500)),
                       "第5公里，本公里4分58秒，總時間25分")
        XCTAssertEqual(RunningAnnouncementText.text(for: .highHeartRate(bpm: 181)), "心率過高，目前181，請放慢配速")
    }

    func test_kmSplit_withoutReliableSplit_onlyAnnouncesTotal() {
        XCTAssertEqual(RunningAnnouncementText.text(for: .kmSplit(km: 3, splitSec: nil, totalSec: 900)),
                       "第3公里，總時間15分")
    }

    func test_priority_alertsAreHigh_splitIsLow() {
        let s = AidStation(name: "x", distanceMeters: 1, actions: [.water])
        XCTAssertEqual(RunningAnnouncement.highHeartRate(bpm: 180).priority, .high)
        XCTAssertEqual(RunningAnnouncement.aidPreAlert(station: s, remainMeters: 200, kind: .normal).priority, .high)
        XCTAssertEqual(RunningAnnouncement.aidArrival(station: s).priority, .high)
        XCTAssertEqual(RunningAnnouncement.kmSplit(km: 1, splitSec: 300, totalSec: 300).priority, .low)
    }
}

// MARK: - Settings / Template / Format

final class RunningSettingsTests: XCTestCase {

    func test_defaults_dragonBoatModeAndThreshold175() {
        let store = SportSettingsStore(defaults: makeDefaults())
        XCTAssertEqual(store.sportMode, .dragonBoat)
        XCTAssertEqual(store.running.highHRThresholdBpm, 175)
        XCTAssertTrue(store.running.kmSplitAnnouncementEnabled)
        XCTAssertNil(store.running.selectedFuelingPlanID)
    }

    func test_select_persists_andRejectsActiveSession_roadCyclingSelectable() {
        let d = makeDefaults()
        let store = SportSettingsStore(defaults: d)
        XCTAssertFalse(store.select(.running, isSessionActive: true))
        XCTAssertEqual(store.sportMode, .dragonBoat)
        XCTAssertTrue(store.select(.running, isSessionActive: false))
        XCTAssertEqual(SportSettingsStore(defaults: d).sportMode, .running)
        // 公路車已開放；運動中仍鎖定
        XCTAssertFalse(store.select(.roadCycling, isSessionActive: true))
        XCTAssertEqual(store.sportMode, .running)
        XCTAssertTrue(store.select(.roadCycling, isSessionActive: false))
        XCTAssertEqual(SportSettingsStore(defaults: d).sportMode, .roadCycling)
    }

    func test_persistedRoadCycling_isRestored_unknownFallsBackToDragonBoat() {
        let d = makeDefaults()
        d.set("roadCycling", forKey: SportSettingsStore.sportModeKey)
        XCTAssertEqual(SportSettingsStore(defaults: d).sportMode, .roadCycling)
        d.set("unknownMode", forKey: SportSettingsStore.sportModeKey)
        XCTAssertEqual(SportSettingsStore(defaults: d).sportMode, .dragonBoat)
    }

    func test_preferences_persistAndDecodeMissingFieldsWithDefaults() throws {
        let d = makeDefaults()
        let store = SportSettingsStore(defaults: d)
        store.running.highHRThresholdBpm = 180
        store.running.kmSplitAnnouncementEnabled = false
        let reloaded = SportSettingsStore(defaults: d)
        XCTAssertEqual(reloaded.running.highHRThresholdBpm, 180)
        XCTAssertFalse(reloaded.running.kmSplitAnnouncementEnabled)

        let partial = try JSONDecoder().decode(RunningPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(partial, RunningPreferences())
        let outOfRange = try JSONDecoder().decode(RunningPreferences.self,
                                                  from: Data(#"{"highHRThresholdBpm":999}"#.utf8))
        XCTAssertEqual(outOfRange.highHRThresholdBpm, RunningPreferences.highHRThresholdRange.upperBound)
    }

    func test_halfMarathonTemplate_matchesPlan() {
        let p = FuelingPlan.nationalHighwayHalfMarathonTemplate()
        XCTAssertEqual(p.preAlertMeters, 200)
        XCTAssertEqual(p.sportMode, .running)
        XCTAssertEqual(p.sortedStations.map(\.distanceMeters), [5_000, 10_000, 15_000, 17_500])
        XCTAssertEqual(p.sortedStations.map(\.actions),
                       [[.gel, .water], [.gel, .water], [.gel, .water], [.water, .salt]])
        XCTAssertTrue(p.stations.allSatisfy { $0.note == FuelingPlan.templateNotice })
    }

    func test_runFormat() {
        XCTAssertEqual(RunFormat.pace(298), "4:58")
        XCTAssertEqual(RunFormat.pace(nil), "--:--")
        XCTAssertEqual(RunFormat.pace(.infinity), "--:--")
        XCTAssertEqual(RunFormat.duration(3725), "1:02:05")
        XCTAssertEqual(RunFormat.duration(65), "1:05")
        XCTAssertEqual(RunFormat.kmLabel(17_500), "17.5")
        XCTAssertEqual(RunFormat.kmLabel(10_000), "10")
        XCTAssertEqual(RunFormat.signedMeters(180), "+180 m")
        XCTAssertEqual(RunFormat.signedMeters(-550), "-550 m")
    }

    func test_kmInput_parse() {
        XCTAssertEqual(KmInput.parse("17,5"), 17.5)
        XCTAssertEqual(KmInput.parse(" 10 "), 10)
        XCTAssertNil(KmInput.parse("0"))
        XCTAssertNil(KmInput.parse("abc"))
        XCTAssertNil(KmInput.parse("9999"))
    }
}

// MARK: - Running Session Controller

final class RunningSessionControllerTests: XCTestCase {

    private var defaults: UserDefaults!
    private var store: SessionCheckpointStore!
    private var spoken: [RunningAnnouncement] = []

    override func setUp() {
        super.setUp()
        defaults = makeDefaults(name)
        store    = SessionCheckpointStore(defaults: defaults)
        spoken   = []
    }

    private func makeController() -> RunningSessionController {
        let c = RunningSessionController(checkpointStore: store)
        c.onAnnouncement = { [weak self] in self?.spoken.append($0) }
        return c
    }

    private func plan(stationAt meters: Double) -> FuelingPlan {
        FuelingPlan(name: "測試", preAlertMeters: 200,
                    stations: [AidStation(name: "測試水站", distanceMeters: meters, actions: [.gel, .water])])
    }

    func test_start_writesCheckpoint_andAnnouncesStart() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        XCTAssertEqual(c.phase, .running)
        XCTAssertEqual(store.load()?.activityUUID, c.activityUUID)
        XCTAssertEqual(store.load()?.sportMode, .running)
        XCTAssertEqual(spoken, [.start])
    }

    func test_distanceFlowsThroughPipeline_andPreAlertAnnouncedOnce() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: plan(stationAt: 400), preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<100 { drv.step(c) }

        // 第一點只設參考點：99 段 × 3m = 297m（水站剩 103m，位於預告帶）
        XCTAssertEqual(c.effectiveDistanceMeters, 99 * 3, accuracy: 1)
        let preAlerts = spoken.filter {
            if case .aidPreAlert(_, let remain, .normal) = $0 { return remain == 200 }
            return false
        }
        XCTAssertEqual(preAlerts.count, 1)
        XCTAssertEqual(c.nextStation?.status, .preAlerted)
        XCTAssertEqual(store.load()?.aidStationStates.values.first?.status, .preAlerted)
    }

    func test_largeCalibration_requiresConfirmation_thenUndoRestoresStations() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: plan(stationAt: 400), preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<100 { drv.step(c) }
        let before = c.effectiveDistanceMeters

        // 對齊 1 km：delta ≈ +703m → 需確認
        let first = c.calibrate(targetKm: 1, entry: .quickButton, confirmed: false, now: drv.now)
        guard case .requiresConfirmation = first else { return XCTFail("expected confirmation, got \(first)") }
        XCTAssertEqual(c.effectiveDistanceMeters, before, accuracy: 0.001)

        let applied = c.calibrate(targetKm: 1, entry: .quickButton, confirmed: true, now: drv.now)
        guard case .applied(let event) = applied else { return XCTFail("expected applied") }
        XCTAssertTrue(event.isLimitOverride)
        XCTAssertEqual(c.effectiveDistanceMeters, 1000, accuracy: 0.001)
        XCTAssertEqual(store.load()?.calibrationOffsetMeters ?? 0, 1000 - before, accuracy: 0.001)
        XCTAssertNotNil(c.undoExpiresAt)
        // 水站在後方 600m：已預告過 → passed，倒數列無下一站
        XCTAssertNil(c.nextStation)
        // 校正跳過整數公里不補播報時
        XCTAssertFalse(spoken.contains { if case .kmSplit = $0 { return true }; return false })

        XCTAssertTrue(c.undoCalibration(now: drv.now.addingTimeInterval(3)))
        XCTAssertEqual(c.effectiveDistanceMeters, before, accuracy: 0.001)
        XCTAssertEqual(c.nextStation?.status, .preAlerted)
        XCTAssertEqual(store.load()?.calibrationOffsetMeters ?? -1, 0, accuracy: 0.001)
    }

    func test_extremeQuickCalibration_isRejected() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<10 { drv.step(c) }
        let r = c.calibrate(targetKm: 5, entry: .quickButton, confirmed: true, now: drv.now)
        guard case .rejected = r else { return XCTFail("expected rejected, got \(r)") }
    }

    func test_pause_excludesPausedTimeAndDistance() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<60 { drv.step(c) }
        let distBefore = c.effectiveDistanceMeters

        c.pause(now: drv.now)
        XCTAssertEqual(store.load()?.state, .paused)
        // 暫停 40 秒期間持續移動（LocationManager 實際不會輸入；此處驗證控制器本身也忽略）
        for _ in 0..<40 { drv.step(c) }
        XCTAssertEqual(c.effectiveDistanceMeters, distBefore, accuracy: 0.001)

        c.resume(now: drv.now)
        for _ in 0..<20 { drv.step(c) }
        XCTAssertEqual(c.movingDurationSec, 80, accuracy: 0.001)
        XCTAssertEqual(c.elapsedDurationSec, 120, accuracy: 0.001)
        // resume 後第一點只重設參考點：19 段 × 3m，暫停期間位移不灌入
        XCTAssertEqual(c.effectiveDistanceMeters, distBefore + 19 * 3, accuracy: 1)
    }

    func test_restoreFromCheckpoint_restoresDistanceOffsetAndStations() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c1 = makeController()
        c1.start(plan: plan(stationAt: 400), preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<100 { drv.step(c1) }
        _ = c1.calibrate(targetKm: 1, entry: .quickButton, confirmed: true, now: drv.now)
        let expected = c1.effectiveDistanceMeters

        guard case .resumable(let cp) = store.recoveryDecision(now: drv.now.addingTimeInterval(60)) else {
            return XCTFail("expected resumable checkpoint")
        }
        spoken = []
        let c2 = makeController()
        c2.restore(from: cp, preferences: RunningPreferences(), now: drv.now.addingTimeInterval(60))
        XCTAssertEqual(c2.phase, .running)
        XCTAssertEqual(c2.activityUUID, c1.activityUUID)
        XCTAssertEqual(c2.effectiveDistanceMeters, expected, accuracy: 0.001)
        XCTAssertEqual(c2.stationStates.values.first?.status, .passed)
        XCTAssertNil(c2.nextStation)
        XCTAssertTrue(spoken.isEmpty, "復原不得補播任何語音")
    }

    func test_finish_keepsCheckpointUntilCleared_andSummaryFields() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: plan(stationAt: 5_000), preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<30 { drv.step(c) }
        guard let summary = c.finish(now: drv.now) else { return XCTFail("expected summary") }
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(summary.activityUUID, c.activityUUID)
        XCTAssertEqual(summary.movingDurationSec, 30, accuracy: 0.001)
        XCTAssertEqual(summary.fuelingPlanName, "測試")
        XCTAssertFalse(summary.isRecoveredFromCrash)
        XCTAssertNotNil(store.load(), "SwiftData 儲存成功前不得清除 checkpoint")
        c.clearCheckpoint()
        XCTAssertNil(store.load())
    }

    func test_summaryFromCheckpoint_marksRecovered() {
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running,
                                         startedAt: Date(timeIntervalSince1970: 0))
        cp.rawDistanceMeters = 5_000
        cp.calibrationOffsetMeters = -120
        cp.movingDurationSec = 1_500
        cp.lastCheckpointAt = Date(timeIntervalSince1970: 1_600)
        let s = RunningSessionSummary.fromCheckpoint(cp, now: Date(timeIntervalSince1970: 99_999))
        XCTAssertTrue(s.isRecoveredFromCrash)
        XCTAssertEqual(s.effectiveDistanceMeters, 4_880, accuracy: 0.001)
        XCTAssertEqual(s.endedAt, cp.lastCheckpointAt)
        XCTAssertEqual(s.elapsedDurationSec, 1_600, accuracy: 0.001)
    }

    func test_highHeartRate_announcedAfterSustain_withThresholdFromPreferences() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(highHRThresholdBpm: 170), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<29 { drv.step(c, heartRate: 180) }
        XCTAssertFalse(spoken.contains(.highHeartRate(bpm: 180)))
        for _ in 0..<3 { drv.step(c, heartRate: 180) }
        XCTAssertEqual(spoken.filter { $0 == .highHeartRate(bpm: 180) }.count, 1)
    }

    func test_kmSplit_announcedWhenEnabled_silentWhenDisabled() {
        for enabled in [true, false] {
            spoken = []
            let c = makeController()
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            c.start(plan: nil, preferences: RunningPreferences(kmSplitAnnouncementEnabled: enabled), now: t0)
            var drv = RunDriver(t0: t0)
            for _ in 0..<340 { drv.step(c) }   // 339 × 3m = 1017m
            let splits = spoken.filter { if case .kmSplit(1, _, _) = $0 { return true }; return false }
            XCTAssertEqual(splits.count, enabled ? 1 : 0)
            c.discard()
        }
    }

    // MARK: 復原 / 保存完整性

    func test_start_refusesToOverwritePendingCheckpoint() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c1 = makeController()
        XCTAssertTrue(c1.start(plan: nil, preferences: RunningPreferences(), now: t0))
        let pendingUUID = c1.activityUUID
        XCTAssertFalse(c1.start(plan: nil, preferences: RunningPreferences(), now: t0), "進行中不得重新開始")

        // 模擬 App 重啟：新控制器、同一個 checkpoint store
        let c2 = makeController()
        XCTAssertTrue(c2.hasPendingCheckpoint)
        XCTAssertFalse(c2.start(plan: nil, preferences: RunningPreferences(), now: t0.addingTimeInterval(60)))
        XCTAssertEqual(c2.phase, .idle)
        XCTAssertEqual(store.load()?.activityUUID, pendingUUID, "未保存的 checkpoint 不得被覆寫")
    }

    func test_stats_accumulateOnlyWhileMoving_persistAndSurviveRestore() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c1 = makeController()
        c1.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<10 { drv.step(c1, heartRate: 150) }
        c1.pause(now: drv.now)
        for _ in 0..<10 { drv.step(c1, heartRate: 195) }   // 暫停中：不得累計
        c1.resume(now: drv.now)
        for _ in 0..<5 { drv.step(c1, heartRate: 160) }

        XCTAssertEqual(c1.stats.heartRateSampleCount, 15)
        XCTAssertEqual(c1.stats.maxHeartRate, 160)
        XCTAssertEqual(c1.stats.averageHeartRate, (150 * 10 + 160 * 5) / 15)
        XCTAssertEqual(c1.stats.maxSpeedKmh, RunDriver.stepMeters * 3.6, accuracy: 0.001)

        // 狀態轉換寫入 checkpoint → 復原後延續（不依賴 LocationManager 被 startRide 清空的累計器）
        c1.pause(now: drv.now)
        XCTAssertEqual(store.load()?.sessionStats, c1.stats)
        guard case .resumable(let cp) = store.recoveryDecision(now: drv.now.addingTimeInterval(30)) else {
            return XCTFail("expected resumable")
        }
        let c2 = makeController()
        XCTAssertTrue(c2.restore(from: cp, preferences: RunningPreferences(), now: drv.now.addingTimeInterval(30)))
        XCTAssertEqual(c2.stats, c1.stats)
        guard let summary = c2.finish(now: drv.now.addingTimeInterval(31)) else { return XCTFail("expected summary") }
        XCTAssertEqual(summary.maxHeartRate, 160)
        XCTAssertEqual(summary.averageHeartRate, c1.stats.averageHeartRate)
        XCTAssertEqual(summary.maxSpeedKmh, RunDriver.stepMeters * 3.6, accuracy: 0.001)

        // 補結案路徑同樣帶統計
        let archived = RunningSessionSummary.fromCheckpoint(cp, now: drv.now)
        XCTAssertEqual(archived.maxHeartRate, 160)
        XCTAssertEqual(archived.maxSpeedKmh, RunDriver.stepMeters * 3.6, accuracy: 0.001)
    }

    func test_stats_ignoreOutlierFixes_andCapDeviceSpeed() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<5 { drv.step(c) }
        // 200m 跳點（被距離管線拒收）不得進入極速 / 距離
        let jumpAt = drv.now.addingTimeInterval(0.5)
        let outcome = c.ingest(fix: DistanceFix(timestamp: jumpAt, latitude: drv.lat + 200 / 111_195.08,
                                                longitude: drv.lon, horizontalAccuracy: 5, speedMps: 40),
                               now: jumpAt)
        guard case .rejectedOutlier = outcome else { return XCTFail("expected outlier, got \(String(describing: outcome))") }
        XCTAssertEqual(c.stats.maxSpeedKmh, RunDriver.stepMeters * 3.6, accuracy: 0.001)

        // 暫停中 ingest 一律回傳 nil
        c.pause(now: drv.now)
        XCTAssertNil(c.ingest(fix: DistanceFix(timestamp: drv.now.addingTimeInterval(1), latitude: drv.lat,
                                               longitude: drv.lon, horizontalAccuracy: 5, speedMps: 3),
                              now: drv.now.addingTimeInterval(1)))
    }

    // MARK: 每公里報時（復原 / Undo）

    func test_kmSplit_afterPausedRestore_usesSavedSplitStart() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c1 = makeController()
        c1.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<500 { drv.step(c1) }          // 499 × 3 = 1497 m；第 1 公里於 moving 335 播報
        XCTAssertEqual(c1.split.lastAnnouncedKm, 1)
        XCTAssertEqual(c1.split.lastSplitMovingSec, 335, accuracy: 0.001)
        c1.pause(now: drv.now)                      // t = 500

        guard case .resumable(let cp) = store.recoveryDecision(now: t0.addingTimeInterval(600)) else {
            return XCTFail("expected resumable")
        }
        spoken = []
        let c2 = makeController()
        c2.restore(from: cp, preferences: RunningPreferences(), now: t0.addingTimeInterval(600))
        XCTAssertEqual(c2.split, KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 335, isReliable: true))
        c2.resume(now: t0.addingTimeInterval(600))  // 暫停 100 秒
        drv.second = 600
        for _ in 0..<200 { drv.step(c2) }

        let splits = spoken.compactMap { a -> (Double?, Double)? in
            if case let .kmSplit(2, split, total) = a { return (split, total) }
            return nil
        }
        XCTAssertEqual(splits.count, 1)
        // resume 後第一點只設參考點：1497 + 168 × 3 = 2001 m 於第 169 秒；moving = 769 − 100 = 669
        XCTAssertEqual(splits.first?.1 ?? 0, 669, accuracy: 0.001)
        XCTAssertEqual(splits.first?.0 ?? 0, 669 - 335, accuracy: 0.001, "單圈不得從復原當下重算")
    }

    func test_restoredSplit_reliabilityRules() {
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running,
                                         startedAt: Date(timeIntervalSince1970: 0))
        cp.movingDurationSec = 600
        cp.lastCheckpointAt  = Date(timeIntervalSince1970: 600)
        cp.kmSplitState      = KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 330, isReliable: true)

        // 跑步中、停機 5 秒：沿用
        var s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                        now: Date(timeIntervalSince1970: 605))
        XCTAssertEqual(s, KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 330, isReliable: true))

        // 跑步中、停機 60 秒：距離缺口 → 不可靠
        s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                    now: Date(timeIntervalSince1970: 660))
        XCTAssertFalse(s.isReliable)
        XCTAssertEqual(s.lastSplitMovingSec, 330, accuracy: 0.001)

        // 暫停中停機再久都不影響
        cp.state = .paused
        s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                    now: Date(timeIntervalSince1970: 6_000))
        XCTAssertTrue(s.isReliable)

        // 舊版 checkpoint（無簿記）或公里數不符：不可靠，從 checkpoint 移動時間起算
        cp.kmSplitState = nil
        s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                    now: Date(timeIntervalSince1970: 605))
        XCTAssertEqual(s, KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 600, isReliable: false))
        cp.kmSplitState = KmSplitState(lastAnnouncedKm: 0, lastSplitMovingSec: 0, isReliable: true)
        s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                    now: Date(timeIntervalSince1970: 605))
        XCTAssertFalse(s.isReliable)

        // 單圈起點不得為負或超過移動時間
        cp.kmSplitState = KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 9_999, isReliable: true)
        s = RunningSessionController.restoredSplit(from: cp, effectiveDistance: 1_800,
                                                    now: Date(timeIntervalSince1970: 605))
        XCTAssertEqual(s.lastSplitMovingSec, 600, accuracy: 0.001)
    }

    func test_undoCalibration_restoresSplitStart() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<500 { drv.step(c) }            // 1497 m；第 1 公里於 moving 335
        let applied = c.calibrate(targetKm: 2, entry: .quickButton, confirmed: true, now: drv.now)
        guard case .applied = applied else { return XCTFail("expected applied, got \(applied)") }
        XCTAssertEqual(c.split.lastAnnouncedKm, 2)
        XCTAssertEqual(c.split.lastSplitMovingSec, 500, accuracy: 0.001, "校正 = 位於里程牌，單圈起點為現在")

        XCTAssertTrue(c.undoCalibration(now: drv.now.addingTimeInterval(1)))
        XCTAssertEqual(c.split, KmSplitState(lastAnnouncedKm: 1, lastSplitMovingSec: 335, isReliable: true))

        for _ in 0..<200 { drv.step(c) }
        let split2 = spoken.compactMap { a -> Double?? in
            if case let .kmSplit(2, split, _) = a { return split }
            return nil
        }
        XCTAssertEqual(split2.count, 1)
        // 2001 m 於第 668 秒 → 單圈 668 − 335
        XCTAssertEqual((split2.first ?? nil) ?? 0, 668 - 335, accuracy: 0.001, "Undo 後單圈不得從 Undo 當下重算")
    }

    func test_wholeKm_toleratesFloatingPointError() {
        XCTAssertEqual(RunningSessionController.wholeKm(4_999.999_999_9), 5)
        XCTAssertEqual(RunningSessionController.wholeKm(4_999.5), 4)
        XCTAssertEqual(RunningSessionController.wholeKm(-30), 0)
        XCTAssertEqual(RunningSessionController.wholeKm(.nan), 0)
    }

    // MARK: 警報暫態旗標

    func test_alertFlags_resetOnPauseResumeAndHeartRateDisconnect() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(highHRThresholdBpm: 170), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<35 { drv.step(c, heartRate: 180) }
        XCTAssertTrue(c.isHighHeartRateSustained)

        c.pause(now: drv.now)
        XCTAssertFalse(c.isHighHeartRateSustained)
        XCTAssertFalse(c.cadenceLockSuspected)

        c.resume(now: drv.now)
        XCTAssertFalse(c.isHighHeartRateSustained)
        for _ in 0..<35 { drv.step(c, heartRate: 180) }
        XCTAssertTrue(c.isHighHeartRateSustained)

        drv.step(c, heartRate: nil)                  // 心率斷線
        XCTAssertFalse(c.isHighHeartRateSustained)
        XCTAssertFalse(c.cadenceLockSuspected)
    }

    // MARK: finish / discard / mute

    func test_finish_isReentrantSafe_updatesFinalDuration_andStopsQueueBeforeFinish() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        var log: [String] = []
        c.onAnnouncement      = { log.append("\($0)") }
        c.onStopAnnouncements = { log.append("stop") }
        c.start(plan: nil, preferences: RunningPreferences(highHRThresholdBpm: 170), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<35 { drv.step(c, heartRate: 180) }
        XCTAssertTrue(c.isHighHeartRateSustained)

        // 最後一個 tick 後 10 秒才按結束：Published 時間必須是最終值
        let end = drv.now.addingTimeInterval(10)
        guard let summary = c.finish(now: end) else { return XCTFail("expected summary") }
        XCTAssertEqual(c.elapsedDurationSec, 45, accuracy: 0.001)
        XCTAssertEqual(c.movingDurationSec, 45, accuracy: 0.001)
        XCTAssertEqual(summary.elapsedDurationSec, 45, accuracy: 0.001)
        XCTAssertEqual(Array(log.suffix(2)), ["stop", "\(RunningAnnouncement.finish)"], "先清舊佇列再播結束")
        XCTAssertFalse(c.isHighHeartRateSustained)
        XCTAssertFalse(c.gpsGapNoticePending)
        XCTAssertNil(c.undoExpiresAt)

        XCTAssertNil(c.finish(now: end.addingTimeInterval(1)), "重複結束不得再產生摘要")
        XCTAssertEqual(log.filter { $0 == "\(RunningAnnouncement.finish)" }.count, 1)
    }

    func test_finish_whilePaused_settlesPause() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<20 { drv.step(c) }
        c.pause(now: drv.now)
        guard let summary = c.finish(now: drv.now.addingTimeInterval(30)) else { return XCTFail("expected summary") }
        XCTAssertEqual(summary.movingDurationSec, 20, accuracy: 0.001)
        XCTAssertEqual(summary.elapsedDurationSec, 50, accuracy: 0.001)
        XCTAssertEqual(c.movingDurationSec, 20, accuracy: 0.001)
    }

    func test_discard_stopsAnnouncements_andResetsSessionState() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let c = makeController()
        var stops = 0
        c.onStopAnnouncements = { stops += 1 }
        c.start(plan: plan(stationAt: 400), preferences: RunningPreferences(), now: t0)
        var drv = RunDriver(t0: t0)
        for _ in 0..<100 { drv.step(c, heartRate: 150) }
        XCTAssertGreaterThan(c.effectiveDistanceMeters, 0)

        c.discard()
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertNil(store.load())
        XCTAssertEqual(c.effectiveDistanceMeters, 0)
        XCTAssertEqual(c.movingDurationSec, 0)
        XCTAssertEqual(c.elapsedDurationSec, 0)
        XCTAssertNil(c.nextStation)
        XCTAssertTrue(c.stationStates.isEmpty)
        XCTAssertNil(c.fuelingPlan)
        XCTAssertEqual(c.stats, RunningSessionStats())
        XCTAssertEqual(c.split, KmSplitState())

        // 放棄後可立即開始新場次
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: drv.now))
    }

    func test_mute_stopsImmediately_withoutInitializingAudio() {
        let c = RunningSessionController(checkpointStore: store)
        c.onAnnouncement = { [weak self] in self?.spoken.append($0) }
        // 保留預設 onStopAnnouncements：語音引擎尚未建立時不得為了停止而建立
        c.isMuted = true
        XCTAssertFalse(c.isAudioInitialized)

        var stops = 0
        c.onStopAnnouncements = { stops += 1 }
        c.isMuted = false
        XCTAssertEqual(stops, 0)
        c.isMuted = true
        XCTAssertEqual(stops, 1)
        c.isMuted = true                              // 重複設定不重複停止
        XCTAssertEqual(stops, 1)
    }
}

// MARK: - Announcement Queue

final class AnnouncementQueueTests: XCTestCase {

    private func item(_ t: String, _ p: AnnouncementPriority) -> AnnouncementQueue.Item {
        AnnouncementQueue.Item(text: t, priority: p)
    }

    func test_idle_playsImmediately_thenWaits() {
        var q = AnnouncementQueue()
        XCTAssertEqual(q.enqueue(item("km1", .low)), .playNext)
        XCTAssertEqual(q.popNext(), item("km1", .low))
        XCTAssertEqual(q.enqueue(item("km2", .low)), .wait)
        XCTAssertEqual(q.enqueue(item("km3", .low)), .wait)
        XCTAssertEqual(q.pending, [item("km3", .low)], "低優先級只保留最新一則")
    }

    func test_high_interruptsLow_andDropsQueuedLow() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("km1", .low))
        _ = q.popNext()
        _ = q.enqueue(item("km2", .low))
        XCTAssertEqual(q.enqueue(item("水站", .high)), .interruptCurrent)
        XCTAssertEqual(q.pending, [item("水站", .high)])
    }

    func test_high_doesNotInterruptHigh_andQueuesBeforeLow() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("心率", .high))
        _ = q.popNext()
        XCTAssertEqual(q.enqueue(item("km", .low)), .wait)
        XCTAssertEqual(q.enqueue(item("水站", .high)), .wait)
        XCTAssertEqual(q.pending, [item("水站", .high), item("km", .low)])
    }

    func test_finishAndReset_clearCurrent() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("a", .low))
        _ = q.popNext()
        q.finishCurrent()
        XCTAssertNil(q.current)
        XCTAssertNil(q.popNext())
        _ = q.enqueue(item("b", .high))
        _ = q.popNext()
        _ = q.enqueue(item("c", .low))
        q.reset()
        XCTAssertNil(q.current)
        XCTAssertTrue(q.pending.isEmpty)
        XCTAssertEqual(q.enqueue(item("d", .low)), .playNext, "reset 後不得卡在等待")
    }
}

// MARK: - Running Activity Persistence / Mode Isolation

final class RunningActivityPersistenceTests: XCTestCase {

    private func makeSummary(uuid: UUID = UUID()) -> RunningSessionSummary {
        RunningSessionSummary(activityUUID: uuid,
                              startedAt: Date(timeIntervalSince1970: 1_000),
                              endedAt: Date(timeIntervalSince1970: 2_000),
                              effectiveDistanceMeters: 3_000,
                              movingDurationSec: 900,
                              elapsedDurationSec: 1_000,
                              gpsGapTotalSec: 0,
                              calibrationEventsJSON: nil,
                              fuelingPlanSnapshotJSON: nil,
                              fuelingPlanName: nil,
                              cardiacDriftPercent: nil,
                              cadenceLockSuspectedCount: 0,
                              isRecoveredFromCrash: false,
                              maxSpeedKmh: 15.5,
                              averageHeartRate: 152,
                              maxHeartRate: 171)
    }

    private func point(_ sec: Double) -> PendingDataPoint {
        PendingDataPoint(timestamp: Date(timeIntervalSince1970: 1_000 + sec), speedKmh: 12, cadenceSpm: 170,
                         heartRateBpm: 150, latitude: 25, longitude: 121.5, altitudeMeters: 10)
    }

    @MainActor
    func test_insertRunningActivity_singleSidedRelation_statsFromSummary_idempotent() throws {
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        let summary = makeSummary()

        XCTAssertTrue(DataStore.insertRunningActivity(points: [point(1), point(2), point(3)],
                                                      summary: summary, into: ctx))
        let fetched = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(fetched.count, 1)
        let activity = try XCTUnwrap(fetched.first)
        XCTAssertEqual(activity.id, summary.activityUUID)
        XCTAssertEqual(activity.sportMode, .running)
        XCTAssertEqual(activity.dataPoints.count, 3, "單邊關聯：資料點不得重複加入")
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<ActivityDataPoint>()), 3)
        XCTAssertEqual(activity.maxSpeedKmh, 15.5, accuracy: 0.001)
        XCTAssertEqual(activity.averageHeartRate, 152)
        XCTAssertEqual(activity.maxHeartRate, 171)

        // 同一 activityUUID 再存一次：視為成功且不重複建立
        XCTAssertTrue(DataStore.insertRunningActivity(points: [point(4)], summary: summary, into: ctx))
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<DragonBoatActivity>()), 1)
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<ActivityDataPoint>()), 3)
    }

    func test_activityModeFilter_separatesRunningFromDragonBoat() {
        func make(_ raw: String?) -> DragonBoatActivity {
            let a = DragonBoatActivity(name: raw ?? "legacy", startTime: Date(), totalDistanceMeters: 1_000,
                                       averageSpeedKmh: 8, maxSpeedKmh: 10, averageCadence: 0, maxCadence: 0,
                                       averageHeartRate: 0, maxHeartRate: 0)
            a.sportModeRaw = raw
            return a
        }
        let all = [make(nil), make(SportMode.dragonBoat.rawValue), make(SportMode.running.rawValue)]
        XCTAssertEqual(ActivityModeFilter.activities(all, for: .dragonBoat).map(\.name),
                       ["legacy", SportMode.dragonBoat.rawValue], "既有紀錄視為龍舟")
        XCTAssertEqual(ActivityModeFilter.activities(all, for: .running).map(\.name),
                       [SportMode.running.rawValue], "跑步不得混入龍舟統計")
    }
}

// MARK: - Run Fix Freshness

final class RunFixFreshnessTests: XCTestCase {

    func test_rejectsStaleAndPreStartFixes() {
        let now = Date(timeIntervalSince1970: 1_000)
        let start = now.addingTimeInterval(-3)
        XCTAssertTrue(RunFixFreshness.isFresh(fixTimestamp: now.addingTimeInterval(-1), now: now, notBefore: start))
        XCTAssertFalse(RunFixFreshness.isFresh(fixTimestamp: now.addingTimeInterval(-5), now: now, notBefore: start),
                       "開跑前的快取定位")
        XCTAssertFalse(RunFixFreshness.isFresh(fixTimestamp: now.addingTimeInterval(-60), now: now, notBefore: nil),
                       "過舊定位")
        XCTAssertFalse(RunFixFreshness.isFresh(fixTimestamp: now.addingTimeInterval(60), now: now, notBefore: nil),
                       "時間戳在未來")
        XCTAssertTrue(RunFixFreshness.isFresh(fixTimestamp: now, now: now, notBefore: nil))
    }
}
