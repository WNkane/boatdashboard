import XCTest
#if canImport(ActivityKit)
import ActivityKit
#endif
@testable import boatDashboard

// MARK: - Helpers

private func makeSnapshot(
    pace: Double? = 300,
    distance: Double = 5_000,
    heartRate: Int? = 152,
    remain: Double? = 850,
    stationName: String? = "10公里水站",
    isPaused: Bool = false,
    movingSec: Double = 1_500
) -> RunningLiveActivitySnapshot {
    RunningLiveActivitySnapshot.make(
        paceSecPerKm: pace,
        distanceMeters: distance,
        heartRate: heartRate,
        nextStationRemainMeters: remain,
        nextStationName: stationName,
        isPaused: isPaused,
        movingDurationSec: movingSec
    )
}

// MARK: - Snapshot Mapping & Sanitization

final class RunningLiveActivitySnapshotTests: XCTestCase {

    func test_snapshot_validInputs_preservesAllValues() {
        let s = makeSnapshot(
            pace: 295.5,
            distance: 10_234.5,
            heartRate: 162,
            remain: 420.5,
            stationName: "10公里水站",
            isPaused: false,
            movingSec: 3_012.8
        )
        XCTAssertEqual(s.paceSecPerKm ?? -1, 295.5, accuracy: 1e-9)
        XCTAssertEqual(s.distanceMeters, 10_234.5, accuracy: 1e-9)
        XCTAssertEqual(s.heartRate, 162)
        XCTAssertEqual(s.nextStationRemainMeters ?? -1, 420.5, accuracy: 1e-9)
        XCTAssertEqual(s.nextStationName, "10公里水站")
        XCTAssertFalse(s.isPaused)
        XCTAssertEqual(s.movingDurationSec, 3_012)
    }

    func test_snapshot_distance_nanInfNegativeClampedToZero() {
        XCTAssertEqual(makeSnapshot(distance: .nan).distanceMeters, 0)
        XCTAssertEqual(makeSnapshot(distance: .infinity).distanceMeters, 0)
        XCTAssertEqual(makeSnapshot(distance: -.infinity).distanceMeters, 0)
        XCTAssertEqual(makeSnapshot(distance: -12.5).distanceMeters, 0)
        XCTAssertEqual(makeSnapshot(distance: 0).distanceMeters, 0)
    }

    func test_snapshot_pace_nilAndNonFiniteBecomeNil() {
        XCTAssertNil(makeSnapshot(pace: nil).paceSecPerKm)
        XCTAssertNil(makeSnapshot(pace: .nan).paceSecPerKm)
        XCTAssertNil(makeSnapshot(pace: .infinity).paceSecPerKm)
        XCTAssertNil(makeSnapshot(pace: -.infinity).paceSecPerKm)
    }

    func test_snapshot_pace_boundsInclusive_andOutOfRangeBecomeNil() {
        XCTAssertNil(makeSnapshot(pace: -300).paceSecPerKm)
        XCTAssertNil(makeSnapshot(pace: 0).paceSecPerKm)
        XCTAssertNil(makeSnapshot(pace: 59.99).paceSecPerKm)
        XCTAssertEqual(makeSnapshot(pace: 60).paceSecPerKm, 60)
        XCTAssertEqual(makeSnapshot(pace: 3_600).paceSecPerKm, 3_600)
        XCTAssertNil(makeSnapshot(pace: 3_600.01).paceSecPerKm)
    }

    func test_snapshot_heartRate_invalidValuesBecomeZero() {
        XCTAssertEqual(makeSnapshot(heartRate: nil).heartRate, 0)
        XCTAssertEqual(makeSnapshot(heartRate: 0).heartRate, 0)
        XCTAssertEqual(makeSnapshot(heartRate: -10).heartRate, 0)
        XCTAssertEqual(makeSnapshot(heartRate: 251).heartRate, 0)
        XCTAssertEqual(makeSnapshot(heartRate: 1).heartRate, 1)
        XCTAssertEqual(makeSnapshot(heartRate: 250).heartRate, 250)
    }

    func test_snapshot_nextStationRemain_nanInfBecomeNil_negativeClampedToZero() {
        XCTAssertNil(makeSnapshot(remain: nil).nextStationRemainMeters)
        XCTAssertNil(makeSnapshot(remain: .nan).nextStationRemainMeters)
        XCTAssertNil(makeSnapshot(remain: .infinity).nextStationRemainMeters)
        XCTAssertNil(makeSnapshot(remain: -.infinity).nextStationRemainMeters)
        XCTAssertEqual(makeSnapshot(remain: -5).nextStationRemainMeters, 0)
        XCTAssertEqual(makeSnapshot(remain: 0).nextStationRemainMeters, 0)
    }

