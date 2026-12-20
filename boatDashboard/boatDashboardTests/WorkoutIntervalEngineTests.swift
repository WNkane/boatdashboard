import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private let wt0 = Date(timeIntervalSince1970: 2_000_000)
private func wAt(_ sec: Double) -> Date { wt0.addingTimeInterval(sec) }

private func makeWorkoutDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "WorkoutIntervalEngineTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

private func timeSeg(_ sec: Int, hr: Int = 150) -> WorkoutInterval {
    WorkoutInterval(durationSeconds: sec, targetHeartRate: hr)
}

private func distSeg(_ meters: Double, estSec: Int = 120, hr: Int = 160) -> WorkoutInterval {
    WorkoutInterval(durationSeconds: estSec, targetHeartRate: hr, targetDistanceMeters: meters)
}

private func snapshot(_ intervals: [WorkoutInterval], name: String = "測試課表",
                      mode: SportMode = .running) -> WorkoutPlanSnapshot {
    WorkoutPlanSnapshot(planId: UUID(), planName: name, sportModeRaw: mode.rawValue, intervals: intervals)
}

private func engine(_ intervals: [WorkoutInterval]) -> WorkoutIntervalEngine {
    WorkoutIntervalEngine(plan: snapshot(intervals), movingSec: 0, totalDistanceMeters: 0)!
}

// MARK: - Engine

final class WorkoutIntervalEngineTests: XCTestCase {

    func test_emptyPlan_returnsNil() {
        XCTAssertNil(WorkoutIntervalEngine(plan: snapshot([]), movingSec: 0, totalDistanceMeters: 0))
    }

    func test_begin_emitsFirstSegment() {
        var e = engine([timeSeg(60), timeSeg(120)])
        XCTAssertEqual(e.begin(), [.segmentStarted(index: 0)])
        XCTAssertEqual(e.begin(), [], "begin 不可重複觸發")
    }

    func test_timeTrigger_switchesAtDuration() {
        var e = engine([timeSeg(60), timeSeg(120)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 59, totalDistanceMeters: 0), [])
        XCTAssertEqual(e.progress(movingSec: 59, totalDistanceMeters: 0).remainingSeconds, 1)
        XCTAssertEqual(e.advance(movingSec: 60, totalDistanceMeters: 0), [.segmentStarted(index: 1)])
        let p = e.progress(movingSec: 60, totalDistanceMeters: 0)
        XCTAssertEqual(p.currentIndex, 1)
        XCTAssertEqual(p.remainingSeconds, 120)
        XCTAssertNil(p.remainingMeters)
        XCTAssertNil(p.nextInterval)
        XCTAssertEqual(e.advance(movingSec: 180, totalDistanceMeters: 0), [.workoutCompleted])
        XCTAssertTrue(e.isCompleted)
        XCTAssertEqual(e.summary.completedSegments, 2)
    }

    func test_distanceTrigger_switchesAtMeters_independentOfTime() {
        var e = engine([distSeg(400, estSec: 10), distSeg(200)])
        _ = e.begin()
        // 時間遠超過預估秒數，距離未達仍不切換
        XCTAssertEqual(e.advance(movingSec: 500, totalDistanceMeters: 399), [])
        XCTAssertEqual(e.progress(movingSec: 500, totalDistanceMeters: 399).remainingMeters ?? -1, 1, accuracy: 1e-9)
        XCTAssertEqual(e.advance(movingSec: 501, totalDistanceMeters: 400), [.segmentStarted(index: 1)])
        let p = e.progress(movingSec: 501, totalDistanceMeters: 400)
        XCTAssertEqual(p.remainingMeters ?? -1, 200, accuracy: 1e-9)
        XCTAssertNil(p.remainingSeconds)
        XCTAssertEqual(e.records.first?.trigger, .distance)
        XCTAssertEqual(e.records.first?.targetMeters, 400)
        XCTAssertEqual(e.records.first?.actualMeters ?? 0, 400, accuracy: 1e-9)
    }

    func test_multiSegmentCrossing_carriesOverFromThresholdAnchors() {
        var e = engine([timeSeg(60), timeSeg(60), timeSeg(60), timeSeg(60)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 150, totalDistanceMeters: 0),
                       [.segmentStarted(index: 1), .segmentStarted(index: 2)])
        // 下一段錨點 = 前段錨點 + 門檻（120），不是 now（150）
        XCTAssertEqual(e.snapshot.segmentStartMovingSec, 120)
        XCTAssertEqual(e.progress(movingSec: 150, totalDistanceMeters: 0).remainingSeconds, 30)
        XCTAssertEqual(e.records.map(\.actualSeconds), [60, 60])
    }

    func test_multiSegmentCrossing_distance_carriesOver() {
        var e = engine([distSeg(100), distSeg(100), distSeg(100)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 30, totalDistanceMeters: 250),
                       [.segmentStarted(index: 1), .segmentStarted(index: 2)])
        XCTAssertEqual(e.progress(movingSec: 30, totalDistanceMeters: 250).remainingMeters ?? -1, 50, accuracy: 1e-9)
        XCTAssertEqual(e.records.map(\.actualMeters), [100, 100])
    }

    func test_crossingAllSegments_completes_boundedLoop() {
        var e = engine([timeSeg(10), distSeg(50), timeSeg(10)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 10_000, totalDistanceMeters: 10_000),
                       [.segmentStarted(index: 1), .segmentStarted(index: 2), .workoutCompleted])
        XCTAssertTrue(e.isCompleted)
        XCTAssertEqual(e.advance(movingSec: 20_000, totalDistanceMeters: 20_000), [])
    }

