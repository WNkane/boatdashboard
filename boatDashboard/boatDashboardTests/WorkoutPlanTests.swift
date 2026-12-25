import XCTest
@testable import boatDashboard

// MARK: - Helpers

private func makeDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "WorkoutPlanTests.\(name)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 升級前（無 sportMode 欄位）的 `savedWorkouts_v3` JSON
private let legacyJSON = """
[
  {"id":"11111111-1111-1111-1111-111111111111","name":"200m 衝刺 (3組)",
   "intervals":[{"id":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","durationSeconds":300,"targetHeartRate":110}]},
  {"id":"22222222-2222-2222-2222-222222222222","name":"自訂龍舟課",
   "intervals":[{"id":"BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB","durationSeconds":60,"targetHeartRate":160}]}
]
"""

private func plan(_ name: String, _ mode: SportMode?) -> WorkoutPlan {
    WorkoutPlan(name: name,
                intervals: [WorkoutInterval(durationSeconds: 60, targetHeartRate: 140)],
                sportMode: mode)
}

// MARK: - Codable

final class WorkoutPlanCodableTests: XCTestCase {

    func test_legacyJSON_withoutSportMode_decodesAsDragonBoat() throws {
        let plans = try JSONDecoder().decode([WorkoutPlan].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(plans.count, 2)
        XCTAssertTrue(plans.allSatisfy { $0.sportModeRaw == nil })
        XCTAssertTrue(plans.allSatisfy { $0.sportMode == .dragonBoat })
        XCTAssertTrue(plans.allSatisfy { $0.note == nil })
        XCTAssertEqual(plans[0].id, UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        XCTAssertEqual(plans[0].intervals.first?.durationSeconds, 300)
    }

    func test_unknownSportModeValue_doesNotFailWholeList_andFallsBackToDragonBoat() throws {
        let json = """
        [{"id":"33333333-3333-3333-3333-333333333333","name":"未來模式","sportMode":"kayak","intervals":[]},
         {"id":"44444444-4444-4444-4444-444444444444","name":"跑","sportMode":"running","intervals":[]}]
        """
        let plans = try JSONDecoder().decode([WorkoutPlan].self, from: Data(json.utf8))
        XCTAssertEqual(plans.count, 2)
        XCTAssertEqual(plans[0].sportMode, .dragonBoat)
        XCTAssertEqual(plans[1].sportMode, .running)
    }

    func test_roundTrip_preservesSportModeAndNote() throws {
        let original = WorkoutPlan(name: "節奏跑",
                                   intervals: [WorkoutInterval(durationSeconds: 1200, targetHeartRate: 160)],
                                   sportMode: .running,
                                   note: "4:48/km")
        let data = try JSONEncoder().encode([original])
        let decoded = try JSONDecoder().decode([WorkoutPlan].self, from: data)
        XCTAssertEqual(decoded.first?.id, original.id)
        XCTAssertEqual(decoded.first?.sportMode, .running)
        XCTAssertEqual(decoded.first?.sportModeRaw, "running")
        XCTAssertEqual(decoded.first?.note, "4:48/km")
        // JSON key 為 sportMode（非屬性名 sportModeRaw）
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"sportMode\":\"running\""))
    }

    func test_legacyPlan_encodesWithoutSportModeKey() throws {
        let data = try JSONEncoder().encode([plan("舊", nil)])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sportMode"))
    }

    /// Equatable 仍只比 id（既有行為）：同 id 視為同一課表
    func test_equality_isIdentityBased() {
        var a = plan("A", .running)
        var b = a
        b.name = "B"
        XCTAssertEqual(a, b)
        a = plan("A", .running)
        XCTAssertNotEqual(a, b)
    }
}

// MARK: - Filtering / Mutation

final class WorkoutCatalogFilterTests: XCTestCase {