    func test_snapshot_nextStationName_clearedWhenRemainNilOrBlank_andTrimmed() {
        // remain nil → 即使傳入站名也要清成 nil
        let noRemain = makeSnapshot(remain: nil, stationName: "5公里水站")
        XCTAssertNil(noRemain.nextStationRemainMeters)
        XCTAssertNil(noRemain.nextStationName)

        // remain NaN → 消毒後為 nil，站名一併清成 nil
        let nanRemain = makeSnapshot(remain: .nan, stationName: "5公里水站")
        XCTAssertNil(nanRemain.nextStationRemainMeters)
        XCTAssertNil(nanRemain.nextStationName)

        // 空白站名 → nil（remain 保留）
        let blankName = makeSnapshot(remain: 300, stationName: "   \n\t ")
        XCTAssertEqual(blankName.nextStationRemainMeters, 300)
        XCTAssertNil(blankName.nextStationName)

        // 前後空白修剪
        let trimmed = makeSnapshot(remain: 300, stationName: "  15公里水站 \n")
        XCTAssertEqual(trimmed.nextStationName, "15公里水站")
    }

    func test_snapshot_isPaused_passesThrough() {
        XCTAssertTrue(makeSnapshot(isPaused: true).isPaused)
        XCTAssertFalse(makeSnapshot(isPaused: false).isPaused)
    }

    func test_snapshot_movingDuration_negativeNanInfAndOverflowSafe() {
        XCTAssertEqual(makeSnapshot(movingSec: -10).movingDurationSec, 0)
        XCTAssertEqual(makeSnapshot(movingSec: .nan).movingDurationSec, 0)
        XCTAssertEqual(makeSnapshot(movingSec: .infinity).movingDurationSec, 0)
        XCTAssertEqual(makeSnapshot(movingSec: -.infinity).movingDurationSec, 0)
        XCTAssertEqual(makeSnapshot(movingSec: 0).movingDurationSec, 0)
        XCTAssertEqual(makeSnapshot(movingSec: 1e20).movingDurationSec, Int(Int32.max))
    }

    func test_snapshot_sanitizedPlanName_trimsAndClearsBlank() {
        XCTAssertNil(RunningLiveActivitySnapshot.sanitizedPlanName(nil))
        XCTAssertNil(RunningLiveActivitySnapshot.sanitizedPlanName(""))
        XCTAssertNil(RunningLiveActivitySnapshot.sanitizedPlanName("  \t\n "))
        XCTAssertEqual(RunningLiveActivitySnapshot.sanitizedPlanName(" 國道馬半馬 "), "國道馬半馬")
    }
}

// MARK: - Throttle

final class RunningLiveActivityThrottleTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func test_throttle_firstUpdateAlwaysAllowed() {
        let throttle = RunningLiveActivityThrottle()
        XCTAssertTrue(throttle.shouldUpdate(now: t0, snapshot: makeSnapshot()))
    }

    func test_throttle_withinFiveSecondsBlockedEvenWithLargeChange() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot(pace: 300, distance: 1_000, heartRate: 150, remain: 800, movingSec: 300)
        throttle.record(now: t0, snapshot: base)

        let drasticallyChanged = makeSnapshot(
            pace: 240, distance: 2_000, heartRate: 180, remain: 100,
            stationName: "終點站", isPaused: true, movingSec: 600
        )
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(0), snapshot: drasticallyChanged))
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(4.99), snapshot: drasticallyChanged))
    }

    func test_throttle_afterFiveSecondsWithoutMeaningfulChangeBlocked() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot(pace: 300, distance: 1_000, heartRate: 150, remain: 800, movingSec: 300)
        throttle.record(now: t0, snapshot: base)

        let tinyChange = makeSnapshot(pace: 302.9, distance: 1_009.9, heartRate: 151, remain: 790.1, movingSec: 314)
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(5), snapshot: tinyChange))
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(14), snapshot: tinyChange))
    }

    func test_throttle_exactFiveSecondsWithMeaningfulChangeAllowed() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot(distance: 1_000)
        throttle.record(now: t0, snapshot: base)

        let next = makeSnapshot(distance: 1_010)
        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(5), snapshot: next))
    }

    func test_throttle_pauseStateChangeTriggers() {
        var throttle = RunningLiveActivityThrottle()
        let running = makeSnapshot(isPaused: false)
        throttle.record(now: t0, snapshot: running)

        let paused = makeSnapshot(isPaused: true)
        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(5), snapshot: paused))
    }

    func test_throttle_heartRateDeltaBoundaryAndZeroTransition() {
        var throttle = RunningLiveActivityThrottle()
        throttle.record(now: t0, snapshot: makeSnapshot(heartRate: 150))
        let t5 = t0.addingTimeInterval(5)

        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 151)))
        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 149)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 152)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 148)))

        // 0 <-> 有值（即使只差 1 bpm 也視為實質變化）
        throttle.record(now: t0, snapshot: makeSnapshot(heartRate: 0))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 1)))

        throttle.record(now: t0, snapshot: makeSnapshot(heartRate: 1))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(heartRate: 0)))
    }

    func test_throttle_distanceDeltaBoundary() {
        var throttle = RunningLiveActivityThrottle()
        throttle.record(now: t0, snapshot: makeSnapshot(distance: 5_000))
        let t5 = t0.addingTimeInterval(5)

        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(distance: 5_009.9)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(distance: 5_010.0)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(distance: 4_990.0)))
    }

    func test_throttle_paceDeltaBoundaryAndNilTransition() {
        var throttle = RunningLiveActivityThrottle()
        throttle.record(now: t0, snapshot: makeSnapshot(pace: 300))
        let t5 = t0.addingTimeInterval(5)

        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: 302.9)))
        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: 297.1)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: 303.0)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: 297.0)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: nil)))

        throttle.record(now: t0, snapshot: makeSnapshot(pace: nil))
        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: nil)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(pace: 300)))
    }

    func test_throttle_nextStationRemainDeltaBoundaryAndNilAndNameChange() {
        var throttle = RunningLiveActivityThrottle()
        throttle.record(now: t0, snapshot: makeSnapshot(remain: 800, stationName: "A站"))
        let t5 = t0.addingTimeInterval(5)

        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: 790.1, stationName: "A站")))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: 790.0, stationName: "A站")))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: 810.0, stationName: "A站")))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: 800, stationName: "B站")))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: nil, stationName: nil)))

        throttle.record(now: t0, snapshot: makeSnapshot(remain: nil, stationName: nil))
        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: nil, stationName: nil)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(remain: 500, stationName: "C站")))
    }

    func test_throttle_movingDurationDeltaBoundary() {
        var throttle = RunningLiveActivityThrottle()
        throttle.record(now: t0, snapshot: makeSnapshot(movingSec: 1_000))
        let t5 = t0.addingTimeInterval(5)

        XCTAssertFalse(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(movingSec: 1_014)))
        XCTAssertTrue(throttle.shouldUpdate(now: t5, snapshot: makeSnapshot(movingSec: 1_015)))
    }

    func test_throttle_forceBypassesIntervalAndNoChange() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot()
        throttle.record(now: t0, snapshot: base)

        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(1), snapshot: base, force: true))
    }

    func test_throttle_clockRollbackBlockedUnlessForced() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot(distance: 1_000)
        throttle.record(now: t0, snapshot: base)

        let changed = makeSnapshot(distance: 2_000)
        let earlier = t0.addingTimeInterval(-30)
        XCTAssertFalse(throttle.shouldUpdate(now: earlier, snapshot: changed, force: false))
        XCTAssertTrue(throttle.shouldUpdate(now: earlier, snapshot: changed, force: true))
    }

    func test_throttle_recordUpdatesBaseline() {
        var throttle = RunningLiveActivityThrottle()
        let s1 = makeSnapshot(distance: 1_000)
        let s2 = makeSnapshot(distance: 1_020)
        throttle.record(now: t0, snapshot: s1)
        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(5), snapshot: s2))

        throttle.record(now: t0.addingTimeInterval(5), snapshot: s2)
        // 相對新基準 s2 距離未滿 10m、間隔亦未滿 5s
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(9), snapshot: makeSnapshot(distance: 1_050)))
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(10), snapshot: makeSnapshot(distance: 1_025)))
        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(10), snapshot: makeSnapshot(distance: 1_030)))
    }

    func test_throttle_resetAllowsImmediateUpdate() {
        var throttle = RunningLiveActivityThrottle()
        let base = makeSnapshot()
        throttle.record(now: t0, snapshot: base)
        XCTAssertFalse(throttle.shouldUpdate(now: t0.addingTimeInterval(1), snapshot: base))

        throttle.reset()
        XCTAssertNil(throttle.lastUpdateAt)
        XCTAssertNil(throttle.lastSnapshot)
        XCTAssertTrue(throttle.shouldUpdate(now: t0.addingTimeInterval(1), snapshot: base))
    }
}

// MARK: - Reconciler

final class RunningLiveActivityReconcilerTests: XCTestCase {

    func test_reconciler_emptyExisting_returnsNilAdoptAndEmptyEnd() {
        let plan = RunningLiveActivityReconciler.plan(existing: [], currentSessionID: "S1")
        XCTAssertNil(plan.adoptActivityID)
        XCTAssertEqual(plan.endActivityIDs, [])
    }

