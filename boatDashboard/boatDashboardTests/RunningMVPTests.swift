import XCTest
@testable import boatDashboard

// MARK: - Helpers

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func at(_ sec: Double) -> Date { t0.addingTimeInterval(sec) }

private func makeDefaults() -> UserDefaults {
    let name = "RunningMVPTests.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return d
}

private func makePlan(preAlert: Int = 200, stationsKm: [Double] = [5, 10]) -> FuelingPlan {
    FuelingPlan(name: "測試計畫",
                preAlertMeters: preAlert,
                stations: stationsKm.map {
                    AidStation(name: "\(Int($0))K 水站", distanceMeters: $0 * 1000, actions: [.gel, .water])
                })
}

// MARK: - SportMode / FuelingPlan

final class SportModeAndFuelingPlanTests: XCTestCase {

    func test_sportMode_displayNames() {
        XCTAssertEqual(SportMode.dragonBoat.displayName, "龍舟")
        XCTAssertEqual(SportMode.running.displayName, "跑步")
        XCTAssertEqual(SportMode.roadCycling.displayName, "公路車")
    }

    func test_sportMode_codableRoundTrip() throws {
        let data = try JSONEncoder().encode(SportMode.allCases)
        XCTAssertEqual(try JSONDecoder().decode([SportMode].self, from: data), SportMode.allCases)
    }

    func test_fuelingPlan_defaultPreAlertAndNormalization() {
        XCTAssertEqual(FuelingPlan(name: "a").preAlertMeters, 200)
        XCTAssertEqual(FuelingPlan.normalizedPreAlertMeters(30), 100)
        XCTAssertEqual(FuelingPlan.normalizedPreAlertMeters(990), 500)
        XCTAssertEqual(FuelingPlan.normalizedPreAlertMeters(260), 250)
        XCTAssertEqual(FuelingPlan.normalizedPreAlertMeters(280), 300)
    }

