import XCTest
@testable import boatDashboard

// MARK: - Helpers

private func makeFinishDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "FinishTimeEstimatorTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 以固定速度每秒餵入樣本（t0...t1，含端點）；距離 = d0 + speed × (t − t0)
private func feed(_ e: inout FinishTimeEstimator, from t0: Int, to t1: Int,
                  startDistance d0: Double, speed: Double) {
    for t in t0...t1 {
        e.record(movingSec: Double(t), distanceMeters: d0 + speed * Double(t - t0))
    }
}

private func input(distance: Double, moving: Double,
                   targetDistance: Double = 21_097.5, targetTime: Double = 6_300,
                   active: Bool = true, paused: Bool = false) -> FinishTimeEstimator.Input {
    FinishTimeEstimator.Input(effectiveDistanceMeters: distance, movingSec: moving,
                              targetDistanceMeters: targetDistance, targetTimeSec: targetTime,
                              isActive: active, isPaused: paused)
}

/// 以 3 m/s 向北前進的 1Hz 定位序列驅動跑步控制器
private struct FinishRunDriver {
    static let stepMeters = 3.0
    let t0: Date
    var lat = 25.0
    let lon = 121.5
    var second = 0

    init(t0: Date) { self.t0 = t0 }

    mutating func step(_ c: RunningSessionController) {
        second += 1
        lat += Self.stepMeters / 111_195.08
        let now = t0.addingTimeInterval(Double(second))
        c.ingest(fix: DistanceFix(timestamp: now, latitude: lat, longitude: lon,
                                  horizontalAccuracy: 5, speedMps: Self.stepMeters), now: now)
        c.tick(now: now, heartRateBpm: nil, cadenceSpm: nil)
    }

    var now: Date { t0.addingTimeInterval(Double(second)) }
}

// MARK: - Estimator

final class FinishTimeEstimatorTests: XCTestCase {

    // MARK: 正常推估

