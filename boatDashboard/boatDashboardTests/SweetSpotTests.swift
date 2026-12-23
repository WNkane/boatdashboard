import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private func makeSweetSpotDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "SweetSpotTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 產生跑步逐秒點（0...durationSec，含端點，總移動時間 = durationSec 秒）
private func makeRunPoints(start: Date = Date(timeIntervalSince1970: 1_700_000_000),
                           durationSec: Int = 1_800,
                           speedMps: Double = 3.2,
                           firstHalfHR: Int = 155,
                           secondHalfHR: Int = 155,
                           warmupHR: Int = 140,
                           warmupSpeedMps: Double? = nil) -> [SweetSpotDataPoint] {
    let warmup = Int(SweetSpotSample.warmupDurationSec)
    let mid = warmup + (durationSec - warmup) / 2
    return (0...durationSec).map { s in
        let hr: Int
        let spd: Double
        if s < warmup {
            hr = warmupHR
            spd = warmupSpeedMps ?? speedMps
        } else if s < mid {
            hr = firstHalfHR
            spd = speedMps
        } else {
            hr = secondHalfHR
            spd = speedMps
        }
        return SweetSpotDataPoint(
            timestamp: start.addingTimeInterval(Double(s)),
            speedKmh: spd * 3.6,
            heartRateBpm: hr,
            powerWatts: nil
        )
    }
}

/// 產生公路車逐秒點（含功率）
private func makeCyclingPoints(start: Date = Date(timeIntervalSince1970: 1_700_000_000),
                               durationSec: Int = 1_800,
                               watts: Int? = 200,
                               firstHalfHR: Int = 150,
                               secondHalfHR: Int = 150,
                               warmupHR: Int = 130) -> [SweetSpotDataPoint] {
    let warmup = Int(SweetSpotSample.warmupDurationSec)
    let mid = warmup + (durationSec - warmup) / 2
    return (0...durationSec).map { s in
        let hr = s < warmup ? warmupHR : (s < mid ? firstHalfHR : secondHalfHR)
        return SweetSpotDataPoint(
            timestamp: start.addingTimeInterval(Double(s)),
            speedKmh: 30.0,
            heartRateBpm: hr,
            powerWatts: watts
        )
    }
}

/// 產生合成樣本（跨場推估測試用）
private func makeSample(mode: SportMode = .running,
                        daysAgo: Double = 5,
                        now: Date = Date(timeIntervalSince1970: 1_750_000_000),
                        durationMin: Double = 60,
                        avgHR: Double = 160,
                        decoupling: Double = 5.0,
                        avgPower: Double? = nil,
                        quality: Double = 0.9) -> SweetSpotSample {
    let output = mode == .running ? 3.2 : (avgPower ?? 200)
    return SweetSpotSample(
        mode:              mode,
        startedAt:         now.addingTimeInterval(-daysAgo * 86_400),
        durationMin:       durationMin,
        avgHeartRate:      avgHR,
        avgPaceSecPerKm:   mode == .running ? (1000.0 / output) : nil,
        avgPowerWatts:     mode == .roadCycling ? (avgPower ?? 200) : nil,
        decouplingPercent: decoupling,
        isDriftRunaway:    decoupling > 5.0,
        firstHalfAvgHR:    avgHR - 1,
        secondHalfAvgHR:   avgHR + 1,
        firstHalfOutput:   output,
        secondHalfOutput:  output,
        validSampleCount:  1_200,
        coverageRatio:     0.95,
        qualityWeight:     quality
    )
}

private func makeSimpleEstimate(mode: SportMode = .running,
                                cap60: Double = 160,
                                slope: Double = 6.0,
                                halfWidth: Double = 4.0) -> SweetSpotEstimate {
    SweetSpotEstimate(
        mode:                mode,
        intercept60Bpm:      cap60,
        slopePerDoublingBpm: slope,
        halfWidthBpm:        halfWidth,
        confidence:          .medium,
        sampleCount:         8,
        latestSampleDate:    Date(timeIntervalSince1970: 1_750_000_000),
        durationRangeMin:    30...120,
        trend:               nil,
        powerCurve:          nil
    )
}

/// 以 3 m/s 向北移動驅動 RunningSessionController
private struct SweetSpotRunDriver {
    static let stepMeters = 3.0
    let t0: Date
    var lat = 25.0
    let lon = 121.5
    var second = 0

    init(t0: Date) { self.t0 = t0 }

    mutating func step(_ c: RunningSessionController, heartRate: Int?) {
        second += 1
        lat += Self.stepMeters / 111_195.08
        let now = t0.addingTimeInterval(Double(second))
        c.ingest(fix: DistanceFix(timestamp: now, latitude: lat, longitude: lon,
                                  horizontalAccuracy: 5, speedMps: Self.stepMeters), now: now)
        c.tick(now: now, heartRateBpm: heartRate, cadenceSpm: nil)
    }

    var now: Date { t0.addingTimeInterval(Double(second)) }
}

private extension Array where Element == RunningAnnouncement {
    var sweetSpotAlerts: [(cur: Int, cap: Int)] {
        compactMap {
            if case let .sweetSpot(cur, cap) = $0 { return (cur, cap) }
            return nil
        }
    }
    var driftAlerts: [Int] {
        compactMap {
            if case let .cardiacDrift(bpm) = $0 { return bpm }
            return nil
        }
    }
}

private extension Array where Element == CyclingAnnouncement {
    var sweetSpotAlerts: [(cur: Int, cap: Int)] {
        compactMap {
            if case let .sweetSpot(cur, cap) = $0 { return (cur, cap) }
            return nil
        }
    }
}

// MARK: - 1. Per-Session Sample Extraction

final class SweetSpotSampleExtractionTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func test_running_steadySession_decouplingNearZero() throws {
        let pts = makeRunPoints(start: t0, durationSec: 2_400, speedMps: 3.3, firstHalfHR: 156, secondHalfHR: 156)
        let s = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
        XCTAssertEqual(s.mode, .running)
        XCTAssertEqual(s.durationMin, 40.0, accuracy: 0.01)
        XCTAssertEqual(s.decouplingPercent, 0.0, accuracy: 0.05)
        XCTAssertFalse(s.isDriftRunaway)
        XCTAssertEqual(s.avgHeartRate, 156.0, accuracy: 0.1)
        XCTAssertEqual(s.avgPaceSecPerKm ?? 0, 1000.0 / 3.3, accuracy: 0.1)
        XCTAssertNil(s.avgPowerWatts)
        XCTAssertGreaterThan(s.qualityWeight, 0.7)
        XCTAssertLessThanOrEqual(s.qualityWeight, 1.0)
    }

    func test_running_secondHalfHeartRateRises_positiveDecouplingAndRunaway() throws {
        // 同速度下前半 HR 150、後半 HR 165 → EF2/EF1 = 150/165 → decoupling = (1 - 150/165)*100 ≈ +9.09%
        let pts = makeRunPoints(start: t0, durationSec: 2_400, speedMps: 3.2, firstHalfHR: 150, secondHalfHR: 165)
        let s = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
        XCTAssertEqual(s.decouplingPercent, (1.0 - 150.0 / 165.0) * 100.0, accuracy: 0.2)
        XCTAssertTrue(s.isDriftRunaway)
        XCTAssertEqual(s.firstHalfAvgHR, 150.0, accuracy: 0.1)
        XCTAssertEqual(s.secondHalfAvgHR, 165.0, accuracy: 0.1)
    }

    func test_cycling_powerVersion_computesDecouplingAndAvgPower() throws {
        let pts = makeCyclingPoints(start: t0, durationSec: 2_400, watts: 210, firstHalfHR: 148, secondHalfHR: 158)
        let s = try XCTUnwrap(SweetSpotSample.extract(mode: .roadCycling, startedAt: t0, points: pts))
        XCTAssertEqual(s.mode, .roadCycling)
        XCTAssertEqual(s.avgPowerWatts ?? 0, 210.0, accuracy: 0.1)
        XCTAssertNil(s.avgPaceSecPerKm)
        XCTAssertEqual(s.firstHalfOutput, 210.0, accuracy: 0.1)
        XCTAssertEqual(s.secondHalfOutput, 210.0, accuracy: 0.1)
        let expected = (1.0 - 148.0 / 158.0) * 100.0
        XCTAssertEqual(s.decouplingPercent, expected, accuracy: 0.2)
        XCTAssertTrue(s.isDriftRunaway)
    }

    func test_warmupFirst10MinExcluded_doesNotAffectStats() throws {
        // 熱身心率極低 110、極慢 1.5 m/s；主段穩定 HR 162、速度 3.5 m/s
        let pts = makeRunPoints(start: t0, durationSec: 2_400, speedMps: 3.5,
                                firstHalfHR: 162, secondHalfHR: 162,
                                warmupHR: 110, warmupSpeedMps: 1.5)
        let s = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
        XCTAssertEqual(s.avgHeartRate, 162.0, accuracy: 0.2)
        XCTAssertEqual(s.decouplingPercent, 0.0, accuracy: 0.05)
        XCTAssertEqual(s.avgPaceSecPerKm ?? 0, 1000.0 / 3.5, accuracy: 0.1)
    }

    func test_pauseGapOver5Seconds_notCountedTowardMovingDuration() throws {
        // 前 15 分鐘（0...900s）+ 暫停 10 分鐘（600s）+ 後 10 分鐘（1500...2100s）→ 移動時間 = 25 分鐘（非 35 分鐘）
        var pts: [SweetSpotDataPoint] = []
        for s in 0...900 {
            pts.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                          speedKmh: 11.5, heartRateBpm: 155))
        }
        for s in 1_500...2_100 {
            pts.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                          speedKmh: 11.5, heartRateBpm: 155))
        }
        let sample = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
        XCTAssertEqual(sample.durationMin, 25.0, accuracy: 0.1, "暫停 600 秒不得計入移動時間")

        // 若總經過 25 分鐘但含 10 分鐘暫停 → 移動時間僅 15 分鐘 < 20 分鐘 → nil
        var shortWithPause: [SweetSpotDataPoint] = []
        for s in 0...450 {
            shortWithPause.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                                     speedKmh: 11.5, heartRateBpm: 155))
        }
        for s in 1_050...1_500 {
            shortWithPause.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                                     speedKmh: 11.5, heartRateBpm: 155))
        }
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: shortWithPause))
    }

    func test_pauseGapBoundary_5sIncluded_6sExcluded() throws {
        // dt == 5 秒（≤ pauseGapThresholdSec）計入移動時間：900 + 5 + 595 = 1500 秒 = 25.0 分鐘
        var pts5: [SweetSpotDataPoint] = []
        for s in 0...900 {
            pts5.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                           speedKmh: 11.5, heartRateBpm: 155))
        }
        for s in 905...1_500 {
            pts5.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                           speedKmh: 11.5, heartRateBpm: 155))
        }
        let sample5 = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts5))
        XCTAssertEqual(sample5.durationMin, 25.0, accuracy: 0.001, "間隔 5 秒應計入移動時間")

        // dt == 6 秒（> pauseGapThresholdSec）視為暫停不計入移動時間：900 + 0 + 595 = 1495 秒
        var pts6: [SweetSpotDataPoint] = []
        for s in 0...900 {
            pts6.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                           speedKmh: 11.5, heartRateBpm: 155))
        }
        for s in 906...1_501 {
            pts6.append(SweetSpotDataPoint(timestamp: t0.addingTimeInterval(Double(s)),
                                           speedKmh: 11.5, heartRateBpm: 155))
        }
        let sample6 = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts6))
        XCTAssertEqual(sample6.durationMin, 1_495.0 / 60.0, accuracy: 0.001, "間隔 6 秒不得計入移動時間")
    }

    func test_unsortedAndDuplicateTimestamps_handledCleanly() throws {
        var pts = makeRunPoints(start: t0, durationSec: 1_500, firstHalfHR: 155, secondHalfHR: 155)
        // 加入重複時間戳與亂序
        pts.append(pts[700])
        pts.append(pts[900])
        let shuffled = pts.reversed()
        let s = try XCTUnwrap(SweetSpotSample.extract(mode: .running, startedAt: t0, points: Array(shuffled)))
        XCTAssertEqual(s.durationMin, 25.0, accuracy: 0.05)
        XCTAssertEqual(s.decouplingPercent, 0.0, accuracy: 0.1)
    }

    func test_under20Min_returnsNil() {
        let pts = makeRunPoints(start: t0, durationSec: 1_190)
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
    }

    func test_dragonBoatMode_returnsNil() {
        let pts = makeRunPoints(start: t0, durationSec: 2_400)
        XCTAssertNil(SweetSpotSample.extract(mode: .dragonBoat, startedAt: t0, points: pts))
    }

    func test_noHeartRateOrOutOfRangeHR_returnsNil() {
        let zeroHR = makeRunPoints(start: t0, durationSec: 1_800, firstHalfHR: 0, secondHalfHR: 0)
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: zeroHR))
        let tooHighHR = makeRunPoints(start: t0, durationSec: 1_800, firstHalfHR: 235, secondHalfHR: 235)
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: tooHighHR))
    }

    func test_cycling_withoutPowerMeter_returnsNil() {
        let noPower = makeCyclingPoints(start: t0, durationSec: 1_800, watts: nil)
        XCTAssertNil(SweetSpotSample.extract(mode: .roadCycling, startedAt: t0, points: noPower))
        let tooLowPower = makeCyclingPoints(start: t0, durationSec: 1_800, watts: 10)
        XCTAssertNil(SweetSpotSample.extract(mode: .roadCycling, startedAt: t0, points: tooLowPower))
    }

    func test_insufficientHalfCoverage_returnsNil() {
        // 30 分鐘：熱身後每半 600 秒；後半僅保留 50% 有效點（300 筆 >= 240，但覆蓋率 0.5 < 0.6）→ nil
        var pts = makeRunPoints(start: t0, durationSec: 1_800, firstHalfHR: 155, secondHalfHR: 155)
        for i in 1_200...1_800 where i % 2 == 0 {
            pts[i].heartRateBpm = 0
        }
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
    }

    func test_intervalWorkout_highCV_returnsNil() {
        // 熱身後在 1.5 m/s 與 5.5 m/s 間反覆劇烈切換 → CV = 2.0 / 3.5 ≈ 0.57 > 0.35 → nil
        var pts = makeRunPoints(start: t0, durationSec: 1_800, firstHalfHR: 160, secondHalfHR: 160)
        for i in 600...1_800 {
            let fast = ((i - 600) / 60) % 2 == 0
            pts[i].speedKmh = (fast ? 5.5 : 1.5) * 3.6
        }
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
    }

    func test_decouplingOutOfValidRange_returnsNil() {
        // 後半 HR 驟降造成 EF 暴漲（decoupling < -20%）→ 感測異常回 nil
        let pts = makeRunPoints(start: t0, durationSec: 1_800, speedMps: 3.2, firstHalfHR: 190, secondHalfHR: 100)
        XCTAssertNil(SweetSpotSample.extract(mode: .running, startedAt: t0, points: pts))
    }

    func test_qualityWeight_increasesWithDurationAndStability() {
        let shortW = SweetSpotSample.computeQualityWeight(coverageRatio: 0.9, outputCV: 0.04, durationMin: 20)
        let longW  = SweetSpotSample.computeQualityWeight(coverageRatio: 0.9, outputCV: 0.04, durationMin: 60)
        let noisyW = SweetSpotSample.computeQualityWeight(coverageRatio: 0.9, outputCV: 0.30, durationMin: 60)
        XCTAssertGreaterThan(longW, shortW)
        XCTAssertGreaterThan(longW, noisyW)
        XCTAssertGreaterThan(shortW, 0)
        XCTAssertLessThanOrEqual(longW, 1.0)
    }
}

