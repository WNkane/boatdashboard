import XCTest
@testable import boatDashboard

// MARK: - Helpers

private func makeDriftDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "CardiacDriftAlertTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 合成一筆滾動評估（預設為配速穩定、資料新鮮：最近 60 秒 60 筆、最新樣本即評估時刻）
private func evaluation(_ t: Double, drift: Double, cv: Double = 0.02, half: Double? = 0.01,
                        samples: Int = 280, recent: Int = 60, age: Double = 0) -> CardiacDriftEvaluation {
    CardiacDriftEvaluation(movingElapsedSec: t,
                           driftPercent: drift / 1.5,
                           driftBpm: drift,
                           efBase: 3.4 / 150,
                           baselineMeanHeartRate: 150,
                           baselineMeanSpeedMps: 3.4,
                           rollingMeanHeartRate: 150 + drift,
                           rollingMeanSpeedMps: 3.4,
                           expectedHeartRate: 150,
                           sampleCount: samples,
                           speedCoefficientOfVariation: cv,
                           halfSpeedChangeRatio: half,
                           recentIntervalSampleCount: recent,
                           latestSampleAgeSec: age)
}

/// 自 t0 起每 60 秒一筆評估，依序套用 drifts；回傳每筆判定
private func feed(_ e: inout CardiacDriftAlertEngine, from t0: Double, drifts: [Double],
                  sustainedHigh: Bool = false) -> [CardiacDriftAlertDecision] {
    drifts.enumerated().map { i, d in
        e.evaluate(evaluation(t0 + Double(i) * 60, drift: d), isHighHeartRateSustained: sustainedHigh)
    }
}

/// 以 3 m/s 向北前進的 1Hz 定位序列驅動控制器（移動時間 = 已走秒數，無暫停時）
private struct DriftRunDriver {
    static let stepMeters = 3.0
    let t0: Date
    var lat = 25.0
    let lon = 121.5
    var second = 0

    init(t0: Date) { self.t0 = t0 }

    mutating func step(_ c: RunningSessionController, heartRate: Int?) {
        second += 1
        lat += Self.stepMeters / 111_195.08
        let now = t0.addingTimeInterval(Double(second))
        c.ingest(fix: DistanceFix(timestamp: now, latitude: lat, longitude: lon,
                                  horizontalAccuracy: 5, speedMps: Self.stepMeters), now: now)
        c.tick(now: now, heartRateBpm: heartRate, cadenceSpm: nil)
    }

    var now: Date { t0.addingTimeInterval(Double(second)) }
}

private extension Array where Element == RunningAnnouncement {
    var driftAlerts: [Int] {
        compactMap { if case let .cardiacDrift(bpm) = $0 { return bpm }; return nil }
    }
    var highHeartRateAlerts: Int {
        filter { if case .highHeartRate = $0 { return true }; return false }.count
    }
}

// MARK: - Tracker evaluation output

final class CardiacDriftEvaluationTests: XCTestCase {

    private func run(_ t: inout CardiacDriftTracker, from: Int, to: Int,
                     speed: Double, hr: Int) -> [CardiacDriftEvaluation] {
        var out: [CardiacDriftEvaluation] = []
        for s in from..<to {
            if let e = t.ingest(CardiacDriftSample(movingElapsedSec: Double(s), speedMps: speed, heartRateBpm: hr)) {
                out.append(e)
            }
        }
        return out
    }

