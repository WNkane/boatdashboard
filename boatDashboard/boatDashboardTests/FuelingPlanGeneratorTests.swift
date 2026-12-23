import XCTest
@testable import boatDashboard

// MARK: - Helpers

private func makeGeneratorDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "FuelingPlanGeneratorTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

private let nationalHighwayKms: [Double] = [5, 10, 15, 17.5]

private func makeInput(kind: FuelingRaceKind = .half,
                       customKm: Double = 10,
                       minutes: Double = 105,
                       weight: Double = 77,
                       temp: Double? = nil,
                       stations: [Double] = [],
                       gel: Double = 25,
                       salt: Double = 200) -> FuelingGeneratorInput {
    var i = FuelingGeneratorInput()
    i.raceKind         = kind
    i.customDistanceKm = customKm
    i.targetSeconds    = minutes * 60
    i.bodyWeightKg     = weight
    i.temperatureC     = temp
    i.aidStationKms    = stations
    i.gelCarbGrams     = gel
    i.saltSodiumMg     = salt
    return i
}

private func generate(_ input: FuelingGeneratorInput) throws -> FuelingGeneratorResult {
    try FuelingPlanGenerator.generate(input).get()
}

private func station(_ result: FuelingGeneratorResult, atMeters m: Double) -> AidStation? {
    result.plan.stations.first { abs($0.distanceMeters - m) < 0.5 }
}

private func hasGutWarning(_ r: FuelingGeneratorResult) -> Bool {
    r.warnings.contains { if case .gutTrainingRequired = $0 { return true }; return false }
}

private func errors(_ input: FuelingGeneratorInput) -> [FuelingInputError] {
    FuelingPlanGenerator.validate(input)
}

final class FuelingPlanGeneratorTests: XCTestCase {

    // MARK: - Carb tiers