    func test_fuelingPlan_multiActionCodableRoundTrip() throws {
        let plan = FuelingPlan(name: "國道馬", stations: [
            AidStation(name: "10K", distanceMeters: 10_000, actions: [.gel, .water, .salt], note: "撕包裝")
        ])
        let decoded = try JSONDecoder().decode(FuelingPlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(decoded, plan)
        XCTAssertEqual(decoded.stations.first?.actions, [.gel, .water, .salt])
    }

    /// 外部 / 舊資料的 preAlertMeters 超出範圍或缺漏：decode 時正規化
    func test_fuelingPlan_decode_normalizesPreAlertMeters() throws {
        let data = try JSONEncoder().encode(makePlan(preAlert: 200))
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        obj["preAlertMeters"] = 999
        let tooBig = try JSONDecoder().decode(FuelingPlan.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(tooBig.preAlertMeters, 500)

        obj["preAlertMeters"] = 30
        let tooSmall = try JSONDecoder().decode(FuelingPlan.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(tooSmall.preAlertMeters, 100)

        obj["preAlertMeters"] = 260
        XCTAssertEqual(try JSONDecoder().decode(FuelingPlan.self,
                                                from: JSONSerialization.data(withJSONObject: obj)).preAlertMeters, 250)

        obj.removeValue(forKey: "preAlertMeters")
        let missing = try JSONDecoder().decode(FuelingPlan.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(missing.preAlertMeters, FuelingPlan.defaultPreAlertMeters)
    }

    func test_fuelingPlanStore_load_normalizesStoredPreAlert() throws {
        let d = makeDefaults()
        let data = try JSONEncoder().encode([makePlan(preAlert: 200)])
        var arr = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        arr[0]["preAlertMeters"] = 7
        d.set(try JSONSerialization.data(withJSONObject: arr), forKey: FuelingPlanStore.storageKey)

        XCTAssertEqual(FuelingPlanStore(defaults: d).plans.first?.preAlertMeters, 100)
    }

    func test_fuelingPlanStore_persistsAcrossInstances() {
        let d = makeDefaults()
        let store = FuelingPlanStore(defaults: d)
        var plan = makePlan()
        store.save(plan)
        plan.name = "改名"
        store.save(plan)
        XCTAssertEqual(store.plans.count, 1)

        let reloaded = FuelingPlanStore(defaults: d)
        XCTAssertEqual(reloaded.plans.first?.name, "改名")
        reloaded.delete(plan)
        XCTAssertTrue(FuelingPlanStore(defaults: d).plans.isEmpty)
    }
}

// MARK: - Aid Station State Machine

final class AidStationAlertEngineTests: XCTestCase {

    func test_thresholds_derivedFromPreAlertMeters() {
        let e200 = AidStationAlertEngine(plan: makePlan(preAlert: 200))
        XCTAssertEqual(e200.preAlertTriggerMeters, 200)
        XCTAssertEqual(e200.arrivingMeters, 50)
        let e100 = AidStationAlertEngine(plan: makePlan(preAlert: 100))
        XCTAssertEqual(e100.arrivingMeters, 25)
    }

    /// 直接改寫 plan 欄位繞過正規化時，引擎 init 仍會正規化
    func test_init_normalizesPreAlertMeters() {
        var plan = makePlan()
        plan.preAlertMeters = 999
        let e = AidStationAlertEngine(plan: plan)
        XCTAssertEqual(e.preAlertMeters, 500)
        XCTAssertEqual(e.preAlertTriggerMeters, 500)
        XCTAssertEqual(e.arrivingMeters, 50)

        plan.preAlertMeters = -20
        XCTAssertEqual(AidStationAlertEngine(plan: plan).preAlertMeters, 100)
    }

    /// 曾被校正跳過（從未提示）的站，向後校正回進站帶：仍需補播簡短進站提示
    func test_redirect_skippedBackIntoArriving_announces() {
        var e = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = e.stations[0].id
        XCTAssertEqual(e.redirectAfterCalibration(effectiveDistance: 10_060, now: at(0)),
                       [.skippedByCalibration(stationID: id)])
        let ev = e.redirectAfterCalibration(effectiveDistance: 9_970, now: at(5))
        XCTAssertEqual(ev, [.arrived(stationID: id, remainMeters: 30, shouldAnnounce: true)])
        XCTAssertEqual(e.state(for: id).status, .arriving)
    }

    func test_normalProgress_firesEachEventOnce() {
        var e = AidStationAlertEngine(plan: makePlan(stationsKm: [5]))
        let id = e.stations[0].id

        XCTAssertTrue(e.update(effectiveDistance: 4_790, now: at(0)).isEmpty)

        let pre = e.update(effectiveDistance: 4_800, now: at(1))
        XCTAssertEqual(pre, [.preAlert(stationID: id, remainMeters: 200, kind: .normal, shouldAnnounce: true)])

        // GPS 抖動：退回再前進，不可重複觸發
        XCTAssertTrue(e.update(effectiveDistance: 4_790, now: at(2)).isEmpty)
        XCTAssertTrue(e.update(effectiveDistance: 4_805, now: at(3)).isEmpty)

        let arr = e.update(effectiveDistance: 4_950, now: at(40))
        XCTAssertEqual(arr, [.arrived(stationID: id, remainMeters: 50, shouldAnnounce: false)])
        XCTAssertTrue(e.update(effectiveDistance: 4_960, now: at(41)).isEmpty)

        XCTAssertTrue(e.update(effectiveDistance: 5_050, now: at(60)).isEmpty, "-50m 仍屬 arriving")
        XCTAssertEqual(e.update(effectiveDistance: 5_051, now: at(61)), [.passed(stationID: id)])
        XCTAssertTrue(e.update(effectiveDistance: 5_100, now: at(62)).isEmpty)
        XCTAssertNil(e.nextStation(effectiveDistance: 5_100))
    }

    func test_customPreAlert300_triggersAt300() {
        var e = AidStationAlertEngine(plan: makePlan(preAlert: 300, stationsKm: [10]))
        XCTAssertTrue(e.update(effectiveDistance: 9_699, now: at(0)).isEmpty)
        XCTAssertEqual(e.update(effectiveDistance: 9_700, now: at(1)).count, 1)
    }

    /// 校正後 remain 落在 210 / 150 / 30 / -60 四個區段（每段從 pending 起始）
    func test_redirect_fromPending_allBands_noDeadZone() {
        let cases: [(remain: Double, expected: AidStationStatus)] = [
            (210, .pending), (150, .preAlerted), (30, .arriving), (-60, .skippedByCalibration)
        ]
        for c in cases {
            var e = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
            let id = e.stations[0].id
            let events = e.redirectAfterCalibration(effectiveDistance: 10_000 - c.remain, now: at(0))
            XCTAssertEqual(e.state(for: id).status, c.expected, "remain=\(c.remain)")
            switch c.expected {
            case .pending:
                XCTAssertTrue(events.isEmpty)
            case .preAlerted:
                XCTAssertEqual(events, [.preAlert(stationID: id, remainMeters: 150, kind: .catchUp, shouldAnnounce: true)])
            case .arriving:
                XCTAssertEqual(events, [.arrived(stationID: id, remainMeters: 30, shouldAnnounce: true)])
            default:
                XCTAssertEqual(events, [.skippedByCalibration(stationID: id)])
            }
        }
    }

    /// 已 preAlerted / passed 的站因向後校正回到 > preAlert → 重新武裝，再次跑進 200m 時可再觸發
    func test_redirect_backwardRearm_thenRetriggers() {
        var e = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = e.stations[0].id
        _ = e.update(effectiveDistance: 9_800, now: at(0))
        XCTAssertEqual(e.state(for: id).status, .preAlerted)

        // 向後校正 -280m：remain = 480 → pending（消除 200–280m 死區）
        XCTAssertEqual(e.redirectAfterCalibration(effectiveDistance: 9_520, now: at(5)), [.rearmed(stationID: id)])
        XCTAssertEqual(e.state(for: id).status, .pending)

        // 40 秒後再跑到 200m：狀態必須更新且可播報（距上次播報 ≥ 30s）
        let ev = e.update(effectiveDistance: 9_800, now: at(45))
        XCTAssertEqual(ev, [.preAlert(stationID: id, remainMeters: 200, kind: .normal, shouldAnnounce: true)])
    }

    func test_redirect_passedBackIntoPreAlertBand_reminderDebounced() {
        var e = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = e.stations[0].id
        _ = e.update(effectiveDistance: 9_800, now: at(0))      // preAlert 播報 @0
        _ = e.update(effectiveDistance: 10_100, now: at(10))    // passed

        // 20 秒時向後校正回預告帶：< 30s 靜默更新
        let ev = e.redirectAfterCalibration(effectiveDistance: 9_880, now: at(20))
        XCTAssertEqual(ev, [.preAlert(stationID: id, remainMeters: 120, kind: .reminder, shouldAnnounce: false)])
        XCTAssertEqual(e.state(for: id).status, .preAlerted)
    }

    func test_redirect_passedStaysPassed_notSkipped() {
        var e = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = e.stations[0].id
        _ = e.update(effectiveDistance: 9_800, now: at(0))
        let ev = e.redirectAfterCalibration(effectiveDistance: 10_200, now: at(5))
        XCTAssertEqual(ev, [.passed(stationID: id)])
        XCTAssertEqual(e.state(for: id).status, .passed)
    }

    func test_restoreFromCheckpointStates() {
        let plan = makePlan(stationsKm: [10])
        let id = plan.stations[0].id
        let restored = [id: AidStationRuntimeState(status: .preAlerted, lastPreAlertedAt: at(0))]
        var e = AidStationAlertEngine(plan: plan, restoredStates: restored)
        XCTAssertEqual(e.state(for: id).status, .preAlerted)
        XCTAssertTrue(e.update(effectiveDistance: 9_850, now: at(5)).isEmpty, "已預告過不可重播")
    }
}

// MARK: - Calibration

final class DistanceCalibratorTests: XCTestCase {

    func test_targets_floorAndCeil() throws {
        let t = try XCTUnwrap(DistanceCalibrator.targets(effectiveDistance: 9_550))
        XCTAssertEqual(t.nearestKm, 10)
        XCTAssertEqual(t.nearestDeltaMeters, 450, accuracy: 0.001)
        XCTAssertEqual(t.otherKm, 9)
        XCTAssertEqual(t.otherDeltaMeters ?? 0, -550, accuracy: 0.001)

        let near9 = try XCTUnwrap(DistanceCalibrator.targets(effectiveDistance: 9_180))
        XCTAssertEqual(near9.nearestKm, 9)
        XCTAssertEqual(near9.otherKm, 10)
    }

    func test_targets_belowOneKm_onlyOneKm() throws {
        let t = try XCTUnwrap(DistanceCalibrator.targets(effectiveDistance: 620))
        XCTAssertEqual(t.nearestKm, 1)
        XCTAssertNil(t.otherKm)
    }

    func test_targets_nonFiniteOrHugeDistance_nil() {
        XCTAssertNil(DistanceCalibrator.targets(effectiveDistance: .nan))
        XCTAssertNil(DistanceCalibrator.targets(effectiveDistance: .infinity))
        XCTAssertNil(DistanceCalibrator.targets(effectiveDistance: 1e300))
    }

    func test_apply_nonFiniteDistance_rejectedWithoutSideEffects() {
        var c = DistanceCalibrator()
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(c.apply(targetKm: 10, effectiveDistance: bad, entry: .customKm,
                                   confirmed: true, currentStationStates: [:], now: at(0)), .invalidDistance)
        }
        XCTAssertEqual(c.offsetMeters, 0)
        XCTAssertTrue(c.events.isEmpty)
        XCTAssertNil(c.pendingUndo)
    }

    func test_apply_targetKmOutOfRange_invalidTarget() {
        var c = DistanceCalibrator()
        XCTAssertEqual(c.apply(targetKm: 0, effectiveDistance: 500, entry: .customKm,
                               confirmed: true, currentStationStates: [:], now: at(0)), .invalidTarget)
        XCTAssertEqual(c.apply(targetKm: DistanceCalibrator.maxTargetKm + 1, effectiveDistance: 500, entry: .customKm,
                               confirmed: true, currentStationStates: [:], now: at(0)), .invalidTarget)
        XCTAssertEqual(c.apply(targetKm: .max, effectiveDistance: 500, entry: .customKm,
                               confirmed: true, currentStationStates: [:], now: at(0)), .invalidTarget)
        XCTAssertEqual(c.offsetMeters, 0)
        XCTAssertTrue(c.events.isEmpty)
    }

    func test_risk_boundaries() {
        XCTAssertEqual(DistanceCalibrator.risk(forDelta: 350), .normal)
        XCTAssertEqual(DistanceCalibrator.risk(forDelta: -350), .normal)
        XCTAssertEqual(DistanceCalibrator.risk(forDelta: 350.1), .needsConfirmation)
        XCTAssertEqual(DistanceCalibrator.risk(forDelta: -1500), .needsConfirmation)
        XCTAssertEqual(DistanceCalibrator.risk(forDelta: 1500.1), .blocked)
    }

    func test_apply_normal_immediate() {
        var c = DistanceCalibrator()
        let r = c.apply(targetKm: 10, effectiveDistance: 9_820, entry: .quickButton,
                        confirmed: false, currentStationStates: [:], now: at(0))
        guard case .applied(let ev) = r else { return XCTFail("應直接套用") }
        XCTAssertEqual(c.offsetMeters, 180, accuracy: 0.001)
        XCTAssertFalse(ev.isLimitOverride)
        XCTAssertEqual(c.events.count, 1)
        XCTAssertTrue(c.canUndo(now: at(7.9)))
        XCTAssertFalse(c.canUndo(now: at(8)))
    }

    func test_apply_overLimit_requiresConfirmation() {
        var c = DistanceCalibrator()
        let r = c.apply(targetKm: 9, effectiveDistance: 9_550, entry: .quickButton,
                        confirmed: false, currentStationStates: [:], now: at(0))
        XCTAssertEqual(r, .requiresConfirmation(deltaMeters: -550, risk: .needsConfirmation))
        XCTAssertEqual(c.offsetMeters, 0)
        XCTAssertTrue(c.events.isEmpty)

        let ok = c.apply(targetKm: 9, effectiveDistance: 9_550, entry: .quickButton,
                         confirmed: true, currentStationStates: [:], now: at(1))
        guard case .applied(let ev) = ok else { return XCTFail("確認後應套用") }
        XCTAssertTrue(ev.isLimitOverride)
        XCTAssertEqual(c.offsetMeters, -550, accuracy: 0.001)
    }

    func test_apply_extreme_blockedOnQuickButton_allowedViaCustomKmConfirmed() {
        var c = DistanceCalibrator()
        let blocked = c.apply(targetKm: 12, effectiveDistance: 9_000, entry: .quickButton,
                              confirmed: true, currentStationStates: [:], now: at(0))
        XCTAssertEqual(blocked, .rejected(deltaMeters: 3_000))
        XCTAssertEqual(c.offsetMeters, 0)

        let needConfirm = c.apply(targetKm: 12, effectiveDistance: 9_000, entry: .customKm,
                                  confirmed: false, currentStationStates: [:], now: at(0))
        XCTAssertEqual(needConfirm, .requiresConfirmation(deltaMeters: 3_000, risk: .blocked))

        let ok = c.apply(targetKm: 12, effectiveDistance: 9_000, entry: .customKm,
                         confirmed: true, currentStationStates: [:], now: at(1))
        guard case .applied(let ev) = ok else { return XCTFail() }
        XCTAssertTrue(ev.isLimitOverride)
    }

    func test_undo_within8s_restoresOffsetAndLogsEvent() {
        var c = DistanceCalibrator()
        _ = c.apply(targetKm: 10, effectiveDistance: 9_820, entry: .quickButton,
                    confirmed: false, currentStationStates: [:], now: at(0))
        let u = c.undo(effectiveDistance: 10_030, now: at(5))
        XCTAssertNotNil(u)
        XCTAssertEqual(c.offsetMeters, 0, accuracy: 0.001)
        XCTAssertEqual(c.events.map { $0.kind }, [.apply, .undo])
        XCTAssertEqual(c.events.last?.deltaMeters ?? 0, -180, accuracy: 0.001)
        XCTAssertNil(c.undo(effectiveDistance: 9_850, now: at(6)), "不可連續 Undo")
    }

    func test_undo_after8s_rejected() {
        var c = DistanceCalibrator()
        _ = c.apply(targetKm: 10, effectiveDistance: 9_820, entry: .quickButton,
                    confirmed: false, currentStationStates: [:], now: at(0))
        XCTAssertNil(c.undo(effectiveDistance: 10_050, now: at(8)))
        XCTAssertEqual(c.offsetMeters, 180, accuracy: 0.001)
        XCTAssertNil(c.pendingUndo)
    }

    /// 校正 → 重導 → Undo → 依快照與 remain 重導，且 30 秒內不重播
    func test_calibrateThenUndo_redirectsStations() {
        var engine = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = engine.stations[0].id
        var c = DistanceCalibrator()
        let raw = 9_700.0

        // 原本 remain = 300（pending）；對齊 10 km → delta +300（normal 範圍）→ remain = 0 → arriving
        let eff0 = RunDistance.effective(rawDistanceMeters: raw, startOffsetMeters: 0, calibrationOffsetMeters: c.offsetMeters)
        _ = c.apply(targetKm: 10, effectiveDistance: eff0, entry: .quickButton,
                    confirmed: false, currentStationStates: engine.states, now: at(0))
        XCTAssertEqual(c.offsetMeters, 300, accuracy: 0.001)
        let eff1 = RunDistance.effective(rawDistanceMeters: raw, startOffsetMeters: 0, calibrationOffsetMeters: c.offsetMeters)
        let ev1 = engine.redirectAfterCalibration(effectiveDistance: eff1, now: at(0))
        XCTAssertEqual(engine.state(for: id).status, .arriving)
        XCTAssertEqual(ev1, [.arrived(stationID: id, remainMeters: 0, shouldAnnounce: false)],
                       "remain = 0 不播報（需 remain > 0）")

        // Undo：回到 remain = 300 - 前進 20m = 280 → pending。
        // Undo 前實際為 arriving，目標 pending ≠ arriving → 必須輸出 rearmed（不可靜默回滾）
        guard let u = c.undo(effectiveDistance: eff1 + 20, now: at(4)) else { return XCTFail() }
        let eff2 = RunDistance.effective(rawDistanceMeters: raw + 20, startOffsetMeters: 0, calibrationOffsetMeters: c.offsetMeters)
        let ev2 = engine.restoreAfterUndo(previousStates: u.previousStationStates, effectiveDistance: eff2, now: at(4))
        XCTAssertEqual(ev2, [.rearmed(stationID: id)])
        XCTAssertEqual(engine.state(for: id).status, .pending)
    }

    /// 快照 pending、校正後 skippedByCalibration，Undo 回 pending 帶：輸出 rearmed
    func test_undo_fromSkipped_backToPending_emitsRearmed() {
        var engine = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = engine.stations[0].id
        let snapshot = engine.states
        XCTAssertEqual(engine.redirectAfterCalibration(effectiveDistance: 10_060, now: at(0)),
                       [.skippedByCalibration(stationID: id)])
        let ev = engine.restoreAfterUndo(previousStates: snapshot, effectiveDistance: 9_750, now: at(3))
        XCTAssertEqual(ev, [.rearmed(stationID: id)])
        XCTAssertEqual(engine.state(for: id).status, .pending)
    }

    /// 快照 preAlerted（已預告）、校正後 passed，Undo 回預告帶：以快照分類為 reminder，並受 30 秒去抖
    func test_undo_fromPassed_backToPreAlert_usesSnapshotSemantics() {
        for (undoAt, expectAnnounce) in [(10.0, false), (40.0, true)] {
            var engine = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
            let id = engine.stations[0].id
            _ = engine.update(effectiveDistance: 9_850, now: at(0))         // 預告播報 @0
            let snapshot = engine.states
            XCTAssertEqual(engine.redirectAfterCalibration(effectiveDistance: 10_100, now: at(1)),
                           [.passed(stationID: id)])
            let ev = engine.restoreAfterUndo(previousStates: snapshot, effectiveDistance: 9_850, now: at(undoAt))
            XCTAssertEqual(ev, [.preAlert(stationID: id, remainMeters: 150, kind: .reminder,
                                          shouldAnnounce: expectAnnounce)], "undoAt=\(undoAt)")
            XCTAssertEqual(engine.state(for: id).status, .preAlerted)
        }
    }

    /// 快照 pending、校正後 arriving（已播進站提示），Undo 回預告帶：以快照分類為 catchUp，30 秒內不重播
    func test_undo_fromArriving_backToPreAlert_catchUpDebounced() {
        var engine = AidStationAlertEngine(plan: makePlan(stationsKm: [10]))
        let id = engine.stations[0].id
        let snapshot = engine.states
        XCTAssertEqual(engine.redirectAfterCalibration(effectiveDistance: 9_970, now: at(0)),
                       [.arrived(stationID: id, remainMeters: 30, shouldAnnounce: true)])
        let ev = engine.restoreAfterUndo(previousStates: snapshot, effectiveDistance: 9_850, now: at(5))
        XCTAssertEqual(ev, [.preAlert(stationID: id, remainMeters: 150, kind: .catchUp, shouldAnnounce: false)])
    }

    func test_undo_keepsLatestPreAlertTimestamp() {
        // 水站位於 10.15 km
        var engine = AidStationAlertEngine(plan: FuelingPlan(name: "t", stations: [
            AidStation(name: "10K", distanceMeters: 10_150, actions: [.water])
        ]))
        let id = engine.stations[0].id
        var c = DistanceCalibrator()

        // 有效距離 9_940（remain 210，pending）→ 對齊 10 km（+60）→ remain 150 → catchUp 播報 @0
        _ = c.apply(targetKm: 10, effectiveDistance: 9_940, entry: .quickButton,
                    confirmed: false, currentStationStates: engine.states, now: at(0))
        XCTAssertEqual(c.offsetMeters, 60, accuracy: 0.001)
        let ev = engine.redirectAfterCalibration(effectiveDistance: 10_000, now: at(0))
        XCTAssertEqual(ev, [.preAlert(stationID: id, remainMeters: 150, kind: .catchUp, shouldAnnounce: true)])

        // 3 秒內前進 20m 後 Undo：有效距離 9_960 → remain 190 → 目標 preAlerted；
        // Undo 前實際狀態已是 preAlerted → 狀態未變，不輸出事件；lastPreAlertedAt 保留較新者（@0）
        guard let u = c.undo(effectiveDistance: 10_020, now: at(3)) else { return XCTFail() }
        XCTAssertEqual(c.offsetMeters, 0, accuracy: 0.001)
        let ev2 = engine.restoreAfterUndo(previousStates: u.previousStationStates, effectiveDistance: 9_960, now: at(3))
        XCTAssertTrue(ev2.isEmpty)
        XCTAssertEqual(engine.state(for: id).status, .preAlerted)
        XCTAssertEqual(engine.state(for: id).lastPreAlertedAt, at(0))

        // 之後正常前進不可再觸發預告（狀態已是 preAlerted）
        XCTAssertTrue(engine.update(effectiveDistance: 9_980, now: at(40)).isEmpty)
    }
}

// MARK: - Session Checkpoint

final class SessionCheckpointTests: XCTestCase {

    private func makeCheckpoint() -> ActiveSessionCheckpoint {
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: at(0),
                                         fuelingPlanSnapshotJSON: makePlan().snapshotJSON())
        cp.state = .paused
        cp.currentPauseStartedAt = at(100)
        cp.rawDistanceMeters = 8_300
        cp.startOffsetMeters = 40
        cp.calibrationOffsetMeters = -120
        cp.lastValidLocation = CheckpointLocation(latitude: 25.03, longitude: 121.56, timestamp: at(99), horizontalAccuracy: 6)
        cp.aidStationStates = [UUID(): AidStationRuntimeState(status: .passed, lastPreAlertedAt: at(50))]
        cp.highHRAlertState = HighHRAlertPersistedState(lastAlertAt: at(60), consecutiveHighSec: 12, lastHighExceedAt: at(98))
        cp.cardiacDriftBaseline = CardiacDriftBaselineState(warmupElapsedSec: 900, validSampleCount: 170,
                                                            baseSpeedSum: 560, baseHRSum: 25_000,
                                                            latestDriftPercent: 2.5,
                                                            minuteBuckets: [12: CardiacDriftMinuteBucket(vSum: 200, hrSum: 9_000, n: 60)])
        cp.lastFlushedSequenceIndex = 269
        return cp
    }

    func test_saveLoad_roundTrip_allFields() throws {
        let store = SessionCheckpointStore(defaults: makeDefaults())
        let cp = makeCheckpoint()
        let written = try store.save(cp, now: at(100))
        XCTAssertEqual(written.lastCheckpointAt, at(100))
        XCTAssertEqual(store.load(), written)
        XCTAssertEqual(store.load()?.effectiveDistanceMeters ?? 0, 8_140, accuracy: 0.001)
    }

    func test_clear_removesCheckpoint() throws {
        let store = SessionCheckpointStore(defaults: makeDefaults())
        try store.save(makeCheckpoint(), now: at(0))
        store.clear()
        XCTAssertNil(store.load())
        XCTAssertEqual(store.recoveryDecision(now: at(10)), .none)
    }

    func test_recovery_resumableWithin4h_staleAfter() throws {
        let store = SessionCheckpointStore(defaults: makeDefaults())
        let written = try store.save(makeCheckpoint(), now: at(0))
        XCTAssertEqual(store.recoveryDecision(now: at(4 * 3600 - 1)), .resumable(written))
        XCTAssertEqual(store.recoveryDecision(now: at(4 * 3600)), .stale(written))
    }

    func test_recovery_corruptData_unreadable() {
        let d = makeDefaults()
        d.set(Data("not json".utf8), forKey: SessionCheckpointStore.storageKey)
        XCTAssertEqual(SessionCheckpointStore(defaults: d).recoveryDecision(now: at(0)), .unreadable)
    }

    func test_recovery_unknownSportMode_unreadable() throws {
        let store = SessionCheckpointStore(defaults: makeDefaults())
        var cp = makeCheckpoint()
        cp.sportModeRaw = "swimming"
        try store.save(cp, now: at(0))
        XCTAssertEqual(store.recoveryDecision(now: at(10)), .unreadable)
    }

    func test_recovery_invalidSchemaVersion_unreadable() throws {
        for version in [0, -1, ActiveSessionCheckpoint.currentSchemaVersion + 1] {
            let store = SessionCheckpointStore(defaults: makeDefaults())
            var cp = makeCheckpoint()
            cp.schemaVersion = version
            try store.save(cp, now: at(0))
            XCTAssertEqual(store.recoveryDecision(now: at(10)), .unreadable, "schemaVersion=\(version)")
        }
    }

    /// 舊格式漂移狀態（無 latestDriftPercent / minuteBuckets）仍可解碼
    func test_cardiacDriftState_legacyJSON_decodes() throws {
        let json = #"{"warmupElapsedSec":900,"validSampleCount":10,"baseSpeedSum":34,"baseHRSum":1500,"isEstablished":false}"#
        let s = try JSONDecoder().decode(CardiacDriftBaselineState.self, from: Data(json.utf8))
        XCTAssertEqual(s.validSampleCount, 10)
        XCTAssertNil(s.latestDriftPercent)
        XCTAssertTrue(s.minuteBuckets.isEmpty)
    }

    func test_pausedAccumulated_settlesOpenPause() {
        var cp = makeCheckpoint()
        cp.pausedAccumulatedSec = 40
        XCTAssertEqual(cp.pausedAccumulated(asOf: at(130)), 70, accuracy: 0.001)
    }

    func test_calibratorRoundTripThroughCheckpoint() {
        var c = DistanceCalibrator()
        _ = c.apply(targetKm: 10, effectiveDistance: 9_820, entry: .quickButton,
                    confirmed: false, currentStationStates: [:], now: at(0))
        var cp = makeCheckpoint()
        cp.apply(calibrator: c)
        XCTAssertEqual(cp.restoredCalibrator, c)
    }

    func test_writeSchedule_every30s() {
        var s = CheckpointWriteSchedule()
        XCTAssertTrue(s.isDue(now: at(0)))
        s.markWritten(at: at(0))
        XCTAssertFalse(s.isDue(now: at(29.9)))
        XCTAssertTrue(s.isDue(now: at(30)))
    }
}

// MARK: - High Heart Rate Alert

final class HighHeartRateAlertTests: XCTestCase {

    private func feed(_ e: inout HighHeartRateAlertEngine, from: Int, to: Int, hr: Int?,
                      grade: Double? = nil, lock: Bool = false) -> [Int] {
        var announcedAt: [Int] = []
        for s in from..<to {
            let d = e.ingest(HeartRateAlertSample(timestamp: at(Double(s)), heartRateBpm: hr,
                                                  gradePercent: grade, cadenceLockSuspected: lock))
            if d.shouldAnnounce { announcedAt.append(s) }
        }
        return announcedAt
    }

    func test_triggersAfter30sSustained() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        let announced = feed(&e, from: 0, to: 40, hr: 175)
        XCTAssertEqual(announced, [29], "第 30 個樣本（t=29）視窗滿 30 秒時觸發一次")
    }

    func test_noTriggerWhenOneSampleBelowThreshold() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        _ = feed(&e, from: 0, to: 15, hr: 175)
        _ = feed(&e, from: 15, to: 16, hr: 170)
        XCTAssertEqual(feed(&e, from: 16, to: 45, hr: 175), [], "t=15 低於門檻，視窗需重新滿 30 秒")
        XCTAssertEqual(feed(&e, from: 45, to: 47, hr: 175), [45])
    }