    func test_steadyPace_aheadOfTarget() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 4)    // 4 m/s = 4:10/km
        guard let p = e.estimate(input(distance: 4_000, moving: 1_000)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 250, accuracy: 1e-6)
        XCTAssertEqual(p.blendedPaceSecPerKm ?? 0, 250, accuracy: 1e-6)
        // 1000 + 17.0975 km × 250 s/km = 5274.375
        XCTAssertEqual(p.predictedFinishSec, 5_274.375, accuracy: 1e-6)
        XCTAssertEqual(p.deltaSec, -1_025.625, accuracy: 1e-6)
        XCTAssertFalse(p.hasReachedTarget)
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(p.deltaSec), "領先目標 17 分 06 秒")
    }

    func test_steadyPace_behindTarget() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 3)    // 3 m/s = 5:33/km
        guard let p = e.estimate(input(distance: 3_000, moving: 1_000)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 1_000.0 / 3, accuracy: 1e-6)
        // 1000 + 18.0975 km × 333.33 s/km = 7032.5
        XCTAssertEqual(p.predictedFinishSec, 7_032.5, accuracy: 1e-6)
        XCTAssertEqual(p.deltaSec, 732.5, accuracy: 1e-6)
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(p.deltaSec), "落後目標 12 分 13 秒")
    }

    func test_blendsWindowPaceWithOverallAverage() {
        var e = FinishTimeEstimator()
        // 視窗內 4 m/s（250 s/km），全程平均 1200 s / 4 km = 300 s/km
        feed(&e, from: 1_000, to: 1_200, startDistance: 3_200, speed: 4)
        guard let p = e.estimate(input(distance: 4_000, moving: 1_200)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 250, accuracy: 1e-6)
        // 0.7 × 250 + 0.3 × 300 = 265
        XCTAssertEqual(p.blendedPaceSecPerKm ?? 0, 265, accuracy: 1e-6)
        XCTAssertEqual(p.predictedFinishSec, 1_200 + 17.0975 * 265, accuracy: 1e-6)
        XCTAssertEqual(p.deltaSec, 1_200 + 17.0975 * 265 - 6_300, accuracy: 1e-6)
    }

    // MARK: 不可用條件

    func test_underOneKm_isCalculating() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 240, startDistance: 0, speed: 3.75)
        XCTAssertEqual(e.estimate(input(distance: 900, moving: 240)), .unavailable(.distanceTooShort))
        XCTAssertEqual(e.estimate(input(distance: 999.9, moving: 240)), .unavailable(.distanceTooShort))
    }

    func test_paused_isCalculating() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 4)
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, paused: true)), .unavailable(.paused))
    }

    func test_notActive_isCalculating() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 4)
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, active: false)), .unavailable(.notActive))
    }

    func test_noSamples_isInsufficient() {
        let e = FinishTimeEstimator()
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000)), .unavailable(.insufficientSamples))
    }

    func test_windowSpanTooShort_isInsufficient() {
        var e = FinishTimeEstimator()
        feed(&e, from: 1_000, to: 1_030, startDistance: 3_880, speed: 4)    // 跨度 30 秒 < 60
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_030)), .unavailable(.insufficientSamples))
    }

    func test_windowDistanceTooSmall_isInsufficient() {
        var e = FinishTimeEstimator()
        feed(&e, from: 1_000, to: 1_060, startDistance: 3_910, speed: 1.5)  // 60 秒僅 90 m < 100
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_060)), .unavailable(.insufficientSamples))
    }

    func test_unstablePace_whenSecondHalfMuchSlower() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 90, startDistance: 3_000, speed: 4)            // 前半 250 s/km
        for t in 91...180 {                                                   // 後半 1.2 m/s ≈ 833 s/km
            e.record(movingSec: Double(t), distanceMeters: 3_360 + 1.2 * Double(t - 90))
        }
        XCTAssertEqual(e.estimate(input(distance: 3_468, moving: 1_000)), .unavailable(.unstablePace))
    }

    func test_unstablePace_whenStoppedInHalfWindow() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 90, startDistance: 3_000, speed: 4)
        feed(&e, from: 91, to: 180, startDistance: 3_360, speed: 0)           // 後半原地不動
        XCTAssertEqual(e.estimate(input(distance: 3_360, moving: 1_000)), .unavailable(.unstablePace))
    }

    func test_intervalPace_withinRatio_isAvailable() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 90, startDistance: 3_000, speed: 4)            // 250 s/km
        for t in 91...180 {                                                   // 2.7 m/s ≈ 370 s/km（比值 1.48）
            e.record(movingSec: Double(t), distanceMeters: 3_360 + 2.7 * Double(t - 90))
        }
        guard let p = e.estimate(input(distance: 3_603, moving: 1_000)).prediction else {
            return XCTFail("interval training should still produce an estimate")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 180.0 / 603 * 1000, accuracy: 1e-6)
    }

    func test_paceTooSlow_isOutOfRange() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 180, startDistance: 1_365, speed: 0.75)        // ≈ 1333 s/km > 1200
        XCTAssertEqual(e.estimate(input(distance: 1_500, moving: 1_000)), .unavailable(.paceOutOfRange))
    }

    func test_paceTooFast_isOutOfRange() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 180, startDistance: 3_200, speed: 10)          // 100 s/km < 120
        XCTAssertEqual(e.estimate(input(distance: 5_000, moving: 1_000)), .unavailable(.paceOutOfRange))
    }

    func test_overallPaceOutOfRange_isUnavailable() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 180, startDistance: 3_280, speed: 4)
        // 全程平均 100 s / 4 km = 25 s/km，不合理
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 100)), .unavailable(.paceOutOfRange))
    }

    func test_invalidInputs_nanInfNegative() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 4)
        XCTAssertEqual(e.estimate(input(distance: .nan, moving: 1_000)), .unavailable(.invalidInput))
        XCTAssertEqual(e.estimate(input(distance: .infinity, moving: 1_000)), .unavailable(.invalidInput))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: .nan)), .unavailable(.invalidInput))
        XCTAssertEqual(e.estimate(input(distance: -1, moving: 1_000)), .unavailable(.invalidInput))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: -5)), .unavailable(.invalidInput))
    }

    func test_invalidTargets() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 1_000, startDistance: 0, speed: 4)
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, targetDistance: 0)), .unavailable(.invalidTarget))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, targetDistance: -100)), .unavailable(.invalidTarget))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, targetDistance: .nan)), .unavailable(.invalidTarget))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, targetTime: 0)), .unavailable(.invalidTarget))
        XCTAssertEqual(e.estimate(input(distance: 4_000, moving: 1_000, targetTime: .infinity)), .unavailable(.invalidTarget))
    }

    // MARK: 已達目標距離

    func test_reachedTarget_usesMovingTime_ahead() {
        let e = FinishTimeEstimator()    // 不需樣本，不外推
        guard let p = e.estimate(input(distance: 21_100, moving: 6_200)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertTrue(p.hasReachedTarget)
        XCTAssertEqual(p.predictedFinishSec, 6_200)
        XCTAssertEqual(p.deltaSec, -100)
        XCTAssertNil(p.windowPaceSecPerKm)
        XCTAssertNil(p.blendedPaceSecPerKm)
    }

    func test_reachedTarget_exactDistance_behind() {
        let e = FinishTimeEstimator()
        guard let p = e.estimate(input(distance: 21_097.5, moving: 6_345)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertTrue(p.hasReachedTarget)
        XCTAssertEqual(p.predictedFinishSec, 6_345)
        XCTAssertEqual(p.deltaSec, 45)
    }

    func test_reachedTarget_whilePaused_isCalculating() {
        let e = FinishTimeEstimator()
        XCTAssertEqual(e.estimate(input(distance: 21_200, moving: 6_200, paused: true)), .unavailable(.paused))
    }

    // MARK: 視窗 / 樣本

    func test_window_oldSamplesSlideOut() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 300, startDistance: 0, speed: 2)        // 慢段 500 s/km
        feed(&e, from: 301, to: 480, startDistance: 604, speed: 4)    // 快段 250 s/km（d(300)=600 → d(301)=604）
        XCTAssertEqual(e.samples.first?.movingSec, 300)
        XCTAssertEqual(e.samples.count, 181)
        guard let p = e.estimate(input(distance: 1_320, moving: 480)).prediction else {
            return XCTFail("expected available")
        }
        // 視窗只剩快段：(1320 − 600) m / 180 s
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 250, accuracy: 1e-6)
        // 0.7 × 250 + 0.3 × (480 / 1.32)
        XCTAssertEqual(p.blendedPaceSecPerKm ?? 0, 0.7 * 250 + 0.3 * (480 / 1.32), accuracy: 1e-6)
    }

    func test_calibrationShift_keepsWindowPaceClean() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 600, startDistance: 0, speed: 4)
        e.shiftDistances(by: 300)                                     // 里程牌校正 +300 m
        XCTAssertEqual(e.samples.last?.distanceMeters ?? 0, 2_700, accuracy: 1e-9)
        feed(&e, from: 601, to: 780, startDistance: 2_704, speed: 4)
        guard let p = e.estimate(input(distance: 3_420, moving: 780)).prediction else {
            return XCTFail("expected available")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 250, accuracy: 1e-6)
    }

    func test_calibrationWithoutShift_wouldPolluteWindow() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 600, startDistance: 0, speed: 4)
        // 未平移：+300 m 跳變進入視窗，前半配速 ≈ 136 s/km、後半 250 s/km（比值 1.83 > 1.8）
        feed(&e, from: 601, to: 780, startDistance: 2_704, speed: 4)
        XCTAssertEqual(e.estimate(input(distance: 3_420, moving: 780)), .unavailable(.unstablePace))
    }

    func test_undoShift_restoresOriginalSamples() {
        var e = FinishTimeEstimator()
        feed(&e, from: 0, to: 600, startDistance: 0, speed: 4)
        let original = e.samples
        e.shiftDistances(by: 300)
        e.shiftDistances(by: -300)
        XCTAssertEqual(e.samples.count, original.count)
        XCTAssertEqual(e.samples.last?.distanceMeters ?? 0, 2_400, accuracy: 1e-9)
        XCTAssertEqual(e.samples.first?.distanceMeters ?? 0, original.first?.distanceMeters ?? -1, accuracy: 1e-9)
        e.shiftDistances(by: .nan)
        XCTAssertEqual(e.samples.last?.distanceMeters ?? 0, 2_400, accuracy: 1e-9)
    }

    func test_record_ignoresInvalidSamples() {
        var e = FinishTimeEstimator()
        e.record(movingSec: .nan, distanceMeters: 10)
        e.record(movingSec: 10, distanceMeters: .infinity)
        e.record(movingSec: -1, distanceMeters: 10)
        e.record(movingSec: 10, distanceMeters: -3)
        XCTAssertTrue(e.samples.isEmpty)
    }

    func test_record_resetsOnTimeOrDistanceRegression() {
        var e = FinishTimeEstimator()
        e.record(movingSec: 10, distanceMeters: 40)
        e.record(movingSec: 11, distanceMeters: 44)
        e.record(movingSec: 5, distanceMeters: 50)                    // 時間倒退
        XCTAssertEqual(e.samples, [FinishTimeEstimator.Sample(movingSec: 5, distanceMeters: 50)])
        e.record(movingSec: 6, distanceMeters: 54)
        e.record(movingSec: 7, distanceMeters: 20)                    // 未平移的距離倒退
        XCTAssertEqual(e.samples, [FinishTimeEstimator.Sample(movingSec: 7, distanceMeters: 20)])
    }

    func test_record_sameTimestampOverwrites_andResetClears() {
        var e = FinishTimeEstimator()
        e.record(movingSec: 10, distanceMeters: 40)
        e.record(movingSec: 10, distanceMeters: 42)
        XCTAssertEqual(e.samples, [FinishTimeEstimator.Sample(movingSec: 10, distanceMeters: 42)])
        e.reset()
        XCTAssertTrue(e.samples.isEmpty)
    }

    // MARK: 文案

    func test_deltaDescription() {
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(0.4), "與目標相同")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(-0.49), "與目標相同")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(-45.4), "領先目標 45 秒")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(59.6), "落後目標 1 分 00 秒")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(125), "落後目標 2 分 05 秒")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(.nan), "--")
        XCTAssertEqual(FinishTimeEstimator.deltaDescription(1e20), "--")
    }

    func test_hmsFormat() {
        XCTAssertEqual(RunFormat.hms(6_300), "1:45:00")
        XCTAssertEqual(RunFormat.hms(2_700), "0:45:00")
        XCTAssertEqual(RunFormat.hms(5_274.375), "1:27:54")
        XCTAssertEqual(RunFormat.hms(.nan), "-:--:--")
        XCTAssertEqual(RunFormat.hms(-1), "-:--:--")
        XCTAssertEqual(RunFormat.hms(1e20), "-:--:--")
    }
}

