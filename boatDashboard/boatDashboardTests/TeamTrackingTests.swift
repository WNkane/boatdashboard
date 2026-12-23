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
        XCTAssertEqual(loaded?.config.host, "xhliuxjhtiikrwfgxlpu.supabase.co")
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
}