    func test_validRatioBelow80_noTrigger() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        var announced: [Int] = []
        for s in 0..<60 {
            let hr: Int? = (s % 3 == 0) ? nil : 180   // 有效率 ~67%
            if e.ingest(HeartRateAlertSample(timestamp: at(Double(s)), heartRateBpm: hr)).shouldAnnounce {
                announced.append(s)
            }
        }
        XCTAssertEqual(announced, [])
    }

    func test_uphill_extendsTo45s() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        XCTAssertEqual(feed(&e, from: 0, to: 50, hr: 175, grade: 4.0), [44])
    }

    /// 單點瞬時坡度尖峰不可放寬為 45 秒
    func test_uphill_instantGradeSpike_doesNotExtend() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        XCTAssertEqual(feed(&e, from: 0, to: 29, hr: 175, grade: 0), [])
        let d = e.ingest(HeartRateAlertSample(timestamp: at(29), heartRateBpm: 175, gradePercent: 10))
        XCTAssertEqual(d.requiredSustainSec, 30)
        XCTAssertTrue(d.shouldAnnounce)
    }

    /// 坡度資料涵蓋不足（多數 nil）時不放寬
    func test_uphill_insufficientGradeCoverage_doesNotExtend() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        var announced: [Int] = []
        for s in 0..<40 {
            let g: Double? = (s % 2 == 0) ? 6.0 : nil      // 涵蓋率 50% < 80%
            if e.ingest(HeartRateAlertSample(timestamp: at(Double(s)), heartRateBpm: 175, gradePercent: g)).shouldAnnounce {
                announced.append(s)
            }
        }
        XCTAssertEqual(announced, [29])
    }

    /// 時間倒序 / 重複 / >1Hz 樣本被忽略，不灌大計數也不提前觸發
    func test_reversedAndOverRateSamples_ignored() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        var announced: [Double] = []
        var ignoredCount = 0
        for i in 0..<80 {                                   // 2Hz 輸入，0...39.5 秒
            let t = Double(i) * 0.5
            let d = e.ingest(HeartRateAlertSample(timestamp: at(t), heartRateBpm: 175))
            if d.sampleIgnored { ignoredCount += 1 }
            if d.shouldAnnounce { announced.append(t) }
        }
        XCTAssertEqual(ignoredCount, 40)
        XCTAssertEqual(announced, [29])
        XCTAssertEqual(e.consecutiveHighSec, 40, "只計 1Hz 有效樣本")

        let reversed = e.ingest(HeartRateAlertSample(timestamp: at(10), heartRateBpm: 175))
        XCTAssertTrue(reversed.sampleIgnored)
        XCTAssertFalse(reversed.shouldAnnounce)
        let dup = e.ingest(HeartRateAlertSample(timestamp: at(39), heartRateBpm: 175))
        XCTAssertTrue(dup.sampleIgnored)
        XCTAssertEqual(e.consecutiveHighSec, 40)
    }

    /// 復原的 lastAlertAt 在未來（時鐘回撥）：不可讓警報被無限期壓住
    func test_restoredCooldown_inFuture_doesNotBlock() {
        let restored = HighHRAlertPersistedState(lastAlertAt: at(3_600), consecutiveHighSec: 0, lastHighExceedAt: nil)
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172), restored: restored)
        XCTAssertEqual(feed(&e, from: 0, to: 40, hr: 175), [29])
    }

    /// 連續超標秒數：與上一個超標樣本間隔過大（復原後）重新計數；間隔正常則延續
    func test_consecutiveHighSec_gapCheck() {
        let stale = HighHRAlertPersistedState(lastAlertAt: nil, consecutiveHighSec: 12, lastHighExceedAt: at(-300))
        var e1 = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172), restored: stale)
        _ = e1.ingest(HeartRateAlertSample(timestamp: at(0), heartRateBpm: 180))
        XCTAssertEqual(e1.consecutiveHighSec, 1)

        let future = HighHRAlertPersistedState(lastAlertAt: nil, consecutiveHighSec: 12, lastHighExceedAt: at(50))
        var e2 = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172), restored: future)
        _ = e2.ingest(HeartRateAlertSample(timestamp: at(0), heartRateBpm: 180))
        XCTAssertEqual(e2.consecutiveHighSec, 1)

        let fresh = HighHRAlertPersistedState(lastAlertAt: nil, consecutiveHighSec: 12, lastHighExceedAt: at(-1))
        var e3 = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172), restored: fresh)
        _ = e3.ingest(HeartRateAlertSample(timestamp: at(0), heartRateBpm: 180))
        XCTAssertEqual(e3.consecutiveHighSec, 13)
    }

    func test_cooldown3min_thenReAlert() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        let announced = feed(&e, from: 0, to: 400, hr: 175)
        XCTAssertEqual(announced, [29, 209, 389])
    }

    func test_escalation_after90s_whenFarAboveThreshold() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        let announced = feed(&e, from: 0, to: 130, hr: 180)   // 高出 8 bpm > 5
        XCTAssertEqual(announced, [29, 119])
    }

    func test_cadenceLock_suppressesAnnouncement() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172))
        var suppressed = false
        for s in 0..<40 {
            let d = e.ingest(HeartRateAlertSample(timestamp: at(Double(s)), heartRateBpm: 180,
                                                  cadenceLockSuspected: true))
            XCTAssertFalse(d.shouldAnnounce)
            if d.suppressedByCadenceLock { suppressed = true }
        }
        XCTAssertTrue(suppressed)
        XCTAssertNil(e.persistedState.lastAlertAt, "抑制時不進入冷卻")
    }

    func test_restoredCooldown_isRespected() {
        let restored = HighHRAlertPersistedState(lastAlertAt: at(-60), consecutiveHighSec: 0, lastHighExceedAt: nil)
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 172), restored: restored)
        // t=29 時距上次 89 秒、HR 僅高出 3 → 冷卻中不播；到 t=120（距上次 180s）才播
        XCTAssertEqual(feed(&e, from: 0, to: 125, hr: 175), [120])
    }

    func test_cadenceLockDetector_jumpAndMatch() {
        var d = CadenceLockDetector()
        for s in 0..<5 { _ = d.ingest(timestamp: at(Double(s)), heartRateBpm: 150, cadenceSpm: 178) }
        XCTAssertFalse(d.isSuspected)
        XCTAssertTrue(d.ingest(timestamp: at(6), heartRateBpm: 177, cadenceSpm: 178))
        XCTAssertEqual(d.suspectedCount, 1)
        XCTAssertTrue(d.ingest(timestamp: at(7), heartRateBpm: 178, cadenceSpm: 178))
        XCTAssertEqual(d.suspectedCount, 1, "持續鎖定不重複計數")
        XCTAssertFalse(d.ingest(timestamp: at(8), heartRateBpm: 165, cadenceSpm: 178))
    }

    /// 心率無效：回 false 並清空狀態（不沿用斷訊前的突升證據）
    func test_cadenceLockDetector_nilHR_releasesAndClears() {
        var d = CadenceLockDetector()
        for s in 0..<5 { _ = d.ingest(timestamp: at(Double(s)), heartRateBpm: 150, cadenceSpm: 178) }
        XCTAssertTrue(d.ingest(timestamp: at(6), heartRateBpm: 177, cadenceSpm: 178))
        XCTAssertFalse(d.ingest(timestamp: at(7), heartRateBpm: nil, cadenceSpm: 178))
        XCTAssertFalse(d.isSuspected)
        XCTAssertFalse(d.ingest(timestamp: at(8), heartRateBpm: 177, cadenceSpm: 178),
                       "近期心率已清空，沒有突升證據")
        XCTAssertEqual(d.suspectedCount, 1)
    }

    /// 解除後 10 秒內再進入視為同一次鎖定，不重複計數；超過 10 秒才計新的一次
    func test_cadenceLockDetector_reentryDebounce() {
        var d = CadenceLockDetector()
        for s in 0..<5 { _ = d.ingest(timestamp: at(Double(s)), heartRateBpm: 150, cadenceSpm: 178) }
        XCTAssertTrue(d.ingest(timestamp: at(6), heartRateBpm: 177, cadenceSpm: 178))
        XCTAssertFalse(d.ingest(timestamp: at(7), heartRateBpm: 170, cadenceSpm: 178))   // 解除 @7
        XCTAssertTrue(d.ingest(timestamp: at(8), heartRateBpm: 177, cadenceSpm: 178))    // 10 秒內再進入
        XCTAssertEqual(d.suspectedCount, 1, "抖動再進入不重複計數")

        XCTAssertFalse(d.ingest(timestamp: at(9), heartRateBpm: 160, cadenceSpm: 178))   // 解除 @9
        for s in 10..<25 { _ = d.ingest(timestamp: at(Double(s)), heartRateBpm: 150, cadenceSpm: 178) }
        XCTAssertTrue(d.ingest(timestamp: at(25), heartRateBpm: 177, cadenceSpm: 178))   // 距解除 16 秒
        XCTAssertEqual(d.suspectedCount, 2)
    }

    func test_cadenceLockDetector_reversedTimestamp_ignored() {
        var d = CadenceLockDetector()
        for s in 0..<5 { _ = d.ingest(timestamp: at(Double(s)), heartRateBpm: 150, cadenceSpm: 178) }
        XCTAssertTrue(d.ingest(timestamp: at(6), heartRateBpm: 177, cadenceSpm: 178))
        XCTAssertTrue(d.ingest(timestamp: at(3), heartRateBpm: 120, cadenceSpm: 178), "倒序樣本忽略，維持現狀")
        XCTAssertEqual(d.suspectedCount, 1)
    }
}

