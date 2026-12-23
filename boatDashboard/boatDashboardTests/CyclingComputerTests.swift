import XCTest
@testable import boatDashboard

// MARK: - Helpers

private let ccBase = Date(timeIntervalSinceReferenceDate: 820_000_000)
private func ct(_ sec: Double) -> Date { ccBase.addingTimeInterval(sec) }

private func makeCCDefaults(_ name: String = "CyclingComputerTests") -> UserDefaults {
    let suite = "\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

// MARK: - Auto Pause Engine

final class AutoPauseEngineTests: XCTestCase {

    /// 以 10 km/h 輸入 t0...t0+2 完成武裝，回傳最後時間
    private func armed(_ e: inout AutoPauseEngine, from t0: Double = 0) -> Double {
        for s in 0...2 {
            XCTAssertEqual(e.ingest(now: ct(t0 + Double(s)), speedKmh: 10, state: .running), .none)
        }
        XCTAssertTrue(e.isArmed)
        return t0 + 2
    }

    func test_notArmed_lowSpeedAtStart_neverPauses() {
        var e = AutoPauseEngine(isEnabled: true)
        for s in 0..<30 {
            XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: 0, state: .running), .none)
        }
        XCTAssertFalse(e.isArmed)
    }

    func test_singleHighSample_doesNotArm() {
        var e = AutoPauseEngine(isEnabled: true)
        _ = e.ingest(now: ct(0), speedKmh: 12, state: .running)
        _ = e.ingest(now: ct(1), speedKmh: 0, state: .running)
        XCTAssertFalse(e.isArmed)
        for s in 2..<20 {
            XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: 0, state: .running), .none)
        }
    }

    func test_armed_pausesAfterFiveSecondsBelowThreshold() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e)
        // 第一個低速樣本 t+1 起算，t+6 滿 5 秒
        for s in 1...5 {
            XCTAssertEqual(e.ingest(now: ct(t + Double(s)), speedKmh: 1, state: .running), .none, "s=\(s)")
        }
        XCTAssertEqual(e.ingest(now: ct(t + 6), speedKmh: 1, state: .running), .pause)
        XCTAssertNil(e.lowSpeedSince)
    }

    func test_hysteresisBand_resetsLowTimer() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e)
        for s in 1...4 { _ = e.ingest(now: ct(t + Double(s)), speedKmh: 0, state: .running) }
        XCTAssertEqual(e.ingest(now: ct(t + 5), speedKmh: 4, state: .running), .none)   // 3–5 區間：重置
        for s in 6...10 {
            XCTAssertEqual(e.ingest(now: ct(t + Double(s)), speedKmh: 0, state: .running), .none, "s=\(s)")
        }
        XCTAssertEqual(e.ingest(now: ct(t + 11), speedKmh: 0, state: .running), .pause)
    }

    func test_thresholdBoundaries_areExclusive() {
        var e = AutoPauseEngine(isEnabled: true)
        // 剛好 5 km/h 不算高於門檻：不武裝
        for s in 0..<5 { _ = e.ingest(now: ct(Double(s)), speedKmh: 5, state: .running) }
        XCTAssertFalse(e.isArmed)
        let t = armed(&e, from: 10)
        // 剛好 3 km/h 不算低於門檻：不暫停
        for s in 1...10 {
            XCTAssertEqual(e.ingest(now: ct(t + Double(s)), speedKmh: 3, state: .running), .none)
        }
    }

    func test_autoPaused_resumesAfterTwoSecondsAbove() {
        var e = AutoPauseEngine(isEnabled: true)
        XCTAssertEqual(e.ingest(now: ct(0), speedKmh: 8, state: .autoPaused), .none)
        XCTAssertEqual(e.ingest(now: ct(1), speedKmh: 8, state: .autoPaused), .none)
        XCTAssertEqual(e.ingest(now: ct(2), speedKmh: 8, state: .autoPaused), .resume)
    }

    func test_autoPaused_dipResetsResumeTimer() {
        var e = AutoPauseEngine(isEnabled: true)
        _ = e.ingest(now: ct(0), speedKmh: 8, state: .autoPaused)
        _ = e.ingest(now: ct(1), speedKmh: 4, state: .autoPaused)    // 區間內：重置
        XCTAssertEqual(e.ingest(now: ct(2), speedKmh: 8, state: .autoPaused), .none)
        XCTAssertEqual(e.ingest(now: ct(3), speedKmh: 8, state: .autoPaused), .none)
        XCTAssertEqual(e.ingest(now: ct(4), speedKmh: 8, state: .autoPaused), .resume)
    }

    func test_manuallyPaused_neverAutoResumes() {
        var e = AutoPauseEngine(isEnabled: true)
        _ = armed(&e)
        for s in 10..<40 {
            XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: 30, state: .manuallyPaused), .none)
        }
    }

    func test_speedUnavailable_noActionResetsTimers_andFlags() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e)
        for s in 1...4 { _ = e.ingest(now: ct(t + Double(s)), speedKmh: 0, state: .running) }
        XCTAssertEqual(e.ingest(now: ct(t + 5), speedKmh: nil, state: .running), .none)
        XCTAssertTrue(e.isSpeedUnavailable)
        XCTAssertNil(e.lowSpeedSince)
        // 恢復速度後重新起算完整 5 秒
        for s in 6...10 {
            XCTAssertEqual(e.ingest(now: ct(t + Double(s)), speedKmh: 0, state: .running), .none, "s=\(s)")
        }
        XCTAssertFalse(e.isSpeedUnavailable)
        XCTAssertEqual(e.ingest(now: ct(t + 11), speedKmh: 0, state: .running), .pause)

        // 自動暫停中 GPS 不可用：不恢復
        var p = AutoPauseEngine(isEnabled: true)
        for s in 0..<10 {
            XCTAssertEqual(p.ingest(now: ct(Double(s)), speedKmh: nil, state: .autoPaused), .none)
        }
    }

    func test_duplicateAndSmallBackwardTimestamps_ignored() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e)
        _ = e.ingest(now: ct(t + 1), speedKmh: 0, state: .running)
        for _ in 0..<20 {
            XCTAssertEqual(e.ingest(now: ct(t + 1), speedKmh: 0, state: .running), .none)   // 重複
            XCTAssertEqual(e.ingest(now: ct(t + 0.5), speedKmh: 0, state: .running), .none) // 小幅倒退
        }
        XCTAssertEqual(e.lastSampleAt, ct(t + 1))
        XCTAssertEqual(e.lowSpeedSince, ct(t + 1))
    }

    func test_largeGap_restartsTimer() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e)
        _ = e.ingest(now: ct(t + 1), speedKmh: 0, state: .running)
        // 間隔 10 秒（> 3 秒）：不可直接判定已低速 11 秒
        XCTAssertEqual(e.ingest(now: ct(t + 11), speedKmh: 0, state: .running), .none)
        XCTAssertEqual(e.lowSpeedSince, ct(t + 11))
        for s in 12...15 { XCTAssertEqual(e.ingest(now: ct(t + Double(s)), speedKmh: 0, state: .running), .none) }
        XCTAssertEqual(e.ingest(now: ct(t + 16), speedKmh: 0, state: .running), .pause)
    }

    func test_clockRollback_restartsTimer_noFalseTrigger() {
        var e = AutoPauseEngine(isEnabled: true)
        let t = armed(&e, from: 100)
        _ = e.ingest(now: ct(t + 1), speedKmh: 0, state: .running)
        _ = e.ingest(now: ct(t + 2), speedKmh: 0, state: .running)
        // 時鐘回撥 60 秒：重新起算，不因負時差誤觸
        XCTAssertEqual(e.ingest(now: ct(t - 60), speedKmh: 0, state: .running), .none)
        XCTAssertEqual(e.lowSpeedSince, ct(t - 60))
        for s in 1...4 {
            XCTAssertEqual(e.ingest(now: ct(t - 60 + Double(s)), speedKmh: 0, state: .running), .none)
        }
        XCTAssertEqual(e.ingest(now: ct(t - 55), speedKmh: 0, state: .running), .pause)
    }

    func test_disabled_neverActs() {
        var e = AutoPauseEngine(isEnabled: false)
        for s in 0..<10 { XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: 20, state: .running), .none) }
        for s in 10..<30 { XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: 0, state: .running), .none) }
        for s in 30..<40 { XCTAssertEqual(e.ingest(now: ct(Double(s)), speedKmh: nil, state: .running), .none) }
        XCTAssertFalse(e.isSpeedUnavailable)
    }
}