    func test_samePace_hrPlus10_driftBpmIs10() throws {
        var t = CardiacDriftTracker()
        XCTAssertTrue(run(&t, from: 0, to: 1_321, speed: 3.4, hr: 150).isEmpty, "基準建立前不產生評估")
        let evals = run(&t, from: 1_321, to: 1_800, speed: 3.4, hr: 160)
        let last = try XCTUnwrap(evals.last)
        // 最後一次評估於 1740：最近 60 秒（1681…1740）共 60 筆有效樣本，最新樣本即評估時刻
        XCTAssertEqual(last.movingElapsedSec, 1_740)
        XCTAssertEqual(last.recentIntervalSampleCount, 60)
        XCTAssertEqual(last.latestSampleAgeSec, 0, accuracy: 1e-9)
        XCTAssertEqual(last.driftBpm, 10, accuracy: 0.01)
        XCTAssertEqual(last.expectedHeartRate, 150, accuracy: 0.01)
        XCTAssertEqual(last.baselineMeanHeartRate ?? 0, 150, accuracy: 0.01)
        XCTAssertEqual(last.rollingMeanHeartRate, 160, accuracy: 0.01)
        XCTAssertEqual(last.speedCoefficientOfVariation, 0, accuracy: 1e-9)
        XCTAssertEqual(last.halfSpeedChangeRatio ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(last.driftPercent, t.latestDriftPercent ?? .nan, accuracy: 1e-9, "與既有 Drift% 紀錄一致")
    }

    func test_slowerPace_expectedHRAdjustsDown() throws {
        var t = CardiacDriftTracker()
        _ = run(&t, from: 0, to: 1_321, speed: 3.4, hr: 150)
        let evals = run(&t, from: 1_321, to: 1_800, speed: 3.0, hr: 150)
        let last = try XCTUnwrap(evals.last)
        // 期望心率 = 3.0 / (3.4/150) ≈ 132.35；同心率 150 → 漂移 ≈ +17.6
        XCTAssertEqual(last.expectedHeartRate, 3.0 / (3.4 / 150), accuracy: 0.01)
        XCTAssertEqual(last.driftBpm, 150 - 3.0 / (3.4 / 150), accuracy: 0.01)
    }

    func test_evaluationOnlyOnRollingSeconds_recordsUnchanged() {
        var t = CardiacDriftTracker()
        _ = run(&t, from: 0, to: 1_321, speed: 3.4, hr: 150)
        let evals = run(&t, from: 1_321, to: 1_621, speed: 3.4, hr: 155)
        XCTAssertEqual(evals.count, 5, "每 60 秒一次")
        XCTAssertEqual(evals.count, t.records.count, "每筆紀錄對應一次評估，既有紀錄行為不變")
        for (e, r) in zip(evals, t.records) {
            XCTAssertEqual(e.movingElapsedSec, r.movingElapsedSec)
            XCTAssertEqual(e.driftPercent, r.driftPercent, accuracy: 1e-12)
        }
    }

    /// 基準於 1320 建立（lastRollingAt = 1320），滾動評估於 1380、1440…
    /// 跑到 1380（含）後暫停；暫停樣本落在下一個滾動邊界 1440（1440 − 1380 = 60）也不得評估或新增紀錄
    func test_pausedSample_onRollingBoundary_returnsNil_noRecord() {
        var t = CardiacDriftTracker()
        let evals = run(&t, from: 0, to: 1_381, speed: 3.4, hr: 150)
        XCTAssertEqual(evals.map(\.movingElapsedSec), [1_380])
        XCTAssertEqual(t.records.count, 1)
        // 窗內（1140, 1440] 有 240 筆有效樣本：修正前此處會產生評估
        XCTAssertNil(t.ingest(CardiacDriftSample(movingElapsedSec: 1_440, speedMps: 0, heartRateBpm: 150, isPaused: true)))
        XCTAssertNil(t.ingest(CardiacDriftSample(movingElapsedSec: 1_500, speedMps: 0, heartRateBpm: 150, isPaused: true)))
        XCTAssertEqual(t.records.count, 1, "暫停中不新增 Drift% 紀錄")
    }

    /// 基準條件於暫停中達成時，延至恢復後下一個樣本才建立
    func test_pausedSample_defersBaselineUntilResume() {
        var t = CardiacDriftTracker()
        _ = run(&t, from: 0, to: 1_320, speed: 3.4, hr: 150)
        XCTAssertNil(t.ingest(CardiacDriftSample(movingElapsedSec: 1_320, speedMps: 0, heartRateBpm: 150, isPaused: true)))
        XCTAssertTrue(t.isDriftUnavailable, "暫停樣本不建立基準")
        t.resumeAfterPause()
        XCTAssertNil(t.ingest(CardiacDriftSample(movingElapsedSec: 1_320, speedMps: 3.4, heartRateBpm: 150)))
        XCTAssertFalse(t.isDriftUnavailable)
    }

    /// 心率斷線 60 秒：滾動窗仍以舊樣本湊滿 ≥ 210 筆而產生評估與紀錄（既有 shadow 行為），
    /// 但評估標記近期無新樣本，提醒引擎不得據以累積連續次數
    func test_hrDropout_evaluationMarksStaleData_andEngineDoesNotTrigger() {
        var t = CardiacDriftTracker()
        var e = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(thresholdBpm: 10))
        _ = run(&t, from: 0, to: 1_321, speed: 3.4, hr: 150)
        // 1380…1680 每 60 秒評估。1560 窗 = 60 筆 150 + 240 筆 162 → +9.6（未達）；
        // 1620、1680 窗全為 162 → +12，連續 2 次達標
        let fresh = run(&t, from: 1_321, to: 1_681, speed: 3.4, hr: 162)
        XCTAssertEqual(fresh.map(\.movingElapsedSec), [1_380, 1_440, 1_500, 1_560, 1_620, 1_680])
        let freshDecisions = fresh.map { e.evaluate($0, isHighHeartRateSustained: false) }
        XCTAssertFalse(freshDecisions.contains { $0.shouldAnnounce })
        XCTAssertEqual(e.consecutiveCount, 2)
        let recordsBefore = t.records.count

        // 1681…1740 心率斷線
        var stale: CardiacDriftEvaluation?
        for s in 1_681...1_740 {
            if let ev = t.ingest(CardiacDriftSample(movingElapsedSec: Double(s), speedMps: 3.4, heartRateBpm: nil)) {
                stale = ev
            }
        }
        guard let stale else { return XCTFail("窗內舊樣本 240 筆 ≥ 210，仍應產生評估") }
        XCTAssertEqual(stale.movingElapsedSec, 1_740)
        XCTAssertEqual(stale.recentIntervalSampleCount, 0)
        XCTAssertEqual(stale.latestSampleAgeSec, 60, accuracy: 1e-9)
        XCTAssertEqual(t.records.count, recordsBefore + 1, "Drift% 紀錄行為不變")

        let d = e.evaluate(stale, isHighHeartRateSustained: false)
        XCTAssertFalse(d.shouldAnnounce, "斷線期間不得以舊樣本補齊第 3 次")
        XCTAssertEqual(d.suppression, .noData)
        XCTAssertEqual(d.consecutiveCount, 0)
    }
}

