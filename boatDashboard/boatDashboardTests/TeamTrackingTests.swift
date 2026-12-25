import XCTest
@testable import boatDashboard

final class TeamTrackingTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let taipei101 = TeamCoordinate(lat: 25.0340, lng: 121.5645)
    private let taipeiMainStation = TeamCoordinate(lat: 25.0478, lng: 121.5170)

    // MARK: - TeamCode

    func test_teamCode_generate_padsLeadingZeros() {
        XCTAssertEqual(TeamCode.generate(randomDigits: { 7 }), "0007")
        XCTAssertEqual(TeamCode.generate(randomDigits: { 0 }), "0000")
        XCTAssertEqual(TeamCode.generate(randomDigits: { 42 }), "0042")
    }

    func test_teamCode_generate_fourDigitValue() {
        XCTAssertEqual(TeamCode.generate(randomDigits: { 1234 }), "1234")
        XCTAssertEqual(TeamCode.generate(randomDigits: { 9999 }), "9999")
    }

    func test_teamCode_generate_outOfRangeWrapsToFourDigits() {
        XCTAssertEqual(TeamCode.generate(randomDigits: { 12_345 }), "2345")
        XCTAssertEqual(TeamCode.generate(randomDigits: { -3 }), "0003")
        XCTAssertTrue(TeamCode.isValid(TeamCode.generate(randomDigits: { Int.min })))
    }

    func test_teamCode_generate_defaultRandomIsAlwaysValid() {
        for _ in 0..<200 {
            XCTAssertTrue(TeamCode.isValid(TeamCode.generate()))
        }
    }

    func test_teamCode_isValid_acceptsExactlyFourASCIIDigits() {
        XCTAssertTrue(TeamCode.isValid("0000"))
        XCTAssertTrue(TeamCode.isValid("9876"))
        XCTAssertFalse(TeamCode.isValid("123"))
        XCTAssertFalse(TeamCode.isValid("12345"))
        XCTAssertFalse(TeamCode.isValid("12a4"))
        XCTAssertFalse(TeamCode.isValid(" 123"))
        XCTAssertFalse(TeamCode.isValid("１２３４"), "全形數字不合法")
        XCTAssertFalse(TeamCode.isValid(""))
    }

    func test_teamCode_normalized_stripsWhitespace() {
        XCTAssertEqual(TeamCode.normalized(" 12 34\n"), "1234")
        XCTAssertTrue(TeamCode.isValid(TeamCode.normalized("\t0042 ")))
    }

    // MARK: - TeamCodeHash

    func test_codeHash_isStable() {
        XCTAssertEqual(TeamCodeHash.uuidString(for: "1234"), TeamCodeHash.uuidString(for: "1234"))
        XCTAssertEqual(TeamCodeHash.hex(for: "0042"), TeamCodeHash.hex(for: "0042"))
    }

    func test_codeHash_differentCodesDiffer() {
        XCTAssertNotEqual(TeamCodeHash.uuidString(for: "1234"), TeamCodeHash.uuidString(for: "1235"))
        XCTAssertNotEqual(TeamCodeHash.uuidString(for: "0001"), TeamCodeHash.uuidString(for: "1000"))
    }

    func test_codeHash_formatIsValidUUIDAnd32Hex() {
        let s = TeamCodeHash.uuidString(for: "5678")
        XCTAssertNotNil(UUID(uuidString: s))
        let hex = TeamCodeHash.hex(for: "5678")
        XCTAssertEqual(hex.count, 32)
        XCTAssertEqual(hex.uppercased(), s.replacingOccurrences(of: "-", with: ""))
    }

    func test_codeHash_allTenThousandCodesUnique() {
        var seen = Set<String>()
        for i in 0..<TeamCode.space {
            seen.insert(TeamCodeHash.uuidString(for: String(format: "%04d", i)))
        }
        XCTAssertEqual(seen.count, TeamCode.space)
    }

    // MARK: - Device ID / Nickname

    func test_deviceShortID_roundTripsThroughLocalName() {
        let id = "1a2b3c4d-0000-4000-8000-000000000000"
        XCTAssertEqual(TeamDeviceID.shortID(id), "1A2B3C")
        XCTAssertEqual(TeamDeviceID.localName(for: id), "BF1A2B3C")
        XCTAssertEqual(TeamDeviceID.shortID(fromLocalName: "BF1A2B3C"), "1A2B3C")
        XCTAssertNil(TeamDeviceID.shortID(fromLocalName: "Polar H10"))
        XCTAssertNil(TeamDeviceID.shortID(fromLocalName: "BFXYZ123"))
        XCTAssertNil(TeamDeviceID.shortID(fromLocalName: nil))
        XCTAssertTrue(TeamDeviceID.matches(shortID: "1a2b3c", deviceId: id))
    }

    func test_nickname_sanitize() {
        let id = "ABCD1234-0000-4000-8000-000000000000"
        XCTAssertEqual(TeamNickname.sanitize("  小明  ", deviceId: id), "小明")
        XCTAssertEqual(TeamNickname.sanitize("   ", deviceId: id), "隊友ABCD")
        XCTAssertEqual(TeamNickname.sanitize(String(repeating: "龍", count: 30), deviceId: id).count, 20)
    }

    // MARK: - DropDetectionEngine

    func test_drop_neverSeenDeviceNeverWarns() {
        var e = DropDetectionEngine()
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(100)), [])
    }

    func test_drop_warnsAfterConfirmSecondsElapsed() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -60, at: t0)
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(10)), [])
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(18)), [], "恰 18 秒不警告（須超過）")
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(19)), [.dropped(deviceKey: "A", lastSeenAt: t0)])
        XCTAssertTrue(e.isDropped("A"))
    }

    func test_drop_warnsOnlyOnceUntilRecovered() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -60, at: t0)
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(20)).count, 1)
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(22)), [])
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(200)), [])
    }

    func test_drop_weakRSSIDoesNotCountAsSeen() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -70, at: t0)
        // 之後只收到弱訊號：仍會被判定掉隊
        e.seen(deviceKey: "A", rssi: -95, at: t0.addingTimeInterval(10))
        e.seen(deviceKey: "A", rssi: -91, at: t0.addingTimeInterval(15))
        XCTAssertEqual(e.presences["A"]?.lastWeakAt, t0.addingTimeInterval(15))
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(19)), [.dropped(deviceKey: "A", lastSeenAt: t0)])
    }

    func test_drop_weakOnlyDeviceIsNeverTracked() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "B", rssi: -99, at: t0)
        XCTAssertNil(e.presences["B"])
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(60)), [])
    }

    func test_drop_thresholdBoundaryCountsAsSeen() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -90, at: t0)
        XCTAssertNotNil(e.presences["A"], "-90 dBm 恰為門檻，算看見")
    }

    func test_drop_rssiUnavailable127CountsAsSeen() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: 127, at: t0)
        XCTAssertNotNil(e.presences["A"])
    }

    func test_drop_recoveredThenCanWarnAgain() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -60, at: t0)
        _ = e.tick(now: t0.addingTimeInterval(20))
        let back = t0.addingTimeInterval(30)
        XCTAssertEqual(e.seen(deviceKey: "A", rssi: -65, at: back), [.recovered(deviceKey: "A")])
        XCTAssertFalse(e.isDropped("A"))
        XCTAssertEqual(e.seen(deviceKey: "A", rssi: -65, at: back.addingTimeInterval(1)), [], "非掉隊狀態不重複 recovered")
        XCTAssertEqual(e.tick(now: back.addingTimeInterval(20)),
                       [.dropped(deviceKey: "A", lastSeenAt: back.addingTimeInterval(1))])
    }

    func test_drop_keepsSeeingPreventsWarning() {
        var e = DropDetectionEngine()
        for s in stride(from: 0.0, through: 60.0, by: 5.0) {
            e.seen(deviceKey: "A", rssi: -70, at: t0.addingTimeInterval(s))
            XCTAssertEqual(e.tick(now: t0.addingTimeInterval(s + 2)), [])
        }
    }

    func test_drop_confirmSecondsClampedTo15to20() {
        XCTAssertEqual(DropDetectionEngine(confirmSeconds: 5).confirmSeconds, 15)
        XCTAssertEqual(DropDetectionEngine(confirmSeconds: 30).confirmSeconds, 20)
        XCTAssertEqual(DropDetectionEngine(confirmSeconds: 16).confirmSeconds, 16)
        XCTAssertEqual(DropDetectionEngine(confirmSeconds: .nan).confirmSeconds, 18)
        XCTAssertEqual(DropDetectionEngine().confirmSeconds, 18)
    }

    func test_drop_multipleDevicesIndependentAndSorted() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "B", rssi: -60, at: t0)
        e.seen(deviceKey: "A", rssi: -60, at: t0)
        e.seen(deviceKey: "C", rssi: -60, at: t0.addingTimeInterval(15))
        let events = e.tick(now: t0.addingTimeInterval(20))
        XCTAssertEqual(events, [.dropped(deviceKey: "A", lastSeenAt: t0), .dropped(deviceKey: "B", lastSeenAt: t0)])
        XCTAssertEqual(e.droppedKeys, ["A", "B"])
    }

    func test_drop_forgetAndReset() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -60, at: t0)
        e.forget("A")
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(60)), [])
        e.seen(deviceKey: "B", rssi: -60, at: t0)
        e.reset()
        XCTAssertTrue(e.presences.isEmpty)
    }

    // MARK: - PositionUploadThrottle

    private func north(_ meters: Double, from c: TeamCoordinate) -> TeamCoordinate {
        TeamCoordinate(lat: c.lat + meters / 111_195, lng: c.lng)
    }

    func test_throttle_firstUploadAlwaysSends() {
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: nil, newCoord: taipei101, now: t0, speedKmh: 0))
    }

    func test_throttle_invalidCoordinateNeverSends() {
        let nanCoord = TeamCoordinate(lat: .nan, lng: 121)
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: nil, newCoord: nanCoord, now: t0, speedKmh: 20))
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: nil, newCoord: TeamCoordinate(lat: 91, lng: 0),
                                                           now: t0, speedKmh: 20))
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: nil, newCoord: TeamCoordinate(lat: 0, lng: 0),
                                                           now: t0, speedKmh: 20))
    }

    func test_throttle_withinFiveSecondsNeverSendsEvenIfFar() {
        let last = (coord: taipei101, at: t0)
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(500, from: taipei101),
                                                           now: t0.addingTimeInterval(4.9), speedKmh: 30))
    }

    func test_throttle_movedFiftyMetersAfterFiveSecondsSends() {
        let last = (coord: taipei101, at: t0)
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(60, from: taipei101),
                                                          now: t0.addingTimeInterval(6), speedKmh: 30))
    }

    func test_throttle_smallMoveBeforeHeartbeatDoesNotSend() {
        let last = (coord: taipei101, at: t0)
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(30, from: taipei101),
                                                           now: t0.addingTimeInterval(10), speedKmh: 10))
    }

    func test_throttle_stationaryDoesNotSendEvenAfterHeartbeatInterval() {
        let last = (coord: taipei101, at: t0)
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(20, from: taipei101),
                                                           now: t0.addingTimeInterval(120), speedKmh: 0.5))
    }

    func test_throttle_heartbeatAfterThirtySecondsWithTenMeterMove() {
        let last = (coord: taipei101, at: t0)
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(15, from: taipei101),
                                                          now: t0.addingTimeInterval(30), speedKmh: 5))
        XCTAssertFalse(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(5, from: taipei101),
                                                           now: t0.addingTimeInterval(45), speedKmh: 5),
                       "移動 < 10 m 不送心跳")
    }

    func test_throttle_unknownSpeedFallsBackToDistanceRules() {
        let last = (coord: taipei101, at: t0)
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(60, from: taipei101),
                                                          now: t0.addingTimeInterval(6), speedKmh: .nan))
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(15, from: taipei101),
                                                          now: t0.addingTimeInterval(31), speedKmh: nil))
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: north(15, from: taipei101),
                                                          now: t0.addingTimeInterval(31), speedKmh: -1))
    }

    func test_throttle_clockGoingBackwardsResetsBaseline() {
        let last = (coord: taipei101, at: t0)
        XCTAssertTrue(PositionUploadThrottle.shouldUpload(last: last, newCoord: taipei101,
                                                          now: t0.addingTimeInterval(-10), speedKmh: 0))
    }

    // MARK: - TeamDistance

    func test_haversine_taipei101ToMainStationAbout5km() {
        let d = TeamDistance.haversineMeters(taipei101, taipeiMainStation)
        XCTAssertGreaterThan(d, 4_500)
        XCTAssertLessThan(d, 5_500)
        XCTAssertEqual(d, TeamDistance.haversineMeters(taipeiMainStation, taipei101), accuracy: 0.001)
    }

    func test_haversine_zeroAndOneDegreeLatitude() {
        XCTAssertEqual(TeamDistance.haversineMeters(taipei101, taipei101), 0, accuracy: 0.0001)
        let a = TeamCoordinate(lat: 24, lng: 121), b = TeamCoordinate(lat: 25, lng: 121)
        XCTAssertEqual(TeamDistance.haversineMeters(a, b), 111_195, accuracy: 50)
    }

    func test_bearingAndCompass() {
        let o = TeamCoordinate(lat: 25, lng: 121)
        XCTAssertEqual(TeamDistance.bearingDegrees(from: o, to: TeamCoordinate(lat: 25.01, lng: 121)), 0, accuracy: 0.5)
        XCTAssertEqual(TeamDistance.bearingDegrees(from: o, to: TeamCoordinate(lat: 25, lng: 121.01)), 90, accuracy: 0.5)
        XCTAssertEqual(TeamDistance.bearingDegrees(from: o, to: TeamCoordinate(lat: 24.99, lng: 121)), 180, accuracy: 0.5)
        XCTAssertEqual(TeamDistance.compassName(0), "北")
        XCTAssertEqual(TeamDistance.compassName(359), "北")
        XCTAssertEqual(TeamDistance.compassName(45), "東北")
        XCTAssertEqual(TeamDistance.compassName(270), "西")
    }

    func test_gapDescription() {
        // 台北車站在 101 的西北西方
        let gap = TeamDistance.gapDescription(from: taipei101, to: taipeiMainStation)
        XCTAssertNotNil(gap)
        XCTAssertTrue(gap!.text.contains("km"))
        XCTAssertTrue(gap!.text.hasSuffix("西方") || gap!.text.hasSuffix("西北方"))
        XCTAssertEqual(TeamDistance.gapDescription(from: taipei101, to: taipei101)?.text, "就在附近")
        XCTAssertNil(TeamDistance.gapDescription(from: taipei101, to: TeamCoordinate(lat: .nan, lng: 0)))
    }

    func test_formatDistance() {
        XCTAssertEqual(TeamDistance.formatDistance(0), "0 m")
        XCTAssertEqual(TeamDistance.formatDistance(48.6), "49 m")
        XCTAssertEqual(TeamDistance.formatDistance(999.4), "999 m")
        XCTAssertEqual(TeamDistance.formatDistance(1_000), "1.0 km")
        XCTAssertEqual(TeamDistance.formatDistance(12_345), "12.3 km")
        XCTAssertEqual(TeamDistance.formatDistance(.nan), "--")
        XCTAssertEqual(TeamDistance.formatDistance(-5), "--")
    }

    // MARK: - Date coding

    func test_dateParsing_postgresFormats() {
        let base = TeamDateCoding.parse("2026-12-23T10:00:00Z")
        XCTAssertNotNil(base)
        XCTAssertEqual(TeamDateCoding.parse("2026-12-23T10:00:00+00:00"), base)
        XCTAssertEqual(TeamDateCoding.parse("2026-12-23 18:00:00+08"), base)
        let micro = TeamDateCoding.parse("2026-12-23T10:00:00.123456+00:00")
        XCTAssertEqual(micro!.timeIntervalSince(base!), 0.123, accuracy: 0.001)
        XCTAssertNil(TeamDateCoding.parse("not a date"))
    }

    // MARK: - Models Codable

    func test_teamPosition_encodesSnakeCaseKeys() throws {
        let p = TeamPosition(teamId: "T1", deviceId: "D1", nickname: "小明", lat: 25, lng: 121,
                             speedKmh: 28.5, heading: .nan, updatedAt: t0)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        XCTAssertEqual(obj["team_id"] as? String, "T1")
        XCTAssertEqual(obj["device_id"] as? String, "D1")
        XCTAssertEqual(obj["speed_kmh"] as? Double, 28.5)
        XCTAssertTrue(obj["heading"] is NSNull, "NaN 航向送 null")
        XCTAssertNotNil(obj["updated_at"] as? String)
        XCTAssertNil(obj["teamId"])
    }

    func test_teamPosition_decodesSupabaseRow() throws {
        let json = """
        {"team_id":"3f1c0e1a-1111-4222-8333-444455556666","device_id":"D2","nickname":"阿華",
         "lat":24.9603,"lng":121.5399,"speed_kmh":null,"heading":180.5,
         "updated_at":"2026-12-23T10:00:00.123456+00:00"}
        """
        let p = try JSONDecoder().decode(TeamPosition.self, from: Data(json.utf8))
        XCTAssertEqual(p.deviceId, "D2")
        XCTAssertEqual(p.lat, 24.9603)
        XCTAssertNil(p.speedKmh)
        XCTAssertEqual(p.heading, 180.5)
        XCTAssertNotNil(p.updatedAt)
    }

    func test_teamMember_andTeamRecord_decode() throws {
        let m = try JSONDecoder().decode([TeamMember].self, from: Data("""
        [{"id":"m1","team_id":"T","device_id":"D","nickname":"小明",
          "joined_at":"2026-12-23T10:00:00+00:00","last_seen_at":"2026-12-23T10:05:00+00:00"}]
        """.utf8))
        XCTAssertEqual(m.first?.nickname, "小明")
        XCTAssertEqual(m.first?.id, "D")
        let t = try JSONDecoder().decode([TeamRecord].self, from: Data("""
        [{"id":"T","code":"0042","created_at":"2026-12-23T10:00:00+00:00","expires_at":"2026-12-23T22:00:00+00:00"}]
        """.utf8))
        XCTAssertEqual(t.first?.code, "0042")
        XCTAssertEqual(t.first!.expiresAt!.timeIntervalSince(t.first!.createdAt!), 12 * 3600, accuracy: 0.001)
    }

    // MARK: - Realtime parser

    private let realtimeUpdateNew = """
    {"topic":"realtime:public:positions:team_id=eq.T1","event":"postgres_changes","ref":null,
     "payload":{"ids":[1],"data":{"schema":"public","table":"positions","commit_timestamp":"2026-12-23T10:00:00Z",
       "eventType":"UPDATE",
       "new":{"team_id":"T1","device_id":"D9","nickname":"阿明","lat":25.01,"lng":121.52,
              "speed_kmh":31.2,"heading":90,"updated_at":"2026-12-23T10:00:00.5+00:00"},
       "old":{"team_id":"T1","device_id":"D9"},"errors":null}}}
    """

    func test_realtimeParser_newFormatUpdate() {
        let p = TeamRealtimeMessageParser.parse(Data(realtimeUpdateNew.utf8))
        XCTAssertEqual(p?.deviceId, "D9")
        XCTAssertEqual(p?.nickname, "阿明")
        XCTAssertEqual(p?.speedKmh, 31.2)
    }

    func test_realtimeParser_legacyRecordFormatWithStringNumbers() {
        let json = """
        {"topic":"x","event":"postgres_changes","payload":{"type":"INSERT",
         "record":{"team_id":"T1","device_id":"D3","nickname":"小美","lat":"25.1","lng":"121.6"}}}
        """
        let p = TeamRealtimeMessageParser.parse(Data(json.utf8))
        XCTAssertEqual(p?.deviceId, "D3")
        XCTAssertEqual(p?.lat, 25.1)
        XCTAssertNil(p?.heading)
    }

    func test_realtimeParser_deleteEvent() {
        let json = """
        {"topic":"x","event":"postgres_changes","payload":{"data":{"type":"DELETE",
         "old_record":{"team_id":"T1","device_id":"D9"}}}}
        """
        XCTAssertNil(TeamRealtimeMessageParser.parse(Data(json.utf8)), "DELETE 不回傳位置")
        XCTAssertEqual(TeamRealtimeMessageParser.parseEvent(Data(json.utf8)), .delete(teamId: "T1", deviceId: "D9"))
    }

    func test_realtimeParser_ignoresNonChangeAndGarbage() {
        let reply = #"{"topic":"phoenix","event":"phx_reply","payload":{"status":"ok","response":{}},"ref":"2"}"#
        XCTAssertNil(TeamRealtimeMessageParser.parse(Data(reply.utf8)))
        XCTAssertNil(TeamRealtimeMessageParser.errorDescription(Data(reply.utf8)))
        XCTAssertNil(TeamRealtimeMessageParser.parse(Data("garbage".utf8)))
        let missingLat = #"{"event":"postgres_changes","payload":{"data":{"type":"UPDATE","record":{"team_id":"T","device_id":"D"}}}}"#
        XCTAssertNil(TeamRealtimeMessageParser.parse(Data(missingLat.utf8)))
    }

    func test_realtimeParser_errorReply() {
        let err = #"{"topic":"realtime:x","event":"phx_reply","payload":{"status":"error","response":{"reason":"unauthorized"}},"ref":"1"}"#
        XCTAssertEqual(TeamRealtimeMessageParser.errorDescription(Data(err.utf8)), "即時訂閱失敗：unauthorized")
    }

    // MARK: - Realtime protocol

    func test_realtimeProtocol_joinMessageShape() throws {
        let data = TeamRealtimeProtocol.joinMessage(teamId: "T1", ref: "1", accessToken: nil)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(obj["topic"] as? String, "realtime:public:positions:team_id=eq.T1")
        XCTAssertEqual(obj["event"] as? String, "phx_join")
        let payload = obj["payload"] as! [String: Any]
        XCTAssertNil(payload["access_token"])
        let config = payload["config"] as! [String: Any]
        let pg = (config["postgres_changes"] as! [[String: Any]]).first!
        XCTAssertEqual(pg["table"] as? String, "positions")
        XCTAssertEqual(pg["filter"] as? String, "team_id=eq.T1")
        XCTAssertEqual(pg["event"] as? String, "*")
    }

    func test_realtimeProtocol_backoffCapsAtSixtySeconds() {
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: 0), 1)
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: 1), 2)
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: 5), 32)
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: 6), 60)
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: 1_000), 60)
        XCTAssertEqual(TeamRealtimeProtocol.backoffDelay(attempt: -1), 1)
    }

    func test_realtimeProtocol_websocketURL() {
        let c = TeamSupabaseConfig.make(url: "https://abcd.supabase.co", anonKey: "eyJhbGciOiJIUzI1NiJ9.test.key")!
        let url = TeamRealtimeProtocol.websocketURL(config: c)!.absoluteString
        XCTAssertTrue(url.hasPrefix("wss://abcd.supabase.co/realtime/v1/websocket?"))
        XCTAssertTrue(url.contains("vsn=1.0.0"))
        XCTAssertTrue(url.contains("apikey="))
    }

    // MARK: - Config

    private func makeDefaults() -> UserDefaults {
        let name = "TeamTrackingTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private let validKey = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.example.signature"

    func test_config_resolveReturnsNilWhenEmpty() {
        // resolve() 只看 UserDefaults / plist，不含內建預設
        XCTAssertNil(TeamSupabaseConfig.resolve(defaultsURL: nil, defaultsKey: nil, plist: nil))
    }

    func test_config_loadFallsBackToBuiltIn() {
        let loaded = TeamSupabaseConfig.loadWithSource(defaults: makeDefaults(), bundle: Bundle(for: Self.self))
        XCTAssertEqual(loaded?.config, TeamSupabaseConfig.builtIn)
        XCTAssertEqual(loaded?.source, .builtIn)
        XCTAssertEqual(loaded?.config.host, "bvzbquogprcfkidvthti.supabase.co")
        XCTAssertFalse(loaded!.config.isJWTKey, "內建為 publishable key，不放 Bearer")
    }

    func test_config_resolveWithSource_order() {
        let plist: [String: Any] = ["SUPABASE_URL": "https://plist.supabase.co", "SUPABASE_ANON_KEY": validKey]
        XCTAssertEqual(TeamSupabaseConfig.resolveWithSource(defaultsURL: "https://app.supabase.co", defaultsKey: validKey,
                                                            plist: plist)?.source, .custom)
        XCTAssertEqual(TeamSupabaseConfig.resolveWithSource(defaultsURL: nil, defaultsKey: nil,
                                                            plist: plist)?.source, .bundleFile)
        XCTAssertEqual(TeamSupabaseConfig.resolveWithSource(defaultsURL: "bad", defaultsKey: validKey,
                                                            plist: nil)?.source, .builtIn)
    }

    func test_config_placeholderPlistIsNotConfigured() {
        let plist: [String: Any] = ["SUPABASE_URL": "YOUR_PROJECT_URL", "SUPABASE_ANON_KEY": "YOUR_ANON_KEY"]
        XCTAssertNil(TeamSupabaseConfig.resolve(defaultsURL: nil, defaultsKey: nil, plist: plist))
    }

    func test_config_urlValidation() {
        XCTAssertNil(TeamSupabaseConfig.validatedURL("http://abcd.supabase.co"), "必須 https")
        XCTAssertNil(TeamSupabaseConfig.validatedURL("https://"))
        XCTAssertNil(TeamSupabaseConfig.validatedURL(""))
        XCTAssertEqual(TeamSupabaseConfig.validatedURL("  https://abcd.supabase.co/ ")?.absoluteString,
                       "https://abcd.supabase.co")
    }

    func test_config_defaultsTakePrecedenceOverPlist() {
        let plist: [String: Any] = ["SUPABASE_URL": "https://plist.supabase.co", "SUPABASE_ANON_KEY": validKey]
        let fromPlist = TeamSupabaseConfig.resolve(defaultsURL: nil, defaultsKey: nil, plist: plist)
        XCTAssertEqual(fromPlist?.host, "plist.supabase.co")
        let fromDefaults = TeamSupabaseConfig.resolve(defaultsURL: "https://app.supabase.co",
                                                      defaultsKey: validKey, plist: plist)
        XCTAssertEqual(fromDefaults?.host, "app.supabase.co")
    }

    func test_config_saveAndClear() {
        let d = makeDefaults()
        XCTAssertNil(TeamSupabaseConfig.save(url: "ftp://bad", anonKey: validKey, defaults: d))
        XCTAssertNil(d.string(forKey: TeamSupabaseConfig.defaultsURLKey), "不合法不寫入")
        let bundle = Bundle(for: Self.self)
        XCTAssertEqual(TeamSupabaseConfig.load(defaults: d, bundle: bundle), TeamSupabaseConfig.builtIn)
        XCTAssertFalse(TeamSupabaseConfig.hasUserOverride(defaults: d))

        XCTAssertNotNil(TeamSupabaseConfig.save(url: "https://abcd.supabase.co", anonKey: validKey, defaults: d))
        XCTAssertEqual(TeamSupabaseConfig.load(defaults: d, bundle: bundle)?.host, "abcd.supabase.co", "儲存後 host 變更")
        XCTAssertTrue(TeamSupabaseConfig.hasUserOverride(defaults: d))

        TeamSupabaseConfig.clear(defaults: d)
        XCTAssertEqual(TeamSupabaseConfig.load(defaults: d, bundle: bundle), TeamSupabaseConfig.builtIn, "清除後退回內建")
        XCTAssertFalse(TeamSupabaseConfig.hasUserOverride(defaults: d))
        XCTAssertTrue(TeamSupabaseConfig.isConfigured(defaults: d, bundle: bundle))
    }

    func test_client_requestHeaders() throws {
        let jwt = TeamSupabaseConfig.make(url: "https://abcd.supabase.co", anonKey: validKey)!
        let req = try TeamSupabaseClient(config: jwt).makeRequest("POST", path: "positions",
                                                                  query: [URLQueryItem(name: "on_conflict", value: "team_id,device_id")],
                                                                  prefer: "return=minimal")
        XCTAssertEqual(req.url?.path, "/rest/v1/positions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "apikey"), validKey)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(validKey)")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Prefer"), "return=minimal")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let publishable = TeamSupabaseConfig.make(url: "https://abcd.supabase.co",
                                                  anonKey: "sb_publishable_abcdefghijklmnop")!
        let req2 = try TeamSupabaseClient(config: publishable).makeRequest("GET", path: "teams")
        XCTAssertNil(req2.value(forHTTPHeaderField: "Authorization"), "非 JWT 金鑰不放 Bearer")
    }

    func test_supabaseError_conflictAndDescriptions() {
        XCTAssertTrue(TeamSupabaseError.http(status: 409, body: "").isConflict)
        XCTAssertFalse(TeamSupabaseError.http(status: 500, body: "").isConflict)
        XCTAssertFalse(TeamSupabaseError.notConfigured.isConflict)
        XCTAssertEqual(TeamSupabaseError.notConfigured.errorDescription, "尚未設定 Supabase")
    }

    func test_supabaseError_serverUnavailableClassification() {
        XCTAssertTrue(TeamSupabaseError.network("offline").isServerUnavailable)
        for s in [502, 503, 504, 520, 540] {
            XCTAssertTrue(TeamSupabaseError.http(status: s, body: "").isServerUnavailable, "\(s)")
        }
        for s in [400, 401, 404, 409, 500] {
            XCTAssertFalse(TeamSupabaseError.http(status: s, body: "").isServerUnavailable, "\(s)")
        }
        XCTAssertFalse(TeamSupabaseError.decode("x").isServerUnavailable)
    }

    func test_supabaseError_missingColumnDetection() {
        let pgrst = #"{"code":"PGRST204","message":"Could not find the 'purpose' column of 'teams' in the schema cache"}"#
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: pgrst).isMissingColumn)
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: #"column "purpose" does not exist"#).isMissingColumn)
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: "invalid input syntax").isMissingColumn)
        XCTAssertFalse(TeamSupabaseError.http(status: 409, body: pgrst).isMissingColumn)
    }

    func test_createTeamPayload_onlyNonNilFields() {
        XCTAssertEqual(TeamSupabaseClient.createTeamPayload(code: "0042"), ["code": "0042"], "舊呼叫相容：只有 code")
        let p = TeamSupabaseClient.createTeamPayload(code: "1234", coachDeviceId: "D1", coachNickname: nil,
                                                     purpose: "coach", expiresAt: t0)
        XCTAssertEqual(p["coach_device_id"], "D1")
        XCTAssertEqual(p["purpose"], "coach")
        XCTAssertNil(p["coach_nickname"])
        XCTAssertEqual(TeamDateCoding.parse(p["expires_at"]!), t0)
    }

    // MARK: - Realtime channel termination / BLE short ID cache / stale sightings

    func test_realtime_channelTerminationDetection() {
        let err = #"{"topic":"realtime:public:positions:team_id=eq.T1","event":"phx_error","payload":{},"ref":"1"}"#
        let close = #"{"topic":"realtime:public:positions:team_id=eq.T1","event":"phx_close","payload":{},"ref":"1"}"#
        let hb = #"{"topic":"phoenix","event":"phx_reply","payload":{"status":"ok"},"ref":"2"}"#
        XCTAssertTrue(TeamRealtimeProtocol.isChannelTerminated(Data(err.utf8)))
        XCTAssertTrue(TeamRealtimeProtocol.isChannelTerminated(Data(close.utf8)))
        XCTAssertFalse(TeamRealtimeProtocol.isChannelTerminated(Data(hb.utf8)))
        XCTAssertFalse(TeamRealtimeProtocol.isChannelTerminated(Data(realtimeUpdateNew.utf8)))
        XCTAssertFalse(TeamRealtimeProtocol.isChannelTerminated(Data("garbage".utf8)))
    }

    func test_ble_shortIDCacheKeepsKeyStableWhenLocalNameMissing() {
        var cache: [String: String] = [:]
        XCTAssertNil(TeamBLEManager.resolveShortID(localName: nil, peripheralID: "P1", cache: &cache))
        XCTAssertEqual(TeamBLEManager.resolveShortID(localName: "BF1A2B3C", peripheralID: "P1", cache: &cache), "1A2B3C")
        XCTAssertEqual(TeamBLEManager.resolveShortID(localName: nil, peripheralID: "P1", cache: &cache), "1A2B3C",
                       "缺 local name 時沿用快取，deviceKey 不分裂")
        XCTAssertNil(TeamBLEManager.resolveShortID(localName: nil, peripheralID: "P2", cache: &cache))
        XCTAssertEqual(TeamBLEManager.deviceKey(shortID: "1A2B3C", peripheralID: "P1"), "id:1A2B3C")
    }

    func test_drop_staleTimestampAfterDropDoesNotRecover() {
        var e = DropDetectionEngine()
        e.seen(deviceKey: "A", rssi: -60, at: t0.addingTimeInterval(5))
        XCTAssertEqual(e.tick(now: t0.addingTimeInterval(30)).count, 1)
        XCTAssertEqual(e.seen(deviceKey: "A", rssi: -60, at: t0.addingTimeInterval(2)), [], "亂序舊封包不觸發 recovered")
        XCTAssertEqual(e.seen(deviceKey: "A", rssi: -60, at: t0.addingTimeInterval(5)), [], "等於 lastSeenAt 也不算")
        XCTAssertTrue(e.isDropped("A"))
        XCTAssertEqual(e.presences["A"]?.lastSeenAt, t0.addingTimeInterval(5), "lastSeenAt 不倒退")
        XCTAssertEqual(e.seen(deviceKey: "A", rssi: -60, at: t0.addingTimeInterval(31)), [.recovered(deviceKey: "A")])
    }

    func test_drop_countsAsSeenMatchesThreshold() {
        let e = DropDetectionEngine()
        XCTAssertTrue(e.countsAsSeen(rssi: -90))
        XCTAssertTrue(e.countsAsSeen(rssi: 127))
        XCTAssertFalse(e.countsAsSeen(rssi: -91))
    }

    func test_teamRecord_decodesCoachFieldsAndLegacyRows() throws {
        let rows = try JSONDecoder().decode([TeamRecord].self, from: Data("""
        [{"id":"T","code":"0042","coach_device_id":"D1","coach_nickname":"教練","purpose":"coach"},
         {"id":"U","code":"0043"}]
        """.utf8))
        XCTAssertEqual(rows[0].coachDeviceId, "D1")
        XCTAssertEqual(rows[0].coachNickname, "教練")
        XCTAssertEqual(rows[0].purpose, "coach")
        XCTAssertNil(rows[1].coachDeviceId)
        XCTAssertNil(rows[1].purpose)
    }

    // MARK: - Controller（不觸發網路 / 藍牙的部分）

    @MainActor
    func test_controller_persistsDeviceIdAndDefaultNickname() {
        let d = makeDefaults()
        let c1 = TeamTrackingController(defaults: d)
        XCTAssertTrue(c1.isConfigured, "內建預設存在，視為已設定")
        XCTAssertEqual(c1.configSource, .builtIn)
        XCTAssertFalse(c1.hasCustomConfig)
        XCTAssertFalse(c1.isInTeam)
        XCTAssertTrue(c1.nickname.hasPrefix("隊友"))
        let c2 = TeamTrackingController(defaults: d)
        XCTAssertEqual(c1.deviceId, c2.deviceId)
    }

    @MainActor
    func test_controller_initClearsStoredCustomConfig_usesBuiltIn() {
        // 伺服器不給使用者選：舊版存下的自訂覆寫在啟動時清除，固定內建
        let d = makeDefaults()
        XCTAssertNotNil(TeamSupabaseConfig.save(url: "https://abcd.supabase.co", anonKey: validKey, defaults: d))
        let c = TeamTrackingController(defaults: d)
        XCTAssertEqual(c.config, TeamSupabaseConfig.builtIn)
        XCTAssertEqual(c.configSource, .builtIn)
        XCTAssertFalse(c.hasCustomConfig)
        XCTAssertNil(d.string(forKey: TeamSupabaseConfig.defaultsURLKey))
    }

    @MainActor
    func test_controller_rejectsInvalidJoinCode() async {
        let c = TeamTrackingController(defaults: makeDefaults())
        await c.joinTeam(code: "12a")
        XCTAssertFalse(c.isInTeam)
        XCTAssertEqual(c.statusMessage, "請輸入 4 位數字代碼")
    }

    @MainActor
    func test_controller_saveCustomConfigThenRestoreBuiltIn() {
        let d = makeDefaults()
        let c = TeamTrackingController(defaults: d)
        XCTAssertFalse(c.saveConfig(url: "http://bad", anonKey: validKey))
        XCTAssertEqual(c.configSource, .builtIn)
        XCTAssertTrue(c.saveConfig(url: "https://abcd.supabase.co", anonKey: validKey))
        XCTAssertEqual(c.config?.host, "abcd.supabase.co")
        XCTAssertTrue(c.hasCustomConfig)
        c.clearConfig()
        XCTAssertEqual(c.config, TeamSupabaseConfig.builtIn)
        XCTAssertFalse(c.hasCustomConfig)
    }

    @MainActor
    func test_controller_displayNameFromShortIDFallback() {
        let c = TeamTrackingController(defaults: makeDefaults())
        XCTAssertEqual(c.displayName(forDeviceKey: "id:ABCDEF"), "隊友 ABCD")
        XCTAssertNil(c.displayName(forDeviceKey: "5E0C2A9B-0000-0000-0000-000000000000"))
    }

    // MARK: - 心率 / 功率分享：payload 組裝

    func test_sharedMetrics_resolve_withSensors() {
        let m = TeamSharedMetrics.resolve(heartRateBpm: 152, powerWatts: 245, shareEnabled: true)
        XCTAssertEqual(m, TeamSharedMetrics(hrBpm: 152, powerW: 245))
    }

    func test_sharedMetrics_resolve_noSensorsIsNull_runningHasOnlyHeartRate() {
        XCTAssertEqual(TeamSharedMetrics.resolve(heartRateBpm: nil, powerWatts: nil, shareEnabled: true), .empty)
        XCTAssertEqual(TeamSharedMetrics.resolve(heartRateBpm: 140, powerWatts: nil, shareEnabled: true),
                       TeamSharedMetrics(hrBpm: 140, powerW: nil), "跑步：只有心率、功率 null")
    }

    func test_sharedMetrics_resolve_privacyOffIsAllNull() {
        let m = TeamSharedMetrics.resolve(heartRateBpm: 152, powerWatts: 245, shareEnabled: false)
        XCTAssertEqual(m, .empty)
        XCTAssertTrue(m.isEmpty)
    }

    func test_sharedMetrics_powerZeroIsRealValue_heartRateZeroIsNull() {
        let m = TeamSharedMetrics.resolve(heartRateBpm: 0, powerWatts: 0, shareEnabled: true)
        XCTAssertNil(m.hrBpm, "心率 0 = 無資料，不可冒充")
        XCTAssertEqual(m.powerW, 0, "功率計連線中 0 W（滑行）是真值")
        XCTAssertNil(TeamSharedMetrics.resolve(heartRateBpm: -5, powerWatts: nil, shareEnabled: true).hrBpm)
    }

    func test_sharedMetrics_outOfCheckRangeIsNull() {
        let m = TeamSharedMetrics.resolve(heartRateBpm: 251, powerWatts: 3001, shareEnabled: true)
        XCTAssertNil(m.hrBpm, "超出 DB check 送 null，避免整筆 upsert 被拒")
        XCTAssertNil(m.powerW)
        let edge = TeamSharedMetrics.resolve(heartRateBpm: 250, powerWatts: 3000, shareEnabled: true)
        XCTAssertEqual(edge, TeamSharedMetrics(hrBpm: 250, powerW: 3000))
        XCTAssertNil(TeamSharedMetrics.resolve(heartRateBpm: nil, powerWatts: -1, shareEnabled: true).powerW)
    }

    func test_teamPosition_encodesMetricsKeysWithExplicitNull() throws {
        let p = TeamPosition(teamId: "T1", deviceId: "D1", nickname: "小明", lat: 25, lng: 121,
                             updatedAt: t0, hrBpm: nil, powerW: 0)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        XCTAssertTrue(obj.keys.contains("hr_bpm"))
        XCTAssertTrue(obj["hr_bpm"] is NSNull, "無資料送 null（覆寫伺服器舊值）")
        XCTAssertEqual(obj["power_w"] as? Int, 0)

        let q = TeamPosition(teamId: "T1", deviceId: "D1", nickname: "小明", lat: 25, lng: 121,
                             hrBpm: 0, powerW: 5000)
        let obj2 = try JSONSerialization.jsonObject(with: JSONEncoder().encode(q)) as! [String: Any]
        XCTAssertTrue(obj2["hr_bpm"] is NSNull, "編碼端再保險：心率 0 送 null")
        XCTAssertTrue(obj2["power_w"] is NSNull, "編碼端再保險：超出範圍送 null")
    }

    func test_teamPosition_legacyPayloadOmitsMetricsKeys() throws {
        let p = TeamPosition(teamId: "T1", deviceId: "D1", nickname: "小明", lat: 25, lng: 121,
                             speedKmh: 20, heading: 90, updatedAt: t0, hrBpm: 150, powerW: 220)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p.legacyPayload)) as! [String: Any]
        XCTAssertNil(obj["hr_bpm"], "降級 payload 不可含新欄位 key（連 null 都不行）")
        XCTAssertNil(obj["power_w"])
        XCTAssertFalse(obj.keys.contains("hr_bpm"))
        XCTAssertFalse(obj.keys.contains("power_w"))
        XCTAssertEqual(Set(obj.keys), ["team_id", "device_id", "nickname", "lat", "lng",
                                       "speed_kmh", "heading", "updated_at"], "與舊版 payload 欄位完全相同")
    }

    func test_teamPosition_decodesLegacyAndMalformedMetricsWithoutThrowing() throws {
        let rows = try JSONDecoder().decode([TeamPosition].self, from: Data("""
        [{"team_id":"T","device_id":"A","nickname":"舊版","lat":25,"lng":121},
         {"team_id":"T","device_id":"B","nickname":"空值","lat":25,"lng":121,"hr_bpm":null,"power_w":null},
         {"team_id":"T","device_id":"C","nickname":"新版","lat":25,"lng":121,"hr_bpm":148,"power_w":0},
         {"team_id":"T","device_id":"D","nickname":"字串","lat":25,"lng":121,"hr_bpm":"150","power_w":"210.4"},
         {"team_id":"T","device_id":"E","nickname":"亂碼","lat":25,"lng":121,"hr_bpm":{"x":1},"power_w":true}]
        """.utf8))
        XCTAssertEqual(rows.count, 5, "任何新欄位格式問題都不能讓整列解碼失敗")
        XCTAssertNil(rows[0].hrBpm); XCTAssertNil(rows[0].powerW)
        XCTAssertNil(rows[1].hrBpm); XCTAssertNil(rows[1].powerW)
        XCTAssertEqual(rows[2].hrBpm, 148); XCTAssertEqual(rows[2].powerW, 0)
        XCTAssertEqual(rows[3].hrBpm, 150); XCTAssertEqual(rows[3].powerW, 210)
        XCTAssertNil(rows[4].hrBpm, "物件型別 → nil")
        XCTAssertNil(rows[4].powerW, "JSON true 不可被當成 1 W")
    }

    func test_teamPosition_decodesOutOfRangeAndBooleanMetricsAsNil() throws {
        let rows = try JSONDecoder().decode([TeamPosition].self, from: Data("""
        [{"team_id":"T","device_id":"A","nickname":"超範圍","lat":25,"lng":121,"hr_bpm":0,"power_w":5000},
         {"team_id":"T","device_id":"B","nickname":"負值","lat":25,"lng":121,"hr_bpm":-3,"power_w":-1},
         {"team_id":"T","device_id":"C","nickname":"上限外","lat":25,"lng":121,"hr_bpm":251,"power_w":3001},
         {"team_id":"T","device_id":"D","nickname":"布林","lat":25,"lng":121,"hr_bpm":true,"power_w":false},
         {"team_id":"T","device_id":"E","nickname":"邊界","lat":25,"lng":121,"hr_bpm":250,"power_w":0}]
        """.utf8))
        XCTAssertEqual(rows.count, 5)
        XCTAssertNil(rows[0].hrBpm, "hr_bpm 0 = 無資料")
        XCTAssertNil(rows[0].powerW, "power_w 5000 超出 0–3000")
        XCTAssertNil(rows[1].hrBpm); XCTAssertNil(rows[1].powerW)
        XCTAssertNil(rows[2].hrBpm); XCTAssertNil(rows[2].powerW)
        XCTAssertNil(rows[3].hrBpm, "true 不可冒充 1 bpm")
        XCTAssertNil(rows[3].powerW, "false 不可冒充 0 W")
        XCTAssertEqual(rows[4].hrBpm, 250); XCTAssertEqual(rows[4].powerW, 0, "數字 0 W 仍是真值")
    }

    func test_realtimeParser_includesMetricsAndToleratesMissing() {
        let withMetrics = """
        {"topic":"x","event":"postgres_changes","payload":{"data":{"eventType":"UPDATE",
         "record":{"team_id":"T1","device_id":"D1","nickname":"阿明","lat":25.0,"lng":121.5,
                   "hr_bpm":162,"power_w":285,"updated_at":"2026-12-24T10:00:00Z"}}}}
        """
        let p = TeamRealtimeMessageParser.parse(Data(withMetrics.utf8))
        XCTAssertEqual(p?.hrBpm, 162)
        XCTAssertEqual(p?.powerW, 285)
        // 既有（舊 schema）訊息仍可解析，數值為 nil
        let legacy = TeamRealtimeMessageParser.parse(Data(realtimeUpdateNew.utf8))
        XCTAssertEqual(legacy?.deviceId, "D9")
        XCTAssertNil(legacy?.hrBpm)
        XCTAssertNil(legacy?.powerW)
    }

    // MARK: - 心率 / 功率分享：提前送

    func test_earlySend_heartRateThreshold() {
        let last = TeamSharedMetrics(hrBpm: 140, powerW: nil)
        let at = t0
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: at,
                       current: TeamSharedMetrics(hrBpm: 149, powerW: nil), now: t0.addingTimeInterval(3)), "差 9 不送")
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: at,
                      current: TeamSharedMetrics(hrBpm: 150, powerW: nil), now: t0.addingTimeInterval(3)), "差 10 送")
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: at,
                      current: TeamSharedMetrics(hrBpm: 130, powerW: nil), now: t0.addingTimeInterval(3)), "下降也算")
    }

    func test_earlySend_powerThreshold() {
        let last = TeamSharedMetrics(hrBpm: nil, powerW: 200)
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0,
                       current: TeamSharedMetrics(hrBpm: nil, powerW: 249), now: t0.addingTimeInterval(5)))
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0,
                      current: TeamSharedMetrics(hrBpm: nil, powerW: 250), now: t0.addingTimeInterval(5)))
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0,
                      current: TeamSharedMetrics(hrBpm: nil, powerW: 0), now: t0.addingTimeInterval(5)),
                      "200 → 0 W（停止踩踏）")
    }

    func test_earlySend_twoSecondFloor() {
        let last = TeamSharedMetrics(hrBpm: 120, powerW: nil)
        let cur = TeamSharedMetrics(hrBpm: 170, powerW: nil)
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0, current: cur,
                                                            now: t0.addingTimeInterval(1.9)))
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0, current: cur,
                                                           now: t0.addingTimeInterval(2)))
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: last, lastSentAt: t0, current: cur,
                                                            now: t0.addingTimeInterval(-10)), "時鐘倒退不提前送")
    }

    func test_earlySend_nullTransitionsCountAsChange() {
        let now = t0.addingTimeInterval(3)
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: .empty, lastSentAt: t0,
                      current: TeamSharedMetrics(hrBpm: 120, powerW: nil), now: now), "null → 有值")
        XCTAssertTrue(TeamMetricsEarlySend.shouldSendEarly(lastSent: TeamSharedMetrics(hrBpm: 120, powerW: 0),
                      lastSentAt: t0, current: TeamSharedMetrics(hrBpm: 120, powerW: nil), now: now), "有值 → null（功率計斷線）")
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: .empty, lastSentAt: t0,
                       current: .empty, now: now), "null → null 不算")
        XCTAssertFalse(TeamMetricsEarlySend.shouldSendEarly(lastSent: nil, lastSentAt: nil,
                       current: TeamSharedMetrics(hrBpm: 120, powerW: nil), now: now), "從未送出交給一般節流")
    }

    func test_uploadDecision_privacyClearBypassesThrottleAndFloor() {
        let last = (coord: taipei101, at: t0)
        let r = TeamPositionUploadDecision.decide(
            fromNewLocation: false, lastUpload: last, fixCoord: taipei101, fixAt: t0,
            speedKmh: 0, now: t0.addingTimeInterval(0.5), maxFixAge: 120,
            lastSentMetrics: TeamSharedMetrics(hrBpm: 150, powerW: nil), currentMetrics: .empty,
            pendingMetricsClear: true)
        XCTAssertEqual(r, .privacyClear)
        let invalid = TeamPositionUploadDecision.decide(
            fromNewLocation: false, lastUpload: last, fixCoord: TeamCoordinate(lat: 0, lng: 0), fixAt: t0,
            speedKmh: nil, now: t0, maxFixAge: 120, lastSentMetrics: nil, currentMetrics: .empty,
            pendingMetricsClear: true)
        XCTAssertNil(invalid, "沒有合法位置就不送（等定位）")
    }

    func test_uploadDecision_regularThrottleUnchangedAndEarlySendWhileStopped() {
        let last = (coord: taipei101, at: t0)
        let same = TeamSharedMetrics(hrBpm: 140, powerW: nil)
        // 停車、數值沒變：維持「停車不送」
        XCTAssertNil(TeamPositionUploadDecision.decide(
            fromNewLocation: true, lastUpload: last, fixCoord: taipei101, fixAt: t0.addingTimeInterval(10),
            speedKmh: 0, now: t0.addingTimeInterval(10), maxFixAge: 120,
            lastSentMetrics: same, currentMetrics: same, pendingMetricsClear: false))
        // 停車但心率 +12：提前送
        XCTAssertEqual(TeamPositionUploadDecision.decide(
            fromNewLocation: false, lastUpload: last, fixCoord: taipei101, fixAt: t0,
            speedKmh: 0, now: t0.addingTimeInterval(3), maxFixAge: 120,
            lastSentMetrics: same, currentMetrics: TeamSharedMetrics(hrBpm: 152, powerW: nil),
            pendingMetricsClear: false), .metricsChanged)
        // tick 觸發但最後定位過舊：不送
        XCTAssertNil(TeamPositionUploadDecision.decide(
            fromNewLocation: false, lastUpload: last, fixCoord: taipei101, fixAt: t0,
            speedKmh: 0, now: t0.addingTimeInterval(121), maxFixAge: 120,
            lastSentMetrics: same, currentMetrics: TeamSharedMetrics(hrBpm: 152, powerW: nil),
            pendingMetricsClear: false))
        // 首筆：一般節流必送
        XCTAssertEqual(TeamPositionUploadDecision.decide(
            fromNewLocation: true, lastUpload: nil, fixCoord: taipei101, fixAt: t0,
            speedKmh: 10, now: t0, maxFixAge: 120,
            lastSentMetrics: nil, currentMetrics: same, pendingMetricsClear: false), .regular)
    }

    // MARK: - 心率 / 功率分享：過期判定

    func test_freshness_staleBoundaryIsStrictlyOver30Seconds() {
        XCTAssertFalse(TeamMetricsFreshness.isStale(updatedAt: t0, now: t0.addingTimeInterval(30)), "恰 30 秒仍新鮮")
        XCTAssertTrue(TeamMetricsFreshness.isStale(updatedAt: t0, now: t0.addingTimeInterval(30.001)))
        XCTAssertFalse(TeamMetricsFreshness.isStale(updatedAt: t0, now: t0.addingTimeInterval(-5)), "對方時鐘較快：不算過期")
        XCTAssertTrue(TeamMetricsFreshness.isStale(updatedAt: nil, now: t0), "無時間戳視為過期")
    }

    func test_freshness_ageAndValueTexts() {
        XCTAssertEqual(TeamMetricsFreshness.ageText(updatedAt: t0, now: t0.addingTimeInterval(45)), "45 秒前")
        XCTAssertEqual(TeamMetricsFreshness.ageText(updatedAt: t0, now: t0.addingTimeInterval(125)), "2 分鐘前")
        XCTAssertEqual(TeamMetricsFreshness.ageText(updatedAt: t0, now: t0.addingTimeInterval(-3)), "0 秒前")
        XCTAssertNil(TeamMetricsFreshness.ageText(updatedAt: nil, now: t0))
        XCTAssertEqual(TeamMetricsFreshness.heartRateText(nil), "—")
        XCTAssertEqual(TeamMetricsFreshness.powerText(nil), "—")
        XCTAssertEqual(TeamMetricsFreshness.powerText(0), "0 W")
        XCTAssertEqual(TeamMetricsFreshness.heartRateText(142), "142")
    }

    // MARK: - 心率 / 功率分享：未 migration 降級

    func test_supabaseError_missingPositionMetricsColumnDetection() {
        let pgrst = #"{"code":"PGRST204","details":null,"hint":null,"message":"Could not find the 'hr_bpm' column of 'positions' in the schema cache"}"#
        let undefined = #"{"code":"42703","details":null,"hint":null,"message":"column \"power_w\" of relation \"positions\" does not exist"}"#
        let cacheOnly = #"{"code":"PGRST204","message":"Could not find a column in the schema cache"}"#
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: pgrst).isMissingPositionMetricsColumn)
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: undefined).isMissingPositionMetricsColumn)
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: cacheOnly).isMissingPositionMetricsColumn)
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: #"column "hr_bpm" does not exist"#).isMissingPositionMetricsColumn,
                      "無錯誤碼但訊息明確")
    }

    func test_supabaseError_missingPositionMetricsColumn_rejectsOtherErrors() {
        let check = #"{"code":"23514","message":"new row for relation \"positions\" violates check constraint \"positions_hr_bpm_check\""}"#
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: check).isMissingPositionMetricsColumn,
                       "check constraint 違規不是缺欄位，降級無法修復")
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: "invalid input syntax").isMissingPositionMetricsColumn)
        XCTAssertFalse(TeamSupabaseError.http(status: 500, body: #"{"code":"42703","message":"hr_bpm"}"#).isMissingPositionMetricsColumn)
        XCTAssertFalse(TeamSupabaseError.http(status: 401, body: "").isMissingPositionMetricsColumn)
        XCTAssertFalse(TeamSupabaseError.network("offline").isMissingPositionMetricsColumn)
        XCTAssertFalse(TeamSupabaseError.decode("x").isMissingPositionMetricsColumn)
    }

    func test_supabaseError_missingPositionMetricsColumn_rejectsOtherNamedColumns() {
        let speed = #"{"code":"PGRST204","details":null,"hint":null,"message":"Could not find the 'speed_kmh' column of 'positions' in the schema cache"}"#
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: speed).isMissingPositionMetricsColumn,
                       "點名其他欄位的 schema cache 錯誤：降級 payload 仍含該欄位，不可判定為缺 hr_bpm / power_w")
        let heading = #"{"code":"42703","message":"column \"heading\" of relation \"positions\" does not exist"}"#
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: heading).isMissingPositionMetricsColumn)
        XCTAssertFalse(TeamSupabaseError.http(status: 400, body: speed).namesPositionMetricsColumn)
        let hr = #"{"code":"PGRST204","message":"Could not find the 'hr_bpm' column of 'positions' in the schema cache"}"#
        XCTAssertTrue(TeamSupabaseError.http(status: 400, body: hr).namesPositionMetricsColumn)
        XCTAssertEqual(TeamSupabaseError.namedColumns(in: speed.lowercased()), ["speed_kmh"])
        XCTAssertEqual(TeamSupabaseError.namedColumns(in: heading.lowercased()), ["heading"])
        XCTAssertEqual(TeamSupabaseError.namedColumns(in: "could not find a column in the schema cache"), [])
    }

    // MARK: - 心率 / 功率分享：隱私開關

    @MainActor
    func test_controller_shareMetricsDefaultsOnAndPersists() {
        let d = makeDefaults()
        let c1 = TeamTrackingController(defaults: d)
        XCTAssertTrue(c1.shareMetrics, "預設分享")
        XCTAssertFalse(c1.metricsServerUnsupported)
        XCTAssertEqual(c1.selfMetricsState, .notSentYet)
        c1.shareMetrics = false
        XCTAssertEqual(d.object(forKey: TeamTrackingController.shareMetricsKey) as? Bool, false)
        XCTAssertEqual(c1.selfMetricsState, .disabledByUser)
        let c2 = TeamTrackingController(defaults: d)
        XCTAssertFalse(c2.shareMetrics, "重開 App 沿用關閉設定")
        c2.shareMetrics = true
        XCTAssertTrue(TeamTrackingController(defaults: d).shareMetrics)
    }
}

