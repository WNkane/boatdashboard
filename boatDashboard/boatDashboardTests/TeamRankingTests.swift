import XCTest
@testable import boatDashboard

final class TeamRankingTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let base = TeamCoordinate(lat: 25.0, lng: 121.5)
    private var metersPerDegLat: Double { TeamDistance.earthRadiusMeters * .pi / 180 }

    /// 以 base 為原點往北 / 往東偏移（公尺）
    private func offset(north: Double, east: Double = 0) -> TeamCoordinate {
        TeamCoordinate(lat: base.lat + north / metersPerDegLat,
                       lng: base.lng + east / (metersPerDegLat * cos(base.lat * .pi / 180)))
    }

    /// 參與者；age = updated_at 距 t0 秒數
    private func mate(_ id: String, _ name: String, _ c: TeamCoordinate,
                      age: TimeInterval = 0, me: Bool = false) -> TeamRankingParticipant {
        TeamRankingParticipant(deviceId: id, nickname: name, coordinate: c,
                               updatedAt: t0.addingTimeInterval(-age), hrBpm: nil, powerW: nil, isMe: me)
    }

    /// 正北直線路線，0…2000 m，每 100 m 一點
    private var northRoute: TeamRankingRoute {
        TeamRankingRoute(points: (0...20).map { offset(north: Double($0) * 100) })!
    }

    private func gap(_ s: TeamRankingSnapshot, _ id: String) -> Double? {
        s.rows.first { $0.id == id }?.signedGapMeters
    }

    // MARK: - Route basis

    func test_route_ordersByProjectedDistance_andGapSigns() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", offset(north: 500), me: true),
            mate("a", "阿明", offset(north: 800, east: 5)),
            mate("b", "小華", offset(north: 300, east: -10)),
        ], route: northRoute, headingDegrees: nil, now: t0))
        XCTAssertEqual(s.basis, .route)
        XCTAssertEqual(s.rows.map(\.id), ["a", "me", "b"])
        XCTAssertEqual(s.rows.map(\.rank), [1, 2, 3])
        XCTAssertEqual(s.myRank, 2)
        XCTAssertEqual(try XCTUnwrap(gap(s, "a")), 300, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(gap(s, "b")), -200, accuracy: 1)
        XCTAssertEqual(gap(s, "me"), 0)
        XCTAssertEqual(s.nearestAhead?.id, "a")
        XCTAssertEqual(s.nearestBehind?.id, "b")
    }

    func test_route_projection_crossTrackAndAlong() {
        let proj = northRoute.project(offset(north: 450, east: 30))
        XCTAssertEqual(proj.alongMeters, 450, accuracy: 1)
        XCTAssertEqual(proj.crossTrackMeters, 30, accuracy: 1)
        XCTAssertFalse(proj.isOffRoute)
        XCTAssertTrue(northRoute.project(offset(north: 450, east: 81)).isOffRoute)
        XCTAssertEqual(TeamRankingRoute.maxCrossTrackMeters, 80)
    }

    func test_route_offRouteRankedAfterOnRoute() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", offset(north: 500), me: true),
            mate("c", "偏離", offset(north: 1500, east: 200)),   // 投影里程最大但偏離
            mate("d", "偏離2", offset(north: 1200, east: -150)),
            mate("b", "後面", offset(north: 100)),
        ], route: northRoute, headingDegrees: nil, now: t0))
        XCTAssertEqual(s.rows.map(\.id), ["me", "b", "c", "d"])
        XCTAssertEqual(s.rows.map(\.offRoute), [false, false, true, true])
        // 偏離者仍給投影里程
        XCTAssertEqual(try XCTUnwrap(gap(s, "c")), 1000, accuracy: 1)
        // 偏離者不算前方最近
        XCTAssertNil(s.nearestAhead)
        XCTAssertEqual(s.nearestBehind?.id, "b")
        XCTAssertEqual(s.myRank, 1)
    }

    func test_route_unusable_returnsNilAndFallsBack() throws {
        XCTAssertNil(TeamRankingRoute(points: [base]))
        XCTAssertNil(TeamRankingRoute(points: [base, base]))   // 總長 0
        XCTAssertNil(TeamRankingRoute(points: [base, TeamCoordinate(lat: .nan, lng: 0)]))
        let unusable = GPXRoute(name: nil, latitudes: [25.0], longitudes: [121.5],
                                totalDistanceMeters: 0, sourcePointCount: 1, importedAt: t0)
        XCTAssertNil(TeamRankingRoute(gpxRoute: unusable))
        let usable = GPXRoute(name: nil, latitudes: [25.0, 25.001], longitudes: [121.5, 121.5],
                              totalDistanceMeters: 111, sourcePointCount: 2, importedAt: t0)
        XCTAssertNotNil(TeamRankingRoute(gpxRoute: usable))

        let people = [mate("me", "我", base, me: true), mate("a", "A", offset(north: 50))]
        let withHeading = try XCTUnwrap(TeamRankingEngine.snapshot(participants: people, route: nil,
                                                                   headingDegrees: 0, now: t0))
        XCTAssertEqual(withHeading.basis, .heading)
        let noHeading = try XCTUnwrap(TeamRankingEngine.snapshot(participants: people, route: nil,
                                                                 headingDegrees: nil, now: t0))
        XCTAssertEqual(noHeading.basis, .distanceOnly)
        let nanHeading = try XCTUnwrap(TeamRankingEngine.snapshot(participants: people, route: nil,
                                                                  headingDegrees: .nan, now: t0))
        XCTAssertEqual(nanHeading.basis, .distanceOnly)
    }

    // MARK: - Heading basis

    func test_heading_aheadBehindAndGapSigns() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true),
            mate("a", "A", offset(north: 100)),
            mate("b", "B", offset(north: -50)),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(s.basis, .heading)
        XCTAssertEqual(s.rows.map(\.id), ["a", "me", "b"])
        XCTAssertEqual(try XCTUnwrap(gap(s, "a")), 100, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(gap(s, "b")), -50, accuracy: 0.5)
    }

    func test_heading_east_projectsOntoTravelAxis() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true),
            mate("a", "A", offset(north: 0, east: 100)),
            mate("side", "S", offset(north: 100, east: 0)),   // 正側方：行進軸上幾乎 0
        ], route: nil, headingDegrees: 90, now: t0))
        XCTAssertEqual(try XCTUnwrap(gap(s, "a")), 100, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(gap(s, "side")), 0, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(s.rows.first { $0.id == "side" }).straightDistanceMeters, 100, accuracy: 0.5)
    }

    func test_heading_tieBreak_nicknameThenDeviceId_stable() throws {
        // Bob 比 Amy 前 0.2 m（< 0.5 m 視同並列）→ 依暱稱：Amy 先
        let people = [
            mate("me", "我", base, me: true),
            mate("id-bob", "Bob", offset(north: 100.2)),
            mate("id-amy", "Amy", offset(north: 100.0)),
            mate("id-z", "Same", offset(north: 50)),
            mate("id-y", "Same", offset(north: 50.1)),
        ]
        let s1 = try XCTUnwrap(TeamRankingEngine.snapshot(participants: people, route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(s1.rows.map(\.id), ["id-amy", "id-bob", "id-y", "id-z", "me"])
        XCTAssertEqual(s1.rows.map(\.rank), [1, 2, 3, 4, 5])   // 序位不跳號
        // 輸入順序不同，結果相同
        let s2 = try XCTUnwrap(TeamRankingEngine.snapshot(participants: people.reversed(), route: nil,
                                                          headingDegrees: 0, now: t0))
        XCTAssertEqual(s2.rows.map(\.id), s1.rows.map(\.id))
    }

    func test_distanceOnly_meFirst_sortedByDistance_noAheadBehind() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("far", "Far", offset(north: -300)),
            mate("me", "我", base, me: true),
            mate("near", "Near", offset(north: 0, east: 40)),
            mate("mid", "Mid", offset(north: 120)),
        ], route: nil, headingDegrees: nil, now: t0))
        XCTAssertEqual(s.basis, .distanceOnly)
        XCTAssertEqual(s.rows.map(\.id), ["me", "near", "mid", "far"])
        XCTAssertEqual(s.myRank, 1)
        XCTAssertTrue(s.rows.allSatisfy { $0.signedGapMeters == nil })
        XCTAssertEqual(try XCTUnwrap(s.rows.first { $0.id == "mid" }).straightDistanceMeters, 120, accuracy: 0.5)
        XCTAssertNil(s.nearestAhead)
        XCTAssertNil(s.nearestBehind)
    }

    func test_snapshot_nilWhenMeMissingOrInvalid() {
        XCTAssertNil(TeamRankingEngine.snapshot(participants: [mate("a", "A", base)],
                                                route: nil, headingDegrees: 0, now: t0))
        XCTAssertNil(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", TeamCoordinate(lat: 0, lng: 0), me: true), mate("a", "A", base),
        ], route: nil, headingDegrees: 0, now: t0))
    }

    // MARK: - Nearest ahead / behind

    func test_nearest_picksClosestOnEachSide() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true),
            mate("a1", "A1", offset(north: 300)),
            mate("a2", "A2", offset(north: 120)),
            mate("b1", "B1", offset(north: -80)),
            mate("b2", "B2", offset(north: -500)),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(s.nearestAhead?.id, "a2")
        XCTAssertEqual(s.nearestBehind?.id, "b1")
        XCTAssertEqual(s.myRank, 3)
    }

    func test_nearest_skipsStaleMates() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true),
            mate("staleAhead", "S", offset(north: 50), age: 31),
            mate("freshAhead", "F", offset(north: 200)),
            mate("staleBehind", "SB", offset(north: -30), age: 45),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(s.nearestAhead?.id, "freshAhead")
        XCTAssertNil(s.nearestBehind)   // 後方只有過時者
        XCTAssertTrue(try XCTUnwrap(s.rows.first { $0.id == "staleAhead" }).isStale)
        // 過時者仍在排名內
        XCTAssertEqual(s.rows.count, 4)
    }

    func test_nearest_firstPlaceNoAhead_lastPlaceNoBehind() throws {
        let first = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", offset(north: 100), me: true), mate("b", "B", base),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(first.myRank, 1)
        XCTAssertNil(first.nearestAhead)
        XCTAssertEqual(first.nearestBehind?.id, "b")

        let last = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true), mate("a", "A", offset(north: 100)),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertEqual(last.myRank, 2)
        XCTAssertEqual(last.nearestAhead?.id, "a")
        XCTAssertNil(last.nearestBehind)
    }

    func test_nearest_soloBothNil() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [mate("me", "我", base, me: true)],
                                                         route: nil, headingDegrees: 0, now: t0))
        XCTAssertTrue(s.isSolo)
        XCTAssertEqual(s.myRank, 1)
        XCTAssertNil(s.nearestAhead)
        XCTAssertNil(s.nearestBehind)
    }

    // MARK: - Freshness

    func test_staleBoundary_exactly30NotStale_over30Stale() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, age: 999, me: true),   // 自己列恆不過時
            mate("edge", "E", offset(north: 10), age: 30),
            mate("over", "O", offset(north: 20), age: 30.5),
        ], route: nil, headingDegrees: 0, now: t0))
        XCTAssertFalse(try XCTUnwrap(s.rows.first { $0.id == "me" }).isStale)
        XCTAssertFalse(try XCTUnwrap(s.rows.first { $0.id == "edge" }).isStale)
        XCTAssertTrue(try XCTUnwrap(s.rows.first { $0.id == "over" }).isStale)
    }

    func test_speedsArePassedIntoRows() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true), mate("a", "A", offset(north: 10)),
        ], route: nil, headingDegrees: 0, now: t0, speeds: ["a": 3.2]))
        XCTAssertEqual(s.rows.first { $0.id == "a" }?.speedMps, 3.2)
        XCTAssertNil(s.rows.first { $0.id == "me" }?.speedMps)
    }

    // MARK: - Speed estimator

    private let runCap = SportMode.running.maxReasonableSpeedMps

    func test_speed_15sWindowSmoothing() throws {
        var e = TeamSpeedEstimator()
        // 0→5 s：1 m/s；5→25 s：3 m/s；窗（最新 25 s 往前 15 s）只看 10…25 s
        let track: [(TimeInterval, Double)] = [(0, 0), (5, 5), (10, 20), (15, 35), (20, 50), (25, 65)]
        for (t, n) in track {
            XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: n), at: t0.addingTimeInterval(t),
                                    maxSpeedMps: runCap), .accepted)
        }
        XCTAssertEqual(try XCTUnwrap(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(26))), 3, accuracy: 0.01)
    }

    func test_speed_insufficientSamplesOrShortSpan_nil() {
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        XCTAssertNil(e.speedMps(deviceId: "a", now: t0))
        e.ingest(deviceId: "a", coordinate: offset(north: 9), at: t0.addingTimeInterval(3), maxSpeedMps: runCap)
        XCTAssertNil(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(3)))   // 跨度 3 s < 4 s
        e.ingest(deviceId: "a", coordinate: offset(north: 12), at: t0.addingTimeInterval(4), maxSpeedMps: runCap)
        XCTAssertEqual(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(4)) ?? -1, 3, accuracy: 0.01)
        XCTAssertNil(e.speedMps(deviceId: "unknown", now: t0))
    }

    func test_speed_jumpDiscarded_baselineKept() throws {
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        e.ingest(deviceId: "a", coordinate: offset(north: 15), at: t0.addingTimeInterval(5), maxSpeedMps: runCap)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 1000), at: t0.addingTimeInterval(10),
                                maxSpeedMps: runCap), .rejectedJump)
        XCTAssertEqual(e.history(for: "a").count, 2)
        // 下一個正常點仍與舊基準比較 → 接受，候選清除
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 30), at: t0.addingTimeInterval(15),
                                maxSpeedMps: runCap), .accepted)
        XCTAssertNil(e.pendingJumps["a"])
        XCTAssertEqual(try XCTUnwrap(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(15))), 2, accuracy: 0.01)
    }

    func test_speed_twoConsistentNewPositions_acceptedAsNewBaseline() throws {
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        e.ingest(deviceId: "a", coordinate: offset(north: 15), at: t0.addingTimeInterval(5), maxSpeedMps: runCap)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 1000), at: t0.addingTimeInterval(10),
                                maxSpeedMps: runCap), .rejectedJump)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 1015), at: t0.addingTimeInterval(15),
                                maxSpeedMps: runCap), .acceptedNewBaseline)
        XCTAssertEqual(e.history(for: "a").count, 2)
        XCTAssertEqual(try XCTUnwrap(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(15))), 3, accuracy: 0.01)
        // 之後的點以新基準比較
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 1030), at: t0.addingTimeInterval(20),
                                maxSpeedMps: runCap), .accepted)
    }

    func test_speed_inconsistentCandidateReplaced() {
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 1000), at: t0.addingTimeInterval(5),
                                maxSpeedMps: runCap), .rejectedJump)
        // 與候選也不一致 → 換成新候選，仍不接受
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 3000), at: t0.addingTimeInterval(10),
                                maxSpeedMps: runCap), .rejectedJump)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 3010), at: t0.addingTimeInterval(15),
                                maxSpeedMps: runCap), .acceptedNewBaseline)
        XCTAssertEqual(e.history(for: "a").map(\.at), [t0.addingTimeInterval(10), t0.addingTimeInterval(15)])
    }

    func test_speed_cyclingCapAllowsFasterMovement() {
        var e = TeamSpeedEstimator()
        let cap = SportMode.roadCycling.maxReasonableSpeedMps
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: cap)
        // 10 m/s：跑步上限會丟棄，公路車接受
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 50), at: t0.addingTimeInterval(5),
                                maxSpeedMps: cap), .accepted)
        var r = TeamSpeedEstimator()
        r.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        XCTAssertEqual(r.ingest(deviceId: "a", coordinate: offset(north: 50), at: t0.addingTimeInterval(5),
                                maxSpeedMps: runCap), .rejectedJump)
    }

    func test_speed_latestSampleTooOld_nil() {
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        e.ingest(deviceId: "a", coordinate: offset(north: 15), at: t0.addingTimeInterval(5), maxSpeedMps: runCap)
        XCTAssertNotNil(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(35)))   // 恰 30 s
        XCTAssertNil(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(35.5)))
    }

    func test_speed_rejectsInvalidAndNonIncreasingTime() {
        var e = TeamSpeedEstimator()
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: TeamCoordinate(lat: .nan, lng: 0), at: t0,
                                maxSpeedMps: runCap), .rejectedInvalidCoordinate)
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 5), at: t0, maxSpeedMps: runCap),
                       .rejectedNonIncreasingTime)
        XCTAssertEqual(e.ingest(deviceId: "a", coordinate: offset(north: 5), at: t0.addingTimeInterval(-1),
                                maxSpeedMps: runCap), .rejectedNonIncreasingTime)
        XCTAssertEqual(e.history(for: "a").count, 1)
    }

    func test_speed_retentionLimits() {
        var e = TeamSpeedEstimator()
        for i in 0..<70 {
            e.ingest(deviceId: "a", coordinate: offset(north: Double(i)), at: t0.addingTimeInterval(Double(i)),
                     maxSpeedMps: runCap)
        }
        XCTAssertEqual(e.history(for: "a").count, TeamSpeedEstimator.maxSamplesPerDevice)

        var sparse = TeamSpeedEstimator()
        for i in 0...9 {
            sparse.ingest(deviceId: "b", coordinate: offset(north: Double(i) * 10), at: t0.addingTimeInterval(Double(i) * 10),
                          maxSpeedMps: runCap)
        }
        // 最新 90 s，只留 ≥ 30 s 的樣本：30,40,…,90
        XCTAssertEqual(sparse.history(for: "b").count, 7)

        e.forget("a")
        XCTAssertTrue(e.history(for: "a").isEmpty)
        sparse.reset()
        XCTAssertTrue(sparse.samples.isEmpty)
    }

    // MARK: - Heading resolve

    func test_heading_resolve_displacementThenReportedThenNil() throws {
        let samples = [
            TeamSpeedEstimator.Sample(coordinate: offset(north: 0), at: t0),
            TeamSpeedEstimator.Sample(coordinate: offset(north: 0, east: 20), at: t0.addingTimeInterval(5)),
            TeamSpeedEstimator.Sample(coordinate: offset(north: 0, east: 25), at: t0.addingTimeInterval(7)),
        ]
        // 最新點往回找：east 20 只差 5 m（< 15 m）跳過，取 east 0 → 正東 90°
        let h = try XCTUnwrap(TeamRankingHeading.resolve(recentSamples: samples, reportedHeading: 0, reportedSpeedKmh: 20))
        XCTAssertEqual(h, 90, accuracy: 0.5)
        // 位移不足 → 用上傳 heading（速度 ≥ 3 km/h）
        let short = Array(samples.suffix(2))
        XCTAssertEqual(TeamRankingHeading.resolve(recentSamples: short, reportedHeading: 180, reportedSpeedKmh: 3), 180)
        XCTAssertNil(TeamRankingHeading.resolve(recentSamples: short, reportedHeading: 180, reportedSpeedKmh: 2.9))
        XCTAssertNil(TeamRankingHeading.resolve(recentSamples: [], reportedHeading: nil, reportedSpeedKmh: 10))
        XCTAssertNil(TeamRankingHeading.resolve(recentSamples: [], reportedHeading: 400, reportedSpeedKmh: 10))
    }

    // MARK: - Format

    func test_format_paceAndSpeed() {
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: 3.0), "5'33\" /km")
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: 1000.0 / 300), "5'00\" /km")
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: 0.5), "33'20\" /km")
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: 0.49), "--")
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: nil), "--")
        XCTAssertEqual(TeamRankingFormat.paceText(speedMps: .infinity), "--")
        XCTAssertEqual(TeamRankingFormat.speedText(speedMps: 10), "36.0 km/h")
        XCTAssertEqual(TeamRankingFormat.speedText(speedMps: 7.9), "28.4 km/h")
        XCTAssertEqual(TeamRankingFormat.speedText(speedMps: nil), "--")
        XCTAssertEqual(TeamRankingFormat.speedText(speedMps: -1), "--")
    }

    func test_format_gapText() {
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: 120), "前方 120 m")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: -80), "後方 80 m")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: 4.9), "就在旁邊")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: -4.9), "就在旁邊")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: 5), "前方 5 m")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: 1234), "前方 1.2 km")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: -1000), "後方 1.0 km")
        XCTAssertEqual(TeamRankingFormat.gapText(signedMeters: nil), "--")
    }

    // MARK: - Speech text

    /// 直接組 snapshot（播報測試只關心名次、成員與前後最近）
    private func snap(rank: Int, ids: [String] = ["me", "a", "b"], basis: TeamRankingBasis = .heading,
                      ahead: (String, Double)? = nil, behind: (String, Double)? = nil) -> TeamRankingSnapshot {
        func row(_ id: String, _ name: String, _ g: Double?) -> TeamRankingRow {
            TeamRankingRow(rank: 1, participant: mate(id, name, base, me: id == "me"), signedGapMeters: g,
                           straightDistanceMeters: abs(g ?? 0), isStale: false, speedMps: nil, offRoute: false)
        }
        return TeamRankingSnapshot(basis: basis, rows: ids.map { row($0, $0, 0) }, myRank: rank,
                                   nearestAhead: ahead.map { row("ahead", $0.0, $0.1) },
                                   nearestBehind: behind.map { row("behind", $0.0, $0.1) })
    }

    func test_speech_periodicText_variants() {
        XCTAssertEqual(TeamRankingSpeech.periodicText(snapshot: snap(rank: 3, ahead: ("阿明", 120.4), behind: ("小華", -79.6))),
                       "目前第 3 名，前方 120 公尺阿明，後方 80 公尺小華")
        XCTAssertEqual(TeamRankingSpeech.periodicText(snapshot: snap(rank: 1, behind: ("小華", -80))),
                       "目前第 1 名，後方 80 公尺小華")
        XCTAssertEqual(TeamRankingSpeech.periodicText(snapshot: snap(rank: 3, ahead: ("阿明", 120))),
                       "目前第 3 名，前方 120 公尺阿明")
        XCTAssertEqual(TeamRankingSpeech.periodicText(snapshot: snap(rank: 2, ahead: ("阿明", 1234))),
                       "目前第 2 名，前方 1.2 公里阿明")
        XCTAssertEqual(TeamRankingSpeech.periodicText(snapshot: snap(rank: 2, ahead: ("  ", 999.6))),
                       "目前第 2 名，前方 1.0 公里隊友")
        // 單人 / distanceOnly / 無 snapshot 不播
        XCTAssertNil(TeamRankingSpeech.periodicText(snapshot: snap(rank: 1, ids: ["me"])))
        XCTAssertNil(TeamRankingSpeech.periodicText(snapshot: snap(rank: 1, basis: .distanceOnly)))
        XCTAssertNil(TeamRankingSpeech.periodicText(snapshot: nil))
    }

    // MARK: - Event announcer

    func test_event_firstObservationSilent() {
        var a = TeamRankingEventAnnouncer()
        XCTAssertNil(a.observe(snap(rank: 2), now: t0, enabled: true))
        XCTAssertEqual(a.baselineRank, 2)
    }

    func test_event_overtakenAnnouncedWithAhead() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2), now: t0, enabled: true)
        XCTAssertEqual(a.observe(snap(rank: 3, ahead: ("阿明", 30)), now: t0.addingTimeInterval(2), enabled: true),
                       "被超越了，目前第 3 名，前方 30 公尺阿明")
    }

    func test_event_rankUpAnnouncedWithBehind() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 3), now: t0, enabled: true)
        XCTAssertEqual(a.observe(snap(rank: 2, behind: ("小華", -20)), now: t0.addingTimeInterval(2), enabled: true),
                       "名次上升，目前第 2 名，後方 20 公尺小華")
        // 無最近者時只播名次
        var b = TeamRankingEventAnnouncer()
        _ = b.observe(snap(rank: 2), now: t0, enabled: true)
        XCTAssertEqual(b.observe(snap(rank: 1), now: t0.addingTimeInterval(2), enabled: true), "名次上升，目前第 1 名")
    }

    func test_event_cooldownSuppressesAndNoCatchUp() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2), now: t0, enabled: true)
        XCTAssertNotNil(a.observe(snap(rank: 3), now: t0.addingTimeInterval(2), enabled: true))
        // 冷卻內：不播，但基準更新為 2
        XCTAssertNil(a.observe(snap(rank: 2), now: t0.addingTimeInterval(30), enabled: true))
        XCTAssertEqual(a.baselineRank, 2)
        // 冷卻結束、名次未再變 → 不補播
        XCTAssertNil(a.observe(snap(rank: 2), now: t0.addingTimeInterval(70), enabled: true))
        // 冷卻結束後的新變化 → 播
        XCTAssertEqual(a.observe(snap(rank: 1), now: t0.addingTimeInterval(72), enabled: true), "名次上升，目前第 1 名")
    }

    func test_event_participantSetChangeResetsWithoutSpeaking() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2), now: t0, enabled: true)
        // 有人加入同時名次變差：不播
        XCTAssertNil(a.observe(snap(rank: 3, ids: ["me", "a", "b", "c"]), now: t0.addingTimeInterval(2), enabled: true))
        // 有人離開：不播
        XCTAssertNil(a.observe(snap(rank: 1, ids: ["me", "a"]), now: t0.addingTimeInterval(4), enabled: true))
        // 集合穩定後的變化才播
        XCTAssertNotNil(a.observe(snap(rank: 2, ids: ["me", "a"]), now: t0.addingTimeInterval(6), enabled: true))
    }

    func test_event_disabledSilentButUpdatesBaseline() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2), now: t0, enabled: false)
        XCTAssertNil(a.observe(snap(rank: 3), now: t0.addingTimeInterval(2), enabled: false))
        XCTAssertEqual(a.baselineRank, 3)
        // 重新開啟、名次未變 → 不會拿舊名次 2 誤播
        XCTAssertNil(a.observe(snap(rank: 3), now: t0.addingTimeInterval(4), enabled: true))
        XCTAssertNotNil(a.observe(snap(rank: 2), now: t0.addingTimeInterval(6), enabled: true))
    }

    func test_event_distanceOnlyNeverTriggers() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2, basis: .distanceOnly), now: t0, enabled: true)
        XCTAssertNil(a.observe(snap(rank: 3, basis: .distanceOnly), now: t0.addingTimeInterval(2), enabled: true))
        XCTAssertEqual(a.baselineRank, 3)
    }

    func test_event_basisChangeOrNilSnapshotResetsBaseline() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2, basis: .heading), now: t0, enabled: true)
        XCTAssertNil(a.observe(snap(rank: 3, basis: .route), now: t0.addingTimeInterval(2), enabled: true))
        XCTAssertNil(a.observe(nil, now: t0.addingTimeInterval(4), enabled: true))
        XCTAssertNil(a.baselineRank)
        XCTAssertNil(a.observe(snap(rank: 1, basis: .route), now: t0.addingTimeInterval(6), enabled: true))
    }

    // MARK: - Interval / scheduler

    func test_interval_rawValuesAndLabels() {
        XCTAssertEqual(TeamRankingAnnounceInterval.allCases.map(\.rawValue), [0, 1, 3, 5, 10])
        XCTAssertEqual(TeamRankingAnnounceInterval.allCases.map(\.label),
                       ["關閉", "每 1 分鐘", "每 3 分鐘", "每 5 分鐘", "每 10 分鐘"])
        XCTAssertNil(TeamRankingAnnounceInterval.off.seconds)
        XCTAssertEqual(TeamRankingAnnounceInterval.three.seconds, 180)
        XCTAssertEqual(TeamRankingAnnounceInterval.fromStored(5), .five)
        XCTAssertEqual(TeamRankingAnnounceInterval.fromStored(7), .off)
    }

    func test_scheduler_firstDueAfterInterval_notImmediate() {
        var s = TeamRankingPeriodicScheduler()
        s.configure(interval: .one, now: t0)
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(60))
        XCTAssertFalse(s.poll(now: t0))
        XCTAssertFalse(s.poll(now: t0.addingTimeInterval(59.9)))
        XCTAssertTrue(s.poll(now: t0.addingTimeInterval(60)))
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(120))
        XCTAssertFalse(s.poll(now: t0.addingTimeInterval(61)))
    }

    func test_scheduler_skipsMissedSlots() {
        var s = TeamRankingPeriodicScheduler()
        s.configure(interval: .one, now: t0)
        XCTAssertTrue(s.poll(now: t0.addingTimeInterval(185)))   // 錯過 60 / 120 / 180
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(240))
        XCTAssertFalse(s.poll(now: t0.addingTimeInterval(186)))   // 不連發補播
        // 恰落在倍數上：下次到期須 > now
        XCTAssertTrue(s.poll(now: t0.addingTimeInterval(360)))
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(420))
    }

    func test_scheduler_offNeverDue_changeRestarts() {
        var s = TeamRankingPeriodicScheduler()
        s.configure(interval: .off, now: t0)
        XCTAssertNil(s.nextDueAt)
        XCTAssertFalse(s.poll(now: t0.addingTimeInterval(100_000)))
        s.configure(interval: .five, now: t0)
        s.configure(interval: .one, now: t0.addingTimeInterval(100))
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(160))
        XCTAssertTrue(s.poll(now: t0.addingTimeInterval(160)))
    }

    // MARK: - Two switches independent

    func test_coordinator_eventOnIntervalOff_onlyEvents() {
        var c = TeamRankingAnnouncementCoordinator()
        c.configure(interval: .off, now: t0)
        XCTAssertEqual(c.tick(snapshot: snap(rank: 2), now: t0, eventEnabled: true), [])
        let out = c.tick(snapshot: snap(rank: 3), now: t0.addingTimeInterval(2), eventEnabled: true)
        XCTAssertEqual(out, [TeamRankingAnnouncement(text: "被超越了，目前第 3 名", priority: .medium)])
        XCTAssertEqual(c.tick(snapshot: snap(rank: 3), now: t0.addingTimeInterval(3600), eventEnabled: true), [])
    }

    func test_coordinator_eventOffIntervalOn_onlyPeriodic() {
        var c = TeamRankingAnnouncementCoordinator()
        c.configure(interval: .one, now: t0)
        XCTAssertEqual(c.tick(snapshot: snap(rank: 2), now: t0, eventEnabled: false), [])
        XCTAssertEqual(c.tick(snapshot: snap(rank: 3), now: t0.addingTimeInterval(2), eventEnabled: false), [])
        let out = c.tick(snapshot: snap(rank: 3, ahead: ("阿明", 50)), now: t0.addingTimeInterval(60), eventEnabled: false)
        XCTAssertEqual(out, [TeamRankingAnnouncement(text: "目前第 3 名，前方 50 公尺阿明", priority: .low)])
    }

    func test_coordinator_periodicNilContentStillAdvances() {
        var c = TeamRankingAnnouncementCoordinator()
        c.configure(interval: .one, now: t0)
        // 到期時單人 → 不播，排程照常推進（不延後重試）
        XCTAssertEqual(c.tick(snapshot: snap(rank: 1, ids: ["me"]), now: t0.addingTimeInterval(60), eventEnabled: true), [])
        XCTAssertEqual(c.periodic.nextDueAt, t0.addingTimeInterval(120))
        XCTAssertEqual(c.tick(snapshot: snap(rank: 1), now: t0.addingTimeInterval(62), eventEnabled: true), [])
    }

    func test_coordinator_resetClearsBaselineAndRestartsSchedule() {
        var c = TeamRankingAnnouncementCoordinator()
        c.configure(interval: .three, now: t0)
        _ = c.tick(snapshot: snap(rank: 2), now: t0, eventEnabled: true)
        c.reset(now: t0.addingTimeInterval(100))
        XCTAssertNil(c.events.baselineRank)
        XCTAssertEqual(c.periodic.nextDueAt, t0.addingTimeInterval(280))
        XCTAssertEqual(c.tick(snapshot: snap(rank: 3), now: t0.addingTimeInterval(102), eventEnabled: true), [])
    }

    // MARK: - Priority（與補給 / 間歇同一佇列）

    func test_priority_rankingAnnouncementsDoNotInterruptHigh() {
        var q = AnnouncementQueue()
        XCTAssertEqual(q.enqueue(.init(text: "補給", priority: .high)), .playNext)
        _ = q.popNext()
        XCTAssertEqual(q.enqueue(.init(text: "定時", priority: TeamRankingSpeech.periodicPriority)), .wait)
        XCTAssertEqual(q.enqueue(.init(text: "被超越", priority: TeamRankingSpeech.eventPriority)), .wait)
        // high 播完後，medium 排在 low 前面
        XCTAssertEqual(q.popNext()?.text, "被超越")
        XCTAssertEqual(q.popNext()?.text, "定時")
    }

    func test_priority_highInterruptsRankingLow() {
        var q = AnnouncementQueue()
        XCTAssertEqual(q.enqueue(.init(text: "定時", priority: TeamRankingSpeech.periodicPriority)), .playNext)
        _ = q.popNext()
        XCTAssertEqual(q.enqueue(.init(text: "間歇", priority: .high)), .interruptCurrent)
        XCTAssertEqual(TeamRankingSpeech.eventPriority, .medium)
        XCTAssertEqual(TeamRankingSpeech.periodicPriority, .low)
    }

    // MARK: - Review 修正（稀疏上傳 / offRoute / gap 0 / 時鐘回撥）

    func test_speed_sparseUploads_fallbackSpan() throws {
        // 跑步上傳約每 50 m 一筆：5'30"/km ≈ 16.5 秒一筆，15 秒窗內只有最新樣本 → 後備跨度
        var e = TeamSpeedEstimator()
        e.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        e.ingest(deviceId: "a", coordinate: offset(north: 50), at: t0.addingTimeInterval(16.5), maxSpeedMps: runCap)
        XCTAssertEqual(try XCTUnwrap(e.speedMps(deviceId: "a", now: t0.addingTimeInterval(17))),
                       50.0 / 16.5, accuracy: 0.01)
        // 30 秒心跳一筆也可用
        var h = TeamSpeedEstimator()
        h.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        h.ingest(deviceId: "a", coordinate: offset(north: 90), at: t0.addingTimeInterval(30), maxSpeedMps: runCap)
        XCTAssertEqual(try XCTUnwrap(h.speedMps(deviceId: "a", now: t0.addingTimeInterval(31))), 3, accuracy: 0.01)
        // 跨度 > 40 秒不後備（長時間停車後的第一筆不拿舊位置算速度）
        var stale = TeamSpeedEstimator()
        stale.ingest(deviceId: "a", coordinate: offset(north: 0), at: t0, maxSpeedMps: runCap)
        stale.ingest(deviceId: "a", coordinate: offset(north: 50), at: t0.addingTimeInterval(50), maxSpeedMps: runCap)
        XCTAssertNil(stale.speedMps(deviceId: "a", now: t0.addingTimeInterval(51)))
    }

    func test_nearest_meOffRoute_bothNil() throws {
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", offset(north: 1000, east: 200), me: true),   // 自己偏離路線
            mate("b", "B", offset(north: 500)),
        ], route: northRoute, headingDegrees: nil, now: t0))
        XCTAssertTrue(try XCTUnwrap(s.rows.first { $0.isMe }).offRoute)
        XCTAssertNil(s.nearestAhead)
        XCTAssertNil(s.nearestBehind)   // 不出現「第 1 名在後方 500 m」的矛盾
    }

    func test_nearest_gapZero_assignedByRankSide() throws {
        // 並肩同位置：gap == 0 依名次歸側，不落空
        let s = try XCTUnwrap(TeamRankingEngine.snapshot(participants: [
            mate("me", "我", base, me: true),
            mate("amy", "Amy", base),
            mate("bob", "Bob", base),
        ], route: nil, headingDegrees: 0, now: t0))
        // tie-break 暱稱序：Amy、Bob、我（「我」U+6211 > ASCII）
        XCTAssertEqual(s.rows.map(\.id), ["amy", "bob", "me"])
        XCTAssertEqual(s.nearestAhead?.id, "bob")   // gap 0 中名次最接近我者
        XCTAssertNil(s.nearestBehind)
    }

    func test_event_offRouteSetChangeResetsWithoutSpeaking() {
        var a = TeamRankingEventAnnouncer()
        _ = a.observe(snap(rank: 2), now: t0, enabled: true)
        // 有人跨過偏離門檻同時名次跳動：只重置、不播
        var off = snap(rank: 3)
        off.rows[1].offRoute = true
        XCTAssertNil(a.observe(off, now: t0.addingTimeInterval(2), enabled: true))
        // 集合穩定後的名次變化才播
        var off2 = snap(rank: 2)
        off2.rows[1].offRoute = true
        XCTAssertNotNil(a.observe(off2, now: t0.addingTimeInterval(4), enabled: true))
    }

    func test_scheduler_clockRollback_restarts() {
        var s = TeamRankingPeriodicScheduler()
        s.configure(interval: .one, now: t0)
        // 時鐘回撥 10 分鐘：重新起算，不卡住
        XCTAssertFalse(s.poll(now: t0.addingTimeInterval(-600)))
        XCTAssertEqual(s.nextDueAt, t0.addingTimeInterval(-540))
        XCTAssertTrue(s.poll(now: t0.addingTimeInterval(-540)))
    }
}