// MARK: - Alert engine

final class CardiacDriftAlertEngineTests: XCTestCase {

    private func engine(enabled: Bool = true, threshold: Int = 10) -> CardiacDriftAlertEngine {
        CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(isEnabled: enabled, thresholdBpm: threshold))
    }

    // 觸發

    func test_threeConsecutiveAboveThreshold_triggersOnThird() {
        var e = engine()
        let d = feed(&e, from: 1_800, drifts: [10, 11, 12])
        XCTAssertEqual(d.map(\.shouldAnnounce), [false, false, true])
        XCTAssertEqual(d[0].suppression, .insufficientSustained)
        XCTAssertEqual(d[1].suppression, .insufficientSustained)
        XCTAssertNil(d[2].suppression)
        XCTAssertEqual(d[2].kind, .cardiacDrift)
        XCTAssertEqual(d[2].priority, .medium)
        XCTAssertEqual(d[2].driftBpm, 12)
        XCTAssertEqual(e.lastAlertMovingSec, 1_920)
    }

    // 不觸發

    func test_belowThreshold_neverTriggers() {
        var e = engine()
        let d = feed(&e, from: 1_800, drifts: [9.9, 9.9, 9.9, 9.9])
        XCTAssertFalse(d.contains { $0.shouldAnnounce })
        XCTAssertTrue(d.allSatisfy { $0.suppression == .belowThreshold })
    }

    func test_dipBelowThreshold_resetsConsecutive() {
        var e = engine()
        let d = feed(&e, from: 1_800, drifts: [12, 12, 8, 12, 12])
        XCTAssertFalse(d.contains { $0.shouldAnnounce }, "中途低於門檻即重新累計")
        XCTAssertEqual(d.last?.consecutiveCount, 2)
    }

    func test_evaluationGapOver150s_resetsConsecutive() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        // 漏 2 次評估（間隔 180 秒）
        let afterGap = e.evaluate(evaluation(2_040, drift: 12), isHighHeartRateSustained: false)
        XCTAssertFalse(afterGap.shouldAnnounce)
        XCTAssertEqual(afterGap.consecutiveCount, 1)
    }

    func test_evaluationGapOf120s_isTolerated() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        // 漏 1 次評估（間隔 120 秒）仍視為持續
        let d = e.evaluate(evaluation(1_980, drift: 12), isHighHeartRateSustained: false)
        XCTAssertTrue(d.shouldAnnounce)
    }

    func test_paceUnstable_byCV_orHalfRatio_suppressesAndResets() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        let byCV = e.evaluate(evaluation(1_920, drift: 15, cv: 0.15), isHighHeartRateSustained: false)
        XCTAssertEqual(byCV.suppression, .paceUnstable)
        XCTAssertEqual(byCV.consecutiveCount, 0)
        _ = feed(&e, from: 1_980, drifts: [12, 12])
        let byHalf = e.evaluate(CardiacDriftEvaluation(movingElapsedSec: 2_100, driftPercent: 8, driftBpm: 15,
                                                       efBase: 0.02, baselineMeanHeartRate: 150,
                                                       baselineMeanSpeedMps: 3, rollingMeanHeartRate: 165,
                                                       rollingMeanSpeedMps: 3, expectedHeartRate: 150,
                                                       sampleCount: 280, speedCoefficientOfVariation: 0.05,
                                                       halfSpeedChangeRatio: 0.12,
                                                       recentIntervalSampleCount: 60, latestSampleAgeSec: 0),
                                isHighHeartRateSustained: false)
        XCTAssertEqual(byHalf.suppression, .paceUnstable, "間歇跑（前後半速度差 > 8%）不觸發")
        XCTAssertEqual(byHalf.consecutiveCount, 0)
    }

    func test_resetConsecutive_onPause_requiresFreshThree() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        e.resetConsecutive()
        let d = feed(&e, from: 1_920, drifts: [12, 12, 12])
        XCTAssertEqual(d.map(\.shouldAnnounce), [false, false, true])
    }

    func test_noData_nonFiniteDrift_suppressesAndResets() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        let nan = e.evaluate(evaluation(1_920, drift: .nan), isHighHeartRateSustained: false)
        XCTAssertEqual(nan.suppression, .noData)
        XCTAssertNil(nan.driftBpm)
        XCTAssertEqual(nan.consecutiveCount, 0)
        let empty = e.evaluate(evaluation(1_980, drift: 12, samples: 0), isHighHeartRateSustained: false)
        XCTAssertEqual(empty.suppression, .noData)
        let negative = e.evaluate(evaluation(-60, drift: 12), isHighHeartRateSustained: false)
        XCTAssertEqual(negative.suppression, .noData, "評估時間 < 0 視為無效")
    }

    // 資料新鮮度（斷線 / 停步 / 步頻鎖定）

    func test_hrDropout60to90s_afterTwoAboveThreshold_doesNotTrigger() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        // 心率斷線 60 秒：窗內仍有舊樣本 ≥ 210，但最近 60 秒 0 筆、最新樣本 60 秒前
        let dropout60 = e.evaluate(evaluation(1_920, drift: 12, samples: 240, recent: 0, age: 60),
                                   isHighHeartRateSustained: false)
        XCTAssertFalse(dropout60.shouldAnnounce)
        XCTAssertEqual(dropout60.suppression, .noData)
        XCTAssertEqual(dropout60.consecutiveCount, 0)
        // 斷線約 89 秒：最近 60 秒僅剩斷線前 0 筆、恢復後尚未有樣本
        _ = feed(&e, from: 1_980, drifts: [12, 12])
        let dropout89 = e.evaluate(evaluation(2_100, drift: 12, samples: 211, recent: 0, age: 89),
                                   isHighHeartRateSustained: false)
        XCTAssertFalse(dropout89.shouldAnnounce)
        XCTAssertEqual(dropout89.suppression, .noData)
        // 恢復後需重新累積 3 次
        let after = feed(&e, from: 2_160, drifts: [12, 12, 12])
        XCTAssertEqual(after.map(\.shouldAnnounce), [false, false, true])
    }

    func test_stoppedOrCadenceLock_partialRecentSamples_doesNotTrigger() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        // 停步（speed = 0 → v30 低於下限）約 70 秒：最近 60 秒僅 10 筆、最新樣本 50 秒前
        let stopped = e.evaluate(evaluation(1_920, drift: 12, samples: 230, recent: 10, age: 50),
                                 isHighHeartRateSustained: false)
        XCTAssertFalse(stopped.shouldAnnounce)
        XCTAssertEqual(stopped.suppression, .noData)
        XCTAssertEqual(stopped.consecutiveCount, 0)
        // 無任何有效樣本（latestSampleAgeSec = .infinity）
        let none = e.evaluate(evaluation(1_980, drift: 12, recent: 0, age: .infinity), isHighHeartRateSustained: false)
        XCTAssertEqual(none.suppression, .noData)
    }

    func test_shortDropout_withinTolerance_stillTriggers() {
        // 邊界：最近 60 秒剛好 30 筆、最新樣本剛好 15 秒前 → 仍視為新鮮
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        let d = e.evaluate(evaluation(1_920, drift: 12, recent: 30, age: 15), isHighHeartRateSustained: false)
        XCTAssertTrue(d.shouldAnnounce)

        // 邊界外：29 筆或 15.1 秒 → noData
        var e2 = engine()
        _ = feed(&e2, from: 1_800, drifts: [12, 12])
        XCTAssertEqual(e2.evaluate(evaluation(1_920, drift: 12, recent: 29, age: 0),
                                   isHighHeartRateSustained: false).suppression, .noData)
        var e3 = engine()
        _ = feed(&e3, from: 1_800, drifts: [12, 12])
        XCTAssertEqual(e3.evaluate(evaluation(1_920, drift: 12, recent: 60, age: 15.1),
                                   isHighHeartRateSustained: false).suppression, .noData)
    }

    func test_duplicateTimestamp_doesNotDoubleCount() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        let dup = e.evaluate(evaluation(1_860, drift: 12), isHighHeartRateSustained: false)
        XCTAssertFalse(dup.shouldAnnounce, "重複時間戳不得湊成第 3 次")
        XCTAssertEqual(dup.consecutiveCount, 1)
    }

    func test_disabled_neverTriggers() {
        var e = engine(enabled: false)
        let d = feed(&e, from: 1_800, drifts: [20, 20, 20, 20])
        XCTAssertFalse(d.contains { $0.shouldAnnounce })
        XCTAssertTrue(d.allSatisfy { $0.suppression == .disabled })
        XCTAssertNil(e.lastAlertMovingSec)
    }

    func test_customThreshold() {
        var e = engine(threshold: 15)
        XCTAssertFalse(feed(&e, from: 1_800, drifts: [14, 14, 14]).contains { $0.shouldAnnounce })
        XCTAssertEqual(feed(&e, from: 1_980, drifts: [15, 15, 15]).map(\.shouldAnnounce), [false, false, true])
    }

    // 冷卻

    func test_cooldown_noRepeatWithin10min_thenRepeatsIfStillSustained() {
        var e = engine()
        // 1_800, 1_860, 1_920（播報）… 每 60 秒一次持續達門檻
        let d = feed(&e, from: 1_800, drifts: Array(repeating: 12, count: 14))
        let announcedAt = d.filter(\.shouldAnnounce).map(\.movingElapsedSec)
        XCTAssertEqual(announcedAt, [1_920, 2_520], "冷卻 600 秒後若仍持續達門檻再提醒")
        XCTAssertTrue(d.filter { $0.movingElapsedSec > 1_920 && $0.movingElapsedSec < 2_520 }
                        .allSatisfy { $0.suppression == .cooldown })
    }

    func test_afterCooldown_dipRequiresFreshThree() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12, 12])            // 1_920 播報
        _ = feed(&e, from: 1_980, drifts: Array(repeating: 12, count: 8))  // 冷卻中
        _ = e.evaluate(evaluation(2_460, drift: 5), isHighHeartRateSustained: false)  // 掉回門檻下
        let d = feed(&e, from: 2_520, drifts: [12, 12, 12])
        XCTAssertEqual(d.map(\.shouldAnnounce), [false, false, true])
    }

    // 高心率互斥

    func test_sustainedHighHR_suppresses_withoutConsumingCooldown() {
        var e = engine()
        let d = feed(&e, from: 1_800, drifts: [12, 12, 12, 12], sustainedHigh: true)
        XCTAssertFalse(d.contains { $0.shouldAnnounce })
        XCTAssertTrue(d.allSatisfy { $0.suppression == .suppressedByHighHeartRate && $0.consecutiveCount == 0 })
        XCTAssertNil(e.lastAlertMovingSec, "不消耗冷卻")
        // 高心率解除後需重新累積 3 次非高心率評估
        let after = feed(&e, from: 2_040, drifts: [12, 12, 12])
        XCTAssertEqual(after.map(\.shouldAnnounce), [false, false, true])
    }

    func test_highHRAlertWindow_3min_suppresses() {
        var e = engine()
        e.noteHighHeartRateAlert(atMovingSec: 1_900)
        // 1_800、1_860 窗外（計數 1、2）；1_920、1_980 在窗內 → 抑制並重置
        let d = feed(&e, from: 1_800, drifts: [12, 12, 12, 12])
        XCTAssertEqual(d[1].consecutiveCount, 2)
        XCTAssertEqual(d[2].suppression, .suppressedByHighHeartRate)
        XCTAssertEqual(d[3].suppression, .suppressedByHighHeartRate)
        XCTAssertEqual(d[3].consecutiveCount, 0)
        XCTAssertNil(e.lastAlertMovingSec)
        // 1_900 + 180 = 2_080：2_040 仍在窗內；2_100 起窗外，需重新累積 3 次 → 2_220 播報
        XCTAssertEqual(e.evaluate(evaluation(2_040, drift: 12), isHighHeartRateSustained: false).suppression,
                       .suppressedByHighHeartRate)
        let after = feed(&e, from: 2_100, drifts: [12, 12, 12])
        XCTAssertEqual(after.map(\.shouldAnnounce), [false, false, true])
        XCTAssertEqual(e.lastAlertMovingSec, 2_220)
    }

    /// 高心率回落後解除抑制：抑制期間多次達標皆被抑制，解除後第 1 次評估不得以過期累計立即播報
    func test_highHRRelease_noImmediateStaleAlert_requiresFreshThree() {
        var e = engine()
        // 抑制前已累積 2 次
        _ = feed(&e, from: 1_800, drifts: [12, 12])
        // 持續高心率 4 次評估（皆達門檻）
        let during = feed(&e, from: 1_920, drifts: [18, 20, 20, 18], sustainedHigh: true)
        XCTAssertTrue(during.allSatisfy { $0.suppression == .suppressedByHighHeartRate })
        XCTAssertEqual(e.consecutiveCount, 0)
        // 心率回落、解除抑制
        let after = feed(&e, from: 2_160, drifts: [14, 13, 12])
        XCTAssertFalse(after[0].shouldAnnounce, "解除後第 1 次評估不播")
        XCTAssertEqual(after[0].suppression, .insufficientSustained)
        XCTAssertEqual(after[0].consecutiveCount, 1)
        XCTAssertEqual(after.map(\.shouldAnnounce), [false, false, true], "連續 3 次非高心率達標才播")
        XCTAssertEqual(e.lastAlertMovingSec, 2_280)
    }

    /// 冷卻尾段遇高心率抑制：抑制排在冷卻判定之前，冷卻屆滿後不得沿用抑制前累計立即重播
    func test_cooldownTailHighHRSuppression_requiresFreshThreeAfterCooldown() {
        var e = engine()
        _ = feed(&e, from: 1_800, drifts: [12, 12, 12])            // 1_920 播報，冷卻至 2_520
        _ = feed(&e, from: 1_980, drifts: Array(repeating: 12, count: 8))  // 冷卻中累計至 2_400
        let suppressed = e.evaluate(evaluation(2_460, drift: 12), isHighHeartRateSustained: true)
        XCTAssertEqual(suppressed.suppression, .suppressedByHighHeartRate)
        XCTAssertEqual(suppressed.consecutiveCount, 0)
        XCTAssertEqual(e.lastAlertMovingSec, 1_920, "抑制不動冷卻起點")
        let after = feed(&e, from: 2_520, drifts: [12, 12, 12])    // 冷卻已屆滿，仍需重新累積 3 次
        XCTAssertEqual(after.map(\.shouldAnnounce), [false, false, true])
        XCTAssertEqual(e.lastAlertMovingSec, 2_640)
    }

    // 持久化

    func test_persistedState_restoresCooldownAndHighHRWindow() throws {
        var e = engine()
        e.noteHighHeartRateAlert(atMovingSec: 1_500)
        _ = feed(&e, from: 1_800, drifts: [12, 12, 12])
        let data = try JSONEncoder().encode(e.persistedState)
        let state = try JSONDecoder().decode(CardiacDriftAlertPersistedState.self, from: data)
        XCTAssertEqual(state.lastAlertMovingSec, 1_920)
        XCTAssertEqual(state.lastHighHeartRateAlertMovingSec, 1_500)

        var restored = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(), restored: state)
        XCTAssertEqual(restored.consecutiveCount, 0, "連續計數不持久化")
        let d = feed(&restored, from: 2_000, drifts: [12, 12, 12])
        XCTAssertEqual(d.last?.suppression, .cooldown, "復原後冷卻延續，不立即重播")
    }

    func test_persistedState_decodesEmptyJSON() throws {
        let s = try JSONDecoder().decode(CardiacDriftAlertPersistedState.self, from: Data("{}".utf8))
        XCTAssertNil(s.lastAlertMovingSec)
        XCTAssertNil(s.lastHighHeartRateAlertMovingSec)
    }

    func test_checkpoint_withoutDriftAlertState_decodesNil_andRoundTrips() throws {
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running,
                                         startedAt: Date(timeIntervalSince1970: 1_000))
        let legacy = try JSONDecoder().decode(ActiveSessionCheckpoint.self, from: JSONEncoder().encode(cp))
        XCTAssertNil(legacy.cardiacDriftAlertState, "舊版 checkpoint 無此欄位")
        cp.cardiacDriftAlertState = CardiacDriftAlertPersistedState(lastAlertMovingSec: 1_920,
                                                                    lastHighHeartRateAlertMovingSec: 1_500)
        let decoded = try JSONDecoder().decode(ActiveSessionCheckpoint.self, from: JSONEncoder().encode(cp))
        XCTAssertEqual(decoded.cardiacDriftAlertState, cp.cardiacDriftAlertState)
    }

    func test_checkpoint_corruptedDriftAlertState_decodesNil_sessionStillRestores() throws {
        let cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running,
                                         startedAt: Date(timeIntervalSince1970: 1_000))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(cp)) as? [String: Any])
        json["cardiacDriftAlertState"] = "corrupted"
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(ActiveSessionCheckpoint.self, from: data)
        XCTAssertNil(decoded.cardiacDriftAlertState, "欄位型別損毀時捨棄，等同無冷卻紀錄")
        XCTAssertEqual(decoded.activityUUID, cp.activityUUID, "主場次仍可復原")
    }
}