// MARK: - 2. Envelope & SwiftData Persistence / Backfill

final class SweetSpotPersistenceTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_750_000_000)

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func test_envelope_encodeDecode_sampleAndNil() throws {
        let sample = makeSample(mode: .running, daysAgo: 1, now: t0, durationMin: 45, avgHR: 162, decoupling: 3.2)
        let envData = try XCTUnwrap(SweetSpotSampleEnvelope(sample: sample).encodedJSON())
        let decoded = try XCTUnwrap(SweetSpotSampleEnvelope.decode(envData))
        XCTAssertEqual(decoded.version, SweetSpotSampleEnvelope.currentVersion)
        XCTAssertTrue(decoded.isCurrentVersion)
        XCTAssertEqual(decoded.sample?.avgHeartRate ?? 0, 162, accuracy: 1e-6)
        XCTAssertEqual(decoded.sample?.decouplingPercent ?? 0, 3.2, accuracy: 1e-6)

        let nilData = try XCTUnwrap(SweetSpotSampleEnvelope(sample: nil).encodedJSON())
        let decodedNil = try XCTUnwrap(SweetSpotSampleEnvelope.decode(nilData))
        XCTAssertTrue(decodedNil.isCurrentVersion)
        XCTAssertNil(decodedNil.sample)
    }

    func test_envelope_oldVersion_notCurrent() throws {
        let old = SweetSpotSampleEnvelope(version: 0, sample: nil)
        let data = try XCTUnwrap(old.encodedJSON())
        let decoded = try XCTUnwrap(SweetSpotSampleEnvelope.decode(data))
        XCTAssertFalse(decoded.isCurrentVersion)
    }

    func test_insertRunningActivity_writesEnvelope_andCrashRecoveryEmptyPointsWritesNilSample() throws {
        let container = try makeContainer()
        let context = ModelContext(container)

        let runPts = makeRunPoints(start: t0, durationSec: 1_800, speedMps: 3.2, firstHalfHR: 155, secondHalfHR: 160)
            .map {
                PendingDataPoint(timestamp: $0.timestamp, speedKmh: $0.speedKmh, cadenceSpm: 175,
                                 heartRateBpm: $0.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
            }
        let summary = RunningSessionSummary(
            activityUUID: UUID(), startedAt: t0, endedAt: t0.addingTimeInterval(1_800),
            effectiveDistanceMeters: 5_760, movingDurationSec: 1_800, elapsedDurationSec: 1_800,
            gpsGapTotalSec: 0, calibrationEventsJSON: nil, fuelingPlanSnapshotJSON: nil, fuelingPlanName: nil,
            cardiacDriftPercent: nil, cadenceLockSuspectedCount: 0, isRecoveredFromCrash: false,
            maxSpeedKmh: 12, averageHeartRate: 157, maxHeartRate: 165
        )
        XCTAssertTrue(DataStore.insertRunningActivity(points: runPts, summary: summary, into: context))

        // 崩潰復原 points == [] → 寫入 sample == nil 的 envelope，不產生假樣本
        let crashSummary = RunningSessionSummary(
            activityUUID: UUID(), startedAt: t0.addingTimeInterval(3_600), endedAt: t0.addingTimeInterval(5_400),
            effectiveDistanceMeters: 5_000, movingDurationSec: 1_800, elapsedDurationSec: 1_800,
            gpsGapTotalSec: 0, calibrationEventsJSON: nil, fuelingPlanSnapshotJSON: nil, fuelingPlanName: nil,
            cardiacDriftPercent: nil, cadenceLockSuspectedCount: 0, isRecoveredFromCrash: true,
            maxSpeedKmh: 12, averageHeartRate: 155, maxHeartRate: 160
        )
        XCTAssertTrue(DataStore.insertRunningActivity(points: [], summary: crashSummary, into: context))

        let all = try context.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(all.count, 2)
        let normal = try XCTUnwrap(all.first { $0.id == summary.activityUUID })
        let crash  = try XCTUnwrap(all.first { $0.id == crashSummary.activityUUID })

        let normalEnv = try XCTUnwrap(normal.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode))
        XCTAssertNotNil(normalEnv.sample)
        XCTAssertEqual(normalEnv.sample?.mode, .running)

        let crashEnv = try XCTUnwrap(crash.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode))
        XCTAssertTrue(crashEnv.isCurrentVersion)
        XCTAssertNil(crashEnv.sample, "空點位崩潰復原不得產生假樣本")
    }

    func test_insertCyclingActivity_writesPowerEnvelope_andNoPowerWritesNilSample() throws {
        let container = try makeContainer()
        let context = ModelContext(container)

        let powerPts = makeCyclingPoints(start: t0, durationSec: 1_800, watts: 215, firstHalfHR: 150, secondHalfHR: 153)
            .map {
                PendingDataPoint(timestamp: $0.timestamp, speedKmh: $0.speedKmh, cadenceSpm: 90,
                                 heartRateBpm: $0.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10,
                                 powerWatts: $0.powerWatts)
            }
        let s1 = CyclingSessionSummary(
            activityUUID: UUID(), startedAt: t0, endedAt: t0.addingTimeInterval(1_800),
            distanceMeters: 15_000, movingDurationSec: 1_800, elapsedDurationSec: 1_800, gpsGapTotalSec: 0,
            maxSpeedKmh: 35, averageHeartRate: 151, maxHeartRate: 160, ftpWatts: 220,
            averagePowerWatts: 215, maxPowerWatts: 250, normalizedPowerWatts: 215,
            intensityFactor: 0.98, trainingStressScore: 48, powerSampleSec: 1_800
        )
        XCTAssertTrue(DataStore.insertCyclingActivity(points: powerPts, summary: s1, into: context))

        let noPowerPts = makeCyclingPoints(start: t0.addingTimeInterval(3_600), durationSec: 1_800, watts: nil)
            .map {
                PendingDataPoint(timestamp: $0.timestamp, speedKmh: $0.speedKmh, cadenceSpm: 90,
                                 heartRateBpm: $0.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10,
                                 powerWatts: nil)
            }
        let s2 = CyclingSessionSummary(
            activityUUID: UUID(), startedAt: t0.addingTimeInterval(3_600), endedAt: t0.addingTimeInterval(5_400),
            distanceMeters: 15_000, movingDurationSec: 1_800, elapsedDurationSec: 1_800, gpsGapTotalSec: 0,
            maxSpeedKmh: 35, averageHeartRate: 150, maxHeartRate: 160, ftpWatts: 220,
            averagePowerWatts: nil, maxPowerWatts: nil, normalizedPowerWatts: nil,
            intensityFactor: nil, trainingStressScore: nil, powerSampleSec: 0
        )
        XCTAssertTrue(DataStore.insertCyclingActivity(points: noPowerPts, summary: s2, into: context))

        let all = try context.fetch(FetchDescriptor<DragonBoatActivity>())
        let withPower = try XCTUnwrap(all.first { $0.id == s1.activityUUID })
        let withoutPower = try XCTUnwrap(all.first { $0.id == s2.activityUUID })

        let env1 = try XCTUnwrap(withPower.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode))
        XCTAssertEqual(env1.sample?.avgPowerWatts ?? 0, 215, accuracy: 0.5)

        let env2 = try XCTUnwrap(withoutPower.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode))
        XCTAssertNil(env2.sample, "無功率計的公路車場次不產生樣本")
    }

    func test_backfill_computesLegacyNilAndOldVersion_skipsShortAndDragonBoat() throws {
        let container = try makeContainer()
        let context = ModelContext(container)

        // 1. 舊跑步活動（sweetSpotSampleJSON == nil，30 分鐘）
        let legacyRun = DragonBoatActivity(name: "舊跑", startTime: t0.addingTimeInterval(-86_400),
                                           endTime: t0.addingTimeInterval(-86_400 + 1_800),
                                           totalDistanceMeters: 5_400, averageSpeedKmh: 10.8, maxSpeedKmh: 12,
                                           averageCadence: 175, maxCadence: 185, averageHeartRate: 158, maxHeartRate: 165)
        legacyRun.sportModeRaw = SportMode.running.rawValue
        legacyRun.movingDurationSec = 1_800
        context.insert(legacyRun)
        for p in makeRunPoints(start: legacyRun.startTime, durationSec: 1_800, firstHalfHR: 156, secondHalfHR: 160) {
            let dp = ActivityDataPoint(timestamp: p.timestamp, speedKmh: p.speedKmh, cadenceSpm: 175,
                                       heartRateBpm: p.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
            context.insert(dp)
            dp.activity = legacyRun
        }

        // 2. 過舊版本 envelope（version = 0）→ 應重算升級
        let oldVerRun = DragonBoatActivity(name: "舊版", startTime: t0.addingTimeInterval(-172_800),
                                           endTime: t0.addingTimeInterval(-172_800 + 1_800),
                                           totalDistanceMeters: 5_400, averageSpeedKmh: 10.8, maxSpeedKmh: 12,
                                           averageCadence: 175, maxCadence: 185, averageHeartRate: 155, maxHeartRate: 162)
        oldVerRun.sportModeRaw = SportMode.running.rawValue
        oldVerRun.movingDurationSec = 1_800
        oldVerRun.sweetSpotSampleJSON = SweetSpotSampleEnvelope(version: 0, sample: nil).encodedJSON()
        context.insert(oldVerRun)
        for p in makeRunPoints(start: oldVerRun.startTime, durationSec: 1_800, firstHalfHR: 154, secondHalfHR: 156) {
            let dp = ActivityDataPoint(timestamp: p.timestamp, speedKmh: p.speedKmh, cadenceSpm: 175,
                                       heartRateBpm: p.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
            context.insert(dp)
            dp.activity = oldVerRun
        }

        // 3. 短跑（10 分鐘 < 20 分鐘）→ 略過不寫回
        let shortRun = DragonBoatActivity(name: "短跑", startTime: t0.addingTimeInterval(-3_600),
                                          endTime: t0.addingTimeInterval(-3_000),
                                          totalDistanceMeters: 1_800, averageSpeedKmh: 10.8, maxSpeedKmh: 12,
                                          averageCadence: 175, maxCadence: 185, averageHeartRate: 150, maxHeartRate: 160)
        shortRun.sportModeRaw = SportMode.running.rawValue
        shortRun.movingDurationSec = 600
        context.insert(shortRun)

        // 4. 龍舟活動（sportModeRaw == nil）→ 絕不處理
        let boat = DragonBoatActivity(name: "龍舟", startTime: t0.addingTimeInterval(-7_200),
                                      endTime: t0.addingTimeInterval(-5_400),
                                      totalDistanceMeters: 4_000, averageSpeedKmh: 8, maxSpeedKmh: 10,
                                      averageCadence: 60, maxCadence: 70, averageHeartRate: 150, maxHeartRate: 170)
        context.insert(boat)
        try context.save()

        let samples = DataStore.backfillSweetSpotSamples(for: .running, in: context)
        XCTAssertEqual(samples.count, 2)
        XCTAssertNotNil(legacyRun.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode)?.sample)
        XCTAssertTrue(oldVerRun.sweetSpotSampleJSON.flatMap(SweetSpotSampleEnvelope.decode)?.isCurrentVersion == true)
        XCTAssertNil(shortRun.sweetSpotSampleJSON, "未滿 20 分鐘不觸碰")
        XCTAssertNil(boat.sweetSpotSampleJSON, "龍舟活動不處理")
        XCTAssertTrue(DataStore.backfillSweetSpotSamples(for: .dragonBoat, in: context).isEmpty)
    }

    func test_backfill_skipsAlreadyComputedNilEnvelope() throws {
        let container = try makeContainer()
        let context = ModelContext(container)

        let a = DragonBoatActivity(name: "已算過", startTime: t0.addingTimeInterval(-86_400),
                                   endTime: t0.addingTimeInterval(-86_400 + 1_800),
                                   totalDistanceMeters: 5_400, averageSpeedKmh: 10.8, maxSpeedKmh: 12,
                                   averageCadence: 175, maxCadence: 185, averageHeartRate: 155, maxHeartRate: 162)
        a.sportModeRaw = SportMode.running.rawValue
        a.movingDurationSec = 1_800
        // 明確標記目前版本不合格（即使後來有資料點也不重算）
        a.sweetSpotSampleJSON = SweetSpotSampleEnvelope(sample: nil).encodedJSON()
        context.insert(a)
        for p in makeRunPoints(start: a.startTime, durationSec: 1_800) {
            let dp = ActivityDataPoint(timestamp: p.timestamp, speedKmh: p.speedKmh, cadenceSpm: 175,
                                       heartRateBpm: p.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
            context.insert(dp)
            dp.activity = a
        }
        try context.save()

        let samples = DataStore.backfillSweetSpotSamples(for: .running, in: context)
        XCTAssertTrue(samples.isEmpty, "目前版本 sample == nil 的 envelope 不應重算")
    }

    func test_backfill_secondCall_isIdempotentAndDoesNotRewrite() throws {
        let container = try makeContainer()
        let context = ModelContext(container)

        let legacyRun = DragonBoatActivity(name: "冪等測試", startTime: t0.addingTimeInterval(-86_400),
                                           endTime: t0.addingTimeInterval(-86_400 + 1_800),
                                           totalDistanceMeters: 5_400, averageSpeedKmh: 10.8, maxSpeedKmh: 12,
                                           averageCadence: 175, maxCadence: 185, averageHeartRate: 156, maxHeartRate: 162)
        legacyRun.sportModeRaw = SportMode.running.rawValue
        legacyRun.movingDurationSec = 1_800
        context.insert(legacyRun)
        var points: [ActivityDataPoint] = []
        for p in makeRunPoints(start: legacyRun.startTime, durationSec: 1_800, firstHalfHR: 155, secondHalfHR: 158) {
            let dp = ActivityDataPoint(timestamp: p.timestamp, speedKmh: p.speedKmh, cadenceSpm: 175,
                                       heartRateBpm: p.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
            context.insert(dp)
            dp.activity = legacyRun
            points.append(dp)
        }
        try context.save()

        let firstSamples = DataStore.backfillSweetSpotSamples(for: .running, in: context)
        XCTAssertEqual(firstSamples.count, 1)
        let firstJSON = try XCTUnwrap(legacyRun.sweetSpotSampleJSON)
        XCTAssertFalse(context.hasChanges)

        // 清空底層資料點並存檔後再呼叫第二次 backfill：若重算會改寫為 nil sample；
        // 冪等實作應直接沿用快取 envelope、不改寫且不產生 context 變更。
        for dp in points { context.delete(dp) }
        try context.save()
        XCTAssertFalse(context.hasChanges)

        let secondSamples = DataStore.backfillSweetSpotSamples(for: .running, in: context)
        XCTAssertEqual(secondSamples, firstSamples)
        XCTAssertEqual(legacyRun.sweetSpotSampleJSON, firstJSON)
        XCTAssertFalse(context.hasChanges, "第二次 backfill 應直接讀取快取且不改寫")
    }

    func test_dataStoreInstance_nilModelContextReturnsNil_thenLoadsAfterInjection() throws {
        let store = DataStore()
        XCTAssertNil(store.modelContext)
        XCTAssertNil(store.sweetSpotEstimateResult(for: .running, now: t0),
                     "modelContext 尚未注入時應回傳 nil，讓卡片維持整理中")
        XCTAssertNil(store.sweetSpotEstimate(for: .running, now: t0))

        let container = try makeContainer()
        store.modelContext = ModelContext(container)
        XCTAssertEqual(store.sweetSpotEstimateResult(for: .running, now: t0),
                       .insufficient(neededCount: 3, currentCount: 0))
    }

    func test_sweetSpotEstimateResult_throughDataStore_withThreeRuns() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        for idx in 0..<3 {
            let start = t0.addingTimeInterval(-Double(idx + 1) * 86_400)
            let pts = makeRunPoints(start: start, durationSec: 1_800 + idx * 600,
                                    firstHalfHR: 160 - idx * 2, secondHalfHR: 165 - idx * 2)
                .map {
                    PendingDataPoint(timestamp: $0.timestamp, speedKmh: $0.speedKmh, cadenceSpm: 175,
                                     heartRateBpm: $0.heartRateBpm, latitude: 25, longitude: 121.5, altitudeMeters: 10)
                }
            let dur = Double(1_800 + idx * 600)
            let summary = RunningSessionSummary(
                activityUUID: UUID(), startedAt: start, endedAt: start.addingTimeInterval(dur),
                effectiveDistanceMeters: dur * 3.2, movingDurationSec: dur, elapsedDurationSec: dur,
                gpsGapTotalSec: 0, calibrationEventsJSON: nil, fuelingPlanSnapshotJSON: nil, fuelingPlanName: nil,
                cardiacDriftPercent: nil, cadenceLockSuspectedCount: 0, isRecoveredFromCrash: false,
                maxSpeedKmh: 12, averageHeartRate: 160, maxHeartRate: 170
            )
            XCTAssertTrue(DataStore.insertRunningActivity(points: pts, summary: summary, into: context))
        }

        let result = DataStore.sweetSpotEstimateResult(for: .running, in: context, now: t0)
        guard case let .available(est) = result else {
            return XCTFail("3 場有效跑步應產出推估")
        }
        XCTAssertEqual(est.sampleCount, 3)
        XCTAssertEqual(est.confidence, .low)
        XCTAssertGreaterThan(est.cap(forDurationMin: 60).bpm, est.cap(forDurationMin: 105).bpm)
    }
}

// MARK: - 3. Cross-Session Estimator

final class SweetSpotEstimatorTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_750_000_000)

    func test_insufficientSamples_returnsNeededCount() {
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: [], mode: .running, now: now),
                       .insufficient(neededCount: 3, currentCount: 0))
        let one = [makeSample(now: now)]
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: one, mode: .running, now: now),
                       .insufficient(neededCount: 2, currentCount: 1))
        let two = [makeSample(daysAgo: 2, now: now), makeSample(daysAgo: 5, now: now)]
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: two, mode: .running, now: now),
                       .insufficient(neededCount: 1, currentCount: 2))
    }

    func test_filtersInvalidSamples_modeDurationHRFutureNaN() {
        let bad: [SweetSpotSample] = [
            makeSample(mode: .roadCycling, now: now),               // 模式不符
            makeSample(mode: .running, now: now, durationMin: 15),  // < 20 分
            makeSample(mode: .running, now: now, avgHR: 250),       // 心率不合法
            makeSample(mode: .running, daysAgo: -2, now: now),      // 未來日期
            makeSample(mode: .running, now: now, avgHR: .nan),      // NaN
            makeSample(mode: .running, now: now, decoupling: .infinity),
            makeSample(mode: .running, now: now, quality: 0),
        ]
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: bad, mode: .running, now: now),
                       .insufficient(neededCount: 3, currentCount: 0))
    }

    func test_60vs105MinCap_monotonicallyDecreasing() throws {
        let samples = [
            makeSample(daysAgo: 10, now: now, durationMin: 30, avgHR: 170, decoupling: 5),
            makeSample(daysAgo: 6,  now: now, durationMin: 60, avgHR: 164, decoupling: 5),
            makeSample(daysAgo: 2,  now: now, durationMin: 120, avgHR: 158, decoupling: 5),
        ]
        let est = try XCTUnwrap(SweetSpotEstimator.estimate(samples: samples, mode: .running, now: now).estimate)
        let cap60  = est.cap(forDurationMin: 60)
        let cap105 = est.cap(forDurationMin: 105)
        XCTAssertEqual(cap60.bpm, 164, accuracy: 0.5)
        XCTAssertGreaterThan(cap60.bpm, cap105.bpm, "跑越久心率上限應越低")
        XCTAssertLessThan(cap60.lower, cap60.bpm)
        XCTAssertGreaterThan(cap60.upper, cap60.bpm)
    }

    func test_intervalNarrowsWithMoreSamples() throws {
        let few = (0..<3).map { i in
            makeSample(daysAgo: Double(i + 1), now: now, durationMin: 40 + Double(i) * 20,
                       avgHR: 164 - Double(i) * 2, decoupling: 5)
        }
        let many = (0..<15).map { i in
            makeSample(daysAgo: Double(i + 1), now: now, durationMin: 30 + Double(i % 5) * 20,
                       avgHR: 166 - Double(i % 5) * 2, decoupling: 5)
        }
        let estFew  = try XCTUnwrap(SweetSpotEstimator.estimate(samples: few, mode: .running, now: now).estimate)
        let estMany = try XCTUnwrap(SweetSpotEstimator.estimate(samples: many, mode: .running, now: now).estimate)
        XCTAssertGreaterThan(estFew.halfWidthBpm, estMany.halfWidthBpm, "樣本數越多區間應越窄")
        XCTAssertGreaterThanOrEqual(estMany.halfWidthBpm, 3.0)
        XCTAssertLessThanOrEqual(estFew.halfWidthBpm, 15.0)
    }

    func test_extrapolationOutsideObservedRange_widensInterval() throws {
        let samples = (0..<6).map { i in
            makeSample(daysAgo: Double(i + 1), now: now, durationMin: 40 + Double(i) * 4, avgHR: 162, decoupling: 5)
        }
        let est = try XCTUnwrap(SweetSpotEstimator.estimate(samples: samples, mode: .running, now: now).estimate)
        let inside  = est.cap(forDurationMin: 50)
        let outside = est.cap(forDurationMin: 120)
        XCTAssertGreaterThan(outside.halfWidth, inside.halfWidth, "外推時長應加寬不確定區間")
    }

    func test_confidenceGrading_lowMediumHigh() throws {
        // 3 場 → low
        let s3 = (0..<3).map { makeSample(daysAgo: Double($0 + 1), now: now, durationMin: 45, avgHR: 162) }
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: s3, mode: .running, now: now).estimate?.confidence, .low)

        // 6 場 → medium
        let s6 = (0..<6).map { makeSample(daysAgo: Double($0 + 1), now: now, durationMin: 30 + Double($0) * 15, avgHR: 162) }
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: s6, mode: .running, now: now).estimate?.confidence, .medium)

        // 12 場但時長全相同（無分散）→ medium
        let s12NoSpread = (0..<12).map { makeSample(daysAgo: Double($0 + 1), now: now, durationMin: 45, avgHR: 162) }
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: s12NoSpread, mode: .running, now: now).estimate?.confidence, .medium)

        // 12 場有分散但全部超過 30 天前（無近期樣本）→ medium
        let s12Stale = (0..<12).map { makeSample(daysAgo: 45 + Double($0), now: now, durationMin: 30 + Double($0 % 4) * 25, avgHR: 162) }
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: s12Stale, mode: .running, now: now).estimate?.confidence, .medium)

        // 12 場有分散且近期有樣本 → high
        let s12High = (0..<12).map { makeSample(daysAgo: Double($0 + 1), now: now, durationMin: 30 + Double($0 % 4) * 25, avgHR: 162) }
        XCTAssertEqual(SweetSpotEstimator.estimate(samples: s12High, mode: .running, now: now).estimate?.confidence, .high)
    }

    func test_slopeRidgeShrinkage_identicalDurationsStickToPrior6Bpm() throws {
        // 全部同為 45 分鐘 → Sxx == 0 → 斜率精確收縮到先驗 6.0 bpm/doubling
        let samples = (0..<5).map { i in
            makeSample(daysAgo: Double(i + 1), now: now, durationMin: 45, avgHR: 165, decoupling: 5)
        }
        let est = try XCTUnwrap(SweetSpotEstimator.estimate(samples: samples, mode: .running, now: now).estimate)
        XCTAssertEqual(est.slopePerDoublingBpm, SweetSpotEstimator.priorSlopeBpm, accuracy: 1e-6)
    }

    func test_slopeAndInterceptClamping() throws {
        // 極端資料 1：長距離反而心率暴高 → 原始斜率 < 0 應夾在下限 0；極高平均心率 → 截距應夾在上限 200
        let extremeHigh = (0..<12).map { i in
            let dur = i < 6 ? 25.0 : 180.0
            let hr  = i < 6 ? 190.0 : 218.0
            return makeSample(daysAgo: Double(i + 1), now: now, durationMin: dur, avgHR: hr, decoupling: 0)
        }
        let estHigh = try XCTUnwrap(SweetSpotEstimator.estimate(samples: extremeHigh, mode: .running, now: now).estimate)
        XCTAssertEqual(estHigh.slopePerDoublingBpm, 0.0, accuracy: 1e-9, "反轉極端資料斜率應精確夾在下限 0")
        XCTAssertEqual(estHigh.intercept60Bpm, 200.0, accuracy: 1e-9, "極高心率截距應精確夾在上限 200")

        // 極端資料 2：短距高心率、長距極低心率 → 原始斜率 > 15 應夾在上限 15；截距 < 100 應夾在下限 100
        let extremeSteep = (0..<12).map { i in
            let dur = i < 6 ? 25.0 : 180.0
            let hr  = i < 6 ? 135.0 : 65.0
            return makeSample(daysAgo: Double(i + 1), now: now, durationMin: dur, avgHR: hr, decoupling: 5)
        }
        let estSteep = try XCTUnwrap(SweetSpotEstimator.estimate(samples: extremeSteep, mode: .running, now: now).estimate)
        XCTAssertEqual(estSteep.slopePerDoublingBpm, 15.0, accuracy: 1e-9, "極陡資料斜率應精確夾在上限 15")
        XCTAssertEqual(estSteep.intercept60Bpm, 100.0, accuracy: 1e-9, "極低心率截距應精確夾在下限 100")
    }

    func test_recencyWeighting_favorsRecentSamples() throws {
        // 180 天前 HR=150（權重 0.25）vs 近期 HR=170（權重 ~1.0）→ 推估偏向 170
        let oldSamples = (0..<3).map { makeSample(daysAgo: 180 + Double($0), now: now, durationMin: 60, avgHR: 150, decoupling: 5) }
        let newSamples = (0..<3).map { makeSample(daysAgo: 1 + Double($0), now: now, durationMin: 60, avgHR: 170, decoupling: 5) }
        let est = try XCTUnwrap(SweetSpotEstimator.estimate(samples: oldSamples + newSamples, mode: .running, now: now).estimate)
        XCTAssertGreaterThan(est.intercept60Bpm, 163, "近期樣本權重較高，推估應偏向近期")
    }

    func test_trend_insufficientGroupsReturnsNil() throws {
        // 全在近 60 天內，更早 0 場 → trend == nil
        let onlyRecent = (0..<6).map { makeSample(daysAgo: Double($0 + 1), now: now, durationMin: 60, avgHR: 165) }
        let est = try XCTUnwrap(SweetSpotEstimator.estimate(samples: onlyRecent, mode: .running, now: now).estimate)
        XCTAssertNil(est.trend)
    }

    func test_trend_upDownFlat() throws {
        // 上升（+6 bpm）
        let upOld = (0..<3).map { makeSample(daysAgo: 70 + Double($0), now: now, durationMin: 60, avgHR: 156, decoupling: 5) }
        let upNew = (0..<3).map { makeSample(daysAgo: 5 + Double($0),  now: now, durationMin: 60, avgHR: 162, decoupling: 5) }
        let upEst = try XCTUnwrap(SweetSpotEstimator.estimate(samples: upOld + upNew, mode: .running, now: now).estimate)
        XCTAssertEqual(upEst.trend?.direction, .up)
        XCTAssertEqual(upEst.trend?.delta ?? 0, 6.0, accuracy: 0.2)

        // 下降（-5 bpm）
        let dnOld = (0..<3).map { makeSample(daysAgo: 70 + Double($0), now: now, durationMin: 60, avgHR: 165, decoupling: 5) }
        let dnNew = (0..<3).map { makeSample(daysAgo: 5 + Double($0),  now: now, durationMin: 60, avgHR: 160, decoupling: 5) }
        let dnEst = try XCTUnwrap(SweetSpotEstimator.estimate(samples: dnOld + dnNew, mode: .running, now: now).estimate)
        XCTAssertEqual(dnEst.trend?.direction, .down)
        XCTAssertEqual(dnEst.trend?.delta ?? 0, -5.0, accuracy: 0.2)

        // 持平（+0.8 bpm < 1.5）
        let flOld = (0..<3).map { makeSample(daysAgo: 70 + Double($0), now: now, durationMin: 60, avgHR: 160.0, decoupling: 5) }
        let flNew = (0..<3).map { makeSample(daysAgo: 5 + Double($0),  now: now, durationMin: 60, avgHR: 160.8, decoupling: 5) }
        let flEst = try XCTUnwrap(SweetSpotEstimator.estimate(samples: flOld + flNew, mode: .running, now: now).estimate)
        XCTAssertEqual(flEst.trend?.direction, .flat)
    }

    func test_cyclingPowerCurve_requiresSixSamples_andRunningAlwaysNil() throws {
        // 跑步即使有 8 場也不會有 powerCurve
        let runs = (0..<8).map { makeSample(mode: .running, daysAgo: Double($0 + 1), now: now, durationMin: 60, avgHR: 162) }
        let runEst = try XCTUnwrap(SweetSpotEstimator.estimate(samples: runs, mode: .running, now: now).estimate)
        XCTAssertNil(runEst.powerCurve)

        // 公路車 5 場：心率可用，但功率曲線尚不足 6 場 → nil
        let rides5 = (0..<5).map {
            makeSample(mode: .roadCycling, daysAgo: Double($0 + 1), now: now, durationMin: 60, avgHR: 155, avgPower: 210)
        }
        let est5 = try XCTUnwrap(SweetSpotEstimator.estimate(samples: rides5, mode: .roadCycling, now: now).estimate)
        XCTAssertNil(est5.powerCurve)

        // 公路車 6 場（含近期 3 + 更早 3）→ 有功率曲線與功率趨勢
        let earlyRides = (0..<3).map {
            makeSample(mode: .roadCycling, daysAgo: 75 + Double($0), now: now, durationMin: 60, avgHR: 155, decoupling: 5, avgPower: 200)
        }
        let recentRides = (0..<3).map {
            makeSample(mode: .roadCycling, daysAgo: 5 + Double($0), now: now, durationMin: 60, avgHR: 155, decoupling: 5, avgPower: 220)
        }
        let est6 = try XCTUnwrap(SweetSpotEstimator.estimate(samples: earlyRides + recentRides, mode: .roadCycling, now: now).estimate)
        let pc = try XCTUnwrap(est6.powerCurve)
        XCTAssertEqual(pc.sampleCount, 6)
        XCTAssertGreaterThan(pc.cap(forDurationMin: 30).watts, pc.cap(forDurationMin: 90).watts)
        XCTAssertEqual(pc.trend?.direction, .up)
        XCTAssertEqual(pc.trend?.delta ?? 0, 20.0, accuracy: 0.5)
    }

    func test_impliedCapFormulas_andNonFiniteCapQuery() {
        let steady = makeSample(avgHR: 160, decoupling: 0)
        XCTAssertEqual(SweetSpotEstimator.impliedHeartRateCap(steady), 164, accuracy: 1e-6)
        let exact = makeSample(avgHR: 160, decoupling: 5)
        XCTAssertEqual(SweetSpotEstimator.impliedHeartRateCap(exact), 160, accuracy: 1e-6)
        let runaway = makeSample(avgHR: 160, decoupling: 10)
        XCTAssertEqual(SweetSpotEstimator.impliedHeartRateCap(runaway), 156, accuracy: 1e-6)
        // 夾在 ±8
        let extreme = makeSample(avgHR: 160, decoupling: 30)
        XCTAssertEqual(SweetSpotEstimator.impliedHeartRateCap(extreme), 152, accuracy: 1e-6)

        XCTAssertEqual(SweetSpotEstimator.impliedPowerCap(avgPowerWatts: 200, decouplingPercent: 5), 200, accuracy: 1e-6)
        XCTAssertEqual(SweetSpotEstimator.impliedPowerCap(avgPowerWatts: 200, decouplingPercent: 0), 210, accuracy: 1e-6)

        let est = makeSimpleEstimate(cap60: 160)
        XCTAssertEqual(est.cap(forDurationMin: .nan).bpm, 160, accuracy: 0.1)
    }
}

