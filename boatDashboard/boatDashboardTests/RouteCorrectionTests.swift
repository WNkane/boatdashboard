import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private enum RCGeo {
    static let baseLat = 25.0
    static let baseLon = 121.5
    static let metersPerLatDeg = 111_195.08
    static var metersPerLonDeg: Double { metersPerLatDeg * cos(baseLat * Double.pi / 180) }

    /// 相對 (baseLat, baseLon) 向北 northMeters、向東 eastMeters 的座標
    static func coord(northMeters: Double, eastMeters: Double = 0) -> (lat: Double, lon: Double) {
        (baseLat + northMeters / metersPerLatDeg,
         baseLon + eastMeters / metersPerLonDeg)
    }

    /// 向北直線路線（0...lengthMeters）
    static func straightNorthRoute(lengthMeters: Double, stepMeters: Double = 10, name: String? = "校正測試") -> GPXRoute {
        let count = max(1, Int((lengthMeters / stepMeters).rounded()))
        var lats: [Double] = []
        var lons: [Double] = []
        var pts: [GPXTrackPoint] = []
        for i in 0...count {
            let c = coord(northMeters: min(lengthMeters, Double(i) * stepMeters))
            lats.append(c.lat)
            lons.append(c.lon)
            pts.append(GPXTrackPoint(latitude: c.lat, longitude: c.lon))
        }
        return GPXRoute(name: name,
                        latitudes: lats,
                        longitudes: lons,
                        totalDistanceMeters: GPXParser.totalDistance(pts),
                        sourcePointCount: pts.count,
                        importedAt: Date(timeIntervalSince1970: 1_000))
    }
}

private func makeRCDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "RouteCorrectionTests.\(name)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

private let arbT0 = Date(timeIntervalSince1970: 50_000)

private func arbInput(_ t: Double, _ mode: RouteMatchMode?, cross: Double?, proj: Double?, gps: Double) -> RouteArbiterInput {
    RouteArbiterInput(timestamp: arbT0.addingTimeInterval(t),
                      engineMode: mode,
                      crossTrackMeters: cross,
                      projectedDistanceMeters: proj,
                      gpsRawDistanceMeters: gps)
}

/// t = 0...5 引擎 locked（proj = gps = 3t）→ t = 5 首次鎖定，main = 15、proj = 15、gps = 15
private func makeLockedArbiter(file: StaticString = #filePath, line: UInt = #line) -> RouteDistanceArbiter {
    var a = RouteDistanceArbiter()
    for t in 0...5 {
        let d = Double(t) * 3
        let e = a.ingest(arbInput(Double(t), .locked, cross: 2, proj: d, gps: d))
        if t < 5 {
            XCTAssertNil(e, file: file, line: line)
        } else {
            XCTAssertEqual(e, .firstLocked, file: file, line: line)
        }
    }
    XCTAssertEqual(a.state, .locked, file: file, line: line)
    XCTAssertEqual(a.mainDistanceMeters, 15, accuracy: 1e-9, file: file, line: line)
    return a
}

/// 由 locked（t=5, main 15）開始：t=6...15 offRoute crossTrack 120 → t=16 確認失鎖（main 48，fallback）
private func makeFallbackArbiter(file: StaticString = #filePath, line: UInt = #line) -> RouteDistanceArbiter {
    var a = makeLockedArbiter(file: file, line: line)
    for t in 6...15 {
        XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 120, proj: 15, gps: Double(t) * 3)),
                     file: file, line: line)
    }
    XCTAssertEqual(a.ingest(arbInput(16, .offRoute, cross: 120, proj: 15, gps: 48)), .unlocked, file: file, line: line)
    XCTAssertEqual(a.state, .fallback, file: file, line: line)
    XCTAssertEqual(a.mainDistanceMeters, 48, accuracy: 1e-9, file: file, line: line)
    return a
}

/// 可重現的偽亂數（測試用）
private struct RCRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 11
    }
    mutating func unit() -> Double { Double(next() % 1_000_000) / 1_000_000 }
    mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
}

// MARK: - 1. Arbiter Pure Logic

final class RouteDistanceArbiterTests: XCTestCase {