    func test_pauseFreeze_sameMovingSec_doesNotProgress() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 30, totalDistanceMeters: 100), [])
        let before = e.progress(movingSec: 30, totalDistanceMeters: 100)
        for _ in 0..<10 {
            XCTAssertEqual(e.advance(movingSec: 30, totalDistanceMeters: 100), [])
        }
        XCTAssertEqual(e.progress(movingSec: 30, totalDistanceMeters: 100), before)
        XCTAssertEqual(before.remainingSeconds, 30)
    }

    func test_invalidInputs_nanNegativeAndRegression_ignored() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 30, totalDistanceMeters: 100)
        XCTAssertEqual(e.advance(movingSec: .nan, totalDistanceMeters: .infinity), [])
        XCTAssertEqual(e.advance(movingSec: -5, totalDistanceMeters: -10), [])
        XCTAssertEqual(e.advance(movingSec: 10, totalDistanceMeters: 50), [], "倒退視為未前進")
        XCTAssertEqual(e.snapshot.lastMovingSec, 30)
        XCTAssertEqual(e.snapshot.lastDistanceMeters, 100)
        XCTAssertEqual(e.progress(movingSec: .nan, totalDistanceMeters: .nan).remainingSeconds, 30)
    }

    func test_zeroDurationSegments_completeImmediately_withoutInfiniteLoop() {
        var e = engine([timeSeg(0), timeSeg(0), timeSeg(60)])
        XCTAssertEqual(e.begin(), [.segmentStarted(index: 0), .segmentStarted(index: 1), .segmentStarted(index: 2)])
        XCTAssertEqual(e.currentIndex, 2)

        var allZero = engine([timeSeg(0), timeSeg(-5)])
        XCTAssertEqual(allZero.begin(), [.segmentStarted(index: 0), .segmentStarted(index: 1), .workoutCompleted])
        XCTAssertTrue(allZero.isCompleted)
    }

    func test_skip_recordsSkipped_andAnchorsNextAtNow() {
        var e = engine([timeSeg(60), timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 10, totalDistanceMeters: 30)
        XCTAssertEqual(e.skip(movingSec: 20, totalDistanceMeters: 50), [.segmentStarted(index: 1)])
        XCTAssertEqual(e.records.last?.result, .skipped)
        XCTAssertEqual(e.records.last?.actualSeconds, 20)
        XCTAssertEqual(e.records.last?.actualMeters, 50)
        XCTAssertEqual(e.progress(movingSec: 20, totalDistanceMeters: 50).remainingSeconds, 60)
    }

    func test_skipLastSegment_completesWorkout() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.skip(movingSec: 5, totalDistanceMeters: 0)
        XCTAssertEqual(e.skip(movingSec: 10, totalDistanceMeters: 0), [.workoutCompleted])
        XCTAssertTrue(e.isCompleted)
        XCTAssertEqual(e.summary.completedSegments, 0)
        XCTAssertEqual(e.summary.segments.map(\.result), [.skipped, .skipped])
        XCTAssertEqual(e.skip(movingSec: 20, totalDistanceMeters: 0), [], "完成後不可再跳段")
        XCTAssertNil(e.progress(movingSec: 20, totalDistanceMeters: 0).currentInterval)
    }

    func test_endEarly_summary() {
        var e = engine([timeSeg(60), distSeg(400), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 60, totalDistanceMeters: 200)
        XCTAssertEqual(e.endEarly(movingSec: 90, totalDistanceMeters: 300), [.workoutEndedEarly])
        XCTAssertTrue(e.isEndedEarly)
        XCTAssertFalse(e.isCompleted)
        XCTAssertEqual(e.advance(movingSec: 1_000, totalDistanceMeters: 5_000), [], "提前結束後不再推進")

        let s = e.summary
        XCTAssertEqual(s.totalSegments, 3)
        XCTAssertEqual(s.completedSegments, 1)
        XCTAssertTrue(s.isEndedEarly)
        XCTAssertEqual(s.segments.count, 2, "未執行的段落不記錄")
        XCTAssertEqual(s.segments[1].result, .endedEarly)
        XCTAssertEqual(s.segments[1].trigger, .distance)
        XCTAssertEqual(s.segments[1].actualSeconds, 30)
        XCTAssertEqual(s.segments[1].actualMeters, 100)

        let decoded = WorkoutExecutionSummary.decode(s.encodedJSON())
        XCTAssertEqual(decoded, s)
    }

    func test_finalSummary_marksCurrentSegmentEndedEarly_withoutMutating() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 70, totalDistanceMeters: 0)
        let s = e.finalSummary(movingSec: 80, totalDistanceMeters: 0)
        XCTAssertEqual(s.segments.map(\.result), [.completed, .endedEarly])
        XCTAssertFalse(e.isFinished, "finalSummary 不改變引擎狀態")
    }

    // 壓線：最後一次 tick 後 sub-second 內剛好達門檻即結束，應記為 completed（不是 endedEarly）

    func test_finalSummary_exactlyAtTimeThreshold_isCompleted() {
        var e = engine([timeSeg(60)])
        _ = e.begin()
        XCTAssertEqual(e.advance(movingSec: 59.6, totalDistanceMeters: 150), [])
        let s = e.finalSummary(movingSec: 60, totalDistanceMeters: 151)
        XCTAssertTrue(s.isCompleted)
        XCTAssertFalse(s.isEndedEarly)
        XCTAssertEqual(s.completedSegments, 1)
        XCTAssertEqual(s.segments.map(\.result), [.completed])
        XCTAssertEqual(s.segments.first?.actualSeconds, 60)
        XCTAssertFalse(e.isFinished, "finalSummary 不改變引擎狀態")
    }

    func test_finalSummary_exactlyAtDistanceThreshold_isCompleted() {
        var e = engine([timeSeg(60), distSeg(400)])
        _ = e.begin()
        _ = e.advance(movingSec: 60, totalDistanceMeters: 100)
        XCTAssertEqual(e.advance(movingSec: 150.4, totalDistanceMeters: 499.7), [])
        let s = e.finalSummary(movingSec: 150.9, totalDistanceMeters: 500)
        XCTAssertTrue(s.isCompleted)
        XCTAssertFalse(s.isEndedEarly)
        XCTAssertEqual(s.segments.map(\.result), [.completed, .completed])
        XCTAssertEqual(s.segments.last?.actualMeters ?? -1, 400, accuracy: 1e-9)
        XCTAssertFalse(e.isFinished)
    }

    func test_finalSummary_crossIntoNewSegmentAtEnd_doesNotWriteEmptyEndedEarly() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 59.5, totalDistanceMeters: 0)
        let s = e.finalSummary(movingSec: 60, totalDistanceMeters: 0)
        XCTAssertEqual(s.segments.map(\.result), [.completed], "新段 0 秒 0 公尺不寫入空的 endedEarly 段")
        XCTAssertTrue(s.isEndedEarly)
        XCTAssertFalse(s.isCompleted)
        XCTAssertEqual(s.completedSegments, 1)
    }

    func test_finalSummary_noProgressOnFirstSegment_writesNoEmptySegment() {
        let e = engine([timeSeg(60)])
        let s = e.finalSummary(movingSec: 0, totalDistanceMeters: 0)
        XCTAssertTrue(s.segments.isEmpty)
        XCTAssertTrue(s.isEndedEarly)
    }

    func test_finalSummary_distanceOnlyProgress_stillRecordsEndedEarly() {
        var e = engine([timeSeg(60), timeSeg(60)])
        _ = e.begin()
        _ = e.advance(movingSec: 60, totalDistanceMeters: 0)
        // 時間未前進但距離有前進：仍記錄目前段
        let s = e.finalSummary(movingSec: 60, totalDistanceMeters: 5)
        XCTAssertEqual(s.segments.map(\.result), [.completed, .endedEarly])
        XCTAssertEqual(s.segments.last?.actualMeters, 5)
    }

    func test_snapshotCodableRoundtrip_resumesRemaining() throws {
        var e = engine([timeSeg(60), distSeg(400)])
        _ = e.begin()
        _ = e.advance(movingSec: 60, totalDistanceMeters: 40)
        _ = e.advance(movingSec: 70, totalDistanceMeters: 50)
        XCTAssertEqual(e.progress(movingSec: 70, totalDistanceMeters: 50).remainingMeters ?? -1, 390, accuracy: 1e-9)

        let data = try JSONEncoder().encode(e.snapshot)
        let snap = try JSONDecoder().decode(WorkoutIntervalEngineSnapshot.self, from: data)
        var restored = try XCTUnwrap(WorkoutIntervalEngine(snapshot: snap))
        XCTAssertEqual(restored, e)
        XCTAssertEqual(restored.progress(movingSec: 70, totalDistanceMeters: 50).remainingMeters ?? -1, 390, accuracy: 1e-9)
        XCTAssertEqual(restored.advance(movingSec: 80, totalDistanceMeters: 439), [])
        XCTAssertEqual(restored.advance(movingSec: 90, totalDistanceMeters: 440), [.workoutCompleted])
    }

    func test_invalidSnapshot_rejected() {
        var snap = engine([timeSeg(60)]).snapshot
        snap.currentIndex = 5
        XCTAssertNil(WorkoutIntervalEngine(snapshot: snap))
        var empty = engine([timeSeg(60)]).snapshot
        empty.plan.intervals = []
        XCTAssertNil(WorkoutIntervalEngine(snapshot: empty))
        var nan = engine([timeSeg(60)]).snapshot
        nan.segmentStartMovingSec = .nan
        XCTAssertNil(WorkoutIntervalEngine(snapshot: nan))
    }

    func test_invalidSnapshot_negativeOrRegressedValues_rejected() {
        let base = engine([timeSeg(60), timeSeg(60)]).snapshot

        var negStartT = base;  negStartT.segmentStartMovingSec = -1
        var negStartD = base;  negStartD.segmentStartDistanceMeters = -1
        var negLastT  = base;  negLastT.lastMovingSec = -0.5
        var negLastD  = base;  negLastD.lastDistanceMeters = -0.5
        for snap in [negStartT, negStartD, negLastT, negLastD] {
            XCTAssertNil(WorkoutIntervalEngine(snapshot: snap))
        }

        var timeRegressed = base
        timeRegressed.segmentStartMovingSec = 100
        timeRegressed.lastMovingSec = 99
        XCTAssertNil(WorkoutIntervalEngine(snapshot: timeRegressed), "lastMovingSec 早於段起點")

        var distRegressed = base
        distRegressed.segmentStartDistanceMeters = 500
        distRegressed.lastDistanceMeters = 400
        XCTAssertNil(WorkoutIntervalEngine(snapshot: distRegressed), "lastDistanceMeters 早於段起點")

        var ok = base
        ok.segmentStartMovingSec = 100; ok.lastMovingSec = 100
        ok.segmentStartDistanceMeters = 500; ok.lastDistanceMeters = 520
        XCTAssertNotNil(WorkoutIntervalEngine(snapshot: ok), "等於錨點 / 大於錨點為合法")
    }
}