// MARK: - 4. In-Race Alert Engine, Arbiter & Controllers

final class SweetSpotAlertTests: XCTestCase {

    func test_horizonMinutes_withAndWithoutPlan_andClamping() {
        // 無計畫：剩餘視為 45 分；已跑 20 分 → max(45, 20) = 45
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 20 * 60, plannedTotalSec: nil), 45)
        // 無計畫：已跑 80 分 → max(45, min(80, 60)) = 60
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 80 * 60, plannedTotalSec: nil), 60)
        // 有計畫（半馬 105 分）：已跑 15 分 → 剩餘 90 分 → max(90, 15) = 90
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 15 * 60, plannedTotalSec: 105 * 60), 90)
        // 有計畫（半馬 105 分）：已跑 90 分 → 剩餘 15 分，保底 min(90, 60) = 60 → 避免上限被短剩餘灌高
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 90 * 60, plannedTotalSec: 105 * 60), 60)
        // 下限 30 分、上限 240 分
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 10 * 60, plannedTotalSec: 25 * 60), 30)
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 10 * 60, plannedTotalSec: 400 * 60), 240)
        // 已超過計畫總時長（movingSec >= total）視為無計畫（剩餘 = 45 分）
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 30 * 60, plannedTotalSec: 30 * 60), 45)
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 35 * 60, plannedTotalSec: 30 * 60), 45)
        XCTAssertEqual(SweetSpotAlertEngine.horizonMinutes(movingSec: 110 * 60, plannedTotalSec: 105 * 60), 60)
    }

    func test_triggersOnTwoConsecutiveEvaluations_respectsMarginCapAt5() {
        // cap60=160, slope=6, halfWidth=10 → margin = min(10, 5) = 5；無計畫 10 分鐘時 horizon=45
        // cap(45) = 160 - 6*log2(45/60) ≈ 162.49 → threshold ≈ 167.49
        let est = makeSimpleEstimate(cap60: 160, slope: 6, halfWidth: 10)
        var engine = SweetSpotAlertEngine(config: SweetSpotAlertConfig(isEnabled: true), estimate: est)

        // 前 599 秒熱身（餵入 HR 172 累積滾動窗），不觸發
        for s in 540..<600 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 172)
            XCTAssertFalse(d.shouldAnnounce)
            XCTAssertEqual(d.suppression, .warmup)
        }
        // 第 600 秒：第 1 次評估達標 → insufficientSustained
        let d1 = engine.ingest(movingSec: 600, heartRateBpm: 172)
        XCTAssertFalse(d1.shouldAnnounce)
        XCTAssertEqual(d1.suppression, .insufficientSustained)
        XCTAssertEqual(d1.consecutiveCount, 1)

        // 601...629 秒：未到 30 秒評估週期 → notDue
        for s in 601..<630 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 172)
            XCTAssertEqual(d.suppression, .notDue)
        }
        // 第 630 秒：第 2 次連續達標 → 播報！
        let d2 = engine.ingest(movingSec: 630, heartRateBpm: 172)
        XCTAssertTrue(d2.shouldAnnounce)
        XCTAssertNil(d2.suppression)
        XCTAssertEqual(d2.kind, .sweetSpot)
        XCTAssertEqual(d2.priority, .medium)
        XCTAssertEqual(engine.lastAlertMovingSec, 630)
    }

    func test_withinCapPlusMargin_doesNotTrigger() {
        let est = makeSimpleEstimate(cap60: 160, slope: 6, halfWidth: 4)
        var engine = SweetSpotAlertEngine(estimate: est)
        // cap(45) ≈ 162.49 + margin 4 = 166.49 → HR 165 不觸發
        for s in 540...660 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 165)
            XCTAssertFalse(d.shouldAnnounce)
        }
        XCTAssertNil(engine.lastAlertMovingSec)
    }

    func test_finalStretchLast10Min_doesNotTrigger() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)
        // 計畫 1800 秒（30 分鐘），第 1200...1799 秒剩餘 0 < 剩餘 <= 600 → finalStretch 不播報
        for s in 1_140...1_260 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 185, plannedTotalSec: 1_800)
            XCTAssertFalse(d.shouldAnnounce)
            if s >= 1_200 {
                XCTAssertEqual(d.suppression, .finalStretch)
            }
        }
    }

    func test_overrunPlannedTotalSec_exitsFinalStretchAndResumesAlert() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)
        // 計畫 1800 秒（30 分鐘）：1740...1799 秒仍在最後 10 分鐘內 → finalStretch
        for s in 1_740..<1_800 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 185, plannedTotalSec: 1_800)
            XCTAssertFalse(d.shouldAnnounce)
            XCTAssertEqual(d.suppression, .finalStretch)
        }
        // 第 1800 秒起（movingSec >= plannedTotalSec）視為無計畫：退出 finalStretch，horizon=45，第 1 次達標
        let atTotal = engine.ingest(movingSec: 1_800, heartRateBpm: 185, plannedTotalSec: 1_800)
        XCTAssertFalse(atTotal.shouldAnnounce)
        XCTAssertEqual(atTotal.suppression, .insufficientSustained)
        XCTAssertEqual(atTotal.horizonMin, 45)
        XCTAssertEqual(atTotal.consecutiveCount, 1)

        // 1801...1829 持續餵入 → 1830 第 2 次連續達標恢復播報
        for s in 1_801..<1_830 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 185, plannedTotalSec: 1_800)
            XCTAssertFalse(d.shouldAnnounce)
        }
        let resumed = engine.ingest(movingSec: 1_830, heartRateBpm: 185, plannedTotalSec: 1_800)
        XCTAssertTrue(resumed.shouldAnnounce)
        XCTAssertEqual(resumed.horizonMin, 45)
        XCTAssertEqual(engine.lastAlertMovingSec, 1_830)
    }

    func test_noEstimateOrDisabled_neverTriggers() {
        var noEst = SweetSpotAlertEngine(estimate: nil)
        for s in 540...660 {
            let d = noEst.ingest(movingSec: Double(s), heartRateBpm: 190)
            XCTAssertFalse(d.shouldAnnounce)
            XCTAssertEqual(d.suppression, .noEstimate)
        }

        var disabled = SweetSpotAlertEngine(config: SweetSpotAlertConfig(isEnabled: false),
                                            estimate: makeSimpleEstimate(cap60: 150))
        for s in 540...660 {
            let d = disabled.ingest(movingSec: Double(s), heartRateBpm: 190)
            XCTAssertFalse(d.shouldAnnounce)
            XCTAssertEqual(d.suppression, .disabled)
        }
    }

    func test_hrDropout_andInsufficientSamples_doNotTrigger() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)

        // 1. 筆數不足：只餵 40 筆有效心率（561...600，< 45）→ noData
        for s in 561...600 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 180)
            if s == 600 {
                XCTAssertEqual(d.suppression, .noData)
            }
        }
        XCTAssertEqual(engine.consecutiveCount, 0)

        // 2. 新鮮度邊界（滿 45 筆：541...585）：
        //    600.0 秒時窗內保留全數 45 筆且最新樣本距今 15.0 秒（≤ 15 秒）→ 通過新鮮度，累積 1 次
        var freshBoundary = SweetSpotAlertEngine(estimate: est)
        for s in 541...585 {
            _ = freshBoundary.ingest(movingSec: Double(s), heartRateBpm: 180)
        }
        for s in 586...600 {
            let d = freshBoundary.ingest(movingSec: Double(s), heartRateBpm: nil)
            if s == 600 {
                XCTAssertEqual(d.suppression, .insufficientSustained)
                XCTAssertEqual(d.consecutiveCount, 1)
            }
        }

        // 3. 新鮮度逾時（滿 45 筆：541...585）：
        //    600.5 秒時 600.5 - 541 = 59.5 < 60，窗內仍有全部 45 筆（滿足 minRollingSamples），
        //    但最新樣本距今 15.5 秒（> 15 秒）→ 因新鮮度不足回 noData
        var staleEngine = SweetSpotAlertEngine(estimate: est)
        for s in 541...585 {
            _ = staleEngine.ingest(movingSec: Double(s), heartRateBpm: 180)
        }
        for s in 586...599 {
            _ = staleEngine.ingest(movingSec: Double(s), heartRateBpm: nil)
        }
        let stale = staleEngine.ingest(movingSec: 600.5, heartRateBpm: nil)
        XCTAssertEqual(stale.suppression, .noData)
        XCTAssertEqual(stale.consecutiveCount, 0)
        XCTAssertNil(staleEngine.lastAlertMovingSec)
    }

    func test_evaluationGapOver75s_resetsConsecutive_and75sTolerated() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var cfg = SweetSpotAlertConfig(isEnabled: true)
        cfg.minRollingSamples = 1   // 隔離測試評估間隔（75s = 2.5 × 30s），不受滾動窗筆數干擾

        // 間隔剛好 75 秒（≤ 75 秒）：不重置連續計數，第 2 次直接播報
        var tolerated = SweetSpotAlertEngine(config: cfg, estimate: est)
        let t1 = tolerated.ingest(movingSec: 600, heartRateBpm: 180)
        XCTAssertEqual(t1.suppression, .insufficientSustained)
        XCTAssertEqual(t1.consecutiveCount, 1)
        let t2 = tolerated.ingest(movingSec: 675, heartRateBpm: 180)
        XCTAssertTrue(t2.shouldAnnounce)
        XCTAssertEqual(t2.consecutiveCount, 2)

        // 間隔 76 秒（> 75 秒）：重置連續計數為 0 再累計為 1，不播報；再隔 30 秒才播報
        var resetEngine = SweetSpotAlertEngine(config: cfg, estimate: est)
        _ = resetEngine.ingest(movingSec: 600, heartRateBpm: 180)
        XCTAssertEqual(resetEngine.consecutiveCount, 1)
        let afterGap = resetEngine.ingest(movingSec: 676, heartRateBpm: 180)
        XCTAssertFalse(afterGap.shouldAnnounce)
        XCTAssertEqual(afterGap.suppression, .insufficientSustained)
        XCTAssertEqual(afterGap.consecutiveCount, 1)
        let nextEval = resetEngine.ingest(movingSec: 706, heartRateBpm: 180)
        XCTAssertTrue(nextEval.shouldAnnounce)
        XCTAssertEqual(nextEval.consecutiveCount, 2)
    }

    func test_cooldown600s_blocksRepeat_thenTriggersAfterExpiry() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)
        var announcedAt: [Double] = []
        for s in 540...1_260 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 180)
            if d.shouldAnnounce { announcedAt.append(d.movingElapsedSec) }
        }
        // 第 600 秒第 1 次、630 秒播報；冷卻 600 秒到 1230 秒（計數持續累積）→ 1230 秒再播
        XCTAssertEqual(announcedAt, [630, 1_230])
    }

    func test_safetySuppression_resetsConsecutiveWithoutConsumingCooldown() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)
        for s in 540...600 { _ = engine.ingest(movingSec: Double(s), heartRateBpm: 180) }
        XCTAssertEqual(engine.consecutiveCount, 1)

        // 610 秒發生高心率安全警報 → 抑制窗至 790 秒
        engine.noteSafetyAlert(atMovingSec: 610)
        let suppressed = engine.ingest(movingSec: 630, heartRateBpm: 180)
        XCTAssertEqual(suppressed.suppression, .suppressedBySafetyAlert)
        XCTAssertEqual(suppressed.consecutiveCount, 0)
        XCTAssertNil(engine.lastAlertMovingSec, "抑制不消耗冷卻")

        // 790 之後解除抑制，需重新累積 2 次才播報
        var announcedAt: [Double] = []
        for s in 631...860 {
            let d = engine.ingest(movingSec: Double(s), heartRateBpm: 180)
            if d.shouldAnnounce { announcedAt.append(d.movingElapsedSec) }
        }
        XCTAssertEqual(announcedAt.count, 1)
        XCTAssertGreaterThanOrEqual(announcedAt[0], 810, "解除後需重新連續 2 次才播報")
    }

    func test_advisoryArbiter_300sCrossKindSuppression() {
        var arbiter = AdvisoryArbiter()
        XCTAssertFalse(arbiter.isSuppressed(.sweetSpot, atMovingSec: 1_000))
        arbiter.recordAnnounced(.cardiacDrift, atMovingSec: 1_000)

        // 漂移播報後 300 秒內：甜蜜點被抑制，漂移自身不受仲裁（走自身冷卻）
        XCTAssertTrue(arbiter.isSuppressed(.sweetSpot, atMovingSec: 1_000))
        XCTAssertTrue(arbiter.isSuppressed(.sweetSpot, atMovingSec: 1_299))
        XCTAssertFalse(arbiter.isSuppressed(.sweetSpot, atMovingSec: 1_300))
        XCTAssertFalse(arbiter.isSuppressed(.cardiacDrift, atMovingSec: 1_100))
    }

    func test_driftEngine_suppressedByOtherAdvisory_resetsConsecutiveWithoutConsumingCooldown() {
        var drift = CardiacDriftAlertEngine(config: CardiacDriftAlertConfig(thresholdBpm: 10))
        func ev(_ t: Double) -> CardiacDriftEvaluation {
            CardiacDriftEvaluation(movingElapsedSec: t, driftPercent: 8, driftBpm: 12,
                                   efBase: 0.02, baselineMeanHeartRate: 150, baselineMeanSpeedMps: 3,
                                   rollingMeanHeartRate: 162, rollingMeanSpeedMps: 3, expectedHeartRate: 150,
                                   sampleCount: 280, speedCoefficientOfVariation: 0.02, halfSpeedChangeRatio: 0.01,
                                   recentIntervalSampleCount: 60, latestSampleAgeSec: 0)
        }
        _ = drift.evaluate(ev(1_800), isHighHeartRateSustained: false)
        _ = drift.evaluate(ev(1_860), isHighHeartRateSustained: false)
        XCTAssertEqual(drift.consecutiveCount, 2)

        let suppressed = drift.evaluate(ev(1_920), isHighHeartRateSustained: false, isSuppressedByOtherAdvisory: true)
        XCTAssertFalse(suppressed.shouldAnnounce)
        XCTAssertEqual(suppressed.suppression, .suppressedByAdvisory)
        XCTAssertEqual(suppressed.consecutiveCount, 0)
        XCTAssertNil(drift.lastAlertMovingSec)

        // 解除後需重新 3 次
        XCTAssertFalse(drift.evaluate(ev(1_980), isHighHeartRateSustained: false).shouldAnnounce)
        XCTAssertFalse(drift.evaluate(ev(2_040), isHighHeartRateSustained: false).shouldAnnounce)
        XCTAssertTrue(drift.evaluate(ev(2_100), isHighHeartRateSustained: false).shouldAnnounce)
    }

    func test_pauseReset_clearsWindowAndConsecutive_keepsCooldown() {
        let est = makeSimpleEstimate(cap60: 150, slope: 6, halfWidth: 3)
        var engine = SweetSpotAlertEngine(estimate: est)
        for s in 540...630 { _ = engine.ingest(movingSec: Double(s), heartRateBpm: 180) }
        XCTAssertEqual(engine.lastAlertMovingSec, 630)

        engine.resetForPause()
        XCTAssertEqual(engine.consecutiveCount, 0)
        XCTAssertEqual(engine.lastAlertMovingSec, 630, "暫停保留冷卻時間戳")
        // 恢復後滾動窗已清空，單筆不足 45 筆 → noData
        let d = engine.ingest(movingSec: 631, heartRateBpm: 180)
        XCTAssertEqual(d.suppression, .noData)
    }

    func test_runningController_noFuelingPlan_ignoresTargetFinishTime_andFuelingPlanEntersFinalStretchThenResumesOnOverrun() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let est = makeSimpleEstimate(mode: .running, cap60: 150, slope: 6, halfWidth: 3)
        // targetFinishTimeSec 設 1800 秒（30 分鐘），關閉漂移提醒以免干擾測試焦點
        let prefs = RunningPreferences(highHRThresholdBpm: 195,
                                       kmSplitAnnouncementEnabled: false,
                                       targetFinishTimeSec: 1_800,
                                       driftAlertEnabled: false,
                                       sweetSpotAlertEnabled: true)

        // 1. 未選賽事補給計畫（plan: nil）→ finishTarget.distanceSource == .preferences → 傳 plannedTotalSec: nil
        //    即使在 1200...1300 秒（若誤用 1800 秒會進 finalStretch）仍正常觸發甜蜜點提醒
        let storeNoPlan = SessionCheckpointStore(defaults: makeSweetSpotDefaults("noPlan"))
        let cNoPlan = RunningSessionController(checkpointStore: storeNoPlan)
        var spokenNoPlan: [RunningAnnouncement] = []
        cNoPlan.onAnnouncement = { spokenNoPlan.append($0) }
        cNoPlan.start(plan: nil, preferences: prefs, now: t0, sweetSpotEstimate: est)
        XCTAssertEqual(cNoPlan.finishTarget?.distanceSource, .preferences)
        var drv1 = SweetSpotRunDriver(t0: t0)
        while drv1.second < 1_150 { drv1.step(cNoPlan, heartRate: 140) }
        while drv1.second < 1_300 { drv1.step(cNoPlan, heartRate: 175) }
        XCTAssertEqual(spokenNoPlan.sweetSpotAlerts.count, 1, "無補給計畫不應誤進 finalStretch，應正常提醒")

        // 2. 選用賽事補給計畫（officialDistanceMeters > 0）→ distanceSource == .fuelingPlan → 傳 plannedTotalSec: 1800
        //    1200...1799 秒進入 finalStretch 靜音；超過 1800 秒後退出 finalStretch 恢復提醒
        let plan = FuelingPlan(name: "5K 賽事", officialDistanceMeters: 5_000)
        let storeWithPlan = SessionCheckpointStore(defaults: makeSweetSpotDefaults("withPlan"))
        let cWithPlan = RunningSessionController(checkpointStore: storeWithPlan)
        var spokenWithPlan: [RunningAnnouncement] = []
        cWithPlan.onAnnouncement = { spokenWithPlan.append($0) }
        cWithPlan.start(plan: plan, preferences: prefs, now: t0, sweetSpotEstimate: est)
        XCTAssertEqual(cWithPlan.finishTarget?.distanceSource, .fuelingPlan)
        var drv2 = SweetSpotRunDriver(t0: t0)
        while drv2.second < 1_150 { drv2.step(cWithPlan, heartRate: 140) }
        while drv2.second < 1_799 { drv2.step(cWithPlan, heartRate: 175) }
        XCTAssertTrue(spokenWithPlan.sweetSpotAlerts.isEmpty, "有賽事計畫時最後 10 分鐘應為 finalStretch 不提醒")
        while drv2.second < 1_860 { drv2.step(cWithPlan, heartRate: 175) }
        XCTAssertEqual(spokenWithPlan.sweetSpotAlerts.count, 1, "超過計畫總時長後應退出 finalStretch 恢復提醒")
    }

    func test_runningController_driftAnnounces_suppressesSweetSpotFor300s_thenRequiresTwoConsecutive() {
        let defaults = makeSweetSpotDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let c = RunningSessionController(checkpointStore: store)
        var spoken: [RunningAnnouncement] = []
        c.onAnnouncement = { spoken.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        // cap60=158, slope=6, halfWidth=3 → 無計畫 horizon=45 時 cap ≈ 160.49，觸發門檻 ≈ 163.49
        let est = makeSimpleEstimate(mode: .running, cap60: 158, slope: 6, halfWidth: 3)
        let prefs = RunningPreferences(highHRThresholdBpm: 190,
                                       kmSplitAnnouncementEnabled: false,
                                       driftAlertEnabled: true,
                                       driftAlertThresholdBpm: 10,
                                       sweetSpotAlertEnabled: true)
        c.start(plan: nil, preferences: prefs, now: t0, sweetSpotEstimate: est)

        var drv = SweetSpotRunDriver(t0: t0)
        // 1...1320 秒 HR=140 建立漂移基準（未超甜蜜點門檻 163.49）
        while drv.second < 1_320 { drv.step(c, heartRate: 140) }
        // 1321...1685 秒 HR=155（+15 bpm 漂移，但仍低於甜蜜點門檻 163.49）→ 1560/1620/1680 連續 3 次 → 1680 播報漂移
        while drv.second < 1_685 { drv.step(c, heartRate: 155) }
        XCTAssertEqual(spoken.driftAlerts, [15])
        XCTAssertTrue(spoken.sweetSpotAlerts.isEmpty)
        let cp = store.load()
        XCTAssertEqual(cp?.cardiacDriftAlertState?.lastAdvisoryKind, .cardiacDrift)
        XCTAssertEqual(cp?.cardiacDriftAlertState?.lastAdvisoryMovingSec ?? 0, 1_680, accuracy: 1)

        // 1686...1979 秒 HR=172（超甜蜜點門檻），全落於漂移播報後 300 秒抑制窗 [1680, 1980) 內 → 不播
        while drv.second < 1_979 { drv.step(c, heartRate: 172) }
        XCTAssertTrue(spoken.sweetSpotAlerts.isEmpty, "漂移播報後 300 秒內應抑制甜蜜點提醒")

        // 1980 秒抑制窗解除，僅第 1 次達標 → 仍不播（連續計數已被重置，需重新累積 2 次）
        while drv.second < 1_985 { drv.step(c, heartRate: 172) }
        XCTAssertTrue(spoken.sweetSpotAlerts.isEmpty, "抑制解除後第 1 次評估不得立即播報")

        // 2010 秒第 2 次連續達標 → 播報甜蜜點
        while drv.second < 2_020 { drv.step(c, heartRate: 172) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)
        XCTAssertEqual(spoken.sweetSpotAlerts[0].cur, 172)
    }

    func test_runningController_sweetSpotAnnounces_suppressesDriftFor300s() {
        let defaults = makeSweetSpotDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let c = RunningSessionController(checkpointStore: store)
        var spoken: [RunningAnnouncement] = []
        c.onAnnouncement = { spoken.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        // cap60=145, slope=6, halfWidth=3 → 無計畫 horizon=45 時 cap ≈ 147.49，門檻 ≈ 150.49
        let est = makeSimpleEstimate(mode: .running, cap60: 145, slope: 6, halfWidth: 3)
        let prefs = RunningPreferences(highHRThresholdBpm: 190,
                                       kmSplitAnnouncementEnabled: false,
                                       driftAlertEnabled: true,
                                       driftAlertThresholdBpm: 10,
                                       sweetSpotAlertEnabled: true)
        c.start(plan: nil, preferences: prefs, now: t0, sweetSpotEstimate: est)

        var drv = SweetSpotRunDriver(t0: t0)
        // 1...1320 秒 HR=140 建立漂移基準（未超甜蜜點門檻）
        while drv.second < 1_320 { drv.step(c, heartRate: 140) }
        // 1321...1420 秒 HR=155（> 150.49 且漂移 +15 bpm）→ 甜蜜點於 1380 第 1 次、1410 播報
        while drv.second < 1_420 { drv.step(c, heartRate: 155) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)
        XCTAssertEqual(spoken.sweetSpotAlerts[0].cur, 155)
        XCTAssertTrue(spoken.driftAlerts.isEmpty)
        let cp = store.load()
        XCTAssertEqual(cp?.cardiacDriftAlertState?.lastSweetSpotAlertMovingSec ?? 0, 1_410, accuracy: 1)
        XCTAssertEqual(cp?.cardiacDriftAlertState?.lastAdvisoryKind, .sweetSpot)
        XCTAssertEqual(cp?.cardiacDriftAlertState?.lastAdvisoryMovingSec ?? 0, 1_410, accuracy: 1)

        // 若無甜蜜點仲裁抑制，漂移原於 1560/1620/1680 連續 3 次即於 1680 播報；
        // 因落於甜蜜點 300 秒抑制窗 [1410, 1710) 內，1690 時漂移仍被抑制且連續計數重置。
        while drv.second < 1_690 { drv.step(c, heartRate: 155) }
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "甜蜜點播報後 300 秒內應抑制心率漂移播報")

        // 1710 解除抑制後需重新連續 3 次（1740、1800 僅 2 次 → 1810 仍不播；1860 第 3 次播報）
        while drv.second < 1_810 { drv.step(c, heartRate: 155) }
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "抑制解除後未滿 3 次評估不應播報漂移")
        while drv.second < 1_870 { drv.step(c, heartRate: 155) }
        XCTAssertEqual(spoken.driftAlerts, [15])
    }

    func test_runningController_restore_preservesAdvisorySuppressionOfDrift() throws {
        let defaults = makeSweetSpotDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let c1 = RunningSessionController(checkpointStore: store)
        var spoken: [RunningAnnouncement] = []
        c1.onAnnouncement = { spoken.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let est = makeSimpleEstimate(mode: .running, cap60: 145, slope: 6, halfWidth: 3)
        let prefs = RunningPreferences(highHRThresholdBpm: 190,
                                       kmSplitAnnouncementEnabled: false,
                                       driftAlertEnabled: true,
                                       driftAlertThresholdBpm: 10,
                                       sweetSpotAlertEnabled: true)
        c1.start(plan: nil, preferences: prefs, now: t0, sweetSpotEstimate: est)

        var drv = SweetSpotRunDriver(t0: t0)
        while drv.second < 1_320 { drv.step(c1, heartRate: 140) }
        // 跑至 1410 秒：甜蜜點剛好播報並立刻寫入 checkpoint（含 lastAdvisoryKind = .sweetSpot、lastAdvisoryMovingSec = 1410）
        while drv.second < 1_410 { drv.step(c1, heartRate: 155) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)
        XCTAssertTrue(spoken.driftAlerts.isEmpty)

        let cp = try XCTUnwrap(store.load())
        XCTAssertEqual(cp.cardiacDriftAlertState?.lastAdvisoryKind, .sweetSpot)
        XCTAssertEqual(cp.cardiacDriftAlertState?.lastAdvisoryMovingSec ?? 0, 1_410, accuracy: 1)

        // 由 checkpoint 還原至新控制器並繼續跑：
        // 復原後漂移滾動窗於 1651 秒滿 210 筆進入第 1 次評估（1651 - 1410 = 241 < 300，被還原後的仲裁窗抑制）。
        // 若仲裁窗未還原，1651/1711/1771 連續 3 次會在 1771 秒播報；
        // 因仲裁窗有效，1651 被抑制重置，直到 1711/1771/1831 才於 1831 秒播報。
        let c2 = RunningSessionController(checkpointStore: store)
        c2.onAnnouncement = { spoken.append($0) }
        XCTAssertTrue(c2.restore(from: cp, preferences: prefs, now: drv.now, sweetSpotEstimate: est))

        while drv.second < 1_780 { drv.step(c2, heartRate: 155) }
        XCTAssertTrue(spoken.driftAlerts.isEmpty, "checkpoint 還原後 lastAdvisoryKind/lastAdvisoryMovingSec 應持續抑制漂移")

        while drv.second < 1_850 { drv.step(c2, heartRate: 155) }
        XCTAssertEqual(spoken.driftAlerts.count, 1, "還原後的 300 秒抑制窗屆滿並重新連續達標 3 次後漂移應播報")
    }

    func test_runningController_restore_preservesSweetSpotCooldown() throws {
        let defaults = makeSweetSpotDefaults()
        let store = SessionCheckpointStore(defaults: defaults)
        let c1 = RunningSessionController(checkpointStore: store)
        var spoken: [RunningAnnouncement] = []
        c1.onAnnouncement = { spoken.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let est = makeSimpleEstimate(mode: .running, cap60: 145, slope: 6, halfWidth: 3)
        let prefs = RunningPreferences(highHRThresholdBpm: 190, kmSplitAnnouncementEnabled: false,
                                       targetFinishTimeSec: 6_300, sweetSpotAlertEnabled: true)
        c1.start(plan: nil, preferences: prefs, now: t0, sweetSpotEstimate: est)
        var drv = SweetSpotRunDriver(t0: t0)
        while drv.second < 640 { drv.step(c1, heartRate: 165) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)

        let cp = try XCTUnwrap(store.load())
        let c2 = RunningSessionController(checkpointStore: store)
        c2.onAnnouncement = { spoken.append($0) }
        XCTAssertTrue(c2.restore(from: cp, preferences: prefs, now: drv.now, sweetSpotEstimate: est))

        // 冷卻中（至 1230 秒）不重播
        while drv.second < 1_100 { drv.step(c2, heartRate: 165) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)
        // 冷卻屆滿後重新觸發
        while drv.second < 1_300 { drv.step(c2, heartRate: 165) }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 2)
    }

    func test_cyclingController_sweetSpotTriggers_andOverPowerSuppresses_andCheckpointRestores() throws {
        let defaults = makeSweetSpotDefaults()
        let store = CyclingCheckpointStore(defaults: defaults)
        let c = CyclingSessionController(checkpointStore: store)
        var spoken: [CyclingAnnouncement] = []
        c.onAnnouncement = { spoken.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let est = makeSimpleEstimate(mode: .roadCycling, cap60: 145, slope: 6, halfWidth: 3)
        let prefs = CyclingPreferences(ftpWatts: 200, overPowerAlertEnabled: true, overPowerPercentFTP: 110,
                                       overPowerSustainSec: 30, overPowerCooldownSec: 180,
                                       drinkReminderEnabled: false, gelReminderEnabled: false,
                                       sweetSpotAlertEnabled: true)
        c.start(preferences: prefs, now: t0, sweetSpotEstimate: est)

        // 先於 570...605 秒超功率（250W > 220W）觸發超功率警戒，開啟 180 秒抑制窗
        for s in 1...640 {
            let power = (s >= 570 && s <= 605) ? 250 : 180
            c.tick(now: t0.addingTimeInterval(Double(s)),
                   input: CyclingTickInput(powerWatts: power, cadence: nil, heartRateBpm: 165))
        }
        XCTAssertTrue(spoken.sweetSpotAlerts.isEmpty, "超功率警戒後 180 秒內應抑制甜蜜點提醒")

        // 抑制窗結束後（~780 秒起）連續達標 → 播報
        for s in 641...850 {
            c.tick(now: t0.addingTimeInterval(Double(s)),
                   input: CyclingTickInput(powerWatts: 180, cadence: nil, heartRateBpm: 165))
        }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1)

        // Checkpoint 保留冷卻
        let cp = try XCTUnwrap(store.load())
        XCTAssertNotNil(cp.sweetSpotAlertState?.lastAlertMovingSec)
        let c2 = CyclingSessionController(checkpointStore: store)
        c2.onAnnouncement = { spoken.append($0) }
        XCTAssertTrue(c2.restore(from: cp, preferences: prefs, now: t0.addingTimeInterval(851), sweetSpotEstimate: est))
        c2.resume(now: t0.addingTimeInterval(852))
        for s in 853...1_350 {
            c2.tick(now: t0.addingTimeInterval(Double(s)),
                    input: CyclingTickInput(powerWatts: 180, cadence: nil, heartRateBpm: 165))
        }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 1, "復原後冷卻延續，不立即重播")
        // 繼續騎到冷卻屆滿（600 秒冷卻後）應再次播報第 2 次
        for s in 1_351...1_550 {
            c2.tick(now: t0.addingTimeInterval(Double(s)),
                    input: CyclingTickInput(powerWatts: 180, cadence: nil, heartRateBpm: 165))
        }
        XCTAssertEqual(spoken.sweetSpotAlerts.count, 2, "冷卻屆滿後繼續超標應再次播報")
    }
}