    func test_searchingAccumulatesGps_lockRequires5Sec_firstLockEvent_continuousEvenWith500mGap() {
        var a = RouteDistanceArbiter()
        XCTAssertEqual(a.status, .searching)
        // 搜尋中：主距離 = GPS
        for t in 0..<10 {
            let gps = Double(t) * 3
            XCTAssertNil(a.ingest(arbInput(Double(t), .searching, cross: 120, proj: 0, gps: gps)))
            XCTAssertEqual(a.mainDistanceMeters, gps, accuracy: 1e-9)
        }
        // t = 10 起引擎 locked，投影絕對值比 GPS 多 ~500 m：4 秒內（t = 10...14）不切換
        for t in 10...14 {
            let gps = Double(t) * 3
            let proj = 500 + Double(t - 10) * 3
            XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 5, proj: proj, gps: gps)), "t=\(t) 未滿 5 秒不得鎖定")
            XCTAssertEqual(a.status, .searching)
            XCTAssertEqual(a.mainDistanceMeters, gps, accuracy: 1e-9)
        }
        // 滿 5 秒：首次鎖定，距離連續（仍為 45，不跳到 515）
        XCTAssertEqual(a.ingest(arbInput(15, .locked, cross: 5, proj: 515, gps: 45)), .firstLocked)
        XCTAssertEqual(a.status, .locked)
        XCTAssertEqual(a.mainDistanceMeters, 45, accuracy: 1e-9, "切換當下不得跳變")

        // 鎖定後吃投影增量（3.3 m/s），不吃 GPS 增量（3 m/s）
        for t in 16...25 {
            let proj = 515 + Double(t - 15) * 3.3
            XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 5, proj: proj, gps: Double(t) * 3)))
            XCTAssertEqual(a.mainDistanceMeters, 45 + Double(t - 15) * 3.3, accuracy: 1e-6)
        }
        XCTAssertEqual(a.distanceSourceKind, .routeCorrection)
    }

    func test_lockCandidateResetsWhenEngineLeavesLocked() {
        var a = RouteDistanceArbiter()
        for t in 0...3 { XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 5, proj: Double(t) * 3, gps: Double(t) * 3))) }
        // 第 4 秒引擎失鎖 → 候選計時歸零
        XCTAssertNil(a.ingest(arbInput(4, .offRoute, cross: 90, proj: 9, gps: 12)))
        for t in 5...9 { XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 5, proj: Double(t) * 3, gps: Double(t) * 3)), "t=\(t)") }
        XCTAssertEqual(a.ingest(arbInput(10, .locked, cross: 5, proj: 30, gps: 30)), .firstLocked)
    }

    func test_locked_usesProjectionIncrementsNotGps() {
        var a = makeLockedArbiter()
        // GPS 一次跳 65 m，投影只前進 3 m → 主距離只加 3
        XCTAssertNil(a.ingest(arbInput(6, .locked, cross: 3, proj: 18, gps: 80)))
        XCTAssertEqual(a.mainDistanceMeters, 18, accuracy: 1e-9)
        XCTAssertNil(a.ingest(arbInput(7, .locked, cross: 3, proj: 21, gps: 81)))
        XCTAssertEqual(a.mainDistanceMeters, 21, accuracy: 1e-9)
    }

    func test_unlockDebounce_9secNoUnlock_provisionalGps_thenEngineRelockDoesNotDoubleCount() {
        var a = makeLockedArbiter()
        // t = 6...15：引擎 offRoute（crossTrack 100）持續 9 秒，投影凍結在 15；不失鎖，但以 GPS 增量暫計
        for t in 6...15 {
            let gps = Double(t) * 3
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 100, proj: 15, gps: gps)), "t=\(t) 未滿 10 秒不得失鎖")
            XCTAssertEqual(a.status, .locked)
            XCTAssertEqual(a.mainDistanceMeters, gps, accuracy: 1e-9, "防抖期距離以 GPS 暫計，不遺失不停滯")
        }
        // t = 16 引擎重鎖，投影追趕到 50（GPS 暫計 48）→ 取 max = 50，不相加
        XCTAssertNil(a.ingest(arbInput(16, .locked, cross: 5, proj: 50, gps: 48)))
        XCTAssertEqual(a.mainDistanceMeters, 50, accuracy: 1e-9)
        // 之後只吃投影增量
        XCTAssertNil(a.ingest(arbInput(17, .locked, cross: 5, proj: 53, gps: 51)))
        XCTAssertEqual(a.mainDistanceMeters, 53, accuracy: 1e-9, "投影追趕增量不得與 GPS 暫計重複計算")
        XCTAssertEqual(a.distanceSourceKind, .routeCorrection, "未確認失鎖不影響標註")
    }

    func test_unlockConfirmedAfter10s_fallsBackToGps_continuousAndMonotonic() {
        var a = makeFallbackArbiter()
        XCTAssertEqual(a.status, .fallback)
        XCTAssertEqual(a.distanceSourceKind, .mixedFallback)
        var prev = a.mainDistanceMeters
        for t in 17...20 {
            let gps = Double(t) * 3
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 150, proj: 15, gps: gps)))
            XCTAssertEqual(a.mainDistanceMeters, gps, accuracy: 1e-9, "退回後吃 GPS 增量")
            XCTAssertGreaterThanOrEqual(a.mainDistanceMeters, prev)
            prev = a.mainDistanceMeters
        }
    }

    func test_fastUnlock_beyond200mFor3Sec_butReturnWithin2SecDoesNotUnlock() {
        var a = makeLockedArbiter()
        for t in 6...8 {
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 250, proj: 15, gps: Double(t) * 3)), "t=\(t)")
        }
        XCTAssertEqual(a.ingest(arbInput(9, .offRoute, cross: 250, proj: 15, gps: 27)), .unlocked)
        XCTAssertEqual(a.status, .fallback)

        var b = makeLockedArbiter()
        XCTAssertNil(b.ingest(arbInput(6, .offRoute, cross: 250, proj: 15, gps: 18)))
        XCTAssertNil(b.ingest(arbInput(7, .offRoute, cross: 250, proj: 15, gps: 21)))
        XCTAssertNil(b.ingest(arbInput(8, .locked, cross: 5, proj: 24, gps: 24)))
        for t in 9...14 {
            XCTAssertNil(b.ingest(arbInput(Double(t), .locked, cross: 5, proj: Double(t) * 3, gps: Double(t) * 3)))
        }
        XCTAssertEqual(b.status, .locked)
        XCTAssertEqual(b.distanceSourceKind, .routeCorrection)
    }

    func test_hysteresisBand40to80_doesNotAccumulateUnlock_butProvisionalKeepsCounting() {
        var a = makeLockedArbiter()
        // t = 6 偏離 100 m（引擎 offRoute），之後回到 60 m（引擎遲滯仍 offRoute）
        XCTAssertNil(a.ingest(arbInput(6, .offRoute, cross: 100, proj: 15, gps: 18)))
        for t in 7...25 {
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 60, proj: 15, gps: Double(t) * 3)),
                         "t=\(t)：40–80 m 帶不得累計失鎖")
            XCTAssertEqual(a.mainDistanceMeters, Double(t) * 3, accuracy: 1e-9, "投影凍結時仍以 GPS 暫計")
        }
        XCTAssertEqual(a.status, .locked)
        // 再次超過 80 m：失鎖計時重新起算，需滿 10 秒
        for t in 26...35 {
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 100, proj: 15, gps: Double(t) * 3)), "t=\(t)")
        }
        XCTAssertEqual(a.ingest(arbInput(36, .offRoute, cross: 100, proj: 15, gps: 108)), .unlocked)
        XCTAssertEqual(a.mainDistanceMeters, 108, accuracy: 1e-9)
    }

    func test_relockRequires5Sec_relockedEvent_continuous() {
        var a = makeFallbackArbiter()   // t = 16，main 48
        for t in 17...20 {
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: 120, proj: 15, gps: Double(t) * 3)))
        }
        // t = 21 起引擎重鎖，投影絕對值遠大於主距離（900+）
        for t in 21...25 {
            let proj = 900 + Double(t - 21) * 3
            XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 10, proj: proj, gps: Double(t) * 3)), "t=\(t)")
            XCTAssertEqual(a.status, .fallback)
            XCTAssertEqual(a.mainDistanceMeters, Double(t) * 3, accuracy: 1e-9)
        }
        XCTAssertEqual(a.ingest(arbInput(26, .locked, cross: 10, proj: 915, gps: 78)), .relocked)
        XCTAssertEqual(a.status, .locked)
        XCTAssertEqual(a.mainDistanceMeters, 78, accuracy: 1e-9, "重鎖當下連續不跳")
        for t in 27...30 {
            let proj = 915 + Double(t - 26) * 3.3
            XCTAssertNil(a.ingest(arbInput(Double(t), .locked, cross: 10, proj: proj, gps: Double(t) * 3)))
            XCTAssertEqual(a.mainDistanceMeters, 78 + Double(t - 26) * 3.3, accuracy: 1e-6)
        }
        XCTAssertEqual(a.distanceSourceKind, .mixedFallback, "重鎖後仍標為曾退回 GPS")
    }

    func test_monotonic_underRandomInterleavedInputs() {
        var rng = RCRandom(state: 20_261_223)
        var a = RouteDistanceArbiter()
        var gps = 0.0
        var proj = 0.0
        var prev = 0.0
        let modes: [RouteMatchMode] = [.searching, .locked, .offRoute]
        for i in 0..<5_000 {
            gps += rng.range(0, 8)
            // 刻意允許投影偶爾倒退（真實引擎不會），驗證仲裁器自身的單調保護
            proj = max(0, proj + rng.range(-5, 10))
            let mode = modes[Int(rng.next() % 3)]
            let cross: Double? = rng.unit() < 0.1 ? nil : rng.range(0, 300)
            if i % 397 == 0 { a.noteResumeOrRestore() }
            _ = a.ingest(arbInput(Double(i), mode, cross: cross, proj: proj, gps: gps))
            XCTAssertGreaterThanOrEqual(a.mainDistanceMeters, prev - 1e-9, "i=\(i) 主距離不得倒退")
            prev = a.mainDistanceMeters
        }
        XCTAssertGreaterThan(prev, 0)
    }

    func test_noteResumeOrRestore_skipsJumpOnNextInput() {
        var a = makeLockedArbiter()   // main 15
        a.noteResumeOrRestore()
        // 暫停期間位移：投影 +500、GPS +400 → 下一筆只重新錨定
        XCTAssertNil(a.ingest(arbInput(60, .locked, cross: 3, proj: 515, gps: 415)))
        XCTAssertEqual(a.mainDistanceMeters, 15, accuracy: 1e-9)
        XCTAssertNil(a.ingest(arbInput(61, .locked, cross: 3, proj: 518, gps: 418)))
        XCTAssertEqual(a.mainDistanceMeters, 18, accuracy: 1e-9)

        var f = makeFallbackArbiter()   // main 48（GPS 來源）
        f.noteResumeOrRestore()
        XCTAssertNil(f.ingest(arbInput(80, .offRoute, cross: 150, proj: 15, gps: 448)))
        XCTAssertEqual(f.mainDistanceMeters, 48, accuracy: 1e-9)
        XCTAssertNil(f.ingest(arbInput(81, .offRoute, cross: 150, proj: 15, gps: 451)))
        XCTAssertEqual(f.mainDistanceMeters, 51, accuracy: 1e-9)
    }

    func test_nonFiniteInputsIgnored() {
        var a = makeLockedArbiter()
        XCTAssertNil(a.ingest(arbInput(6, .locked, cross: 3, proj: 18, gps: .nan)))
        XCTAssertNil(a.ingest(arbInput(7, .locked, cross: 3, proj: .infinity, gps: 21)))
        XCTAssertNil(a.ingest(arbInput(8, .offRoute, cross: .nan, proj: 15, gps: 24)))
        XCTAssertEqual(a.mainDistanceMeters, 15, accuracy: 1e-9, "非有限輸入不得更新")
        XCTAssertEqual(a.state, .locked)

        // 搜尋中：非有限投影不得推進鎖定計時
        var s = RouteDistanceArbiter()
        for t in 0...10 {
            XCTAssertNil(s.ingest(arbInput(Double(t), .locked, cross: 5, proj: .nan, gps: Double(t))))
        }
        XCTAssertEqual(s.status, .searching)
    }

    func test_nilProjection_onlyGps_noLockEvents_andDegrade() {
        var a = RouteDistanceArbiter()
        for t in 0...20 {
            XCTAssertNil(a.ingest(arbInput(Double(t), nil, cross: nil, proj: nil, gps: Double(t) * 3)))
        }
        XCTAssertEqual(a.status, .searching)
        XCTAssertEqual(a.mainDistanceMeters, 60, accuracy: 1e-9)
        XCTAssertEqual(a.distanceSourceKind, .gps)

        // 鎖定中失去投影來源（復原時引擎無法建立）→ fallback，以 lastMain 錨定 GPS
        var b = makeLockedArbiter()   // main 15
        b.degradeToGpsOnly()
        XCTAssertEqual(b.status, .fallback)
        XCTAssertEqual(b.distanceSourceKind, .mixedFallback)
        XCTAssertNil(b.ingest(arbInput(100, nil, cross: nil, proj: nil, gps: 300)))
        XCTAssertEqual(b.mainDistanceMeters, 15, accuracy: 1e-9)
        XCTAssertNil(b.ingest(arbInput(101, nil, cross: nil, proj: nil, gps: 303)))
        XCTAssertEqual(b.mainDistanceMeters, 18, accuracy: 1e-9)
    }

    func test_persistedState_codableRoundTrip_andSanitization() throws {
        let s = RouteArbiterPersistedState(state: .fallback, anchorMainMeters: 123.4, anchorSourceMeters: 56.7,
                                           lastMainMeters: 130, everLocked: true, everUnlocked: true)
        let data = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(RouteArbiterPersistedState.self, from: data), s)

        var restored = RouteDistanceArbiter(restored: s)
        XCTAssertEqual(restored.persistedState, s)
        XCTAssertEqual(restored.status, .fallback)
        XCTAssertEqual(restored.distanceSourceKind, .mixedFallback)
        // 還原後第一筆只重新錨定
        XCTAssertNil(restored.ingest(arbInput(0, .offRoute, cross: 150, proj: 0, gps: 999)))
        XCTAssertEqual(restored.mainDistanceMeters, 130, accuracy: 1e-9)

        // 負值 / 極大值 / NaN 消毒為 0；locked 狀態補齊 everLocked
        let bad = RouteArbiterPersistedState(state: .locked, anchorMainMeters: -5, anchorSourceMeters: 1e12,
                                             lastMainMeters: -1, everLocked: false, everUnlocked: false)
        let badJSON = try JSONEncoder().encode(bad)
        let decodedBad = try JSONDecoder().decode(RouteArbiterPersistedState.self, from: badJSON)
        let sanitized = RouteDistanceArbiter(restored: decodedBad)
        XCTAssertEqual(sanitized.persistedState.anchorMainMeters, 0)
        XCTAssertEqual(sanitized.persistedState.anchorSourceMeters, 0)
        XCTAssertEqual(sanitized.persistedState.lastMainMeters, 0)
        XCTAssertTrue(sanitized.everLocked)
        XCTAssertEqual(sanitized.distanceSourceKind, .routeCorrection)

        let nanState = RouteArbiterPersistedState(state: .searching, anchorMainMeters: .nan, anchorSourceMeters: .infinity,
                                                  lastMainMeters: .nan, everLocked: false, everUnlocked: true)
        let nanArbiter = RouteDistanceArbiter(restored: nanState)
        XCTAssertEqual(nanArbiter.mainDistanceMeters, 0)
        XCTAssertTrue(nanArbiter.everLocked, "曾失鎖必曾鎖定")

        // 未知狀態字串無法解碼（由 checkpoint 層以 try? 捨棄）
        let unknown = Data(#"{"state":"bogus","anchorMainMeters":1,"anchorSourceMeters":1,"lastMainMeters":1,"everLocked":true,"everUnlocked":false}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(RouteArbiterPersistedState.self, from: unknown))
    }

    func test_distanceSourceKind_classification() {
        var a = RouteDistanceArbiter()
        XCTAssertEqual(a.distanceSourceKind, .gps)
        // 長時間搜尋（GPS 段）不影響之後的標註
        for t in 0..<100 { _ = a.ingest(arbInput(Double(t), .searching, cross: 120, proj: 0, gps: Double(t) * 3)) }
        XCTAssertEqual(a.distanceSourceKind, .gps)
        for t in 100...105 { _ = a.ingest(arbInput(Double(t), .locked, cross: 5, proj: Double(t), gps: Double(t) * 3)) }
        XCTAssertEqual(a.status, .locked)
        XCTAssertEqual(a.distanceSourceKind, .routeCorrection)

        XCTAssertEqual(DistanceSourceKind.gps.displayName, "GPS")
        XCTAssertEqual(DistanceSourceKind.routeCorrection.displayName, "路線校正")
        XCTAssertEqual(makeFallbackArbiter().distanceSourceKind, .mixedFallback)
    }

    func test_restore_fallbackStateWithoutEverUnlocked_labelledMixed() {
        // 資料矛盾：fallback 但 everLocked / everUnlocked 皆 false → 補齊為曾失鎖、曾鎖定
        let s = RouteArbiterPersistedState(state: .fallback, anchorMainMeters: 100, anchorSourceMeters: 90,
                                           lastMainMeters: 100, everLocked: false, everUnlocked: false)
        let a = RouteDistanceArbiter(restored: s)
        XCTAssertTrue(a.everUnlocked)
        XCTAssertTrue(a.everLocked)
        XCTAssertEqual(a.status, .fallback)
        XCTAssertEqual(a.distanceSourceKind, .mixedFallback, "fallback 不得誤標為路線校正")

        // 只缺 everUnlocked（everLocked 為 true）同樣補齊
        var s2 = s
        s2.everLocked = true
        XCTAssertEqual(RouteDistanceArbiter(restored: s2).distanceSourceKind, .mixedFallback)

        // 補結案路徑同一判斷
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: arbT0,
                                         state: .paused, fuelingPlanSnapshotJSON: nil)
        cp.routeCorrectionEnabled = true
        cp.routeCorrectionState = s
        cp.mainBaseDistanceMeters = 100
        XCTAssertEqual(cp.distanceSourceKind, .mixedFallback)
    }

    func test_timestampRegression_restartsLockDebounce() {
        var a = RouteDistanceArbiter()
        var gps = 0.0
        func feed(_ t: Double) -> RouteCorrectionEvent? {
            gps += 3
            return a.ingest(arbInput(t, .locked, cross: 5, proj: gps, gps: gps))
        }
        // t = 10...14：候選起點 10，滿 4 秒未鎖定
        for t in 10...14 { XCTAssertNil(feed(Double(t)), "t=\(t)") }
        // 時間倒退到候選起點之前（t = 8）→ 候選起點以本筆重新起算
        XCTAssertNil(feed(8))
        // 重設後需自 8 起再滿 5 秒：t = 9...12 不鎖定，t = 13 鎖定
        //（若未重設，起點仍為 10，要到 t = 15 才鎖定）
        for t in 9...12 {
            XCTAssertNil(feed(Double(t)), "t=\(t)")
            XCTAssertEqual(a.status, .searching)
        }
        XCTAssertEqual(feed(13), .firstLocked)
    }

    func test_timestampRegression_restartsUnlockDebounce() {
        var a = makeLockedArbiter()   // t = 5，main 15
        var gps = 15.0
        func feed(_ t: Double) -> RouteCorrectionEvent? {
            gps += 3
            return a.ingest(arbInput(t, .offRoute, cross: 120, proj: 15, gps: gps))
        }
        // t = 6...14：失鎖候選起點 6，滿 8 秒未確認
        for t in 6...14 { XCTAssertNil(feed(Double(t)), "t=\(t)") }
        // 時間倒退到候選起點之前（t = 3）→ 失鎖候選起點以本筆重新起算
        XCTAssertNil(feed(3))
        // 重設後需自 3 起再滿 10 秒：t = 4...12 不失鎖，t = 13 確認
        //（若未重設，起點仍為 6，要到 t = 16 才確認）
        for t in 4...12 {
            XCTAssertNil(feed(Double(t)), "t=\(t)")
            XCTAssertEqual(a.status, .locked)
        }
        XCTAssertEqual(feed(13), .unlocked)
        XCTAssertEqual(a.status, .fallback)
    }

    func test_nilCrossTrack_usesSlow10SecUnlock_notFast3Sec() {
        var a = makeLockedArbiter()   // t = 5，main 15
        // 視窗內無候選（crossTrack nil）：視為超過 80 m 走 10 秒慢速失鎖，不觸發 200 m / 3 秒快速失鎖
        for t in 6...15 {
            XCTAssertNil(a.ingest(arbInput(Double(t), .offRoute, cross: nil, proj: 15, gps: Double(t) * 3)),
                         "t=\(t)：無候選未滿 10 秒不得失鎖（含第 3 秒 t=9）")
            XCTAssertEqual(a.status, .locked)
            XCTAssertEqual(a.mainDistanceMeters, Double(t) * 3, accuracy: 1e-9, "防抖期以 GPS 暫計")
        }
        XCTAssertEqual(a.ingest(arbInput(16, .offRoute, cross: nil, proj: 15, gps: 48)), .unlocked)
        XCTAssertEqual(a.status, .fallback)
        XCTAssertEqual(a.mainDistanceMeters, 48, accuracy: 1e-9)
    }
}

