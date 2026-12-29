import XCTest
import CoreGraphics
@testable import boatDashboard

// MARK: - 約騎：純邏輯（團碼 / payload / 強度 / 狀態機 / 表單 / 爬升 / JSON / 錯誤分類）

final class GroupRideTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 3600

    private func iso(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = s.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return f.date(from: s)!
    }

    private func ride(id: String = "R1", code: String = "ABC234", startAt: Date? = nil,
                      leader: String = "DEV-LEADER", status: GroupRideStatus = .open) -> GroupRide {
        GroupRide(id: id, code: code, title: "團 \(id)", startAt: startAt, leaderDeviceId: leader, status: status)
    }

    private func signup(_ device: String, status: RideSignupStatus = .registered,
                        createdAt: Date? = nil, rideId: String = "R1") -> RideSignup {
        RideSignup(rideId: rideId, deviceId: device, nickname: "暱稱\(device)", status: status, createdAt: createdAt)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - 團碼

    func test_code_alphabet_excludesConfusableCharacters() {
        XCTAssertEqual(GroupRideCode.alphabetString, "ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        XCTAssertEqual(GroupRideCode.alphabet.count, 31)
        for c in "ILO01" {
            XCTAssertFalse(GroupRideCode.alphabet.contains(c), "\(c) 不可出現在字元集")
        }
        XCTAssertEqual(Set(GroupRideCode.alphabet).count, 31, "字元集不可重複")
    }

    func test_code_generate_usesInjectedIndices() {
        var i = 0
        let code = GroupRideCode.generate { _ in defer { i += 1 }; return i }
        XCTAssertEqual(code, "ABCDEF")
        XCTAssertEqual(GroupRideCode.generate { _ in 30 }, "999999")
        XCTAssertEqual(GroupRideCode.generate { n in n - 1 }, "999999", "randomIndex 收到字元集大小")
    }

    func test_code_generate_outOfRangeIndexWrapsSafely() {
        XCTAssertEqual(GroupRideCode.generate { _ in 31 }, "AAAAAA", "31 % 31 = 0")
        XCTAssertEqual(GroupRideCode.generate { _ in -1 }, "BBBBBB", "|-1| % 31 = 1")
        XCTAssertTrue(GroupRideCode.isValid(GroupRideCode.generate { _ in Int.min }))
        XCTAssertTrue(GroupRideCode.isValid(GroupRideCode.generate { _ in Int.max }))
    }

    func test_code_generate_defaultRandomAlwaysValid() {
        for _ in 0..<300 {
            let c = GroupRideCode.generate()
            XCTAssertTrue(GroupRideCode.isValid(c), c)
        }
    }

    func test_code_isValid() {
        XCTAssertTrue(GroupRideCode.isValid("ABC234"))
        XCTAssertTrue(GroupRideCode.isValid("ZZ9988"))
        XCTAssertFalse(GroupRideCode.isValid("abc234"), "小寫需先正規化")
        for bad in ["ABCI23", "ABCL23", "ABCO23", "ABC023", "ABC123"] {
            XCTAssertFalse(GroupRideCode.isValid(bad), "\(bad) 含易混淆字元")
        }
        XCTAssertFalse(GroupRideCode.isValid("ABC23"))
        XCTAssertFalse(GroupRideCode.isValid("ABC2345"))
        XCTAssertFalse(GroupRideCode.isValid(""))
        XCTAssertFalse(GroupRideCode.isValid("ABC 23"))
        XCTAssertFalse(GroupRideCode.isValid("ＡBC234"), "全形字母不合法")
    }

    func test_code_normalized_trimsWhitespaceAndUppercases() {
        XCTAssertEqual(GroupRideCode.normalized(" ab c23x\n"), "ABC23X")
        XCTAssertEqual(GroupRideCode.normalized("\tabc234 "), "ABC234")
        XCTAssertTrue(GroupRideCode.isValid(GroupRideCode.normalized(" abc234\n")))
        XCTAssertFalse(GroupRideCode.isValid(GroupRideCode.normalized("abc 12 3")), "正規化後仍含 1")
    }

    // MARK: - Payload 組裝

    func test_link_build_rideCheckinLanding() {
        XCTAssertEqual(GroupRideLink.rideURL(code: "ABC234")?.absoluteString, "bonkfree://ride/ABC234")
        XCTAssertEqual(GroupRideLink.checkinURL(code: "ABC234", deviceId: "DEV-1")?.absoluteString,
                       "bonkfree://checkin/ABC234/DEV-1")
        XCTAssertEqual(GroupRideLink.landingURL(code: "ABC234")?.absoluteString,
                       "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234")
        XCTAssertEqual(GroupRideLink.ride(code: "ABC234").url, GroupRideLink.rideURL(code: "ABC234"))
        XCTAssertEqual(GroupRideLink.checkin(code: "ABC234", deviceId: "DEV-1").url,
                       GroupRideLink.checkinURL(code: "ABC234", deviceId: "DEV-1"))
    }

    func test_link_build_invalidInputReturnsNil() {
        XCTAssertNil(GroupRideLink.rideURL(code: "abc234"))
        XCTAssertNil(GroupRideLink.rideURL(code: "ABC12"))
        XCTAssertNil(GroupRideLink.landingURL(code: "ABCO23"))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC123", deviceId: "DEV-1"))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: ""))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: "a b"))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: "a/b"))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: "a?b"))
        XCTAssertNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: String(repeating: "x", count: 65)))
        XCTAssertNotNil(GroupRideLink.checkinURL(code: "ABC234", deviceId: String(repeating: "x", count: 64)))
    }

    // MARK: - Payload 解析

    func test_link_parse_validPayloads() {
        XCTAssertEqual(GroupRideLink.parse("bonkfree://ride/ABC234"), .ride(code: "ABC234"))
        XCTAssertEqual(GroupRideLink.parse("  bonkfree://ride/abc234\n"), .ride(code: "ABC234"), "團碼正規化")
        XCTAssertEqual(GroupRideLink.parse("BONKFREE://RIDE/ABC234"), .ride(code: "ABC234"))
        let uuid = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        XCTAssertEqual(GroupRideLink.parse("bonkfree://checkin/ABC234/\(uuid)"),
                       .checkin(code: "ABC234", deviceId: uuid))
        XCTAssertEqual(GroupRideLink.parse("https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=abc234"),
                       .ride(code: "ABC234"))
        XCTAssertEqual(GroupRideLink.parse("https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride/?code=ABC234"),
                       .ride(code: "ABC234"), "容忍尾端斜線")
    }

    func test_link_roundTrip_buildThenParse() throws {
        let ride = try XCTUnwrap(GroupRideLink.rideURL(code: "XYZ789"))
        XCTAssertEqual(GroupRideLink.parse(url: ride), .ride(code: "XYZ789"))
        let landing = try XCTUnwrap(GroupRideLink.landingURL(code: "XYZ789"))
        XCTAssertEqual(GroupRideLink.parse(url: landing), .ride(code: "XYZ789"))
        // 非 ASCII device_id 經 percent-encoding 後仍可還原
        let checkin = try XCTUnwrap(GroupRideLink.checkinURL(code: "XYZ789", deviceId: "裝置-1"))
        XCTAssertEqual(GroupRideLink.parse(url: checkin), .checkin(code: "XYZ789", deviceId: "裝置-1"))
    }

    func test_link_parse_invalidPayloadsReturnNilWithoutCrash() {
        let bad = [
            "", "   ", "not a url", "bonkfree://", "bonkfree://ride", "bonkfree://ride/",
            "bonkfree://ride/ABC234/extra", "bonkfree://ride/ABCI23", "bonkfree://ride/ABC23",
            "bonkfree://checkin/ABC234", "bonkfree://checkin/ABC234/a/b", "bonkfree://checkin/ABC234/a%2Fb",
            "bonkfree://checkin/ABC123/DEV-1", "bonkfree://other/ABC234", "bonkfree://ride/%E0%A4%A",
            "otherapp://ride/ABC234",
            "http://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234",
            "https://evil.example.com/functions/v1/ride?code=ABC234",
            "https://bvzbquogprcfkidvthti.supabase.co:8443/functions/v1/ride?code=ABC234",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/other?code=ABC234",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234&code=XYZ789",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC1O0",
        ]
        for s in bad {
            XCTAssertNil(GroupRideLink.parse(s), "應拒絕：\(s)")
        }
    }

    func test_link_parse_rejectsEmptySegmentsPortAndCredentials() {
        let bad = [
            // 空段 / 多斜線
            "bonkfree://ride//ABC234", "bonkfree://ride/ABC234//", "bonkfree://ride///",
            "bonkfree://checkin/ABC234//DEV-1", "bonkfree://checkin//ABC234/DEV-1", "bonkfree://checkin/ABC234/DEV-1//",
            // port / user / password
            "bonkfree://ride:80/ABC234", "bonkfree://user@ride/ABC234", "bonkfree://user:pw@ride/ABC234",
            "bonkfree://u@checkin/ABC234/DEV-1",
            "https://user@bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234",
            "https://user:pw@bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride//?code=ABC234",
        ]
        for s in bad {
            XCTAssertNil(GroupRideLink.parse(s), "應拒絕：\(s)")
        }
        XCTAssertEqual(GroupRideLink.parse("bonkfree://ride/ABC234/"), .ride(code: "ABC234"), "容忍單一尾端斜線")
        XCTAssertEqual(GroupRideLink.parse("bonkfree://checkin/ABC234/DEV-1/"),
                       .checkin(code: "ABC234", deviceId: "DEV-1"))
    }

    func test_link_parse_codeInURLDoesNotStripEmbeddedWhitespace() {
        let bad = [
            "bonkfree://ride/AB%20C234", "bonkfree://ride/AB C234", "bonkfree://ride/ABC234%0A",
            "bonkfree://ride/%20ABC234", "bonkfree://ride/AB%09C234", "bonkfree://checkin/AB%20C234/DEV-1",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=AB%0AC234",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=AB%20C234",
            "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=%20ABC234",
            // 非 ASCII 大寫展開（ß → SS）不可湊成合法團碼
            "bonkfree://ride/ABCD%C3%9F",
        ]
        for s in bad {
            XCTAssertNil(GroupRideLink.parse(s), "應拒絕：\(s)")
        }
        XCTAssertEqual(GroupRideLink.linkCode("abc234"), "ABC234", "ASCII 小寫仍容忍")
        XCTAssertNil(GroupRideLink.linkCode("ABCDß"))
        XCTAssertNil(GroupRideLink.linkCode("AB C234"))
        XCTAssertEqual(GroupRideCode.normalized("AB C234"), "ABC234", "手動輸入仍容忍空白（與 URL 規則分開）")
    }

    func test_link_pathSegments() {
        XCTAssertEqual(GroupRideLink.pathSegments("/ABC234"), ["ABC234"])
        XCTAssertEqual(GroupRideLink.pathSegments("/ABC234/"), ["ABC234"])
        XCTAssertEqual(GroupRideLink.pathSegments("/A/B"), ["A", "B"])
        XCTAssertEqual(GroupRideLink.pathSegments("/a%2Fb"), ["a/b"], "%2F 不當分段")
        XCTAssertNil(GroupRideLink.pathSegments(""))
        XCTAssertNil(GroupRideLink.pathSegments("/"))
        XCTAssertNil(GroupRideLink.pathSegments("//ABC234"))
        XCTAssertNil(GroupRideLink.pathSegments("/ABC234//"))
        XCTAssertNil(GroupRideLink.pathSegments("ABC234"), "無前導斜線")
        XCTAssertNil(GroupRideLink.pathSegments("/%E0%A4%A"), "無法解碼")
    }

    // MARK: - 強度

    func test_intensity_namesAndSummaries() {
        XCTAssertEqual(GroupRideIntensity.allCases.map(\.rawValue), ["leisure", "steady", "hard", "race"])
        XCTAssertEqual(GroupRideIntensity.allCases.map(\.displayName), ["休閒", "穩定", "強力", "競速"])
        let summaries = GroupRideIntensity.allCases.map(\.summary)
        XCTAssertTrue(summaries.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(Set(summaries).count, 4, "每級說明不同")
    }

    func test_intensity_parse_toleratesCaseWhitespaceAndUnknown() {
        XCTAssertEqual(GroupRideIntensity.parse("HARD "), .hard)
        XCTAssertEqual(GroupRideIntensity.parse("race"), .race)
        XCTAssertEqual(GroupRideIntensity.parse("insane"), .steady)
        XCTAssertEqual(GroupRideIntensity.parse(""), .steady)
        XCTAssertEqual(GroupRideIntensity.parse(nil), .steady)
    }

    func test_status_parse_knownAndUnknown() {
        XCTAssertEqual(GroupRideStatus(raw: "open"), .open)
        XCTAssertEqual(GroupRideStatus(raw: " OPEN "), .open)
        XCTAssertEqual(GroupRideStatus(raw: "departed"), .departed)
        XCTAssertEqual(GroupRideStatus(raw: "finished"), .finished)
        XCTAssertEqual(GroupRideStatus(raw: "cancelled"), .cancelled)
        XCTAssertEqual(GroupRideStatus(raw: "paused"), .unknown("paused"), "未知值保留原字串，不 fallback 成 open")
        XCTAssertEqual(GroupRideStatus(raw: nil), .unknown(""))
        XCTAssertEqual(GroupRideStatus(raw: "paused").displayName, "狀態未知")
        XCTAssertEqual(GroupRideStatus(raw: "paused").rawValue, "paused")
        XCTAssertEqual(RideSignupStatus(raw: "registered"), .registered)
        XCTAssertEqual(RideSignupStatus(raw: "cancelled"), .cancelled)
        XCTAssertEqual(RideSignupStatus(raw: "waitlist"), .unknown("waitlist"))
    }

    // MARK: - 狀態機

    func test_policy_canSignUp_byRideStatusAndMySignup() {
        XCTAssertTrue(GroupRidePolicy.canSignUp(status: .open, mySignup: nil))
        XCTAssertFalse(GroupRidePolicy.canSignUp(status: .open, mySignup: signup("ME")))
        XCTAssertTrue(GroupRidePolicy.canSignUp(status: .open, mySignup: signup("ME", status: .cancelled)),
                      "已取消可重新報名")
        XCTAssertFalse(GroupRidePolicy.canSignUp(status: .open, mySignup: signup("ME", status: .unknown("x"))),
                       "未知報名狀態不可覆寫")
        for s in [GroupRideStatus.departed, .finished, .cancelled, .unknown("paused")] {
            XCTAssertFalse(GroupRidePolicy.canSignUp(status: s, mySignup: nil), "\(s)")
            XCTAssertFalse(GroupRidePolicy.canSignUp(status: s, mySignup: signup("ME", status: .cancelled)), "\(s)")
        }
    }

    func test_policy_canCancel_leaderCannotCancelOwnSignup() {
        let mine = signup("ME")
        XCTAssertTrue(GroupRidePolicy.canCancelSignup(status: .open, mySignup: mine, isLeader: false))
        XCTAssertFalse(GroupRidePolicy.canCancelSignup(status: .open, mySignup: mine, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canCancelSignup(status: .open, mySignup: nil, isLeader: false))
        XCTAssertFalse(GroupRidePolicy.canCancelSignup(status: .open, mySignup: signup("ME", status: .cancelled),
                                                       isLeader: false))
        for s in [GroupRideStatus.departed, .finished, .cancelled, .unknown("paused")] {
            XCTAssertFalse(GroupRidePolicy.canCancelSignup(status: s, mySignup: mine, isLeader: false), "\(s)")
        }
    }

    func test_policy_signupAction() {
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: nil, isLeader: false), .signUp)
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: signup("ME"), isLeader: false), .cancel)
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: signup("ME"), isLeader: true),
                       .leaderLocked)
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: signup("ME", status: .cancelled),
                                                    isLeader: false), .signUp)
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: nil, isLeader: true), .signUp,
                       "團長自動報名失敗時可在詳情頁重試報名")
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .open, mySignup: signup("ME", status: .unknown("x")),
                                                    isLeader: false), .closed(registered: false))
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .departed, mySignup: signup("ME"), isLeader: false),
                       .closed(registered: true))
        XCTAssertEqual(GroupRidePolicy.signupAction(status: .unknown("paused"), mySignup: nil, isLeader: false),
                       .closed(registered: false))
    }

    func test_policy_checkInAndDepart_reserved() {
        XCTAssertTrue(GroupRidePolicy.canCheckIn(status: .open, isLeader: true))
        XCTAssertTrue(GroupRidePolicy.canCheckIn(status: .departed, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canCheckIn(status: .finished, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canCheckIn(status: .cancelled, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canCheckIn(status: .unknown("x"), isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canCheckIn(status: .open, isLeader: false))
        XCTAssertTrue(GroupRidePolicy.canDepart(status: .open, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canDepart(status: .departed, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canDepart(status: .open, isLeader: false))
    }

    func test_policy_isLeaderAndMySignup_caseInsensitive() {
        XCTAssertTrue(GroupRidePolicy.isLeader(ride: ride(leader: "dev-abc"), deviceId: "DEV-ABC"))
        XCTAssertFalse(GroupRidePolicy.isLeader(ride: ride(leader: ""), deviceId: ""))
        XCTAssertFalse(GroupRidePolicy.isLeader(ride: ride(leader: "DEV-A"), deviceId: "DEV-B"))
        let rows = [signup("me", status: .cancelled), signup("OTHER"), signup("ME")]
        XCTAssertEqual(GroupRidePolicy.mySignup(in: rows, deviceId: "Me")?.status, .registered, "registered 優先")
        XCTAssertNil(GroupRidePolicy.mySignup(in: rows, deviceId: "NOBODY"))
    }

    // MARK: - 名單 / 清單合併

    func test_roster_leaderFirstThenByCreatedAt_dedupedRegisteredOnly() {
        let rows = GroupRideRoster.rows(signups: [
            signup("C", createdAt: now.addingTimeInterval(30)),
            signup("NIL"),
            signup("B", createdAt: now.addingTimeInterval(10)),
            signup("LEADER", createdAt: now.addingTimeInterval(99)),
            signup("X", status: .cancelled, createdAt: now),
            signup("b", createdAt: now.addingTimeInterval(50)),
        ], leaderDeviceId: "leader", myDeviceId: "c")
        XCTAssertEqual(rows.map(\.signup.deviceId), ["LEADER", "B", "C", "NIL"])
        XCTAssertEqual(rows.map(\.isLeader), [true, false, false, false])
        XCTAssertEqual(rows.map(\.isMe), [false, false, true, false])
    }

    func test_roster_replacing_swapsSameDeviceRow() {
        let out = GroupRideRoster.replacing(signup("ME", status: .cancelled),
                                            in: [signup("A"), signup("me"), signup("me", rideId: "R2")])
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out.filter { $0.rideId == "R1" && $0.deviceId.lowercased() == "me" }.map(\.status), [.cancelled])
    }

    func test_listMerge_dedupeAndSortByStart() {
        let a = ride(id: "A", code: "AAAAAA", startAt: now.addingTimeInterval(200))
        let b = ride(id: "B", code: "BBBBBB", startAt: now.addingTimeInterval(100))
        let c = ride(id: "C", code: "CCCCCC", startAt: nil)
        let d = ride(id: "D", code: "DDDDDD", startAt: now.addingTimeInterval(100))
        let merged = GroupRideListMerge.merge(led: [a, c], signedUp: [d, a, b])
        XCTAssertEqual(merged.map(\.id), ["B", "D", "A", "C"], "依開始時間；同時間依團碼；無時間置後")
        XCTAssertEqual(GroupRideListMerge.uniqueIds(["x", "y", "x", "z", "y"]), ["x", "y", "z"])
        XCTAssertTrue(GroupRideListMerge.merge(led: [], signedUp: []).isEmpty)
    }

    // MARK: - 表單驗證

    private func draft(title: String = "週六碧潭", start: Date? = nil, meeting: String = "", notes: String = "",
                       gpx: GroupRideGPXAttachment? = nil) -> GroupRideDraft {
        GroupRideDraft(title: title, startAt: start ?? now.addingTimeInterval(3600), meetingPoint: meeting,
                       intensity: .steady, notes: notes, gpx: gpx)
    }

    func test_validation_titleBoundaries() {
        XCTAssertEqual(GroupRideValidation.validate(draft(title: ""), now: now), [.titleEmpty])
        XCTAssertEqual(GroupRideValidation.validate(draft(title: "  \n "), now: now), [.titleEmpty])
        XCTAssertEqual(GroupRideValidation.validate(draft(title: "騎"), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(title: String(repeating: "騎", count: 60)), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(title: "  " + String(repeating: "a", count: 60) + "  "),
                                                    now: now), [], "頭尾空白不計")
        XCTAssertEqual(GroupRideValidation.validate(draft(title: String(repeating: "騎", count: 61)), now: now),
                       [.titleTooLong(count: 61)])
    }

    func test_validation_meetingPointAndNotesBoundaries() {
        XCTAssertEqual(GroupRideValidation.validate(draft(meeting: String(repeating: "點", count: 120)), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(meeting: String(repeating: "點", count: 121)), now: now),
                       [.meetingPointTooLong(count: 121)])
        XCTAssertEqual(GroupRideValidation.validate(draft(notes: String(repeating: "n", count: 1000)), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(notes: String(repeating: "n", count: 1001)), now: now),
                       [.notesTooLong(count: 1001)])
    }

    func test_validation_startTimeBoundaries() {
        let early = now.addingTimeInterval(-GroupRideValidation.earliestStartTolerance)
        let late = now.addingTimeInterval(GroupRideValidation.latestStartInterval)
        XCTAssertEqual(GroupRideValidation.validate(draft(start: now), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: early), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: early.addingTimeInterval(-1)), now: now), [.startTooEarly])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: late), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: late.addingTimeInterval(1)), now: now), [.startTooLate])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: now.addingTimeInterval(-day)), now: now), [.startTooEarly])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: now.addingTimeInterval(180 * day)), now: now),
                       [.startTooLate])
    }

    func test_validation_startRange_isInsideSQLRLSWindow() {
        // SQL RLS：start_at > now − 1 天 且 < now + 180 天；本機範圍必須完全落在其中（通過本機驗證即不會被伺服器拒絕）
        // 以及 expires_at > now 且 < now + 181 天（expires = start + 7 天）
        let range = GroupRideValidation.startRange(now: now)
        XCTAssertGreaterThan(range.lowerBound, now.addingTimeInterval(-day))
        XCTAssertLessThan(range.upperBound, now.addingTimeInterval(180 * day))
        XCTAssertLessThan(GroupRideValidation.expiresAt(startAt: range.upperBound), now.addingTimeInterval(181 * day),
                          "最晚開始時間的 expires_at 仍須 < now + 181 天")
        XCTAssertGreaterThanOrEqual(now.addingTimeInterval(181 * day)
                                        .timeIntervalSince(GroupRideValidation.expiresAt(startAt: range.upperBound)),
                                    day, "保留至少 1 天時鐘誤差")
        XCTAssertGreaterThan(GroupRideValidation.expiresAt(startAt: range.lowerBound), now)
        XCTAssertEqual(GroupRideValidation.latestStartDays, 173)
        let picker = GroupRideValidation.pickerRange(now: now)
        XCTAssertGreaterThanOrEqual(picker.lowerBound, range.lowerBound)
        XCTAssertLessThanOrEqual(picker.upperBound, range.upperBound)
        XCTAssertLessThan(GroupRideValidation.expiresAt(startAt: picker.upperBound), now.addingTimeInterval(181 * day))
    }

    func test_validation_startTooLate_day174Rejected() {
        XCTAssertEqual(GroupRideValidation.validate(draft(start: now.addingTimeInterval(173 * day)), now: now), [])
        XCTAssertEqual(GroupRideValidation.validate(draft(start: now.addingTimeInterval(174 * day)), now: now),
                       [.startTooLate], "174 天後開始 → expires 落在 181 天，會被 RLS 拒絕")
        XCTAssertTrue(GroupRideFormIssue.startTooLate.message.contains("173"))
    }

    func test_validation_expiresAtIsStartPlusSevenDays() {
        let start = now.addingTimeInterval(7200)
        XCTAssertEqual(GroupRideValidation.expiresAt(startAt: start), start.addingTimeInterval(7 * day))
        let p = GroupRideValidation.makePayload(draft(start: start), code: "ABC234",
                                                leaderDeviceId: "DEV", leaderNickname: "阿明")
        XCTAssertEqual(p.expiresAt, start.addingTimeInterval(7 * day))
    }

    func test_validation_gpxBoundaries() {
        XCTAssertNil(GroupRideValidation.validateGPX(byteCount: 1_500_000, text: "<gpx/>"))
        XCTAssertEqual(GroupRideValidation.validateGPX(byteCount: 1_500_001, text: "<gpx/>"),
                       .gpxTooLarge(bytes: 1_500_001))
        XCTAssertNil(GroupRideValidation.validateGPX(byteCount: 0, text: String(repeating: "a", count: 1_500_000)))
        XCTAssertEqual(GroupRideValidation.validateGPX(byteCount: 0, text: String(repeating: "a", count: 1_500_001)),
                       .gpxTooManyCharacters(count: 1_500_001))
        XCTAssertEqual(GroupRideValidation.validateGPX(byteCount: 10, text: nil), .gpxNotText)
        XCTAssertEqual(GroupRideValidation.validateGPX(byteCount: 10, text: "a\u{0}b"), .gpxNotText)

        let big = GroupRideGPXAttachment(fileName: "x.gpx", text: "<gpx/>", byteCount: 1_500_001,
                                         distanceMeters: 1, ascentMeters: nil)
        XCTAssertEqual(GroupRideValidation.validate(draft(gpx: big), now: now), [.gpxTooLarge(bytes: 1_500_001)])
    }

    func test_validation_messagesAreChinese() {
        XCTAssertTrue(GroupRideFormIssue.gpxTooLarge(bytes: 1_600_000).message.contains("1.5 MB"))
        XCTAssertTrue(GroupRideFormIssue.gpxTooLarge(bytes: 1_600_000).message.contains("過大"))
        XCTAssertTrue(GroupRideFormIssue.gpxTooManyCharacters(count: 2).message.contains("1,500,000"))
        XCTAssertTrue(GroupRideFormIssue.titleTooLong(count: 61).message.contains("60"))
        XCTAssertEqual(GroupRideFormIssue.titleEmpty.message, "請輸入標題")
    }

    func test_validation_collectsMultipleIssues() {
        let issues = GroupRideValidation.validate(draft(title: "", start: now.addingTimeInterval(-day),
                                                        meeting: String(repeating: "x", count: 121)), now: now)
        XCTAssertEqual(issues, [.titleEmpty, .meetingPointTooLong(count: 121), .startTooEarly])
    }

    // MARK: - 建團 / 報名 / 取消 payload JSON

    func test_newRidePayload_json_trimsAndOmitsEmptyOptionals() throws {
        let start = now.addingTimeInterval(3600)
        let p = GroupRideValidation.makePayload(draft(title: "  週六碧潭  ", start: start, meeting: "   ", notes: ""),
                                                code: "ABC234", leaderDeviceId: "DEV-ME", leaderNickname: "阿明")
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertEqual(obj["code"] as? String, "ABC234")
        XCTAssertEqual(obj["title"] as? String, "週六碧潭")
        XCTAssertEqual(obj["intensity"] as? String, "steady")
        XCTAssertEqual(obj["status"] as? String, "open")
        XCTAssertEqual(obj["leader_device_id"] as? String, "DEV-ME")
        XCTAssertEqual(obj["leader_nickname"] as? String, "阿明")
        XCTAssertEqual(obj["start_at"] as? String, TeamDateCoding.format(start))
        XCTAssertEqual(obj["expires_at"] as? String, TeamDateCoding.format(start.addingTimeInterval(7 * day)))
        for key in ["meeting_point", "meeting_lat", "meeting_lng", "notes", "gpx_text", "gpx_name",
                    "distance_m", "elevation_gain_m"] {
            XCTAssertNil(obj[key], "\(key) 未填不送")
        }
        for legacy in ["distance_meters", "ascent_meters", "updated_at"] {
            XCTAssertNil(obj[legacy], "\(legacy) 不是 group_rides 欄位")
        }
    }

    func test_newRidePayload_json_keysAreSQLColumns() throws {
        // 所有欄位都填時，送出的 key 必須全部是 group_rides 真實欄位
        let gpx = GroupRideGPXAttachment(fileName: "r.gpx", text: "<gpx/>", byteCount: 6,
                                         distanceMeters: 1000, ascentMeters: 10)
        var d = draft(meeting: "碧潭", notes: "n", gpx: gpx)
        d.meetingLat = 24.9603
        d.meetingLng = 121.5399
        let p = GroupRideValidation.makePayload(d, code: "ABC234", leaderDeviceId: "D", leaderNickname: "N")
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertEqual(Set(obj.keys), [
            "code", "title", "start_at", "meeting_point", "meeting_lat", "meeting_lng", "intensity", "notes",
            "gpx_text", "gpx_name", "distance_m", "elevation_gain_m", "leader_device_id", "leader_nickname",
            "status", "expires_at",
        ])
        XCTAssertTrue(Set(obj.keys).isSubset(of: GroupRideClientTests.sqlRideColumns))
        XCTAssertEqual(obj["meeting_lat"] as? Double, 24.9603)
        XCTAssertEqual(obj["meeting_lng"] as? Double, 121.5399)
    }

    func test_newRidePayload_meetingCoordinate_onlyWhenBothValid() throws {
        let cases: [(Double?, Double?)] = [(24.96, nil), (nil, 121.54), (Double.nan, 121.54),
                                           (91.0, 121.54), (24.96, 181.0)]
        for (lat, lng) in cases {
            var d = draft()
            d.meetingLat = lat
            d.meetingLng = lng
            let obj = try jsonObject(try JSONEncoder().encode(
                GroupRideValidation.makePayload(d, code: "ABC234", leaderDeviceId: "D", leaderNickname: "N")))
            XCTAssertNil(obj["meeting_lat"], "\(String(describing: lat)),\(String(describing: lng))")
            XCTAssertNil(obj["meeting_lng"])
        }
    }

    func test_newRidePayload_json_includesGPXWhenAttached() throws {
        let gpx = GroupRideGPXAttachment(fileName: "route.gpx", text: "<gpx/>", byteCount: 6,
                                         distanceMeters: 42_195, ascentMeters: nil)
        let p = GroupRideValidation.makePayload(draft(meeting: "碧潭吊橋", gpx: gpx), code: "ABC234",
                                                leaderDeviceId: "D", leaderNickname: "N")
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertEqual(obj["gpx_text"] as? String, "<gpx/>")
        XCTAssertEqual(obj["gpx_name"] as? String, "route.gpx")
        XCTAssertEqual(obj["distance_m"] as? Double, 42_195)
        XCTAssertEqual(obj["meeting_point"] as? String, "碧潭吊橋")
        XCTAssertNil(obj["elevation_gain_m"], "無高度資料不送爬升")
    }

    func test_signupUpsertPayload_json_sendsCheckedInNulls() throws {
        let p = RideSignupUpsertPayload(rideId: "R1", deviceId: "DEV-ME", nickname: "阿明", updatedAt: now)
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertEqual(obj["ride_id"] as? String, "R1")
        XCTAssertEqual(obj["device_id"] as? String, "DEV-ME")
        XCTAssertEqual(obj["nickname"] as? String, "阿明")
        XCTAssertEqual(obj["status"] as? String, "registered")
        XCTAssertEqual(obj["updated_at"] as? String, TeamDateCoding.format(now))
        XCTAssertTrue(obj.keys.contains("checked_in_at"), "必須明確送出 key")
        XCTAssertTrue(obj["checked_in_at"] is NSNull)
        XCTAssertTrue(obj.keys.contains("checked_in_by_device_id"))
        XCTAssertTrue(obj["checked_in_by_device_id"] is NSNull)
    }

    func test_signupCancelPayload_json_upsertCancelledAndCheckedInNulls() throws {
        let p = RideSignupCancelPayload(rideId: "R1", deviceId: "DEV-ME", nickname: "阿明", updatedAt: now)
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertEqual(obj["ride_id"] as? String, "R1")
        XCTAssertEqual(obj["device_id"] as? String, "DEV-ME")
        XCTAssertEqual(obj["nickname"] as? String, "阿明", "upsert insert 路徑（無既有列）需要 nickname")
        XCTAssertEqual(obj["status"] as? String, "cancelled")
        XCTAssertTrue(obj["checked_in_at"] is NSNull)
        XCTAssertTrue(obj["checked_in_by_device_id"] is NSNull)
        XCTAssertEqual(obj["updated_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(Set(obj.keys), ["ride_id", "device_id", "nickname", "status",
                                       "checked_in_at", "checked_in_by_device_id", "updated_at"])
    }

    // MARK: - JSON fixture 解碼

    func test_decode_groupRides_nullFieldsFractionalSecondsAndOffsets() throws {
        let json = #"""
        [
          {"id":"11111111-1111-1111-1111-111111111111","code":"ABC234","title":"週六碧潭",
           "start_at":"2026-12-27T06:30:00.123456+00:00","meeting_point":"","meeting_lat":24.9603,
           "meeting_lng":121.5399,"intensity":"steady",
           "notes":"","gpx_name":null,"distance_m":null,"elevation_gain_m":null,
           "leader_device_id":"DEV-LEADER","leader_nickname":"阿明","tracking_team_code":null,"status":"open",
           "expires_at":"2027-01-03T06:30:00+00:00","created_at":"2026-12-25T10:00:00.5+00:00"},
          {"id":"22222222-2222-2222-2222-222222222222","code":"XYZ789","title":null,
           "start_at":"2026-12-27T14:30:00+08:00","meeting_point":"  ","meeting_lat":"bad","meeting_lng":999,
           "intensity":"insane","tracking_team_code":"0427",
           "distance_m":"42195.5","elevation_gain_m":350,"status":"paused"}
        ]
        """#
        let rows = try JSONDecoder().decode([GroupRide].self, from: Data(json.utf8))
        XCTAssertEqual(rows.count, 2)

        let a = rows[0]
        XCTAssertEqual(a.code, "ABC234")
        XCTAssertEqual(try XCTUnwrap(a.startAt).timeIntervalSince1970,
                       iso("2026-12-27T06:30:00.123Z").timeIntervalSince1970, accuracy: 0.0005)
        XCTAssertEqual(a.expiresAt, iso("2027-01-03T06:30:00Z"))
        XCTAssertEqual(try XCTUnwrap(a.createdAt).timeIntervalSince1970,
                       iso("2026-12-25T10:00:00.500Z").timeIntervalSince1970, accuracy: 0.0005)
        XCTAssertNil(a.meetingPoint, "SQL 預設 '' 視為無值")
        XCTAssertNil(a.notes, "SQL 預設 '' 視為無值")
        XCTAssertNil(a.distanceMeters)
        XCTAssertNil(a.ascentMeters)
        XCTAssertEqual(a.meetingLat, 24.9603)
        XCTAssertEqual(a.meetingLng, 121.5399)
        XCTAssertNil(a.trackingTeamCode)
        XCTAssertEqual(a.intensity, .steady)
        XCTAssertEqual(a.status, .open)
        XCTAssertEqual(a.leaderNickname, "阿明")

        let b = rows[1]
        XCTAssertEqual(b.title, "", "title null 容錯為空字串")
        XCTAssertEqual(b.startAt, iso("2026-12-27T06:30:00Z"), "+08:00 正確換算")
        XCTAssertNil(b.meetingPoint, "空白字串視為無值")
        XCTAssertEqual(b.intensity, .steady, "未知強度 fallback")
        XCTAssertEqual(b.status, .unknown("paused"), "未知狀態不閃退、不當成 open")
        XCTAssertEqual(b.distanceMeters, 42_195.5, "數字字串容錯")
        XCTAssertEqual(b.ascentMeters, 350)
        XCTAssertNil(b.meetingLat, "型別異常容錯為 nil")
        XCTAssertNil(b.meetingLng, "超出經度範圍視為無值")
        XCTAssertEqual(b.trackingTeamCode, "0427")
        XCTAssertEqual(b.leaderDeviceId, "", "缺欄位不讓整列失敗")
        XCTAssertNil(b.expiresAt)
    }

    func test_decode_groupRide_missingRequiredIdThrows() {
        XCTAssertThrowsError(try JSONDecoder().decode(GroupRide.self, from: Data(#"{"code":"ABC234"}"#.utf8)))
    }

    func test_decode_rideSignups_checkedInNullAndPresent() throws {
        let json = #"""
        [
          {"id":"S1","ride_id":"R1","device_id":"DEV-A","nickname":"小明","status":"registered",
           "checked_in_at":null,"checked_in_by_device_id":null,
           "created_at":"2026-12-25T10:00:00.123456+00:00","updated_at":"2026-12-25T10:00:00+00:00"},
          {"id":42,"ride_id":"R1","device_id":"DEV-B","nickname":"小華","status":"registered",
           "checked_in_at":"2026-12-27T06:25:00.25+00:00","checked_in_by_device_id":"DEV-LEADER"},
          {"ride_id":"R1","device_id":"DEV-C","status":"waitlist"}
        ]
        """#
        let rows = try JSONDecoder().decode([RideSignup].self, from: Data(json.utf8))
        XCTAssertEqual(rows.count, 3)

        XCTAssertEqual(rows[0].id, "S1")
        XCTAssertNil(rows[0].checkedInAt)
        XCTAssertNil(rows[0].checkedInByDeviceId)
        XCTAssertFalse(rows[0].isCheckedIn)
        XCTAssertTrue(rows[0].isRegistered)
        XCTAssertEqual(try XCTUnwrap(rows[0].createdAt).timeIntervalSince1970,
                       iso("2026-12-25T10:00:00.123Z").timeIntervalSince1970, accuracy: 0.0005)

        XCTAssertEqual(try XCTUnwrap(rows[1].checkedInAt).timeIntervalSince1970,
                       iso("2026-12-27T06:25:00.250Z").timeIntervalSince1970, accuracy: 0.0005)
        XCTAssertEqual(rows[1].checkedInByDeviceId, "DEV-LEADER")
        XCTAssertTrue(rows[1].isCheckedIn)
        XCTAssertEqual(rows[1].id, "R1|dev-b", "id 型別異常時以 ride_id|device_id 為識別")

        XCTAssertEqual(rows[2].nickname, "")
        XCTAssertEqual(rows[2].status, .unknown("waitlist"))
        XCTAssertFalse(rows[2].isRegistered)
    }

    // MARK: - 爬升死區

    private func pts(_ eles: [Double?]) -> [GPXTrackPoint] {
        eles.enumerated().map { i, e in
            GPXTrackPoint(latitude: 24.96 + Double(i) * 0.0001, longitude: 121.54, elevationMeters: e)
        }
    }

    func test_ascent_noElevationReturnsNil() {
        XCTAssertNil(GroupRideElevation.ascentMeters(pts([nil, nil, nil])))
        XCTAssertNil(GroupRideElevation.ascentMeters(pts([nil, 100, nil])), "只有 1 個高度點無法計算")
        XCTAssertNil(GroupRideElevation.ascentMeters([]))
        XCTAssertNil(GroupRideElevation.ascentMeters(pts([Double.nan, Double.infinity, 100])))
    }

    func test_ascent_noiseWithinDeadbandIsZero() {
        XCTAssertEqual(GroupRideElevation.ascentMeters(pts([100, 101.5, 99, 100.9, 99.5, 101])), 0)
        XCTAssertEqual(GroupRideElevation.ascentMeters(pts([100, 90, 80])), 0, "純下坡")
        XCTAssertEqual(FITDerivedActivity.altitudeDeadbandMeters, 2)
    }

    func test_ascent_normalClimb() throws {
        XCTAssertEqual(try XCTUnwrap(GroupRideElevation.ascentMeters(pts((0...10).map { Optional(100 + Double($0)) }))),
                       10, accuracy: 1e-9, "每步 1 m，累積滿 2 m 才計入")
        XCTAssertEqual(try XCTUnwrap(GroupRideElevation.ascentMeters(pts([100, 105, 103, 108]))),
                       10, accuracy: 1e-9, "下降 2 m 重設基準後再爬 5 m")
        XCTAssertEqual(try XCTUnwrap(GroupRideElevation.ascentMeters(pts([100, nil, 110]))), 10, accuracy: 1e-9)
    }

    func test_ascent_ignoresInvalidCoordinates() throws {
        var points = pts([100, 110])
        points.insert(GPXTrackPoint(latitude: .nan, longitude: 121.5, elevationMeters: 500), at: 1)
        XCTAssertEqual(try XCTUnwrap(GroupRideElevation.ascentMeters(points)), 10, accuracy: 1e-9)
    }

    // MARK: - GPX 載入

    private func gpxXML(points: Int, withElevation: Bool) -> Data {
        var s = #"<?xml version="1.0" encoding="UTF-8"?><gpx version="1.1" creator="t"><trk><trkseg>"#
        for i in 0..<points {
            let lat = 24.96 + Double(i) * 0.001
            s += "<trkpt lat=\"\(lat)\" lon=\"121.54\">"
            if withElevation { s += "<ele>\(100 + i * 3)</ele>" }
            s += "</trkpt>"
        }
        s += "</trkseg></trk></gpx>"
        return Data(s.utf8)
    }

    func test_gpxLoader_parsesDistanceAndAscent() throws {
        let data = gpxXML(points: 12, withElevation: true)
        let a = try GroupRideGPXLoader.make(data: data, fileName: "  碧潭.gpx ").get()
        XCTAssertEqual(a.fileName, "碧潭.gpx")
        XCTAssertEqual(a.byteCount, data.count)
        XCTAssertEqual(a.text, String(decoding: data, as: UTF8.self))
        XCTAssertGreaterThan(a.distanceMeters, 1000, "11 段 × ~111 m")
        XCTAssertEqual(try XCTUnwrap(a.ascentMeters), 33, accuracy: 1e-9)
    }

    func test_gpxLoader_noElevationGivesNilAscentAndDefaultName() throws {
        let a = try GroupRideGPXLoader.make(data: gpxXML(points: 12, withElevation: false), fileName: " ").get()
        XCTAssertNil(a.ascentMeters)
        XCTAssertEqual(a.fileName, "route.gpx")
    }

    // MARK: - gpx_name ≤ 120（Unicode scalar）

    func test_gpxName_shortNamesUnchanged() {
        XCTAssertEqual(GroupRideValidation.sanitizedGPXName("  碧潭.gpx "), "碧潭.gpx")
        XCTAssertEqual(GroupRideValidation.sanitizedGPXName(""), "route.gpx")
        XCTAssertEqual(GroupRideValidation.sanitizedGPXName(" \n"), "route.gpx")
        let exact = String(repeating: "a", count: 116) + ".gpx"
        XCTAssertEqual(GroupRideValidation.sanitizedGPXName(exact), exact, "恰 120 不截")
    }

    func test_gpxName_longASCIIKeepsExtension() {
        let long = String(repeating: "a", count: 200) + ".GPX"
        let out = GroupRideValidation.sanitizedGPXName(long)
        XCTAssertEqual(out.unicodeScalars.count, 120)
        XCTAssertTrue(out.hasSuffix(".GPX"), "保留原副檔名")
        XCTAssertEqual(out, String(repeating: "a", count: 116) + ".GPX")
    }

    func test_gpxName_longChineseCountsScalars() {
        let long = String(repeating: "龍", count: 150) + ".gpx"
        let out = GroupRideValidation.sanitizedGPXName(long)
        XCTAssertEqual(out.unicodeScalars.count, 120, "以 code point 計，對齊 Postgres char_length")
        XCTAssertEqual(out, String(repeating: "龍", count: 116) + ".gpx")
        // 無 .gpx 副檔名：直接截前 120
        let noExt = GroupRideValidation.sanitizedGPXName(String(repeating: "騎", count: 130))
        XCTAssertEqual(noExt, String(repeating: "騎", count: 120))
        // emoji 組合字以 scalar 計（👨‍👩‍👧 = 5 scalars）
        let emoji = GroupRideValidation.sanitizedGPXName(String(repeating: "👨‍👩‍👧", count: 30) + ".gpx")
        XCTAssertLessThanOrEqual(emoji.unicodeScalars.count, 120)
        XCTAssertTrue(emoji.hasSuffix(".gpx"))
    }

    func test_gpxName_truncatedInLoaderAndPayload() throws {
        let longName = String(repeating: "長", count: 300) + ".gpx"
        let a = try GroupRideGPXLoader.make(data: gpxXML(points: 12, withElevation: true), fileName: longName).get()
        XCTAssertEqual(a.fileName.unicodeScalars.count, 120)
        XCTAssertTrue(a.fileName.hasSuffix(".gpx"))

        // 雙保險：草稿中的附件即使未經 loader 也會在 payload 截斷
        let raw = GroupRideGPXAttachment(fileName: longName, text: "<gpx/>", byteCount: 6,
                                         distanceMeters: 1000, ascentMeters: nil)
        let p = GroupRideValidation.makePayload(draft(gpx: raw), code: "ABC234", leaderDeviceId: "D", leaderNickname: "N")
        XCTAssertEqual(try XCTUnwrap(p.gpxName).unicodeScalars.count, 120)
        let obj = try jsonObject(try JSONEncoder().encode(p))
        XCTAssertLessThanOrEqual((obj["gpx_name"] as? String)?.unicodeScalars.count ?? 999, 120)
    }

    // MARK: - GPX 距離 / 爬升上界（SQL check）

    func test_gpxMetrics_boundaries() {
        XCTAssertNil(GroupRideValidation.validateGPXMetrics(distanceMeters: 0, ascentMeters: 0))
        XCTAssertNil(GroupRideValidation.validateGPXMetrics(distanceMeters: 2_000_000, ascentMeters: 30_000))
        XCTAssertNil(GroupRideValidation.validateGPXMetrics(distanceMeters: 1000, ascentMeters: nil), "無高度資料不檢查爬升")
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: 2_000_000.1, ascentMeters: nil),
                       .gpxDistanceOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: -1, ascentMeters: nil),
                       .gpxDistanceOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: .nan, ascentMeters: nil),
                       .gpxDistanceOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: .infinity, ascentMeters: nil),
                       .gpxDistanceOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: 1000, ascentMeters: 30_000.1),
                       .gpxAscentOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: 1000, ascentMeters: -0.5),
                       .gpxAscentOutOfRange)
        XCTAssertEqual(GroupRideValidation.validateGPXMetrics(distanceMeters: 1000, ascentMeters: .nan),
                       .gpxAscentOutOfRange)
    }

    func test_gpxMetrics_blockedInFormValidationWithChineseMessage() {
        let far = GroupRideGPXAttachment(fileName: "x.gpx", text: "<gpx/>", byteCount: 6,
                                         distanceMeters: 2_000_001, ascentMeters: nil)
        XCTAssertEqual(GroupRideValidation.validate(draft(gpx: far), now: now), [.gpxDistanceOutOfRange])
        let high = GroupRideGPXAttachment(fileName: "x.gpx", text: "<gpx/>", byteCount: 6,
                                          distanceMeters: 1000, ascentMeters: 30_001)
        XCTAssertEqual(GroupRideValidation.validate(draft(gpx: high), now: now), [.gpxAscentOutOfRange])
        let ok = GroupRideGPXAttachment(fileName: "x.gpx", text: "<gpx/>", byteCount: 6,
                                        distanceMeters: 2_000_000, ascentMeters: 30_000)
        XCTAssertEqual(GroupRideValidation.validate(draft(gpx: ok), now: now), [])
        XCTAssertTrue(GroupRideFormIssue.gpxDistanceOutOfRange.message.contains("2,000 km"))
        XCTAssertTrue(GroupRideFormIssue.gpxAscentOutOfRange.message.contains("30,000"))
    }

    @MainActor
    func test_gpxMetrics_createRideSendsNothingWhenOutOfRange() async {
        TeamStubURLProtocol.reset()
        let c = GroupRideController(defaults: UserDefaults(suiteName: "GroupRideTests-\(UUID().uuidString)")!,
                                    client: GroupRideSupabaseClient(
                                        config: TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                                        anonKey: "sb_publishable_unit_test_key_000000")!,
                                        session: TeamStubURLProtocol.makeSession()))
        let far = GroupRideGPXAttachment(fileName: "x.gpx", text: "<gpx/>", byteCount: 6,
                                         distanceMeters: 3_000_000, ascentMeters: nil)
        let r = await c.createRide(GroupRideDraft(title: "團", startAt: Date().addingTimeInterval(3600), gpx: far))
        XCTAssertEqual(r.issues, [.gpxDistanceOutOfRange])
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "建團前擋下，不發請求")
    }

    func test_gpxLoader_rejectsOversizeNonUTF8AndMalformed() {
        let big = Data(repeating: 0x20, count: 1_500_001)
        XCTAssertEqual(GroupRideGPXLoader.make(data: big, fileName: "a.gpx"),
                       .failure(.form(.gpxTooLarge(bytes: 1_500_001))))
        XCTAssertEqual(GroupRideGPXLoader.make(data: Data([0xFF, 0xFE, 0xFD]), fileName: "a.gpx"),
                       .failure(.form(.gpxNotText)))
        guard case .failure(.parse) = GroupRideGPXLoader.make(data: Data("hello".utf8), fileName: "a.gpx") else {
            return XCTFail("非 GPX 內容應回 parse 錯誤")
        }
        guard case .failure(let e) = GroupRideGPXLoader.make(data: gpxXML(points: 3, withElevation: true),
                                                             fileName: "a.gpx") else {
            return XCTFail("點數不足應失敗")
        }
        XCTAssertFalse(e.message.isEmpty)
    }

    // MARK: - 錯誤分類

    func test_error_tableMissing_PGRST205And42P01And404() {
        let pgrst205 = TeamSupabaseError.http(status: 404, body:
            #"{"code":"PGRST205","details":null,"hint":null,"message":"Could not find the table 'public.group_rides' in the schema cache"}"#)
        let pg42P01 = TeamSupabaseError.http(status: 400, body:
            #"{"code":"42P01","message":"relation \"public.ride_signups\" does not exist"}"#)
        let bare404 = TeamSupabaseError.http(status: 404, body: "")
        for e in [pgrst205, pg42P01, bare404] {
            XCTAssertEqual(GroupRideErrorText.classify(e), .tableMissing, "\(e)")
            let msg = GroupRideErrorText.message(for: e, action: "開團")
            XCTAssertEqual(msg, "約騎功能尚未啟用：伺服器資料表尚未建立，請先在 Supabase 執行建表 SQL 後再試。")
            XCTAssertFalse(msg?.contains("PGRST") == true, "不丟 raw body")
            XCTAssertFalse(msg?.contains("42P01") == true)
        }
    }

    func test_error_missingColumnIsNotTableMissing() {
        let e = TeamSupabaseError.http(status: 400, body:
            #"{"code":"PGRST204","message":"Could not find the 'gpx_name' column of 'group_rides' in the schema cache"}"#)
        XCTAssertEqual(GroupRideErrorText.classify(e), .schemaOutdated)
        XCTAssertFalse(GroupRideErrorText.bodyIndicatesMissingTable(
            #"{"code":"42703","message":"column \"x\" of relation \"group_rides\" does not exist"}"#))
    }

    func test_error_generic500_shortChineseWithStatus() throws {
        let e = TeamSupabaseError.http(status: 500, body: #"{"message":"internal secret stack trace"}"#)
        XCTAssertEqual(GroupRideErrorText.classify(e), .server(status: 500))
        let msg = try XCTUnwrap(GroupRideErrorText.message(for: e, action: "報名"))
        XCTAssertTrue(msg.hasPrefix("報名失敗："))
        XCTAssertTrue(msg.contains("500"))
        XCTAssertFalse(msg.contains("secret"), "不帶 raw body")
    }

    func test_error_otherHTTPStatuses() {
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.http(status: 409, body: "")), .conflict)
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.http(status: 403, body: "")), .rejected(status: 403))
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.http(status: 401, body: "")), .rejected(status: 401))
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.http(status: 400, body: #"{"code":"42501"}"#)),
                       .rejected(status: 400))
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.http(status: 400, body: #"{"code":"23514"}"#)),
                       .invalidData(status: 400))
        XCTAssertEqual(GroupRideErrorText.classify(TeamSupabaseError.decode("x")), .decode)
    }

    func test_error_network() throws {
        let e = TeamSupabaseError.network("The Internet connection appears to be offline.")
        XCTAssertEqual(GroupRideErrorText.classify(e), .network)
        XCTAssertEqual(GroupRideErrorText.classify(URLError(.notConnectedToInternet)), .network)
        let msg = try XCTUnwrap(GroupRideErrorText.message(for: e, action: "載入我的約騎"))
        XCTAssertEqual(msg, "載入我的約騎失敗：網路連線失敗，請確認網路後再試")
        XCTAssertFalse(msg.contains("offline"))
    }

    func test_error_cancellationIsSilent() {
        XCTAssertNil(GroupRideErrorText.classify(CancellationError()))
        XCTAssertNil(GroupRideErrorText.classify(URLError(.cancelled)))
        XCTAssertNil(GroupRideErrorText.message(for: CancellationError(), action: "報名"))
    }

    // MARK: - 查詢欄位

    func test_rideColumns_exactlySQLColumnsExceptGPXText() {
        let cols = GroupRideSupabaseClient.rideColumns
        XCTAssertEqual(cols.count, Set(cols).count, "欄位不可重複")
        XCTAssertEqual(Set(cols), GroupRideClientTests.sqlRideColumns.subtracting(["gpx_text"]),
                       "select 恰為 group_rides 欄位（除 gpx_text）；含不存在欄位會 400")
        XCTAssertFalse(cols.contains("gpx_text"))
        XCTAssertFalse(cols.contains("updated_at"), "group_rides 沒有 updated_at")
        XCTAssertFalse(GroupRideSupabaseClient.rideSelect.contains("gpx_text"))
        XCTAssertFalse(GroupRideSupabaseClient.rideSelect.contains("*"))
    }

    // MARK: - 入口：選單 / 模式切換導頁

    func test_supportsGroupRide_onlyRoadCycling() {
        XCTAssertTrue(SportMode.roadCycling.supportsGroupRide)
        XCTAssertFalse(SportMode.running.supportsGroupRide)
        XCTAssertFalse(SportMode.dragonBoat.supportsGroupRide)
    }

    func test_sideMenu_groupRideOnlyInRoadCycling() throws {
        for mode in [SportMode.running, .dragonBoat] {
            XCTAssertFalse(SideMenuView.menuItems(for: mode).contains { $0.route == .groupRide }, "\(mode)")
        }
        let item = try XCTUnwrap(SideMenuView.menuItems(for: .roadCycling).first { $0.id == "groupRide" })
        XCTAssertEqual(item.route, .groupRide)
        XCTAssertEqual(item.title, "約騎")
    }

    func test_modeChange_onGroupRide_nonCyclingGoesHome() {
        XCTAssertEqual(AppRoute.resolvedAfterModeChange(current: .groupRide, newMode: .running), .dashboard)
        XCTAssertEqual(AppRoute.resolvedAfterModeChange(current: .groupRide, newMode: .dragonBoat), .dashboard)
        XCTAssertEqual(AppRoute.resolvedAfterModeChange(current: .groupRide, newMode: .roadCycling), .groupRide)
    }
}

// MARK: - 約騎 client：以 URLProtocol stub 驗證實際送出的請求

final class GroupRideClientTests: XCTestCase {

    private let config = TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                 anonKey: "sb_publishable_unit_test_key_000000")!

    override func setUp() {
        super.setUp()
        TeamStubURLProtocol.reset()
    }

    override func tearDown() {
        TeamStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> GroupRideSupabaseClient {
        GroupRideSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
    }

    private func query(_ r: URLRequest) -> [String: String] {
        let items = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    private func body(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    /// SQL schema 的 public.group_rides 全部欄位（逐字對照建表 SQL + 騎完摘要增量 SQL；無 updated_at）
    static let sqlRideColumns: Set<String> = legacySqlRideColumns.union(["departed_at", "finished_at"])

    /// 騎完摘要增量 SQL 之前的 group_rides 欄位（降級 select 只能用這些）
    static let legacySqlRideColumns: Set<String> = [
        "id", "code", "title", "leader_device_id", "leader_nickname", "start_at", "meeting_point",
        "meeting_lat", "meeting_lng", "distance_m", "elevation_gain_m", "intensity", "notes",
        "gpx_name", "gpx_text", "tracking_team_code", "status", "created_at", "expires_at",
    ]

    static func rideJSON(id: String, code: String, start: String?, leader: String = "DEV-LEADER") -> String {
        let s = start.map { "\"\($0)\"" } ?? "null"
        return #"{"id":"\#(id)","code":"\#(code)","title":"團\#(id)","start_at":\#(s),"intensity":"steady","leader_device_id":"\#(leader)","leader_nickname":"阿明","status":"open","expires_at":"2027-06-01T00:00:00+00:00"}"#
    }

    static func signupJSON(ride: String, device: String, status: String = "registered") -> String {
        #"{"id":"S-\#(device)","ride_id":"\#(ride)","device_id":"\#(device)","nickname":"N\#(device)","status":"\#(status)","checked_in_at":null,"checked_in_by_device_id":null,"created_at":"2026-12-25T10:00:00+00:00"}"#
    }

    func test_fetchRide_selectExcludesGPXTextAndFiltersByCode() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]")])
        let r = try await makeClient().fetchRide(code: "ABC234")
        XCTAssertNil(r)
        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 1)
        XCTAssertEqual(reqs[0].request.httpMethod, "GET")
        XCTAssertEqual(reqs[0].request.url?.path, "/rest/v1/group_rides")
        let q = query(reqs[0].request)
        let select = (q["select"] ?? "").split(separator: ",").map(String.init)
        XCTAssertFalse(select.isEmpty)
        XCTAssertFalse(select.contains("gpx_text"))
        XCTAssertFalse(select.contains("*"))
        XCTAssertEqual(Set(select), Self.sqlRideColumns.subtracting(["gpx_text"]), "實際送出的 select 只含真實欄位")
        XCTAssertEqual(q["code"], "eq.ABC234")
        XCTAssertTrue(q["expires_at"]?.hasPrefix("gt.") == true, "只查未過期")
    }

    func test_fetchRide_invalidCodeThrowsWithoutRequest() async {
        do {
            _ = try await makeClient().fetchRide(code: "ABC123")
            XCTFail("應拋錯")
        } catch {
            XCTAssertEqual(error as? TeamSupabaseError, .invalidInput("團碼須為 6 碼英數字"))
        }
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    func test_fetchRides_emptyIdsSendsNoRequest() async throws {
        let client = makeClient()
        let a = try await client.fetchRides(ids: [])
        let b = try await client.fetchRides(ids: ["", ""])
        XCTAssertTrue(a.isEmpty)
        XCTAssertTrue(b.isEmpty)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "空集合不得發出 in.() 查詢")
    }

    func test_fetchMyRides_unionLedAndSignedUp_dedupedSortedByStart() async throws {
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.rideJSON(id: "R2", code: "BCD345", start: "2026-12-28T00:00:00+00:00", leader: "DEV-ME"))]"),
            .init(status: 200, body: #"[{"ride_id":"R1"},{"ride_id":"R2"},{"ride_id":"R1"}]"#),
            .init(status: 200, body: "[\(Self.rideJSON(id: "R1", code: "CDE456", start: "2026-12-27T00:00:00+00:00"))]"),
        ])
        let rides = try await makeClient().fetchMyRides(deviceId: "DEV-ME")
        XCTAssertEqual(rides.map(\.id), ["R1", "R2"])

        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 3)
        let led = query(reqs[0].request)
        XCTAssertEqual(reqs[0].request.url?.path, "/rest/v1/group_rides")
        XCTAssertEqual(led["leader_device_id"], "eq.DEV-ME")
        XCTAssertFalse(led["select"]?.contains("gpx_text") ?? true)

        let mine = query(reqs[1].request)
        XCTAssertEqual(reqs[1].request.url?.path, "/rest/v1/ride_signups")
        XCTAssertEqual(mine["device_id"], "eq.DEV-ME")
        XCTAssertEqual(mine["status"], "eq.registered")
        XCTAssertEqual(mine["select"], "ride_id")

        let byIds = query(reqs[2].request)
        XCTAssertEqual(byIds["id"], "in.(R1)", "已是團長的 R2 不重查，R1 去重")
        XCTAssertFalse(byIds["select"]?.contains("gpx_text") ?? true)
    }

    func test_fetchMyRides_nothingSignedUp_skipsIdQuery() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]"), .init(status: 200, body: "[]")])
        let rides = try await makeClient().fetchMyRides(deviceId: "DEV-ME")
        XCTAssertTrue(rides.isEmpty)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
    }

    func test_signUp_upsertOnConflictWithCheckedInNulls() async throws {
        TeamStubURLProtocol.reset([.init(status: 201, body: "[\(Self.signupJSON(ride: "R1", device: "DEV-ME"))]")])
        let row = try await makeClient().signUp(rideId: "R1", deviceId: "DEV-ME", nickname: "阿明")
        XCTAssertEqual(row?.deviceId, "DEV-ME")

        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.httpMethod, "POST")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/ride_signups")
        XCTAssertEqual(query(r.request)["on_conflict"], "ride_id,device_id")
        let prefer = r.request.value(forHTTPHeaderField: "Prefer") ?? ""
        XCTAssertTrue(prefer.contains("resolution=merge-duplicates"))
        XCTAssertTrue(prefer.contains("return=representation"))
        let b = body(r.body)
        XCTAssertEqual(b["status"] as? String, "registered")
        XCTAssertEqual(b["nickname"] as? String, "阿明")
        XCTAssertTrue(b["checked_in_at"] is NSNull)
        XCTAssertTrue(b["checked_in_by_device_id"] is NSNull)
    }

    func test_cancelSignup_upsertOnConflictCancelledAndClearsCheckIn() async throws {
        TeamStubURLProtocol.reset([.init(status: 201, body: "[\(Self.signupJSON(ride: "R1", device: "DEV-ME", status: "cancelled"))]")])
        let row = try await makeClient().cancelSignup(rideId: "R1", deviceId: "DEV-ME", nickname: "阿明")
        XCTAssertEqual(row?.status, .cancelled)

        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.httpMethod, "POST", "與 Android 對齊：取消走 upsert，無既有列也成立")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/ride_signups")
        let q = query(r.request)
        XCTAssertEqual(q["on_conflict"], "ride_id,device_id")
        XCTAssertNil(q["ride_id"], "upsert 不帶 eq 篩選")
        let prefer = r.request.value(forHTTPHeaderField: "Prefer") ?? ""
        XCTAssertTrue(prefer.contains("resolution=merge-duplicates"))
        XCTAssertTrue(prefer.contains("return=representation"))
        let b = body(r.body)
        XCTAssertEqual(b["ride_id"] as? String, "R1")
        XCTAssertEqual(b["device_id"] as? String, "DEV-ME")
        XCTAssertEqual(b["status"] as? String, "cancelled")
        XCTAssertTrue(b["checked_in_at"] is NSNull)
        XCTAssertTrue(b["checked_in_by_device_id"] is NSNull)
    }

    // MARK: 點名 / 出發 PATCH

    func test_setCheckin_patchOnlyCheckinFields_withIsNullGuard() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON(ride: "R1", device: "DEV-A"))]")])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await makeClient().setCheckin(rideId: "R1", deviceId: "DEV-A",
                                              payload: .checkIn(by: "DEV-LEADER", now: now))
        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.httpMethod, "PATCH")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/ride_signups")
        let q = query(r.request)
        XCTAssertEqual(q["ride_id"], "eq.R1")
        XCTAssertEqual(q["device_id"], "eq.DEV-A")
        XCTAssertEqual(q["status"], "eq.registered")
        XCTAssertEqual(q["checked_in_at"], "is.null", "已點名者不覆寫（防競態）")
        XCTAssertTrue((r.request.value(forHTTPHeaderField: "Prefer") ?? "").contains("return=representation"))
        let b = body(r.body)
        XCTAssertEqual(Set(b.keys), ["checked_in_at", "checked_in_by_device_id", "updated_at"], "欄位限定，不送 status / nickname")
        XCTAssertEqual(b["checked_in_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(b["checked_in_by_device_id"] as? String, "DEV-LEADER")
    }

    func test_setCheckin_undoSendsNulls_andEmptyResultIsNil() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]")])
        let row = try await makeClient().setCheckin(rideId: "R1", deviceId: "DEV-A", payload: .undo(now: Date()))
        XCTAssertNil(row, "條件不成立回傳空列 → nil（呼叫端視為冪等成功）")
        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(query(r.request)["checked_in_at"], "not.is.null")
        let b = body(r.body)
        XCTAssertTrue(b["checked_in_at"] is NSNull)
        XCTAssertTrue(b["checked_in_by_device_id"] is NSNull)
    }

    func test_updateRide_departPatchIsFieldLimitedAndGuardedByOpen() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.rideJSON(id: "R1", code: "ABC234", start: nil))]")])
        _ = try await makeClient().updateRide(rideId: "R1", patch: .depart(teamCode: "0420"), expectedStatus: .open)
        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.httpMethod, "PATCH")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/group_rides")
        let q = query(r.request)
        XCTAssertEqual(q["id"], "eq.R1")
        XCTAssertEqual(q["status"], "eq.open", "已出發不會被重複出發")
        XCTAssertFalse(q["select"]?.contains("gpx_text") ?? true, "回傳不含 gpx_text")
        let b = body(r.body)
        XCTAssertEqual(Set(b.keys), ["status", "tracking_team_code"], "不整列覆寫（gpx_text 等不在 body）")
        XCTAssertEqual(b["status"] as? String, "departed")
        XCTAssertEqual(b["tracking_team_code"] as? String, "0420")
    }

    func test_updateRide_invalidTrackingCodeThrowsWithoutRequest() async {
        for bad in ["123", "12345", "12a4", "１２３４"] {
            do {
                _ = try await makeClient().updateRide(rideId: "R1", patch: .depart(teamCode: bad), expectedStatus: .open)
                XCTFail("應拋錯：\(bad)")
            } catch {
                XCTAssertEqual(error as? TeamSupabaseError, .invalidInput("追蹤車隊碼須為 4 位數字"))
            }
        }
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    func test_createTrackingTeam_postsTeamsWithRidePurposeAndExpiry() async throws {
        TeamStubURLProtocol.reset([.init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#)])
        let expires = Date(timeIntervalSince1970: 1_800_043_200)
        let team = try await makeClient().createTrackingTeam(code: "0420", expiresAt: expires)
        XCTAssertEqual(team.code, "0420")
        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.url?.host, "stub.supabase.co", "建在約騎 client 的同一伺服器")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/teams")
        let b = body(r.body)
        XCTAssertEqual(b["code"] as? String, "0420")
        XCTAssertEqual(b["purpose"] as? String, TeamPurpose.ride)
        XCTAssertEqual(b["expires_at"] as? String, TeamDateCoding.format(expires))
    }

    func test_fetchSignups_registeredOrderedByCreatedAt() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]")])
        _ = try await makeClient().fetchSignups(rideId: "R1")
        let q = query(try XCTUnwrap(TeamStubURLProtocol.requests.first).request)
        XCTAssertEqual(q["ride_id"], "eq.R1")
        XCTAssertEqual(q["status"], "eq.registered")
        XCTAssertEqual(q["order"], "created_at.asc")
    }

    func test_createRide_sendsGPXButSelectsWithoutIt() async throws {
        TeamStubURLProtocol.reset([.init(status: 201, body: "[\(Self.rideJSON(id: "R9", code: "ABC234", start: "2026-12-27T00:00:00Z"))]")])
        let gpx = GroupRideGPXAttachment(fileName: "r.gpx", text: "<gpx/>", byteCount: 6, distanceMeters: 1000, ascentMeters: 10)
        let draft = GroupRideDraft(title: "團", startAt: Date().addingTimeInterval(3600), gpx: gpx)
        let payload = GroupRideValidation.makePayload(draft, code: "ABC234", leaderDeviceId: "DEV-ME", leaderNickname: "阿明")
        let ride = try await makeClient().createRide(payload)
        XCTAssertEqual(ride.id, "R9")

        let r = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(r.request.httpMethod, "POST")
        XCTAssertEqual(r.request.url?.path, "/rest/v1/group_rides")
        XCTAssertFalse(query(r.request)["select"]?.contains("gpx_text") ?? true, "回傳不含 gpx_text")
        XCTAssertEqual(body(r.body)["gpx_text"] as? String, "<gpx/>", "上傳含 gpx_text")
        XCTAssertTrue((r.request.value(forHTTPHeaderField: "Prefer") ?? "").contains("return=representation"))
    }

    func test_client_tableMissingAndNetworkErrorsClassify() async {
        TeamStubURLProtocol.reset([
            .init(status: 404, body: #"{"code":"PGRST205","message":"Could not find the table 'public.ride_signups' in the schema cache"}"#),
            .init(networkError: .notConnectedToInternet),
        ])
        let client = makeClient()
        do { _ = try await client.fetchSignups(rideId: "R1"); XCTFail("應拋錯") }
        catch { XCTAssertEqual(GroupRideErrorText.classify(error), .tableMissing) }
        do { _ = try await client.fetchSignups(rideId: "R1"); XCTFail("應拋錯") }
        catch { XCTAssertEqual(GroupRideErrorText.classify(error), .network) }
    }
}

// MARK: - 約騎控制器（身分 / 開團重試 / 自動報名 / 輪詢 / 競態）

final class GroupRideControllerTests: XCTestCase {

    private let config = TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                 anonKey: "sb_publishable_unit_test_key_000000")!

    override func setUp() {
        super.setUp()
        TeamStubURLProtocol.reset()
    }

    override func tearDown() {
        TeamStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeDefaults(deviceId: String? = "DEV-ME", nickname: String? = "阿明") -> UserDefaults {
        let name = "GroupRideControllerTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        if let deviceId { d.set(deviceId, forKey: TeamTrackingController.deviceIdKey) }
        if let nickname { d.set(nickname, forKey: TeamTrackingController.nicknameKey) }
        return d
    }

    @MainActor
    private func makeController(_ defaults: UserDefaults? = nil) -> GroupRideController {
        GroupRideController(defaults: defaults ?? makeDefaults(),
                            client: GroupRideSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession()))
    }

    private func validDraft() -> GroupRideDraft {
        GroupRideDraft(title: "週六碧潭", startAt: Date().addingTimeInterval(3600))
    }

    private func ride(id: String, leader: String) -> GroupRide {
        GroupRide(id: id, code: "ABC234", title: "團", startAt: Date().addingTimeInterval(3600), leaderDeviceId: leader)
    }

    private var created: TeamStubURLProtocol.Stub {
        .init(status: 201, body: "[\(GroupRideClientTests.rideJSON(id: "R1", code: "ABC234", start: "2026-12-27T00:00:00Z", leader: "DEV-ME"))]")
    }

    // MARK: 身分

    @MainActor
    func test_identity_sharesTeamKeysAndSanitizesNickname() {
        let d = makeDefaults(deviceId: "DEV-SHARED", nickname: "  小明  ")
        let c = makeController(d)
        XCTAssertEqual(c.deviceId, "DEV-SHARED")
        XCTAssertEqual(c.nickname, "小明")
        c.nickname = String(repeating: "長", count: 25)
        c.commitNickname()
        XCTAssertEqual(d.string(forKey: TeamTrackingController.nicknameKey), String(repeating: "長", count: 20))
        c.nickname = "   "
        c.commitNickname()
        XCTAssertTrue(d.string(forKey: TeamTrackingController.nicknameKey)?.hasPrefix("隊友") == true)
    }

    @MainActor
    func test_identity_generatesAndPersistsDeviceIdWhenMissing() {
        let d = makeDefaults(deviceId: nil, nickname: nil)
        let c = makeController(d)
        XCTAssertFalse(c.deviceId.isEmpty)
        XCTAssertEqual(d.string(forKey: TeamTrackingController.deviceIdKey), c.deviceId)
        XCTAssertEqual(makeController(d).deviceId, c.deviceId, "第二次沿用同一 device_id")
    }

    @MainActor
    func test_defaultInit_usesBuiltInServer() {
        XCTAssertTrue(GroupRideController(defaults: makeDefaults()).isConfigured)
    }

    // MARK: 開團

    @MainActor
    func test_create_validationFailure_sendsNothing() async {
        let c = makeController()
        var d = validDraft()
        d.title = " "
        let r = await c.createRide(d)
        XCTAssertNil(r.outcome)
        XCTAssertEqual(r.issues, [.titleEmpty])
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_create_conflictRetriesWithNewCodeThenAutoSignsUpLeader() async {
        TeamStubURLProtocol.reset([
            .init(status: 409, body: #"{"code":"23505"}"#),
            .init(status: 409, body: #"{"code":"23505"}"#),
            created,
            .init(status: 201, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ])
        let c = makeController()
        let r = await c.createRide(validDraft())
        XCTAssertEqual(r.outcome?.ride.id, "R1")
        XCTAssertEqual(r.outcome?.leaderSignedUp, true)
        XCTAssertNil(r.error)

        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 4)
        for i in 0..<3 {
            XCTAssertEqual(reqs[i].request.url?.path, "/rest/v1/group_rides")
            let code = (try? JSONSerialization.jsonObject(with: reqs[i].body) as? [String: Any])?["code"] as? String
            XCTAssertTrue(GroupRideCode.isValid(code ?? ""), "每次重試都送合法團碼")
        }
        XCTAssertEqual(reqs[3].request.url?.path, "/rest/v1/ride_signups")
        XCTAssertEqual(c.myRides.map(\.id), ["R1"])
        XCTAssertEqual(c.mySignup?.status, .registered)
        XCTAssertTrue(c.statusMessage?.text.contains("ABC234") == true)
        XCTAssertEqual(c.statusMessage?.tone, .success, "「已開團」為成功提示")
        XCTAssertFalse(c.isBusy)
    }

    @MainActor
    func test_create_cancelledDuring409Retry_stopsRetrying() async {
        // 第一次 409 回應前取消 task：不得再換碼重試
        let canceller = TaskCanceller()
        TeamStubURLProtocol.reset(Array(repeating: TeamStubURLProtocol.Stub(status: 409, body: #"{"code":"23505"}"#),
                                        count: 5) + [created],
                                  onRequest: { i in if i == 0 { canceller.cancel() } })
        let c = makeController()
        let task = Task { () -> Bool in
            let r = await c.createRide(validDraft())
            return r.outcome == nil
        }
        canceller.set { task.cancel() }   // task 在 MainActor 上，本行執行完前尚未開始
        let noOutcome = await task.value
        XCTAssertTrue(noOutcome)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "取消後不再重試")
        XCTAssertTrue(c.myRides.isEmpty)
        XCTAssertFalse(c.isBusy)
    }

    @MainActor
    func test_isBusy_blocksReentrantOperations() async throws {
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]")], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        let c = makeController()
        let first = Task { await c.findRide(code: "ABC234") }
        var released = false
        defer { if !released { gate.signal() } }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        XCTAssertTrue(c.isBusy)

        // 進行中再按：查團 / 開團 / 報名 / 取消都不得發出第二個請求
        let again = await c.findRide(code: "XYZ789")
        XCTAssertNil(again)
        let create = await c.createRide(validDraft())
        XCTAssertNil(create.outcome)
        XCTAssertTrue(create.issues.isEmpty)
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        await c.signUp(r)
        await c.cancelSignup(r)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)

        gate.signal()
        released = true
        _ = await first.value
        XCTAssertFalse(c.isBusy)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        let q = URLComponents(url: TeamStubURLProtocol.requests[0].request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "code" }?.value
        XCTAssertEqual(q, "eq.ABC234")
    }

    @MainActor
    func test_create_conflictFiveTimes_stopsAtLimit() async throws {
        TeamStubURLProtocol.reset(Array(repeating: TeamStubURLProtocol.Stub(status: 409, body: ""), count: 6))
        let c = makeController()
        let r = await c.createRide(validDraft())
        XCTAssertNil(r.outcome)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, GroupRideController.maxCodeAttempts)
        XCTAssertEqual(GroupRideController.maxCodeAttempts, 5)
        XCTAssertTrue(try XCTUnwrap(r.error).contains("409"))
        XCTAssertTrue(c.myRides.isEmpty)
    }

    @MainActor
    func test_create_autoSignupFails_keepsRideAndAllowsRetry() async {
        TeamStubURLProtocol.reset([created, .init(status: 500, body: "boom")])
        let c = makeController()
        let r = await c.createRide(validDraft())
        XCTAssertEqual(r.outcome?.leaderSignedUp, false, "不假裝全成功")
        XCTAssertEqual(r.outcome?.ride.code, "ABC234")
        XCTAssertEqual(c.myRides.map(\.id), ["R1"], "團已建立，保留在我的約騎")
        XCTAssertEqual(c.detailRide?.id, "R1")
        let msg = c.detailMessage?.text ?? ""
        XCTAssertEqual(c.detailMessage?.tone, .warning)
        XCTAssertEqual(c.statusMessage?.tone, .warning, "團長尚未完成報名不算全成功")
        XCTAssertTrue(msg.contains("ABC234"))
        XCTAssertTrue(msg.contains("重試"))
        XCTAssertFalse(msg.contains("boom"))
        guard let createdRide = r.outcome?.ride else { return XCTFail("應回傳已建立的團") }
        XCTAssertEqual(c.signupAction(for: createdRide), .signUp, "團長可重試報名")

        // 重試報名成功 → 團長鎖定（不可取消）
        TeamStubURLProtocol.reset([
            .init(status: 201, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ])
        await c.signUp(createdRide)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
        XCTAssertEqual(c.signupAction(for: createdRide), .leaderLocked)

        // 團長取消：本機擋下，不發請求
        TeamStubURLProtocol.reset()
        await c.cancelSignup(createdRide)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertEqual(c.detailMessage, .info("團長不能取消自己的報名"), "說明性提示，不是錯誤")
    }

    @MainActor
    func test_create_autoSignupTableMissing_noDoublePeriod() async {
        TeamStubURLProtocol.reset([
            created,
            .init(status: 404, body: #"{"code":"PGRST205","message":"Could not find the table 'public.ride_signups' in the schema cache"}"#),
        ])
        let c = makeController()
        _ = await c.createRide(validDraft())
        let msg = c.detailMessage?.text ?? ""
        XCTAssertTrue(msg.contains("尚未啟用"))
        XCTAssertFalse(msg.contains("。。"))
        XCTAssertFalse(msg.contains("PGRST"))
    }

    // MARK: 查團

    @MainActor
    func test_findRide_invalidCodeShowsHintWithoutRequest() async {
        let c = makeController()
        let r = await c.findRide(code: "abc12")
        XCTAssertNil(r)
        XCTAssertTrue(c.statusMessage?.text.contains("6 碼") == true)
        XCTAssertEqual(c.statusMessage?.tone, .warning)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_findRide_normalizesCodeAndReportsNotFound() async {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[]")])
        let c = makeController()
        let r = await c.findRide(code: " abc234\n")
        XCTAssertNil(r)
        let q = URLComponents(url: TeamStubURLProtocol.requests[0].request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "code" }?.value
        XCTAssertEqual(q, "eq.ABC234")
        XCTAssertTrue(c.statusMessage?.text.contains("找不到") == true)
        XCTAssertEqual(c.statusMessage?.tone, .warning)
    }

    @MainActor
    func test_findRide_networkErrorIsErrorTone() async {
        TeamStubURLProtocol.reset([.init(networkError: .notConnectedToInternet)])
        let c = makeController()
        _ = await c.findRide(code: "ABC234")
        XCTAssertEqual(c.statusMessage?.tone, .error)
        XCTAssertTrue(c.statusMessage?.text.hasPrefix("查詢團碼失敗") == true)
    }

    // MARK: 我的約騎

    @MainActor
    func test_loadMyRides_tableMissingShowsFriendlyMessage() async {
        TeamStubURLProtocol.reset([.init(status: 404, body: #"{"code":"PGRST205"}"#)])
        let c = makeController()
        await c.loadMyRides()
        XCTAssertEqual(c.listState, .failed(GroupRideErrorText.tableMissingMessage))
    }

    @MainActor
    func test_loadMyRides_failureKeepsExistingList() async {
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(GroupRideClientTests.rideJSON(id: "R1", code: "ABC234", start: nil, leader: "DEV-ME"))]"),
            .init(status: 200, body: "[]"),
            .init(networkError: .notConnectedToInternet),
        ])
        let c = makeController()
        await c.loadMyRides()
        XCTAssertEqual(c.listState, .loaded)
        XCTAssertEqual(c.myRides.map(\.id), ["R1"])
        await c.loadMyRides()
        XCTAssertEqual(c.myRides.map(\.id), ["R1"], "失敗不洗掉清單")
        guard case .failed(let msg) = c.listState else { return XCTFail("應為 failed") }
        XCTAssertTrue(msg.contains("網路"))
    }

    // MARK: 名單 / 輪詢 / 競態

    @MainActor
    func test_signups_pollFailureKeepsRoster() async {
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "A")),\(GroupRideClientTests.signupJSON(ride: "R1", device: "B"))]"),
            .init(status: 500, body: ""),
        ])
        let c = makeController()
        c.openDetail(ride(id: "R1", leader: "A"))
        await c.loadSignups(rideId: "R1")
        XCTAssertEqual(c.signups.count, 2)
        XCTAssertTrue(c.hasLoadedSignups)
        await c.loadSignups(rideId: "R1")
        XCTAssertEqual(c.signups.count, 2, "輪詢失敗保留名單")
        XCTAssertTrue(c.signupsError?.contains("名單更新失敗") == true)
        XCTAssertEqual(c.rosterRows(for: ride(id: "R1", leader: "A")).first?.isLeader, true)
    }

    @MainActor
    func test_race_staleRideRequestsIgnored() async {
        let c = makeController()
        c.openDetail(ride(id: "B", leader: "X"))
        await c.loadSignups(rideId: "A")
        await c.refreshDetail(rideId: "A")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "非目前顯示的團不發請求")
        c.closeDetail("A")
        XCTAssertEqual(c.detailRide?.id, "B", "舊頁 onDisappear 不清掉新團")
        c.closeDetail("B")
        XCTAssertNil(c.detailRide)
    }

    @MainActor
    func test_openDetail_switchingRideClearsPreviousRoster() async {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "A", device: "P"))]")])
        let c = makeController()
        c.openDetail(ride(id: "A", leader: "X"))
        await c.loadSignups(rideId: "A")
        XCTAssertEqual(c.signups.count, 1)
        c.openDetail(ride(id: "A", leader: "X"))
        XCTAssertEqual(c.signups.count, 1, "同一團重進不清空")
        c.openDetail(ride(id: "B", leader: "X"))
        XCTAssertTrue(c.signups.isEmpty)
        XCTAssertFalse(c.hasLoadedSignups)
    }

    @MainActor
    func test_poll_stopsWhenDetailNotShownOrCancelled() async {
        let c = makeController()
        await c.pollDetail(rideId: "A")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "未顯示詳情頁不輪詢")

        c.openDetail(ride(id: "A", leader: "X"))
        let task = Task { await c.pollDetail(rideId: "A", startImmediately: false) }
        task.cancel()
        await task.value
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "task 取消（離開頁面）即停止")
        XCTAssertEqual(GroupRideController.pollInterval, 10)
    }

    /// 隊友停在詳情頁：輪詢每輪同時重讀團狀態，團長出發後下一輪（≤10 秒）即看到已出發 + 追蹤車隊碼
    @MainActor
    func test_poll_refetchesRideStatus_memberSeesDeparted() async throws {
        let departedJSON = GroupRideClientTests.rideJSON(id: "R1", code: "ABC234", start: "2026-12-27T00:00:00Z", leader: "OTHER")
            .replacingOccurrences(of: #""status":"open""#, with: #""tracking_team_code":"0420","status":"departed""#)
        XCTAssertTrue(departedJSON.contains(#""status":"departed""#), "fixture 置換成功")
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(departedJSON)]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ])
        let c = makeController()
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        XCTAssertEqual(c.detailRide?.status, .open)
        let poll = Task { await c.pollDetail(rideId: "R1", startImmediately: true) }
        try await waitUntil { c.hasLoadedSignups }
        poll.cancel()
        await poll.value
        let paths = TeamStubURLProtocol.requests.map { $0.request.url?.path ?? "" }
        XCTAssertEqual(paths, ["/rest/v1/group_rides", "/rest/v1/ride_signups"], "輪詢一輪 = 團資訊 + 名單")
        XCTAssertEqual(c.detailRide?.status, .departed)
        XCTAssertEqual(c.detailRide?.trackingTeamCode, "0420")
        XCTAssertTrue(c.canJoinTracking(c.detailRide ?? r), "已報名隊友可加入追蹤")
    }

    /// 團資訊重讀失敗：保留既有 detailRide / 名單，錯誤顯示在 signupsError（不被名單成功洗掉）
    @MainActor
    func test_refreshDetail_rideFetchFailureKeepsRideAndRoster() async {
        TeamStubURLProtocol.reset([
            .init(status: 500, body: "boom"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "A"))]"),
        ])
        let c = makeController()
        let r = ride(id: "R1", leader: "A")
        c.openDetail(r)
        await c.refreshDetail(rideId: "R1")
        XCTAssertEqual(c.detailRide, r, "失敗不洗掉現有團資訊")
        XCTAssertEqual(c.signups.count, 1)
        XCTAssertTrue(c.signupsError?.contains("更新團資訊失敗") == true, c.signupsError ?? "nil")
    }

    @MainActor
    func test_nonLeader_cancelThenResignUp() async {
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME", status: "cancelled"))]"),
            .init(status: 200, body: "[]"),
        ])
        let c = makeController()
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        await c.loadSignups(rideId: "R1")
        XCTAssertEqual(c.signupAction(for: r), .cancel)
        await c.cancelSignup(r)
        XCTAssertEqual(c.detailMessage, .success("已取消報名"))
        XCTAssertNil(c.mySignup, "重載名單只含 registered，自己已不在名單")
        XCTAssertEqual(c.signupAction(for: r), .signUp, "已取消可重新報名")
        XCTAssertTrue(c.rosterRows(for: r).isEmpty)
        XCTAssertEqual(TeamStubURLProtocol.requests[1].request.httpMethod, "POST", "取消走 upsert")
    }

    // MARK: 名單世代（晚到輪詢不蓋本機結果）

    @MainActor
    func test_generation_lateSignupsResponseDiscardedAfterReopen() async throws {
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "A")),\(GroupRideClientTests.signupJSON(ride: "R1", device: "B"))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        let c = makeController()
        let r = ride(id: "R1", leader: "A")
        c.openDetail(r)
        let poll = Task { await c.loadSignups(rideId: "R1") }
        var released = false
        defer { if !released { gate.signal() } }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }

        let before = c.signupsGeneration
        c.openDetail(r)   // 同一團重進（例如回到前景）：世代遞增，舊請求作廢
        XCTAssertGreaterThan(c.signupsGeneration, before)
        gate.signal()
        released = true
        await poll.value
        XCTAssertTrue(c.signups.isEmpty, "晚到的舊回應不得套用")
        XCTAssertFalse(c.hasLoadedSignups)
    }

    @MainActor
    func test_generation_localWriteBumpsAndCloseDetailBumps() async {
        TeamStubURLProtocol.reset([
            .init(status: 201, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ])
        let c = makeController()
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        let g0 = c.signupsGeneration
        await c.signUp(r)
        XCTAssertGreaterThan(c.signupsGeneration, g0, "本機報名寫入遞增世代")
        XCTAssertEqual(c.mySignup?.status, .registered)
        XCTAssertEqual(c.detailMessage?.tone, .success)
        let g1 = c.signupsGeneration
        c.closeDetail("R1")
        XCTAssertGreaterThan(c.signupsGeneration, g1)
    }

    // MARK: 操作後立刻返回首頁：我的約騎仍正確

    @MainActor
    func test_signUp_leavingDetailMidRequest_stillUpdatesMyRides() async throws {
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 201, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        let c = makeController()
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        let t = Task { await c.signUp(r) }
        var released = false
        defer { if !released { gate.signal() } }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        c.closeDetail("R1")   // 使用者返回首頁
        gate.signal()
        released = true
        await t.value
        XCTAssertEqual(c.myRides.map(\.id), ["R1"], "報名成功即加入我的約騎，不受詳情頁關閉影響")
        XCTAssertNil(c.detailMessage, "已離開詳情頁，不寫詳情提示")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "已離開不再重讀名單")
    }

    @MainActor
    func test_cancelSignup_leavingDetailMidRequest_stillRemovesFromMyRides() async throws {
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 201, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME"))]"),
        ])
        let c = makeController()
        let r = ride(id: "R1", leader: "OTHER")
        c.openDetail(r)
        await c.signUp(r)                    // #0 POST、#1 重讀名單
        XCTAssertEqual(c.myRides.map(\.id), ["R1"])
        await c.loadSignups(rideId: "R1")    // #2
        XCTAssertEqual(c.signupAction(for: r), .cancel)

        // 與前置請求次數解耦：重設 stub，取消請求為新序列第 0 筆並卡住
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(GroupRideClientTests.signupJSON(ride: "R1", device: "DEV-ME", status: "cancelled"))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        let t = Task { await c.cancelSignup(r) }   // PATCH（卡住）
        var released = false
        defer { if !released { gate.signal() } }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        c.closeDetail("R1")
        gate.signal()
        released = true
        await t.value
        XCTAssertTrue(c.myRides.isEmpty, "取消成功即移出我的約騎，不受詳情頁關閉影響")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "已離開不再重讀名單")
    }

    // MARK: Deep link 消費（App 層 task；selectedRide / 開團表單旗標由控制器持有）

    @MainActor
    private func makeDeepLinkController() -> GroupRideController {
        let c = makeController()
        c.deepLinkTransitionDelayNanos = 1_000_000
        c.deepLinkPollNanos = 5_000_000
        return c
    }

    @MainActor
    func test_deepLink_noPending_returnsWithoutRequest() async {
        let c = makeDeepLinkController()
        c.isCreateSheetActive = true   // 無 pending 時不得進入等待迴圈（否則此處會卡住）
        await c.openPendingDeepLink()
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertNil(c.selectedRide)
        XCTAssertNil(c.statusMessage)
    }

    @MainActor
    func test_deepLink_whileOtherDetailShown_switchesToNewRide() async {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(GroupRideClientTests.rideJSON(id: "R2", code: "XYZ789", start: "2026-12-27T00:00:00Z"))]")])
        let c = makeDeepLinkController()
        let shown = ride(id: "R1", leader: "OTHER")
        c.selectedRide = shown          // 詳情頁蓋住約騎首頁
        c.openDetail(shown)
        c.receiveDeepLink(.ride(code: "XYZ789"))
        await c.openPendingDeepLink()
        XCTAssertEqual(c.selectedRide?.id, "R2", "詳情頁顯示中收到別團連結：切到新團")
        XCTAssertNil(c.pendingDeepLink)
        XCTAssertNil(c.statusMessage, "成功後不殘留「正在開啟」")
    }

    @MainActor
    func test_deepLink_sameRideFailure_errorShownOnDetail() async {
        TeamStubURLProtocol.reset([.init(status: 500, body: "")])
        let c = makeDeepLinkController()
        let shown = ride(id: "R1", leader: "OTHER")   // code ABC234
        c.selectedRide = shown
        c.openDetail(shown)
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-X"))
        await c.openPendingDeepLink()
        XCTAssertEqual(c.selectedRide?.id, "R1", "同團失敗不退頁")
        XCTAssertNil(c.statusMessage, "首頁不留錯誤")
        XCTAssertNotNil(c.detailMessage, "錯誤顯示在詳情頁")
        XCTAssertNil(c.pendingDeepLink, "已消費，按返回不會被彈回詳情")
        XCTAssertNil(c.pendingCheckin, "失敗丟棄同團待點名")
    }

    @MainActor
    func test_deepLink_waitsForCreateSheetThenOpens() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(GroupRideClientTests.rideJSON(id: "R2", code: "XYZ789", start: "2026-12-27T00:00:00Z"))]")])
        let c = makeDeepLinkController()
        c.isCreateSheetActive = true
        c.receiveDeepLink(.ride(code: "XYZ789"))
        let t = Task { await c.openPendingDeepLink() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(c.pendingDeepLink, "表單忙碌中不取連結")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertNil(c.selectedRide)

        // 建團成功後 onDismiss push 自己的團，同時放下旗標；等待中的連結接續開啟並切到連結的團
        c.selectedRide = ride(id: "R1", leader: "DEV-ME")
        c.isCreateSheetActive = false
        await t.value
        XCTAssertEqual(c.selectedRide?.id, "R2")
        XCTAssertNil(c.pendingDeepLink)
    }

    @MainActor
    func test_deepLink_cancelledWhileWaitingBySupersedingLink_keepsNewPending() async throws {
        let c = makeDeepLinkController()
        c.isCreateSheetActive = true
        c.receiveDeepLink(.ride(code: "ABC234"))
        let t = Task { await c.openPendingDeepLink() }
        try await Task.sleep(nanoseconds: 30_000_000)
        // 等待中收到新連結：token 遞增使 AppView 的消費 task 重啟（舊 task 被取消）
        c.receiveDeepLink(.checkin(code: "XYZ789", deviceId: "DEV-X"))
        t.cancel()
        await t.value
        XCTAssertEqual(c.pendingDeepLink, .checkin(code: "XYZ789", deviceId: "DEV-X"),
                       "舊 task 取消收尾不得清掉新連結")
        XCTAssertEqual(c.pendingCheckin, GroupRidePendingCheckin(code: "XYZ789", deviceId: "DEV-X"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_leaveGroupRideRoute_clearsSelectionSheetFlagAndPending() {
        let c = makeController()
        c.selectedRide = ride(id: "R1", leader: "OTHER")
        c.isCreateSheetActive = true
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-X"))
        c.leaveGroupRideRoute()
        XCTAssertNil(c.selectedRide)
        XCTAssertFalse(c.isCreateSheetActive)
        XCTAssertNil(c.pendingDeepLink, "主動離開約騎頁：放棄未開啟的連結，不會被彈回")
        XCTAssertNil(c.pendingCheckin)
        XCTAssertEqual(c.deepLinkToken, 1, "清除不動 token")
    }

    @MainActor
    func test_leaveGroupRideRoute_whileWaiting_doesNotReviveAndNewLinkKept() async throws {
        let c = makeDeepLinkController()
        c.isCreateSheetActive = true
        c.receiveDeepLink(.ride(code: "ABC234"))
        let t = Task { await c.openPendingDeepLink() }
        try await Task.sleep(nanoseconds: 30_000_000)
        // 等待中切離 .groupRide：AppView 先呼叫 leaveGroupRideRoute，task key 變更隨後取消舊 task
        c.leaveGroupRideRoute()
        t.cancel()
        await t.value
        XCTAssertNil(c.pendingDeepLink, "舊等待 task 收尾不讓已清除的連結復活")
        XCTAssertNil(c.pendingCheckin)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertNil(c.selectedRide)

        // 離開後才收到的新連結照常保存（AppView 會再導回約騎頁消費）
        c.receiveDeepLink(.checkin(code: "XYZ789", deviceId: "DEV-X"))
        XCTAssertEqual(c.pendingDeepLink, .checkin(code: "XYZ789", deviceId: "DEV-X"))
        XCTAssertNotNil(c.pendingCheckin)
        XCTAssertEqual(c.deepLinkToken, 2)
    }

    @MainActor
    func test_deepLink_otherRideFailureWhileDetailShown_popsToHomeWithError() async {
        TeamStubURLProtocol.reset([.init(status: 500, body: "")])
        let c = makeDeepLinkController()
        let shown = ride(id: "R1", leader: "OTHER")   // code ABC234
        c.selectedRide = shown
        c.openDetail(shown)
        c.receiveDeepLink(.checkin(code: "XYZ789", deviceId: "DEV-X"))
        await c.openPendingDeepLink()
        XCTAssertNil(c.selectedRide, "別團查詢失敗：退回約騎首頁")
        XCTAssertNotNil(c.statusMessage, "首頁顯示錯誤")
        XCTAssertNotEqual(c.statusMessage, .info("正在開啟約騎 XYZ789…"), "不殘留「正在開啟」")
        XCTAssertNil(c.pendingDeepLink, "已消費，不會再次開啟")
        XCTAssertNil(c.pendingCheckin, "失敗丟棄該團待點名")
    }

    func test_route_deepLinkReevaluatedOnlyWhenLeavingLiveDashboard() {
        let live: [AppRoute] = [.live(nil), .runningLive(nil), .cyclingLive(nil), .ergLive(nil)]
        let other: [AppRoute] = [.dashboard, .workout, .records, .groupRide, .teamTracking, .settings]
        for l in live {
            XCTAssertTrue(l.isLiveDashboard)
            for o in other {
                XCTAssertTrue(AppRoute.shouldReevaluateDeepLink(old: l, new: o), "運動結束離開儀表板：重評")
                XCTAssertFalse(AppRoute.shouldReevaluateDeepLink(old: o, new: l), "進入儀表板不重評")
            }
        }
        for o in other {
            XCTAssertFalse(o.isLiveDashboard)
            for p in other where p != o {
                XCTAssertFalse(AppRoute.shouldReevaluateDeepLink(old: o, new: p), "一般切頁（含離開約騎頁）不重評")
            }
        }
        XCTAssertFalse(AppRoute.shouldReevaluateDeepLink(old: .cyclingLive(nil), new: .runningLive(nil)))
    }

    // MARK: 伺服器固定內建

    @MainActor
    func test_builtIn_ignoresCustomServerInUserDefaults() throws {
        let std = UserDefaults.standard
        let urlKey = TeamSupabaseConfig.defaultsURLKey
        let keyKey = TeamSupabaseConfig.defaultsAnonKeyKey
        let oldURL = std.object(forKey: urlKey)
        let oldKey = std.object(forKey: keyKey)
        defer {
            if let oldURL { std.set(oldURL, forKey: urlKey) } else { std.removeObject(forKey: urlKey) }
            if let oldKey { std.set(oldKey, forKey: keyKey) } else { std.removeObject(forKey: keyKey) }
        }
        std.set("https://custom-override.supabase.co", forKey: urlKey)
        std.set("sb_publishable_custom_override_key_0000", forKey: keyKey)

        let client = try XCTUnwrap(GroupRideSupabaseClient.builtIn())
        XCTAssertEqual(client.base.config.url.absoluteString, TeamSupabaseConfig.builtInURL)
        XCTAssertEqual(client.base.config.anonKey, TeamSupabaseConfig.builtInPublishableKey)

        // 控制器 App 端 init：注入的 defaults 也寫了自訂伺服器，仍連內建
        let d = makeDefaults()
        d.set("https://custom-override.supabase.co", forKey: urlKey)
        d.set("sb_publishable_custom_override_key_0000", forKey: keyKey)
        XCTAssertEqual(GroupRideController(defaults: d).serverURL?.absoluteString, TeamSupabaseConfig.builtInURL)
        // 對照：同一組 defaults 走一般解析會選到自訂伺服器（證明上面的覆寫值確實有效、只是被約騎忽略）
        XCTAssertEqual(TeamSupabaseConfig.resolveWithSource(defaultsURL: d.string(forKey: urlKey),
                                                            defaultsKey: d.string(forKey: keyKey),
                                                            plist: nil)?.source, .custom)
    }

    // MARK: Helpers

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待逾時"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// URLProtocol hook（背景執行緒）取消 MainActor 上的 Task 用
private final class TaskCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var requested = false

    func set(_ action: @escaping () -> Void) {
        lock.lock()
        self.action = action
        let fire = requested
        lock.unlock()
        if fire { action() }
    }

    func cancel() {
        lock.lock()
        requested = true
        let a = action
        lock.unlock()
        a?()
    }
}

// MARK: - 約騎邀請：分享文字 / 邀請 QR / Deep link 路由與 pending

final class GroupRideInviteTests: XCTestCase {

    private let taipei = TimeZone(identifier: "Asia/Taipei")!
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-25 12:00 台北（週五）
    private let now = GroupRideInviteTests.iso("2026-12-25T04:00:00Z")
    private let landing = "https://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234"

    private static func iso(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)!
    }

    private func fullRide(code: String = "abc234") -> GroupRide {
        GroupRide(id: "R1", code: code, title: "週日碧潭",
                  startAt: Self.iso("2026-12-26T23:30:00Z"),     // 台北 12/27（週日）07:30
                  meetingPoint: "碧潭\n吊橋  停車場",
                  intensity: .hard, distanceMeters: 62_300, ascentMeters: 850,
                  leaderDeviceId: "DEV-L")
    }

    private func bareRide(code: String = "ABC234") -> GroupRide {
        GroupRide(id: "R2", code: code, title: "  \n ", leaderDeviceId: "DEV-L")
    }

    // MARK: 分享文字

    func test_shareText_allFields_exactOutput() {
        let text = GroupRideShareText.make(ride: fullRide(), timeZone: taipei, now: now)
        XCTAssertEqual(text, """
        【約騎邀請】週日碧潭
        時間：12月27日（週日）07:30
        集合：碧潭 吊橋 停車場
        強度：強力
        路線：62.3 km・爬升 850 m
        團碼：ABC234
        查看 / 報名：\(landing)
        """)
        XCTAssertEqual(GroupRideShareText.subject(for: fullRide()), "約騎邀請：週日碧潭")
    }

    func test_shareText_missingFields_omitsLinesWithoutBlankOrNil() {
        let text = GroupRideShareText.make(ride: bareRide(), timeZone: taipei, now: now)
        XCTAssertEqual(text, """
        【約騎邀請】未命名約騎
        時間：時間未定
        強度：穩定
        團碼：ABC234
        查看 / 報名：\(landing)
        """)
        XCTAssertFalse(text.contains("\n\n"))
        XCTAssertFalse(text.contains("nil"))
        XCTAssertFalse(text.contains("集合"))
        XCTAssertFalse(text.contains("路線"))
        XCTAssertFalse(text.hasSuffix("\n"))
        XCTAssertEqual(GroupRideShareText.subject(for: bareRide()), "約騎邀請：未命名約騎")
    }

    func test_shareText_invalidCode_noCodeLineAndNoLink() {
        let r = bareRide(code: "ABC1")
        let text = GroupRideShareText.make(ride: r, timeZone: taipei, now: now)
        XCTAssertFalse(text.contains("團碼"))
        XCTAssertFalse(text.contains("https://"))
        XCTAssertNil(GroupRideInvite.landingURL(for: r))
        XCTAssertNil(GroupRideInvite.qrPayload(for: r))
        XCTAssertNil(GroupRideQRCode.makeCGImage(for: r))
    }

    func test_timeText_fixedTimeZoneAndYearRule() {
        let d = Self.iso("2026-12-26T16:05:00Z")
        XCTAssertEqual(GroupRideShareText.timeText(d, timeZone: taipei, now: now), "12月27日（週日）00:05")
        XCTAssertEqual(GroupRideShareText.timeText(d, timeZone: utc, now: now), "12月26日（週六）16:05")
        // 跨年才顯示年份
        XCTAssertEqual(GroupRideShareText.timeText(Self.iso("2027-01-01T23:30:00Z"), timeZone: taipei, now: now),
                       "2027年1月2日（週六）07:30")
        XCTAssertEqual(GroupRideShareText.timeText(nil, timeZone: taipei, now: now), "時間未定")
    }

    func test_routeText_partialAndInvalidValues() {
        XCTAssertEqual(GroupRideShareText.routeText(distanceMeters: 10_000, ascentMeters: nil), "10.0 km")
        XCTAssertEqual(GroupRideShareText.routeText(distanceMeters: nil, ascentMeters: 420.4), "爬升 420 m")
        XCTAssertEqual(GroupRideShareText.routeText(distanceMeters: .nan, ascentMeters: 0), "爬升 0 m")
        XCTAssertNil(GroupRideShareText.routeText(distanceMeters: nil, ascentMeters: nil))
        XCTAssertNil(GroupRideShareText.routeText(distanceMeters: 0, ascentMeters: -5))
        XCTAssertNil(GroupRideShareText.routeText(distanceMeters: .infinity, ascentMeters: .nan))
    }

    func test_routeTextAndAscentText_negativeZeroNeverPrintsMinusZero() {
        let route = GroupRideShareText.routeText(distanceMeters: nil, ascentMeters: -0.0)
        XCTAssertEqual(route, "爬升 0 m")
        XCTAssertFalse(route?.contains("-0") ?? true)
        XCTAssertEqual(GroupRideShareText.routeText(distanceMeters: 5_000, ascentMeters: -0.0), "5.0 km・爬升 0 m")

        let ascent = GroupRideFormat.ascentText(-0.0)
        XCTAssertEqual(ascent, "0 m")
        XCTAssertFalse(ascent?.contains("-0") ?? true)
        XCTAssertEqual(GroupRideFormat.ascentText(0), "0 m")
        XCTAssertNil(GroupRideFormat.ascentText(-0.5))
    }

    func test_deepLinkFailurePlan_decisions() {
        typealias P = GroupRideDeepLinkFailurePlan
        // 被新連結取代：不論是否已標記取消、停在哪頁，都不動待點名與畫面
        XCTAssertEqual(P.decide(cancelled: true, tokenChanged: true, failedCode: "ABC234", shownRideCode: nil), .superseded)
        XCTAssertEqual(P.decide(cancelled: false, tokenChanged: true, failedCode: "ABC234", shownRideCode: "XYZ789"), .superseded)
        // 同一連結被取消（離開約騎頁）
        XCTAssertEqual(P.decide(cancelled: true, tokenChanged: false, failedCode: "ABC234", shownRideCode: nil), .abandoned)
        XCTAssertEqual(P.decide(cancelled: true, tokenChanged: false, failedCode: "ABC234", shownRideCode: "ABC234"), .abandoned,
                       "取消不退頁")
        XCTAssertEqual(P.decide(cancelled: true, tokenChanged: false, failedCode: "ABC234", shownRideCode: "XYZ789"), .abandoned,
                       "看別團時被取消（切離約騎 route）也不退頁")
        // 失敗：首頁 / 別團詳情退回首頁 / 同團詳情留在原頁（團碼大小寫不敏感）
        XCTAssertEqual(P.decide(cancelled: false, tokenChanged: false, failedCode: "ABC234", shownRideCode: nil), .showOnHome)
        XCTAssertEqual(P.decide(cancelled: false, tokenChanged: false, failedCode: "ABC234", shownRideCode: "XYZ789"), .popToHome)
        XCTAssertEqual(P.decide(cancelled: false, tokenChanged: false, failedCode: "ABC234", shownRideCode: "abc234"), .showOnDetail)

        XCTAssertFalse(P.superseded.discardsCheckin)
        for plan in [P.abandoned, .showOnHome, .popToHome, .showOnDetail] {
            XCTAssertTrue(plan.discardsCheckin, "\(plan)")
        }
    }

    func test_singleLine_collapsesBreaksAndEmpty() {
        XCTAssertEqual(GroupRideShareText.singleLine("  a\r\nb\t c  "), "a b c")
        XCTAssertNil(GroupRideShareText.singleLine(" \n\t "))
        XCTAssertNil(GroupRideShareText.singleLine(nil))
    }

    // MARK: 邀請 QR

    func test_qrPayload_isLandingURL_uppercased() {
        XCTAssertEqual(GroupRideInvite.qrPayload(for: fullRide(code: "abc234")), landing)
        XCTAssertEqual(GroupRideInvite.landingURL(for: fullRide())?.absoluteString, landing)
        // QR 內容可被 App 自己解析回同一團
        XCTAssertEqual(GroupRideLink.parse(landing), .ride(code: "ABC234"))
    }

    func test_qrImage_nonNilSquareIntegerScaled() throws {
        let one = try XCTUnwrap(GroupRideQRCode.makeCGImage(from: landing, scale: 1))
        let ten = try XCTUnwrap(GroupRideQRCode.makeCGImage(from: landing, scale: 10))
        XCTAssertEqual(one.width, one.height)
        XCTAssertGreaterThanOrEqual(one.width, 21, "至少 version 1 的 21 模組")
        XCTAssertEqual(ten.width, one.width * 10, "整數倍放大")
        XCTAssertEqual(ten.height, one.height * 10)
        XCTAssertNotNil(GroupRideQRCode.makeCGImage(for: fullRide()))
    }

    func test_qrImage_whiteBackgroundBlackModules() throws {
        let img = try XCTUnwrap(GroupRideQRCode.makeCGImage(from: landing, scale: 4))
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        XCTAssertTrue(drawn)
        // 左上角為留白（白）
        XCTAssertGreaterThan(px[0], 240); XCTAssertGreaterThan(px[1], 240); XCTAssertGreaterThan(px[2], 240)
        XCTAssertEqual(px[3], 255, "不透明")
        var dark = 0, light = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let isDark = px[i] < 16 && px[i + 1] < 16 && px[i + 2] < 16
            let isLight = px[i] > 240 && px[i + 1] > 240 && px[i + 2] > 240
            XCTAssertTrue(isDark || isLight, "只有黑白兩色（nearest 取樣無灰階邊）")
            if isDark { dark += 1 } else if isLight { light += 1 }
            if !(isDark || isLight) { break }
        }
        XCTAssertGreaterThan(dark, 0)
        XCTAssertGreaterThan(light, 0)
    }

    func test_qrImage_invalidInputsReturnNil() {
        XCTAssertNil(GroupRideQRCode.makeCGImage(from: ""))
        XCTAssertNil(GroupRideQRCode.makeCGImage(from: landing, scale: 0))
        XCTAssertNil(GroupRideQRCode.makeCGImage(from: landing, scale: 65))
        XCTAssertNil(GroupRideQRCode.makeCGImage(from: String(repeating: "a", count: GroupRideQRCode.maxPayloadBytes + 1)))
        XCTAssertEqual(GroupRideQRCode.correctionLevel, "M")
    }

    // MARK: Deep link 路由決策

    func test_router_validLink_byMode() throws {
        let url = try XCTUnwrap(URL(string: "bonkfree://ride/ABC234"))
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: .roadCycling, isBusy: false),
                       .openGroupRide(switchToRoadCycling: false))
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: .running, isBusy: false),
                       .openGroupRide(switchToRoadCycling: true))
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: .dragonBoat, isBusy: false),
                       .openGroupRide(switchToRoadCycling: true))
        let checkin = try XCTUnwrap(URL(string: "bonkfree://checkin/abc234/DEV-1"))
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: checkin, currentMode: .running, isBusy: false),
                       .openGroupRide(switchToRoadCycling: true))
        let web = try XCTUnwrap(URL(string: landing))
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: web, currentMode: .roadCycling, isBusy: false),
                       .openGroupRide(switchToRoadCycling: false))
    }

    func test_router_busyWaitsWithoutSwitchingMode() throws {
        let url = try XCTUnwrap(URL(string: "bonkfree://ride/ABC234"))
        for mode in [SportMode.roadCycling, .running, .dragonBoat] {
            XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: mode, isBusy: true), .wait)
        }
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: GroupRideLink.ride(code: "ABC234"),
                                                      currentMode: .running, isBusy: true), .wait)
    }

    func test_router_invalidOrMissingLinkIgnored() throws {
        let bad = ["bonkfree://ride/ABC1", "bonkfree://ride/ABC234/extra", "bonkfree://other/ABC234",
                   "bonkfree://checkin/ABC234", "https://example.com/functions/v1/ride?code=ABC234",
                   "http://bvzbquogprcfkidvthti.supabase.co/functions/v1/ride?code=ABC234", "mailto:a@b.c"]
        for s in bad {
            let url = try XCTUnwrap(URL(string: s), s)
            XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: .roadCycling, isBusy: false), .ignore, s)
            XCTAssertEqual(GroupRideDeepLinkRouter.action(for: url, currentMode: .running, isBusy: true), .ignore, s)
        }
        XCTAssertEqual(GroupRideDeepLinkRouter.action(for: nil as GroupRideLink?, currentMode: .roadCycling, isBusy: false),
                       .ignore)
    }

    /// 先切公路車、再設 .groupRide：onChange(sportMode) 的導回規則不得把約騎頁導回首頁
    func test_modeChangeRule_keepsGroupRideAfterSwitchToRoadCycling() {
        XCTAssertEqual(AppRoute.resolvedAfterModeChange(current: .groupRide, newMode: .roadCycling), .groupRide)
        XCTAssertEqual(AppRoute.resolvedAfterModeChange(current: .groupRide, newMode: .running), .dashboard)
    }

    func test_rideCode_forBothLinkKinds() {
        XCTAssertEqual(GroupRideLink.ride(code: "ABC234").rideCode, "ABC234")
        XCTAssertEqual(GroupRideLink.checkin(code: "XYZ789", deviceId: "D").rideCode, "XYZ789")
    }

    // MARK: Inbox（pending 保存 / 消費）

    func test_inbox_linkConsumedOnce_tokenStable() {
        var box = GroupRideDeepLinkInbox()
        XCTAssertEqual(box.token, 0)
        XCTAssertNil(box.takeLink())
        box.receive(.ride(code: "ABC234"))
        XCTAssertEqual(box.token, 1)
        XCTAssertEqual(box.pendingLink, .ride(code: "ABC234"))
        XCTAssertEqual(box.takeLink(), .ride(code: "ABC234"))
        XCTAssertNil(box.takeLink(), "同一連結只消費一次")
        XCTAssertEqual(box.token, 1, "消費不改 token（不取消畫面 task）")
        // 相同內容再次收到仍遞增 token（熱啟動重複點同一連結要能再開）
        box.receive(.ride(code: "ABC234"))
        XCTAssertEqual(box.token, 2)
        box.discardLink()
        XCTAssertNil(box.pendingLink)
        XCTAssertEqual(box.token, 2)
    }

    func test_inbox_keepsOnlyLatestLink() {
        var box = GroupRideDeepLinkInbox()
        box.receive(.ride(code: "ABC234"))
        box.receive(.ride(code: "XYZ789"))
        XCTAssertEqual(box.takeLink(), .ride(code: "XYZ789"))
        XCTAssertNil(box.takeLink())
    }

    func test_inbox_checkinTakenOnlyForMatchingRide() {
        var box = GroupRideDeepLinkInbox()
        box.receive(.checkin(code: "ABC234", deviceId: "DEV-X"))
        XCTAssertEqual(box.pendingCheckin, GroupRidePendingCheckin(code: "ABC234", deviceId: "DEV-X"))
        // 點名連結也會開詳情
        XCTAssertEqual(box.takeLink(), .checkin(code: "ABC234", deviceId: "DEV-X"))
        XCTAssertNotNil(box.pendingCheckin, "取走連結不影響待點名")
        XCTAssertNil(box.takeCheckin(rideCode: "XYZ789"))
        XCTAssertNotNil(box.pendingCheckin, "團碼不符不清除")
        XCTAssertEqual(box.takeCheckin(rideCode: "abc234"), GroupRidePendingCheckin(code: "ABC234", deviceId: "DEV-X"),
                       "伺服器團碼大小寫不同仍視為同團")
        XCTAssertNil(box.takeCheckin(rideCode: "ABC234"), "只取出一次")
    }

    func test_inbox_rideLinkClearsCheckin_discardOnlyMatching() {
        var box = GroupRideDeepLinkInbox()
        box.receive(.checkin(code: "ABC234", deviceId: "DEV-X"))
        box.receive(.ride(code: "XYZ789"))
        XCTAssertNil(box.pendingCheckin, "新的 ride 連結取代舊的待點名")

        box.receive(.checkin(code: "ABC234", deviceId: "DEV-X"))
        box.discardCheckin(code: "XYZ789")
        XCTAssertNotNil(box.pendingCheckin)
        box.discardCheckin(code: "abc234")
        XCTAssertNil(box.pendingCheckin)
    }

    func test_inbox_clearPending_keepsToken() {
        var box = GroupRideDeepLinkInbox()
        box.receive(.checkin(code: "ABC234", deviceId: "DEV-X"))
        box.clearPending()
        XCTAssertNil(box.pendingLink)
        XCTAssertNil(box.pendingCheckin)
        XCTAssertEqual(box.token, 1, "不動 token（不重啟消費 task）")
        box.receive(.ride(code: "XYZ789"))
        XCTAssertEqual(box.token, 2)
        XCTAssertEqual(box.pendingLink, .ride(code: "XYZ789"), "清除後新連結照常保存")
    }

    // MARK: 個人點名 QR

    func test_personalQR_payloadIsCheckinURLAndRoundTrips() throws {
        let r = GroupRide(id: "R1", code: "abc234", title: "團", leaderDeviceId: "DEV-L")
        let payload = try XCTUnwrap(GroupRidePersonalQR.payload(ride: r, deviceId: "DEV-ME"))
        XCTAssertEqual(payload, "bonkfree://checkin/ABC234/DEV-ME", "團碼轉大寫")
        XCTAssertEqual(GroupRideLink.parse(payload), .checkin(code: "ABC234", deviceId: "DEV-ME"))
        XCTAssertNil(GroupRidePersonalQR.payload(ride: r, deviceId: "bad id"), "非法 device_id 不產生")
        XCTAssertNil(GroupRidePersonalQR.payload(ride: GroupRide(id: "R1", code: "ABC123", title: "", leaderDeviceId: ""),
                                                 deviceId: "DEV-ME"))
    }

    // MARK: 控制器（pending 消費 / 詳情頁提示）

    @MainActor
    private func makeController(deviceId: String = "DEV-ME") -> GroupRideController {
        let name = "GroupRideInviteTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        d.set(deviceId, forKey: TeamTrackingController.deviceIdKey)
        d.set("阿明", forKey: TeamTrackingController.nicknameKey)
        return GroupRideController(defaults: d, client: nil)
    }

    @MainActor
    func test_controller_deepLinkConsumedOnce() {
        let c = makeController()
        XCTAssertEqual(c.deepLinkToken, 0)
        c.receiveDeepLink(.ride(code: "ABC234"))
        XCTAssertEqual(c.deepLinkToken, 1)
        XCTAssertEqual(c.pendingDeepLink, .ride(code: "ABC234"))
        XCTAssertEqual(c.takePendingDeepLink(), .ride(code: "ABC234"))
        XCTAssertNil(c.takePendingDeepLink())
        XCTAssertNil(c.pendingDeepLink)
        XCTAssertEqual(c.deepLinkToken, 1)
    }

    @MainActor
    func test_controller_pendingCheckin_notConsumedWithoutLookup() async {
        // 詳情頁不再自行消費：只有 processPendingCheckin（openPendingDeepLink 查團成功後）會取出
        let c = makeController()
        let r = GroupRide(id: "R1", code: "ABC234", title: "團", leaderDeviceId: "DEV-ME")
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-OTHER"))
        c.openDetail(r)
        XCTAssertNotNil(c.pendingCheckin, "開詳情不消費")
        XCTAssertNil(c.detailMessage)
        // client == nil：取出後無法查名單，不寫入、不假裝完成
        await c.processPendingCheckin(for: r)
        XCTAssertNil(c.pendingCheckin)
        XCTAssertNil(c.checkinConfirmation)
    }

    @MainActor
    func test_controller_takePendingCheckin_matchesRideCodeOnly() {
        let c = makeController()
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-2"))
        XCTAssertNil(c.takePendingCheckin(rideCode: "XYZ789"))
        XCTAssertEqual(c.takePendingCheckin(rideCode: "ABC234"), GroupRidePendingCheckin(code: "ABC234", deviceId: "DEV-2"))
        XCTAssertNil(c.takePendingCheckin(rideCode: "ABC234"))

        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-3"))
        c.discardPendingCheckin(code: "ABC234")
        XCTAssertNil(c.pendingCheckin)
    }
}

// MARK: - 約騎階段 3：點名 / 掃碼分流 / 出發 / 加入隊友追蹤

final class GroupRideCheckinTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let config = TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                 anonKey: "sb_publishable_unit_test_key_000000")!

    override func setUp() {
        super.setUp()
        TeamStubURLProtocol.reset()
    }

    override func tearDown() {
        TeamStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: Fixtures

    private func ride(status: GroupRideStatus = .open, leader: String = "DEV-L", code: String = "ABC234",
                      tracking: String? = nil) -> GroupRide {
        GroupRide(id: "R1", code: code, title: "團", leaderDeviceId: leader, trackingTeamCode: tracking, status: status)
    }

    private func signup(_ device: String, status: RideSignupStatus = .registered, checkedInAt: Date? = nil,
                        by: String? = nil) -> RideSignup {
        RideSignup(rideId: "R1", deviceId: device, nickname: "N\(device)", status: status,
                   checkedInAt: checkedInAt, checkedInByDeviceId: by)
    }

    private static func signupJSON(_ device: String, checkedIn: String? = nil, by: String? = nil,
                                   status: String = "registered") -> String {
        let at = checkedIn.map { "\"\($0)\"" } ?? "null"
        let b = by.map { "\"\($0)\"" } ?? "null"
        return #"{"id":"S-\#(device)","ride_id":"R1","device_id":"\#(device)","nickname":"N\#(device)","status":"\#(status)","checked_in_at":\#(at),"checked_in_by_device_id":\#(b),"created_at":"2026-12-25T10:00:00+00:00"}"#
    }

    private static func rideJSON(status: String = "open", leader: String = "DEV-ME", tracking: String? = nil) -> String {
        let t = tracking.map { "\"\($0)\"" } ?? "null"
        return #"{"id":"R1","code":"ABC234","title":"團","start_at":"2026-12-27T00:00:00Z","intensity":"steady","leader_device_id":"\#(leader)","leader_nickname":"阿明","tracking_team_code":\#(t),"status":"\#(status)","expires_at":"2027-06-01T00:00:00+00:00"}"#
    }

    private func body(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    private func query(_ r: URLRequest) -> [String: String] {
        let items = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    private func makeDefaults(deviceId: String) -> UserDefaults {
        let name = "GroupRideCheckinTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        d.set(deviceId, forKey: TeamTrackingController.deviceIdKey)
        d.set("阿明", forKey: TeamTrackingController.nicknameKey)
        return d
    }

    @MainActor
    private func makeController(deviceId: String = "DEV-ME", defaults: UserDefaults? = nil) -> GroupRideController {
        GroupRideController(defaults: defaults ?? makeDefaults(deviceId: deviceId),
                            client: GroupRideSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession()))
    }

    /// 開詳情並載入名單（消耗 1 個 GET stub）
    @MainActor
    private func openWithRoster(_ c: GroupRideController, ride r: GroupRide, roster: [String]) async {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(roster.joined(separator: ","))]")])
        c.openDetail(r)
        await c.loadSignups(rideId: r.id)
        XCTAssertTrue(c.hasLoadedSignups)
        TeamStubURLProtocol.reset()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待逾時"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 點名摘要

    func test_summary_countsRegisteredOnly_cancelledExcluded_deduped() {
        let rows = [
            signup("A", checkedInAt: now),
            signup("B"),
            signup("C", status: .cancelled),                 // 取消報名不計
            signup("D", status: .cancelled, checkedInAt: now), // 取消者即使殘留點名也不計
            signup("a", checkedInAt: now),                   // 同一裝置（不分大小寫）只計一次
            signup("E", status: .unknown("paused")),
        ]
        let s = GroupRideCheckinSummary.make(signups: rows)
        XCTAssertEqual(s, GroupRideCheckinSummary(arrived: 1, absent: 1))
        XCTAssertEqual(s.total, 2)
        XCTAssertEqual(s.text, "已到 1・未到 1")
        XCTAssertEqual(GroupRideCheckinSummary.make(signups: []).text, "已到 0・未到 0")
    }

    func test_checkinTime_HHmm_fixedTimeZone() {
        let taipei = TimeZone(identifier: "Asia/Taipei")!
        // 2027-01-15 08:00:00 UTC = 16:00 台北
        let d = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(GroupRideCheckinFormat.timeText(d, timeZone: TimeZone(identifier: "UTC")!), "08:00")
        XCTAssertEqual(GroupRideCheckinFormat.timeText(d, timeZone: taipei), "16:00")
        XCTAssertEqual(GroupRideCheckinFormat.timeText(d.addingTimeInterval(5 * 60), timeZone: taipei), "16:05", "補零")
        XCTAssertNil(GroupRideCheckinFormat.timeText(nil))
    }

    // MARK: - 掃碼分流

    private func decide(_ payload: String, mode: GroupRideScanMode, ride r: GroupRide? = nil,
                        isLeader: Bool, me: String = "DEV-ME", roster: [RideSignup]) -> GroupRideScanOutcome {
        GroupRideScanDecision.decide(payload: payload, mode: mode, ride: r ?? ride(), isLeader: isLeader,
                                     myDeviceId: me, signups: roster)
    }

    func test_scan_leader_checkinRouting() {
        let roster = [signup("DEV-L"), signup("dev-a"), signup("DEV-B", checkedInAt: now, by: "DEV-L"),
                      signup("DEV-C", status: .cancelled)]
        // 本團、已報名、未點名 → 點名（以名單上的列為準，device_id 大小寫不敏感）
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-A", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .checkIn(roster[1]))
        // 團碼小寫也可（link 端轉大寫）
        XCTAssertEqual(decide("bonkfree://checkin/abc234/DEV-A", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .checkIn(roster[1]))
        // 已點名 → 冪等回饋
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-B", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .alreadyCheckedIn(nickname: "NDEV-B"))
        // 已取消 / 不在名單 → 未報名
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-C", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .notRegistered)
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-Z", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .notRegistered)
        // 別團
        XCTAssertEqual(decide("bonkfree://checkin/XYZ789/DEV-A", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .otherRide(code: "XYZ789"))
        // 非法 / 非約騎
        XCTAssertEqual(decide("https://example.com/x", mode: .leaderCheckin, isLeader: true, roster: roster), .invalid)
        XCTAssertEqual(decide("", mode: .leaderCheckin, isLeader: true, roster: roster), .invalid)
        XCTAssertEqual(decide("bonkfree://checkin/ABC234", mode: .leaderCheckin, isLeader: true, roster: roster), .invalid)
        // 團長掃到邀請 QR
        XCTAssertEqual(decide("bonkfree://ride/ABC234", mode: .leaderCheckin, isLeader: true, me: "DEV-L",
                              roster: roster), .leaderScannedInviteQR)
    }

    func test_scan_closedRideCannotCheckIn_departedCan() {
        let roster = [signup("DEV-A")]
        for status in [GroupRideStatus.finished, .cancelled, .unknown("paused")] {
            XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-A", mode: .leaderCheckin, ride: ride(status: status),
                                  isLeader: true, roster: roster), .rideClosed(status))
            XCTAssertEqual(decide("bonkfree://ride/ABC234", mode: .selfCheckin, ride: ride(status: status),
                                  isLeader: false, me: "DEV-A", roster: roster), .rideClosed(status))
        }
        // 出發後可補點名
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-A", mode: .leaderCheckin, ride: ride(status: .departed),
                              isLeader: true, roster: roster), .checkIn(roster[0]))
        XCTAssertEqual(decide("bonkfree://ride/ABC234", mode: .selfCheckin, ride: ride(status: .departed),
                              isLeader: false, me: "DEV-A", roster: roster), .selfCheckIn)
    }

    func test_scan_member_selfCheckinRouting() throws {
        let landing = try XCTUnwrap(GroupRideLink.landingURL(code: "ABC234")).absoluteString
        let roster = [signup("DEV-ME"), signup("DEV-B", checkedInAt: now)]
        // 本團邀請 QR（https 落地頁 / app link）→ 自我點名
        XCTAssertEqual(decide(landing, mode: .selfCheckin, isLeader: false, roster: roster), .selfCheckIn)
        XCTAssertEqual(decide("bonkfree://ride/ABC234", mode: .selfCheckin, isLeader: false, roster: roster), .selfCheckIn)
        // 未報名 → 引導報名（不自動報名 + 點名）
        XCTAssertEqual(decide(landing, mode: .selfCheckin, isLeader: false, me: "DEV-NEW", roster: roster), .needSignUp)
        XCTAssertEqual(decide(landing, mode: .selfCheckin, isLeader: false,
                              roster: [signup("DEV-ME", status: .cancelled)]), .needSignUp)
        // 已點名 → 冪等
        XCTAssertEqual(decide(landing, mode: .selfCheckin, isLeader: false, me: "DEV-B", roster: roster),
                       .alreadyCheckedIn(nickname: "NDEV-B"))
        // 別團邀請 QR
        XCTAssertEqual(decide("bonkfree://ride/XYZ789", mode: .selfCheckin, isLeader: false, roster: roster),
                       .otherRide(code: "XYZ789"))
        // 掃到自己的個人 QR / 他人的個人 QR
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/dev-me", mode: .selfCheckin, isLeader: false, roster: roster),
                       .ownPersonalQR)
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-B", mode: .selfCheckin, isLeader: false, roster: roster),
                       .cannotCheckInOthers)
    }

    func test_scan_nonLeaderInLeaderMode_cannotCheckInOthers() {
        let roster = [signup("DEV-A"), signup("DEV-ME")]
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-A", mode: .leaderCheckin, isLeader: false, roster: roster),
                       .cannotCheckInOthers)
        XCTAssertEqual(decide("bonkfree://checkin/ABC234/DEV-ME", mode: .leaderCheckin, isLeader: false, roster: roster),
                       .ownPersonalQR)
    }

    func test_scan_banners_chineseAndOnlyInProgressForWrites() {
        let all: [GroupRideScanOutcome] = [
            .checkIn(signup("A")), .selfCheckIn, .alreadyCheckedIn(nickname: ""), .notRegistered, .needSignUp,
            .otherRide(code: "XYZ789"), .cannotCheckInOthers, .ownPersonalQR, .leaderScannedInviteQR,
            .rideClosed(.finished), .invalid,
        ]
        for o in all {
            XCTAssertFalse(o.banner.text.isEmpty)
            XCTAssertFalse(o.banner.text.contains("完成"), "分流階段不宣稱完成：\(o.banner.text)")
        }
        XCTAssertTrue(GroupRideScanOutcome.alreadyCheckedIn(nickname: "").banner.text.contains("未命名"))
        XCTAssertTrue(GroupRideScanOutcome.needSignUp.banner.text.contains("報名"))
        XCTAssertTrue(GroupRideScanOutcome.cannotCheckInOthers.banner.text.contains("團長"))
        XCTAssertTrue(GroupRideScanOutcome.otherRide(code: "XYZ789").banner.text.contains("XYZ789"))
    }

    func test_deepLinkCheckinPlan_leaderConfirms_othersOnlyNotice() {
        let roster = [signup("DEV-L"), signup("DEV-A"), signup("DEV-B", checkedInAt: now)]
        let scannedA = GroupRidePendingCheckin(code: "ABC234", deviceId: "DEV-A")
        XCTAssertEqual(GroupRideDeepLinkCheckinPlan.decide(scanned: scannedA, ride: ride(), isLeader: true,
                                                           myDeviceId: "DEV-L", signups: roster),
                       .confirm(roster[1]), "團長：確認後才寫入")
        XCTAssertEqual(GroupRideDeepLinkCheckinPlan.decide(scanned: scannedA, ride: ride(), isLeader: false,
                                                           myDeviceId: "DEV-X", signups: roster),
                       .notice(GroupRideScanOutcome.cannotCheckInOthers.banner), "非團長不可代他人點名")
        if case .notice(let b) = GroupRideDeepLinkCheckinPlan.decide(scanned: scannedA, ride: ride(), isLeader: false,
                                                                     myDeviceId: "dev-a", signups: roster) {
            XCTAssertTrue(b.text.contains("自己"))
        } else { XCTFail("自己的點名連結應只提示") }
        let scannedB = GroupRidePendingCheckin(code: "ABC234", deviceId: "DEV-B")
        XCTAssertEqual(GroupRideDeepLinkCheckinPlan.decide(scanned: scannedB, ride: ride(), isLeader: true,
                                                           myDeviceId: "DEV-L", signups: roster),
                       .notice(GroupRideScanOutcome.alreadyCheckedIn(nickname: "NDEV-B").banner))
        XCTAssertEqual(GroupRideDeepLinkCheckinPlan.decide(scanned: scannedA, ride: ride(status: .finished), isLeader: true,
                                                           myDeviceId: "DEV-L", signups: roster),
                       .notice(GroupRideScanOutcome.rideClosed(.finished).banner))
    }

    // MARK: - Policy（出發後語意）

    func test_policy_departedBlocksSignupAndCancel_butAllowsCheckin() {
        let me = signup("DEV-ME")
        XCTAssertFalse(GroupRidePolicy.canSignUp(status: .departed, mySignup: nil))
        XCTAssertFalse(GroupRidePolicy.canSignUp(status: .departed, mySignup: signup("DEV-ME", status: .cancelled)))
        XCTAssertFalse(GroupRidePolicy.canCancelSignup(status: .departed, mySignup: me, isLeader: false))
        XCTAssertTrue(GroupRidePolicy.canCheckIn(status: .departed, isLeader: true))
        XCTAssertTrue(GroupRidePolicy.canSelfCheckIn(status: .departed, mySignup: me))
        XCTAssertTrue(GroupRidePolicy.canSelfCheckIn(status: .open, mySignup: me))
        XCTAssertFalse(GroupRidePolicy.canSelfCheckIn(status: .open, mySignup: nil))
        XCTAssertFalse(GroupRidePolicy.canSelfCheckIn(status: .open, mySignup: signup("DEV-ME", status: .cancelled)))
        for s in [GroupRideStatus.finished, .cancelled, .unknown("x")] {
            XCTAssertFalse(GroupRidePolicy.canCheckIn(status: s, isLeader: true))
            XCTAssertFalse(GroupRidePolicy.canSelfCheckIn(status: s, mySignup: me))
        }
    }

    func test_policy_joinTracking_registeredOnly_regardlessOfCheckin() {
        let departed = ride(status: .departed, tracking: "0420")
        XCTAssertTrue(GroupRidePolicy.canJoinTracking(ride: departed, mySignup: signup("DEV-ME")), "未點名也可")
        XCTAssertTrue(GroupRidePolicy.canJoinTracking(ride: departed, mySignup: signup("DEV-ME", checkedInAt: now)))
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: departed, mySignup: nil), "未報名不可")
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: departed, mySignup: signup("DEV-ME", status: .cancelled)))
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: ride(status: .open, tracking: "0420"), mySignup: signup("DEV-ME")))
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: ride(status: .departed), mySignup: signup("DEV-ME")))
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: ride(status: .departed, tracking: "42"), mySignup: signup("DEV-ME")))
    }

    // MARK: - 出發決策

    func test_departPlan_decisions() {
        let pending = GroupRidePendingDepart(rideId: "R1", teamCode: "0420", teamExpiresAt: now.addingTimeInterval(12 * 3600))
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(), isLeader: false, pending: nil, now: now),
                       .notAllowed("只有團長可以按出發"))
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(), isLeader: true, pending: nil, now: now), .createTeamThenPatch)
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(), isLeader: true, pending: pending, now: now),
                       .patchOnly(teamCode: "0420"), "部分失敗後沿用車隊碼，不重複建隊")
        // 保存的車隊快過期（剩不到 30 分鐘）→ 改建新隊
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(), isLeader: true, pending: pending,
                                                  now: now.addingTimeInterval(12 * 3600 - 10 * 60)), .createTeamThenPatch)
        // 別團的保存值不沿用
        var other = pending; other.rideId = "R9"
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(), isLeader: true, pending: other, now: now), .createTeamThenPatch)
        // 已出發不可重複出發
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(status: .departed, tracking: "0420"), isLeader: true,
                                                  pending: pending, now: now), .alreadyDeparted(teamCode: "0420"))
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(status: .departed, tracking: "bad"), isLeader: true,
                                                  pending: nil, now: now), .alreadyDeparted(teamCode: nil))
        XCTAssertEqual(GroupRideDepartPlan.decide(ride: ride(status: .finished), isLeader: true, pending: nil, now: now),
                       .notAllowed("此團已結束，無法出發"))
        XCTAssertEqual(GroupRideDepartRules.teamExpiresAt(now: now), now.addingTimeInterval(12 * 3600))
    }

    func test_trackingTeamCode_fourDigitValidation() {
        for ok in ["0000", "0420", "9999"] { XCTAssertTrue(GroupRideDepartRules.isValidTrackingCode(ok), ok) }
        for bad in [nil, "", "042", "04200", "04a0", " 0420", "０４２０", "-420"] {
            XCTAssertFalse(GroupRideDepartRules.isValidTrackingCode(bad), bad ?? "nil")
        }
        // 解碼後的 trackingTeamCode 若不合法，不提供加入
        XCTAssertFalse(GroupRidePolicy.canJoinTracking(ride: ride(status: .departed, tracking: "04200"),
                                                       mySignup: signup("DEV-ME")))
    }

    // MARK: - Payload JSON

    func test_checkinPayload_json_checkInAndUndoWithNulls() throws {
        let inObj = body(try JSONEncoder().encode(RideCheckinPayload.checkIn(by: "DEV-L", now: now)))
        XCTAssertEqual(Set(inObj.keys), ["checked_in_at", "checked_in_by_device_id", "updated_at"])
        XCTAssertEqual(inObj["checked_in_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(inObj["checked_in_by_device_id"] as? String, "DEV-L")
        XCTAssertEqual(inObj["updated_at"] as? String, TeamDateCoding.format(now))

        let outObj = body(try JSONEncoder().encode(RideCheckinPayload.undo(now: now)))
        XCTAssertEqual(Set(outObj.keys), ["checked_in_at", "checked_in_by_device_id", "updated_at"], "null 也要明確送出 key")
        XCTAssertTrue(outObj["checked_in_at"] is NSNull)
        XCTAssertTrue(outObj["checked_in_by_device_id"] is NSNull)
    }

    func test_statusPatch_json_onlyPresentFields() throws {
        let depart = body(try JSONEncoder().encode(GroupRideStatusPatch.depart(teamCode: "0420")))
        XCTAssertEqual(depart["status"] as? String, "departed")
        XCTAssertEqual(depart["tracking_team_code"] as? String, "0420")
        XCTAssertEqual(Set(depart.keys), ["status", "tracking_team_code"])
        let onlyStatus = body(try JSONEncoder().encode(GroupRideStatusPatch(status: .finished, trackingTeamCode: nil)))
        XCTAssertEqual(Set(onlyStatus.keys), ["status"], "未給的欄位不送（不會把 tracking_team_code 洗成 null）")
        XCTAssertFalse(depart.keys.contains("gpx_text"))
    }

    // MARK: - 樂觀覆蓋 / 防重複 / 加入追蹤決策

    func test_overlay_inFlightOverridesStalePollRows() {
        let stale = [signup("DEV-A"), signup("DEV-B")]
        var optimistic = signup("dev-a"); optimistic.checkedInAt = now; optimistic.checkedInByDeviceId = "DEV-L"
        let key = GroupRideCheckinOverlay.key(rideId: "R1", deviceId: "DEV-A")
        let merged = GroupRideCheckinOverlay.apply(stale, inFlight: [key: optimistic], rideId: "R1")
        XCTAssertEqual(merged.first { $0.deviceId == "DEV-A" }?.checkedInAt, now, "輪詢舊資料不蓋回樂觀打勾")
        XCTAssertEqual(merged.first { $0.deviceId == "DEV-A" }?.checkedInByDeviceId, "DEV-L")
        XCTAssertNil(merged.first { $0.deviceId == "DEV-B" }?.checkedInAt)
        XCTAssertEqual(GroupRideCheckinOverlay.apply(stale, inFlight: [:], rideId: "R1"), stale)
        // 伺服器名單已無該列：不補回
        XCTAssertEqual(GroupRideCheckinOverlay.apply([signup("DEV-B")], inFlight: [key: optimistic], rideId: "R1").count, 1)
    }

    func test_debouncer_sameCodeWithinWindowIgnored() {
        var d = GroupRideScanDebouncer(window: 3)
        XCTAssertTrue(d.shouldAccept("A", now: now))
        XCTAssertFalse(d.shouldAccept("A", now: now.addingTimeInterval(1)))
        XCTAssertTrue(d.shouldAccept("B", now: now.addingTimeInterval(1.5)), "不同內容立即處理")
        XCTAssertTrue(d.shouldAccept("A", now: now.addingTimeInterval(2)))
        XCTAssertFalse(d.shouldAccept("A", now: now.addingTimeInterval(4.9)))
        XCTAssertTrue(d.shouldAccept("A", now: now.addingTimeInterval(5.1)), "超過視窗可再處理")
        d.reset()
        XCTAssertTrue(d.shouldAccept("A", now: now.addingTimeInterval(5.2)))
    }

    func test_trackingJoinPlan() {
        let builtIn = URL(string: TeamSupabaseConfig.builtInURL)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: nil,
                                                        trackingServer: builtIn, builtInServer: builtIn), .join(code: "0420"))
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: "0420",
                                                        trackingServer: builtIn, builtInServer: builtIn), .alreadyInTeam)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: "1111",
                                                        trackingServer: builtIn, builtInServer: builtIn),
                       .inOtherTeam(current: "1111"), "不自動離開現有車隊")
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: nil,
                                                        trackingServer: URL(string: "https://custom.supabase.co"),
                                                        builtInServer: builtIn), .serverMismatch)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: nil,
                                                        trackingServer: nil, builtInServer: builtIn), .serverMismatch)
        // 先核伺服器：非內建伺服器上的同號車隊不是約騎那一隊，不可判為「已在車隊」；在別隊亦同
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: "0420",
                                                        trackingServer: URL(string: "https://custom.supabase.co"),
                                                        builtInServer: builtIn), .serverMismatch)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: "1111",
                                                        trackingServer: URL(string: "https://custom.supabase.co"),
                                                        builtInServer: builtIn), .serverMismatch)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "0420", currentTeamCode: "0420",
                                                        trackingServer: nil, builtInServer: builtIn), .serverMismatch)
        XCTAssertEqual(GroupRideTrackingJoinPlan.decide(targetCode: "42", currentTeamCode: nil,
                                                        trackingServer: builtIn, builtInServer: builtIn), .invalidCode)
    }

    // MARK: - 控制器：手動打勾（樂觀更新）

    @MainActor
    func test_toggle_leaderChecksIn_optimisticThenServerRow() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME"), Self.signupJSON("DEV-A")])
        XCTAssertEqual(c.checkinSummary.text, "已到 0・未到 2")

        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:05:00Z", by: "DEV-ME"))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        var released = false
        defer { if !released { gate.signal() } }
        let genBefore = c.signupsGeneration
        let t = Task { await c.toggleCheckin(r, deviceId: "DEV-A") }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        XCTAssertNotNil(c.signups.first { $0.deviceId == "DEV-A" }?.checkedInAt, "按下即樂觀打勾")
        XCTAssertTrue(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))
        XCTAssertGreaterThan(c.signupsGeneration, genBefore, "寫入前已發出的輪詢回應作廢")
        // 寫入中的輪詢回應以樂觀值覆蓋：見 test_overlay_inFlightOverridesStalePollRows

        gate.signal(); released = true
        await t.value
        let a = try XCTUnwrap(c.signups.first { $0.deviceId == "DEV-A" })
        XCTAssertEqual(a.checkedInByDeviceId, "DEV-ME")
        XCTAssertFalse(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))
        XCTAssertEqual(c.detailMessage?.tone, .success)
        XCTAssertEqual(c.checkinSummary.text, "已到 1・未到 1")
        let patch = TeamStubURLProtocol.requests[0]
        XCTAssertEqual(patch.request.httpMethod, "PATCH")
        XCTAssertEqual(body(patch.body)["checked_in_by_device_id"] as? String, "DEV-ME")
    }

    @MainActor
    func test_toggle_failureRevertsAndShowsError_noFakeCheck() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([.init(status: 500, body: "boom")])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertNil(c.signups.first { $0.deviceId == "DEV-A" }?.checkedInAt, "失敗回復，不假打勾")
        XCTAssertEqual(c.detailMessage?.tone, .error)
        XCTAssertTrue(c.detailMessage?.text.hasPrefix("點名失敗") == true)
        XCTAssertFalse(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))
    }

    @MainActor
    func test_toggle_undoCheckin_sendsNulls() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-ME", tracking: "0420")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:05:00Z", by: "DEV-ME")])
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]")])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertNil(c.signups.first?.checkedInAt)
        let req = TeamStubURLProtocol.requests[0]
        XCTAssertEqual(query(req.request)["checked_in_at"], "not.is.null")
        XCTAssertTrue(body(req.body)["checked_in_at"] is NSNull)
        XCTAssertTrue(body(req.body)["checked_in_by_device_id"] is NSNull)
    }

    @MainActor
    func test_toggle_nonLeaderCannotCheckOthers_noRequest() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-L")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME"), Self.signupJSON("DEV-A")])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        await c.toggleCheckin(r, deviceId: "DEV-ME")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertEqual(c.detailMessage, .warning("只有團長可以為隊員點名"))
    }

    @MainActor
    func test_checkin_emptyResultIsIdempotent_keepsOriginalTime() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),   // checked_in_at=is.null 不成立：別台已點名
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:01:00Z", by: "DEV-OTHER"))]"),
        ])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertEqual(c.detailMessage?.tone, .info, "冪等成功，不是錯誤")
        XCTAssertTrue(c.detailMessage?.text.contains("已由他人點名") == true)
        let a = c.signups.first { $0.deviceId == "DEV-A" }
        XCTAssertEqual(a?.checkedInByDeviceId, "DEV-OTHER", "不覆寫原點名人 / 時間")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2)
    }

    // MARK: - 控制器：掃碼

    @MainActor
    func test_scan_leader_alreadyCheckedIn_noRequest() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:01:00Z", by: "DEV-ME")])
        let fb = await c.handleScan(payload: "bonkfree://checkin/ABC234/DEV-A", ride: r, mode: .leaderCheckin)
        XCTAssertEqual(fb.banner, GroupRideScanOutcome.alreadyCheckedIn(nickname: "NDEV-A").banner)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "已點名不重送")
    }

    @MainActor
    func test_scan_member_selfCheckin_checkedInBySelf() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-L")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-ME", checkedIn: "2026-12-27T00:02:00Z", by: "DEV-ME"))]")])
        let landing = try XCTUnwrap(GroupRideLink.landingURL(code: "ABC234")).absoluteString
        let fb = await c.handleScan(payload: landing, ride: r, mode: .selfCheckin)
        XCTAssertTrue(fb.finished)
        XCTAssertEqual(fb.banner.tone, .success)
        let req = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(query(req.request)["device_id"], "eq.DEV-ME")
        XCTAssertEqual(body(req.body)["checked_in_by_device_id"] as? String, "DEV-ME", "自我點名：點名人為自己")
    }

    @MainActor
    func test_scan_member_notRegistered_reloadsOnceThenGuidesSignup() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-L")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]")])
        let fb = await c.handleScan(payload: "bonkfree://ride/ABC234", ride: r, mode: .selfCheckin)
        XCTAssertEqual(fb.banner, GroupRideScanOutcome.needSignUp.banner)
        XCTAssertFalse(fb.finished)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "只重讀名單一次，不自動報名 / 點名")
        XCTAssertEqual(TeamStubURLProtocol.requests[0].request.httpMethod, "GET")
    }

    @MainActor
    func test_scan_otherRide_offersJumpViaDeepLink() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-L")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        let fb = await c.handleScan(payload: "bonkfree://ride/XYZ789", ride: r, mode: .selfCheckin)
        XCTAssertEqual(fb.otherRideCode, "XYZ789")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        let token = c.deepLinkToken
        c.openOtherRide(code: "XYZ789")
        XCTAssertEqual(c.pendingDeepLink, .ride(code: "XYZ789"))
        XCTAssertEqual(c.deepLinkToken, token + 1)
    }

    // MARK: - 控制器：deep link 點名

    @MainActor
    func test_deepLink_leaderCheckinLink_confirmsBeforeWriting() async throws {
        let c = makeController(deviceId: "DEV-ME")
        c.deepLinkTransitionDelayNanos = 1_000_000
        c.deepLinkPollNanos = 5_000_000
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.rideJSON(leader: "DEV-ME"))]"),
            .init(status: 200, body: "[\(Self.signupJSON("DEV-ME")),\(Self.signupJSON("DEV-A"))]"),
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:03:00Z", by: "DEV-ME"))]"),
        ])
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-A"))
        await c.openPendingDeepLink()
        XCTAssertEqual(c.selectedRide?.id, "R1")
        let confirmation = try XCTUnwrap(c.checkinConfirmation, "團長：先確認（連結可能被轉傳）")
        XCTAssertEqual(confirmation.signup.deviceId, "DEV-A")
        XCTAssertNil(c.pendingCheckin)
        XCTAssertFalse(TeamStubURLProtocol.requests.contains { $0.request.httpMethod == "PATCH" }, "確認前不寫入")

        await c.confirmCheckin(confirmation)
        XCTAssertNil(c.checkinConfirmation)
        XCTAssertEqual(c.detailMessage?.tone, .success)
        XCTAssertEqual(TeamStubURLProtocol.requests.last?.request.httpMethod, "PATCH")
    }

    @MainActor
    func test_deepLink_nonLeaderOthersLink_cannotCheckIn() async {
        let c = makeController(deviceId: "DEV-ME")
        c.deepLinkTransitionDelayNanos = 1_000_000
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.rideJSON(leader: "DEV-L"))]"),
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]"),
        ])
        c.receiveDeepLink(.checkin(code: "ABC234", deviceId: "DEV-A"))
        await c.openPendingDeepLink()
        XCTAssertNil(c.checkinConfirmation)
        XCTAssertEqual(c.detailMessage, GroupRideScanOutcome.cannotCheckInOthers.banner)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2, "不寫入")
    }

    // MARK: - 控制器：報名 / 取消在出發後被擋

    @MainActor
    func test_departed_signUpAndCancelBlocked_noRequests() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L", tracking: "0420")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        await c.cancelSignup(r)
        XCTAssertEqual(c.detailMessage, .warning("目前無法取消報名"))
        let c2 = makeController(deviceId: "DEV-NEW")
        await openWithRoster(c2, ride: r, roster: [])
        await c2.signUp(r)
        XCTAssertEqual(c2.detailMessage, .warning("此團目前無法報名（已出發）"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertTrue(c.canJoinTracking(r), "已報名可加入追蹤")
        XCTAssertFalse(c2.canJoinTracking(r), "未報名不可加入追蹤")
    }

    // MARK: - 控制器：出發

    @MainActor
    func test_depart_createsTeamOnSameServerThenPatches() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),                                  // rpc cleanup（best-effort）
            .init(status: 409, body: #"{"code":"23505"}"#),               // 撞號 → 換碼
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]"),
        ])
        let code = await c.depart(r, now: now)
        XCTAssertEqual(code, "0420")
        XCTAssertEqual(c.detailRide?.status, .departed)
        XCTAssertEqual(c.detailRide?.trackingTeamCode, "0420")
        XCTAssertEqual(c.departState, .idle)
        XCTAssertNil(c.pendingDepart(rideId: "R1"))

        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.map { $0.request.url?.path ?? "" },
                       ["/rest/v1/rpc/cleanup_expired_teams", "/rest/v1/teams", "/rest/v1/teams", "/rest/v1/group_rides"])
        XCTAssertTrue(reqs.allSatisfy { $0.request.url?.host == "stub.supabase.co" }, "與約騎同一伺服器")
        let codes = [body(reqs[1].body)["code"] as? String, body(reqs[2].body)["code"] as? String]
        XCTAssertTrue(codes.allSatisfy { TeamCode.isValid($0 ?? "") })
        XCTAssertEqual(body(reqs[2].body)["expires_at"] as? String,
                       TeamDateCoding.format(now.addingTimeInterval(12 * 3600)), "12 小時有效")
        XCTAssertEqual(body(reqs[2].body)["purpose"] as? String, TeamPurpose.ride)
        XCTAssertEqual(reqs[3].request.httpMethod, "PATCH")
        XCTAssertEqual(query(reqs[3].request)["status"], "eq.open")
    }

    @MainActor
    func test_depart_patchFails_keepsTeamCode_retryOnlyPatches() async {
        let d = makeDefaults(deviceId: "DEV-ME")
        let c = makeController(defaults: d)
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 500, body: "boom"),
        ])
        let first = await c.depart(r, now: now)
        XCTAssertNil(first)
        guard case .partialFailure(let code, let msg) = c.departState else {
            return XCTFail("應為部分失敗：\(c.departState)")
        }
        XCTAssertEqual(code, "0420")
        XCTAssertTrue(msg.contains("0420") && msg.contains("重試出發"), msg)
        XCTAssertEqual(c.pendingDepart(rideId: "R1")?.teamCode, "0420", "車隊碼已保存（App 重開仍可重試）")
        XCTAssertEqual(c.departPlan(for: r, now: now), .patchOnly(teamCode: "0420"))

        // 重開控制器（模擬 App 重啟）：openDetail 直接呈現部分失敗狀態
        let reopened = makeController(defaults: d)
        reopened.openDetail(r, now: now)   // 固定 now：車隊有效期以 now 起算，不隨真實時間過期
        if case .partialFailure(let again, _) = reopened.departState { XCTAssertEqual(again, "0420") }
        else { XCTFail("重開後應保留部分失敗狀態") }

        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]")])
        let second = await c.depart(r, now: now)
        XCTAssertEqual(second, "0420")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "重試只做 PATCH，不重複建隊")
        XCTAssertEqual(TeamStubURLProtocol.requests[0].request.url?.path, "/rest/v1/group_rides")
        XCTAssertEqual(body(TeamStubURLProtocol.requests[0].body)["tracking_team_code"] as? String, "0420")
        XCTAssertNil(c.pendingDepart(rideId: "R1"))
        XCTAssertEqual(c.departState, .idle)
    }

    @MainActor
    func test_depart_patchEmpty_refetchConfirmsDeparted() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 200, body: "[]"),   // status=eq.open 不成立
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]"),
        ])
        let code = await c.depart(r, now: now)
        XCTAssertEqual(code, "0420", "上次寫回其實已成功：視為完成")
        XCTAssertEqual(c.detailRide?.status, .departed)
    }

    @MainActor
    func test_depart_alreadyDepartedOrNotLeader_sendsNothing() async {
        let c = makeController(deviceId: "DEV-ME")
        let departed = ride(status: .departed, leader: "DEV-ME", tracking: "0420")
        c.openDetail(departed)
        let a = await c.depart(departed, now: now)
        XCTAssertNil(a)
        XCTAssertEqual(c.detailMessage, .info("此團已出發，不可重複出發"))

        let member = makeController(deviceId: "DEV-X")
        let open = ride(leader: "DEV-ME")
        member.openDetail(open)
        let b = await member.depart(open, now: now)
        XCTAssertNil(b)
        XCTAssertEqual(member.detailMessage, .warning("只有團長可以按出發"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_depart_teamCreationFails_nothingSavedAndNotDeparted() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([.init(status: 200, body: ""), .init(status: 400, body: "bad")])
        let code = await c.depart(r, now: now)
        XCTAssertNil(code)
        guard case .failed(let msg) = c.departState else { return XCTFail("應為失敗") }
        XCTAssertTrue(msg.contains("尚未出發"), msg)
        XCTAssertNil(c.pendingDepart(rideId: "R1"))
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 2, "建隊失敗不寫回團狀態")
    }

    // MARK: - 審查修正：詳情狀態不回滾

    /// 出發後畫面以 push 當下的舊快照（open）再呼叫 openDetail（回前景重啟 task）：不得把 departed / 車隊碼蓋回
    @MainActor
    func test_openDetail_sameRideAfterDepart_doesNotRollBackStatus() async {
        let c = makeController(deviceId: "DEV-ME")
        let stale = ride(leader: "DEV-ME")   // status open、無車隊碼
        await openWithRoster(c, ride: stale, roster: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]"),
        ])
        let code = await c.depart(stale, now: now)
        XCTAssertEqual(code, "0420")
        let genAfterDepart = c.rideGeneration

        c.openDetail(stale, now: now)
        XCTAssertEqual(c.detailRide?.status, .departed, "同團重進不回滾狀態")
        XCTAssertEqual(c.detailRide?.trackingTeamCode, "0420", "同團重進不清掉追蹤車隊碼")
        XCTAssertEqual(c.departState, .idle)
        XCTAssertEqual(c.signups.count, 1, "同團重進保留名單")
        XCTAssertEqual(c.rideGeneration, genAfterDepart, "同團重進不作廢進行中的團資訊請求")
        XCTAssertTrue(c.canJoinTracking(c.detailRide ?? stale))
    }

    @MainActor
    func test_depart_bumpsRideGeneration_soStalePollIsDiscarded() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        let before = c.rideGeneration
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]"),
        ])
        _ = await c.depart(r, now: now)
        XCTAssertGreaterThan(c.rideGeneration, before, "出發寫入後，出發前發出的團資訊輪詢回應世代不符即丟棄")
    }

    /// 完整時序：refreshDetail 的 fetchRide（回 open）卡住 → 出發完成（departed）→ 放行；晚到的 open 不得蓋回
    @MainActor
    func test_refreshDetail_lateOpenResponseAfterDepart_isDiscarded() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        let gate = DispatchSemaphore(value: 0)
        var released = false
        defer { if !released { gate.signal() } }
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.rideJSON(status: "open"))]", hold: gate),               // #0 refreshDetail 團資訊（卡住）
            .init(status: 200, body: ""),                                                            // #1 cleanup
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),                              // #2 建隊
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420"))]"),   // #3 PATCH
        ])
        let refresh = Task { await c.refreshDetail(rideId: "R1") }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }

        let code = await c.depart(r, now: now)
        XCTAssertEqual(code, "0420")
        XCTAssertEqual(c.detailRide?.status, .departed)

        gate.signal(); released = true
        await refresh.value
        XCTAssertEqual(c.detailRide?.status, .departed, "晚到的 open 回應不得把已出發蓋回")
        XCTAssertEqual(c.detailRide?.trackingTeamCode, "0420")
        XCTAssertEqual(c.departState, .idle)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 4, "回應作廢：不再接著讀名單")
        XCTAssertEqual(c.signups.count, 1, "名單維持出發前載入的結果")
    }

    /// 晚到的團資訊失敗：離開再進同團（世代已變）後才回 500，不得寫入 signupsError、不得接著讀名單
    @MainActor
    func test_refreshDetail_lateFailureAfterReopen_doesNotOverwriteSignupsError() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME")])
        let gate = DispatchSemaphore(value: 0)
        var released = false
        defer { if !released { gate.signal() } }
        TeamStubURLProtocol.reset([.init(status: 500, body: "boom", hold: gate)])
        let refresh = Task { await c.refreshDetail(rideId: "R1") }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }

        let before = c.rideGeneration
        c.closeDetail("R1")
        c.openDetail(r, now: now)   // 同一團重進：detailRide.id 相同，但世代已變
        XCTAssertGreaterThan(c.rideGeneration, before)
        XCTAssertNil(c.signupsError)

        gate.signal(); released = true
        await refresh.value
        XCTAssertNil(c.signupsError, "晚到的失敗不得寫到重進後的畫面")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "作廢後不再讀名單")
    }

    /// 同團 deep link：查團得到最新狀態（departed）後先套用，再處理後續；不以舊 detailRide（open）判斷。
    /// refreshDetail 的團資訊刻意回 500（不會覆寫 detailRide）：detailRide 仍為 departed + 0420，
    /// 證明最新狀態來自 applyFreshRide，而非 refreshDetail。
    @MainActor
    func test_deepLink_sameRide_appliesFreshRideBeforeRefresh() async {
        let c = makeController(deviceId: "DEV-ME")
        let stale = ride(leader: "DEV-L")   // open
        c.selectedRide = stale
        c.openDetail(stale, now: now)
        let departedJSON = Self.rideJSON(status: "departed", leader: "DEV-L", tracking: "0420")
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(departedJSON)]"),   // findRide
            .init(status: 500, body: "boom"),                // refreshDetail 團資訊（失敗）
            .init(status: 200, body: "[]"),                  // refreshDetail 名單
        ])
        let genBefore = c.rideGeneration
        c.receiveDeepLink(.ride(code: "ABC234"))
        await c.openPendingDeepLink()
        XCTAssertEqual(c.selectedRide?.id, "R1", "同團不重 push")
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 3, "findRide + refreshDetail 團資訊 + 名單")
        XCTAssertNotNil(c.signupsError, "refreshDetail 團資訊確實走失敗路徑")
        XCTAssertEqual(c.detailRide?.status, .departed, "refresh 失敗下仍為 applyFreshRide 套用的 departed")
        XCTAssertEqual(c.detailRide?.trackingTeamCode, "0420")
        XCTAssertGreaterThan(c.rideGeneration, genBefore, "套用最新團資訊即作廢較舊的團資訊輪詢")
        XCTAssertNil(c.pendingDeepLink)
    }

    /// 保存的車隊碼在過期前 30 分鐘內：不再沿用，openDetail 呈現 idle（改建新隊）；固定 now，不受真實時間影響
    @MainActor
    func test_openDetail_pendingDepartWithinReuseMargin_isIdle() throws {
        func controller(expiresIn seconds: TimeInterval) throws -> GroupRideController {
            let d = makeDefaults(deviceId: "DEV-ME")
            let p = GroupRidePendingDepart(rideId: "R1", teamCode: "0420", teamExpiresAt: now.addingTimeInterval(seconds))
            d.set(try JSONEncoder().encode(p), forKey: GroupRidePendingDepart.defaultsKey(rideId: "R1"))
            return makeController(defaults: d)
        }
        let r = ride(leader: "DEV-ME")

        let near = try controller(expiresIn: 29 * 60)
        near.openDetail(r, now: now)
        XCTAssertEqual(near.departState, .idle, "過期前 30 分內不沿用")
        XCTAssertEqual(near.departPlan(for: r, now: now), .createTeamThenPatch)

        let exact = try controller(expiresIn: 30 * 60)
        exact.openDetail(r, now: now)
        XCTAssertEqual(exact.departState, .idle, "恰好 30 分（邊界）不沿用")

        let usable = try controller(expiresIn: 31 * 60)
        usable.openDetail(r, now: now)
        if case .partialFailure(let code, _) = usable.departState { XCTAssertEqual(code, "0420") }
        else { XCTFail("仍可沿用時應呈現重試出發：\(usable.departState)") }
    }

    // MARK: - 審查修正：點名空列 / 取消 / in-flight

    @MainActor
    func test_checkin_emptyResult_targetCancelledSignup_reportsNotRegistered() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME"), Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),                           // 該列已非 registered：PATCH 空列
            .init(status: 200, body: "[\(Self.signupJSON("DEV-ME"))]"),  // 重讀：DEV-A 已取消報名
        ])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertEqual(c.detailMessage?.tone, .warning, "不可誤判為「已由他人點名」")
        XCTAssertTrue(c.detailMessage?.text.contains("不在報名名單") == true, c.detailMessage?.text ?? "nil")
        XCTAssertNil(c.signups.first { $0.deviceId == "DEV-A" }, "以重讀名單為準")
        XCTAssertEqual(c.checkinSummary.text, "已到 0・未到 1")
        XCTAssertEqual(TeamStubURLProtocol.requests.map { $0.request.httpMethod ?? "" }, ["PATCH", "GET"])
    }

    @MainActor
    func test_checkin_emptyResult_rereadFails_reportsFailureAndReverts() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),
            .init(status: 500, body: "boom"),
        ])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertEqual(c.detailMessage?.tone, .error, "無法確認時不可回報冪等成功")
        XCTAssertTrue(c.detailMessage?.text.hasPrefix("確認點名結果失敗") == true, c.detailMessage?.text ?? "nil")
        XCTAssertNil(c.signups.first { $0.deviceId == "DEV-A" }?.checkedInAt, "回復樂觀打勾")
        XCTAssertFalse(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))
    }

    @MainActor
    func test_checkin_emptyResult_stillUnchanged_reportsFailure() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]"),   // 仍在名單、仍未點名
        ])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertEqual(c.detailMessage?.tone, .error)
        XCTAssertNil(c.signups.first { $0.deviceId == "DEV-A" }?.checkedInAt)
    }

    @MainActor
    func test_checkin_cancelled_revertsWithoutErrorBanner() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        XCTAssertNil(c.detailMessage)
        TeamStubURLProtocol.reset([.init(networkError: .cancelled)])
        await c.toggleCheckin(r, deviceId: "DEV-A")
        XCTAssertNil(c.detailMessage, "取消不寫錯誤 banner")
        XCTAssertNil(c.signups.first { $0.deviceId == "DEV-A" }?.checkedInAt, "回復樂觀值")
        XCTAssertFalse(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
    }

    /// 寫入進行中離開再進入同團：in-flight 追蹤不被 closeDetail / openDetail 清掉，寫入結束才移除
    @MainActor
    func test_inFlight_survivesCloseAndReopen_removedOnlyWhenWriteEnds() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-ME")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-A")])
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:05:00Z", by: "DEV-ME"))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        var released = false
        defer { if !released { gate.signal() } }
        let t = Task { await c.toggleCheckin(r, deviceId: "DEV-A") }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        XCTAssertTrue(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"))

        c.closeDetail("R1")
        XCTAssertTrue(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"), "離開詳情頁不清掉進行中寫入")
        c.openDetail(r, now: now)
        XCTAssertTrue(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"), "重進不清掉進行中寫入")

        gate.signal(); released = true
        await t.value
        XCTAssertFalse(c.isCheckinInFlight(rideId: "R1", deviceId: "DEV-A"), "寫入結束才移除")
        XCTAssertTrue(c.inFlightCheckins.isEmpty)
    }

    // MARK: - 審查修正：自我點名完成狀態

    /// 隊友已點名後再掃團 QR：回 finished（掃描畫面保留完成卡，後續掃描不再處理）
    @MainActor
    func test_scan_member_alreadyCheckedIn_isFinished_noRequest() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(leader: "DEV-L")
        await openWithRoster(c, ride: r, roster: [Self.signupJSON("DEV-ME", checkedIn: "2026-12-27T00:02:00Z", by: "DEV-ME")])
        let landing = try XCTUnwrap(GroupRideLink.landingURL(code: "ABC234")).absoluteString
        let fb = await c.handleScan(payload: landing, ride: r, mode: .selfCheckin, now: now)
        XCTAssertTrue(fb.finished)
        XCTAssertEqual(fb.banner, GroupRideScanOutcome.alreadyCheckedIn(nickname: "NDEV-ME").banner)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty, "已點名不重送")

        // 團長模式掃到已點名者：仍不是「完成」（團長要繼續掃下一位）
        let leader = makeController(deviceId: "DEV-L")
        await openWithRoster(leader, ride: r, roster: [Self.signupJSON("DEV-A", checkedIn: "2026-12-27T00:02:00Z", by: "DEV-L")])
        let lfb = await leader.handleScan(payload: "bonkfree://checkin/ABC234/DEV-A", ride: r, mode: .leaderCheckin, now: now)
        XCTAssertFalse(lfb.finished)
    }
}

// MARK: - 騎完團體摘要：統計 / 排序 / 用時 / 分享文字 / 權限 / 降級 / 結束與標記流程

final class GroupRideSummaryTests: XCTestCase {

    /// 2027-01-15T08:00:00Z
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let taipei = TimeZone(identifier: "Asia/Taipei")!
    private let config = TeamSupabaseConfig.make(url: "https://stub.supabase.co",
                                                 anonKey: "sb_publishable_unit_test_key_000000")!

    override func setUp() {
        super.setUp()
        TeamStubURLProtocol.reset()
    }

    override func tearDown() {
        TeamStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: Fixtures

    /// 2027-01-15T00:00:00Z（台北 08:00）
    private var start: Date { now.addingTimeInterval(-8 * 3600) }
    private var departed: Date { start.addingTimeInterval(600) }

    private func ride(status: GroupRideStatus = .departed, leader: String = "DEV-L", startAt: Date? = nil,
                      departedAt: Date? = nil, finishedAt: Date? = nil, distance: Double? = nil,
                      ascent: Double? = nil, title: String = "週六碧潭") -> GroupRide {
        GroupRide(id: "R1", code: "ABC234", title: title, startAt: startAt, distanceMeters: distance,
                  ascentMeters: ascent, leaderDeviceId: leader, status: status,
                  departedAt: departedAt, finishedAt: finishedAt)
    }

    private func signup(_ device: String, nickname: String? = nil, status: RideSignupStatus = .registered,
                        checkedInAt: Date? = nil, finishedAt: Date? = nil, distance: Double? = nil,
                        duration: Double? = nil, rideId: String = "R1") -> RideSignup {
        RideSignup(rideId: rideId, deviceId: device, nickname: nickname ?? "N\(device)", status: status,
                   checkedInAt: checkedInAt, finishedAt: finishedAt,
                   personalDistanceM: distance, personalDurationS: duration)
    }

    private static func v(_ x: Any?) -> Any { x ?? NSNull() }

    private static func json(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    /// ride_signups 列；legacy = 舊 schema（不含四個摘要欄位）
    private static func signupJSON(_ device: String, status: String = "registered", checkedIn: Date? = nil,
                                   finished: Date? = nil, by: String? = nil, distance: Double? = nil,
                                   duration: Double? = nil, legacy: Bool = false) -> String {
        var o: [String: Any] = [
            "id": "S-\(device)", "ride_id": "R1", "device_id": device, "nickname": "N\(device)",
            "status": status, "checked_in_at": v(checkedIn.map(TeamDateCoding.format)),
            "checked_in_by_device_id": NSNull(), "created_at": "2026-12-25T10:00:00+00:00",
        ]
        if !legacy {
            o["finished_at"] = v(finished.map(TeamDateCoding.format))
            o["finished_by_device_id"] = v(by)
            o["personal_distance_m"] = v(distance)
            o["personal_duration_s"] = v(duration)
        }
        return json(o)
    }

    private static func rideJSON(status: String, leader: String = "DEV-ME", departed: Date? = nil,
                                 finished: Date? = nil, tracking: String? = nil, legacy: Bool = false) -> String {
        var o: [String: Any] = [
            "id": "R1", "code": "ABC234", "title": "團", "start_at": "2027-01-15T00:00:00Z", "intensity": "steady",
            "leader_device_id": leader, "leader_nickname": "阿明", "tracking_team_code": v(tracking),
            "status": status, "expires_at": "2027-06-01T00:00:00+00:00",
        ]
        if !legacy {
            o["departed_at"] = v(departed.map(TeamDateCoding.format))
            o["finished_at"] = v(finished.map(TeamDateCoding.format))
        }
        return json(o)
    }

    private static let missingDepartedAt =
        #"{"code":"PGRST204","details":null,"hint":null,"message":"Could not find the 'departed_at' column of 'group_rides' in the schema cache"}"#
    private static let missingFinishedAtSelect =
        #"{"code":"42703","details":null,"hint":null,"message":"column group_rides.finished_at does not exist"}"#
    private static let missingSignupFinishedAt =
        #"{"code":"PGRST204","details":null,"hint":null,"message":"Could not find the 'finished_at' column of 'ride_signups' in the schema cache"}"#

    private func body(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    private func query(_ r: URLRequest) -> [String: String] {
        let items = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    private func selectColumns(_ r: URLRequest) -> Set<String> {
        Set((query(r)["select"] ?? "").split(separator: ",").map(String.init))
    }

    private func makeClient() -> GroupRideSupabaseClient {
        GroupRideSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession())
    }

    private func makeDefaults(deviceId: String) -> UserDefaults {
        let name = "GroupRideSummaryTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        d.set(deviceId, forKey: TeamTrackingController.deviceIdKey)
        d.set("阿明", forKey: TeamTrackingController.nicknameKey)
        return d
    }

    @MainActor
    private func makeController(deviceId: String = "DEV-ME") -> GroupRideController {
        GroupRideController(defaults: makeDefaults(deviceId: deviceId),
                            client: GroupRideSupabaseClient(config: config, session: TeamStubURLProtocol.makeSession()))
    }

    /// 開詳情並載入摘要名單（消耗 1 個 GET stub）
    @MainActor
    private func openWithSummary(_ c: GroupRideController, ride r: GroupRide, rows: [String]) async {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(rows.joined(separator: ","))]")])
        c.openDetail(r)
        await c.loadSummary(rideId: r.id)
        XCTAssertTrue(c.hasLoadedSummary)
        TeamStubURLProtocol.reset()
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待逾時"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// 完整情境：團長完騎（推算用時 / 計畫距離）、隊友完騎（個人值）、已到未完騎、未到、已取消
    private func fullScenario() -> (GroupRide, [RideSignup]) {
        let r = ride(status: .finished, leader: "DEV-L", startAt: start, departedAt: departed,
                     finishedAt: departed.addingTimeInterval(3 * 3600 + 15 * 60), distance: 62_300, ascent: 850)
        let rows = [
            signup("DEV-A", nickname: "小華", checkedInAt: start, finishedAt: departed.addingTimeInterval(3 * 3600 + 5 * 60),
                   distance: 60_500, duration: 10_860),
            signup("DEV-L", nickname: "阿明", checkedInAt: start, finishedAt: departed.addingTimeInterval(3 * 3600)),
            signup("DEV-B", nickname: "小美", checkedInAt: start),
            signup("DEV-C", nickname: "阿土"),
            signup("DEV-D", nickname: "路人", status: .cancelled),
        ]
        return (r, rows)
    }

    // MARK: - 成員狀態 / 統計

    func test_memberState_classification() {
        XCTAssertEqual(GroupRideMemberState.of(signup("A", finishedAt: now)), .finished, "未點名也可完騎")
        XCTAssertEqual(GroupRideMemberState.of(signup("A", checkedInAt: now, finishedAt: now)), .finished)
        XCTAssertEqual(GroupRideMemberState.of(signup("A", checkedInAt: now)), .checkedInNotFinished)
        XCTAssertEqual(GroupRideMemberState.of(signup("A")), .noShow)
        XCTAssertEqual(GroupRideMemberState.of(signup("A", status: .cancelled, finishedAt: now)), .cancelled)
        XCTAssertNil(GroupRideMemberState.of(signup("A", status: .unknown("paused"))), "未知報名狀態不列入")
    }

    func test_summary_countsAndRates() {
        let (r, rows) = fullScenario()
        let s = GroupRideSummary.make(ride: r, signups: rows, myDeviceId: "DEV-B", now: now)
        XCTAssertEqual(s.registeredCount, 4)
        XCTAssertEqual(s.checkedInCount, 3)
        XCTAssertEqual(s.finishedCount, 2)
        XCTAssertEqual(s.noShowCount, 1)
        XCTAssertEqual(s.cancelledCount, 1)
        XCTAssertEqual(s.checkedInNotFinishedCount, 1)
        XCTAssertEqual(s.attendanceRate ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(s.completionRate ?? -1, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(s.members.first { $0.isMe }?.signup.deviceId, "DEV-B")
        XCTAssertEqual(s.members.first { $0.isLeader }?.signup.deviceId, "DEV-L")
    }

    func test_summary_zeroDenominatorsAreNil() {
        let empty = GroupRideSummary.make(ride: ride(), signups: [], myDeviceId: "X", now: now)
        XCTAssertNil(empty.attendanceRate)
        XCTAssertNil(empty.completionRate)
        XCTAssertEqual(empty.registeredCount, 0)

        let nobodyCheckedIn = GroupRideSummary.make(ride: ride(), signups: [signup("A"), signup("B")], myDeviceId: "X", now: now)
        XCTAssertEqual(nobodyCheckedIn.attendanceRate, 0)
        XCTAssertNil(nobodyCheckedIn.completionRate, "到場 0 → 完騎率 nil")

        let onlyCancelled = GroupRideSummary.make(ride: ride(), signups: [signup("A", status: .cancelled)], myDeviceId: "X", now: now)
        XCTAssertNil(onlyCancelled.attendanceRate, "已取消不計入分母")
        XCTAssertEqual(onlyCancelled.cancelledCount, 1)
    }

    /// 依公式不夾上限：未點名但完騎者使完騎率 > 100%
    func test_summary_completionRateFollowsFormulaWithoutClamp() {
        let rows = [signup("A", checkedInAt: now, finishedAt: now), signup("B", finishedAt: now)]
        let s = GroupRideSummary.make(ride: ride(), signups: rows, myDeviceId: "X", now: now)
        XCTAssertEqual(s.checkedInCount, 1)
        XCTAssertEqual(s.finishedCount, 2)
        XCTAssertEqual(s.completionRate, 2)
        XCTAssertEqual(GroupRideSummaryFormat.rateText(s.completionRate), "200%")
    }

    func test_summary_dedupeRegisteredPreferred_otherRideIgnored() {
        let rows = [
            signup("dev-a", status: .cancelled),
            signup("DEV-A", checkedInAt: now),
            signup("DEV-Z", rideId: "R2"),
        ]
        let s = GroupRideSummary.make(ride: ride(), signups: rows, myDeviceId: "X", now: now)
        XCTAssertEqual(s.members.count, 1, "同裝置只留一列、別團不列入")
        XCTAssertEqual(s.members.first?.state, .checkedInNotFinished, "registered 優先於 cancelled")
        XCTAssertEqual(s.cancelledCount, 0)
    }

    func test_summary_sortOrder() {
        let t = now
        let rows = [
            signup("C1", nickname: "乙", status: .cancelled),
            signup("N1", nickname: "B"),
            signup("N2", nickname: "A"),
            signup("K1", nickname: "Z", checkedInAt: t),
            signup("F3", nickname: "B", finishedAt: t.addingTimeInterval(60)),
            signup("F2", nickname: "A", finishedAt: t.addingTimeInterval(60)),
            signup("F1", nickname: "Y", finishedAt: t),
            signup("E1", nickname: ""),
        ]
        let s = GroupRideSummary.make(ride: ride(), signups: rows, myDeviceId: "X", now: now)
        XCTAssertEqual(s.members.map(\.signup.deviceId),
                       ["F1", "F2", "F3", "K1", "N2", "N1", "E1", "C1"],
                       "完騎依時間 → 同時間依暱稱 → 已到 → 未到（暱稱）→ 已取消")
        XCTAssertEqual(s.members.first { $0.signup.deviceId == "E1" }?.displayName, "未命名")
    }

    // MARK: - 用時 / 距離

    func test_groupDuration_finishedUsesDepartedElseStart_clampedAtZero() {
        let finishedRide = ride(status: .finished, startAt: start, departedAt: departed,
                                finishedAt: departed.addingTimeInterval(3725))
        XCTAssertEqual(GroupRideSummary.groupDuration(ride: finishedRide, now: now),
                       GroupRideGroupDuration(seconds: 3725, isOngoing: false))

        let noDeparted = ride(status: .finished, startAt: start, finishedAt: start.addingTimeInterval(100))
        XCTAssertEqual(GroupRideSummary.groupDuration(ride: noDeparted, now: now)?.seconds, 100, "無出發時間 → 用開始時間")

        let negative = ride(status: .finished, startAt: start, finishedAt: start.addingTimeInterval(-500))
        XCTAssertEqual(GroupRideSummary.groupDuration(ride: negative, now: now)?.seconds, 0, "負值 clamp 0")
    }

    func test_groupDuration_ongoingUsesInjectedNow_otherwiseNil() {
        let ongoing = ride(status: .departed, startAt: start, departedAt: now.addingTimeInterval(-3725))
        XCTAssertEqual(GroupRideSummary.groupDuration(ride: ongoing, now: now),
                       GroupRideGroupDuration(seconds: 3725, isOngoing: true))
        XCTAssertEqual(GroupRideSummary.groupDuration(ride: ongoing, now: now.addingTimeInterval(10))?.seconds, 3735)
        XCTAssertNil(GroupRideSummary.groupDuration(ride: ride(status: .open, startAt: start), now: now), "未出發")
        XCTAssertNil(GroupRideSummary.groupDuration(ride: ride(status: .finished, startAt: start), now: now),
                     "已結束但無結束時間（欄位未啟用）→ 不推算")
        XCTAssertNil(GroupRideSummary.groupDuration(ride: ride(status: .departed), now: now), "無任何起點")
    }

    func test_personalDuration_personalFirstElseComputed() {
        let r = ride(startAt: start, departedAt: departed)
        XCTAssertEqual(GroupRideSummary.personalDuration(signup: signup("A", finishedAt: departed.addingTimeInterval(500), duration: 42), ride: r), 42)
        XCTAssertEqual(GroupRideSummary.personalDuration(signup: signup("A", finishedAt: departed.addingTimeInterval(500)), ride: r), 500)
        XCTAssertEqual(GroupRideSummary.personalDuration(signup: signup("A", finishedAt: departed.addingTimeInterval(-60)), ride: r), 0, "clamp 0")
        XCTAssertNil(GroupRideSummary.personalDuration(signup: signup("A", duration: 42), ride: r), "未完騎 → nil")
        let noBase = ride()
        XCTAssertNil(GroupRideSummary.personalDuration(signup: signup("A", finishedAt: now), ride: noBase))
        XCTAssertEqual(GroupRideSummary.personalDuration(signup: signup("A", finishedAt: now, duration: 30), ride: noBase), 30)
    }

    func test_personalDistance_personalFirstElsePlanned() {
        let planned = ride(distance: 62_300)
        XCTAssertEqual(GroupRideSummary.personalDistance(signup: signup("A", distance: 50_000), ride: planned),
                       GroupRideMemberDistance(meters: 50_000, isPlanned: false))
        XCTAssertEqual(GroupRideSummary.personalDistance(signup: signup("A"), ride: planned),
                       GroupRideMemberDistance(meters: 62_300, isPlanned: true))
        XCTAssertNil(GroupRideSummary.personalDistance(signup: signup("A"), ride: ride()))
        XCTAssertEqual(GroupRideSummaryFormat.distanceText(GroupRideMemberDistance(meters: 62_300, isPlanned: true)), "62.3 km（計畫）")
    }

    func test_durationFormat() {
        XCTAssertEqual(GroupRideSummaryFormat.durationText(0), "0:00")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(59.9), "0:59", "秒數捨去")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(125), "2:05")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(3599), "59:59")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(3600), "1:00:00")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(3725), "1:02:05")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(36_000), "10:00:00")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(-5), "0:00")
        XCTAssertEqual(GroupRideSummaryFormat.durationText(.nan), "0:00")
    }

    func test_rateFormat() {
        XCTAssertEqual(GroupRideSummaryFormat.rateText(0.75), "75%")
        XCTAssertEqual(GroupRideSummaryFormat.rateText(2.0 / 3.0), "67%")
        XCTAssertEqual(GroupRideSummaryFormat.rateText(0.125), "13%", "四捨五入（非銀行家捨入）")
        XCTAssertEqual(GroupRideSummaryFormat.rateText(0), "0%")
        XCTAssertEqual(GroupRideSummaryFormat.rateText(nil), "—")
    }

    // MARK: - 分享文字

    func test_shareText_fullExactOutput() {
        let (r, rows) = fullScenario()
        let s = GroupRideSummary.make(ride: r, signups: rows, myDeviceId: "DEV-B", now: now)
        let text = GroupRideSummaryShareText.make(ride: r, summary: s, timeZone: taipei, now: now)
        XCTAssertEqual(text, """
        【約騎摘要】週六碧潭
        日期：1月15日（週五）
        計畫路線：62.3 km・爬升 850 m
        出發：08:10
        結束：11:25
        團體用時：3:15:00
        人數：報名 4・到場 3・完騎 2
        完騎（2）：
        ・阿明 3:00:00・62.3 km（計畫）
        ・小華 3:01:00・60.5 km
        已到未完騎：小美
        未到：阿土
        """)
        XCTAssertFalse(text.contains("路人"), "已取消者不列入分享")
        XCTAssertEqual(GroupRideSummaryShareText.subject(for: r), "約騎摘要：週六碧潭")
    }

    func test_shareText_minimal_omitsMissingLines() {
        let r = ride(status: .open, title: "  ")
        let s = GroupRideSummary.make(ride: r, signups: [], myDeviceId: "X", now: now)
        let text = GroupRideSummaryShareText.make(ride: r, summary: s, timeZone: taipei, now: now)
        XCTAssertEqual(text, "【約騎摘要】未命名約騎\n人數：報名 0・到場 0・完騎 0")
        XCTAssertFalse(text.contains("nil"))
        XCTAssertFalse(text.contains("\n\n"))
    }

    func test_shareText_ongoingAndFinishedWithoutDetails() {
        let r = ride(status: .departed, startAt: start, departedAt: now.addingTimeInterval(-3725))
        let s = GroupRideSummary.make(ride: r, signups: [signup("A", nickname: "甲\n乙", finishedAt: now)],
                                      myDeviceId: "X", now: now)
        let text = GroupRideSummaryShareText.make(ride: r, summary: s, timeZone: taipei, now: now)
        XCTAssertTrue(text.contains("出發：14:57"), text)
        XCTAssertFalse(text.contains("結束："))
        XCTAssertTrue(text.contains("團體用時：1:02:05（進行中）"), text)
        XCTAssertTrue(text.contains("完騎（1）：\n・甲 乙 1:02:05"), "暱稱單行化；無距離只顯示用時：\(text)")
        XCTAssertFalse(text.contains("未到："))
    }

    func test_shareText_crossYearShowsYear() {
        let r = ride(status: .finished, startAt: now.addingTimeInterval(400 * 24 * 3600))
        let s = GroupRideSummary.make(ride: r, signups: [], myDeviceId: "X", now: now)
        let text = GroupRideSummaryShareText.make(ride: r, summary: s, timeZone: taipei, now: now)
        XCTAssertTrue(text.contains("日期：2028年"), text)
    }

    // MARK: - 權限

    func test_policy_canFinishRide() {
        XCTAssertTrue(GroupRidePolicy.canFinishRide(status: .open, isLeader: true))
        XCTAssertTrue(GroupRidePolicy.canFinishRide(status: .departed, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canFinishRide(status: .finished, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canFinishRide(status: .cancelled, isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canFinishRide(status: .unknown("x"), isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canFinishRide(status: .departed, isLeader: false))
    }

    func test_policy_canMarkFinished() {
        let me = signup("dev-me")
        let other = signup("DEV-A")
        // 隊友：只能自己（device_id 不分大小寫）；未點名也可
        XCTAssertTrue(GroupRidePolicy.canMarkFinished(status: .departed, target: me, actorDeviceId: "DEV-ME", isLeader: false))
        XCTAssertTrue(GroupRidePolicy.canMarkFinished(status: .finished, target: me, actorDeviceId: "DEV-ME", isLeader: false))
        XCTAssertFalse(GroupRidePolicy.canMarkFinished(status: .departed, target: other, actorDeviceId: "DEV-ME", isLeader: false))
        // 團長：任何已報名者
        XCTAssertTrue(GroupRidePolicy.canMarkFinished(status: .departed, target: other, actorDeviceId: "DEV-L", isLeader: true))
        // 團狀態 / 報名狀態
        for status in [GroupRideStatus.open, .cancelled, .unknown("x")] {
            XCTAssertFalse(GroupRidePolicy.canMarkFinished(status: status, target: other, actorDeviceId: "DEV-L", isLeader: true), "\(status)")
        }
        XCTAssertFalse(GroupRidePolicy.canMarkFinished(status: .departed, target: signup("DEV-A", status: .cancelled),
                                                       actorDeviceId: "DEV-L", isLeader: true), "已取消報名者不可標記")
        XCTAssertFalse(GroupRidePolicy.canMarkFinished(status: .departed, target: nil, actorDeviceId: "DEV-L", isLeader: true))
        XCTAssertFalse(GroupRidePolicy.canMarkFinished(status: .departed, target: signup(""), actorDeviceId: "", isLeader: false))
    }

    // MARK: - 標記表單

    func test_finishInput_parse() {
        XCTAssertEqual(try GroupRideFinishInput.parse(distanceText: "62.5", durationText: "185").get(),
                       GroupRideFinishValues(distanceMeters: 62_500, durationSeconds: 11_100))
        XCTAssertEqual(try GroupRideFinishInput.parse(distanceText: "  ", durationText: "").get(),
                       GroupRideFinishValues(distanceMeters: nil, durationSeconds: nil), "可清空")
        XCTAssertEqual(try GroupRideFinishInput.parse(distanceText: "42,5", durationText: " 90 ").get().distanceMeters, 42_500)
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "abc", durationText: ""), .failure(.invalidDistance))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "0", durationText: ""), .failure(.invalidDistance))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "-1", durationText: ""), .failure(.invalidDistance))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "2000.1", durationText: ""), .failure(.invalidDistance))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "inf", durationText: ""), .failure(.invalidDistance))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "", durationText: "2881"), .failure(.invalidDuration))
        XCTAssertEqual(GroupRideFinishInput.parse(distanceText: "", durationText: "x"), .failure(.invalidDuration))
        XCTAssertTrue(GroupRideFinishInputIssue.invalidDistance.message.contains("公里"))
    }

    func test_finishInput_defaults() {
        XCTAssertEqual(GroupRideFinishInput.defaultDistanceText(ride: ride(distance: 62_349)), "62.3")
        XCTAssertEqual(GroupRideFinishInput.defaultDistanceText(ride: ride()), "")
        let r = ride(status: .departed, startAt: start, departedAt: now.addingTimeInterval(-185 * 60 - 20))
        XCTAssertEqual(GroupRideFinishInput.defaultDurationText(ride: r, now: now), "185")
        let finished = ride(status: .finished, startAt: start, departedAt: departed, finishedAt: departed.addingTimeInterval(90 * 60))
        XCTAssertEqual(GroupRideFinishInput.defaultDurationText(ride: finished, now: now), "90", "已結束：以結束時間推算")
        XCTAssertEqual(GroupRideFinishInput.defaultDurationText(ride: ride(), now: now), "", "無起點")
        XCTAssertEqual(GroupRideFinishInput.defaultDurationText(ride: ride(startAt: now.addingTimeInterval(60)), now: now), "")
    }

    // MARK: - Payload / 解碼

    func test_finishPayload_json_markAndUndo() throws {
        let mark = body(try JSONEncoder().encode(RideFinishPayload.mark(
            by: "DEV-L", now: now, values: GroupRideFinishValues(distanceMeters: 62_349.6, durationSeconds: 11_100))))
        XCTAssertEqual(Set(mark.keys), ["finished_at", "finished_by_device_id", "personal_distance_m",
                                        "personal_duration_s", "updated_at"])
        XCTAssertEqual(mark["finished_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(mark["finished_by_device_id"] as? String, "DEV-L")
        XCTAssertEqual(mark["personal_distance_m"] as? Int, 62_350, "整數公尺")
        XCTAssertEqual(mark["personal_duration_s"] as? Int, 11_100)

        let blank = body(try JSONEncoder().encode(RideFinishPayload.mark(by: "DEV-L", now: now, values: GroupRideFinishValues())))
        XCTAssertTrue(blank["personal_distance_m"] is NSNull, "空值寫 null")
        XCTAssertTrue(blank["personal_duration_s"] is NSNull)

        let undo = body(try JSONEncoder().encode(RideFinishPayload.undo(now: now)))
        XCTAssertEqual(Set(undo.keys), Set(mark.keys), "取消標記：四欄明確送 null")
        for k in ["finished_at", "finished_by_device_id", "personal_distance_m", "personal_duration_s"] {
            XCTAssertTrue(undo[k] is NSNull, k)
        }
        XCTAssertFalse(undo.keys.contains("status"), "不動報名狀態")
    }

    func test_statusPatch_json_departAndFinishWithSummaryFields() throws {
        let depart = GroupRideStatusPatch.depart(teamCode: "0420", departedAt: now)
        let d = body(try JSONEncoder().encode(depart))
        XCTAssertEqual(Set(d.keys), ["status", "tracking_team_code", "departed_at"])
        XCTAssertEqual(d["departed_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(Set(body(try JSONEncoder().encode(depart.withoutSummaryFields)).keys), ["status", "tracking_team_code"])

        let finish = GroupRideStatusPatch.finish(at: now)
        let f = body(try JSONEncoder().encode(finish))
        XCTAssertEqual(Set(f.keys), ["status", "finished_at"])
        XCTAssertEqual(f["status"] as? String, "finished")
        XCTAssertEqual(Set(body(try JSONEncoder().encode(finish.withoutSummaryFields)).keys), ["status"])
        XCTAssertTrue(finish.hasSummaryFields)
        XCTAssertFalse(finish.withoutSummaryFields.hasSummaryFields)
    }

    func test_decode_summaryFields_presentNullAndAbsent() throws {
        let rides = try JSONDecoder().decode([GroupRide].self, from: Data("""
        [\(Self.rideJSON(status: "finished", departed: departed, finished: now)),
         \(Self.rideJSON(status: "departed")),
         \(Self.rideJSON(status: "open", legacy: true))]
        """.utf8))
        XCTAssertEqual(rides[0].departedAt, departed)
        XCTAssertEqual(rides[0].finishedAt, now)
        XCTAssertNil(rides[1].departedAt, "null")
        XCTAssertNil(rides[2].finishedAt, "舊資料列無欄位")

        let signups = try JSONDecoder().decode([RideSignup].self, from: Data("""
        [\(Self.signupJSON("A", finished: now, by: "DEV-L", distance: 60500, duration: 10860)),
         \(Self.signupJSON("B")),
         \(Self.signupJSON("C", legacy: true)),
         {"ride_id":"R1","device_id":"D","personal_distance_m":"12.5","personal_duration_s":-3}]
        """.utf8))
        XCTAssertEqual(signups[0].finishedAt, now)
        XCTAssertEqual(signups[0].finishedByDeviceId, "DEV-L")
        XCTAssertEqual(signups[0].personalDistanceM, 60_500)
        XCTAssertEqual(signups[0].personalDurationS, 10_860)
        XCTAssertTrue(signups[0].isFinished)
        XCTAssertNil(signups[1].finishedAt)
        XCTAssertNil(signups[2].finishedAt)
        XCTAssertFalse(signups[2].isFinished)
        XCTAssertEqual(signups[3].personalDistanceM, 12.5, "寬鬆數字")
        XCTAssertNil(signups[3].personalDurationS, "負值視為無值")
    }

    func test_finishOverlay_inFlightOverridesStaleRows() {
        let optimistic = signup("DEV-A", finishedAt: now, distance: 1000)
        let stale = [signup("DEV-A"), signup("DEV-B")]
        let key = GroupRideCheckinOverlay.key(rideId: "R1", deviceId: "dev-a")
        let out = GroupRideFinishOverlay.apply(stale, inFlight: [key: optimistic], rideId: "R1")
        XCTAssertEqual(out[0].finishedAt, now)
        XCTAssertEqual(out[0].personalDistanceM, 1000)
        XCTAssertNil(out[1].finishedAt)
        XCTAssertEqual(GroupRideFinishOverlay.apply(stale, inFlight: [:], rideId: "R1"), stale)

        let undone = GroupRideFinishOverlay.optimistic(optimistic, payload: .undo(now: now))
        XCTAssertNil(undone.finishedAt)
        XCTAssertNil(undone.personalDistanceM)
    }

    // MARK: - Client：選填欄位降級

    func test_isMissingSummaryColumn_matrix() {
        let cols = GroupRideSupabaseClient.summaryRideColumns
        XCTAssertTrue(GroupRideSupabaseClient.isMissingSummaryColumn(TeamSupabaseError.http(status: 400, body: Self.missingDepartedAt), columns: cols))
        XCTAssertTrue(GroupRideSupabaseClient.isMissingSummaryColumn(TeamSupabaseError.http(status: 400, body: Self.missingFinishedAtSelect), columns: cols))
        XCTAssertTrue(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: #"{"code":"PGRST204","message":"Could not find a column in the schema cache"}"#), columns: cols),
            "未點名欄位的舊版訊息")
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: #"{"code":"PGRST204","message":"Could not find the 'gpx_name' column of 'group_rides' in the schema cache"}"#), columns: cols),
            "點名其他欄位：降級救不了")
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(TeamSupabaseError.http(status: 500, body: Self.missingDepartedAt), columns: cols))
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(TeamSupabaseError.http(status: 400, body: #"{"code":"23514"}"#), columns: cols))
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(TeamSupabaseError.network("x"), columns: cols))
    }

    func test_columns_summaryAreOptionalAndLegacyMatchesOldSchema() {
        XCTAssertEqual(Set(GroupRideSupabaseClient.summaryRideColumns), ["departed_at", "finished_at"])
        XCTAssertEqual(Set(GroupRideSupabaseClient.legacyRideColumns),
                       GroupRideClientTests.legacySqlRideColumns.subtracting(["gpx_text"]))
        XCTAssertEqual(Set(GroupRideSupabaseClient.summarySignupColumns),
                       ["finished_at", "finished_by_device_id", "personal_distance_m", "personal_duration_s"])
    }

    func test_client_fetchRide_missingColumn_retriesLegacyOnceAndRemembers() async throws {
        TeamStubURLProtocol.reset([
            .init(status: 400, body: Self.missingFinishedAtSelect),
            .init(status: 200, body: "[\(Self.rideJSON(status: "open", legacy: true))]"),
            .init(status: 200, body: "[\(Self.rideJSON(status: "open", legacy: true))]"),
        ])
        let client = makeClient()
        let ride = try await client.fetchRide(code: "ABC234")
        XCTAssertEqual(ride?.id, "R1", "降級重查成功，不崩")
        XCTAssertNil(ride?.departedAt)
        var reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2)
        XCTAssertTrue(selectColumns(reqs[0].request).isSuperset(of: ["departed_at", "finished_at"]))
        XCTAssertEqual(selectColumns(reqs[1].request), GroupRideClientTests.legacySqlRideColumns.subtracting(["gpx_text"]))
        XCTAssertEqual(client.rideSummaryColumnsAvailable, false)

        // 記住降級：之後直接用舊欄位，不再多打一次失敗請求
        _ = try await client.fetchRide(code: "ABC234")
        reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 3)
        XCTAssertFalse(selectColumns(reqs[2].request).contains("departed_at"))

        // 過了重新探測間隔才再試新欄位（團長執行 SQL 後不必重開 App）
        XCTAssertFalse(client.shouldIncludeRideSummary(now: Date()))
        XCTAssertTrue(client.shouldIncludeRideSummary(now: Date().addingTimeInterval(GroupRideSupabaseClient.summaryReprobeInterval + 1)))
    }

    func test_client_fetchRide_success_marksAvailable() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.rideJSON(status: "departed", departed: departed))]")])
        let client = makeClient()
        XCTAssertNil(client.rideSummaryColumnsAvailable, "尚未得知")
        let r = try await client.fetchRide(code: "ABC234")
        XCTAssertEqual(r?.departedAt, departed)
        XCTAssertEqual(client.rideSummaryColumnsAvailable, true)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
    }

    func test_client_otherMissingColumn_doesNotRetry() async {
        TeamStubURLProtocol.reset([
            .init(status: 400, body: #"{"code":"42703","message":"column \"gpx_name\" of relation \"group_rides\" does not exist"}"#),
        ])
        let client = makeClient()
        do { _ = try await client.fetchRide(code: "ABC234"); XCTFail("應拋錯") }
        catch { XCTAssertEqual(GroupRideErrorText.classify(error), .schemaOutdated) }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        XCTAssertNil(client.rideSummaryColumnsAvailable, "不誤判摘要欄位")
    }

    func test_client_departPatch_missingDepartedAt_resendsWithoutIt() async throws {
        TeamStubURLProtocol.reset([
            .init(status: 400, body: Self.missingDepartedAt),
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420", legacy: true))]"),
        ])
        let client = makeClient()
        let r = try await client.updateRide(rideId: "R1", patch: .depart(teamCode: "0420", departedAt: now), expectedStatus: .open)
        XCTAssertEqual(r?.status, .departed, "出發不因摘要欄位失敗")
        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(body(reqs[0].body)["departed_at"] as? String, TeamDateCoding.format(now))
        XCTAssertEqual(Set(body(reqs[1].body).keys), ["status", "tracking_team_code"])
        XCTAssertEqual(query(reqs[1].request)["status"], "eq.open", "降級重送仍保留樂觀鎖")
        XCTAssertFalse(selectColumns(reqs[1].request).contains("departed_at"))
        XCTAssertEqual(client.rideSummaryColumnsAvailable, false)
    }

    func test_client_finishRide_optimisticLockQueryAndBody() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.rideJSON(status: "finished", finished: now))]")])
        let r = try await makeClient().finishRide(rideId: "R1", leaderDeviceId: "DEV-ME", now: now)
        XCTAssertEqual(r?.status, .finished)
        XCTAssertEqual(r?.finishedAt, now)
        let req = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(req.request.httpMethod, "PATCH")
        XCTAssertEqual(req.request.url?.path, "/rest/v1/group_rides")
        let q = query(req.request)
        XCTAssertEqual(q["id"], "eq.R1")
        XCTAssertEqual(q["leader_device_id"], "eq.DEV-ME")
        XCTAssertEqual(q["status"], "in.(open,departed)")
        XCTAssertFalse(q["select"]?.contains("gpx_text") ?? true)
        XCTAssertTrue((req.request.value(forHTTPHeaderField: "Prefer") ?? "").contains("return=representation"))
        let b = body(req.body)
        XCTAssertEqual(Set(b.keys), ["status", "finished_at"])
        XCTAssertEqual(b["status"] as? String, "finished")
        XCTAssertEqual(b["finished_at"] as? String, TeamDateCoding.format(now))
    }

    func test_client_finishRide_missingColumn_writesStatusOnly() async throws {
        TeamStubURLProtocol.reset([
            .init(status: 400, body: #"{"code":"PGRST204","message":"Could not find the 'finished_at' column of 'group_rides' in the schema cache"}"#),
            .init(status: 200, body: "[\(Self.rideJSON(status: "finished", legacy: true))]"),
        ])
        let r = try await makeClient().finishRide(rideId: "R1", leaderDeviceId: "DEV-ME", now: now)
        XCTAssertEqual(r?.status, .finished)
        XCTAssertNil(r?.finishedAt)
        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(Set(body(reqs[1].body).keys), ["status"])
        XCTAssertEqual(query(reqs[1].request)["leader_device_id"], "eq.DEV-ME")
        XCTAssertEqual(query(reqs[1].request)["status"], "in.(open,departed)")
    }

    func test_client_setFinish_patchFieldsAndGuard() async throws {
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-A", finished: now, by: "DEV-L"))]")])
        let client = makeClient()
        let row = try await client.setFinish(rideId: "R1", deviceId: "DEV-A",
                                             payload: .mark(by: "DEV-L", now: now, values: GroupRideFinishValues()))
        XCTAssertEqual(row?.finishedAt, now)
        XCTAssertEqual(client.signupSummaryColumnsAvailable, true)
        let req = try XCTUnwrap(TeamStubURLProtocol.requests.first)
        XCTAssertEqual(req.request.httpMethod, "PATCH")
        XCTAssertEqual(req.request.url?.path, "/rest/v1/ride_signups")
        let q = query(req.request)
        XCTAssertEqual(q["ride_id"], "eq.R1")
        XCTAssertEqual(q["device_id"], "eq.DEV-A")
        XCTAssertEqual(q["status"], "eq.registered", "已取消報名者不會被標記")
        XCTAssertEqual(Set(body(req.body).keys),
                       ["finished_at", "finished_by_device_id", "personal_distance_m", "personal_duration_s", "updated_at"])
    }

    func test_client_setFinish_missingColumn_throwsFriendlyErrorWithoutRetry() async {
        TeamStubURLProtocol.reset([.init(status: 400, body: Self.missingSignupFinishedAt)])
        let client = makeClient()
        do {
            _ = try await client.setFinish(rideId: "R1", deviceId: "DEV-A", payload: .undo(now: now))
            XCTFail("應拋錯")
        } catch {
            XCTAssertTrue(error is GroupRideSummaryFieldsUnavailableError)
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "無法降級：不重送、不假裝成功")
        XCTAssertEqual(client.signupSummaryColumnsAvailable, false)
    }

    // MARK: - Client：無引號 42703 訊息（column x.y does not exist）

    private static let unquotedMissingGpxName =
        #"{"code":"42703","details":null,"hint":null,"message":"column group_rides.gpx_name does not exist"}"#
    private static let unquotedMissingSignupStatus =
        #"{"code":"42703","details":null,"hint":null,"message":"column ride_signups.status does not exist"}"#
    private static let unquotedMissingSignupDistance =
        #"{"code":"42703","details":null,"hint":null,"message":"column ride_signups.personal_distance_m does not exist"}"#

    func test_isMissingSummaryColumn_unquotedNamesOtherColumn_notSummary() {
        XCTAssertEqual(GroupRideSupabaseClient.unquotedMissingColumns(in: "column group_rides.gpx_name does not exist"), ["gpx_name"])
        XCTAssertEqual(GroupRideSupabaseClient.unquotedMissingColumns(in: "column status does not exist"), ["status"])
        XCTAssertEqual(GroupRideSupabaseClient.unquotedMissingColumns(in: #"column "status" does not exist"#), [], "引號格式交給 namedColumns")
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: Self.unquotedMissingGpxName), columns: GroupRideSupabaseClient.summaryRideColumns),
            "無引號點名其他欄位：降級救不了")
        XCTAssertFalse(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: Self.unquotedMissingSignupStatus), columns: GroupRideSupabaseClient.summarySignupColumns))
        XCTAssertTrue(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: Self.missingFinishedAtSelect), columns: GroupRideSupabaseClient.summaryRideColumns),
            "無引號摘要欄位仍判為缺失")
        XCTAssertTrue(GroupRideSupabaseClient.isMissingSummaryColumn(
            TeamSupabaseError.http(status: 400, body: Self.unquotedMissingSignupDistance), columns: GroupRideSupabaseClient.summarySignupColumns))
    }

    func test_client_fetchRide_unquotedOtherColumn_throwsWithoutLegacyRetry() async {
        TeamStubURLProtocol.reset([
            .init(status: 400, body: Self.unquotedMissingGpxName),
            .init(status: 200, body: "[\(Self.rideJSON(status: "open", legacy: true))]"),
        ])
        let client = makeClient()
        do {
            _ = try await client.fetchRide(code: "ABC234")
            XCTFail("應拋錯")
        } catch {
            guard case .some(.http(let status, _)) = error as? TeamSupabaseError else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 400, "原錯誤上拋，不掩蓋")
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1, "不降級重送")
        XCTAssertNotEqual(client.rideSummaryColumnsAvailable, false, "不誤記摘要欄位不存在")
    }

    func test_client_setFinish_unquotedOtherColumn_notFieldsUnavailable() async {
        TeamStubURLProtocol.reset([.init(status: 400, body: Self.unquotedMissingSignupStatus)])
        let client = makeClient()
        do {
            _ = try await client.setFinish(rideId: "R1", deviceId: "DEV-A", payload: .undo(now: now))
            XCTFail("應拋錯")
        } catch {
            XCTAssertFalse(error is GroupRideSummaryFieldsUnavailableError, "非摘要欄位：不顯示「摘要欄位尚未啟用」")
            guard case .some(.http(let status, _)) = error as? TeamSupabaseError else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 400)
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        XCTAssertNotEqual(client.signupSummaryColumnsAvailable, false)
    }

    func test_client_setFinish_unquotedSummaryColumn_throwsFieldsUnavailable() async {
        TeamStubURLProtocol.reset([.init(status: 400, body: Self.unquotedMissingSignupDistance)])
        let client = makeClient()
        do {
            _ = try await client.setFinish(rideId: "R1", deviceId: "DEV-A", payload: .undo(now: now))
            XCTFail("應拋錯")
        } catch {
            XCTAssertTrue(error is GroupRideSummaryFieldsUnavailableError)
        }
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        XCTAssertEqual(client.signupSummaryColumnsAvailable, false)
    }

    func test_client_fetchAllSignups_includesCancelled_andDetectsColumns() async throws {
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.signupJSON("A", legacy: true)),\(Self.signupJSON("B", status: "cancelled", legacy: true))]"),
            .init(status: 200, body: "[]"),
            .init(status: 200, body: "[\(Self.signupJSON("A"))]"),
        ])
        let client = makeClient()
        let rows = try await client.fetchAllSignups(rideId: "R1")
        XCTAssertEqual(rows.map(\.status), [.registered, .cancelled])
        let q = query(try XCTUnwrap(TeamStubURLProtocol.requests.first).request)
        XCTAssertEqual(q["ride_id"], "eq.R1")
        XCTAssertNil(q["status"], "摘要需含已取消報名")
        XCTAssertEqual(q["select"], "*")
        XCTAssertEqual(client.signupSummaryColumnsAvailable, false, "舊 schema 列無摘要欄位")

        _ = try await client.fetchAllSignups(rideId: "R1")
        XCTAssertEqual(client.signupSummaryColumnsAvailable, false, "空陣列不改變判斷")
        _ = try await client.fetchAllSignups(rideId: "R1")
        XCTAssertEqual(client.signupSummaryColumnsAvailable, true)
    }

    // MARK: - Controller：結束約騎

    @MainActor
    func test_controller_finishRide_leaderSuccess() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-ME", startAt: start, departedAt: departed)
        c.openDetail(r)
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.rideJSON(status: "finished", departed: departed, finished: now))]")])
        await c.finishRide(r, now: now)
        XCTAssertEqual(c.detailRide?.status, .finished)
        XCTAssertEqual(c.detailRide?.finishedAt, now)
        XCTAssertEqual(c.detailMessage, .success("已結束約騎"))
        XCTAssertFalse(c.isBusy)
        XCTAssertFalse(c.isFinishingRide)
        XCTAssertEqual(c.summaryFieldsAvailable, true)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
        XCTAssertFalse(c.canFinishRide(c.detailRide!), "已結束不可再按")
    }

    @MainActor
    func test_controller_finishRide_nonLeaderOrClosedBlocked_noRequest() async {
        let member = makeController(deviceId: "DEV-X")
        let r = ride(status: .departed, leader: "DEV-ME")
        member.openDetail(r)
        await member.finishRide(r, now: now)
        XCTAssertEqual(member.detailMessage, .warning("只有團長可以結束約騎"))

        let leader = makeController(deviceId: "DEV-ME")
        let done = ride(status: .finished, leader: "DEV-ME")
        leader.openDetail(done)
        await leader.finishRide(done, now: now)
        XCTAssertEqual(leader.detailMessage, .warning("此團已結束，無法結束約騎"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_controller_finishRide_emptyResult_refetchDecides() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .open, leader: "DEV-ME")
        c.openDetail(r)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),
            .init(status: 200, body: "[\(Self.rideJSON(status: "finished", finished: now))]"),
        ])
        await c.finishRide(r, now: now)
        XCTAssertEqual(c.detailRide?.status, .finished)
        XCTAssertEqual(c.detailMessage, .info("此團已結束"), "可能另一台已結束：冪等")

        let c2 = makeController(deviceId: "DEV-ME")
        c2.openDetail(r)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),
            .init(status: 200, body: "[\(Self.rideJSON(status: "cancelled"))]"),
        ])
        await c2.finishRide(r, now: now)
        XCTAssertEqual(c2.detailRide?.status, .cancelled)
        XCTAssertEqual(c2.detailMessage?.tone, .warning)
        XCTAssertTrue(c2.detailMessage?.text.contains("未結束約騎") == true)
    }

    @MainActor
    func test_controller_finishRide_failureKeepsStatusAndShowsError() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-ME")
        c.openDetail(r)
        TeamStubURLProtocol.reset([.init(status: 500, body: "boom")])
        await c.finishRide(r, now: now)
        XCTAssertEqual(c.detailRide?.status, .departed, "不假裝已結束")
        XCTAssertEqual(c.detailMessage?.tone, .error)
        XCTAssertTrue(c.detailMessage?.text.hasPrefix("結束約騎失敗") == true)
        XCTAssertFalse(c.isBusy)
    }

    @MainActor
    func test_controller_depart_writesDepartedAt_andDegradesWhenMissing() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .open, leader: "DEV-ME", startAt: start)
        c.openDetail(r)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: ""),                                   // rpc cleanup
            .init(status: 201, body: #"[{"id":"T1","code":"0420"}]"#),
            .init(status: 400, body: Self.missingDepartedAt),
            .init(status: 200, body: "[\(Self.rideJSON(status: "departed", tracking: "0420", legacy: true))]"),
        ])
        let code = await c.depart(r, now: now)
        XCTAssertEqual(code, "0420", "出發不可因摘要欄位失敗")
        XCTAssertEqual(c.detailRide?.status, .departed)
        let reqs = TeamStubURLProtocol.requests
        XCTAssertEqual(reqs.count, 4)
        XCTAssertEqual(body(reqs[2].body)["departed_at"] as? String, TeamDateCoding.format(now))
        XCTAssertNil(body(reqs[3].body)["departed_at"])
        XCTAssertEqual(c.summaryFieldsAvailable, false, "摘要頁據此顯示提示")
    }

    // MARK: - Controller：摘要名單 / 標記完騎

    @MainActor
    func test_controller_loadSummary_includesCancelled_legacyRowsFlagUnavailable() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L", startAt: start)
        await openWithSummary(c, ride: r, rows: [
            Self.signupJSON("DEV-ME", checkedIn: start, legacy: true),
            Self.signupJSON("DEV-X", status: "cancelled", legacy: true),
        ])
        let s = c.summary(for: r, now: now)
        XCTAssertEqual(s.registeredCount, 1)
        XCTAssertEqual(s.cancelledCount, 1)
        XCTAssertEqual(s.finishedCount, 0, "欄位未啟用：完騎數為 0，名單照常")
        XCTAssertEqual(c.summaryFieldsAvailable, false)
    }

    @MainActor
    func test_controller_markSelf_optimisticThenServerRow() async throws {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L", startAt: start)
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-ME")])

        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[\(Self.signupJSON("DEV-ME", finished: now, by: "DEV-ME", distance: 42_000, duration: 5400))]"),
        ], onRequest: { i in if i == 0 { _ = gate.wait(timeout: .now() + 5) } })
        var released = false
        defer { if !released { gate.signal() } }
        let genBefore = c.summaryGeneration
        let values = GroupRideFinishValues(distanceMeters: 42_000, durationSeconds: 5400)
        let t = Task { await c.setFinished(r, deviceId: "DEV-ME", finished: true, values: values, now: now) }
        try await waitUntil { TeamStubURLProtocol.requests.count == 1 }
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 1, "按下即樂觀標記")
        XCTAssertTrue(c.isFinishMarkInFlight(rideId: "R1", deviceId: "DEV-ME"))
        XCTAssertGreaterThan(c.summaryGeneration, genBefore, "寫入前已發出的輪詢回應作廢")

        gate.signal(); released = true
        let result = await t.value
        XCTAssertEqual(result, .done)
        XCTAssertFalse(c.isFinishMarkInFlight(rideId: "R1", deviceId: "DEV-ME"))
        let me = try XCTUnwrap(c.summary(for: r, now: now).group(.finished).first)
        XCTAssertEqual(me.durationSeconds, 5400)
        XCTAssertEqual(me.distance, GroupRideMemberDistance(meters: 42_000, isPlanned: false))
        XCTAssertEqual(c.summaryMessage?.tone, .success)
        let b = body(TeamStubURLProtocol.requests[0].body)
        XCTAssertEqual(b["finished_by_device_id"] as? String, "DEV-ME", "操作者")
        XCTAssertEqual(b["personal_distance_m"] as? Int, 42_000)
        XCTAssertEqual(b["personal_duration_s"] as? Int, 5400)
    }

    @MainActor
    func test_controller_mark_failureRevertsAndShowsError() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .finished, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([.init(status: 500, body: "boom")])
        let result = await c.setFinished(r, deviceId: "DEV-ME", finished: true, now: now)
        guard case .failed = result else { return XCTFail("應失敗：\(result)") }
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 0, "失敗回復，不假裝成功")
        XCTAssertEqual(c.summaryMessage?.tone, .error)
        XCTAssertTrue(c.summaryMessage?.text.hasPrefix("標記完騎失敗") == true)
        XCTAssertFalse(c.isFinishMarkInFlight(rideId: "R1", deviceId: "DEV-ME"))
    }

    @MainActor
    func test_controller_mark_fieldsUnavailable_revertsWithFriendlyMessage() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-ME")])
        TeamStubURLProtocol.reset([.init(status: 400, body: Self.missingSignupFinishedAt)])
        let result = await c.setFinished(r, deviceId: "DEV-ME", finished: true, now: now)
        XCTAssertEqual(result, .fieldsUnavailable)
        XCTAssertEqual(c.summaryMessage, .warning("摘要欄位尚未啟用，請團長執行增量 SQL 後再試"))
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 0)
        XCTAssertEqual(c.summaryFieldsAvailable, false)
        XCTAssertEqual(TeamStubURLProtocol.requests.count, 1)
    }

    @MainActor
    func test_controller_mark_permissions_noRequestWhenBlocked() async {
        // 隊友不可標記別人
        let member = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(member, ride: r, rows: [Self.signupJSON("DEV-ME"), Self.signupJSON("DEV-A"),
                                                      Self.signupJSON("DEV-X", status: "cancelled")])
        var result = await member.setFinished(r, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result, .notAllowed("只有團長可以為其他隊友標記完騎"))
        // 已取消報名者不可標記
        result = await member.setFinished(r, deviceId: "DEV-X", finished: true, now: now)
        XCTAssertEqual(result, .notAllowed("此人不在報名名單（未報名或已取消報名），無法標記完騎"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)

        // 未出發（open）不可標記
        let open = ride(status: .open, leader: "DEV-ME")
        let leader = makeController(deviceId: "DEV-ME")
        await openWithSummary(leader, ride: open, rows: [Self.signupJSON("DEV-A")])
        result = await leader.setFinished(open, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result, .notAllowed("尚未出發，無法標記完騎"))
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_controller_leaderMarksOtherUncheckedMember_andUndoSendsNulls() async {
        let c = makeController(deviceId: "DEV-L")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-A", finished: now, by: "DEV-L"))]")])
        var result = await c.setFinished(r, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result, .done, "團長可標記未點名者（不自動補點名）")
        let a = c.summarySignups.first { $0.deviceId == "DEV-A" }
        XCTAssertNil(a?.checkedInAt)
        XCTAssertEqual(a?.finishedByDeviceId, "DEV-L")
        XCTAssertNil(body(TeamStubURLProtocol.requests[0].body)["checked_in_at"], "不送點名欄位")

        TeamStubURLProtocol.reset([.init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]")])
        result = await c.setFinished(r, deviceId: "DEV-A", finished: false, now: now)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 0)
        let b = body(TeamStubURLProtocol.requests[0].body)
        for k in ["finished_at", "finished_by_device_id", "personal_distance_m", "personal_duration_s"] {
            XCTAssertTrue(b[k] is NSNull, k)
        }
    }

    @MainActor
    func test_controller_mark_emptyResult_targetCancelled_reportsNotRegistered() async {
        let c = makeController(deviceId: "DEV-L")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", status: "cancelled"))]"),
        ])
        let result = await c.setFinished(r, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result, .notRegistered)
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 0)
        XCTAssertEqual(c.summary(for: r, now: now).cancelledCount, 1, "以重讀結果更新名單")
        XCTAssertEqual(c.summaryMessage?.tone, .warning)
    }

    @MainActor
    func test_controller_mark_emptyResult_stillRegistered_reportsFailure() async {
        let c = makeController(deviceId: "DEV-L")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-A")])
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),                                   // 規則拒絕：PostgREST 只回空列
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A"))]"),
        ])
        let result = await c.setFinished(r, deviceId: "DEV-A", finished: true, now: now)
        guard case .failed(let m) = result else { return XCTFail("應失敗：\(result)") }
        XCTAssertTrue(m.contains("未完成"), m)
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 0, "不假裝成功")
    }

    @MainActor
    func test_controller_mark_emptyResult_staleRefetchDoesNotOverwriteNewerRoster() async throws {
        let c = makeController(deviceId: "DEV-L")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-A"), Self.signupJSON("DEV-B")])
        let gate = DispatchSemaphore(value: 0)
        TeamStubURLProtocol.reset([
            .init(status: 200, body: "[]"),                                                     // #0 A 標記：空列
            .init(status: 200, body: "[\(Self.signupJSON("DEV-A", status: "cancelled")),\(Self.signupJSON("DEV-B"))]",
                  hold: gate),                                                                  // #1 重讀（卡住）
            .init(status: 200, body: "[\(Self.signupJSON("DEV-B", finished: now, by: "DEV-L"))]"),  // #2 B 標記成功
        ])
        var released = false
        defer { if !released { gate.signal() } }
        let t = Task { await c.setFinished(r, deviceId: "DEV-A", finished: true, now: now) }
        try await waitUntil { TeamStubURLProtocol.requests.count == 2 }
        let other = await c.setFinished(r, deviceId: "DEV-B", finished: true, now: now)
        XCTAssertEqual(other, .done)

        gate.signal(); released = true
        let result = await t.value
        XCTAssertEqual(result, .notRegistered, "判定仍依重讀結果")
        XCTAssertEqual(c.summarySignups.first { $0.deviceId == "DEV-B" }?.finishedAt, now,
                       "重讀期間已有較新寫入：較舊回應不覆寫名單")
        XCTAssertEqual(c.summary(for: r, now: now).finishedCount, 1)
    }

    @MainActor
    func test_controller_mark_ignoresOtherRideRows_andOtherRideEarlyReturnKeepsBanner() async {
        let c = makeController(deviceId: "DEV-L")
        let r = ride(status: .departed, leader: "DEV-L")
        let otherRideRow = Self.signupJSON("DEV-A")
            .replacingOccurrences(of: #""ride_id":"R1""#, with: #""ride_id":"R2""#)
        await openWithSummary(c, ride: r, rows: [otherRideRow])
        let result = await c.setFinished(r, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result, .notAllowed("此人不在報名名單（未報名或已取消報名），無法標記完騎"), "別團的列不算本團報名")
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
        XCTAssertEqual(c.summaryMessage?.tone, .warning)

        // 非目前詳情團的早期返回：不把提示寫到目前摘要頁
        c.summaryMessage = nil
        let r2 = GroupRide(id: "R2", code: "XYZ789", title: "別團", startAt: nil, distanceMeters: nil,
                           ascentMeters: nil, leaderDeviceId: "DEV-L", status: .open,
                           departedAt: nil, finishedAt: nil)
        let result2 = await c.setFinished(r2, deviceId: "DEV-A", finished: true, now: now)
        XCTAssertEqual(result2, .notAllowed("尚未出發，無法標記完騎"))
        XCTAssertNil(c.summaryMessage)
        XCTAssertTrue(TeamStubURLProtocol.requests.isEmpty)
    }

    @MainActor
    func test_controller_closeDetail_clearsSummaryState() async {
        let c = makeController(deviceId: "DEV-ME")
        let r = ride(status: .departed, leader: "DEV-L")
        await openWithSummary(c, ride: r, rows: [Self.signupJSON("DEV-ME")])
        let gen = c.summaryGeneration
        c.closeDetail(r.id)
        XCTAssertFalse(c.hasLoadedSummary)
        XCTAssertTrue(c.summarySignups.isEmpty)
        XCTAssertGreaterThan(c.summaryGeneration, gen, "離開後晚到的摘要回應作廢")
    }
}