// MARK: - Target Resolution

final class FinishTimeTargetTests: XCTestCase {

    func test_planOfficialDistance_overridesPreferences() {
        let prefs = RunningPreferences(targetFinishTimeSec: 12_600, targetDistanceMeters: 10_000)
        let t = FinishTimeTarget.resolve(planOfficialDistanceMeters: 42_195, preferences: prefs)
        XCTAssertEqual(t, FinishTimeTarget(timeSec: 12_600, distanceMeters: 42_195, distanceSource: .fuelingPlan))
    }

    func test_noPlanDistance_usesPreferences() {
        let prefs = RunningPreferences(targetFinishTimeSec: 3_000, targetDistanceMeters: 10_000)
        let t = FinishTimeTarget.resolve(planOfficialDistanceMeters: nil, preferences: prefs)
        XCTAssertEqual(t, FinishTimeTarget(timeSec: 3_000, distanceMeters: 10_000, distanceSource: .preferences))
    }

    func test_invalidPlanDistance_fallsBackToPreferences() {
        let prefs = RunningPreferences()
        for bad in [0, -5, Double.nan, Double.infinity] {
            let t = FinishTimeTarget.resolve(planOfficialDistanceMeters: bad, preferences: prefs)
            XCTAssertEqual(t.distanceSource, .preferences, "plan distance \(bad)")
            XCTAssertEqual(t.distanceMeters, 21_097.5)
            XCTAssertEqual(t.timeSec, 6_300)
        }
    }