// MARK: - 2. Controller Integration

/// 跑步場次驅動器：每秒沿路線向北 dNorth、向東 dEast 移動一次（定位 + tick）
private final class RCRun {
    static let t0 = Date(timeIntervalSince1970: 100_000)

    let ctrl: RunningSessionController
    let store: SessionCheckpointStore
    var announcements: [RunningAnnouncement] = []
    var sec = 0
    var north = 0.0
    var east = 0.0
    var points: [PendingDataPoint] = []

    init(_ name: String, store: SessionCheckpointStore? = nil) {
        self.store = store ?? SessionCheckpointStore(defaults: makeRCDefaults(name))
        self.ctrl = RunningSessionController(checkpointStore: self.store)
        ctrl.onAnnouncement = { [weak self] in self?.announcements.append($0) }
        ctrl.onStopAnnouncements = {}
    }

    var now: Date { Self.t0.addingTimeInterval(Double(sec)) }

    func step(dNorth: Double = 3, dEast: Double = 0) {
        sec += 1
        north += dNorth
        east += dEast
        let c = RCGeo.coord(northMeters: north, eastMeters: east)
        let v = (dNorth * dNorth + dEast * dEast).squareRoot()
        ctrl.ingest(fix: DistanceFix(timestamp: now, latitude: c.lat, longitude: c.lon,
                                     horizontalAccuracy: 5, speedMps: v),
                    course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                    now: now)
        ctrl.tick(now: now, heartRateBpm: 150, cadenceSpm: 176)
        if points.count < 5 {
            points.append(PendingDataPoint(timestamp: now, speedKmh: v * 3.6, cadenceSpm: 176, heartRateBpm: 150,
                                           latitude: c.lat, longitude: c.lon, altitudeMeters: 10))
        }
    }