// MARK: - Effective GPS speed

final class EffectiveGPSSpeedTests: XCTestCase {

    private func sample(_ mps: Double, acc: Double = 5, at sec: Double) -> GPSSpeedSample {
        GPSSpeedSample(speedMps: mps, horizontalAccuracy: acc, timestamp: ct(sec))
    }

    func test_validSample_convertsToKmh() {
        let v = EffectiveGPSSpeed.kmh(sample: sample(10, at: 100), now: ct(101), notBefore: ct(0))
        XCTAssertEqual(v!, 36, accuracy: 1e-9)
        XCTAssertEqual(EffectiveGPSSpeed.kmh(sample: sample(0, at: 100), now: ct(100), notBefore: nil), 0)
    }

    func test_invalidSpeedOrAccuracy_isNil() {
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(-1, at: 100), now: ct(100), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(.nan, at: 100), now: ct(100), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(5, acc: -1, at: 100), now: ct(100), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(5, acc: 70, at: 100), now: ct(100), notBefore: nil))
        XCTAssertNotNil(EffectiveGPSSpeed.kmh(sample: sample(5, acc: 65, at: 100), now: ct(100), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: nil, now: ct(100), notBefore: nil))
    }

    func test_staleFutureOrBeforeSession_isNil() {
        XCTAssertNotNil(EffectiveGPSSpeed.kmh(sample: sample(5, at: 100), now: ct(105), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(5, at: 100), now: ct(105.5), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(5, at: 100), now: ct(98.5), notBefore: nil))
        XCTAssertNil(EffectiveGPSSpeed.kmh(sample: sample(5, at: 100), now: ct(101), notBefore: ct(100.5)))
    }
}