// MARK: - 5. Copy, TTS & Preferences Backward Compatibility

final class SweetSpotCopyAndPreferencesTests: XCTestCase {

    func test_insufficientMessage_runningAndCycling() {
        XCTAssertEqual(SweetSpotCopy.insufficientMessage(mode: .running, neededCount: 2),
                       "再跑 2 場（20 分鐘以上）就能開始推估")
        XCTAssertEqual(SweetSpotCopy.insufficientMessage(mode: .roadCycling, neededCount: 3),
                       "再騎 3 場（20 分鐘以上，需連接功率計）就能開始推估")
        // 0 或負數防呆至少顯示 1
        XCTAssertTrue(SweetSpotCopy.insufficientMessage(mode: .running, neededCount: 0).contains("1 場"))
    }

    func test_confidenceLabelsAndSummaries() {
        XCTAssertEqual(SweetSpotCopy.confidenceLabel(.low), "低")
        XCTAssertEqual(SweetSpotCopy.confidenceLabel(.medium), "中")
        XCTAssertEqual(SweetSpotCopy.confidenceLabel(.high), "高")
        XCTAssertTrue(SweetSpotCopy.confidenceSummary(.low).contains("下緣"))
        XCTAssertFalse(SweetSpotCopy.confidenceSummary(.medium).isEmpty)
        XCTAssertFalse(SweetSpotCopy.confidenceSummary(.high).isEmpty)
    }