    func run(_ seconds: Int, dNorth: Double = 3, dEast: Double = 0) {
        for _ in 0..<seconds { step(dNorth: dNorth, dEast: dEast) }
    }

    /// GPS 中斷：人照常前進（每秒 dNorth），tick 照常，但不送定位。
    /// 下一次 `step()` 的定位與中斷前最後定位相差 seconds + 1 秒（> 15 秒即被距離管線判為 gpsGap）
    func gap(_ seconds: Int, dNorth: Double = 3) {
        for _ in 0..<seconds {
            sec += 1
            north += dNorth
            ctrl.tick(now: now, heartRateBpm: 150, cadenceSpm: 176)
        }
    }
}

/// 路線 3000 m、公告 3300 m → scaleFactor 1.1（投影距離明顯不同於 GPS）
private func makeRoutePlan(stations: [AidStation] = [], withRoute: Bool = true) -> FuelingPlan {
    FuelingPlan(name: "校正計畫",
                officialDistanceMeters: 3_300,
                preAlertMeters: 200,
                stations: stations,
                gpxRoute: withRoute ? RCGeo.straightNorthRoute(lengthMeters: 3_000, stepMeters: 10) : nil)
}

private func prefs(routeCorrection: Bool) -> RunningPreferences {
    var p = RunningPreferences()
    p.routeCorrectionEnabled = routeCorrection
    return p
}

/// 偏離路線情境：直線 30 秒 → 30 秒斜向偏離到東 150 m → 維持 15 秒 → 30 秒回到路線 → 直線 35 秒。
/// 回傳每秒有效距離。橫移每秒東 5 m + 北 3 m（合成 5.8 m/s < 跑步速度上限 7.5 m/s，不被跳點濾掉）
private func runDriftScenario(_ r: RCRun, statusLog: inout [(sec: Int, status: RouteCorrectionStatus)]) -> [Double] {
    var eff: [Double] = []
    func record() {
        eff.append(r.ctrl.effectiveDistanceMeters)
        statusLog.append((r.sec, r.ctrl.routeCorrectionStatus))
    }
    for _ in 0..<30 { r.step(); record() }
    for _ in 0..<30 { r.step(dNorth: 3, dEast: 5); record() }
    for _ in 0..<15 { r.step(); record() }
    for _ in 0..<30 { r.step(dNorth: 3, dEast: -5); record() }
    for _ in 0..<35 { r.step(); record() }
    return eff
}

final class RouteCorrectionControllerTests: XCTestCase {

    func test_off_withRoute_identicalToNoRoute_shadowKept() throws {
        let stations = [AidStation(name: "800m水站", distanceMeters: 800, actions: [.water])]
        let a = RCRun("offA")
        let b = RCRun("offB")
        XCTAssertTrue(a.ctrl.start(plan: makeRoutePlan(stations: stations, withRoute: false),
                                   preferences: prefs(routeCorrection: false), now: RCRun.t0))
        XCTAssertTrue(b.ctrl.start(plan: makeRoutePlan(stations: stations),
                                   preferences: prefs(routeCorrection: false), now: RCRun.t0))
        for _ in 0..<300 {
            a.step(); b.step()
            XCTAssertEqual(a.ctrl.effectiveDistanceMeters, b.ctrl.effectiveDistanceMeters, accuracy: 1e-9)
            XCTAssertEqual(a.ctrl.currentPaceSecPerKm, b.ctrl.currentPaceSecPerKm)
            XCTAssertEqual(b.ctrl.routeCorrectionStatus, .off)
        }
        XCTAssertEqual(a.announcements, b.announcements, "關閉時有無路線不得影響任何播報")
        XCTAssertNil(a.ctrl.routeShadowDistanceMeters)
        XCTAssertNotNil(b.ctrl.routeShadowDistanceMeters, "關閉時仍維持 Shadow")
        let sb = try XCTUnwrap(b.ctrl.finish(now: b.now.addingTimeInterval(1)))
        XCTAssertEqual(sb.distanceSourceKind, .gps)
        XCTAssertNotNil(sb.routeShadowSummaryJSON)
        XCTAssertEqual(b.ctrl.routeCorrectionStatus, .off)
    }