    func test_plansForMode_filtersAndTreatsLegacyAsDragonBoat() {
        let catalog = WorkoutCatalog(plans: [
            plan("舊龍舟", nil), plan("龍舟", .dragonBoat), plan("跑", .running), plan("騎", .roadCycling),
        ])
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).map(\.name), ["舊龍舟", "龍舟"])
        XCTAssertEqual(catalog.filteredPlans(for: .running).map(\.name), ["跑"])
        XCTAssertEqual(catalog.filteredPlans(for: .roadCycling).map(\.name), ["騎"])
    }

    func test_upsertAndDelete_onlyAffectTargetPlan() {
        let dragon = plan("龍舟", .dragonBoat)
        var run = plan("跑", .running)
        var catalog = WorkoutCatalog(plans: [dragon, run])

        run.name = "跑（改）"
        catalog.upsert(run)
        XCTAssertEqual(catalog.filteredPlans(for: .running).map(\.name), ["跑（改）"])
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).map(\.name), ["龍舟"])

        catalog.delete(id: run.id)
        XCTAssertTrue(catalog.filteredPlans(for: .running).isEmpty)
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).count, 1)
    }
}

// MARK: - Editor plan building

final class WorkoutEditorBuildPlanTests: XCTestCase {

    private let ivs = [WorkoutInterval(durationSeconds: 90, targetHeartRate: 170)]

    func test_newPlan_belongsToCurrentMode() {
        for mode in SportMode.allCases {
            let p = WorkoutEditorView.buildPlan(existing: nil, currentMode: mode,
                                                name: "新", intervals: ivs, note: "  ")
            XCTAssertEqual(p.sportMode, mode)
            XCTAssertEqual(p.sportModeRaw, mode.rawValue)
            XCTAssertNil(p.note, "空白備註應存為 nil")
        }
    }

    func test_editingExistingPlan_keepsIdAndOriginalMode() {
        let run = plan("跑", .running)
        let edited = WorkoutEditorView.buildPlan(existing: run, currentMode: .roadCycling,
                                                 name: "跑（改）", intervals: ivs, note: "配速 4:00")
        XCTAssertEqual(edited.id, run.id)
        XCTAssertEqual(edited.sportMode, .running)
        XCTAssertEqual(edited.name, "跑（改）")
        XCTAssertEqual(edited.note, "配速 4:00")
    }

    func test_editingLegacyPlan_staysDragonBoat() {
        let legacy = plan("舊", nil)
        let edited = WorkoutEditorView.buildPlan(existing: legacy, currentMode: .running,
                                                 name: "舊（改）", intervals: ivs, note: "")
        XCTAssertEqual(edited.sportMode, .dragonBoat)
        XCTAssertNil(edited.sportModeRaw, "舊資料模式標記維持 nil（仍視為龍舟）")
    }

    func test_editorCopy_perMode() {
        XCTAssertEqual(WorkoutEditorCopy(mode: .dragonBoat).defaultName, "新課表")
        XCTAssertEqual(WorkoutEditorCopy(mode: .dragonBoat).newTitle, "新增課表")
        XCTAssertNil(WorkoutEditorCopy(mode: .dragonBoat).intervalsFooter)
        XCTAssertTrue(WorkoutEditorCopy(mode: .running).intervalsFooter?.contains("配速") ?? false)
        XCTAssertTrue(WorkoutEditorCopy(mode: .roadCycling, ftpWatts: 250).targetHint?.contains("250 W") ?? false)
    }
}

// MARK: - Seeding

final class WorkoutCatalogSeedingTests: XCTestCase {