    func test_trendDescriptions_nilAndAllDirections() {
        XCTAssertTrue(SweetSpotCopy.hrTrendDescription(nil).contains("資料不足"))
        XCTAssertTrue(SweetSpotCopy.powerTrendDescription(nil).contains("資料不足"))

        let up = SweetSpotTrend(delta: 3.4, direction: .up, recentCount: 4, earlierCount: 4)
        XCTAssertTrue(SweetSpotCopy.hrTrendDescription(up).contains("+3 bpm"))
        XCTAssertTrue(SweetSpotCopy.powerTrendDescription(up).contains("+3 W"))

        let down = SweetSpotTrend(delta: -4.6, direction: .down, recentCount: 3, earlierCount: 3)
        XCTAssertTrue(SweetSpotCopy.hrTrendDescription(down).contains("-5 bpm"))
        XCTAssertTrue(SweetSpotCopy.powerTrendDescription(down).contains("-5 W"))

        let flat = SweetSpotTrend(delta: 0.4, direction: .flat, recentCount: 3, earlierCount: 3)
        XCTAssertTrue(SweetSpotCopy.hrTrendDescription(flat).contains("持平"))
        XCTAssertTrue(SweetSpotCopy.powerTrendDescription(flat).contains("持平"))
    }

    func test_ttsTextAndClamping_runningAndCycling_andPriority() {
        let runAnn = RunningAnnouncement.sweetSpot(currentBpm: 172, capBpm: 165)
        XCTAssertEqual(runAnn.priority, .medium)
        let runText = RunningAnnouncementText.text(for: runAnn)
        XCTAssertTrue(runText.contains("172"))
        XCTAssertTrue(runText.contains("165"))
        XCTAssertTrue(runText.contains("降一點配速"))

        // 數字夾限（40...240）
        let clampedRun = RunningAnnouncementText.text(for: .sweetSpot(currentBpm: 999, capBpm: 10))
        XCTAssertTrue(clampedRun.contains("240"))
        XCTAssertTrue(clampedRun.contains("40"))
        XCTAssertEqual(RunningAnnouncementText.spokenHeartRateBpm(.nan), 40)
        XCTAssertEqual(RunningAnnouncementText.spokenHeartRateBpm(168.6), 169)

        let cycAnn = CyclingAnnouncement.sweetSpot(currentBpm: 170, capBpm: 162)
        XCTAssertEqual(cycAnn.priority, .medium)
        XCTAssertTrue(cycAnn.text.contains("170"))
        XCTAssertTrue(cycAnn.text.contains("162"))
        XCTAssertTrue(cycAnn.text.contains("降一點功率"))
    }