// MARK: - Preferences

final class CardiacDriftAlertPreferencesTests: XCTestCase {

    func test_defaults() {
        let p = RunningPreferences()
        XCTAssertTrue(p.driftAlertEnabled)
        XCTAssertEqual(p.driftAlertThresholdBpm, 10)
        XCTAssertEqual(RunningPreferences.driftAlertThresholdRange, 5...25)
        let config = CardiacDriftAlertConfig(preferences: p)
        XCTAssertTrue(config.isEnabled)
        XCTAssertEqual(config.thresholdBpm, 10)
        XCTAssertEqual(config.requiredConsecutive, 3)
        XCTAssertEqual(config.cooldownSec, 600)
    }

    func test_clamp() throws {
        XCTAssertEqual(RunningPreferences(driftAlertThresholdBpm: 1).driftAlertThresholdBpm, 5)
        XCTAssertEqual(RunningPreferences(driftAlertThresholdBpm: 99).driftAlertThresholdBpm, 25)
        XCTAssertEqual(RunningPreferences(driftAlertThresholdBpm: 12).driftAlertThresholdBpm, 12)
        let json = #"{"driftAlertThresholdBpm": 40}"#
        let decoded = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.driftAlertThresholdBpm, 25, "解碼時同樣夾到合法範圍")
    }

    func test_legacyJSON_withoutNewFields_usesDefaults() throws {
        let json = #"{"highHRThresholdBpm": 170, "kmSplitAnnouncementEnabled": false, "targetPaceSecPerKm": 300}"#
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.highHRThresholdBpm, 170)
        XCTAssertTrue(p.driftAlertEnabled)
        XCTAssertEqual(p.driftAlertThresholdBpm, 10)
    }

    func test_corruptedFields_fallBackToDefaults() throws {
        let json = #"{"highHRThresholdBpm": 170, "driftAlertEnabled": "yes", "driftAlertThresholdBpm": "ten"}"#
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.highHRThresholdBpm, 170, "其他欄位不受影響")
        XCTAssertTrue(p.driftAlertEnabled)
        XCTAssertEqual(p.driftAlertThresholdBpm, 10)
    }

    func test_roundTrip_throughSettingsStore() {
        let d = makeDriftDefaults()
        let store = SportSettingsStore(defaults: d)
        store.running.driftAlertEnabled = false
        store.running.driftAlertThresholdBpm = 15
        let reloaded = SportSettingsStore(defaults: d)
        XCTAssertFalse(reloaded.running.driftAlertEnabled)
        XCTAssertEqual(reloaded.running.driftAlertThresholdBpm, 15)
    }
}