    func test_templatePlan_resolvesHalfMarathonFromPlan() {
        let plan = FuelingPlan.nationalHighwayHalfMarathonTemplate()
        let prefs = RunningPreferences(targetDistanceMeters: 5_000)
        let t = FinishTimeTarget.resolve(planOfficialDistanceMeters: plan.officialDistanceMeters, preferences: prefs)
        XCTAssertEqual(t.distanceMeters, 21_097.5)
        XCTAssertEqual(t.distanceSource, .fuelingPlan)
    }
}

// MARK: - Preferences

final class FinishTimePreferencesTests: XCTestCase {

    func test_defaults() {
        let p = RunningPreferences()
        XCTAssertEqual(p.targetFinishTimeSec, 6_300)
        XCTAssertEqual(p.targetDistanceMeters, 21_097.5)
    }

    func test_legacyJSON_decodesWithDefaults_andKeepsExistingFields() throws {
        let id = UUID()
        let json = """
        {"highHRThresholdBpm":168,"kmSplitAnnouncementEnabled":false,"targetPaceSecPerKm":300,"selectedFuelingPlanID":"\(id.uuidString)"}
        """
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.highHRThresholdBpm, 168)
        XCTAssertFalse(p.kmSplitAnnouncementEnabled)
        XCTAssertEqual(p.targetPaceSecPerKm, 300)
        XCTAssertEqual(p.selectedFuelingPlanID, id)
        XCTAssertEqual(p.targetFinishTimeSec, 6_300)
        XCTAssertEqual(p.targetDistanceMeters, 21_097.5)
    }

    func test_decode_clampsOutOfRangeValues() throws {
        let json = #"{"targetFinishTimeSec":10,"targetDistanceMeters":500000}"#
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.targetFinishTimeSec, 600)
        XCTAssertEqual(p.targetDistanceMeters, 100_000)
    }

    func test_decode_wrongTypes_fallBackToDefaults() throws {
        let json = #"{"highHRThresholdBpm":170,"targetFinishTimeSec":"1:45:00","targetDistanceMeters":"half"}"#
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.highHRThresholdBpm, 170)
        XCTAssertEqual(p.targetFinishTimeSec, 6_300)
        XCTAssertEqual(p.targetDistanceMeters, 21_097.5)
    }

    func test_init_clamps_andNonFiniteDistanceFallsBack() {
        XCTAssertEqual(RunningPreferences(targetFinishTimeSec: 100_000).targetFinishTimeSec, 43_200)
        XCTAssertEqual(RunningPreferences(targetFinishTimeSec: -1).targetFinishTimeSec, 600)
        XCTAssertEqual(RunningPreferences(targetDistanceMeters: 200).targetDistanceMeters, 1_000)
        XCTAssertEqual(RunningPreferences(targetDistanceMeters: .nan).targetDistanceMeters, 21_097.5)
        XCTAssertEqual(RunningPreferences(targetDistanceMeters: .infinity).targetDistanceMeters, 21_097.5)
    }

    func test_roundTrip_preservesFractionalDistance_andStepKeepsTail() throws {
        let p = RunningPreferences(targetFinishTimeSec: 6_270, targetDistanceMeters: 21_097.5)
        let decoded = try JSONDecoder().decode(RunningPreferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(decoded, p)
        XCTAssertEqual(decoded.targetDistanceMeters, 21_097.5)
        // 設定頁 Stepper 只加減步進，不對齊整數
        let stepped = RunningPreferences.clampedTargetDistance(21_097.5 + RunningPreferences.targetDistanceStepMeters)
        XCTAssertEqual(stepped, 21_197.5)
        XCTAssertEqual(RunFormat.km(21_097.5), "21.10")
    }

    func test_store_persistsNewFields() {
        let defaults = makeFinishDefaults()
        let store = SportSettingsStore(defaults: defaults)
        store.running.targetFinishTimeSec = 5_400
        store.running.targetDistanceMeters = 42_195
        let reloaded = SportSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.running.targetFinishTimeSec, 5_400)
        XCTAssertEqual(reloaded.running.targetDistanceMeters, 42_195)
    }

    func test_distancePresets() {
        XCTAssertEqual(RunningTargetDistancePreset.halfMarathon.meters, 21_097.5)
        XCTAssertEqual(RunningTargetDistancePreset.marathon.meters, 42_195)
        for preset in RunningTargetDistancePreset.allCases {
            XCTAssertTrue(RunningPreferences.targetDistanceMetersRange.contains(preset.meters))
        }
    }
}