    func test_runningPreferences_legacyJSONAndCorruptedFallback() throws {
        let legacyJSON = #"{"highHRThresholdBpm": 172, "kmSplitAnnouncementEnabled": true, "targetPaceSecPerKm": 300}"#
        let p = try JSONDecoder().decode(RunningPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(p.highHRThresholdBpm, 172)
        XCTAssertTrue(p.sweetSpotAlertEnabled)

        let corruptedJSON = #"{"highHRThresholdBpm": 172, "sweetSpotAlertEnabled": "yes"}"#
        let p2 = try JSONDecoder().decode(RunningPreferences.self, from: Data(corruptedJSON.utf8))
        XCTAssertTrue(p2.sweetSpotAlertEnabled)

        let d = makeSweetSpotDefaults()
        let store = SportSettingsStore(defaults: d)
        store.running.sweetSpotAlertEnabled = false
        XCTAssertFalse(SportSettingsStore(defaults: d).running.sweetSpotAlertEnabled)
    }

    func test_cyclingPreferences_legacyJSONAndCorruptedFallback() throws {
        let legacyJSON = #"{"ftpWatts": 220, "overPowerAlertEnabled": false}"#
        let p = try JSONDecoder().decode(CyclingPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(p.ftpWatts, 220)
        XCTAssertFalse(p.overPowerAlertEnabled)
        XCTAssertTrue(p.sweetSpotAlertEnabled)

        let corruptedJSON = #"{"ftpWatts": 220, "sweetSpotAlertEnabled": 123}"#
        let p2 = try JSONDecoder().decode(CyclingPreferences.self, from: Data(corruptedJSON.utf8))
        XCTAssertTrue(p2.sweetSpotAlertEnabled)

        let d = makeSweetSpotDefaults()
        let store = SportSettingsStore(defaults: d)
        store.cycling.sweetSpotAlertEnabled = false
        XCTAssertFalse(SportSettingsStore(defaults: d).cycling.sweetSpotAlertEnabled)
    }

    func test_checkpointPersistedStates_legacyAndCorruptedCompat() throws {
        // 舊版 CardiacDriftAlertPersistedState JSON 無甜蜜點欄位
        let oldDriftJSON = #"{"lastAlertMovingSec": 1800}"#
        let driftState = try JSONDecoder().decode(CardiacDriftAlertPersistedState.self, from: Data(oldDriftJSON.utf8))
        XCTAssertEqual(driftState.lastAlertMovingSec, 1_800)
        XCTAssertNil(driftState.lastSweetSpotAlertMovingSec)
        XCTAssertNil(driftState.lastAdvisoryMovingSec)
        XCTAssertNil(driftState.lastAdvisoryKind)

        // 舊版 CyclingSessionCheckpoint 無 sweetSpotAlertState 欄位
        let cp = CyclingSessionCheckpoint(activityUUID: UUID(), startedAt: Date(timeIntervalSince1970: 1_000))
        let data = try JSONEncoder().encode(cp)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj["sweetSpotAlertState"] = "corrupted"
        let corruptedData = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try JSONDecoder().decode(CyclingSessionCheckpoint.self, from: corruptedData)
        XCTAssertEqual(decoded.activityUUID, cp.activityUUID)
        XCTAssertNil(decoded.sweetSpotAlertState)
    }
}