// MARK: - Layout / fields

final class CyclingComputerLayoutTests: XCTestCase {

    func test_defaultLayout() {
        XCTAssertEqual(CyclingComputerLayout.default.fields, [.power3s, .speed, .heartRate, .movingTime])
    }

    func test_assign_swapsWhenFieldUsedElsewhere() {
        var l = CyclingComputerLayout.default
        l.assign(.heartRate, toSlot: 0)
        XCTAssertEqual(l.fields, [.heartRate, .speed, .power3s, .movingTime])
        l.assign(.cadence, toSlot: 3)
        XCTAssertEqual(l.fields, [.heartRate, .speed, .power3s, .cadence])
        l.assign(.speed, toSlot: 1)   // 同格不變
        XCTAssertEqual(l.fields, [.heartRate, .speed, .power3s, .cadence])
        l.assign(.trainingStressScore, toSlot: 9)   // 越界不變
        XCTAssertEqual(l.fields, [.heartRate, .speed, .power3s, .cadence])
        XCTAssertTrue(CyclingComputerLayout.isValid(l.fields))
    }

    func test_initWithInvalidFields_fallsBackToDefault() {
        XCTAssertEqual(CyclingComputerLayout(fields: [.speed, .speed, .power3s, .cadence]), .default)
        XCTAssertEqual(CyclingComputerLayout(fields: [.speed]), .default)
    }