// MARK: - Model / Text

final class WorkoutIntervalModelTests: XCTestCase {

    func test_oldIntervalJSON_withoutDistance_decodesAsTimeBased() throws {
        let json = #"[{"id":"7B3C6B3A-2B7E-4D7B-9C1F-2C7E1B9B6A10","durationSeconds":90,"targetHeartRate":150}]"#
        let decoded = try JSONDecoder().decode([WorkoutInterval].self, from: Data(json.utf8))
        XCTAssertNil(decoded.first?.targetDistanceMeters)
        XCTAssertEqual(decoded.first?.isDistanceBased, false)
    }

    func test_isDistanceBased_onlyWhenPositiveFinite() {
        XCTAssertFalse(WorkoutInterval(durationSeconds: 60, targetHeartRate: 150, targetDistanceMeters: 0).isDistanceBased)
        XCTAssertFalse(WorkoutInterval(durationSeconds: 60, targetHeartRate: 150, targetDistanceMeters: -1).isDistanceBased)
        XCTAssertFalse(WorkoutInterval(durationSeconds: 60, targetHeartRate: 150, targetDistanceMeters: .nan).isDistanceBased)
        XCTAssertTrue(WorkoutInterval(durationSeconds: 60, targetHeartRate: 150, targetDistanceMeters: 400).isDistanceBased)
    }