    func test_reconciler_matchingSingleSession_adoptsAndEndsNone() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [(activityID: "A1", sessionID: "S1")],
            currentSessionID: "S1"
        )
        XCTAssertEqual(plan.adoptActivityID, "A1")
        XCTAssertEqual(plan.endActivityIDs, [])
    }

    func test_reconciler_duplicateSameSession_adoptsFirstAndEndsRest() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [
                (activityID: "A1", sessionID: "S1"),
                (activityID: "A2", sessionID: "S1"),
                (activityID: "A3", sessionID: "S1"),
            ],
            currentSessionID: "S1"
        )
        XCTAssertEqual(plan.adoptActivityID, "A1")
        XCTAssertEqual(plan.endActivityIDs, ["A2", "A3"])
    }

    func test_reconciler_mixedMatchingAndOtherSessions_adoptsFirstMatchingAndEndsAllOthers() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [
                (activityID: "A0", sessionID: "OLD"),
                (activityID: "A1", sessionID: "S1"),
                (activityID: "A2", sessionID: "OLD2"),
                (activityID: "A3", sessionID: "S1"),
            ],
            currentSessionID: "S1"
        )
        XCTAssertEqual(plan.adoptActivityID, "A1")
        XCTAssertEqual(plan.endActivityIDs, ["A0", "A2", "A3"])
    }

    func test_reconciler_noMatchingSession_adoptsNilAndEndsAll() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [
                (activityID: "A1", sessionID: "OLD1"),
                (activityID: "A2", sessionID: "OLD2"),
            ],
            currentSessionID: "NEW"
        )
        XCTAssertNil(plan.adoptActivityID)
        XCTAssertEqual(plan.endActivityIDs, ["A1", "A2"])
    }

    func test_reconciler_currentSessionNil_endsAll() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [
                (activityID: "A1", sessionID: "S1"),
                (activityID: "A2", sessionID: "S2"),
            ],
            currentSessionID: nil
        )
        XCTAssertNil(plan.adoptActivityID)
        XCTAssertEqual(plan.endActivityIDs, ["A1", "A2"])
    }

    func test_reconciler_currentSessionEmpty_endsAll() {
        let plan = RunningLiveActivityReconciler.plan(
            existing: [(activityID: "A1", sessionID: "")],
            currentSessionID: ""
        )
        XCTAssertNil(plan.adoptActivityID)
        XCTAssertEqual(plan.endActivityIDs, ["A1"])
    }
}

// MARK: - StaleDate & ContentState Codable

final class RunningLiveActivityAttributesTests: XCTestCase {

    func test_staleDate_running_isTenMinutesAhead() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stale = RunningLiveActivityManager.staleDate(for: makeSnapshot(isPaused: false), now: now)
        XCTAssertEqual(stale, now.addingTimeInterval(600))
    }

    func test_staleDate_paused_isNil() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stale = RunningLiveActivityManager.staleDate(for: makeSnapshot(isPaused: true), now: now)
        XCTAssertNil(stale)
    }

    #if canImport(ActivityKit)
    func test_contentState_codableRoundTrip_fullValues() throws {
        let state = RunningActivityAttributes.ContentState(
            paceSecPerKm: 298.5,
            distanceMeters: 12_345.6,
            heartRate: 164,
            nextStationRemainMeters: 650.25,
            nextStationName: "15公里水站",
            isPaused: false,
            movingDurationSec: 3_680
        )
        let data = try JSONEncoder().encode(state)
        XCTAssertFalse(data.isEmpty)

        let decoded = try JSONDecoder().decode(RunningActivityAttributes.ContentState.self, from: data)
        XCTAssertEqual(decoded, state)
    }

    func test_contentState_codableRoundTrip_nilOptionals() throws {
        let state = RunningActivityAttributes.ContentState(
            paceSecPerKm: nil,
            distanceMeters: 0,
            heartRate: 0,
            nextStationRemainMeters: nil,
            nextStationName: nil,
            isPaused: true,
            movingDurationSec: 42
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(RunningActivityAttributes.ContentState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertNil(decoded.paceSecPerKm)
        XCTAssertNil(decoded.nextStationRemainMeters)
        XCTAssertNil(decoded.nextStationName)
        XCTAssertTrue(decoded.isPaused)
    }

    func test_snapshot_contentStateConversion_matchesAllFields() {
        let snapshot = makeSnapshot(
            pace: 310,
            distance: 4_200,
            heartRate: 158,
            remain: 800,
            stationName: "5公里水站",
            isPaused: true,
            movingSec: 1_302
        )
        let state = snapshot.contentState
        XCTAssertEqual(state.paceSecPerKm, 310)
        XCTAssertEqual(state.distanceMeters, 4_200)
        XCTAssertEqual(state.heartRate, 158)
        XCTAssertEqual(state.nextStationRemainMeters, 800)
        XCTAssertEqual(state.nextStationName, "5公里水站")
        XCTAssertTrue(state.isPaused)
        XCTAssertEqual(state.movingDurationSec, 1_302)
    }
    #endif
}