    func test_on_withRoute_effectiveFollowsProjection_aidStationEarlier_paceUsesMainBase() throws {
        let stations = [AidStation(name: "800m水站", distanceMeters: 800, actions: [.water])]
        let on  = RCRun("onA")
        let off = RCRun("onB")
        XCTAssertTrue(on.ctrl.start(plan: makeRoutePlan(stations: stations), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        XCTAssertTrue(off.ctrl.start(plan: makeRoutePlan(stations: stations), preferences: prefs(routeCorrection: false), now: RCRun.t0))
        XCTAssertEqual(on.ctrl.routeCorrectionStatus, .searching)

        var onPreAlertSec: Int?
        var offPreAlertSec: Int?
        // 跑 350 秒：兩邊有效距離皆需 ≥ FinishTimeEstimator.minDistanceMeters（1000 m）才有預估
        // （on ≈ 3.3 × 350 − 4.8 = 1150.2、off = 3 × 349 = 1047）。
        // 路線 3000 m：350 秒僅前進 1050 m 路線公尺，遠未到終點，投影不會停在路線尾端
        for _ in 0..<350 {
            on.step(); off.step()
            if onPreAlertSec == nil, on.announcements.contains(where: { if case .aidPreAlert = $0 { return true }; return false }) {
                onPreAlertSec = on.sec
            }
            if offPreAlertSec == nil, off.announcements.contains(where: { if case .aidPreAlert = $0 { return true }; return false }) {
                offPreAlertSec = off.sec
            }
            if on.sec == 5 { XCTAssertEqual(on.ctrl.routeCorrectionStatus, .searching, "鎖定需持續 5 秒") }
        }
        XCTAssertEqual(on.ctrl.routeCorrectionStatus, .locked)
        // 第 6 秒鎖定（GPS 15 m），之後吃投影增量 3.3 m/s：350 秒時 ≈ 3.3 × 350 − 4.8 = 1150.2
        XCTAssertEqual(on.ctrl.effectiveDistanceMeters, 3.3 * 350 - 4.8, accuracy: 3)
        XCTAssertEqual(off.ctrl.effectiveDistanceMeters, 3 * 349, accuracy: 3)
        XCTAssertGreaterThan(on.ctrl.effectiveDistanceMeters - off.ctrl.effectiveDistanceMeters, 80)
        XCTAssertFalse(on.announcements.contains(.routeCorrectionRelocked), "首次鎖定不播報")
        XCTAssertFalse(on.announcements.contains(.routeCorrectionUnlocked))

        // 水站預告（600 m）以校正距離觸發，時間點較早
        let onSec = try XCTUnwrap(onPreAlertSec)
        let offSec = try XCTUnwrap(offPreAlertSec)
        XCTAssertLessThan(onSec, offSec - 10)

        // 即時配速吃主距離（3.3 m/s ≈ 303 s/km）；平均配速 = 移動時間 / 有效距離
        XCTAssertEqual(on.ctrl.currentPaceSecPerKm ?? 0, 1000 / 3.3, accuracy: 3)
        XCTAssertEqual(off.ctrl.currentPaceSecPerKm ?? 0, 1000 / 3.0, accuracy: 3)
        XCTAssertEqual(on.ctrl.averagePaceSecPerKm ?? 0,
                       on.ctrl.movingDurationSec / (on.ctrl.effectiveDistanceMeters / 1000), accuracy: 1e-6)
        // 預估完賽以校正距離推估：同樣時間跑得「更遠」→ 預估更快
        // 手算（目標 3300 m）：on 視窗 303.0 s/km、全程 ≈ 304.3 → 混合 ≈ 303.4，預估 ≈ 350 + 2.150 × 303.4 ≈ 1002 s；
        // off 視窗 333.3、全程 ≈ 334.3 → 混合 ≈ 333.6，預估 ≈ 350 + 2.253 × 333.6 ≈ 1102 s
        let pOn  = try XCTUnwrap(on.ctrl.finishEstimate.prediction, "on 距離已達 1000 m，必須有預估")
        let pOff = try XCTUnwrap(off.ctrl.finishEstimate.prediction, "off 距離已達 1000 m，必須有預估")
        XCTAssertLessThan(pOn.predictedFinishSec, pOff.predictedFinishSec)
        XCTAssertEqual(pOn.predictedFinishSec, 1002, accuracy: 10)
        XCTAssertEqual(pOff.predictedFinishSec, 1102, accuracy: 10)

        let summary = try XCTUnwrap(on.ctrl.finish(now: on.now.addingTimeInterval(1)))
        XCTAssertEqual(summary.distanceSourceKind, .routeCorrection)
        XCTAssertEqual(summary.effectiveDistanceMeters, 3.3 * 350 - 4.8, accuracy: 3)
        XCTAssertEqual(on.ctrl.routeCorrectionStatus, .off, "結束後回到 .off")
    }

    func test_on_workoutDistanceSegment_advancesByMainBase_notByCalibrationOffset() {
        let workout = WorkoutPlan(name: "400 間歇",
                                  intervals: [WorkoutInterval(durationSeconds: 120, targetHeartRate: 160, targetDistanceMeters: 400),
                                              WorkoutInterval(durationSeconds: 600, targetHeartRate: 140)],
                                  sportMode: .running)
        let on  = RCRun("wkOn")
        let off = RCRun("wkOff")
        XCTAssertTrue(on.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true),
                                    now: RCRun.t0, workoutPlan: workout))
        XCTAssertTrue(off.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: false),
                                     now: RCRun.t0, workoutPlan: workout))
        on.run(110); off.run(110)
        XCTAssertEqual(on.ctrl.workoutProgress?.currentIndex, 0)

        // 手動校正跳到 1 km：offset 跳變不得觸發換段
        let res = on.ctrl.calibrate(targetKm: 1, entry: .customKm, confirmed: true, now: on.now)
        guard case .applied = res else { return XCTFail("預期套用校正，實際：\(res)") }
        XCTAssertEqual(on.ctrl.effectiveDistanceMeters, 1_000, accuracy: 1e-6)
        XCTAssertEqual(on.ctrl.workoutProgress?.currentIndex, 0, "校正 offset 不觸發換段")

        // 主距離 ≈ 3.3 × sec − 4.8 → 約第 123 秒達 400 m；GPS raw 3 × (sec − 1) 需到第 135 秒
        on.run(15); off.run(15)
        XCTAssertEqual(on.ctrl.workoutProgress?.currentIndex, 1, "投影增量推進距離段")
        XCTAssertEqual(off.ctrl.workoutProgress?.currentIndex, 0)
    }

    func test_on_manualCalibrationOverridesThenProjectionAccumulates_andUndoRestores() throws {
        let r = RCRun("cal")
        XCTAssertTrue(r.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        r.run(300)
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked)
        let mainBefore = r.ctrl.effectiveDistanceMeters   // offset 0
        let res = r.ctrl.calibrate(targetKm: 1, entry: .quickButton, confirmed: false, now: r.now)
        guard case .applied = res else { return XCTFail("預期套用校正，實際：\(res)") }
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 1_000, accuracy: 1e-6)

        r.run(5)
        let mainAfter = mainBefore + 5 * 3.3
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 1_000 + (mainAfter - mainBefore), accuracy: 0.5,
                       "校正後以覆寫值為基準，續吃投影增量")
        XCTAssertTrue(r.ctrl.undoCalibration(now: r.now))
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, mainAfter, accuracy: 0.5, "Undo 回到主距離")
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked)
    }

    @MainActor
    func test_on_withoutRoute_unavailableStatus_gpsDistance_andRecordLabelledGps() throws {
        let on  = RCRun("noRouteOn")
        let off = RCRun("noRouteOff")
        XCTAssertTrue(on.ctrl.start(plan: makeRoutePlan(withRoute: false), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        XCTAssertTrue(off.ctrl.start(plan: makeRoutePlan(withRoute: false), preferences: prefs(routeCorrection: false), now: RCRun.t0))
        XCTAssertEqual(on.ctrl.routeCorrectionStatus, .unavailableNoRoute)
        for _ in 0..<120 {
            on.step(); off.step()
            XCTAssertEqual(on.ctrl.effectiveDistanceMeters, off.ctrl.effectiveDistanceMeters, accuracy: 1e-9)
        }
        XCTAssertEqual(on.ctrl.routeCorrectionStatus, .unavailableNoRoute)
        XCTAssertEqual(on.announcements, off.announcements)

        // 無計畫也同樣 unavailable（不崩潰）
        let none = RCRun("noRoutePlanNil")
        XCTAssertTrue(none.ctrl.start(plan: nil, preferences: prefs(routeCorrection: true), now: RCRun.t0))
        XCTAssertEqual(none.ctrl.routeCorrectionStatus, .unavailableNoRoute)

        let summary = try XCTUnwrap(on.ctrl.finish(now: on.now.addingTimeInterval(1)))
        XCTAssertEqual(summary.distanceSourceKind, .gps)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        XCTAssertTrue(DataStore.insertRunningActivity(points: on.points, summary: summary, into: ctx))
        let saved = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(saved.distanceSourceKind, .gps)
    }

    @MainActor
    func test_on_driftOffRoute_unlockAnnounced_gpsFallbackMonotonic_thenRelock_andRecordLabelledMixed() throws {
        let r = RCRun("drift")
        XCTAssertTrue(r.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        var log: [(sec: Int, status: RouteCorrectionStatus)] = []
        let eff = runDriftScenario(r, statusLog: &log)

        for i in 1..<eff.count {
            XCTAssertGreaterThanOrEqual(eff[i], eff[i - 1] - 1e-9, "第 \(i + 1) 秒有效距離倒退")
        }
        XCTAssertEqual(r.announcements.filter { $0 == .routeCorrectionUnlocked }.count, 1)
        XCTAssertEqual(r.announcements.filter { $0 == .routeCorrectionRelocked }.count, 1)
        let unlockIndex = try XCTUnwrap(r.announcements.firstIndex(of: .routeCorrectionUnlocked))
        let relockIndex = try XCTUnwrap(r.announcements.firstIndex(of: .routeCorrectionRelocked))
        XCTAssertLessThan(unlockIndex, relockIndex)

        // 偏離最遠處（第 61–75 秒）為 fallback；回到路線後重新鎖定
        XCTAssertTrue(log.filter { (61...75).contains($0.sec) }.allSatisfy { $0.status == .fallback })
        XCTAssertEqual(log.last?.status, .locked)
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked)

        // fallback 期間以 GPS 增量累計（橫移時每秒約 5.8 m，大於投影的 3.3 m）
        let fallbackGain = eff[74] - eff[60]   // 第 61→75 秒（直線北向，GPS 3 m/s）
        XCTAssertEqual(fallbackGain, 14 * 3, accuracy: 1.5)
        // 重鎖後吃投影增量
        let lockedGain = eff[139] - eff[119]
        XCTAssertEqual(lockedGain, 20 * 3.3, accuracy: 1.5)

        let summary = try XCTUnwrap(r.ctrl.finish(now: r.now.addingTimeInterval(1)))
        XCTAssertEqual(summary.distanceSourceKind, .mixedFallback)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        XCTAssertTrue(DataStore.insertRunningActivity(points: r.points, summary: summary, into: ctx))
        let saved = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(saved.distanceSourceKind, .mixedFallback)
        XCTAssertEqual(saved.distanceSourceRaw, "mixedFallback")
    }

    @MainActor
    func test_recordLabel_routeCorrection_persistedToSwiftData() throws {
        let r = RCRun("labelRoute")
        XCTAssertTrue(r.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        r.run(60)
        let summary = try XCTUnwrap(r.ctrl.finish(now: r.now.addingTimeInterval(1)))
        XCTAssertEqual(summary.distanceSourceKind, .routeCorrection)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        XCTAssertTrue(DataStore.insertRunningActivity(points: r.points, summary: summary, into: ctx))
        let saved = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(saved.distanceSourceKind, .routeCorrection)
        XCTAssertEqual(saved.totalDistanceMeters, summary.effectiveDistanceMeters, accuracy: 1e-6)

        // 未標註（舊紀錄）
        let legacy = DragonBoatActivity(name: "舊紀錄", startTime: Date(), totalDistanceMeters: 1, averageSpeedKmh: 1,
                                        maxSpeedKmh: 1, averageCadence: 0, maxCadence: 0,
                                        averageHeartRate: 0, maxHeartRate: 0)
        XCTAssertNil(legacy.distanceSourceKind)
        legacy.distanceSourceRaw = "unknown_value"
        XCTAssertNil(legacy.distanceSourceKind)
    }

    // MARK: Checkpoint

    func test_checkpoint_lockedPauseRestore_continuesRouteCorrectionEvenIfPreferenceOff() throws {
        let store = SessionCheckpointStore(defaults: makeRCDefaults())
        let r1 = RCRun("cp1", store: store)
        XCTAssertTrue(r1.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        r1.run(100)
        r1.ctrl.pause(now: r1.now.addingTimeInterval(1))
        let savedEff = r1.ctrl.effectiveDistanceMeters
        let cp = try XCTUnwrap(store.load())
        XCTAssertEqual(cp.routeCorrectionEnabled, true)
        XCTAssertEqual(cp.routeCorrectionState?.state, .locked)
        XCTAssertEqual(cp.mainBaseDistanceMeters ?? 0, savedEff, accuracy: 1e-9)
        XCTAssertEqual(cp.effectiveDistanceMeters, savedEff, accuracy: 1e-9)
        XCTAssertGreaterThan(savedEff - (cp.rawDistanceMeters - cp.startOffsetMeters), 20, "主距離明顯高於 GPS raw")

        // 新 controller 以「偏好已關閉」復原：仍延續本場路線校正
        let r2 = RCRun("cp2", store: store)
        r2.sec = r1.sec + 10
        r2.north = r1.north
        XCTAssertTrue(r2.ctrl.restore(from: cp, preferences: prefs(routeCorrection: false), now: r2.now))
        XCTAssertEqual(r2.ctrl.routeCorrectionStatus, .locked)
        XCTAssertEqual(r2.ctrl.effectiveDistanceMeters, savedEff, accuracy: 1e-9)
        r2.ctrl.resume(now: r2.now)
        r2.run(10)
        // 恢復後第一筆只重新錨定，其後 9 筆各 3.3 m
        XCTAssertEqual(r2.ctrl.effectiveDistanceMeters, savedEff + 9 * 3.3, accuracy: 1.0)
        XCTAssertEqual(r2.ctrl.routeCorrectionStatus, .locked)
        let summary = try XCTUnwrap(r2.ctrl.finish(now: r2.now.addingTimeInterval(1)))
        XCTAssertEqual(summary.distanceSourceKind, .routeCorrection)

        // 補結案路徑：由 checkpoint 導出距離與標註
        let archived = RunningSessionSummary.fromCheckpoint(cp, now: r1.now)
        XCTAssertEqual(archived.effectiveDistanceMeters, savedEff, accuracy: 1e-9)
        XCTAssertEqual(archived.distanceSourceKind, .routeCorrection)
    }

    func test_checkpoint_legacyJSONWithoutNewFields_restoresAsShadow() throws {
        let t0 = Date(timeIntervalSince1970: 200_000)
        let defaults = makeRCDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: t0,
                                         state: .paused, fuelingPlanSnapshotJSON: makeRoutePlan().snapshotJSON())
        cp.rawDistanceMeters = 3_456
        cp.movingDurationSec = 1_200
        try store.save(cp, now: t0.addingTimeInterval(1_200))

        // 明確移除新欄位，模擬舊版 JSON
        let raw = try XCTUnwrap(defaults.data(forKey: SessionCheckpointStore.storageKey))
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        obj.removeValue(forKey: "routeCorrectionEnabled")
        obj.removeValue(forKey: "routeCorrectionState")
        obj.removeValue(forKey: "mainBaseDistanceMeters")
        defaults.set(try JSONSerialization.data(withJSONObject: obj), forKey: SessionCheckpointStore.storageKey)

        let loaded = try XCTUnwrap(store.load())
        XCTAssertNil(loaded.routeCorrectionEnabled)
        XCTAssertNil(loaded.routeCorrectionState)
        XCTAssertNil(loaded.mainBaseDistanceMeters)
        XCTAssertFalse(loaded.isRouteCorrectionSession)
        XCTAssertEqual(loaded.effectiveDistanceMeters, 3_456, accuracy: 1e-9)
        XCTAssertNil(RunningSessionSummary.fromCheckpoint(loaded, now: t0.addingTimeInterval(1_300)).distanceSourceKind,
                     "舊 checkpoint 補結案不標註")

        // 偏好已開啟也維持 Shadow
        let ctrl = RunningSessionController(checkpointStore: store)
        ctrl.onAnnouncement = { _ in }
        ctrl.onStopAnnouncements = {}
        XCTAssertTrue(ctrl.restore(from: loaded, preferences: prefs(routeCorrection: true), now: t0.addingTimeInterval(1_300)))
        XCTAssertEqual(ctrl.routeCorrectionStatus, .off)
        XCTAssertNotNil(ctrl.routeShadowMode)
        XCTAssertEqual(ctrl.effectiveDistanceMeters, 3_456, accuracy: 1e-9)
        XCTAssertEqual(ctrl.distanceSourceKind, .gps)
    }

    func test_checkpoint_corruptRouteCorrectionState_loadsAndDoesNotRegressDistance() throws {
        let defaults = makeRCDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let r1 = RCRun("corrupt1", store: store)
        XCTAssertTrue(r1.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        r1.run(100)
        r1.ctrl.pause(now: r1.now.addingTimeInterval(1))
        let savedEff = r1.ctrl.effectiveDistanceMeters

        // 注入損毀的仲裁器狀態
        let raw = try XCTUnwrap(defaults.data(forKey: SessionCheckpointStore.storageKey))
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        obj["routeCorrectionState"] = ["state": "bogus", "lastMainMeters": "not_a_number"]
        defaults.set(try JSONSerialization.data(withJSONObject: obj), forKey: SessionCheckpointStore.storageKey)

        let loaded = try XCTUnwrap(store.load(), "損毀的 routeCorrectionState 不得拖垮整份 checkpoint")
        XCTAssertNil(loaded.routeCorrectionState)
        XCTAssertNotNil(loaded.mainBaseDistanceMeters)
        XCTAssertTrue(loaded.isRouteCorrectionSession)
        XCTAssertEqual(loaded.effectiveDistanceMeters, savedEff, accuracy: 1e-9, "有效距離以 mainBase 延續")
        XCTAssertLessThan(loaded.rawDistanceMeters - loaded.startOffsetMeters, savedEff - 20, "若退回 raw 會倒退")
        let archived = RunningSessionSummary.fromCheckpoint(loaded, now: r1.now)
        XCTAssertEqual(archived.effectiveDistanceMeters, savedEff, accuracy: 1e-9)
        XCTAssertNil(archived.distanceSourceKind, "狀態不明不標註")

        let r2 = RCRun("corrupt2", store: store)
        r2.sec = r1.sec + 10
        r2.north = r1.north
        XCTAssertTrue(r2.ctrl.restore(from: loaded, preferences: prefs(routeCorrection: false), now: r2.now))
        XCTAssertEqual(r2.ctrl.effectiveDistanceMeters, savedEff, accuracy: 1e-9, "復原不倒退")
        XCTAssertEqual(r2.ctrl.routeCorrectionStatus, .searching, "狀態不明 → 重新搜尋（有路線仍可再鎖定）")
        XCTAssertEqual(r2.ctrl.distanceSourceKind, .mixedFallback, "保守標註")

        r2.ctrl.resume(now: r2.now)
        var prev = r2.ctrl.effectiveDistanceMeters
        for _ in 0..<20 {
            r2.step()
            XCTAssertGreaterThanOrEqual(r2.ctrl.effectiveDistanceMeters, prev - 1e-9)
            prev = r2.ctrl.effectiveDistanceMeters
        }
        XCTAssertGreaterThan(prev, savedEff + 40)
        XCTAssertEqual(r2.ctrl.routeCorrectionStatus, .locked, "引擎仍鎖定路線 → 持續 5 秒後重鎖")
        XCTAssertTrue(r2.announcements.contains(.routeCorrectionRelocked))
    }

    func test_checkpoint_routeStateButRouteSnapshotUnusable_degradesToGpsFromLastMain() throws {
        let t0 = Date(timeIntervalSince1970: 300_000)
        let store = SessionCheckpointStore(defaults: makeRCDefaults())
        // 計畫快照不含路線（模擬路線損毀被捨棄），但 checkpoint 留有鎖定中的仲裁器狀態
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: t0,
                                         state: .paused, fuelingPlanSnapshotJSON: makeRoutePlan(withRoute: false).snapshotJSON())
        cp.rawDistanceMeters = 1_000
        cp.movingDurationSec = 300
        cp.routeCorrectionEnabled = true
        cp.routeCorrectionState = RouteArbiterPersistedState(state: .locked, anchorMainMeters: 1_050, anchorSourceMeters: 1_100,
                                                             lastMainMeters: 1_100, everLocked: true, everUnlocked: false)
        cp.mainBaseDistanceMeters = 1_100
        cp.lastValidLocation = CheckpointLocation(latitude: 25, longitude: 121.5, timestamp: t0.addingTimeInterval(300),
                                                  horizontalAccuracy: 5)
        try store.save(cp, now: t0.addingTimeInterval(300))
        let loaded = try XCTUnwrap(store.load())

        let r = RCRun("degrade", store: store)
        r.sec = Int(t0.timeIntervalSince(RCRun.t0)) + 310
        XCTAssertTrue(r.ctrl.restore(from: loaded, preferences: RunningPreferences(), now: r.now))
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 1_100, accuracy: 1e-9, "不得跳回 raw 1000")
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .fallback)
        XCTAssertEqual(r.ctrl.distanceSourceKind, .mixedFallback)
        r.ctrl.resume(now: r.now)
        r.run(11)
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 1_100 + 10 * 3, accuracy: 1.0, "以 lastMain 錨定 GPS 增量續算")
        XCTAssertFalse(r.announcements.contains(.routeCorrectionRelocked))
    }

    func test_checkpoint_searchingStateNeverLocked_routeUnusable_showsUnavailableNotSearching() throws {
        let t0 = Date(timeIntervalSince1970: 400_000)
        let store = SessionCheckpointStore(defaults: makeRCDefaults())
        // 開始時有路線、尚未鎖定即中斷；復原時路線快照損毀（無引擎）→ 永遠無法鎖定
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: t0,
                                         state: .paused, fuelingPlanSnapshotJSON: makeRoutePlan(withRoute: false).snapshotJSON())
        cp.rawDistanceMeters = 500
        cp.movingDurationSec = 200
        cp.routeCorrectionEnabled = true
        cp.routeCorrectionState = RouteArbiterPersistedState(state: .searching, anchorMainMeters: 0, anchorSourceMeters: 0,
                                                             lastMainMeters: 500, everLocked: false, everUnlocked: false)
        cp.mainBaseDistanceMeters = 500
        try store.save(cp, now: t0.addingTimeInterval(200))
        let loaded = try XCTUnwrap(store.load())

        let r = RCRun("unavailRestore", store: store)
        r.sec = Int(t0.timeIntervalSince(RCRun.t0)) + 210
        XCTAssertTrue(r.ctrl.restore(from: loaded, preferences: RunningPreferences(), now: r.now))
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .unavailableNoRoute, "無引擎且從未鎖定：不得整場顯示「搜尋路線中」")
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 500, accuracy: 1e-9)
        r.ctrl.resume(now: r.now)
        r.run(11)
        // 恢復後第一筆只重設參考點 / 重新錨定，其後 10 筆 GPS 各 3 m
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 500 + 10 * 3, accuracy: 1.0)
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .unavailableNoRoute)
        XCTAssertEqual(r.ctrl.distanceSourceKind, .gps, "從未鎖定 → GPS")
    }

    func test_checkpoint_decodableStateWithImplausibleLastMain_continuesFromMainBase() throws {
        let t0 = Date(timeIntervalSince1970: 500_000)
        let store = SessionCheckpointStore(defaults: makeRCDefaults())
        var cp = ActiveSessionCheckpoint(activityUUID: UUID(), sportMode: .running, startedAt: t0,
                                         state: .paused, fuelingPlanSnapshotJSON: makeRoutePlan().snapshotJSON())
        cp.rawDistanceMeters = 1_000
        cp.movingDurationSec = 300
        cp.routeCorrectionEnabled = true
        // 狀態可解碼，但 lastMain 超過合理上限（還原時會被消毒歸 0）；mainBase 合理
        cp.routeCorrectionState = RouteArbiterPersistedState(state: .locked, anchorMainMeters: 1_050, anchorSourceMeters: 1_100,
                                                             lastMainMeters: 5e9, everLocked: true, everUnlocked: false)
        cp.mainBaseDistanceMeters = 1_100
        try store.save(cp, now: t0.addingTimeInterval(300))
        let loaded = try XCTUnwrap(store.load())
        XCTAssertNotNil(loaded.routeCorrectionState)
        XCTAssertNil(loaded.restorableRouteCorrectionState, "lastMain 不合理且有合理 mainBase → 視同損毀")
        XCTAssertEqual(loaded.effectiveDistanceMeters, 1_100, accuracy: 1e-9)
        XCTAssertNil(RunningSessionSummary.fromCheckpoint(loaded, now: t0.addingTimeInterval(400)).distanceSourceKind,
                     "補結案：狀態不明不標註")

        let r = RCRun("implausibleLastMain", store: store)
        r.sec = Int(t0.timeIntervalSince(RCRun.t0)) + 310
        XCTAssertTrue(r.ctrl.restore(from: loaded, preferences: RunningPreferences(), now: r.now))
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, 1_100, accuracy: 1e-9, "不得歸 0，與復原提示一致")
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .searching, "有引擎 → 從搜尋重新開始，可再鎖定")
        XCTAssertEqual(r.ctrl.distanceSourceKind, .mixedFallback, "繼續記錄：保守標註")
        r.ctrl.resume(now: r.now)
        var prev = r.ctrl.effectiveDistanceMeters
        for _ in 0..<11 {
            r.step()
            XCTAssertGreaterThanOrEqual(r.ctrl.effectiveDistanceMeters, prev - 1e-9)
            prev = r.ctrl.effectiveDistanceMeters
        }
        XCTAssertGreaterThan(prev, 1_100 + 25)

        // 對照：lastMain 不合理但沒有合理 mainBase → 仍採用狀態（無更好的替代）
        var noMain = cp
        noMain.mainBaseDistanceMeters = nil
        XCTAssertNotNil(noMain.restorableRouteCorrectionState)
        // 對照：lastMain 合理 → 採用狀態
        var ok = cp
        ok.routeCorrectionState?.lastMainMeters = 1_100
        XCTAssertEqual(ok.restorableRouteCorrectionState?.lastMainMeters, 1_100)
    }

    func test_on_locked_longGpsGap_doesNotBackfillGapDistance_staysLocked_thenContinues() {
        let r = RCRun("gpsGap")
        XCTAssertTrue(r.ctrl.start(plan: makeRoutePlan(), preferences: prefs(routeCorrection: true), now: RCRun.t0))
        r.run(30)
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked)
        // 第 6 秒鎖定：30 秒時主距離 = 3.3 × 30 − 4.8 = 94.2（路線位置北 90 m）
        let before = r.ctrl.effectiveDistanceMeters
        XCTAssertEqual(before, 94.2, accuracy: 0.5)
        XCTAssertFalse(r.ctrl.gpsGapNoticePending)

        // 中斷 33 秒（人照常前進 99 m）→ 第 64 秒復訊（北 192 m），與前一筆定位相差 34 秒 > 15 秒 → gpsGap。
        // 引擎於視窗內（90 + 250）匹配到 192 m 維持鎖定；若補距，主距離會跳增 (192 − 90) × 1.1 = 112.2 m
        r.gap(33)
        r.step()
        XCTAssertTrue(r.ctrl.gpsGapNoticePending, "長中斷提示建議里程牌校正")
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, before, accuracy: 1e-9, "長中斷不補距：復訊點只重新錨定")
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked, "引擎照常跟上路線，維持鎖定")
        XCTAssertEqual(r.ctrl.routeShadowMode, .locked)

        // 復訊後投影增量正常接續（每秒 3 × 1.1 = 3.3 m）
        r.run(10)
        XCTAssertEqual(r.ctrl.effectiveDistanceMeters, before + 10 * 3.3, accuracy: 0.5)
        XCTAssertEqual(r.ctrl.routeCorrectionStatus, .locked)
        XCTAssertFalse(r.announcements.contains(.routeCorrectionUnlocked))
        XCTAssertEqual(r.ctrl.distanceSourceKind, .routeCorrection)
        // 即時配速不被中斷距離污染：30 秒視窗只含復訊後 33 m（約 909 s/km）或因視窗不足為 nil；
        // 若中斷距離被補入，視窗速度會快到約 206 s/km，故門檻取 300 才有區分力
        if let pace = r.ctrl.currentPaceSecPerKm { XCTAssertGreaterThan(pace, 300) }
    }
}