    func test_announcementText_andPriority() {
        let t = WorkoutInterval(durationSeconds: 180, targetHeartRate: 160)
        let d = WorkoutInterval(durationSeconds: 180, targetHeartRate: 160, targetDistanceMeters: 800)
        XCTAssertEqual(RunningAnnouncementText.text(for: .workoutSegment(index: 2, total: 5, interval: t)),
                       "第2段，共5段，目標心率160，3分鐘")
        XCTAssertEqual(RunningAnnouncementText.text(for: .workoutSegment(index: 2, total: 5, interval: d)),
                       "第2段，共5段，目標心率160，800公尺")
        XCTAssertEqual(RunningAnnouncementText.text(for: .workoutCompleted), "課表完成，做得好")
        XCTAssertEqual(RunningAnnouncementText.text(for: .workoutStarted(total: 3, first: t)),
                       "開始跑步，第1段，共3段，目標心率160，3分鐘")
        XCTAssertEqual(CyclingAnnouncement.workoutStarted(total: 3, first: d).text,
                       "開始騎乘，第1段，共3段，目標心率160，800公尺")
        XCTAssertEqual(CyclingAnnouncement.workoutEndedEarly.text, "課表提前結束")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDuration(90), "1分30秒")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(2000), "2公里")

        for a: RunningAnnouncement in [.workoutStarted(total: 1, first: t),
                                       .workoutSegment(index: 1, total: 1, interval: t),
                                       .workoutCompleted, .workoutEndedEarly] {
            XCTAssertEqual(a.priority, .high)
        }
        for a: CyclingAnnouncement in [.workoutStarted(total: 1, first: t),
                                       .workoutSegment(index: 1, total: 1, interval: t),
                                       .workoutCompleted, .workoutEndedEarly] {
            XCTAssertEqual(a.priority, .high)
        }
    }

    func test_spokenDistance_clampsAndNeverSaysZeroForPositive() {
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(0.3), "1公尺", "0 < m < 0.5 不播 0公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(0.5), "1公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(800), "800公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(999.6), "1公里")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(1500), "1500公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(0), "0公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(-3), "0公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(.infinity), "0公尺")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(.nan), "0公尺")
        // 極大值不可 Int 溢位崩潰
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(1e30), "1000000公里")
        XCTAssertEqual(WorkoutAnnouncementText.spokenDistance(Double.greatestFiniteMagnitude), "1000000公里")
    }

    func test_workoutFormatMeters_boundaries() {
        XCTAssertEqual(WorkoutFormat.meters(0), "0 m")
        XCTAssertEqual(WorkoutFormat.meters(-5), "0 m")
        XCTAssertEqual(WorkoutFormat.meters(999.4), "999 m")
        XCTAssertEqual(WorkoutFormat.meters(999.5), "1.00 km", "四捨五入為 1000 時改用 km，不顯示 1000 m")
        XCTAssertEqual(WorkoutFormat.meters(999.99), "1.00 km")
        XCTAssertEqual(WorkoutFormat.meters(1000), "1.00 km")
        XCTAssertEqual(WorkoutFormat.meters(2500), "2.50 km")
        XCTAssertEqual(WorkoutFormat.meters(.nan), "--")
        XCTAssertEqual(WorkoutFormat.meters(.infinity), "--")
    }

    func test_editorCopy_supportsDistanceIntervals_perMode() {
        XCTAssertFalse(WorkoutEditorCopy(mode: .dragonBoat).supportsDistanceIntervals, "龍舟不顯示距離欄位")
        XCTAssertTrue(WorkoutEditorCopy(mode: .running).supportsDistanceIntervals)
        XCTAssertTrue(WorkoutEditorCopy(mode: .roadCycling, ftpWatts: 250).supportsDistanceIntervals)
    }

    func test_editorDistanceField_textParsing_immediateAndClamped() {
        XCTAssertNil(IntervalEditorRow.distanceMeters(fromText: ""))
        XCTAssertNil(IntervalEditorRow.distanceMeters(fromText: "0"))
        XCTAssertNil(IntervalEditorRow.distanceMeters(fromText: "000"))
        XCTAssertNil(IntervalEditorRow.distanceMeters(fromText: "abc"))
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "400"), 400)
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "0400"), 400)
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "4a0 m"), 40, "只保留數字")
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "1,200"), 1200)
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "2000000"), 1_000_000, "超過上限 clamp")
        XCTAssertEqual(IntervalEditorRow.distanceMeters(fromText: "99999999999999999999999"), 1_000_000, "溢位位數 clamp")

        XCTAssertEqual(IntervalEditorRow.distanceText(from: nil), "")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: 0), "")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: -1), "")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: .nan), "")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: 400.4), "400")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: 1e300), "1000000", "get 端 clamp 防 Int 溢位")
        XCTAssertEqual(IntervalEditorRow.distanceText(from: .greatestFiniteMagnitude), "1000000")
    }

    func test_executeRoute_perMode() {
        let boat = WorkoutPlan(name: "龍舟", intervals: [timeSeg(60)])               // 舊資料 nil = 龍舟
        let run  = WorkoutPlan(name: "跑步", intervals: [timeSeg(60)], sportMode: .running)
        let ride = WorkoutPlan(name: "公路車", intervals: [timeSeg(60)], sportMode: .roadCycling)
        XCTAssertEqual(WorkoutListView.executeRoute(for: boat), .live(boat))
        XCTAssertEqual(WorkoutListView.executeRoute(for: run), .runningLive(run))
        XCTAssertEqual(WorkoutListView.executeRoute(for: ride), .cyclingLive(ride))
    }
}