// MARK: - Cardiac Drift

final class CardiacDriftTrackerTests: XCTestCase {

    private func run(_ t: inout CardiacDriftTracker, from: Int, to: Int,
                     speed: Double = 3.4, hr: Int?, grade: Double? = nil) {
        for s in from..<to {
            t.ingest(CardiacDriftSample(movingElapsedSec: Double(s), speedMps: speed,
                                        heartRateBpm: hr, gradePercent: grade))
        }
    }

    func test_baselineEstablishedAt22min() {
        var t = CardiacDriftTracker(targetPaceSecPerKm: 298)
        run(&t, from: 0, to: 1_319, hr: 150)
        XCTAssertFalse(t.baseline.isEstablished)
        run(&t, from: 1_319, to: 1_321, hr: 150)
        XCTAssertTrue(t.baseline.isEstablished)
        XCTAssertEqual(t.baseline.efBase ?? 0, 3.4 / 150, accuracy: 1e-9)
        XCTAssertEqual(t.baseline.validSampleCount, 601, "720...1320 秒")
    }

    func test_driftPercent_matchesFormula() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_321, hr: 150)
        run(&t, from: 1_321, to: 1_800, hr: 165)
        XCTAssertNotNil(t.latestDriftPercent)
        // (EF_base − EF_curr)/EF_base = 1 − 150/165
        XCTAssertEqual(t.latestDriftPercent ?? 0, (1 - 150.0 / 165.0) * 100, accuracy: 0.01)
        XCTAssertFalse(t.isDriftUnavailable)
    }

    func test_warmupAndGradeAndLowSpeed_excluded() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 720, speed: 1.5, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, 0, "熱身期不計")
        run(&t, from: 720, to: 900, speed: 1.5, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, 0, "v30 < 1.8 m/s 不計")
        run(&t, from: 900, to: 1_000, hr: 150, grade: 3.0)
        XCTAssertEqual(t.baseline.validSampleCount, 0, "|grade| > 2.5% 不計")
        run(&t, from: 1_000, to: 1_010, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, 10, "條件皆符合時計入")
    }

    func test_belowTargetPace75_excluded() {
        // 目標 4:58/km ≈ 3.356 m/s，75% ≈ 2.517 m/s；2.4 m/s 雖 ≥ 1.8 仍需排除
        var t = CardiacDriftTracker(targetPaceSecPerKm: 298)
        run(&t, from: 0, to: 1_000, speed: 2.4, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, 0)
    }

    func test_insufficientSamples_driftUnavailable() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_100, hr: 150)
        run(&t, from: 1_100, to: 2_000, hr: nil)     // 心率斷訊
        XCTAssertTrue(t.isDriftUnavailable)
        XCTAssertNil(t.summaryDriftPercent)
    }

    func test_baselineDeferred_untilEnoughSamples() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_000, hr: 150)          // 280 有效
        run(&t, from: 1_000, to: 1_400, hr: nil)      // 斷訊
        XCTAssertFalse(t.baseline.isEstablished)
        run(&t, from: 1_400, to: 1_540, hr: 150)      // 再 140 → 420
        XCTAssertTrue(t.baseline.isEstablished)
    }

    func test_restoredBaseline_continues() {
        let restored = CardiacDriftBaselineState(warmupElapsedSec: 1_400, validSampleCount: 600,
                                                 baseSpeedSum: 600 * 3.4, baseHRSum: 600 * 150,
                                                 efBase: 3.4 / 150, isEstablished: true)
        var t = CardiacDriftTracker(restored: restored)
        run(&t, from: 1_400, to: 1_700, hr: 150)
        XCTAssertEqual(t.latestDriftPercent ?? 99, 0, accuracy: 0.01)
    }

    /// 基準建立前即同步維護滾動視窗：基準建立後第一個 60 秒間隔就能產出 Drift%
    func test_rollingWindow_maintainedBeforeBaseline() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_321, hr: 150)          // 基準於 1320 建立
        XCTAssertTrue(t.baseline.isEstablished)
        XCTAssertNil(t.latestDriftPercent)
        run(&t, from: 1_321, to: 1_381, hr: 150)      // 1380 第一次滾動計算
        XCTAssertNotNil(t.latestDriftPercent)
        XCTAssertEqual(t.latestDriftPercent ?? 99, 0, accuracy: 0.01)
    }

    /// 暫停樣本清空速度 buffer：恢復後慢速不可借用暫停前的高速 v30
    func test_pause_clearsSpeedBuffer() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 800, hr: 150)
        let before = t.baseline.validSampleCount
        t.ingest(CardiacDriftSample(movingElapsedSec: 800, speedMps: 0, heartRateBpm: 150, isPaused: true))
        run(&t, from: 800, to: 810, speed: 1.5, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, before, "恢復後 v30 = 1.5 m/s < 1.8，不可計入")
    }

    func test_resumeAfterPause_clearsSpeedBuffer() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 800, hr: 150)
        let before = t.baseline.validSampleCount
        t.resumeAfterPause()
        run(&t, from: 800, to: 810, speed: 1.5, hr: 150)
        XCTAssertEqual(t.baseline.validSampleCount, before)
    }

    /// 持久化狀態含最新 Drift% 與 decoupling 分鐘累計，經 JSON 往返後可延續
    func test_persistedState_includesDriftAndBuckets() throws {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_321, hr: 150)
        run(&t, from: 1_321, to: 1_800, hr: 165)
        let drift = try XCTUnwrap(t.latestDriftPercent)
        let decoupling = try XCTUnwrap(t.aerobicDecouplingPercent())

        let data = try JSONEncoder().encode(t.persistedState)
        let state = try JSONDecoder().decode(CardiacDriftBaselineState.self, from: data)
        XCTAssertEqual(state, t.persistedState)

        let restored = CardiacDriftTracker(restored: state)
        XCTAssertEqual(restored.latestDriftPercent ?? 0, drift, accuracy: 1e-9)
        XCTAssertEqual(restored.summaryDriftPercent ?? 0, drift, accuracy: 1e-9)
        XCTAssertEqual(restored.aerobicDecouplingPercent() ?? 0, decoupling, accuracy: 1e-9)
    }

    /// 非有限值輸入不可 crash，也不可計入
    func test_nonFiniteInput_ignoredWithoutCrash() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_000, hr: 150)
        let before = t.baseline.validSampleCount
        t.ingest(CardiacDriftSample(movingElapsedSec: .nan, speedMps: 3.4, heartRateBpm: 150))
        t.ingest(CardiacDriftSample(movingElapsedSec: .infinity, speedMps: 3.4, heartRateBpm: 150))
        t.ingest(CardiacDriftSample(movingElapsedSec: 1_000, speedMps: .nan, heartRateBpm: 150))
        t.ingest(CardiacDriftSample(movingElapsedSec: 1_001, speedMps: 3.4, heartRateBpm: 150, gradePercent: .nan))
        t.ingest(CardiacDriftSample(movingElapsedSec: 1_002, speedMps: 3.4, heartRateBpm: 0))
        XCTAssertEqual(t.baseline.validSampleCount, before)
        t.ingest(CardiacDriftSample(movingElapsedSec: 1_003, speedMps: 3.4, heartRateBpm: 150))
        XCTAssertEqual(t.baseline.validSampleCount, before + 1, "後續正常樣本照常計入")
        XCTAssertTrue(t.baseline.baseSpeedSum.isFinite)
    }

    func test_aerobicDecoupling() {
        var t = CardiacDriftTracker()
        run(&t, from: 0, to: 1_920, hr: 150)
        run(&t, from: 1_920, to: 3_120, hr: 160)
        let dec = t.aerobicDecouplingPercent() ?? 0
        XCTAssertEqual(dec, (1 - 150.0 / 160.0) * 100, accuracy: 0.05)
    }
}