// MARK: - 心率 / 功率未 migration 降級：以 URLProtocol stub 實測上傳流程

/// 依序回應預先排好的 stub，並記錄每個請求（含 body）。佇列用完時回網路錯誤，讓「多送的請求」在計數斷言上現形。
final class TeamStubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int = 201
        var body: String = ""
        var networkError: URLError.Code? = nil
        /// 非阻塞延遲回應：此請求的回應等 hold 被 signal（上限 5 秒）才送出。
        /// 與 onRequest 內 wait 不同，不卡住 URLProtocol 執行緒，其他請求可在等待期間照常完成（測晚到回應用）。
        var hold: DispatchSemaphore? = nil
    }

    /// held 請求的實例狀態：startLoading / stopLoading / deliverHeldStub 可能在不同執行緒，以 stateLock 保護
    private let stateLock = NSLock()
    private var heldStub: Stub?
    private var heldSemaphore: DispatchSemaphore?
    private var isStopped = false

    private static let lock = NSLock()
    private static var queue: [Stub] = []
    private static var recorded: [(request: URLRequest, body: Data)] = []
    /// 收到第 n 個請求（0 起算）時、回應之前呼叫（測取消用）
    private static var hook: ((Int) -> Void)?

    static func reset(_ stubs: [Stub] = [], onRequest: ((Int) -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        queue = stubs
        recorded = []
        hook = onRequest
    }

    static var requests: [(request: URLRequest, body: Data)] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TeamStubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.bodyData(of: request)
        Self.lock.lock()
        let index = Self.recorded.count
        Self.recorded.append((request, body))
        let stub: Stub? = Self.queue.isEmpty ? nil : Self.queue.removeFirst()
        let onRequest = Self.hook
        Self.lock.unlock()
        onRequest?(index)

        guard let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if let hold = stub.hold {
            // 已被 stopLoading（取消）：不掛起、不回呼 client
            stateLock.lock()
            if isStopped { stateLock.unlock(); return }
            heldStub = stub
            heldSemaphore = hold
            stateLock.unlock()
            // client 回呼須在 startLoading 的執行緒 / run loop mode 上送出；
            // 一律含 .default，目前 mode 不同時再加上（避免目前 mode 不再執行時回呼永不送達）
            let thread = Thread.current
            var modes = [RunLoop.Mode.default.rawValue]
            if let current = RunLoop.current.currentMode?.rawValue, current != RunLoop.Mode.default.rawValue {
                modes.append(current)
            }
            DispatchQueue.global().async { [self] in
                _ = hold.wait(timeout: .now() + 5)
                stateLock.lock()
                let stopped = isStopped
                stateLock.unlock()
                guard !stopped else { return }   // 已取消：不排程回呼
                perform(#selector(deliverHeldStub), on: thread, with: nil, waitUntilDone: false, modes: modes)
            }
            return
        }
        deliver(stub)
    }

    @objc private func deliverHeldStub() {
        stateLock.lock()
        guard !isStopped, let stub = heldStub else { stateLock.unlock(); return }
        heldStub = nil
        heldSemaphore = nil
        stateLock.unlock()
        deliver(stub)
    }

    private func deliver(_ stub: Stub) {
        if let code = stub.networkError {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// 取消：清掉 held 回應並標記停止（之後不再回呼 client），並 signal 解除等待中的背景執行緒，
    /// 不讓它與 self 滯留到 5 秒逾時。
    /// signal 只在仍有 held 時送一次（送後即清 heldSemaphore），重複 stopLoading 不會再 signal。
    /// 測試端 defer 也可能 signal 同一 semaphore，使計數 > 0 殘留；hold 為單一 stub 專用、
    /// 每個測試各自建立，殘留計數不會影響其他等待者。
    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        heldStub = nil
        let hold = heldSemaphore
        heldSemaphore = nil
        stateLock.unlock()
        hold?.signal()
    }

    /// URLSession 交給 URLProtocol 時 httpBody 常轉成 stream
    private static func bodyData(of request: URLRequest) -> Data {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

final class TeamPositionDegradeTests: XCTestCase {

    private let taipei101 = TeamCoordinate(lat: 25.0340, lng: 121.5645)
    private let taipeiMainStation = TeamCoordinate(lat: 25.0478, lng: 121.5170)
    private let config = TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                 anonKey: "sb_publishable_unit_test_key_000000")!

    private let missingHR = TeamStubURLProtocol.Stub(
        status: 400,
        body: #"{"code":"PGRST204","details":null,"hint":null,"message":"Could not find the 'hr_bpm' column of 'positions' in the schema cache"}"#)
    private let missingUnnamed = TeamStubURLProtocol.Stub(
        status: 400, body: #"{"code":"PGRST204","message":"Could not find a column in the schema cache"}"#)
    private let missingSpeed = TeamStubURLProtocol.Stub(
        status: 400,
        body: #"{"code":"PGRST204","message":"Could not find the 'speed_kmh' column of 'positions' in the schema cache"}"#)
    private let ok = TeamStubURLProtocol.Stub(status: 201)
    private let offline = TeamStubURLProtocol.Stub(networkError: .notConnectedToInternet)

    override func setUp() {
        super.setUp()
        TeamStubURLProtocol.reset()
    }

    override func tearDown() {
        TeamStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "TeamPositionDegradeTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func position(hr: Int? = 150, power: Int? = 220) -> TeamPosition {
        TeamPosition(teamId: "T1", deviceId: "D1", nickname: "小明", lat: taipei101.lat, lng: taipei101.lng,
                     speedKmh: 12, heading: 90, updatedAt: Date(), hrBpm: hr, powerW: power)
    }

    private func json(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    private func assertLegacyBody(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        let keys = Set(json(data).keys)
        XCTAssertFalse(keys.isEmpty, "body 應為 JSON 物件", file: file, line: line)
        XCTAssertFalse(keys.contains("hr_bpm"), "降級 payload 不可含 hr_bpm", file: file, line: line)
        XCTAssertFalse(keys.contains("power_w"), "降級 payload 不可含 power_w", file: file, line: line)
        XCTAssertTrue(keys.contains("lat") && keys.contains("lng"), "位置照送", file: file, line: line)
    }

    // MARK: TeamPositionUploader（真實 TeamSupabaseClient + stub session）

    func test_uploader_missingColumn_resendsLegacyOnceAndSucceeds() async throws {
        TeamStubURLProtocol.reset([missingHR, ok])
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        let outcome = try await TeamPositionUploader.upload(position(), includeMetrics: true, client: client)
        XCTAssertEqual(outcome, TeamPositionUploader.Outcome(includedMetrics: false, detectedServerUnsupported: true))

        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2, "失敗一次 → 立即重送一次")
        for r in reqs {
            XCTAssertEqual(r.request.httpMethod, "POST")
            XCTAssertEqual(r.request.url?.path, "/rest/v1/positions")
        }
        XCTAssertEqual(json(reqs[0].body)["hr_bpm"] as? Int, 150, "第一次帶新欄位")
        assertLegacyBody(reqs[1].body)
    }

    func test_uploader_resendAlsoFails_throwsWithoutFurtherRetry() async {
        TeamStubURLProtocol.reset([missingHR, offline, ok, ok])
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        do {
            _ = try await TeamPositionUploader.upload(position(), includeMetrics: true, client: client)
            XCTFail("重送失敗應拋錯")
        } catch let e as TeamPositionUploader.DegradedResendError {
            XCTAssertTrue(e.serverUnsupportedConfirmed, "第一次錯誤已點名 hr_bpm：即使重送斷網仍確認降級")
            if case .network(_)? = e.underlying as? TeamSupabaseError {} else {
                XCTFail("重送錯誤應為網路錯誤：\(e.underlying)")
            }
        } catch {
            XCTFail("非預期錯誤：\(error)")
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2, "只重送一次，不無限重試")
    }

    func test_uploader_unnamedSchemaCacheThenResendFails_isNotConfirmed() async {
        TeamStubURLProtocol.reset([missingUnnamed, offline])
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        do {
            _ = try await TeamPositionUploader.upload(position(), includeMetrics: true, client: client)
            XCTFail("重送失敗應拋錯")
        } catch let e as TeamPositionUploader.DegradedResendError {
            XCTAssertFalse(e.serverUnsupportedConfirmed, "未點名欄位且重送未成功：不可鎖死降級")
        } catch {
            XCTFail("非預期錯誤：\(error)")
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
    }

    func test_uploader_otherColumnMissing_doesNotResend() async {
        TeamStubURLProtocol.reset([missingSpeed, ok])
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        do {
            _ = try await TeamPositionUploader.upload(position(), includeMetrics: true, client: client)
            XCTFail("應拋出原始錯誤")
        } catch let e as TeamSupabaseError {
            XCTAssertEqual(e, TeamSupabaseError.http(status: 400, body: missingSpeed.body))
        } catch {
            XCTFail("非預期錯誤：\(error)")
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "缺的是其他欄位：降級救不了，不重送")
    }

    func test_uploader_legacyMode_sendsSingleLegacyRequest() async throws {
        TeamStubURLProtocol.reset([ok])
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        let outcome = try await TeamPositionUploader.upload(position(), includeMetrics: false, client: client)
        XCTAssertEqual(outcome, TeamPositionUploader.Outcome(includedMetrics: false, detectedServerUnsupported: false))
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        assertLegacyBody(TeamStubURLProtocol.requests[0].body)
    }

    /// 第一個請求送出、回應 400 之前取消（模擬停止共享 / 離隊）：不可再送降級重送
    @MainActor
    func test_uploader_cancelledDuringFirstRequest_doesNotResend() async {
        final class Box: @unchecked Sendable { var task: Task<Error?, Never>? }
        let box = Box()
        TeamStubURLProtocol.reset([missingHR, ok], onRequest: { index in
            if index == 0 { box.task?.cancel() }
        })
        let client = TeamSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
        let p = position()
        // @MainActor：Task 本體要等本函式 await 才開始，box.task 一定先賦值
        box.task = Task { () -> Error? in
            do {
                _ = try await TeamPositionUploader.upload(p, includeMetrics: true, client: client)
                return nil
            } catch {
                return error
            }
        }
        let error = await box.task?.value
        XCTAssertTrue(error is CancellationError, "取消一律拋 CancellationError，實際：\(String(describing: error))")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "取消後不可再送降級重送")
    }

    // MARK: 控制器（真實上傳路徑，跳過 BLE / Realtime / 定位）

    @MainActor
    private func makeSharingController() -> TeamTrackingController {
        let c = TeamTrackingController(defaults: makeDefaults())
        c.metricsProvider = { TeamSensorReading(heartRateBpm: 150, powerWatts: 220) }
        c.enterSharingForTesting(teamId: "T1", config: config, session: TeamStubURLProtocol.makeSession())
        return c
    }

    @MainActor
    func test_controller_successfulUpload_showsOnlyConfirmedMetrics() async {
        TeamStubURLProtocol.reset([ok])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        XCTAssertTrue(c.isUploadInFlightForTesting)
        XCTAssertNotNil(c.positions[c.deviceId], "位置樂觀更新")
        XCTAssertNil(c.positions[c.deviceId]?.hrBpm, "未確認的心率不可先寫入")
        XCTAssertNil(c.positions[c.deviceId]?.powerW)
        await c.waitForUploadsForTesting()
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        XCTAssertEqual(c.positions[c.deviceId]?.hrBpm, 150, "成功後才換成送出的值")
        XCTAssertEqual(c.positions[c.deviceId]?.powerW, 220)
        XCTAssertEqual(c.lastSentMetrics, TeamSharedMetrics(hrBpm: 150, powerW: 220))
    }

    @MainActor
    func test_controller_firstMissingColumn_degradesThenSendsLegacyDirectly() async {
        TeamStubURLProtocol.reset([missingHR, ok, ok])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        await c.waitForUploadsForTesting()

        var reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2, "400 → 立即以舊 payload 重送")
        XCTAssertTrue(json(reqs[0].body).keys.contains("hr_bpm"))
        assertLegacyBody(reqs[1].body)
        XCTAssertTrue(c.metricsServerUnsupported, "重送成功後記住降級")
        XCTAssertEqual(c.selfMetricsState, .serverUnsupported)
        XCTAssertNil(c.positions[c.deviceId]?.hrBpm, "降級後自己不顯示伺服器沒有的數值")
        XCTAssertNil(c.positions[c.deviceId]?.powerW)
        XCTAssertEqual(c.statusMessage, TeamTrackingController.metricsUnsupportedMessage)

        // 之後的上傳：直接送舊 payload，不再先失敗一次
        c.resetUploadThrottleForTesting()
        c.feedLocationForTesting(taipeiMainStation, speedKmh: 10)
        await c.waitForUploadsForTesting()
        reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 3, "只多一個請求")
        assertLegacyBody(reqs[2].body)
    }

    @MainActor
    func test_controller_degradedResendFails_noRetryLoopAndNoStaleBadge() async {
        TeamStubURLProtocol.reset([missingHR, offline, ok, ok])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        await c.waitForUploadsForTesting()

        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2, "重送失敗不再重試")
        XCTAssertFalse(c.isUploadInFlightForTesting)
        XCTAssertTrue(c.metricsServerUnsupported, "第一次錯誤明確點名 hr_bpm：重送斷網仍記住降級")
        XCTAssertNil(c.positions[c.deviceId]?.hrBpm, "失敗時不可殘留未確認的心率徽章")
        XCTAssertNil(c.positions[c.deviceId]?.powerW)
        XCTAssertNil(c.lastSentAt, "沒有成功送出")
        XCTAssertTrue(c.statusMessage?.contains("位置上傳失敗") == true)

        // 失敗退避期間：新定位不送
        c.feedLocationForTesting(taipeiMainStation, speedKmh: 10)
        XCTAssertFalse(c.isUploadInFlightForTesting, "退避期間不重試")
        await c.waitForUploadsForTesting()
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
    }

    @MainActor
    func test_controller_unnamedSchemaCacheResendFails_doesNotLockDegrade() async {
        TeamStubURLProtocol.reset([missingUnnamed, offline])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        await c.waitForUploadsForTesting()
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
        XCTAssertFalse(c.metricsServerUnsupported, "重送未成功且訊息未點名：不可鎖死降級")
        XCTAssertNil(c.positions[c.deviceId]?.hrBpm)
    }

    @MainActor
    func test_controller_afterDegrade_privacyOffSendsNoClearRequest() async {
        TeamStubURLProtocol.reset([missingHR, ok])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        await c.waitForUploadsForTesting()
        XCTAssertTrue(c.metricsServerUnsupported)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)

        c.shareMetrics = false
        XCTAssertFalse(c.isUploadInFlightForTesting, "伺服器沒有這兩欄：不為清除發請求")
        await c.waitForUploadsForTesting()
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
    }

    @MainActor
    func test_controller_privacyOffDuringUpload_sendsClearRightAfter() async {
        TeamStubURLProtocol.reset([ok, ok])
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        XCTAssertTrue(c.isUploadInFlightForTesting)
        c.shareMetrics = false  // 上傳中關閉：當下不能送，需在上一筆結束後立即補送
        await c.waitForUploadsForTesting()

        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2, "上一筆結束後立即補送清除（不等 tick）")
        XCTAssertEqual(json(reqs[0].body)["hr_bpm"] as? Int, 150, "第一筆是關閉前組成的")
        let clear = json(reqs[1].body)
        XCTAssertTrue(clear["hr_bpm"] is NSNull, "清除筆送 null 覆寫舊值")
        XCTAssertTrue(clear["power_w"] is NSNull)
        XCTAssertEqual(c.lastSentMetrics, .empty)
        XCTAssertEqual(c.selfMetricsState, .disabledByUser)
        XCTAssertFalse(c.isUploadInFlightForTesting)
    }

    @MainActor
    func test_controller_leaveTeamResetsMetricsServerUnsupported() async {
        TeamStubURLProtocol.reset([missingHR, ok, ok, ok])  // 降級 2 筆 + 離隊 DELETE 2 筆
        let c = makeSharingController()
        c.feedLocationForTesting(taipei101, speedKmh: 10)
        await c.waitForUploadsForTesting()
        XCTAssertTrue(c.metricsServerUnsupported)
        await c.leaveTeam()
        XCTAssertFalse(c.isInTeam)
        XCTAssertFalse(c.metricsServerUnsupported, "離隊後下次車隊重新嘗試帶心率 / 功率")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 4)
    }
}