// MARK: - Checkpoint compatibility

final class WorkoutCheckpointCompatibilityTests: XCTestCase {

    func test_oldRunningCheckpoint_withoutWorkoutState_decodes() throws {
        let defaults = makeWorkoutDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        try store.save(ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: wt0), now: wt0)

        // 模擬舊版：確保 JSON 不含 workoutState
        let raw = try XCTUnwrap(defaults.data(forKey: SessionCheckpointStore.storageKey))
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        obj.removeValue(forKey: "workoutState")
        defaults.set(try JSONSerialization.data(withJSONObject: obj), forKey: SessionCheckpointStore.storageKey)

        let cp = try XCTUnwrap(store.load())
        XCTAssertNil(cp.workoutState)
        XCTAssertEqual(cp.sportMode, .running)
    }

    func test_corruptWorkoutState_discardedOnly() throws {
        let defaults = makeWorkoutDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let uuid = UUID()
        try store.save(ActiveSessionCheckpoint(activityUUID: uuid, sportMode: .running, startedAt: wt0), now: wt0)
        let raw = try XCTUnwrap(defaults.data(forKey: SessionCheckpointStore.storageKey))
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        obj["workoutState"] = ["garbage": 1]
        defaults.set(try JSONSerialization.data(withJSONObject: obj), forKey: SessionCheckpointStore.storageKey)

        let cp = try XCTUnwrap(store.load(), "課表狀態損毀不得拖垮主場次復原")
        XCTAssertEqual(cp.activityUUID, uuid)
        XCTAssertNil(cp.workoutState)
    }

    func test_cyclingCheckpoint_corruptWorkoutState_discardedOnly() throws {
        let defaults = makeWorkoutDefaults()
        let store = CyclingCheckpointStore(defaults: defaults)
        var cp = CyclingSessionCheckpoint(activityUUID: UUID(), startedAt: wt0)
        cp.distanceMeters = 1234
        try store.save(cp, now: wAt(10))
        let raw = try XCTUnwrap(defaults.data(forKey: CyclingCheckpointStore.storageKey))
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        obj["workoutState"] = "broken"
        defaults.set(try JSONSerialization.data(withJSONObject: obj), forKey: CyclingCheckpointStore.storageKey)

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.distanceMeters, 1234)
        XCTAssertNil(loaded.workoutState)
        XCTAssertEqual(loaded.lastCheckpointAt, wAt(10))
    }
}

// MARK: - Controllers

final class WorkoutControllerWiringTests: XCTestCase {

    private var runSpoken: [RunningAnnouncement] = []
    private var rideSpoken: [CyclingAnnouncement] = []

    override func setUp() {
        super.setUp()
        runSpoken = []
        rideSpoken = []
    }

    private func runController(_ store: SessionCheckpointStore) -> RunningSessionController {
        let c = RunningSessionController(checkpointStore: store)
        c.onAnnouncement = { [weak self] in self?.runSpoken.append($0) }
        c.onStopAnnouncements = {}
        return c
    }

    private func rideController(_ store: CyclingCheckpointStore) -> CyclingSessionController {
        let c = CyclingSessionController(checkpointStore: store)
        c.onAnnouncement = { [weak self] in self?.rideSpoken.append($0) }
        c.onStopAnnouncements = {}
        return c
    }