// MARK: - Distance Pipeline

final class DistancePipelineTests: XCTestCase {

    /// 緯度 1 度 ≈ 111_195m；沿經線移動 meters 公尺
    private func fix(_ sec: Double, north meters: Double, acc: Double = 5, speed: Double = 3) -> DistanceFix {
        DistanceFix(timestamp: at(sec), latitude: 25.0 + meters / 111_195.08,
                    longitude: 121.5, horizontalAccuracy: acc, speedMps: speed)
    }

    func test_haversine_oneDegreeLatitude() {
        XCTAssertEqual(GeoMath.distanceMeters(lat1: 0, lon1: 0, lat2: 1, lon2: 0), 111_195, accuracy: 5)
    }

    func test_accumulatesNormalRun() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        XCTAssertEqual(p.process(fix(0, north: 0)), .referenceSet)
        for s in 1...10 { _ = p.process(fix(Double(s), north: Double(s) * 3.3)) }
        XCTAssertEqual(p.rawDistanceMeters, 33, accuracy: 0.1)
    }

    func test_accuracyFilter_rejectsPoorAndNegative() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        XCTAssertEqual(p.process(fix(1, north: 3, acc: -1)), .rejectedAccuracy)
        XCTAssertEqual(p.process(fix(2, north: 6, acc: 30)), .rejectedAccuracy, "高精度點後 5 秒內不放寬")
        XCTAssertEqual(p.process(fix(3, north: 9, acc: 40)), .rejectedAccuracy)
    }

    /// 高架橋下：5 秒後放寬到 35m。放寬後第一點與前一高精度點相隔 6 秒（短中斷）但本點為低精度 →
    /// 依「前後點精度良好」規則不插補；之後連續 1Hz 的低精度點正常累加並標記 lowConfidence
    func test_accuracyRelaxedAfter5s_marksLowConfidence() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        XCTAssertEqual(p.process(fix(6, north: 18, acc: 30)), .shortGapNotInterpolated(gapSec: 6))
        XCTAssertEqual(p.rawDistanceMeters, 0)
        XCTAssertEqual(p.gpsGapTotalSec, 6)
        XCTAssertFalse(p.gpsGapNoticePending, "短中斷不提示校正")

        let out = p.process(fix(7, north: 21, acc: 30))
        XCTAssertEqual(out, .accepted(deltaMeters: GeoMath.distanceMeters(fix(6, north: 18), fix(7, north: 21)),
                                      lowConfidence: true))
    }

    /// 短中斷：前一點為低精度、本點高精度 → 仍不插補
    func test_shortGap_prevLowAccuracy_notInterpolated() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        _ = p.process(fix(6, north: 18, acc: 30))
        _ = p.process(fix(7, north: 21, acc: 30))
        let before = p.rawDistanceMeters
        XCTAssertEqual(p.process(fix(10, north: 30)), .shortGapNotInterpolated(gapSec: 3))
        XCTAssertEqual(p.rawDistanceMeters, before)
        // 下一個 1Hz 高精度點恢復正常累加
        guard case .accepted(let d, let low) = p.process(fix(11, north: 33)) else { return XCTFail() }
        XCTAssertEqual(d, 3, accuracy: 0.05)
        XCTAssertFalse(low)
    }

    /// 被剔除的跳點不可重置精度放寬計時（lastHighAccuracyAt 需在時間 / 跳點驗證後才更新）
    func test_relaxTimer_notResetByRejectedOutlier() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        guard case .rejectedOutlier = p.process(fix(1, north: 30)) else { return XCTFail() }
        XCTAssertEqual(p.process(fix(6, north: 18, acc: 30)), .shortGapNotInterpolated(gapSec: 6),
                       "若跳點刷新計時，t=6 距 t=1 僅 5 秒會被判 rejectedAccuracy")
    }

    func test_timestampRegression_rejected() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(10, north: 0))
        XCTAssertEqual(p.process(fix(4, north: 3)), .rejectedTimestamp)
        XCTAssertEqual(p.process(fix(10, north: 3)), .rejectedTimestamp)
        guard case .accepted = p.process(fix(11, north: 3)) else { return XCTFail() }
    }

    func test_invalidCoordinates_rejected() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        let bad: [DistanceFix] = [
            DistanceFix(timestamp: at(0), latitude: .nan, longitude: 121.5, horizontalAccuracy: 5),
            DistanceFix(timestamp: at(0), latitude: 25, longitude: .infinity, horizontalAccuracy: 5),
            DistanceFix(timestamp: at(0), latitude: 91, longitude: 121.5, horizontalAccuracy: 5),
            DistanceFix(timestamp: at(0), latitude: 25, longitude: -180.5, horizontalAccuracy: 5),
        ]
        for f in bad { XCTAssertEqual(p.process(f), .rejectedInvalidCoordinate) }
        XCTAssertEqual(p.process(DistanceFix(timestamp: at(0), latitude: 25, longitude: 121.5,
                                             horizontalAccuracy: .nan)), .rejectedAccuracy)
        XCTAssertNil(p.lastValidFix, "無效點不可成為參考點")
        XCTAssertEqual(p.process(fix(1, north: 0)), .referenceSet)
    }

    /// 裝置速度為 NaN 時視為無效，改用推算速度，不 crash
    func test_nonFiniteDeviceSpeed_fallsBack() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        guard case .accepted = p.process(fix(1, north: 3.3, speed: .nan)) else { return XCTFail() }
        XCTAssertEqual(p.rawDistanceMeters, 3.3, accuracy: 0.05)
    }

    func test_outlierJump_rejected() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        guard case .rejectedOutlier = p.process(fix(1, north: 30)) else { return XCTFail("30 m/s 應剔除") }
        XCTAssertEqual(p.rawDistanceMeters, 0)
        // 下一個正常點以原參考點計算
        _ = p.process(fix(2, north: 6))
        XCTAssertEqual(p.rawDistanceMeters, 6, accuracy: 0.05)
    }

    func test_outlierThreshold_perSport() {
        var boat = DistancePipeline(config: DistancePipelineConfig(sportMode: .dragonBoat))
        _ = boat.process(fix(0, north: 0))
        guard case .rejectedOutlier = boat.process(fix(1, north: 7.2)) else { return XCTFail() }

        var bike = DistancePipeline(config: DistancePipelineConfig(sportMode: .roadCycling))
        _ = bike.process(fix(0, north: 0))
        guard case .accepted = bike.process(fix(1, north: 20)) else { return XCTFail() }
    }

    func test_stationaryDrift_notAccumulated() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0, speed: 0.2))
        for s in 1...30 {
            XCTAssertEqual(p.process(fix(Double(s), north: Double(s % 2) * 2.0, speed: 0.2)), .rejectedStationary)
        }
        XCTAssertEqual(p.rawDistanceMeters, 0)
    }

    /// 慢走（0.4 m/s，每秒 < 3m 且裝置速度 < 0.5）：錨點不隨靜止點移動，位移累積到 3m 即計入
    func test_slowWalk_accumulatesViaAnchor() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0, speed: 0.4))
        for s in 1...20 { _ = p.process(fix(Double(s), north: Double(s) * 0.4, speed: 0.4)) }
        // t=8（3.2m）與 t=16（再 3.2m）各累加一次
        XCTAssertEqual(p.rawDistanceMeters, 6.4, accuracy: 0.05)
        XCTAssertEqual(p.anchorFix?.timestamp, at(16))
        XCTAssertEqual(p.lastFix?.timestamp, at(20))
    }

    /// 長時間原地停留（> 15 秒）後起跑：不可誤判 GPS 中斷
    func test_longStationary_notMisjudgedAsGap() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0, speed: 0))
        for s in 1...40 {
            XCTAssertEqual(p.process(fix(Double(s), north: Double(s % 2), speed: 0)), .rejectedStationary)
        }
        guard case .accepted = p.process(fix(41, north: 3.5, speed: 3)) else { return XCTFail("不可判為 gpsGap") }
        XCTAssertEqual(p.gpsGapTotalSec, 0)
        XCTAssertFalse(p.gpsGapNoticePending)
        XCTAssertEqual(p.rawDistanceMeters, 3.5, accuracy: 0.05)
    }

    func test_shortGap_interpolated_longGap_counted() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        // 12 秒短中斷：直線插補
        guard case .accepted(let d, _) = p.process(fix(12, north: 40)) else { return XCTFail() }
        XCTAssertEqual(d, 40, accuracy: 0.1)
        // 20 秒長中斷：不補距離、累計 gap
        XCTAssertEqual(p.process(fix(32, north: 110)), .gpsGap(gapSec: 20))
        XCTAssertEqual(p.rawDistanceMeters, 40, accuracy: 0.1)
        XCTAssertEqual(p.gpsGapTotalSec, 20)
        XCTAssertTrue(p.gpsGapNoticePending)
        // 復訊後由新參考點繼續累加
        _ = p.process(fix(33, north: 113))
        XCTAssertEqual(p.rawDistanceMeters, 43, accuracy: 0.1)
    }

    func test_resumeResetsReference() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(0, north: 0))
        _ = p.process(fix(1, north: 3))
        p.resetReference()
        XCTAssertEqual(p.process(fix(60, north: 200)), .referenceSet, "暫停期間位移不可灌入")
        XCTAssertEqual(p.rawDistanceMeters, 3, accuracy: 0.05)
    }

    func test_restoredFromCheckpoint_firstFixCountsAsGap() {
        let last = fix(100, north: 0)
        var p = DistancePipeline.restored(config: DistancePipelineConfig(sportMode: .running),
                                          rawDistanceMeters: 8_300, gpsGapTotalSec: 5, lastValidFix: last)
        XCTAssertEqual(p.process(fix(108, north: 25)), .gpsGap(gapSec: 8))
        XCTAssertEqual(p.rawDistanceMeters, 8_300)
        XCTAssertEqual(p.gpsGapTotalSec, 13)
    }

    func test_restored_withInvalidLastFix_treatedAsNoReference() {
        let bad = DistanceFix(timestamp: at(100), latitude: .nan, longitude: 121.5, horizontalAccuracy: 5)
        var p = DistancePipeline.restored(config: DistancePipelineConfig(sportMode: .running),
                                          rawDistanceMeters: 8_300, gpsGapTotalSec: 5, lastValidFix: bad)
        XCTAssertNil(p.lastValidFix)
        XCTAssertEqual(p.process(fix(108, north: 25)), .referenceSet)
        XCTAssertEqual(p.gpsGapTotalSec, 5)
    }
}