// MARK: - 3. Preferences / Announcement

final class RouteCorrectionPreferencesTests: XCTestCase {

    func test_preferences_routeCorrectionEnabled_defaultsAndCorruption() throws {
        XCTAssertFalse(RunningPreferences().routeCorrectionEnabled)

        let legacy = try JSONDecoder().decode(RunningPreferences.self, from: Data(#"{"highHRThresholdBpm":170}"#.utf8))
        XCTAssertFalse(legacy.routeCorrectionEnabled, "舊 JSON 無欄位 → 關閉")
        XCTAssertEqual(legacy.highHRThresholdBpm, 170)

        let corrupt = try JSONDecoder().decode(RunningPreferences.self,
                                               from: Data(#"{"routeCorrectionEnabled":"yes","sweetSpotAlertEnabled":false}"#.utf8))
        XCTAssertFalse(corrupt.routeCorrectionEnabled, "型別損毀 → 關閉，且不拖垮其他欄位")
        XCTAssertFalse(corrupt.sweetSpotAlertEnabled)

        var p = RunningPreferences()
        p.routeCorrectionEnabled = true
        let roundTrip = try JSONDecoder().decode(RunningPreferences.self, from: try JSONEncoder().encode(p))
        XCTAssertTrue(roundTrip.routeCorrectionEnabled)
        XCTAssertEqual(roundTrip, p)
    }

    func test_announcements_textAndMediumPriority() {
        XCTAssertEqual(RunningAnnouncementText.text(for: .routeCorrectionUnlocked), "已偏離路線，距離改用 GPS 計算")
        XCTAssertEqual(RunningAnnouncementText.text(for: .routeCorrectionRelocked), "已重新鎖定路線，距離改用路線校正")
        XCTAssertEqual(RunningAnnouncement.routeCorrectionUnlocked.priority, .medium)
        XCTAssertEqual(RunningAnnouncement.routeCorrectionRelocked.priority, .medium)
    }

    func test_planHasUsableGPXRoute() {
        XCTAssertTrue(makeRoutePlan().hasUsableGPXRoute)
        XCTAssertFalse(makeRoutePlan(withRoute: false).hasUsableGPXRoute)
    }

    /// 輕量驗證須與「建引擎成功與否」完全等價
    func test_planHasUsableGPXRoute_lightweightCheckMatchesEngineInit() {
        func route(_ lats: [Double], _ lons: [Double], total: Double = 100) -> GPXRoute {
            GPXRoute(name: "邊界", latitudes: lats, longitudes: lons, totalDistanceMeters: total,
                     sourcePointCount: lats.count, importedAt: Date(timeIntervalSince1970: 1_000))
        }
        func plan(_ r: GPXRoute) -> FuelingPlan {
            FuelingPlan(name: "邊界計畫", officialDistanceMeters: 3_300, preAlertMeters: 200, stations: [], gpxRoute: r)
        }
        let cases: [(name: String, route: GPXRoute, expected: Bool)] = [
            ("正常直線", RCGeo.straightNorthRoute(lengthMeters: 1_000), true),
            // isUsable 通過（宣告總長 > 0），但所有點同座標 → 實際總長 0，引擎建立失敗
            ("全同座標", route([25, 25, 25], [121.5, 121.5, 121.5]), false),
            // 前段重複點、最後一段才有位移 → 仍可用
            ("前段重複", route([25, 25, 25.001], [121.5, 121.5, 121.5]), true),
            ("含 NaN", route([25, .nan, 25.001], [121.5, 121.5, 121.5]), false),
            ("含無限大", route([25, 25.001], [121.5, .infinity]), false),
            ("緯度超界", route([95, 96], [121.5, 121.5]), RouteProjectionEngine(route: route([95, 96], [121.5, 121.5]), scaleFactor: 1) != nil),
            // 經度有限但差值溢位（1e308 - (-1e308) = inf → haversine NaN）：輕量檢查須走建引擎 fallback
            ("經度差溢位", route([25, 25.001, 25.001, 25.001], [121.5, 121.5, 1e308, -1e308]), false),
        ]
        for c in cases {
            let p = plan(c.route)
            XCTAssertEqual(p.hasUsableGPXRoute, c.expected, c.name)
            XCTAssertEqual(p.hasUsableGPXRoute, RouteProjectionEngine(route: c.route, scaleFactor: 1.1) != nil,
                           "\(c.name)：須與引擎建立結果一致")
        }
    }
}