    private let noInput = CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil)

    // 錯模式課表被忽略：場次照常開始

    func test_running_ignoresWrongModePlans() {
        let store = SessionCheckpointStore(defaults: makeWorkoutDefaults())
        let c = runController(store)
        let ride = WorkoutPlan(name: "公路車", intervals: [timeSeg(60)], sportMode: .roadCycling)
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: ride))
        XCTAssertNil(c.workoutProgress)
        XCTAssertNil(store.load()?.workoutState)
        XCTAssertEqual(runSpoken, [.start])

        let store2 = SessionCheckpointStore(defaults: makeWorkoutDefaults("legacy"))
        let c2 = runController(store2)
        let boat = WorkoutPlan(name: "舊龍舟", intervals: [timeSeg(60)])    // sportMode nil = 龍舟
        XCTAssertTrue(c2.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: boat))
        XCTAssertNil(c2.workoutProgress)
    }

    func test_cycling_ignoresWrongModePlan() {
        let c = rideController(CyclingCheckpointStore(defaults: makeWorkoutDefaults()))
        let run = WorkoutPlan(name: "跑步", intervals: [timeSeg(60)], sportMode: .running)
        XCTAssertTrue(c.start(preferences: CyclingPreferences(), now: wt0, workoutPlan: run))
        XCTAssertNil(c.workoutProgress)
        XCTAssertEqual(rideSpoken, [.start])
    }

    func test_running_withPlan_announcesFirstSegment_andSwitches_pauseFreezes() throws {
        let store = SessionCheckpointStore(defaults: makeWorkoutDefaults())
        let c = runController(store)
        let a = timeSeg(60, hr: 150), b = timeSeg(60, hr: 170)
        let plan = WorkoutPlan(name: "間歇", intervals: [a, b], sportMode: .running)
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertEqual(runSpoken, [.workoutStarted(total: 2, first: a)], "開始播報與第 1 段合併")
        XCTAssertEqual(c.workoutProgress?.currentIndex, 0)

        for s in 1...30 { c.tick(now: wAt(Double(s)), heartRateBpm: nil, cadenceSpm: nil) }
        XCTAssertEqual(c.workoutProgress?.remainingSeconds ?? -1, 30, accuracy: 1e-6)

        // 暫停：移動時間凍結，段落剩餘不流失
        c.pause(now: wAt(30))
        for s in 31...100 { c.tick(now: wAt(Double(s)), heartRateBpm: nil, cadenceSpm: nil) }
        XCTAssertEqual(c.workoutProgress?.remainingSeconds ?? -1, 30, accuracy: 1e-6)
        XCTAssertEqual(c.workoutProgress?.currentIndex, 0)

        c.resume(now: wAt(100))
        for s in 101...130 { c.tick(now: wAt(Double(s)), heartRateBpm: nil, cadenceSpm: nil) }
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1)
        XCTAssertEqual(runSpoken.last, .workoutSegment(index: 2, total: 2, interval: b))
        XCTAssertNotNil(store.load()?.workoutState)

        c.skipWorkoutSegment(now: wAt(131))
        XCTAssertEqual(c.workoutProgress?.isCompleted, true)
        XCTAssertEqual(runSpoken.last, .workoutCompleted)
        XCTAssertTrue(c.isActive, "課表完成後場次繼續")

        let summary = try XCTUnwrap(c.finish(now: wAt(140)))
        XCTAssertEqual(summary.workoutPlanName, "間歇")
        let ws = try XCTUnwrap(WorkoutExecutionSummary.decode(summary.workoutSummaryJSON))
        XCTAssertEqual(ws.segments.map(\.result), [.completed, .skipped])
        XCTAssertTrue(ws.isCompleted)
    }

    // 首段 0 秒：開始時立即推進，只播高優先級段落文案，不先播低優先級「開始」

    func test_running_zeroFirstSegment_announcesOnlySegment_noLowPriorityStart() {
        let c = runController(SessionCheckpointStore(defaults: makeWorkoutDefaults()))
        let b = timeSeg(60, hr: 170)
        let plan = WorkoutPlan(name: "零秒首段", intervals: [timeSeg(0), b], sportMode: .running)
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertEqual(runSpoken, [.workoutSegment(index: 2, total: 2, interval: b)])
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1)

        runSpoken = []
        let c2 = runController(SessionCheckpointStore(defaults: makeWorkoutDefaults("allZero")))
        let allZero = WorkoutPlan(name: "全零", intervals: [timeSeg(0)], sportMode: .running)
        XCTAssertTrue(c2.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: allZero))
        XCTAssertEqual(runSpoken, [.workoutCompleted])
    }

    func test_cycling_zeroFirstSegment_announcesOnlySegment_noLowPriorityStart() {
        let c = rideController(CyclingCheckpointStore(defaults: makeWorkoutDefaults()))
        let b = timeSeg(60, hr: 170)
        let plan = WorkoutPlan(name: "零秒首段", intervals: [timeSeg(0), b], sportMode: .roadCycling)
        XCTAssertTrue(c.start(preferences: CyclingPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertEqual(rideSpoken, [.workoutSegment(index: 2, total: 2, interval: b)])

        rideSpoken = []
        let c2 = rideController(CyclingCheckpointStore(defaults: makeWorkoutDefaults("allZero")))
        let allZero = WorkoutPlan(name: "全零", intervals: [timeSeg(0)], sportMode: .roadCycling)
        XCTAssertTrue(c2.start(preferences: CyclingPreferences(), now: wt0, workoutPlan: allZero))
        XCTAssertEqual(rideSpoken, [.workoutCompleted])
    }

    func test_emptyIntervalsPlan_startsAsFreeSession() {
        let c = runController(SessionCheckpointStore(defaults: makeWorkoutDefaults()))
        let empty = WorkoutPlan(name: "空課表", intervals: [], sportMode: .running)
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: empty))
        XCTAssertNil(c.workoutProgress)
        XCTAssertEqual(runSpoken, [.start])
    }

    // 距離段：經 controller 的 GPS 距離推進切換、播報，摘要 actualMeters = 門檻

    /// 向北直線前進的定位點（第 sec 秒、累計 meters 公尺）
    private func northFix(sec: Double, meters: Double, speed: Double) -> DistanceFix {
        DistanceFix(timestamp: wAt(sec), latitude: 25.0 + meters / 111_195.08, longitude: 121.5,
                    horizontalAccuracy: 5, speedMps: speed)
    }

    func test_running_distanceSegment_switchesByGPS_announces_andSummaryActualMeters() throws {
        let store = SessionCheckpointStore(defaults: makeWorkoutDefaults())
        let c = runController(store)
        let a = distSeg(30, estSec: 999, hr: 160), b = timeSeg(600, hr: 140)
        let plan = WorkoutPlan(name: "距離間歇", intervals: [a, b], sportMode: .running)
        XCTAssertTrue(c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertEqual(runSpoken, [.workoutStarted(total: 2, first: a)])
        XCTAssertNotNil(c.workoutProgress?.remainingMeters)
        XCTAssertNil(c.workoutProgress?.remainingSeconds)

        // 3 m/s 前進 40 秒（約 120 m），時間遠小於預估秒數 999，僅距離觸發切換
        for s in 1...40 {
            c.ingest(fix: northFix(sec: Double(s), meters: Double(s) * 3, speed: 3), now: wAt(Double(s)))
            c.tick(now: wAt(Double(s)), heartRateBpm: nil, cadenceSpm: nil)
        }
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1, "距離達 30 m 應切到第 2 段")
        let segmentCalls = runSpoken.filter { $0 == .workoutSegment(index: 2, total: 2, interval: b) }
        XCTAssertEqual(segmentCalls.count, 1, "切段播報一次")

        let summary = try XCTUnwrap(c.finish(now: wAt(41)))
        let ws = try XCTUnwrap(WorkoutExecutionSummary.decode(summary.workoutSummaryJSON))
        XCTAssertEqual(ws.segments.count, 2)
        XCTAssertEqual(ws.segments[0].trigger, .distance)
        XCTAssertEqual(ws.segments[0].result, .completed)
        XCTAssertEqual(ws.segments[0].targetMeters, 30)
        XCTAssertEqual(ws.segments[0].actualMeters, 30, accuracy: 1e-6)
        XCTAssertEqual(ws.segments[1].result, .endedEarly)
        XCTAssertGreaterThan(ws.segments[1].actualMeters, 0)
        XCTAssertFalse(ws.isCompleted)
        XCTAssertTrue(ws.isEndedEarly)
    }

    func test_cycling_distanceSegment_switchesByGPS_announces_andSummaryActualMeters() throws {
        let store = CyclingCheckpointStore(defaults: makeWorkoutDefaults())
        let c = rideController(store)
        let a = distSeg(100, estSec: 999, hr: 160), b = timeSeg(600, hr: 140)
        let plan = WorkoutPlan(name: "公路車距離", intervals: [a, b], sportMode: .roadCycling)
        XCTAssertTrue(c.start(preferences: CyclingPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertEqual(rideSpoken, [.workoutStarted(total: 2, first: a)])

        // 12 m/s 前進 30 秒（約 360 m）
        for s in 1...30 {
            c.ingest(fix: northFix(sec: Double(s), meters: Double(s) * 12, speed: 12), now: wAt(Double(s)))
            c.tick(now: wAt(Double(s)), input: noInput)
        }
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1, "距離達 100 m 應切到第 2 段")
        let segmentCalls = rideSpoken.filter { $0 == .workoutSegment(index: 2, total: 2, interval: b) }
        XCTAssertEqual(segmentCalls.count, 1, "切段播報一次")

        let summary = try XCTUnwrap(c.finish(now: wAt(31)))
        let ws = try XCTUnwrap(WorkoutExecutionSummary.decode(summary.workoutSummaryJSON))
        XCTAssertEqual(ws.segments.first?.trigger, .distance)
        XCTAssertEqual(ws.segments.first?.result, .completed)
        XCTAssertEqual(ws.segments.first?.actualMeters ?? -1, 100, accuracy: 1e-6)
        XCTAssertEqual(ws.segments.last?.result, .endedEarly)
    }

    func test_running_checkpointRestore_resumesSameSegmentRemaining() throws {
        let store = SessionCheckpointStore(defaults: makeWorkoutDefaults())
        let c = runController(store)
        let plan = WorkoutPlan(name: "間歇", intervals: [timeSeg(60), timeSeg(60)], sportMode: .running)
        c.start(plan: nil, preferences: RunningPreferences(), now: wt0, workoutPlan: plan)
        for s in 1...70 { c.tick(now: wAt(Double(s)), heartRateBpm: nil, cadenceSpm: nil) }
        c.pause(now: wAt(70))
        let cp = try XCTUnwrap(store.load())
        XCTAssertNotNil(cp.workoutState)

        let c2 = runController(store)
        XCTAssertTrue(c2.restore(from: cp, preferences: RunningPreferences(), now: wAt(1_000)))
        XCTAssertEqual(c2.workoutProgress?.currentIndex, 1)
        XCTAssertEqual(c2.workoutProgress?.remainingSeconds ?? -1, 50, accuracy: 1e-6)

        let fromCp = RunningSessionSummary.fromCheckpoint(cp, now: wAt(1_000))
        XCTAssertEqual(fromCp.workoutPlanName, "間歇")
        XCTAssertNotNil(WorkoutExecutionSummary.decode(fromCp.workoutSummaryJSON))
    }

    func test_cycling_checkpoint_lifecycle_andRestore() throws {
        let store = CyclingCheckpointStore(defaults: makeWorkoutDefaults())
        let c = rideController(store)
        let a = timeSeg(60), b = timeSeg(60, hr: 170)
        let plan = WorkoutPlan(name: "公路車間歇", intervals: [a, b], sportMode: .roadCycling)
        XCTAssertTrue(c.start(preferences: CyclingPreferences(), now: wt0, workoutPlan: plan))
        XCTAssertTrue(store.hasStoredData, "開始即寫入 checkpoint")
        XCTAssertEqual(rideSpoken.first, .workoutStarted(total: 2, first: a))

        // 未處理 checkpoint 存在時不得開始新場次
        let other = rideController(store)
        XCTAssertFalse(other.start(preferences: CyclingPreferences(), now: wAt(1)))

        for s in 1...70 { c.tick(now: wAt(Double(s)), input: noInput) }
        XCTAssertEqual(rideSpoken.last, .workoutSegment(index: 2, total: 2, interval: b))
        c.pause(now: wAt(70))
        let cp = try XCTUnwrap(store.load())
        XCTAssertEqual(cp.movingDurationSec, 70, accuracy: 1e-6)
        XCTAssertEqual(cp.state, .paused)

        let restored = rideController(store)
        XCTAssertTrue(restored.restore(from: cp, preferences: CyclingPreferences(), now: wAt(5_000)))
        XCTAssertEqual(restored.phase, .paused)
        XCTAssertEqual(restored.movingDurationSec, 70, accuracy: 1e-6)
        XCTAssertEqual(restored.workoutProgress?.currentIndex, 1)
        XCTAssertEqual(restored.workoutProgress?.remainingSeconds ?? -1, 50, accuracy: 1e-6)
        XCTAssertNil(restored.normalizedPowerWatts, "功率累計不還原")

        // 暫停期間 tick 不推進課表
        restored.tick(now: wAt(5_100), input: noInput)
        XCTAssertEqual(restored.workoutProgress?.remainingSeconds ?? -1, 50, accuracy: 1e-6)

        restored.endWorkoutEarly(now: wAt(5_101))
        XCTAssertEqual(restored.workoutProgress?.isEndedEarly, true)
        XCTAssertEqual(rideSpoken.last, .workoutEndedEarly)
        XCTAssertEqual(try XCTUnwrap(store.load()).workoutState?.isEndedEarly, true)

        let summary = try XCTUnwrap(restored.finish(now: wAt(5_200)))
        XCTAssertEqual(summary.workoutPlanName, "公路車間歇")
        XCTAssertTrue(store.hasStoredData, "finish 後保留 checkpoint 至儲存成功")
        restored.clearCheckpoint()
        XCTAssertFalse(store.hasStoredData)
    }

    func test_cycling_discard_clearsCheckpoint() {
        let store = CyclingCheckpointStore(defaults: makeWorkoutDefaults())
        let c = rideController(store)
        c.start(preferences: CyclingPreferences(), now: wt0)
        XCTAssertTrue(store.hasStoredData)
        c.discard()
        XCTAssertFalse(store.hasStoredData)
        XCTAssertTrue(c.start(preferences: CyclingPreferences(), now: wAt(10)))
    }
}

