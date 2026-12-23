import XCTest
@testable import boatDashboard

final class CoachModeTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let planId = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!

    // MARK: - Helpers

    private func seg(_ index: Int, _ result: WorkoutSegmentResult,
                     targetSec: Int? = 300, targetM: Double? = nil,
                     actualSec: Double = 300, actualM: Double = 0) -> WorkoutSegmentRecord {
        WorkoutSegmentRecord(index: index, trigger: targetM == nil ? .time : .distance,
                             targetSeconds: targetSec, targetMeters: targetM, targetHeartRate: 150,
                             actualSeconds: actualSec, actualMeters: actualM, result: result)
    }

    private func summary(total: Int, _ segments: [WorkoutSegmentRecord]) -> WorkoutExecutionSummary {
        WorkoutExecutionSummary(planId: planId, planName: "間歇", totalSegments: total,
                                completedSegments: segments.filter { $0.result == .completed }.count,
                                isCompleted: segments.count == total && segments.allSatisfy { $0.result == .completed },
                                isEndedEarly: segments.contains { $0.result == .endedEarly },
                                segments: segments)
    }

    private func assignment(id: String = "A1", target: String? = nil, due: Date? = nil,
                            green: Double = 0.9, yellow: Double = 0.6) -> CoachAssignment {
        CoachAssignment(id: id, teamId: "T1", coachDeviceId: "COACH", targetDeviceId: target,
                        title: "週二間歇", plan: nil, sportMode: "running", dueAt: due ?? t0,
                        greenThreshold: green, yellowThreshold: yellow)
    }

    private func member(_ id: String, _ name: String) -> TeamMember {
        TeamMember(teamId: "T1", deviceId: id, nickname: name)
    }

    private func samplePlan() -> WorkoutPlan {
        WorkoutPlan(name: "5x1000", intervals: [
            WorkoutInterval(durationSeconds: 300, targetHeartRate: 165, targetDistanceMeters: 1000),
            WorkoutInterval(durationSeconds: 120, targetHeartRate: 130),
        ], sportMode: .running, note: "配速 4:00")
    }

    // MARK: - CompletionRate

    func test_rate_allCompletedIsOne() {
        let s = summary(total: 3, [seg(0, .completed), seg(1, .completed), seg(2, .completed)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 1, accuracy: 1e-9)
    }

    func test_rate_skippedCountsZero() {
        let s = summary(total: 4, [seg(0, .completed), seg(1, .skipped), seg(2, .completed), seg(3, .skipped)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.5, accuracy: 1e-9)
    }

    func test_rate_endedEarlyUsesTimeRatio() {
        // 300 秒目標只跑 150 秒 → 0.5；另一段完成 → (1 + 0.5) / 2
        let s = summary(total: 2, [seg(0, .completed), seg(1, .endedEarly, targetSec: 300, actualSec: 150)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.75, accuracy: 1e-9)
    }

    func test_rate_endedEarlyUsesDistanceRatio() {
        let s = summary(total: 1, [seg(0, .endedEarly, targetSec: nil, targetM: 1000, actualSec: 100, actualM: 400)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.4, accuracy: 1e-9)
    }

    func test_rate_endedEarlyCappedAtNinetyPercent() {
        let s = summary(total: 1, [seg(0, .endedEarly, targetSec: 300, actualSec: 299)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.9, accuracy: 1e-9)
        let over = summary(total: 1, [seg(0, .endedEarly, targetSec: 300, actualSec: 900)])
        XCTAssertEqual(CompletionRate.calculate(summary: over), 0.9, accuracy: 1e-9)
    }

    func test_rate_endedEarlyWithoutTargetIsZero() {
        let s = summary(total: 1, [seg(0, .endedEarly, targetSec: nil, targetM: nil, actualSec: 100)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0, accuracy: 1e-9)
    }

    func test_rate_unexecutedSegmentsCountZero() {
        // 共 4 段只做了第 1 段
        let s = summary(total: 4, [seg(0, .completed)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.25, accuracy: 1e-9)
        XCTAssertEqual(CompletionRate.calculate(summary: summary(total: 3, [])), 0)
    }

    func test_rate_zeroTotalReturnsZero() {
        XCTAssertEqual(CompletionRate.calculate(summary: summary(total: 0, [seg(0, .completed)])), 0)
        XCTAssertEqual(CompletionRate.calculate(summary: summary(total: -1, [])), 0)
    }

    func test_rate_duplicateAndOutOfRangeIndexesIgnored() {
        // index 0 重複（以最後一筆為準 → skipped）、index 5 超出範圍 → 只有 index 1 完成
        let s = summary(total: 2, [seg(0, .completed), seg(0, .skipped), seg(1, .completed), seg(5, .completed)])
        XCTAssertEqual(CompletionRate.calculate(summary: s), 0.5, accuracy: 1e-9)
    }

    // MARK: - CoachLight

    func test_light_thresholdBoundaries() {
        let due = t0.addingTimeInterval(3600)
        XCTAssertEqual(CoachLight.judge(rate: 0.9, green: 0.9, yellow: 0.6, dueAt: due, now: t0, override: nil), .green)
        XCTAssertEqual(CoachLight.judge(rate: 0.8999, green: 0.9, yellow: 0.6, dueAt: due, now: t0, override: nil), .yellow)
        XCTAssertEqual(CoachLight.judge(rate: 0.6, green: 0.9, yellow: 0.6, dueAt: due, now: t0, override: nil), .yellow)
        XCTAssertEqual(CoachLight.judge(rate: 0.5999, green: 0.9, yellow: 0.6, dueAt: due, now: t0, override: nil), .red)
        XCTAssertEqual(CoachLight.judge(rate: 0, green: 0.9, yellow: 0.6, dueAt: due, now: t0, override: nil), .red)
    }

    func test_light_noCompletionPendingBeforeDue() {
        XCTAssertEqual(CoachLight.judge(rate: nil, green: 0.9, yellow: 0.6,
                                        dueAt: t0.addingTimeInterval(1), now: t0, override: nil), .pending)
    }

    func test_light_noCompletionOverdueIsRed() {
        XCTAssertEqual(CoachLight.judge(rate: nil, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: nil), .red,
                       "恰到期即逾期")
        XCTAssertEqual(CoachLight.judge(rate: nil, green: 0.9, yellow: 0.6,
                                        dueAt: t0, now: t0.addingTimeInterval(60), override: nil), .red)
        XCTAssertTrue(CoachLight.isOverdue(dueAt: t0, now: t0))
        XCTAssertFalse(CoachLight.isOverdue(dueAt: t0, now: t0.addingTimeInterval(-1)))
    }

    func test_light_overrideTakesPrecedence() {
        XCTAssertEqual(CoachLight.judge(rate: 0.1, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: .green), .green)
        XCTAssertEqual(CoachLight.judge(rate: 1.0, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: .red), .red)
        XCTAssertEqual(CoachLight.judge(rate: nil, green: 0.9, yellow: 0.6,
                                        dueAt: t0.addingTimeInterval(10), now: t0, override: .yellow), .yellow)
        XCTAssertEqual(CoachLight.judge(rate: 1.0, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: .pending), .green,
                       "pending 不是有效覆寫，忽略")
    }

    func test_light_thresholdNormalization() {
        let swapped = CoachLight.normalizedThresholds(green: 0.5, yellow: 0.8)
        XCTAssertEqual(swapped.green, 0.5)
        XCTAssertEqual(swapped.yellow, 0.5, "黃燈門檻不得高於綠燈")
        let clamped = CoachLight.normalizedThresholds(green: 1.5, yellow: -0.2)
        XCTAssertEqual(clamped.green, 1)
        XCTAssertEqual(clamped.yellow, 0)
        let nan = CoachLight.normalizedThresholds(green: .nan, yellow: .infinity)
        XCTAssertEqual(nan.green, CoachLight.defaultGreen)
        XCTAssertEqual(nan.yellow, CoachLight.defaultYellow)
        // 校正後判定：green 0.5 / yellow 0.8 → 0.6 屬綠
        XCTAssertEqual(CoachLight.judge(rate: 0.6, green: 0.5, yellow: 0.8, dueAt: t0, now: t0, override: nil), .green)
    }

    func test_light_rateClampedAndNonFinite() {
        XCTAssertEqual(CoachLight.judge(rate: 1.7, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: nil), .green)
        XCTAssertEqual(CoachLight.judge(rate: .nan, green: 0.9, yellow: 0.6, dueAt: t0, now: t0, override: nil), .red)
    }

    func test_light_overrideValueParsing() {
        XCTAssertEqual(CoachLight.overrideValue("green"), .green)
        XCTAssertEqual(CoachLight.overrideValue("RED"), .red)
        XCTAssertNil(CoachLight.overrideValue("pending"))
        XCTAssertNil(CoachLight.overrideValue("blue"))
        XCTAssertNil(CoachLight.overrideValue(nil))
    }

    // MARK: - Roster

    func test_roster_incompleteMembers_wholeTeam() {
        let a = assignment()
        let members = [member("COACH", "教練"), member("S1", "阿明"), member("S2", "小華"), member("S3", "大雄")]
        let completions = [
            AssignmentCompletion(assignmentId: "A1", teamId: "T1", deviceId: "S1", completionRate: 0.4),
            AssignmentCompletion(assignmentId: "A1", teamId: "T1", deviceId: "S3", statusOverride: .green),
            AssignmentCompletion(assignmentId: "OTHER", teamId: "T1", deviceId: "S2", completionRate: 1),
        ]
        let names = CoachRoster.incompleteMembers(assignment: a, members: members, completions: completions,
                                                  coachDeviceId: "COACH").map(\.nickname)
        // S1 有回報（低完成率屬紅燈，不算未完成）、S3 被覆寫綠燈、S2 只回報了別份 → 只剩 S2；教練不列入
        XCTAssertEqual(names, ["小華"])
    }

    func test_roster_targetedAssignmentOnlyTarget() {
        let a = assignment(target: "s2")   // 大小寫不同仍視為同一裝置
        let members = [member("S1", "阿明"), member("S2", "小華")]
        let targets = CoachRoster.targetMembers(assignment: a, members: members, completions: [], coachDeviceId: "COACH")
        XCTAssertEqual(targets.map(\.deviceId), ["S2"])
        XCTAssertTrue(a.isAssigned(to: "S2"))
        XCTAssertFalse(a.isAssigned(to: "S1"))
        XCTAssertTrue(assignment(target: nil).isAssigned(to: "ANY"))
    }

    func test_roster_missingTargetGetsPlaceholderRow() {
        let a = assignment(target: "ABCDEF12-0000")
        let rows = CoachRoster.targetMembers(assignment: a, members: [], completions: [], coachDeviceId: "COACH")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.nickname, "學員 ABCD")
    }

    func test_roster_boardRowsLightsAndOrder() {
        let a = assignment(due: t0.addingTimeInterval(3600))
        let members = [member("S1", "甲"), member("S2", "乙"), member("S3", "丙")]
        let completions = [
            AssignmentCompletion(assignmentId: "A1", teamId: "T1", deviceId: "S1", completionRate: 1),
            AssignmentCompletion(assignmentId: "A1", teamId: "T1", deviceId: "S2", completionRate: 0.3),
        ]
        let rows = CoachRoster.boardRows(assignment: a, members: members, completions: completions,
                                         coachDeviceId: "COACH", now: t0)
        XCTAssertEqual(rows.map(\.light), [.red, .pending, .green])
        XCTAssertEqual(rows.map(\.deviceId), ["S2", "S3", "S1"])
    }

    func test_roster_myAssignmentsSortedByDue() {
        let list = [assignment(id: "late", due: t0.addingTimeInterval(200)),
                    assignment(id: "other", target: "S9", due: t0),
                    assignment(id: "early", due: t0.addingTimeInterval(100))]
        XCTAssertEqual(CoachRoster.assignments(for: "S1", in: list).map(\.id), ["early", "late"])
    }

    func test_policy_isCoachAndExpiry() {
        let team = TeamRecord(id: "T", code: "0042", coachDeviceId: "abc-DEF", purpose: TeamPurpose.coach)
        XCTAssertTrue(CoachTeamPolicy.isCoach(team: team, deviceId: "ABC-def"))
        XCTAssertFalse(CoachTeamPolicy.isCoach(team: team, deviceId: "other"))
        XCTAssertFalse(CoachTeamPolicy.isCoach(team: TeamRecord(id: "T", code: "0042"), deviceId: "abc-DEF"))
        XCTAssertFalse(CoachTeamPolicy.isCoach(team: nil, deviceId: "x"))
        XCTAssertEqual(CoachTeamPolicy.expiresAt(from: t0).timeIntervalSince(t0), 90 * 24 * 3600)
    }

    // MARK: - Codable

    func test_assignment_decodesSupabaseRowWithPlanJSON() throws {
        let planData = try JSONEncoder().encode(samplePlan())
        let planObj = String(data: planData, encoding: .utf8)!
        let json = """
        [{"id":"A1","team_id":"T1","coach_device_id":"C1","target_device_id":null,"title":"週二",
          "plan_json":\(planObj),"sport_mode":"running","due_at":"2026-12-30T10:00:00+00:00",
          "green_threshold":0.85,"yellow_threshold":"0.5","created_at":"2026-12-23T10:00:00.123456+00:00"}]
        """
        let rows = try JSONDecoder().decode([CoachAssignment].self, from: Data(json.utf8))
        let a = try XCTUnwrap(rows.first)
        XCTAssertNil(a.targetDeviceId)
        XCTAssertEqual(a.plan?.name, "5x1000")
        XCTAssertEqual(a.plan?.intervals.count, 2)
        XCTAssertEqual(a.plan?.intervals.first?.targetDistanceMeters, 1000)
        XCTAssertEqual(a.plan?.sportMode, .running)
        XCTAssertEqual(a.greenThreshold, 0.85)
        XCTAssertEqual(a.yellowThreshold, 0.5, "字串數字寬鬆解析")
        XCTAssertEqual(a.dueAt, TeamDateCoding.parse("2026-12-30T10:00:00Z"))
        XCTAssertNotNil(a.createdAt)
    }

    func test_assignment_badPlanJSONDecodesAsNilAndDefaults() throws {
        let json = #"{"id":"A1","team_id":"T1","plan_json":{"oops":1}}"#
        let a = try JSONDecoder().decode(CoachAssignment.self, from: Data(json.utf8))
        XCTAssertNil(a.plan)
        XCTAssertEqual(a.greenThreshold, CoachLight.defaultGreen)
        XCTAssertEqual(a.yellowThreshold, CoachLight.defaultYellow)
        XCTAssertEqual(a.dueAt, .distantFuture)
    }

    func test_assignment_roundTripSnakeCase() throws {
        var a = assignment(target: "S1", due: t0)
        a.plan = samplePlan()
        let data = try JSONEncoder().encode(a)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertNotNil(obj["plan_json"] as? [String: Any], "plan_json 為巢狀物件（jsonb）")
        XCTAssertEqual(obj["target_device_id"] as? String, "S1")
        XCTAssertNotNil(obj["green_threshold"])
        XCTAssertNil(obj["teamId"])
        let back = try JSONDecoder().decode(CoachAssignment.self, from: data)
        XCTAssertEqual(back.plan?.id, a.plan?.id)
        XCTAssertEqual(back.plan?.note, "配速 4:00")
        XCTAssertEqual(back.dueAt, t0)
        XCTAssertEqual(back.targetDeviceId, "S1")
    }

    func test_completion_roundTripWithSummaryAndOverride() throws {
        let s = summary(total: 2, [seg(0, .completed), seg(1, .skipped)])
        let c = AssignmentCompletion(completionId: "X", assignmentId: "A1", teamId: "T1", deviceId: "S1",
                                     nickname: "阿明", completionRate: 0.5, completedSegments: 1, totalSegments: 2,
                                     summary: s, statusOverride: .yellow, overrideReason: "補課",
                                     overrideBy: "COACH", completedAt: t0, updatedAt: t0)
        let data = try JSONEncoder().encode(c)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(obj["status_override"] as? String, "yellow")
        XCTAssertEqual(obj["completion_rate"] as? Double, 0.5)
        XCTAssertNotNil(obj["summary_json"] as? [String: Any])
        XCTAssertEqual(try JSONDecoder().decode(AssignmentCompletion.self, from: data), c)
    }

    func test_completion_decodesOverrideOnlyRow() throws {
        let json = #"{"assignment_id":"A1","team_id":"T1","device_id":"S1","completion_rate":null,"status_override":"red","summary_json":null}"#
        let c = try JSONDecoder().decode(AssignmentCompletion.self, from: Data(json.utf8))
        XCTAssertNil(c.completionRate)
        XCTAssertEqual(c.statusOverride, .red)
        XCTAssertEqual(c.id, "A1|S1")
        XCTAssertEqual(c.light(for: assignment(due: t0.addingTimeInterval(100)), now: t0), .red)
    }

    // MARK: - Payloads

    func test_payload_makeAssignment() throws {
        let plan = samplePlan()
        let p = CoachPayloads.makeAssignment(teamId: "T1", coachDeviceId: "C1", plan: plan, title: "  ",
                                             dueAt: t0, targetDeviceId: "", green: 0.5, yellow: 0.7)
        XCTAssertEqual(p.title, "5x1000", "空白標題用課表名稱")
        XCTAssertNil(p.targetDeviceId, "空字串視為全隊")
        XCTAssertEqual(p.yellowThreshold, 0.5, "門檻校正")
        XCTAssertEqual(p.sportMode, "running")
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        XCTAssertTrue(obj["target_device_id"] is NSNull, "全隊送 null")
        XCTAssertEqual(obj["coach_device_id"] as? String, "C1")
        XCTAssertNil(obj["id"], "id 由資料庫產生")
        let planBack = try JSONDecoder().decode(WorkoutPlan.self,
                                                from: JSONSerialization.data(withJSONObject: obj["plan_json"]!))
        XCTAssertEqual(planBack.id, plan.id)
        XCTAssertEqual(planBack.intervals.count, 2)
        XCTAssertEqual(TeamDateCoding.parse(obj["due_at"] as! String), t0)

        let long = CoachPayloads.makeAssignment(teamId: "T", coachDeviceId: "C", plan: plan,
                                                title: String(repeating: "龍", count: 60), dueAt: t0,
                                                targetDeviceId: "S1", green: 0.9, yellow: 0.6)
        XCTAssertEqual(long.title.count, CoachPayloads.maxTitleLength)
        XCTAssertEqual(long.targetDeviceId, "S1")
    }

    func test_payload_completionExcludesOverrideFields() throws {
        let s = summary(total: 2, [seg(0, .completed), seg(1, .endedEarly, targetSec: 300, actualSec: 150)])
        let p = CoachPayloads.makeCompletion(assignment: assignment(), deviceId: "S1", nickname: "阿明",
                                             summary: s, now: t0)
        XCTAssertEqual(p.completionRate, 0.75, accuracy: 1e-9)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        XCTAssertNil(obj["status_override"], "學員回報不可帶覆寫欄位（避免抹掉教練覆寫）")
        XCTAssertNil(obj["override_reason"])
        XCTAssertEqual(obj["assignment_id"] as? String, "A1")
        XCTAssertEqual(obj["total_segments"] as? Int, 2)
        XCTAssertNotNil(obj["summary_json"] as? [String: Any])
    }

    func test_payload_overrideOnlyOverrideFieldsAndClear() throws {
        let p = CoachPayloads.makeOverride(assignment: assignment(), deviceId: "S1", nickname: nil, light: .red,
                                           reason: "  未交心率  ", coachDeviceId: "COACH", now: t0)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        XCTAssertEqual(obj["status_override"] as? String, "red")
        XCTAssertEqual(obj["override_reason"] as? String, "未交心率")
        XCTAssertEqual(obj["override_by"] as? String, "COACH")
        XCTAssertNil(obj["completion_rate"], "不送完成率：保留學員既有值")
        XCTAssertNil(obj["nickname"], "nil 暱稱不送")

        let clear = CoachPayloads.makeOverride(assignment: assignment(), deviceId: "S1", nickname: "阿明", light: nil,
                                               reason: "x", coachDeviceId: "COACH", now: t0)
        let clearObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clear)) as! [String: Any]
        XCTAssertTrue(clearObj["status_override"] is NSNull, "清除覆寫送 null")
        XCTAssertTrue(clearObj["override_reason"] is NSNull)
    }

    func test_client_inFilter() {
        XCTAssertEqual(CoachSupabaseClient.inFilter(["a", "b"]), "in.(a,b)")
    }

    // MARK: - Pending matcher

    func test_pending_matchByPlanIdAndTime() {
        let other = UUID()
        let list = [
            CoachPendingAssignment(assignmentId: "A1", teamId: "T1", planId: planId, startedAt: t0),
            CoachPendingAssignment(assignmentId: "A2", teamId: "T1", planId: planId, startedAt: t0.addingTimeInterval(3600)),
            CoachPendingAssignment(assignmentId: "A3", teamId: "T1", planId: other, startedAt: t0),
        ]
        XCTAssertEqual(CoachPendingMatcher.match(list, planId: planId, activityStart: t0.addingTimeInterval(4000))?.assignmentId,
                       "A2", "多筆符合取最晚開始者")
        XCTAssertEqual(CoachPendingMatcher.match(list, planId: planId, activityStart: t0.addingTimeInterval(60))?.assignmentId,
                       "A1")
        XCTAssertEqual(CoachPendingMatcher.match(list, planId: planId, activityStart: t0.addingTimeInterval(-120))?.assignmentId,
                       "A1", "5 分鐘內的提前開始仍可對應")
        XCTAssertNil(CoachPendingMatcher.match(list, planId: planId, activityStart: t0.addingTimeInterval(-600)))
        XCTAssertNil(CoachPendingMatcher.match(list, planId: UUID(), activityStart: t0))
        XCTAssertNil(CoachPendingMatcher.match(list, planId: other,
                                               activityStart: t0.addingTimeInterval(CoachPendingMatcher.maxAge + 1)),
                     "過期 pending 不對應")
    }

    func test_pending_upsertReplacesSameAssignmentAndPrunes() {
        let old = CoachPendingAssignment(assignmentId: "OLD", teamId: "T1", planId: planId,
                                         startedAt: t0.addingTimeInterval(-CoachPendingMatcher.maxAge - 10))
        let a1 = CoachPendingAssignment(assignmentId: "A1", teamId: "T1", planId: planId, startedAt: t0)
        let a1b = CoachPendingAssignment(assignmentId: "A1", teamId: "T1", planId: planId, startedAt: t0.addingTimeInterval(10))
        var list = CoachPendingMatcher.upserting(a1, into: [old], now: t0)
        list = CoachPendingMatcher.upserting(a1b, into: list, now: t0.addingTimeInterval(10))
        XCTAssertEqual(list, [a1b])
        XCTAssertEqual(CoachPendingMatcher.removing(assignmentId: "A1", from: list), [])
    }

    // MARK: - Controller（不觸發網路）

    private func makeDefaults() -> UserDefaults {
        let name = "CoachModeTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @MainActor
    func test_controller_sharesIdentityWithTeamTracking() {
        let d = makeDefaults()
        let team = TeamTrackingController(defaults: d)
        let coach = CoachModeController(defaults: d)
        XCTAssertEqual(coach.deviceId, team.deviceId, "共用同一 device_id key，不另建身分")
        XCTAssertEqual(coach.nickname, team.nickname)
        XCTAssertTrue(coach.isConfigured, "內建預設存在視為已設定")
        XCTAssertFalse(coach.isInTeam)
        XCTAssertFalse(coach.isCoach)
    }

    @MainActor
    func test_controller_rejectsInvalidCodeAndPersistsPending() async {
        let d = makeDefaults()
        let c = CoachModeController(defaults: d)
        await c.joinTeam(code: "12a")
        XCTAssertEqual(c.statusMessage, "請輸入 4 位數字代碼")
        XCTAssertFalse(c.isInTeam)

        c.markStarted(assignment(), planId: planId, at: t0)
        XCTAssertTrue(c.isPending(assignment()))
        let reloaded = CoachModeController(defaults: d)
        XCTAssertEqual(reloaded.pending.map(\.assignmentId), ["A1"], "pending 存在 UserDefaults")
    }

    @MainActor
    func test_controller_assignRequiresCoachTeam() async {
        let c = CoachModeController(defaults: makeDefaults())
        let ok = await c.assign(plan: samplePlan(), dueAt: Date().addingTimeInterval(3600),
                                targetDeviceId: nil, green: 0.9, yellow: 0.6)
        XCTAssertFalse(ok)
        XCTAssertEqual(c.statusMessage, "請先建立或加入教練隊")
    }
}