    func testCarbTier59MinutesIsZero() {
        let c = FuelingPlanGenerator.carbTarget(hours: 59.0 / 60)
        XCTAssertEqual(c.tier, .none)
        XCTAssertEqual(c.gramsPerHour, 0)
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: 59.0 / 60, gelCarbGrams: 25), 0)
    }

    func testCarbTier60MinutesIs30() {
        let c = FuelingPlanGenerator.carbTarget(hours: 1.0)
        XCTAssertEqual(c.tier, .moderate)
        XCTAssertEqual(c.gramsPerHour, 30, accuracy: 1e-9)
    }

    func testCarbTier105MinutesIs45() {
        XCTAssertEqual(FuelingPlanGenerator.carbTarget(hours: 1.75).gramsPerHour, 45, accuracy: 1e-9)
    }

    func testCarbTier150MinutesIs60WithoutGutWarning() throws {
        let c = FuelingPlanGenerator.carbTarget(hours: 2.5)
        XCTAssertEqual(c.tier, .moderate)
        XCTAssertEqual(c.gramsPerHour, 60, accuracy: 1e-9)
        let r = try generate(makeInput(kind: .full, minutes: 150))
        XCTAssertFalse(hasGutWarning(r))
    }

    func testCarbTier151MinutesAbove60WithGutWarning() throws {
        let c = FuelingPlanGenerator.carbTarget(hours: 151.0 / 60)
        XCTAssertEqual(c.tier, .high)
        XCTAssertGreaterThan(c.gramsPerHour, 60)
        let r = try generate(makeInput(kind: .full, minutes: 151))
        XCTAssertTrue(hasGutWarning(r))
    }

    func testCarbTier240MinutesIs90() {
        let c = FuelingPlanGenerator.carbTarget(hours: 4.0)
        XCTAssertEqual(c.tier, .capped)
        XCTAssertEqual(c.gramsPerHour, 90, accuracy: 1e-9)
    }

    func testCarbTier300MinutesCappedAt90() {
        XCTAssertEqual(FuelingPlanGenerator.carbTarget(hours: 5.0).gramsPerHour, 90, accuracy: 1e-9)
    }

    // MARK: - Half marathon example (105 min / 77 kg / temp unknown / 25 g gel)

    func testHalfMarathonExampleTotals() throws {
        let r = try generate(makeInput())
        XCTAssertEqual(r.gelCount, 3)
        XCTAssertEqual(r.saltCount, 2)
        XCTAssertEqual(r.targetCarbsPerHour, 45, accuracy: 1e-9)
        XCTAssertEqual(r.totalCarbsGrams, 75, accuracy: 1e-9)
        XCTAssertEqual(r.actualCarbsPerHour, 75 / 1.75, accuracy: 1e-9)
        XCTAssertEqual(r.targetSodiumPerHour, 300, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(r.totalWaterMl, 600)
        XCTAssertLessThanOrEqual(r.totalWaterMl, 680)
        XCTAssertEqual(r.sweatRateMlPerHour, 519.75, accuracy: 1e-6)
        XCTAssertEqual(r.drinkRateMlPerHour, 363.825, accuracy: 1e-6)
        XCTAssertTrue(r.assumedTemperature)
        XCTAssertTrue(r.warnings.contains(.temperatureAssumed))
        XCTAssertFalse(hasGutWarning(r))
    }

    func testHalfMarathonExampleGelMinutes() throws {
        let r = try generate(makeInput())
        let minutes = r.gels.map(\.idealMinute)
        XCTAssertEqual(minutes.count, 3)
        XCTAssertEqual(minutes[0], 26.25, accuracy: 0.01)
        XCTAssertEqual(minutes[1], 60.625, accuracy: 0.01)
        XCTAssertEqual(minutes[2], 95, accuracy: 0.01)
        // 等速：里程 = 距離 × 時間 / 目標時間
        XCTAssertEqual(r.gels[0].idealMeters, 21_097.5 * 26.25 / 105, accuracy: 0.01)
    }

    func testHalfMarathonSaltMinutes() throws {
        let r = try generate(makeInput())
        XCTAssertEqual(r.salts.map(\.idealMinute).count, 2)
        XCTAssertEqual(r.salts[0].idealMinute, 42, accuracy: 0.01)
        XCTAssertEqual(r.salts[1].idealMinute, 90, accuracy: 0.01)
    }

    // MARK: - Aid station alignment

    func testNationalHighwayStationsGelAlignment() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        // 理想 5.27 / 12.18 / 19.09 km → 5 / 10 / 17.5 km 水站
        XCTAssertEqual(r.gels.map(\.actualMeters), [5_000, 10_000, 17_500])
        XCTAssertTrue(r.gels.allSatisfy(\.isAlignedToWaterStation))
        // 鹽錠理想 8.44 / 18.08 km → 10 / 17.5 km
        XCTAssertEqual(r.salts.map(\.actualMeters), [10_000, 17_500])
    }

    func testNationalHighwayStationsActionsAndNotes() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        XCTAssertEqual(r.plan.stations.count, 4)
        XCTAssertEqual(station(r, atMeters: 5_000)?.actions, [.gel, .water])
        XCTAssertEqual(station(r, atMeters: 10_000)?.actions, [.gel, .water, .salt])
        XCTAssertEqual(station(r, atMeters: 15_000)?.actions, [.water])
        XCTAssertEqual(station(r, atMeters: 17_500)?.actions, [.gel, .water, .salt])
        XCTAssertEqual(station(r, atMeters: 15_000)?.note, "每站建議喝約160ml")
        let note10 = station(r, atMeters: 10_000)?.note ?? ""
        XCTAssertTrue(note10.contains("第2支膠"))
        XCTAssertTrue(note10.contains("第1顆鹽錠"))
        XCTAssertTrue(note10.contains("對齊水站"))
        XCTAssertEqual(try XCTUnwrap(r.waterPerStationMl), 636.69 / 4, accuracy: 0.1)
    }

    func testAllWaterStationsHaveWaterAction() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        XCTAssertTrue(r.plan.stations.allSatisfy { $0.actions.contains(.water) })
        XCTAssertTrue(r.plan.stations.allSatisfy { $0.name.contains("水站") })
    }

    func testSparseStationsKeepStandaloneReminderPoints() throws {
        // 只有 2 km 水站：理想 5.27 km 的第 1 支膠相距 3.27 km > 2.5 km，保留為補給點
        let r = try generate(makeInput(stations: [2]))
        XCTAssertTrue(r.gels.allSatisfy { !$0.isAlignedToWaterStation })
        XCTAssertEqual(r.gels[0].actualMeters, r.gels[0].idealMeters, accuracy: 1e-9)
        XCTAssertEqual(r.plan.stations.count, 1 + 3 + 2)
        XCTAssertEqual(station(r, atMeters: 2_000)?.actions, [.water])
        let points = r.plan.stations.filter { $0.name.contains("補給點") }
        XCTAssertEqual(points.count, 5)
        XCTAssertTrue(points.allSatisfy { $0.actions.contains(.water) && ($0.note ?? "").contains("自備水") })
        XCTAssertTrue(points.contains { $0.name == "5.3公里補給點" })
    }

    func testTimeToleranceBlocksAlignmentEvenWithinDistance() throws {
        // 10 km / 75 分（133.3 m/分）、60 g 膠 → 1 支膠，理想 5.75 km
        // 7.8 km 水站：距離差 2.05 km ≤ 2.5 km，但時間差 15.4 分 > 15 分 → 不對齊
        let far = try generate(makeInput(kind: .custom, customKm: 10, minutes: 75, stations: [7.8], gel: 60))
        XCTAssertEqual(far.gelCount, 1)
        XCTAssertEqual(far.gels[0].idealMeters, 5_750, accuracy: 0.01)
        XCTAssertFalse(far.gels[0].isAlignedToWaterStation)
        // 7.7 km：時間差 14.6 分 → 對齊
        let near = try generate(makeInput(kind: .custom, customKm: 10, minutes: 75, stations: [7.7], gel: 60))
        XCTAssertTrue(near.gels[0].isAlignedToWaterStation)
        XCTAssertEqual(near.gels[0].actualMeters, 7_700, accuracy: 1e-9)
    }

    func testSameStationAlignsAtMostOneGel() throws {
        // 全馬 4:00 → 14 支膠，第 6、7 支理想里程（18.8 / 21.5 km）都在 21 km 水站 2.5 km 內
        let r = try generate(makeInput(kind: .full, minutes: 240, stations: [21]))
        XCTAssertEqual(r.gelCount, 14)
        let candidates = r.gels.filter { abs($0.idealMeters - 21_000) <= 2_500 }
        XCTAssertGreaterThanOrEqual(candidates.count, 2)
        let aligned = r.gels.filter(\.isAlignedToWaterStation)
        XCTAssertEqual(aligned.count, 1)
        XCTAssertEqual(aligned.first?.actualMeters, 21_000)
        // 其餘膠保留理想里程
        for g in r.gels where !g.isAlignedToWaterStation {
            XCTAssertEqual(g.actualMeters, g.idealMeters, accuracy: 1e-9)
        }
        let gelsAt21 = r.plan.stations.filter { abs($0.distanceMeters - 21_000) < 0.5 }
        XCTAssertEqual(gelsAt21.count, 1)
    }

    func testAlignedDosesKeepOrderAndMinimumSpacing() throws {
        let r = try generate(makeInput(kind: .full, minutes: 240, stations: [5, 10, 15, 20, 21, 25, 30, 35, 40]))
        for doses in [r.gels, r.salts] where doses.count >= 2 {
            let spacing = doses[1].idealMeters - doses[0].idealMeters
            for i in 1..<doses.count {
                XCTAssertGreaterThanOrEqual(doses[i].actualMeters - doses[i - 1].actualMeters,
                                            spacing * FuelingPlanGenerator.minSpacingFraction - 1e-3)
            }
        }
        let alignedStations = r.gels.compactMap(\.alignedStationIndex)
        XCTAssertEqual(alignedStations.count, Set(alignedStations).count)
    }

    func testNoStationsUsesReminderPointsWithWater() throws {
        let r = try generate(makeInput())
        XCTAssertTrue(r.effectiveAidStationMeters.isEmpty)
        XCTAssertEqual(r.plan.stations.count, 5)
        XCTAssertTrue(r.plan.stations.allSatisfy { $0.actions.contains(.water) })
        XCTAssertTrue(r.plan.stations.allSatisfy { ($0.note ?? "").contains("自備水") })
        XCTAssertNil(r.waterPerStationMl)
        XCTAssertEqual(try XCTUnwrap(r.sipMlPer15Min), 363.825 / 4, accuracy: 1e-6)
        XCTAssertTrue(r.warnings.contains { if case .noAidStations = $0 { return true }; return false })
    }

    func testGelAndSaltShareStation() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        let s = try XCTUnwrap(station(r, atMeters: 17_500))
        XCTAssertTrue(s.actions.contains(.gel) && s.actions.contains(.salt) && s.actions.contains(.water))
    }

    func testStandaloneMergeWithin100Meters() {
        let items = [
            FuelingDoseItem(kind: .salt, ordinal: 1, idealMinute: 30, idealMeters: 5_080, actualMeters: 5_080, alignedStationIndex: nil),
            FuelingDoseItem(kind: .gel, ordinal: 1, idealMinute: 29, idealMeters: 5_000, actualMeters: 5_000, alignedStationIndex: nil),
            FuelingDoseItem(kind: .gel, ordinal: 2, idealMinute: 31, idealMeters: 5_101, actualMeters: 5_101, alignedStationIndex: nil),
        ]
        let groups = FuelingPlanGenerator.mergeStandalone(items)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].map(\.kind), [.gel, .salt])
        XCTAssertEqual(groups[1].map(\.ordinal), [2])
    }

    // MARK: - Race variants

    func testCustomDistancePlan() throws {
        let r = try generate(makeInput(kind: .custom, customKm: 30, minutes: 150))
        XCTAssertEqual(r.plan.name, "30 km 2:30 補給計畫")
        XCTAssertEqual(r.plan.officialDistanceMeters, 30_000)
        XCTAssertEqual(r.raceDistanceMeters, 30_000)
    }

    func testFullMarathonGutWarningAndReasonableGels() throws {
        let r = try generate(makeInput(kind: .full, minutes: 210))
        XCTAssertEqual(r.plan.name, "全馬 3:30 補給計畫")
        XCTAssertEqual(r.targetCarbsPerHour, 80, accuracy: 1e-9)
        XCTAssertEqual(r.gelCount, 11)
        XCTAssertEqual(r.saltCount, 5)       // (300+50) × 3.0h ÷ 200 = 5.25
        XCTAssertTrue(hasGutWarning(r))
        XCTAssertEqual(r.plan.officialDistanceMeters, 42_195)
    }

    func testUnderOneHourNoGelNoSalt() throws {
        let r = try generate(makeInput(kind: .custom, customKm: 10, minutes: 50))
        XCTAssertEqual(r.gelCount, 0)
        XCTAssertEqual(r.saltCount, 0)
        XCTAssertEqual(r.targetCarbsPerHour, 0)
        XCTAssertTrue(r.plan.stations.isEmpty)
        XCTAssertGreaterThan(r.totalWaterMl, 0)
        XCTAssertTrue(r.warnings.contains(.shortRaceNoFuel))
    }

    func testUnderOneHourWithStationsIsWaterOnly() throws {
        let r = try generate(makeInput(kind: .custom, customKm: 10, minutes: 50, stations: [5]))
        XCTAssertEqual(r.plan.stations.count, 1)
        XCTAssertEqual(r.plan.stations.first?.actions, [.water])
    }

    // MARK: - Validation

    func testValidDefaultInputHasNoErrors() {
        XCTAssertTrue(errors(makeInput(stations: nationalHighwayKms)).isEmpty)
        XCTAssertTrue(errors(FuelingGeneratorInput()).isEmpty)
    }

    func testTargetTimeZeroAndTooLarge() {
        XCTAssertTrue(errors(makeInput(minutes: 0)).contains(.targetTimeOutOfRange))
        XCTAssertTrue(errors(makeInput(kind: .custom, customKm: 100, minutes: 24 * 60 + 1)).contains(.targetTimeOutOfRange))
        XCTAssertTrue(errors(makeInput(kind: .custom, customKm: 3, minutes: 10)).isEmpty)
    }

    func testBodyWeightOutOfRange() {
        XCTAssertTrue(errors(makeInput(weight: 0)).contains(.bodyWeightOutOfRange))
        XCTAssertTrue(errors(makeInput(weight: 300)).contains(.bodyWeightOutOfRange))
        XCTAssertTrue(errors(makeInput(weight: 20)).isEmpty)
    }

    func testNaNAndInfinityRejected() {
        XCTAssertTrue(errors(makeInput(weight: .nan)).contains(.bodyWeightOutOfRange))
        XCTAssertTrue(errors(makeInput(minutes: .infinity)).contains(.targetTimeOutOfRange))
        XCTAssertTrue(errors(makeInput(temp: .nan)).contains(.temperatureOutOfRange))
        XCTAssertTrue(errors(makeInput(kind: .custom, customKm: .nan)).contains(.distanceOutOfRange))
        XCTAssertTrue(errors(makeInput(gel: .infinity)).contains(.gelCarbOutOfRange))
    }

    func testDistanceOutOfRange() {
        XCTAssertTrue(errors(makeInput(kind: .custom, customKm: 0)).contains(.distanceOutOfRange))
        XCTAssertTrue(errors(makeInput(kind: .custom, customKm: 301, minutes: 1_400)).contains(.distanceOutOfRange))
    }

    func testGelCarbAndSaltSodiumRanges() {
        XCTAssertTrue(errors(makeInput(gel: 5)).contains(.gelCarbOutOfRange))
        XCTAssertTrue(errors(makeInput(gel: 61)).contains(.gelCarbOutOfRange))
        XCTAssertTrue(errors(makeInput(salt: 40)).contains(.saltSodiumOutOfRange))
        XCTAssertTrue(errors(makeInput(salt: 1_001)).contains(.saltSodiumOutOfRange))
    }

    func testTemperatureOnlyValidatedWhenProvided() {
        XCTAssertTrue(errors(makeInput(temp: nil)).isEmpty)
        XCTAssertTrue(errors(makeInput(temp: 50)).contains(.temperatureOutOfRange))
        XCTAssertTrue(errors(makeInput(temp: -10)).isEmpty)
    }

    func testInvalidAidStationIndices() {
        let e = errors(makeInput(stations: [0, -1, .nan, 5]))
        XCTAssertEqual(e, [.invalidAidStation(index: 0), .invalidAidStation(index: 1), .invalidAidStation(index: 2)])
    }

    func testStationsBeyondDistanceExcludedWithWarning() throws {
        let input = makeInput(stations: [5, 21.1, 25])
        XCTAssertTrue(errors(input).isEmpty)
        let r = try generate(input)
        XCTAssertEqual(r.effectiveAidStationMeters, [5_000])
        XCTAssertTrue(r.warnings.contains(.stationsExcluded(kms: [21.1, 25])))
        XCTAssertFalse(r.plan.stations.contains { $0.distanceMeters >= 21_097.5 })
    }

    func testPaceTooFastIsError() {
        // 半馬 10 分鐘 → 28 秒/km
        let e = errors(makeInput(minutes: 10))
        XCTAssertTrue(e.contains(.paceTooFast))
        guard case .failure(let f) = FuelingPlanGenerator.generate(makeInput(minutes: 10)) else {
            return XCTFail("應拒絕產生")
        }
        XCTAssertTrue(f.errors.contains(.paceTooFast))
    }

    func testPaceTooSlowIsWarningOnly() throws {
        // 半馬 6 小時 ≈ 17:04/km：仍產生，但帶警告
        let r = try generate(makeInput(minutes: 360))
        XCTAssertTrue(r.warnings.contains { if case .paceTooSlow = $0 { return true }; return false })
        XCTAssertGreaterThan(r.gelCount, 0)
    }

    func testErrorMessagesAreChinese() {
        XCTAssertTrue(FuelingInputError.targetTimeOutOfRange.message.contains("目標時間"))
        XCTAssertTrue(FuelingInputError.invalidAidStation(index: 0).message.contains("第 1 個水站"))
    }

    // MARK: - Aid station text parser

    func testParserCommaAndIdeographicSeparators() {
        let out = AidStationTextParser.parse("5, 10、15；17.5;20")
        XCTAssertEqual(out.kms, [5, 10, 15, 17.5, 20])
        XCTAssertTrue(out.invalidTokens.isEmpty)
    }

    func testParserNewlinesAndKmSuffix() {
        let out = AidStationTextParser.parse("5km\n10 km\n15公里\n20K")
        XCTAssertEqual(out.kms, [5, 10, 15, 20])
        XCTAssertTrue(out.invalidTokens.isEmpty)
    }

    func testParserFullwidthCharacters() {
        let out = AidStationTextParser.parse("５，１０．５　１５")
        XCTAssertEqual(out.kms, [5, 10.5, 15])
    }

    func testParserGarbageTokens() {
        let out = AidStationTextParser.parse("abc, 5, x1, nan, inf, 1e3")
        XCTAssertEqual(out.kms, [5])
        XCTAssertEqual(out.invalidTokens, ["abc", "x1", "nan", "inf", "1e3"])
    }

    func testParserDedupesWithin100MetersKeepingSmaller() {
        let out = AidStationTextParser.parse("10.05, 10, 5, 10, 10.2")
        XCTAssertEqual(out.kms, [5, 10, 10.2])
        XCTAssertEqual(out.duplicatesRemoved, 2)
    }

    func testParserEmptyAndFormatRoundTrip() {
        XCTAssertEqual(AidStationTextParser.parse("  \n ").kms, [])
        let text = AidStationTextParser.format(kms: nationalHighwayKms)
        XCTAssertEqual(text, "5, 10, 15, 17.5")
        XCTAssertEqual(AidStationTextParser.parse(text).kms, nationalHighwayKms)
    }

    func testParserNegativeBecomesValidationError() {
        let out = AidStationTextParser.parse("-3, 5")
        XCTAssertEqual(out.kms, [-3, 5])
        XCTAssertTrue(errors(makeInput(stations: out.kms)).contains(.invalidAidStation(index: 0)))
    }

    // MARK: - Plan format compatibility

    func testPlanBasicFields() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        XCTAssertEqual(r.plan.name, "半馬 1:45 補給計畫")
        XCTAssertEqual(r.plan.sportMode, .running)
        XCTAssertEqual(r.plan.officialDistanceMeters, 21_097.5)
        XCTAssertEqual(r.plan.preAlertMeters, 200)
        XCTAssertNil(r.plan.gpxRoute)
    }

    func testPlanStationsSorted() throws {
        let r = try generate(makeInput(stations: [17.5, 2, 10]))
        let ds = r.plan.stations.map(\.distanceMeters)
        XCTAssertEqual(ds, ds.sorted())
        XCTAssertEqual(r.plan.stations, r.plan.sortedStations)
    }

    func testPlanJSONRoundTrip() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        let data = try JSONEncoder().encode(r.plan)
        let decoded = try JSONDecoder().decode(FuelingPlan.self, from: data)
        XCTAssertEqual(decoded, r.plan)
        XCTAssertEqual(FuelingPlan.fromSnapshotJSON(try XCTUnwrap(r.plan.snapshotJSON())), r.plan)
    }

    func testFuelingPlanStoreSaveAndReload() throws {
        let d = makeGeneratorDefaults()
        let key = "test_fueling_plans"
        let r = try generate(makeInput(stations: nationalHighwayKms))
        let store = FuelingPlanStore(defaults: d, key: key)
        store.save(r.plan)
        let reloaded = FuelingPlanStore(defaults: d, key: key)
        XCTAssertEqual(reloaded.plans.count, 1)
        XCTAssertEqual(reloaded.plan(id: r.plan.id), r.plan)
    }

    func testAlertEngineFiresPreAlert200MetersBeforeGeneratedStation() throws {
        let r = try generate(makeInput(stations: nationalHighwayKms))
        var engine = AidStationAlertEngine(plan: r.plan)
        let first = try XCTUnwrap(r.plan.sortedStations.first)
        XCTAssertEqual(first.distanceMeters, 5_000)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(engine.update(effectiveDistance: 4_790, now: now).isEmpty)
        let events = engine.update(effectiveDistance: 4_801, now: now.addingTimeInterval(5))
        XCTAssertTrue(events.contains {
            if case .preAlert(let id, _, .normal, true) = $0 { return id == first.id }
            return false
        })
    }

    func testPlanIDIsInjectable() throws {
        let id = UUID()
        let r = try FuelingPlanGenerator.generate(makeInput(), planID: id).get()
        XCTAssertEqual(r.plan.id, id)
    }

    // MARK: - Preferences persistence

    func testPreferencesRoundTrip() {
        let d = makeGeneratorDefaults()
        var p = FuelingGeneratorPreferences()
        p.raceKind = .custom
        p.customDistanceKm = 30
        p.targetSeconds = 9_000
        p.bodyWeightKg = 77
        p.temperatureEnabled = true
        p.temperatureC = 29
        p.aidStationText = "5, 10"
        p.gelCarbGrams = 40
        p.saltSodiumMg = 300
        p.save(to: d)
        XCTAssertEqual(FuelingGeneratorPreferences.load(from: d), p)
    }

    func testPreferencesCorruptedDataFallsBackToDefault() {
        let d = makeGeneratorDefaults()
        d.set(Data("not json".utf8), forKey: FuelingGeneratorPreferences.storageKey)
        XCTAssertEqual(FuelingGeneratorPreferences.load(from: d), FuelingGeneratorPreferences())
        XCTAssertEqual(FuelingGeneratorPreferences.load(from: makeGeneratorDefaults("empty")), FuelingGeneratorPreferences())
    }

    func testPreferencesLegacyJSONMissingFields() throws {
        let json = #"{"raceKind":"full","targetSeconds":12600}"#
        let p = try JSONDecoder().decode(FuelingGeneratorPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.raceKind, .full)
        XCTAssertEqual(p.targetSeconds, 12_600)
        XCTAssertEqual(p.gelCarbGrams, 25)
        XCTAssertEqual(p.saltSodiumMg, 200)
        XCTAssertFalse(p.temperatureEnabled)
        XCTAssertEqual(p.aidStationText, "")
    }

    func testPreferencesUnknownRaceKindFallsBack() throws {
        let json = #"{"raceKind":"ultra","bodyWeightKg":65}"#
        let p = try JSONDecoder().decode(FuelingGeneratorPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(p.raceKind, .half)
        XCTAssertEqual(p.bodyWeightKg, 65)
    }

    func testPreferencesMakeInput() {
        var p = FuelingGeneratorPreferences()
        p.aidStationText = "5、10, abc"
        p.temperatureEnabled = false
        let built = p.makeInput()
        XCTAssertNil(built.input.temperatureC)
        XCTAssertEqual(built.input.aidStationKms, [5, 10])
        XCTAssertEqual(built.stationParse.invalidTokens, ["abc"])
        p.temperatureEnabled = true
        p.temperatureC = 30
        XCTAssertEqual(p.makeInput().input.temperatureC, 30)
    }

    func testPreferencesKeyDoesNotTouchPlanStore() {
        XCTAssertEqual(FuelingGeneratorPreferences.storageKey, "fuelingGeneratorInput_v1")
        XCTAssertNotEqual(FuelingGeneratorPreferences.storageKey, FuelingPlanStore.storageKey)
    }

    // MARK: - Water

    func testHotterMeansMoreWater() {
        let cool = FuelingPlanGenerator.drinkRateMlPerHour(bodyWeightKg: 70, temperatureC: 15)
        let mild = FuelingPlanGenerator.drinkRateMlPerHour(bodyWeightKg: 70, temperatureC: 22)
        let hot  = FuelingPlanGenerator.drinkRateMlPerHour(bodyWeightKg: 70, temperatureC: 32)
        XCTAssertLessThan(cool, mild)
        XCTAssertLessThan(mild, hot)
        XCTAssertEqual(FuelingPlanGenerator.drinkRateMlPerHour(bodyWeightKg: 70, temperatureC: nil), mild)
    }

    func testHeavierMeansMoreWater() {
        XCTAssertLessThan(FuelingPlanGenerator.sweatRateMlPerHour(bodyWeightKg: 55, temperatureC: 22),
                          FuelingPlanGenerator.sweatRateMlPerHour(bodyWeightKg: 90, temperatureC: 22))
    }

    func testDrinkRateCappedAt800() throws {
        XCTAssertEqual(FuelingPlanGenerator.drinkRateMlPerHour(bodyWeightKg: 250, temperatureC: 45), 800)
        let r = try generate(makeInput(kind: .full, minutes: 240, weight: 120, temp: 35))
        XCTAssertEqual(r.drinkRateMlPerHour, 800)
        XCTAssertEqual(r.totalWaterMl, 3_200, accuracy: 1e-6)
    }

    func testHighWaterPerStationWarning() throws {
        // 全馬 4:00 / 120 kg / 35°C、只有 2 站 → 每站 1600 ml
        let r = try generate(makeInput(kind: .full, minutes: 240, weight: 120, temp: 35, stations: [10, 30]))
        XCTAssertTrue(r.warnings.contains { if case .highWaterPerStation = $0 { return true }; return false })
        XCTAssertFalse(r.warnings.contains(.temperatureAssumed))
    }

    func testSodiumTiersByTemperatureAndDuration() {
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 2, temperatureC: 15), 200)
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 2, temperatureC: 20), 300)
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 2, temperatureC: 28), 450)
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 3, temperatureC: nil), 350)
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 0.9, temperatureC: 30), 0)
        XCTAssertEqual(FuelingPlanGenerator.saltCount(hours: 1.75, temperatureC: nil, saltSodiumMg: 200), 2)
    }

    // MARK: - Formatting

    func testHoursMinutesAndRoundedMl() {
        XCTAssertEqual(FuelingPlanGenerator.hoursMinutes(105 * 60), "1:45")
        XCTAssertEqual(FuelingPlanGenerator.hoursMinutes(3 * 3600 + 29 * 60 + 40), "3:30")
        XCTAssertEqual(FuelingPlanGenerator.roundedMl(159.17), 160)
        XCTAssertEqual(FuelingPlanGenerator.roundedMl(.nan), 0)
    }

    // MARK: - Slow pace formatting

    func testPaceLabelAllowsPacesSlowerThan30MinPerKm() {
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(5 * 60 + 30), "5:30")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(30 * 60), "30:00")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(34 * 60 + 7), "34:07")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(125 * 60 + 5), "125:05")
    }

    func testPaceLabelSafeForInvalidAndHugeValues() {
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(.nan), "--:--")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(.infinity), "--:--")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(-1), "--:--")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(1e300), ">9999:59")
        XCTAssertEqual(FuelingPlanGenerator.paceLabel(FuelingPlanGenerator.maxPaceLabelSeconds), "9999:59")
    }

    func testPaceTooSlowWarningAbove30MinPerKmHasRealPace() throws {
        // 半馬 12 小時：43200 ÷ 21.0975 ≈ 2047.6 秒/km → 34:08
        let r = try generate(makeInput(minutes: 12 * 60))
        let warning = try XCTUnwrap(r.warnings.first {
            if case .paceTooSlow = $0 { return true }; return false
        })
        XCTAssertFalse(warning.message.contains("--:--"))
        XCTAssertTrue(warning.message.contains("34:08"))
    }

    // MARK: - Gut warning wording

    func testGutWarningShowsOneDecimalAboveThreshold() throws {
        let r = try generate(makeInput(kind: .full, minutes: 151))
        let warning = try XCTUnwrap(r.warnings.first {
            if case .gutTrainingRequired = $0 { return true }; return false
        })
        // 151 分鐘 ≈ 60.33 g/h
        XCTAssertTrue(warning.message.contains("約 60.3 g/h"))
        // 剛超過門檻時不可顯示成 60.0（與「超過 60 g/h」矛盾）
        XCTAssertTrue(FuelingGeneratorWarning.gutTrainingRequired(gramsPerHour: 60.004).message.contains("約 60.1 g/h"))
    }

    // MARK: - Static formula guards

    func testStaticCountsDoNotTrapOnNonFiniteOrHugeInput() {
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: .nan, gelCarbGrams: 25), 0)
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: .infinity, gelCarbGrams: 25), 0)
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: 2, gelCarbGrams: .nan), 0)
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: 1e300, gelCarbGrams: 25), FuelingPlanGenerator.maxDoseCount)
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: 2, gelCarbGrams: 1e-300), FuelingPlanGenerator.maxDoseCount)
        XCTAssertEqual(FuelingPlanGenerator.saltCount(hours: .nan, temperatureC: nil, saltSodiumMg: 200), 0)
        XCTAssertEqual(FuelingPlanGenerator.saltCount(hours: 2, temperatureC: nil, saltSodiumMg: .infinity), 0)
        XCTAssertEqual(FuelingPlanGenerator.saltCount(hours: 1e300, temperatureC: nil, saltSodiumMg: 200), FuelingPlanGenerator.maxDoseCount)
        XCTAssertEqual(FuelingPlanGenerator.roundedMl(1e300), 1_000_000_000)
        XCTAssertEqual(FuelingPlanGenerator.roundedMl(-1e300), -1_000_000_000)
    }

    // MARK: - Boundaries

    func testSodiumLongRaceBonusBoundary() {
        // 恰好 2.5 小時不加 50；超過才加
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 2.5, temperatureC: nil), 300)
        XCTAssertEqual(FuelingPlanGenerator.sodiumTarget(hours: 2.51, temperatureC: nil), 350)
    }

    func testCountRoundingHalfGoesUp() {
        // 膠：1 小時 30 g ÷ 20 g = 1.5 → 2
        XCTAssertEqual(FuelingPlanGenerator.gelCount(hours: 1.0, gelCarbGrams: 20), 2)
        // 鹽：1.5 小時、15°C → 200 mg/h × 1.0h ÷ 80 mg = 2.5 → 3
        XCTAssertEqual(FuelingPlanGenerator.saltCount(hours: 1.5, temperatureC: 15, saltSodiumMg: 80), 3)
    }

    func testGenerateDedupesStationsWithin100MetersDirectInput() throws {
        // 直接傳入（不經文字解析）：10.05 與 10 相距 50 m → 只保留 10 km
        let r = try generate(makeInput(stations: [10.05, 5, 10]))
        XCTAssertEqual(r.effectiveAidStationMeters, [5_000, 10_000])
        XCTAssertEqual(r.plan.stations.filter { $0.name.contains("水站") }.count, 2)
    }

    // MARK: - Reuse stations from existing plan

    func testReusableAidStationKmsExcludesStandalonePoints() throws {
        // 只有 2 km 水站 → 另有 5 個獨立補給點（note 含「非水站」）
        let r = try generate(makeInput(stations: [2]))
        XCTAssertEqual(r.plan.stations.count, 6)
        XCTAssertEqual(FuelingPlanGenerator.reusableAidStationKms(from: r.plan), [2])
        // 全部都是補給點 / 無站點的計畫 → 無可沿用水站
        XCTAssertEqual(FuelingPlanGenerator.reusableAidStationKms(from: try generate(makeInput()).plan), [])
        let empty = try generate(makeInput(kind: .custom, customKm: 10, minutes: 50))
        XCTAssertTrue(FuelingPlanGenerator.reusableAidStationKms(from: empty.plan).isEmpty)
        // 國道水站計畫：4 站全為水站
        let full = try generate(makeInput(stations: nationalHighwayKms))
        XCTAssertEqual(FuelingPlanGenerator.reusableAidStationKms(from: full.plan), nationalHighwayKms)
    }
}