    func test_defaultPlans_existForEveryMode_andCarryThatMode() {
        for mode in SportMode.allCases {
            let defaults = WorkoutCatalog.defaultPlans(for: mode)
            XCTAssertTrue((2...3).contains(defaults.count), "\(mode) 預設課表應為 2–3 份")
            XCTAssertTrue(defaults.allSatisfy { $0.sportMode == mode && $0.sportModeRaw == mode.rawValue })
            XCTAssertTrue(defaults.allSatisfy { !$0.intervals.isEmpty })
            XCTAssertTrue(defaults.allSatisfy { $0.intervals.allSatisfy { $0.durationSeconds > 0 } })
            XCTAssertEqual(Set(defaults.map(\.name)).count, defaults.count, "名稱不重複")
        }
        XCTAssertEqual(WorkoutCatalog.defaultPlans(for: .dragonBoat).map(\.name),
                       ["200m 衝刺 (3組)", "1000m 耐力划", "3-2-1 金字塔訓練"], "龍舟沿用既有三份")
        // 400m×8：暖身 + 8 趟 + 7 次組間 + 緩和
        let run400 = WorkoutCatalog.defaultPlans(for: .running).first
        XCTAssertEqual(run400?.intervals.count, 17)
        XCTAssertTrue(WorkoutCatalog.defaultPlans(for: .roadCycling).allSatisfy { ($0.note ?? "").contains("FTP") })
    }

    func test_freshInstall_seedsEachModeOnce() {
        let d = makeDefaults()
        var catalog = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertTrue(catalog.plans.isEmpty)
        XCTAssertTrue(catalog.seededModes.isEmpty)

        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .dragonBoat))
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).count, 3)
        XCTAssertFalse(catalog.seedDefaultsIfNeeded(for: .dragonBoat), "不得重複種子")
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).count, 3)

        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .running))
        XCTAssertFalse(catalog.seedDefaultsIfNeeded(for: .running))
        XCTAssertEqual(catalog.filteredPlans(for: .running).count, WorkoutCatalog.defaultPlans(for: .running).count)
        XCTAssertTrue(catalog.filteredPlans(for: .roadCycling).isEmpty, "未進入的模式不種子")
    }

    func test_seededFlag_persistsAcrossReload_noDuplicate() {
        let d = makeDefaults()
        var catalog = WorkoutCatalog.loadMigrating(from: d)
        catalog.seedDefaultsIfNeeded(for: .roadCycling)
        catalog.save(to: d)

        var reloaded = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertEqual(reloaded.seededModes, [.roadCycling])
        XCTAssertFalse(reloaded.seedDefaultsIfNeeded(for: .roadCycling))
        XCTAssertEqual(reloaded.filteredPlans(for: .roadCycling).map(\.id), catalog.filteredPlans(for: .roadCycling).map(\.id))
    }

    func test_deletedDefaults_areNotRevived() {
        let d = makeDefaults()
        var catalog = WorkoutCatalog.loadMigrating(from: d)
        catalog.seedDefaultsIfNeeded(for: .running)
        for p in catalog.filteredPlans(for: .running) { catalog.delete(id: p.id) }
        catalog.save(to: d)

        var reloaded = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertFalse(reloaded.seedDefaultsIfNeeded(for: .running))
        XCTAssertTrue(reloaded.filteredPlans(for: .running).isEmpty, "使用者刪除的預設課表不得復活")
    }

    func test_upgrade_existingDragonUser_keepsPlans_andSeedsOtherModesOnFirstVisit() {
        let d = makeDefaults()
        d.set(Data(legacyJSON.utf8), forKey: WorkoutCatalog.storageKey)

        var catalog = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertEqual(catalog.seededModes, [.dragonBoat], "既有龍舟課表 → 龍舟視為已種子")
        XCTAssertEqual(d.stringArray(forKey: WorkoutCatalog.seededModesKey), ["dragonBoat"], "遷移後寫回旗標")

        XCTAssertFalse(catalog.seedDefaultsIfNeeded(for: .dragonBoat))
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).map(\.name), ["200m 衝刺 (3組)", "自訂龍舟課"])

        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .running))
        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .roadCycling))
        XCTAssertEqual(catalog.filteredPlans(for: .running).count, WorkoutCatalog.defaultPlans(for: .running).count)
        XCTAssertEqual(catalog.filteredPlans(for: .roadCycling).count, WorkoutCatalog.defaultPlans(for: .roadCycling).count)
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).count, 2, "龍舟清單不受影響")

        // 存檔後舊課表仍可讀，且依然歸龍舟
        catalog.save(to: d)
        let reloaded = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertEqual(reloaded.filteredPlans(for: .dragonBoat).map(\.name), ["200m 衝刺 (3組)", "自訂龍舟課"])
        XCTAssertEqual(reloaded.seededModes, [.dragonBoat, .running, .roadCycling])
    }

    func test_upgrade_userWhoDeletedAllDragonPlans_isNotReseeded() {
        let d = makeDefaults()
        d.set(Data("[]".utf8), forKey: WorkoutCatalog.storageKey)
        var catalog = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertFalse(catalog.seedDefaultsIfNeeded(for: .dragonBoat))
        XCTAssertTrue(catalog.filteredPlans(for: .dragonBoat).isEmpty)
    }

    func test_upgrade_corruptLegacyData_fallsBackToFreshSeed() {
        let d = makeDefaults()
        d.set(Data("not json".utf8), forKey: WorkoutCatalog.storageKey)
        var catalog = WorkoutCatalog.loadMigrating(from: d)
        XCTAssertTrue(catalog.seededModes.isEmpty)
        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .dragonBoat))
        XCTAssertEqual(catalog.filteredPlans(for: .dragonBoat).count, 3)
    }

    func test_modeWithExistingPlans_isMarkedSeededWithoutAddingDefaults() {
        var catalog = WorkoutCatalog(plans: [plan("我的跑課", .running)])
        XCTAssertTrue(catalog.seedDefaultsIfNeeded(for: .running), "旗標變更需持久化")
        XCTAssertEqual(catalog.filteredPlans(for: .running).map(\.name), ["我的跑課"])
        XCTAssertTrue(catalog.seededModes.contains(.running))
    }

    func test_newPlanInCurrentMode_isIsolatedFromOtherModes() {
        var catalog = WorkoutCatalog()
        let newRun = WorkoutEditorView.buildPlan(existing: nil, currentMode: .running,
                                                 name: "新跑步課表",
                                                 intervals: [WorkoutInterval(durationSeconds: 60, targetHeartRate: 150)],
                                                 note: "")
        catalog.upsert(newRun)
        XCTAssertEqual(catalog.filteredPlans(for: .running).map(\.id), [newRun.id])
        XCTAssertTrue(catalog.filteredPlans(for: .dragonBoat).isEmpty)
        XCTAssertTrue(catalog.filteredPlans(for: .roadCycling).isEmpty)
    }
}