    func test_decode_corruptUnknownOrWrongCount_fallsBackToDefault() {
        XCTAssertEqual(CyclingComputerLayout.decode(nil), .default)
        XCTAssertEqual(CyclingComputerLayout.decode(Data("not json".utf8)), .default)
        XCTAssertEqual(CyclingComputerLayout.decode(Data(#"["speed","bogus","power3s","cadence"]"#.utf8)), .default)
        XCTAssertEqual(CyclingComputerLayout.decode(Data(#"["speed","power3s","cadence"]"#.utf8)), .default)
        XCTAssertEqual(CyclingComputerLayout.decode(Data(#"["speed","speed","power3s","cadence"]"#.utf8)), .default)
        XCTAssertEqual(CyclingComputerLayout.decode(Data(#"{"a":1}"#.utf8)), .default)
    }

    func test_store_roundTrip_isolatedDefaults() {
        let defaults = makeCCDefaults()
        let store = CyclingComputerLayoutStore(defaults: defaults)
        XCTAssertEqual(store.load(), .default)
        var l = CyclingComputerLayout.default
        l.assign(.normalizedPower, toSlot: 2)
        store.save(l)
        XCTAssertEqual(CyclingComputerLayoutStore(defaults: defaults).load().fields,
                       [.power3s, .speed, .normalizedPower, .movingTime])
        defaults.set(Data("garbage".utf8), forKey: CyclingComputerLayoutStore.storageKey)
        XCTAssertEqual(store.load(), .default)
    }

    func test_emptySnapshot_allFieldsShowPlaceholder() {
        for f in CyclingComputerField.allCases {
            XCTAssertEqual(f.formattedValue(.empty), "--", "\(f)")
        }
    }

    func test_formatting_missingVersusRealZero() {
        var s = CyclingComputerSnapshot()
        s.cadenceRpm = 0
        s.heartRateBpm = 0
        s.speedKmh = nil
        s.threeSecPowerWatts = 0
        XCTAssertEqual(CyclingComputerField.cadence.formattedValue(s), "0")       // 滑行
        XCTAssertEqual(CyclingComputerField.heartRate.formattedValue(s), "--")    // 0 = 無心率
        XCTAssertEqual(CyclingComputerField.speed.formattedValue(s), "--")        // GPS 不可用
        XCTAssertEqual(CyclingComputerField.power3s.formattedValue(s), "0")       // 0 W 真實值
        s.speedKmh = 32.46
        s.distanceMeters = 10_000
        s.movingDurationSec = 1_200
        s.percentFTP = 104.6
        XCTAssertEqual(CyclingComputerField.speed.formattedValue(s), "32.5")
        XCTAssertEqual(CyclingComputerField.averageSpeed.formattedValue(s), "30.0")
        XCTAssertEqual(CyclingComputerField.percentFTP.formattedValue(s), "105")
        XCTAssertEqual(CyclingComputerField.percentFTP.unit, "%")
    }
}

// MARK: - Preferences

final class CyclingAutoPausePreferencesTests: XCTestCase {

    func test_legacyJSON_withoutKey_defaultsToEnabled() throws {
        let json = #"{"ftpWatts":250,"overPowerAlertEnabled":false}"#
        let p = try JSONDecoder().decode(CyclingPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.ftpWatts, 250)
        XCTAssertTrue(p.autoPauseEnabled)
    }

    func test_roundTrip_disabled() throws {
        let p = CyclingPreferences(autoPauseEnabled: false)
        let back = try JSONDecoder().decode(CyclingPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertFalse(back.autoPauseEnabled)
        XCTAssertEqual(back, p)
    }

    func test_corruptValue_fallsBackToDefault() throws {
        let json = #"{"ftpWatts":200,"autoPauseEnabled":"yes"}"#
        let p = try JSONDecoder().decode(CyclingPreferences.self, from: Data(json.utf8))
        XCTAssertTrue(p.autoPauseEnabled)
    }

    func test_tickInput_legacyInit_speedDefaultsNil() {
        XCTAssertNil(CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil).gpsSpeedKmh)
    }
}

// MARK: - Controller integration

final class CyclingAutoPauseControllerTests: XCTestCase {

    private var spoken: [CyclingAnnouncement] = []

    override func setUp() {
        super.setUp()
        spoken = []
    }

    private func makeController() -> CyclingSessionController {
        let c = CyclingSessionController(checkpointStore: CyclingCheckpointStore(defaults: makeCCDefaults()))
        c.onAnnouncement = { [weak self] in self?.spoken.append($0) }
        c.onStopAnnouncements = {}
        return c
    }

    private func prefs(autoPause: Bool = true) -> CyclingPreferences {
        CyclingPreferences(ftpWatts: 200, overPowerAlertEnabled: false,
                           drinkReminderEnabled: false, gelReminderEnabled: false,
                           sweetSpotAlertEnabled: false, autoPauseEnabled: autoPause)
    }

    private func tick(_ c: CyclingSessionController, _ sec: Double, _ kmh: Double?) {
        c.tick(now: ct(sec), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil,
                                                     gpsSpeedKmh: kmh))
    }

    /// t1...t3 20 km/h 武裝；t4 起低速，t9 自動暫停
    private func rideUntilAutoPause(_ c: CyclingSessionController) {
        for s in 1...3 { tick(c, Double(s), 20) }
        for s in 4...8 {
            tick(c, Double(s), 0)
            XCTAssertEqual(c.phase, .running, "s=\(s)")
        }
        tick(c, 9, 0)
    }

    func test_autoPause_thenAutoResume() {
        let c = makeController()
        XCTAssertTrue(c.start(preferences: prefs(), now: ct(0)))
        rideUntilAutoPause(c)
        XCTAssertEqual(c.phase, .paused)
        XCTAssertEqual(c.pauseReason, .auto)
        XCTAssertTrue(c.isAutoPaused)
        XCTAssertEqual(c.statusLabel, "自動暫停中")
        XCTAssertEqual(spoken.last, .autoPaused)

        tick(c, 10, 20)
        tick(c, 11, 20)
        XCTAssertEqual(c.phase, .paused)
        tick(c, 12, 20)
        XCTAssertEqual(c.phase, .running)
        XCTAssertEqual(c.pauseReason, .none)
        XCTAssertEqual(spoken.last, .autoResumed)
        // 暫停 t9...t12 不計入移動時間
        XCTAssertEqual(c.movingDurationSec, 9, accuracy: 1e-9)
        XCTAssertEqual(CyclingAnnouncement.autoPaused.priority, .low)
        XCTAssertEqual(CyclingAnnouncement.autoResumed.text, "已自動繼續")
    }

    func test_neverMoved_doesNotAutoPause() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        for s in 1...60 { tick(c, Double(s), 0) }
        XCTAssertEqual(c.phase, .running)
        XCTAssertEqual(c.pauseReason, .none)
    }

    func test_manualPause_isNeverAutoResumed() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        for s in 1...3 { tick(c, Double(s), 20) }
        c.pause(now: ct(4))
        XCTAssertEqual(c.pauseReason, .manual)
        for s in 5...30 { tick(c, Double(s), 30) }
        XCTAssertEqual(c.phase, .paused)
        XCTAssertEqual(c.pauseReason, .manual)
        XCTAssertFalse(spoken.contains(.autoResumed))
    }

    func test_manualPauseDuringAutoPause_convertsToManual() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        rideUntilAutoPause(c)
        c.pause(now: ct(10))
        XCTAssertEqual(c.pauseReason, .manual)
        for s in 11...20 { tick(c, Double(s), 30) }
        XCTAssertEqual(c.phase, .paused)
    }

    func test_manualResumeDuringAutoPause_requiresFullDelayAgain() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        rideUntilAutoPause(c)
        c.resume(now: ct(10))
        XCTAssertEqual(c.phase, .running)
        XCTAssertEqual(c.pauseReason, .none)
        // 仍低速：t10 起重新累計 5 秒，不會立刻又停
        for s in 10...14 {
            tick(c, Double(s), 0)
            XCTAssertEqual(c.phase, .running, "s=\(s)")
        }
        tick(c, 15, 0)
        XCTAssertEqual(c.phase, .paused)
        XCTAssertEqual(c.pauseReason, .auto)
    }

    func test_gpsUnavailable_afterArmed_publishesDegradedState_noAction() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        tick(c, 1, nil)
        XCTAssertFalse(c.autoPauseSpeedUnavailable, "未武裝前不顯示降級")
        for s in 2...4 { tick(c, Double(s), 20) }
        for s in 5...20 { tick(c, Double(s), nil) }
        XCTAssertTrue(c.autoPauseSpeedUnavailable)
        XCTAssertEqual(c.phase, .running)
        tick(c, 21, 20)
        XCTAssertFalse(c.autoPauseSpeedUnavailable)
    }

    func test_disabledInPreferences_neverAutoPauses() {
        let c = makeController()
        c.start(preferences: prefs(autoPause: false), now: ct(0))
        XCTAssertFalse(c.autoPauseEnabled)
        for s in 1...3 { tick(c, Double(s), 20) }
        for s in 4...40 { tick(c, Double(s), 0) }
        XCTAssertEqual(c.phase, .running)
        XCTAssertFalse(c.autoPauseSpeedUnavailable)
    }

    func test_autoPause_freezesWorkoutProgress() {
        let c = makeController()
        let plan = WorkoutPlan(name: "間歇",
                               intervals: [WorkoutInterval(durationSeconds: 120, targetHeartRate: 150),
                                           WorkoutInterval(durationSeconds: 60, targetHeartRate: 120)],
                               sportMode: .roadCycling)
        c.start(preferences: prefs(), now: ct(0), workoutPlan: plan)
        rideUntilAutoPause(c)
        XCTAssertEqual(c.phase, .paused)
        let frozen = c.workoutProgress
        XCTAssertNotNil(frozen)
        for s in 10...100 { tick(c, Double(s), 0) }
        XCTAssertEqual(c.phase, .paused)
        XCTAssertEqual(c.workoutProgress?.currentIndex, frozen?.currentIndex)
        XCTAssertEqual(c.workoutProgress?.remainingSeconds, frozen?.remainingSeconds)
    }

    func test_restoredCheckpoint_isManualPause_notAutoResumed() {
        let c = makeController()
        var cp = CyclingSessionCheckpoint(activityUUID: UUID(), startedAt: ct(0))
        cp.movingDurationSec = 100
        cp.distanceMeters = 500
        XCTAssertTrue(c.restore(from: cp, preferences: prefs(), now: ct(200)))
        XCTAssertEqual(c.pauseReason, .manual)
        for s in 201...230 { tick(c, Double(s), 30) }
        XCTAssertEqual(c.phase, .paused)
        c.resume(now: ct(231))
        XCTAssertEqual(c.pauseReason, .none)
    }

    func test_finish_resetsPauseReason() {
        let c = makeController()
        c.start(preferences: prefs(), now: ct(0))
        rideUntilAutoPause(c)
        XCTAssertNotNil(c.finish(now: ct(20)))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.pauseReason, .none)
    }
}