// MARK: - Controller Wiring

final class FinishTimeControllerTests: XCTestCase {

    private var store: SessionCheckpointStore!

    override func setUp() {
        super.setUp()
        store = SessionCheckpointStore(defaults: makeFinishDefaults(name))
    }

    private func makeController() -> RunningSessionController {
        let c = RunningSessionController(checkpointStore: store)
        c.onAnnouncement = { _ in }
        c.onStopAnnouncements = {}
        return c
    }

    private let t0 = Date(timeIntervalSince1970: 3_000_000)

    func test_start_resolvesTargetFromPreferences_andStartsCalculating() {
        let c = makeController()
        let prefs = RunningPreferences(targetFinishTimeSec: 3_000, targetDistanceMeters: 10_000)
        XCTAssertNil(c.finishTarget)
        c.start(plan: nil, preferences: prefs, now: t0)
        XCTAssertEqual(c.finishTarget, FinishTimeTarget(timeSec: 3_000, distanceMeters: 10_000,
                                                        distanceSource: .preferences))
        XCTAssertEqual(c.finishEstimate, .unavailable(.distanceTooShort))
    }

    func test_steadyRun_producesEstimate() {
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }    // ≈ 1197 m

        guard let p = c.finishEstimate.prediction else {
            return XCTFail("expected available, got \(c.finishEstimate)")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 1_000.0 / 3, accuracy: 0.5)
        let eff = c.effectiveDistanceMeters
        let moving = c.movingDurationSec
        let blended = 0.7 * (p.windowPaceSecPerKm ?? 0) + 0.3 * (moving / eff * 1000)
        XCTAssertEqual(p.predictedFinishSec, moving + (21_097.5 - eff) / 1000 * blended, accuracy: 0.01)
        XCTAssertEqual(p.deltaSec, p.predictedFinishSec - 6_300, accuracy: 1e-6)
    }

    func test_calibration_shiftsSamples_soEstimateStaysAvailable() {
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }
        // 對齊 1 km：約 −197 m（±350 m 內直接套用）
        guard case .applied = c.calibrate(targetKm: 1, entry: .quickButton, confirmed: false, now: drv.now) else {
            return XCTFail("expected applied")
        }
        for _ in 0..<5 { drv.step(c) }
        // 未平移時距離倒退會清空視窗而變「計算中」；平移後配速維持 3 m/s
        guard let p = c.finishEstimate.prediction else {
            return XCTFail("expected available after calibration, got \(c.finishEstimate)")
        }
        XCTAssertEqual(p.windowPaceSecPerKm ?? 0, 1_000.0 / 3, accuracy: 0.5)

        // Undo（8 秒視窗內）同樣平移，+197 m 跳變不進入視窗
        XCTAssertTrue(c.undoCalibration(now: drv.now))
        for _ in 0..<5 { drv.step(c) }
        XCTAssertEqual(c.finishEstimate.prediction?.windowPaceSecPerKm ?? 0, 1_000.0 / 3, accuracy: 0.5)
    }

    func test_pause_isCalculating_andResumeClearsWindow() {
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }
        XCTAssertNotNil(c.finishEstimate.prediction)

        c.pause(now: drv.now)
        XCTAssertEqual(c.finishEstimate, .unavailable(.paused))
        c.resume(now: drv.now)
        XCTAssertEqual(c.finishEstimate, .unavailable(.insufficientSamples))

        for _ in 0..<70 { drv.step(c) }
        XCTAssertNotNil(c.finishEstimate.prediction, "window refilled after resume: \(c.finishEstimate)")
    }

    func test_finish_clearsEstimateAndTarget() {
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }
        XCTAssertNotNil(c.finishEstimate.prediction)
        XCTAssertNotNil(c.finish(now: drv.now))
        XCTAssertEqual(c.finishEstimate, .unavailable(.notActive))
        XCTAssertNil(c.finishTarget)
    }

    func test_discard_clearsEstimateAndTarget() {
        let c = makeController()
        c.start(plan: nil, preferences: RunningPreferences(), now: t0)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }
        c.discard()
        XCTAssertEqual(c.finishEstimate, .unavailable(.notActive))
        XCTAssertNil(c.finishTarget)
    }

    func test_restore_usesPlanDistanceFromCheckpoint_andStartsWithEmptyWindow() {
        let c = makeController()
        let plan = FuelingPlan(name: "全馬", officialDistanceMeters: 42_195)
        c.start(plan: plan, preferences: RunningPreferences(), now: t0)
        XCTAssertEqual(c.finishTarget?.distanceMeters, 42_195)
        XCTAssertEqual(c.finishTarget?.distanceSource, .fuelingPlan)
        var drv = FinishRunDriver(t0: t0)
        for _ in 0..<400 { drv.step(c) }
        c.pause(now: drv.now)
        guard let cp = store.load() else { return XCTFail("missing checkpoint") }

        let restored = makeController()
        let prefs = RunningPreferences(targetFinishTimeSec: 12_600, targetDistanceMeters: 10_000)
        XCTAssertTrue(restored.restore(from: cp, preferences: prefs, now: drv.now.addingTimeInterval(5)))
        XCTAssertEqual(restored.finishTarget, FinishTimeTarget(timeSec: 12_600, distanceMeters: 42_195,
                                                               distanceSource: .fuelingPlan))
        XCTAssertEqual(restored.finishEstimate, .unavailable(.paused))
        restored.resume(now: drv.now.addingTimeInterval(5))
        XCTAssertEqual(restored.finishEstimate, .unavailable(.insufficientSamples))
    }
}