// MARK: - SportMode 能力旗標（龍舟無隊友追蹤 / 補水）

final class SportModeCapabilityTests: XCTestCase {

    func test_dragonBoat_hidesTeamTrackingAndFueling() {
        XCTAssertFalse(SportMode.dragonBoat.supportsTeamTracking)
        XCTAssertFalse(SportMode.dragonBoat.supportsFuelingReminders)
    }

    func test_running_supportsTeamTrackingAndFueling() {
        XCTAssertTrue(SportMode.running.supportsTeamTracking)
        XCTAssertTrue(SportMode.running.supportsFuelingReminders)
    }

    func test_roadCycling_supportsTeamTrackingAndFueling() {
        XCTAssertTrue(SportMode.roadCycling.supportsTeamTracking)
        XCTAssertTrue(SportMode.roadCycling.supportsFuelingReminders)
    }
}

// MARK: - 側選單組裝（依運動模式）

final class SideMenuItemsTests: XCTestCase {

    /// 跑步 / 公路車的完整 9 項原順序
    private let fullOrder = ["dashboard", "workout", "fuelingPlans", "records", "teamTracking",
                             "coachMode", "settings", "start", "ergLive"]

    func test_dragonBoat_hidesFuelingAndTeamTracking_keepsCoachAndErg() {
        let ids = SideMenuView.menuItems(for: .dragonBoat).map(\.id)
        XCTAssertEqual(ids, ["dashboard", "workout", "records", "coachMode", "settings", "start", "ergLive"])
        XCTAssertFalse(ids.contains("fuelingPlans"))
        XCTAssertFalse(ids.contains("teamTracking"))
        XCTAssertTrue(ids.contains("coachMode"))
        XCTAssertTrue(ids.contains("ergLive"))
    }