// MARK: - Announcement queue (medium) & text

final class CardiacDriftAnnouncementTests: XCTestCase {

    private func item(_ t: String, _ p: AnnouncementPriority) -> AnnouncementQueue.Item {
        AnnouncementQueue.Item(text: t, priority: p)
    }

    func test_priorityOrdering() {
        XCTAssertTrue(AnnouncementPriority.low < .medium)
        XCTAssertTrue(AnnouncementPriority.medium < .high)
        XCTAssertEqual(RunningAnnouncement.cardiacDrift(driftBpm: 10).priority, .medium)
        XCTAssertEqual(RunningAnnouncement.kmSplit(km: 1, splitSec: 300, totalSec: 300).priority, .low)
        XCTAssertEqual(RunningAnnouncement.highHeartRate(bpm: 180).priority, .high)
        XCTAssertEqual(CyclingAnnouncement.start.priority, .low, "公路車優先級不回歸")
    }

    func test_medium_interruptsLow_keepsNewerPendingLow() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("km1", .low))
        _ = q.popNext()
        _ = q.enqueue(item("km2", .low))
        XCTAssertEqual(q.enqueue(item("漂移", .medium)), .interruptCurrent)
        XCTAssertEqual(q.pending, [item("漂移", .medium), item("km2", .low)])
    }

    func test_medium_queuesAfterHigh_andDoesNotInterruptHigh() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("心率", .high))
        _ = q.popNext()
        _ = q.enqueue(item("km", .low))
        _ = q.enqueue(item("水站", .high))
        XCTAssertEqual(q.enqueue(item("漂移", .medium)), .wait)
        XCTAssertEqual(q.pending, [item("水站", .high), item("漂移", .medium), item("km", .low)])
    }

    func test_high_interruptsMedium_keepsPendingMedium_dropsPendingLow() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("漂移1", .medium))
        _ = q.popNext()
        _ = q.enqueue(item("漂移2", .medium))
        _ = q.enqueue(item("km", .low))
        XCTAssertEqual(q.enqueue(item("心率", .high)), .interruptCurrent)
        XCTAssertEqual(q.pending, [item("心率", .high), item("漂移2", .medium)])
    }

    func test_pendingMedium_keepsOnlyLatest_andMediumDoesNotInterruptMedium() {
        var q = AnnouncementQueue()
        _ = q.enqueue(item("漂移1", .medium))
        _ = q.popNext()
        XCTAssertEqual(q.enqueue(item("漂移2", .medium)), .wait)
        XCTAssertEqual(q.enqueue(item("漂移3", .medium)), .wait)
        XCTAssertEqual(q.pending, [item("漂移3", .medium)])
    }

    func test_idleMedium_playsImmediately() {
        var q = AnnouncementQueue()
        XCTAssertEqual(q.enqueue(item("漂移", .medium)), .playNext)
        XCTAssertEqual(q.popNext(), item("漂移", .medium))
    }

    func test_text_andClamping() {
        XCTAssertEqual(RunningAnnouncementText.text(for: .cardiacDrift(driftBpm: 10)),
                       "心率漂移約上升10下，建議補水並適度降速")
        XCTAssertEqual(RunningAnnouncementText.text(for: .cardiacDrift(driftBpm: 0)),
                       "心率漂移約上升1下，建議補水並適度降速")
        XCTAssertEqual(RunningAnnouncementText.text(for: .cardiacDrift(driftBpm: 200)),
                       "心率漂移約上升60下，建議補水並適度降速")
        XCTAssertEqual(RunningAnnouncementText.spokenDriftBpm(12.4), 12)
        XCTAssertEqual(RunningAnnouncementText.spokenDriftBpm(12.5), 13)
        XCTAssertEqual(RunningAnnouncementText.spokenDriftBpm(.nan), 1)
        XCTAssertEqual(RunningAnnouncementText.spokenDriftBpm(1e12), 60)
    }
}