// MARK: - Background Modes

final class RunningBackgroundModesTests: XCTestCase {

    func test_backgroundModes_containsBluetoothCentral() throws {
        guard let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] else {
            throw XCTSkip("Host app Info.plist 讀不到 UIBackgroundModes，需以 host app 執行並檢查建置產物")
        }
        XCTAssertTrue(modes.contains("bluetooth-central"), "UIBackgroundModes 必須包含 bluetooth-central")
        XCTAssertTrue(modes.contains("location"))
        XCTAssertTrue(modes.contains("audio"))
    }
}

// MARK: - Clock Rollback / HR Freshness（深度 review 修正）

final class ClockRollbackAndFreshnessTests: XCTestCase {

    private func fix(_ sec: Double, north meters: Double, acc: Double = 5) -> DistanceFix {
        DistanceFix(timestamp: at(sec), latitude: 25.0 + meters / 111_195.08,
                    longitude: 121.5, horizontalAccuracy: acc, speedMps: 3)
    }

    func test_pipeline_staleLowAccuracyFix_doesNotResetReference() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(1000, north: 0))
        _ = p.process(fix(1001, north: 3))
        // 單筆過舊低精度快取點（Δt = -120s）：不可洗掉參考點
        XCTAssertEqual(p.process(fix(881, north: 0, acc: 65)), .rejectedTimestamp)
        XCTAssertNotNil(p.lastValidFix)
        // 後續正常定位仍可累加
        _ = p.process(fix(1002, north: 6))
        XCTAssertGreaterThan(p.rawDistanceMeters, 3)
    }

    func test_pipeline_highAccuracyClockRollback_resetsReference() {
        var p = DistancePipeline(config: DistancePipelineConfig(sportMode: .running))
        _ = p.process(fix(1000, north: 0))
        _ = p.process(fix(1001, north: 3))
        // 高精度且時間大幅回撥：視為系統時鐘重設，成為新參考點、不灌距離
        XCTAssertEqual(p.process(fix(800, north: 500)), .referenceSet)
        XCTAssertEqual(p.rawDistanceMeters, 3, accuracy: 0.05)
    }

    func test_highHR_clockRollback_windowRestarts() {
        var e = HighHeartRateAlertEngine(config: HighHeartRateAlertConfig(thresholdBpm: 175))
        _ = e.ingest(HeartRateAlertSample(timestamp: at(1000), heartRateBpm: 180))
        // 時鐘回撥 200 秒後的新樣本不可被當倒序忽略
        let d = e.ingest(HeartRateAlertSample(timestamp: at(800), heartRateBpm: 180))
        XCTAssertFalse(d.sampleIgnored, "回撥後樣本不可被當倒序忽略")
    }

    func test_hrFreshness_bleExpiresAfter5Sec_appleWatchAfter60() {
        XCTAssertEqual(HeartRateFreshness.validBpm(150, source: .ble, lastReceivedAt: at(0), now: at(5)), 150)
        XCTAssertNil(HeartRateFreshness.validBpm(150, source: .ble, lastReceivedAt: at(0), now: at(6)))
        XCTAssertEqual(HeartRateFreshness.validBpm(150, source: .appleWatch, lastReceivedAt: at(0), now: at(60)), 150)
        XCTAssertNil(HeartRateFreshness.validBpm(150, source: .appleWatch, lastReceivedAt: at(0), now: at(61)))
        XCTAssertNil(HeartRateFreshness.validBpm(0, source: .ble, lastReceivedAt: at(0), now: at(1)))
        XCTAssertNil(HeartRateFreshness.validBpm(150, source: .none, lastReceivedAt: at(0), now: at(1)))
    }
}