// MARK: - Persistence (mode ownership)

final class WorkoutPersistenceTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return ModelContext(container)
    }

    private func workoutJSON(name: String) -> Data? {
        var e = WorkoutIntervalEngine(plan: snapshot([timeSeg(60)], name: name), movingSec: 0, totalDistanceMeters: 0)!
        _ = e.begin()
        _ = e.advance(movingSec: 60, totalDistanceMeters: 100)
        return e.summary.encodedJSON()
    }

    private func runSummary(workoutName: String?, fuelingName: String?) -> RunningSessionSummary {
        RunningSessionSummary(activityUUID: UUID(),
                              startedAt: wt0, endedAt: wAt(600),
                              effectiveDistanceMeters: 2_000,
                              movingDurationSec: 600, elapsedDurationSec: 600,
                              gpsGapTotalSec: 0,
                              calibrationEventsJSON: nil,
                              fuelingPlanSnapshotJSON: nil,
                              fuelingPlanName: fuelingName,
                              cardiacDriftPercent: nil,
                              cadenceLockSuspectedCount: 0,
                              isRecoveredFromCrash: false,
                              maxSpeedKmh: 14, averageHeartRate: 150, maxHeartRate: 170,
                              workoutPlanName: workoutName,
                              workoutSummaryJSON: workoutName.flatMap { workoutJSON(name: $0) })
    }

    func test_running_insert_workoutNameAndSummary() throws {
        let ctx = try makeContext()
        XCTAssertTrue(DataStore.insertRunningActivity(points: [],
                                                      summary: runSummary(workoutName: "跑步間歇", fuelingName: "賽事補給"),
                                                      into: ctx))
        let a = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(a.sportMode, .running)
        XCTAssertEqual(a.workoutName, "跑步間歇", "依課表執行時以課表名稱為準")
        let ws = try XCTUnwrap(WorkoutExecutionSummary.decode(a.workoutSummaryJSON))
        XCTAssertEqual(ws.planName, "跑步間歇")
        XCTAssertEqual(ws.completedSegments, 1)
    }

    func test_running_insert_withoutWorkout_keepsFuelingPlanName() throws {
        let ctx = try makeContext()
        XCTAssertTrue(DataStore.insertRunningActivity(points: [],
                                                      summary: runSummary(workoutName: nil, fuelingName: "賽事補給"),
                                                      into: ctx))
        let a = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(a.workoutName, "賽事補給")
        XCTAssertNil(a.workoutSummaryJSON)
    }

    func test_cycling_insert_workoutNameAndSummary() throws {
        let ctx = try makeContext()
        var summary = CyclingSessionSummary(activityUUID: UUID(), startedAt: wt0, endedAt: wAt(600),
                                            distanceMeters: 5_000, movingDurationSec: 600, elapsedDurationSec: 600,
                                            gpsGapTotalSec: 0, maxSpeedKmh: 35, averageHeartRate: 150,
                                            maxHeartRate: 165, ftpWatts: 200, averagePowerWatts: nil,
                                            maxPowerWatts: nil, normalizedPowerWatts: nil, intensityFactor: nil,
                                            trainingStressScore: nil, powerSampleSec: 0)
        summary.workoutPlanName    = "甜蜜點"
        summary.workoutSummaryJSON = workoutJSON(name: "甜蜜點")
        XCTAssertTrue(DataStore.insertCyclingActivity(points: [], summary: summary, into: ctx))
        let a = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(a.sportMode, .roadCycling)
        XCTAssertEqual(a.workoutName, "甜蜜點")
        XCTAssertEqual(WorkoutExecutionSummary.decode(a.workoutSummaryJSON)?.planName, "甜蜜點")
    }
}