// MARK: - Controller integration

final class CardiacDriftAlertControllerTests: XCTestCase {

    private var defaults: UserDefaults!
    private var store: SessionCheckpointStore!
    private var spoken: [RunningAnnouncement] = []

    override func setUp() {
        super.setUp()
        defaults = makeDriftDefaults(name)
        store    = SessionCheckpointStore(defaults: defaults)
        spoken   = []
    }

    private func makeController() -> RunningSessionController {
        let c = RunningSessionController(checkpointStore: store)
        c.onAnnouncement = { [weak self] in self?.spoken.append($0) }
        return c
    }

    /// 心率 140 跑到基準建立（第 1320 秒），之後改為 elevatedHR
    private func run(_ c: RunningSessionController, _ drv: inout DriftRunDriver,
                     untilSecond end: Int, elevatedHR: Int = 152) {
        while drv.second < end {
            drv.step(c, heartRate: drv.second < 1_320 ? 140 : elevatedHR)
        }
    }

    private var prefs: RunningPreferences { RunningPreferences(kmSplitAnnouncementEnabled: false) }

    /// 同配速心率 +12：評估於 1380, 1440, … 秒；1620 起滾動窗全為 152 → 1620/1680/1740 連續 3 次 → 1740 播報
    func test_samePaceHRPlus12_announcesOnce_andPersistsCooldown() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: prefs, now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 1_730)
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "連續 3 次評估前不播報")
        run(c, &drv, untilSecond: 1_760)
        XCTAssertEqual(spoken.driftAlerts, [12])
        XCTAssertEqual(spoken.highHeartRateAlerts, 0)
        let saved = store.load()?.cardiacDriftAlertState?.lastAlertMovingSec
        XCTAssertEqual(saved ?? 0, 1_740, accuracy: 1, "播報即寫入 checkpoint")
        // 冷卻 10 分鐘內不重播
        run(c, &drv, untilSecond: 2_300)
        XCTAssertEqual(spoken.driftAlerts.count, 1)
        // 冷卻後仍持續達門檻 → 再提醒
        run(c, &drv, untilSecond: 2_400)
        XCTAssertEqual(spoken.driftAlerts.count, 2)
    }

    func test_disabledInPreferences_neverAnnounces() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(kmSplitAnnouncementEnabled: false, driftAlertEnabled: false),
                now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 2_000)
        XCTAssertTrue(spoken.driftAlerts.isEmpty)
    }

    func test_pauseResume_resetsConsecutive() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: prefs, now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 1_700)          // 1620、1680 已達門檻（2 次）
        c.pause(now: drv.now)
        drv.second += 30                          // 暫停 30 秒（移動時間凍結）
        c.resume(now: drv.now)
        // 恢復後移動時間 = second − 30；評估於移動時間 1740、1800、1860
        run(c, &drv, untilSecond: 1_700 + 30 + 110)   // 移動時間 1810：僅 2 次
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "暫停重置連續計數，不得於 1740 觸發")
        run(c, &drv, untilSecond: 1_700 + 30 + 170)   // 移動時間 1870：第 3 次
        XCTAssertEqual(spoken.driftAlerts.count, 1)
    }

    func test_highHRSustained_suppressesDrift_butHighHRStillAnnounced() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: RunningPreferences(highHRThresholdBpm: 150, kmSplitAnnouncementEnabled: false),
                now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 2_100)
        XCTAssertGreaterThan(spoken.highHeartRateAlerts, 0)
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "持續高心率中不播漂移")
        XCTAssertNil(store.load()?.cardiacDriftAlertState?.lastAlertMovingSec, "抑制不消耗冷卻")
    }

    func test_restore_keepsCooldown_noImmediateRepeat() throws {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: prefs, now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 1_760)
        XCTAssertEqual(spoken.driftAlerts.count, 1)
        let cp = try XCTUnwrap(store.load())

        // 模擬崩潰：新控制器由 checkpoint 復原（無停機時間）
        let c2 = makeController()
        XCTAssertTrue(c2.restore(from: cp, preferences: prefs, now: drv.now))
        run(c2, &drv, untilSecond: 2_300)
        XCTAssertEqual(spoken.driftAlerts.count, 1, "復原後冷卻延續")
        // 冷卻於移動時間約 2_340 結束；復原後滾動評估每 60 秒持續且皆達門檻，
        // 冷卻結束後的評估即再提醒（寬鬆上界 2_500，不綁定確切評估秒數）
        run(c2, &drv, untilSecond: 2_500)
        XCTAssertEqual(spoken.driftAlerts.count, 2, "冷卻結束後仍持續達門檻 → 再提醒")
    }

    /// 連續達標 2 次（1620、1680）後心率斷線 70 秒（1701…1770）：
    /// 1740 的滾動窗仍以舊樣本湊滿 ≥ 210 筆，但不得補齊第 3 次而播報
    func test_hrDropoutAfterTwoAboveThreshold_doesNotTrigger_thenRecovers() {
        let c = makeController()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        c.start(plan: nil, preferences: prefs, now: t0)
        var drv = DriftRunDriver(t0: t0)
        run(c, &drv, untilSecond: 1_700)          // 1620、1680 已達門檻（2 次）
        XCTAssertTrue(spoken.driftAlerts.isEmpty)
        while drv.second < 1_770 { drv.step(c, heartRate: nil) }
        run(c, &drv, untilSecond: 1_790)
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "斷線期間不得以舊樣本補齊連續次數（修正前於 1740 誤觸發）")
        // 恢復後需重新累積 3 次（最快 1800/1860/1920）
        run(c, &drv, untilSecond: 1_910)
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "恢復後未滿 3 次不播")
        run(c, &drv, untilSecond: 2_000)
        XCTAssertEqual(spoken.driftAlerts.count, 1, "恢復後重新連續達標即播報")
    }
}