    func test_running_hasFullNineItemsInOrder() {
        XCTAssertEqual(SideMenuView.menuItems(for: .running).map(\.id), fullOrder)
    }

    func test_roadCycling_hasFullOrderPlusGroupRideAfterTeamTracking() {
        // 公路車多一項「約騎」，接在隊友追蹤之後；其餘順序不變
        XCTAssertEqual(SideMenuView.menuItems(for: .roadCycling).map(\.id),
                       ["dashboard", "workout", "fuelingPlans", "records", "teamTracking", "groupRide",
                        "coachMode", "settings", "start", "ergLive"])
    }
}

// MARK: - 切換運動模式後的導頁

final class AppRouteModeChangeTests: XCTestCase {

    private func resolve(_ route: AppRoute, _ mode: SportMode) -> AppRoute {
        AppRoute.resolvedAfterModeChange(current: route, newMode: mode)
    }

    func test_teamTrackingAndFueling_switchToDragonBoat_goesToDashboard() {
        XCTAssertEqual(resolve(.teamTracking, .dragonBoat), .dashboard)
        XCTAssertEqual(resolve(.fuelingPlans, .dragonBoat), .dashboard)
    }

    func test_teamTrackingAndFueling_betweenRunningAndRoadCycling_stays() {
        for mode in [SportMode.running, .roadCycling] {
            XCTAssertEqual(resolve(.teamTracking, mode), .teamTracking, "\(mode)")
            XCTAssertEqual(resolve(.fuelingPlans, mode), .fuelingPlans, "\(mode)")
        }
    }

    func test_otherRoutes_switchToDragonBoat_stay() {
        for route in [AppRoute.coachMode, .records, .workout, .dashboard] {
            XCTAssertEqual(resolve(route, .dragonBoat), route, "\(route)")
        }
    }

    func test_cyclingSettings_switchToDragonBoat_goesToDashboard() {
        // 公路車設定含定時補給（補水 / 能量膠）開關，龍舟不得露出
        XCTAssertEqual(resolve(.cyclingSettings, .dragonBoat), .dashboard)
    }

    func test_cyclingSettings_switchToRoadCycling_stays() {
        XCTAssertEqual(resolve(.cyclingSettings, .roadCycling), .cyclingSettings)
    }

    func test_cyclingSettings_switchToRunning_goesToDashboard() {
        // 公路車設定含 FTP / 超功率等功率項目，跑步模式不得停留
        XCTAssertEqual(resolve(.cyclingSettings, .running), .dashboard)
    }
}

// MARK: - 功率僅公路車模式

final class PowerModeGateTests: XCTestCase {

    func test_supportsPower_onlyRoadCycling() {
        XCTAssertTrue(SportMode.roadCycling.supportsPower)
        XCTAssertFalse(SportMode.running.supportsPower)
        XCTAssertFalse(SportMode.dragonBoat.supportsPower)
    }

    func test_sideMenu_powerSettingsOnlyInCycling() {
        for mode in [SportMode.running, .dragonBoat] {
            let items = SideMenuView.menuItems(for: mode)
            XCTAssertFalse(items.contains { $0.route == .cyclingSettings }, "\(mode) 不應有公路車設定入口")
            XCTAssertFalse(items.contains { $0.title.contains("功率") || $0.title.contains("FTP") },
                           "\(mode) 選單不應出現功率項目")
        }
        let cycling = SideMenuView.menuItems(for: .roadCycling)
        XCTAssertTrue(cycling.contains { $0.route == .cyclingSettings })
    }
}
