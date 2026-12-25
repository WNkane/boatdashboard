import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Shared Helpers

private let ergBaseDate = Date(timeIntervalSinceReferenceDate: 820_000_000)

private func ergAt(_ sec: Double) -> Date {
    ergBaseDate.addingTimeInterval(sec)
}

private func ergMakeDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "ErgTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 決定性 LCG 偽亂數產生器（32-bit Numerical Recipes 參數，輸出範圍 [-1, 1]）
private struct DeterministicLCG {
    private var state: UInt32

    init(seed: UInt32 = 123_456_789) {
        self.state = seed
    }

    mutating func nextUnitSigned() -> Double {
        state = state &* 1_664_525 &+ 1_013_904_223
        return (Double(state) / Double(UInt32.max)) * 2.0 - 1.0
    }
}

private func feedSineX(into detector: inout ErgStrokeDetector,
                       spm: Double,
                       durationSec: Double,
                       amplitude: Double = 0.8,
                       sampleRateHz: Double = 50.0,
                       gx: Double = 0,
                       gy: Double = 0,
                       gz: Double = 0,
                       startTime: Double = 0) {
    let dt = 1.0 / sampleRateHz
    let steps = Int((durationSec * sampleRateHz).rounded())
    let freq = spm / 60.0
    for i in 0...steps {
        let t = startTime + Double(i) * dt
        let ax = amplitude * sin(2.0 * .pi * freq * (t - startTime))
        detector.ingest(ErgMotionSample(t: t, ax: ax, ay: 0, az: 0, gx: gx, gy: gy, gz: gz))
    }
}

private func makeInMemoryContainer() throws -> ModelContainer {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                              configurations: config)
}

private func makeSampleSummary(
    uuid: UUID = UUID(),
    startedAt: Date = ergAt(0),
    endedAt: Date = ergAt(600),
    movingSec: Double = 600,
    strokeCount: Int = 600,
    averageSPM: Double? = 60.0,
    maxSPM: Int = 68,
    distanceMeters: Double = 1500,
    distanceSource: ErgDistanceSource = .estimated,
    metersPerStroke: Double = 2.5,
    strokeSource: ErgStrokeSource = .watch,
    averageHeartRate: Int = 148,
    maxHeartRate: Int = 165,
    averagePowerWatts: Double? = nil,
    maxPowerWatts: Int? = nil,
    workoutName: String? = nil,
    decouplingPercent: Double? = nil,
    sensitivity: ErgSensitivity = .medium,
    wrist: ErgWristSide = .left
) -> ErgSessionSummary {
    ErgSessionSummary(
        activityUUID: uuid,
        startedAt: startedAt,
        endedAt: endedAt,
        movingSec: movingSec,
        strokeCount: strokeCount,
        averageSPM: averageSPM,
        maxSPM: maxSPM,
        distanceMeters: distanceMeters,
        distanceSourceRaw: distanceSource.rawValue,
        metersPerStroke: metersPerStroke,
        strokeSourceRaw: strokeSource.rawValue,
        averageHeartRate: averageHeartRate,
        maxHeartRate: maxHeartRate,
        averagePowerWatts: averagePowerWatts,
        maxPowerWatts: maxPowerWatts,
        workoutName: workoutName,
        decouplingPercent: decouplingPercent,
        sensitivityRaw: sensitivity.rawValue,
        wristRaw: wrist.rawValue
    )
}

// MARK: - 1. ErgStrokeDetector & ErgStrokeIntervalTracker

final class ErgStrokeDetectorTests: XCTestCase {

    func test_sineWave_40_60_80_100_SPM_countAndSPMWithinTolerance() throws {
        // 15 秒 50Hz、振幅 0.8g 正弦波於 x 軸：
        // 理論週期數 = spm * 15 / 60 → 40:10、60:15、80:20、100:25；容差 計數 ±1、SPM ±3
        let cases: [(spm: Double, expectedCount: Int)] = [
            (40, 10),
            (60, 15),
            (80, 20),
            (100, 25),
        ]
        for c in cases {
            var detector = ErgStrokeDetector(sensitivity: .medium)
            feedSineX(into: &detector, spm: c.spm, durationSec: 15.0, amplitude: 0.8)
            XCTAssertTrue(abs(detector.strokeCount - c.expectedCount) <= 1,
                          "SPM=\(c.spm) 預期 \(c.expectedCount)±1，實得 \(detector.strokeCount)")
            let reported = try XCTUnwrap(detector.currentSPM(at: 15.0), "SPM=\(c.spm) 應有回報值")
            XCTAssertEqual(reported, c.spm, accuracy: 3.0, "SPM=\(c.spm) 誤差應 ≤ 3")
        }
    }

    func test_asymmetricWaveform_countsAccurately() throws {
        // 模擬拉槳快重（0.3s、+1.0g）、回槳慢輕（0.7s、-0.43g，近似零均值）之 60 SPM 不對稱波形 15 秒
        var detector = ErgStrokeDetector(sensitivity: .medium)
        let dt = 0.02
        for i in 0...750 {
            let t = Double(i) * dt
            let phase = t.truncatingRemainder(dividingBy: 1.0)
            let ax: Double
            if phase < 0.3 {
                ax = 1.0 * sin(.pi * phase / 0.3)
            } else {
                ax = -0.43 * sin(.pi * (phase - 0.3) / 0.7)
            }
            detector.ingest(ErgMotionSample(t: t, ax: ax, ay: 0, az: 0))
        }
        XCTAssertTrue(abs(detector.strokeCount - 15) <= 1, "不對稱波形應計 15±1，實得 \(detector.strokeCount)")
        let spm = try XCTUnwrap(detector.currentSPM(at: 15.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_lcgNoise_plusMinus005g_pureNoiseZeroAndSignalResilient() throws {
        var lcg = DeterministicLCG(seed: 123_456_789)
        var pureMedium = ErgStrokeDetector(sensitivity: .medium)
        var pureHigh = ErgStrokeDetector(sensitivity: .high)
        var noisySignal = ErgStrokeDetector(sensitivity: .medium)

        for i in 0...750 {
            let t = Double(i) * 0.02
            let nx = lcg.nextUnitSigned() * 0.05
            let ny = lcg.nextUnitSigned() * 0.05
            let nz = lcg.nextUnitSigned() * 0.05
            pureMedium.ingest(ErgMotionSample(t: t, ax: nx, ay: ny, az: nz))
            pureHigh.ingest(ErgMotionSample(t: t, ax: nx, ay: ny, az: nz))

            let ax = 0.8 * sin(2.0 * .pi * 1.0 * t) + nx
            noisySignal.ingest(ErgMotionSample(t: t, ax: ax, ay: ny, az: nz))
        }

        XCTAssertEqual(pureMedium.strokeCount, 0, "純 ±0.05g 噪聲（medium）不應誤觸")
        XCTAssertEqual(pureHigh.strokeCount, 0, "純 ±0.05g 噪聲（high）不應誤觸")
        XCTAssertTrue(abs(noisySignal.strokeCount - 15) <= 1, "疊加噪聲後應仍計 15±1，實得 \(noisySignal.strokeCount)")
        let spm = try XCTUnwrap(noisySignal.currentSPM(at: 15.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_stationary_countsZero() {
        var zeroDet = ErgStrokeDetector(sensitivity: .high)
        var dcDet = ErgStrokeDetector(sensitivity: .high)
        for i in 0...750 {
            let t = Double(i) * 0.02
            zeroDet.ingest(ErgMotionSample(t: t, ax: 0, ay: 0, az: 0))
            dcDet.ingest(ErgMotionSample(t: t, ax: 0.25, ay: -0.15, az: 0.1))
        }
        XCTAssertEqual(zeroDet.strokeCount, 0)
        XCTAssertNil(zeroDet.currentSPM(at: 15.0))
        XCTAssertEqual(dcDet.strokeCount, 0)
        XCTAssertNil(dcDet.currentSPM(at: 15.0))
    }

    func test_smallAmplitude_015g_rejectedByMediumAcceptedByHigh() throws {
        // ErgSensitivity 底線：low=0.28g、medium=0.18g、high=0.10g。
        // 0.15g 正弦波經低通（tau=0.06s、1Hz 衰減 ~0.935）峰值約 0.140g，落於 high(0.10) 與 medium(0.18) 之間。
        var lowDet = ErgStrokeDetector(sensitivity: .low)
        var medDet = ErgStrokeDetector(sensitivity: .medium)
        var highDet = ErgStrokeDetector(sensitivity: .high)

        feedSineX(into: &lowDet, spm: 60, durationSec: 15.0, amplitude: 0.15)
        feedSineX(into: &medDet, spm: 60, durationSec: 15.0, amplitude: 0.15)
        feedSineX(into: &highDet, spm: 60, durationSec: 15.0, amplitude: 0.15)

        XCTAssertEqual(lowDet.strokeCount, 0)
        XCTAssertEqual(medDet.strokeCount, 0)
        XCTAssertTrue(abs(highDet.strokeCount - 15) <= 1, "high 應計 15±1，實得 \(highDet.strokeCount)")
        let spm = try XCTUnwrap(highDet.currentSPM(at: 15.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_amplitude008g_belowHighFloor010g_rejectedByAllSensitivities() {
        // 實作之 ErgSensitivity.high.floorThresholdG = 0.10g：0.08g 正弦波低通後約 0.075g < 0.10g，三檔皆不計。
        var medDet = ErgStrokeDetector(sensitivity: .medium)
        var highDet = ErgStrokeDetector(sensitivity: .high)
        feedSineX(into: &medDet, spm: 60, durationSec: 15.0, amplitude: 0.08)
        feedSineX(into: &highDet, spm: 60, durationSec: 15.0, amplitude: 0.08)
        XCTAssertEqual(medDet.strokeCount, 0)
        XCTAssertEqual(highDet.strokeCount, 0)
    }

    func test_suddenAmplitudeDrop_continuesCounting() throws {
        // 前 8 秒 1.5g（慢包絡 ~1.3g，0.35×慢包絡 ~0.45g > 0.4g），後 12 秒驟降至 0.4g；
        // 快包絡（decay 1s）快速下降以 0.6×fastEnvelope 限制門檻，確保驟降後仍持續計槳。
        var detector = ErgStrokeDetector(sensitivity: .medium)
        var countAt8s = 0
        for i in 0...1000 {
            let t = Double(i) * 0.02
            let amp = t < 8.0 ? 1.5 : 0.4
            let ax = amp * sin(2.0 * .pi * 1.0 * t)
            detector.ingest(ErgMotionSample(t: t, ax: ax, ay: 0, az: 0))
            if i == 400 {
                countAt8s = detector.strokeCount
            }
        }
        let deltaAfterDrop = detector.strokeCount - countAt8s
        // 手算模擬：前 8s 計 8 槳，驟降後 12s 計 11 槳（最多漏 1 拍過渡期）
        XCTAssertGreaterThanOrEqual(deltaAfterDrop, 10, "幅度驟降後應持續計槳，實得增量 \(deltaAfterDrop)")
        XCTAssertLessThanOrEqual(deltaAfterDrop, 13)
        let spm = try XCTUnwrap(detector.currentSPM(at: 20.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_mirrorAndDiagonalAxes_consistentCountsAndSPM() throws {
        // 驗證左右手鏡像不變性：x vs -x、(0.8, 0.6, 0) vs (0.8, -0.6, 0)、對角軸 (1,1,1)/√3 vs -(1,1,1)/√3
        let invSqrt3 = (1.0 / 3.0).squareRoot()
        let axes: [(name: String, dir: (Double, Double, Double))] = [
            ("x", (1, 0, 0)),
            ("-x", (-1, 0, 0)),
            ("xy", (0.8, 0.6, 0)),
            ("x,-y", (0.8, -0.6, 0)),
            ("diag", (invSqrt3, invSqrt3, invSqrt3)),
            ("-diag", (-invSqrt3, -invSqrt3, -invSqrt3)),
        ]

        var counts: [Int] = []
        for item in axes {
            var d = ErgStrokeDetector(sensitivity: .medium)
            for i in 0...750 {
                let t = Double(i) * 0.02
                let s = 0.8 * sin(2.0 * .pi * 1.0 * t)
                d.ingest(ErgMotionSample(t: t,
                                         ax: s * item.dir.0,
                                         ay: s * item.dir.1,
                                         az: s * item.dir.2))
            }
            counts.append(d.strokeCount)
            let spm = try XCTUnwrap(d.currentSPM(at: 15.0), "\(item.name) 應有 SPM")
            XCTAssertEqual(spm, 60.0, accuracy: 3.0, "\(item.name) SPM 誤差過大")
        }

        // 所有方向與鏡像結果完全一致
        let baseline = try XCTUnwrap(counts.first)
        XCTAssertTrue(abs(baseline - 15) <= 1)
        for c in counts {
            XCTAssertEqual(c, baseline, "鏡像或對角軸應產生一致計數")
        }
    }

    func test_150SPM_neverReportsAbove120() {
        // 150 SPM（週期 0.4s < minIntervalSec 0.5s）：部分觸發遭間隔過濾，絕不回報超過 120 SPM
        var detector = ErgStrokeDetector(sensitivity: .medium)
        let freq = 150.0 / 60.0
        for i in 0...750 {
            let t = Double(i) * 0.02
            let ax = 0.8 * sin(2.0 * .pi * freq * t)
            detector.ingest(ErgMotionSample(t: t, ax: ax, ay: 0, az: 0))
            if let spm = detector.currentSPM(at: t) {
                XCTAssertLessThanOrEqual(spm, 120.0, "150 SPM 輸入不應回報超過 120 SPM")
            }
        }
        XCTAssertGreaterThan(detector.strokeCount, 0)
    }

    func test_20SPM_countsStrokesButSPMIsNil() {
        // 20 SPM（週期 3.0s > maxIntervalSec 2.0s）：照計槳數（30 秒約 10 槳），但 SPM 為 nil
        var detector = ErgStrokeDetector(sensitivity: .medium)
        feedSineX(into: &detector, spm: 20.0, durationSec: 30.0, amplitude: 0.8)
        XCTAssertTrue(abs(detector.strokeCount - 10) <= 1, "20 SPM 30 秒應計 10±1，實得 \(detector.strokeCount)")
        XCTAssertNil(detector.currentSPM(at: 30.0))
    }

    func test_stopPaddling_spmExpiresToNil() throws {
        // 60 SPM 划 10 秒（最後一槳約在 t=9.6s），停划後超過 max(2.5, 1.8*1.0)=2.5s 即過期為 nil
        var detector = ErgStrokeDetector(sensitivity: .medium)
        feedSineX(into: &detector, spm: 60.0, durationSec: 10.0, amplitude: 0.8)
        let lastT = try XCTUnwrap(detector.lastStrokeTime)
        XCTAssertNotNil(detector.currentSPM(at: lastT + 2.4))
        XCTAssertNil(detector.currentSPM(at: lastT + 2.6))
    }

    func test_nonFiniteAndBackwardsTimestamps_ignoredWithoutCorruptingState() throws {
        var detector = ErgStrokeDetector(sensitivity: .medium)
        // 先建立正常基準
        feedSineX(into: &detector, spm: 60.0, durationSec: 5.0, amplitude: 0.8)
        let countAt5s = detector.strokeCount
        XCTAssertGreaterThanOrEqual(countAt5s, 4)

        // 注入 NaN / Infinity / 重複時間戳 / 倒退時間戳：一律忽略回傳 false
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: .nan, ax: 1, ay: 0, az: 0)))
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: 5.02, ax: .infinity, ay: 0, az: 0)))
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: 5.02, ax: 0, ay: -.infinity, az: 0)))
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: 5.02, ax: 0, ay: 0, az: 0, gx: .nan)))
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: 5.0, ax: 1.0, ay: 0, az: 0)))
        XCTAssertFalse(detector.ingest(ErgMotionSample(t: 4.5, ax: -1.0, ay: 0, az: 0)))
        XCTAssertEqual(detector.strokeCount, countAt5s)

        // 後續正常訊號（t=5.02...15.0）應無縫接續
        for i in 251...750 {
            let t = Double(i) * 0.02
            let ax = 0.8 * sin(2.0 * .pi * 1.0 * t)
            detector.ingest(ErgMotionSample(t: t, ax: ax, ay: 0, az: 0))
        }
        XCTAssertTrue(abs(detector.strokeCount - 15) <= 1)
        let spm = try XCTUnwrap(detector.currentSPM(at: 15.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_gyroZero_countsStrokes_lowGyroSmallAmplitude_suppressed() {
        // 振幅 0.30g（大於 medium 底線 0.18g，但小於 2.5 × 0.18 = 0.45g）：
        // 1) gyro 全 0（無陀螺儀資料）→ 不啟用靜止抑制，正常計槳（15±1）
        // 2) gyro = 0.02 rad/s（< 0.15 rad/s）+ 小幅度 → 視為桌上震動靜止，計 0 槳
        // 3) gyro = 1.0 rad/s（≥ 0.15 rad/s）+ 小幅度 → 正常計槳（15±1）
        var noGyro = ErgStrokeDetector(sensitivity: .medium)
        var lowGyro = ErgStrokeDetector(sensitivity: .medium)
        var activeGyro = ErgStrokeDetector(sensitivity: .medium)

        feedSineX(into: &noGyro, spm: 60.0, durationSec: 15.0, amplitude: 0.30, gx: 0, gy: 0, gz: 0)
        feedSineX(into: &lowGyro, spm: 60.0, durationSec: 15.0, amplitude: 0.30, gx: 0.02, gy: 0, gz: 0)
        feedSineX(into: &activeGyro, spm: 60.0, durationSec: 15.0, amplitude: 0.30, gx: 1.0, gy: 0, gz: 0)

        XCTAssertTrue(abs(noGyro.strokeCount - 15) <= 1, "gyro 全 0 應計 15±1，實得 \(noGyro.strokeCount)")
        XCTAssertEqual(lowGyro.strokeCount, 0, "極低 gyro + 小幅度應判定靜止計 0")
        XCTAssertTrue(abs(activeGyro.strokeCount - 15) <= 1, "活躍 gyro 應計 15±1，實得 \(activeGyro.strokeCount)")
    }

    func test_lowGyroLargeAmplitude_countsStrokesNormally() throws {
        // 低 gyro（0.05 rad/s < 0.15 rad/s）但大幅度真划槳（0.8g）：
        // 以包絡 max(mag, fastEnvelope) 判斷靜止，訊號過零時不應解除武裝，仍正常計槳（15±1）與回報 60±3 SPM。
        var detector = ErgStrokeDetector(sensitivity: .medium)
        feedSineX(into: &detector, spm: 60.0, durationSec: 15.0, amplitude: 0.8, gx: 0.05, gy: 0, gz: 0)
        XCTAssertTrue(abs(detector.strokeCount - 15) <= 1,
                      "低 gyro 大幅度真划槳應計 15±1，實得 \(detector.strokeCount)")
        let spm = try XCTUnwrap(detector.currentSPM(at: 15.0))
        XCTAssertEqual(spm, 60.0, accuracy: 3.0)
    }

    func test_sensorGapOver05s_rearmsFiltersPreservingCount() {
        var detector = ErgStrokeDetector(sensitivity: .medium)
        feedSineX(into: &detector, spm: 60.0, durationSec: 6.0, amplitude: 0.8, startTime: 0)
        let beforeGap = detector.strokeCount
        XCTAssertGreaterThanOrEqual(beforeGap, 5)

        // 空窗 2.0 秒（> maxSampleGapSec 0.5s），再續划 6 秒
        feedSineX(into: &detector, spm: 60.0, durationSec: 6.0, amplitude: 0.8, startTime: 8.0)
        XCTAssertGreaterThanOrEqual(detector.strokeCount - beforeGap, 5)
    }

    func test_rearmAndReset_behavior() {
        var detector = ErgStrokeDetector(sensitivity: .medium)
        feedSineX(into: &detector, spm: 60.0, durationSec: 5.0, amplitude: 0.8)
        let savedCount = detector.strokeCount
        XCTAssertGreaterThan(savedCount, 0)
        XCTAssertNotNil(detector.axis)

        detector.rearm()
        XCTAssertEqual(detector.strokeCount, savedCount)
        XCTAssertNotNil(detector.axis)

        detector.reset()
        XCTAssertEqual(detector.strokeCount, 0)
        XCTAssertNil(detector.axis)
        XCTAssertNil(detector.lastStrokeTime)
    }

    func test_intervalTracker_minIntervalMedianWindowAndPauseReset() throws {
        var tracker = ErgStrokeIntervalTracker()
        XCTAssertTrue(tracker.register(at: 0.0))
        XCTAssertNil(tracker.currentSPM(at: 0.0))
        // < 0.5s 拒絕
        XCTAssertFalse(tracker.register(at: 0.49))
        XCTAssertEqual(tracker.count, 1)
        // 合法間隔：[1.0, 0.8, 1.2, 1.0] → 排序 [0.8, 1.0, 1.0, 1.2] → 中位數 1.0 → 60 SPM
        XCTAssertTrue(tracker.register(at: 1.0))
        XCTAssertTrue(tracker.register(at: 1.8))
        XCTAssertTrue(tracker.register(at: 3.0))
        XCTAssertTrue(tracker.register(at: 4.0))
        XCTAssertEqual(tracker.count, 5)
        let spm = try XCTUnwrap(tracker.currentSPM(at: 4.0))
        XCTAssertEqual(spm, 60.0, accuracy: 1e-9)

        // 停頓 > 2.0s：照計槳數但清空舊間隔 → SPM 回 nil
        XCTAssertTrue(tracker.register(at: 7.0))
        XCTAssertEqual(tracker.count, 6)
        XCTAssertNil(tracker.currentSPM(at: 7.0))

        // 停頓後再划一槳（間隔 1.5s → 40 SPM），過期門檻 max(2.5, 1.8 * 1.5) = 2.7s
        XCTAssertTrue(tracker.register(at: 8.5))
        let spmAfter = try XCTUnwrap(tracker.currentSPM(at: 8.5 + 2.6))
        XCTAssertEqual(spmAfter, 40.0, accuracy: 1e-9)
        XCTAssertNil(tracker.currentSPM(at: 8.5 + 2.8))
    }

    func test_sensitivity_floorThresholdsAndDisplayNames() {
        XCTAssertEqual(ErgSensitivity.low.displayName, "低")
        XCTAssertEqual(ErgSensitivity.medium.displayName, "中")
        XCTAssertEqual(ErgSensitivity.high.displayName, "高")
        XCTAssertGreaterThan(ErgSensitivity.low.floorThresholdG, ErgSensitivity.medium.floorThresholdG)
        XCTAssertGreaterThan(ErgSensitivity.medium.floorThresholdG, ErgSensitivity.high.floorThresholdG)
    }
}

// MARK: - 2. ErgMetronomeEngine

final class ErgMetronomeTests: XCTestCase {

    func test_metronome_firstBeatAtStartPlusInterval_andNoDrift() throws {
        var m = ErgMetronomeEngine()
        m.start(at: 10.0, spm: 60) // interval = 1.0s，首拍在 11.0
        XCTAssertTrue(m.isRunning)
        let next1 = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(next1, 11.0, accuracy: 1e-9)

        // 剛開始與首拍前皆不響
        XCTAssertFalse(m.beatsDue(upTo: 10.0).shouldBeep)
        XCTAssertFalse(m.beatsDue(upTo: 10.99).shouldBeep)

        // 模擬 tick 抖動（11.04、12.03、13.02）：每拍按絕對拍序計，不累積漂移
        let b1 = m.beatsDue(upTo: 11.04)
        XCTAssertTrue(b1.shouldBeep)
        XCTAssertEqual(b1.beatIndex, 1)
        let next2 = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(next2, 12.0, accuracy: 1e-9, "抖動不應把下一拍往後推")

        XCTAssertFalse(m.beatsDue(upTo: 11.99).shouldBeep)
        let b2 = m.beatsDue(upTo: 12.03)
        XCTAssertTrue(b2.shouldBeep)
        XCTAssertEqual(b2.beatIndex, 2)

        let b3 = m.beatsDue(upTo: 13.0)
        XCTAssertTrue(b3.shouldBeep)
        XCTAssertEqual(b3.beatIndex, 3)
    }

    func test_metronome_pauseAndResume_reanchorsAndSkipsPausedBeats() throws {
        var m = ErgMetronomeEngine()
        m.start(at: 0.0, spm: 60)
        XCTAssertEqual(m.beatsDue(upTo: 1.0).beatIndex, 1)
        XCTAssertEqual(m.beatsDue(upTo: 2.0).beatIndex, 2)

        m.pause()
        XCTAssertFalse(m.isRunning)
        XCTAssertNil(m.nextBeatTime)
        XCTAssertFalse(m.beatsDue(upTo: 5.0).shouldBeep)

        // 暫停 8 秒後恢復：於 t=10.0 重錨，不補發暫停期間漏拍，下一拍在 11.0（拍序 3）
        m.resume(at: 10.0)
        XCTAssertTrue(m.isRunning)
        let nextAfterResume = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(nextAfterResume, 11.0, accuracy: 1e-9)
        XCTAssertFalse(m.beatsDue(upTo: 10.9).shouldBeep)

        let b3 = m.beatsDue(upTo: 11.0)
        XCTAssertTrue(b3.shouldBeep)
        XCTAssertEqual(b3.beatIndex, 3)
    }

    func test_metronome_setSPMWhileRunning_takesEffectNextBeatWithoutJump() throws {
        var m = ErgMetronomeEngine()
        m.start(at: 0.0, spm: 60) // interval 1.0s
        let b1 = m.beatsDue(upTo: 1.0)
        XCTAssertTrue(b1.shouldBeep)
        XCTAssertEqual(b1.beatIndex, 1)

        // 於 t=1.2 改為 120 SPM（interval 0.5s）：以 1.2 重錨，不跳拍，下一拍為 1.7
        m.setSPM(120, at: 1.2)
        XCTAssertEqual(m.spm, 120)
        let nextAfterChange = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(nextAfterChange, 1.7, accuracy: 1e-9)
        XCTAssertFalse(m.beatsDue(upTo: 1.2).shouldBeep)
        XCTAssertFalse(m.beatsDue(upTo: 1.69).shouldBeep)

        let b2 = m.beatsDue(upTo: 1.7)
        XCTAssertTrue(b2.shouldBeep)
        XCTAssertEqual(b2.beatIndex, 2)

        // 設為相同 SPM 不重錨，保留既有相位（下一拍維持 2.2）
        m.setSPM(120, at: 1.9)
        let nextUnchanged = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(nextUnchanged, 2.2, accuracy: 1e-9)
    }

    func test_metronome_fallingBehindMultipleBeats_emitsOnlyLatestBeatOnce() throws {
        var m = ErgMetronomeEngine()
        m.start(at: 0.0, spm: 60) // 拍點 1, 2, 3, 4...

        // 系統卡頓直接跳至 t=3.5：只播最新第 3 拍一次，不連珠砲補響 1、2 拍
        let catchUp = m.beatsDue(upTo: 3.5)
        XCTAssertTrue(catchUp.shouldBeep)
        XCTAssertEqual(catchUp.beatIndex, 3)

        // 同拍內再查不重複響
        let again = m.beatsDue(upTo: 3.6)
        XCTAssertFalse(again.shouldBeep)
        XCTAssertEqual(again.beatIndex, 3)

        let next = try XCTUnwrap(m.nextBeatTime)
        XCTAssertEqual(next, 4.0, accuracy: 1e-9)
        let b4 = m.beatsDue(upTo: 4.0)
        XCTAssertTrue(b4.shouldBeep)
        XCTAssertEqual(b4.beatIndex, 4)
    }

    func test_metronome_stop_resetsStateAndIndex() {
        var m = ErgMetronomeEngine()
        m.start(at: 0.0, spm: 60)
        _ = m.beatsDue(upTo: 2.0)

        m.stop()
        XCTAssertFalse(m.isRunning)
        XCTAssertNil(m.nextBeatTime)
        XCTAssertFalse(m.beatsDue(upTo: 5.0).shouldBeep)

        m.start(at: 10.0, spm: 60)
        let b1 = m.beatsDue(upTo: 11.0)
        XCTAssertTrue(b1.shouldBeep)
        XCTAssertEqual(b1.beatIndex, 1)
    }

    func test_metronome_clampsSPMToValidRange() {
        var m = ErgMetronomeEngine()
        m.start(at: 0.0, spm: 10)
        XCTAssertEqual(m.spm, 30)
        m.setSPM(250, at: 1.0)
        XCTAssertEqual(m.spm, 120)
    }
}

// MARK: - 3. ErgDistanceTracker

final class ErgDistanceTrackerTests: XCTestCase {

    func test_distance_estimatedFromStrokes() {
        var t = ErgDistanceTracker(metersPerStroke: 2.5)
        XCTAssertEqual(t.source, .estimated)
        XCTAssertTrue(t.source.isEstimated)
        XCTAssertEqual(t.distanceMeters, 0, accuracy: 1e-9)

        t.updateStrokes(10)
        XCTAssertEqual(t.distanceMeters, 25.0, accuracy: 1e-9)

        // 負值或倒退槳數忽略
        t.updateStrokes(-3)
        t.updateStrokes(8)
        XCTAssertEqual(t.distanceMeters, 25.0, accuracy: 1e-9)
    }

    func test_distance_manualCorrection_anchorsAndContinuesEstimating() {
        var t = ErgDistanceTracker(metersPerStroke: 2.5)
        t.updateStrokes(10) // 25m
        t.setManualDistance(100.0, atStrokes: 10)
        XCTAssertEqual(t.source, .manualCorrected)
        XCTAssertTrue(t.source.isEstimated)
        XCTAssertEqual(t.distanceMeters, 100.0, accuracy: 1e-9)

        // 再划 4 槳（總計 14 槳）：100 + 4 * 2.5 = 110m
        t.updateStrokes(14)
        XCTAssertEqual(t.distanceMeters, 110.0, accuracy: 1e-9)
    }

    func test_distance_changeMetersPerStroke_noJumpAndAffectsFutureOnly() {
        var t = ErgDistanceTracker(metersPerStroke: 2.5)
        t.updateStrokes(10) // 25m
        XCTAssertEqual(t.distanceMeters, 25.0, accuracy: 1e-9)

        // 改每槳距離為 4.0m：當下不跳變，仍為 25m
        t.setMetersPerStroke(4.0)
        XCTAssertEqual(t.metersPerStroke, 4.0, accuracy: 1e-9)
        XCTAssertEqual(t.distanceMeters, 25.0, accuracy: 1e-9)

        // 後續增量 5 槳按新係數 4.0m 計算：25 + 5 * 4.0 = 45m
        t.updateStrokes(15)
        XCTAssertEqual(t.distanceMeters, 45.0, accuracy: 1e-9)
    }

    func test_distance_ftms_firstValueSetsOffset_monotonicOnlyAndOverridesEstimated() {
        var t = ErgDistanceTracker(metersPerStroke: 2.5)
        t.updateStrokes(10) // 估算 25m

        // FTMS 首筆讀數 500m 作為起點 offset → 本場 FTMS 距離從 0 起算，來源切為 .ftms
        t.ingestFTMSDistance(500.0)
        XCTAssertEqual(t.source, .ftms)
        XCTAssertFalse(t.source.isEstimated)
        XCTAssertEqual(t.distanceMeters, 0.0, accuracy: 1e-9)

        t.ingestFTMSDistance(550.0)
        XCTAssertEqual(t.distanceMeters, 50.0, accuracy: 1e-9)

        // 倒退讀數忽略
        t.ingestFTMSDistance(520.0)
        XCTAssertEqual(t.distanceMeters, 50.0, accuracy: 1e-9)

        t.ingestFTMSDistance(625.0)
        XCTAssertEqual(t.distanceMeters, 125.0, accuracy: 1e-9)

        // FTMS 優先時，槳數更新不覆蓋 FTMS 距離
        t.updateStrokes(100)
        XCTAssertEqual(t.distanceMeters, 125.0, accuracy: 1e-9)
        XCTAssertEqual(t.source, .ftms)
    }

    func test_distance_nonFiniteAndNegativeInputs_ignored() {
        var t = ErgDistanceTracker(metersPerStroke: .nan)
        XCTAssertEqual(t.metersPerStroke, ErgPreferences.defaultMetersPerStroke, accuracy: 1e-9)

        t.updateStrokes(4) // 10m
        t.setMetersPerStroke(.infinity)
        XCTAssertEqual(t.metersPerStroke, ErgPreferences.defaultMetersPerStroke, accuracy: 1e-9)
        t.setManualDistance(-50, atStrokes: 4)
        t.setManualDistance(.nan, atStrokes: 4)
        XCTAssertEqual(t.distanceMeters, 10.0, accuracy: 1e-9)
        XCTAssertEqual(t.source, .estimated)

        t.ingestFTMSDistance(-10)
        t.ingestFTMSDistance(.infinity)
        XCTAssertEqual(t.source, .estimated)
        XCTAssertEqual(t.distanceMeters, 10.0, accuracy: 1e-9)
    }

    func test_distanceSource_labelsAndIsEstimated() {
        XCTAssertEqual(ErgDistanceSource.estimated.label, "估算")
        XCTAssertTrue(ErgDistanceSource.estimated.isEstimated)
        XCTAssertEqual(ErgDistanceSource.manualCorrected.label, "手動校正＋估算")
        XCTAssertTrue(ErgDistanceSource.manualCorrected.isEstimated)
        XCTAssertEqual(ErgDistanceSource.ftms.label, "測功儀（FTMS）")
        XCTAssertFalse(ErgDistanceSource.ftms.isEstimated)
    }

    func test_distance_reanchor_preservesDistanceAndAllowsLowerStrokeCount() {
        var t = ErgDistanceTracker(metersPerStroke: 2.5)
        t.updateStrokes(50) // 125m
        XCTAssertEqual(t.distanceMeters, 125.0, accuracy: 1e-9)

        // 切換來源時重錨至較小計數基準：保留既有距離，後續新來源增量正常推進
        t.reanchor(atStrokes: 0)
        XCTAssertEqual(t.distanceMeters, 125.0, accuracy: 1e-9)
        XCTAssertEqual(t.source, .estimated)
        t.updateStrokes(1)
        XCTAssertEqual(t.distanceMeters, 127.5, accuracy: 1e-9)
        t.updateStrokes(3)
        XCTAssertEqual(t.distanceMeters, 132.5, accuracy: 1e-9)

        // 手動校正狀態重錨後維持 .manualCorrected 且距離接續累計
        t.setManualDistance(200.0, atStrokes: 3)
        t.reanchor(atStrokes: 0)
        XCTAssertEqual(t.source, .manualCorrected)
        XCTAssertEqual(t.distanceMeters, 200.0, accuracy: 1e-9)
        t.updateStrokes(2)
        XCTAssertEqual(t.distanceMeters, 205.0, accuracy: 1e-9)

        // FTMS 來源優先時 reanchor 不覆蓋 FTMS 距離
        t.ingestFTMSDistance(500.0)
        t.ingestFTMSDistance(540.0)
        t.reanchor(atStrokes: 0)
        t.updateStrokes(10)
        XCTAssertEqual(t.source, .ftms)
        XCTAssertEqual(t.distanceMeters, 40.0, accuracy: 1e-9)
    }
}

// MARK: - 4. ManualStrokeTracker & ErgStrokeSourceArbiter

final class ErgManualAndArbiterTests: XCTestCase {

    func test_manualStrokeTracker_tapsMinIntervalAndExpiry() throws {
        var tracker = ManualStrokeTracker()
        XCTAssertTrue(tracker.tap(at: 0.0))
        XCTAssertFalse(tracker.tap(at: 0.3), "小於 0.5 秒應忽略")
        XCTAssertTrue(tracker.tap(at: 1.0))
        XCTAssertTrue(tracker.tap(at: 2.0))
        XCTAssertEqual(tracker.count, 3)

        let spm = try XCTUnwrap(tracker.spm(at: 2.0))
        XCTAssertEqual(spm, 60.0, accuracy: 1e-9)
        // 停按超過 2.5s 後 SPM 過期為 nil
        XCTAssertNil(tracker.spm(at: 4.6))
    }

    func test_arbiter_priority_ftmsOverWatchOverManual() throws {
        var arbiter = ErgStrokeSourceArbiter()
        arbiter.ingest(source: .manual, count: 10, spm: 55, at: 10.0)
        XCTAssertEqual(arbiter.activeSource(at: 10.0), .manual)
        XCTAssertEqual(arbiter.displayCount(at: 10.0), 10)

        arbiter.ingest(source: .watch, count: 12, spm: 62, at: 10.5)
        XCTAssertEqual(arbiter.activeSource(at: 11.0), .watch)
        XCTAssertEqual(arbiter.displayCount(at: 11.0), 12)
        XCTAssertEqual(try XCTUnwrap(arbiter.displaySPM(at: 11.0)), 62, accuracy: 1e-9)

        // 手錶新鮮時手動點按不覆蓋顯示
        arbiter.ingest(source: .manual, count: 11, spm: 58, at: 11.5)
        XCTAssertEqual(arbiter.activeSource(at: 11.5), .watch)
        XCTAssertEqual(arbiter.displayCount(at: 11.5), 12)

        // FTMS 最高優先
        arbiter.ingest(source: .ftms, count: 15, spm: 66, at: 12.0)
        XCTAssertEqual(arbiter.activeSource(at: 12.0), .ftms)
        XCTAssertEqual(arbiter.displayCount(at: 12.0), 15)
        XCTAssertEqual(try XCTUnwrap(arbiter.displaySPM(at: 12.0)), 66, accuracy: 1e-9)
    }

    func test_arbiter_ftmsExpiresAfter5s_fallsBackToWatch() throws {
        var arbiter = ErgStrokeSourceArbiter()
        arbiter.ingest(source: .ftms, count: 20, spm: 70, at: 0.0)
        arbiter.ingest(source: .watch, count: 18, spm: 68, at: 3.0)

        // t=5.0：FTMS 恰好 5 秒仍有效
        XCTAssertEqual(arbiter.activeSource(at: 5.0), .ftms)
        XCTAssertEqual(arbiter.displayCount(at: 5.0), 20)

        // t=5.1：FTMS 超過 5 秒失效，退回仍新鮮的 watch（age 2.1s）
        XCTAssertEqual(arbiter.activeSource(at: 5.1), .watch)
        XCTAssertEqual(arbiter.displayCount(at: 5.1), 18)
        XCTAssertEqual(try XCTUnwrap(arbiter.displaySPM(at: 5.1)), 68, accuracy: 1e-9)
    }

    func test_arbiter_watchExpiresAfter5s_fallsBackToManual() {
        var arbiter = ErgStrokeSourceArbiter()
        arbiter.ingest(source: .manual, count: 5, spm: 60, at: 0.0)
        arbiter.ingest(source: .watch, count: 8, spm: 64, at: 0.0)

        // t=6.0：watch 逾時，退回永遠可用的 manual；但 SPM 亦超過 5s 故回 nil
        XCTAssertEqual(arbiter.activeSource(at: 6.0), .manual)
        XCTAssertEqual(arbiter.displayCount(at: 6.0), 5)
        XCTAssertNil(arbiter.displaySPM(at: 6.0))
    }

    func test_arbiter_sensorStaleWithNoManual_retainsDisplayCountButNilSPM() {
        var arbiter = ErgStrokeSourceArbiter()
        arbiter.ingest(source: .watch, count: 24, spm: 72, at: 0.0)

        // 逾時且無手動來源：activeSource 與 displaySPM 為 nil，displayCount 保留最後已知值不歸零
        XCTAssertNil(arbiter.activeSource(at: 6.0))
        XCTAssertNil(arbiter.displaySPM(at: 6.0))
        XCTAssertEqual(arbiter.displayCount(at: 6.0), 24)
        XCTAssertEqual(arbiter.resolvedSource(at: 6.0), .watch)
    }

    func test_arbiter_ignoresBackwardsTimestampAndSanitizesSPM() {
        var arbiter = ErgStrokeSourceArbiter()
        arbiter.ingest(source: .watch, count: 10, spm: 70, at: 5.0)
        // 時間倒退忽略
        arbiter.ingest(source: .watch, count: 99, spm: 80, at: 4.0)
        XCTAssertEqual(arbiter.displayCount(at: 5.0), 10)

        // 非法 SPM（>150 / NaN）消毒為 nil；負 count 夾至 0
        arbiter.ingest(source: .watch, count: -3, spm: 200, at: 6.0)
        XCTAssertEqual(arbiter.displayCount(at: 6.0), 0)
        XCTAssertNil(arbiter.displaySPM(at: 6.0))

        // refreshSPM 同步手動過期狀態而不變動 lastUpdate
        arbiter.ingest(source: .manual, count: 4, spm: 60, at: 7.0)
        arbiter.refreshSPM(for: .manual, spm: nil)
        XCTAssertNil(arbiter.reading(for: .manual)?.spm)
        XCTAssertEqual(arbiter.reading(for: .manual)?.lastUpdate, 7.0)
    }
}

// MARK: - 5. ErgWatchProtocol & ErgWatchUpdateGate

final class ErgWatchProtocolTests: XCTestCase {

    func test_wristSide_displayNamesAndCodable() throws {
        XCTAssertEqual(ErgWristSide.left.displayName, "左手")
        XCTAssertEqual(ErgWristSide.right.displayName, "右手")
        let encoded = try JSONEncoder().encode(ErgWristSide.right)
        let decoded = try JSONDecoder().decode(ErgWristSide.self, from: encoded)
        XCTAssertEqual(decoded, .right)
    }

    func test_commandMessage_allKindsRoundTripThroughDictionary() throws {
        let sid = UUID()
        let t = ergAt(100)
        let commands: [ErgWatchCommandMessage] = [
            .start(sessionID: sid, sensitivity: .high, wrist: .right, sentAt: t),
            .pause(sessionID: sid, sentAt: t),
            .resume(sessionID: sid, sentAt: t),
            .stop(sessionID: sid, sentAt: t),
            .setSensitivity(.low, sessionID: sid, sentAt: t),
            .setWrist(.left, sessionID: nil, sentAt: t),
        ]

        for cmd in commands {
            let dict = cmd.dictionary()
            XCTAssertNotNil(dict[ErgWatchProtocol.payloadKey] as? Data)
            let decoded = try XCTUnwrap(ErgWatchCommandMessage(dictionary: dict))
            XCTAssertEqual(decoded.kind, cmd.kind)
            XCTAssertEqual(decoded.commandKind, cmd.commandKind)
            XCTAssertEqual(decoded.sessionID, cmd.sessionID)
            XCTAssertEqual(decoded.sensitivity, cmd.sensitivity)
            XCTAssertEqual(decoded.wrist, cmd.wrist)
            XCTAssertEqual(decoded.sentAt.timeIntervalSinceReferenceDate,
                           cmd.sentAt.timeIntervalSinceReferenceDate,
                           accuracy: 1e-6)
        }
    }

    func test_commandMessage_invalidKindOrMissingPayload_returnsNil_invalidEnumsSanitized() throws {
        XCTAssertNil(ErgWatchCommandMessage(dictionary: [:]))
        XCTAssertNil(ErgWatchCommandMessage(dictionary: [ErgWatchProtocol.payloadKey: "not-data"]))

        // 未知 kind 解碼失敗回 nil
        let badKind = ErgWatchCommandMessage(kind: "unknownKind", sentAt: ergAt(0))
        let badData = try JSONEncoder().encode(badKind)
        XCTAssertNil(ErgWatchCommandMessage(dictionary: [ErgWatchProtocol.payloadKey: badData]))

        // 合法 kind 但無效 sensitivityRaw / wristRaw → 解碼後消毒為 nil
        let dirtyEnum = ErgWatchCommandMessage(kind: "start",
                                               sessionID: UUID(),
                                               sensitivityRaw: "turbo",
                                               wristRaw: "middle",
                                               sentAt: ergAt(0))
        let dirtyData = try JSONEncoder().encode(dirtyEnum)
        let decoded = try XCTUnwrap(ErgWatchCommandMessage(dictionary: [ErgWatchProtocol.payloadKey: dirtyData]))
        XCTAssertEqual(decoded.commandKind, .start)
        XCTAssertNil(decoded.sensitivityRaw)
        XCTAssertNil(decoded.wristRaw)
    }

    func test_updateMessage_roundTripThroughDictionary() throws {
        let sid = UUID()
        let msg = ErgWatchUpdateMessage(
            sessionID: sid,
            strokeCount: 42,
            spm: 68.5,
            heartRateBpm: 152,
            elapsedSec: 38.25,
            isRunning: true,
            sentAt: ergAt(50)
        )
        let dict = msg.dictionary()
        let decoded = try XCTUnwrap(ErgWatchUpdateMessage(dictionary: dict))
        XCTAssertEqual(decoded.sessionID, sid)
        XCTAssertEqual(decoded.strokeCount, 42)
        XCTAssertEqual(try XCTUnwrap(decoded.spm), 68.5, accuracy: 1e-9)
        XCTAssertEqual(decoded.heartRateBpm, 152)
        XCTAssertEqual(decoded.elapsedSec, 38.25, accuracy: 1e-9)
        XCTAssertTrue(decoded.isRunning)
    }

    func test_updateMessage_sanitization_clampsAndNullifiesInvalidValues() throws {
        let sid = UUID()
        // NaN / Infinity / 負數 / 超出界線
        let dirty = ErgWatchUpdateMessage(
            sessionID: sid,
            strokeCount: -7,
            spm: .nan,
            heartRateBpm: 0,
            elapsedSec: -12.0,
            isRunning: true,
            sentAt: ergAt(10)
        )
        let clean = dirty.sanitized()
        XCTAssertEqual(clean.strokeCount, 0)
        XCTAssertNil(clean.spm)
        XCTAssertNil(clean.heartRateBpm)
        XCTAssertEqual(clean.elapsedSec, 0, accuracy: 1e-9)

        // 經 dictionary() 編解碼（即使含 NaN 也不會 JSONEncoder 失敗）
        let fromDict = try XCTUnwrap(ErgWatchUpdateMessage(dictionary: dirty.dictionary()))
        XCTAssertEqual(fromDict.strokeCount, 0)
        XCTAssertNil(fromDict.spm)
        XCTAssertNil(fromDict.heartRateBpm)
        XCTAssertEqual(fromDict.elapsedSec, 0, accuracy: 1e-9)

        // 上下界驗證：spm 0 / 150 合法，-0.1 / 150.1 / .infinity 消毒為 nil；hr 1 / 250 合法，251 消毒為 nil
        let rawOverRange = ErgWatchUpdateMessage(
            sessionID: sid, strokeCount: -1, spm: 150.1, heartRateBpm: 251,
            elapsedSec: -0.5, isRunning: false, sentAt: ergAt(10)
        )
        let rawData = try JSONEncoder().encode(rawOverRange)
        let decodedOver = try XCTUnwrap(ErgWatchUpdateMessage(dictionary: [ErgWatchProtocol.payloadKey: rawData]))
        XCTAssertEqual(decodedOver.strokeCount, 0)
        XCTAssertNil(decodedOver.spm)
        XCTAssertNil(decodedOver.heartRateBpm)
        XCTAssertEqual(decodedOver.elapsedSec, 0, accuracy: 1e-9)

        let boundary = ErgWatchUpdateMessage(
            sessionID: sid, strokeCount: 0, spm: 150.0, heartRateBpm: 250,
            elapsedSec: 0, isRunning: true, sentAt: ergAt(10)
        ).sanitized()
        XCTAssertEqual(boundary.spm, 150.0)
        XCTAssertEqual(boundary.heartRateBpm, 250)

        let lowerBoundary = ErgWatchUpdateMessage(
            sessionID: sid, strokeCount: 0, spm: 0.0, heartRateBpm: 1,
            elapsedSec: 0, isRunning: true, sentAt: ergAt(10)
        ).sanitized()
        XCTAssertEqual(lowerBoundary.spm, 0.0)
        XCTAssertEqual(lowerBoundary.heartRateBpm, 1)
    }

    func test_updateGate_acceptsMonotonicSameSession_andRejectsStaleCount() {
        var gate = ErgWatchUpdateGate()
        let sid = UUID()

        let u1 = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 5, spm: 60, elapsedSec: 5, isRunning: true)
        let u2 = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 5, spm: 60, elapsedSec: 6, isRunning: true)
        let u3 = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 10, spm: 65, elapsedSec: 10, isRunning: true)
        let stale = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 9, spm: 64, elapsedSec: 9, isRunning: true)

        XCTAssertEqual(gate.evaluate(u1, activeSessionID: sid), .accepted)
        XCTAssertEqual(gate.evaluate(u2, activeSessionID: sid), .accepted, "相同槳數（例如純心率更新）應接受")
        XCTAssertEqual(gate.evaluate(u3, activeSessionID: sid), .accepted)
        XCTAssertEqual(gate.evaluate(stale, activeSessionID: sid), .staleCount)
        XCTAssertFalse(gate.accept(stale, activeSessionID: sid))
        XCTAssertEqual(gate.lastAcceptedStrokeCount, 10)
    }

    func test_updateGate_nilActiveSession_rejectsAndRecordsForeignRunningSession() {
        var gate = ErgWatchUpdateGate()
        let watchSID = UUID()

        let running = ErgWatchUpdateMessage(sessionID: watchSID, strokeCount: 3, spm: 60, elapsedSec: 3, isRunning: true)
        XCTAssertEqual(gate.evaluate(running, activeSessionID: nil), .foreignSession)
        XCTAssertEqual(gate.lastSeenSessionID, watchSID)
        XCTAssertEqual(gate.lastForeignRunningSessionID, watchSID)

        // 手錶場次停止後清除 foreignRunning 提示
        let stopped = ErgWatchUpdateMessage(sessionID: watchSID, strokeCount: 4, spm: nil, elapsedSec: 4, isRunning: false)
        XCTAssertEqual(gate.evaluate(stopped, activeSessionID: nil), .foreignSession)
        XCTAssertNil(gate.lastForeignRunningSessionID)
    }

    func test_updateGate_mismatchedSessionID_rejectedAndNewSessionResetsCountFloor() {
        var gate = ErgWatchUpdateGate()
        let sid1 = UUID()
        let sid2 = UUID()

        let u1 = ErgWatchUpdateMessage(sessionID: sid1, strokeCount: 50, spm: 70, elapsedSec: 40, isRunning: true)
        XCTAssertTrue(gate.accept(u1, activeSessionID: sid1))

        let foreign = ErgWatchUpdateMessage(sessionID: sid2, strokeCount: 1, spm: 60, elapsedSec: 1, isRunning: true)
        XCTAssertEqual(gate.evaluate(foreign, activeSessionID: sid1), .foreignSession)
        XCTAssertEqual(gate.lastForeignRunningSessionID, sid2)

        // 切換到新場次 sid2 後，計數門檻重置，count=1 應被接受並清除 foreign 標記
        XCTAssertEqual(gate.evaluate(foreign, activeSessionID: sid2), .accepted)
        XCTAssertNil(gate.lastForeignRunningSessionID)
        XCTAssertEqual(gate.lastAcceptedStrokeCount, 1)
    }
}

// MARK: - 6. ErgFTMSParser (0x2AD1)

final class ErgFTMSParserTests: XCTestCase {

    /// 完整 29 bytes Rower Data 封包（flags = 0x1FFE：bit0=0 + bits 1..12 全開）
    private func fullRowerPacket() -> [UInt8] {
        // 手算位元組配置（全部 Little-Endian）：
        // [0..1]   flags = 0x1FFE (bit0=0, bits 1..12 = 1)     → 0xFE, 0x1F
        // [2]      bit0==0 Stroke Rate = 131 (×0.5 = 65.5 spm) → 0x83
        // [3..4]   bit0==0 Stroke Count = 420 (0x01A4)         → 0xA4, 0x01
        // [5]      bit1 Avg Stroke Rate = 124 (×0.5 = 62.0)    → 0x7C
        // [6..8]   bit2 Total Distance uint24 = 123456(0x01E240)→ 0x40, 0xE2, 0x01
        // [9..10]  bit3 Instant Pace = 115 s/500m (0x0073)     → 0x73, 0x00
        // [11..12] bit4 Avg Pace = 118 s/500m (0x0076)         → 0x76, 0x00
        // [13..14] bit5 Instant Power sint16 = 245 W (0x00F5)  → 0xF5, 0x00
        // [15..16] bit6 Avg Power sint16 = 230 W (0x00E6)      → 0xE6, 0x00
        // [17]     bit7 Resistance uint8 = 75 (×0.1 = 7.5)     → 0x4B
        // [18..19] bit8 Total Energy = 320 kcal (0x0140)       → 0x40, 0x01
        // [20..21] bit8 Energy/Hour = 650 kcal (0x028A)        → 0x8A, 0x02
        // [22]     bit8 Energy/Min = 11 kcal (0x0B)            → 0x0B
        // [23]     bit9 Heart Rate = 156 bpm (0x9C)            → 0x9C
        // [24]     bit10 MET = 98 (×0.1 = 9.8)                 → 0x62
        // [25..26] bit11 Elapsed Time = 1800 s (0x0708)        → 0x08, 0x07
        // [27..28] bit12 Remaining Time = 600 s (0x0258)       → 0x58, 0x02
        return [
            0xFE, 0x1F,
            0x83, 0xA4, 0x01,
            0x7C,
            0x40, 0xE2, 0x01,
            0x73, 0x00,
            0x76, 0x00,
            0xF5, 0x00,
            0xE6, 0x00,
            0x4B,
            0x40, 0x01, 0x8A, 0x02, 0x0B,
            0x9C,
            0x62,
            0x08, 0x07,
            0x58, 0x02,
        ]
    }

    func test_ftms_fullPacket_all13Flags_everyFieldParsed() throws {
        let bytes = fullRowerPacket()
        XCTAssertEqual(bytes.count, 29)
        let d = try XCTUnwrap(ErgFTMSParser.parse(Data(bytes)))

        XCTAssertEqual(try XCTUnwrap(d.strokeRateSPM), 65.5, accuracy: 1e-9)
        XCTAssertEqual(d.strokeCount, 420)
        XCTAssertEqual(try XCTUnwrap(d.averageStrokeRateSPM), 62.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.totalDistanceMeters), 123_456.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.instantaneousPaceSecPer500m), 115.0, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.averagePaceSecPer500m), 118.0, accuracy: 1e-9)
        XCTAssertEqual(d.instantaneousPowerWatts, 245)
        XCTAssertEqual(d.averagePowerWatts, 230)
        XCTAssertEqual(try XCTUnwrap(d.resistanceLevel), 7.5, accuracy: 1e-9)
        XCTAssertEqual(d.totalEnergyKcal, 320)
        XCTAssertEqual(d.energyPerHourKcal, 650)
        XCTAssertEqual(d.energyPerMinuteKcal, 11)
        XCTAssertEqual(d.heartRateBpm, 156)
        XCTAssertEqual(try XCTUnwrap(d.metabolicEquivalent), 9.8, accuracy: 1e-9)
        XCTAssertEqual(d.elapsedSec, 1800)
        XCTAssertEqual(d.remainingSec, 600)
    }

    func test_ftms_bit0Set_omitsStrokeRateAndStrokeCount() throws {
        // flags = 0x0001 (More Data = 1，其他全 0) → 僅 2 bytes，全欄位 nil
        let empty = try XCTUnwrap(ErgFTMSParser.parse(Data([0x01, 0x00])))
        XCTAssertEqual(empty, ErgFTMSData())

        // flags = 0x0201 (bit0=1 省略槳頻槳數 + bit9 HR) → [0x01, 0x02, 0x98(=152)]
        let hrOnly = try XCTUnwrap(ErgFTMSParser.parse(Data([0x01, 0x02, 0x98])))
        XCTAssertNil(hrOnly.strokeRateSPM)
        XCTAssertNil(hrOnly.strokeCount)
        XCTAssertEqual(hrOnly.heartRateBpm, 152)
    }

    func test_ftms_partialFlags_distancePowerAndHR() throws {
        // flags = (1<<2) | (1<<5) | (1<<9) = 0x0224，bit0=0
        // [0..1]  0x24, 0x02  flags
        // [2]     0x8C        strokeRate = 140 * 0.5 = 70.0
        // [3..4]  0x32, 0x00  strokeCount = 50
        // [5..7]  0xFA, 0x00, 0x00  totalDistance = 250 m
        // [8..9]  0xB9, 0x00  instantPower = 185 W
        // [10]    0x94        heartRate = 148 bpm
        let bytes: [UInt8] = [0x24, 0x02, 0x8C, 0x32, 0x00, 0xFA, 0x00, 0x00, 0xB9, 0x00, 0x94]
        let d = try XCTUnwrap(ErgFTMSParser.parse(Data(bytes)))
        XCTAssertEqual(try XCTUnwrap(d.strokeRateSPM), 70.0, accuracy: 1e-9)
        XCTAssertEqual(d.strokeCount, 50)
        XCTAssertEqual(try XCTUnwrap(d.totalDistanceMeters), 250.0, accuracy: 1e-9)
        XCTAssertEqual(d.instantaneousPowerWatts, 185)
        XCTAssertEqual(d.heartRateBpm, 148)
        XCTAssertNil(d.averageStrokeRateSPM)
        XCTAssertNil(d.instantaneousPaceSecPer500m)
        XCTAssertNil(d.elapsedSec)
    }

    func test_ftms_halfResolution_strokeRateAndAvgStrokeRate() throws {
        // flags = 0x0002 (bit0=0 + bit1 AvgStrokeRate):
        // strokeRate = 61 → 30.5 spm；strokeCount = 1；avgStrokeRate = 255 → 127.5 spm
        let bytes: [UInt8] = [0x02, 0x00, 61, 0x01, 0x00, 255]
        let d = try XCTUnwrap(ErgFTMSParser.parse(Data(bytes)))
        XCTAssertEqual(try XCTUnwrap(d.strokeRateSPM), 30.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.averageStrokeRateSPM), 127.5, accuracy: 1e-9)
    }

    func test_ftms_uint24TotalDistance_highValues() throws {
        // flags = 0x0005 (bit0=1 略過槳頻 + bit2 TotalDistance):
        // 0x123456 LE = [0x56, 0x34, 0x12] = 1_193_046 m
        let d1 = try XCTUnwrap(ErgFTMSParser.parse(Data([0x05, 0x00, 0x56, 0x34, 0x12])))
        XCTAssertEqual(try XCTUnwrap(d1.totalDistanceMeters), 1_193_046.0, accuracy: 1e-9)

        // 最大 24-bit：0xFFFFFF = 16_777_215 m
        let dMax = try XCTUnwrap(ErgFTMSParser.parse(Data([0x05, 0x00, 0xFF, 0xFF, 0xFF])))
        XCTAssertEqual(try XCTUnwrap(dMax.totalDistanceMeters), 16_777_215.0, accuracy: 1e-9)
    }

    func test_ftms_sint16Power_negativeValues() throws {
        // flags = 0x0061 (bit0=1 + bit5 InstantPower + bit6 AvgPower):
        // InstantPower = -250 (0xFF06 LE → 0x06, 0xFF)
        // AvgPower     = -1   (0xFFFF LE → 0xFF, 0xFF)
        let bytes: [UInt8] = [0x61, 0x00, 0x06, 0xFF, 0xFF, 0xFF]
        let d = try XCTUnwrap(ErgFTMSParser.parse(Data(bytes)))
        XCTAssertEqual(d.instantaneousPowerWatts, -250)
        XCTAssertEqual(d.averagePowerWatts, -1)
    }

    func test_ftms_resistanceAndMET_01Resolution() throws {
        // flags = (1<<0) | (1<<7) | (1<<10) = 0x0481 → [0x81, 0x04]
        // resistance = 85 (0x55) → 8.5；MET = 105 (0x69) → 10.5
        let bytes: [UInt8] = [0x81, 0x04, 0x55, 0x69]
        let d = try XCTUnwrap(ErgFTMSParser.parse(Data(bytes)))
        XCTAssertEqual(try XCTUnwrap(d.resistanceLevel), 8.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.metabolicEquivalent), 10.5, accuracy: 1e-9)
    }

    func test_ftms_truncatedAtEveryLength_returnsNil() {
        let full = fullRowerPacket()
        for len in 0..<full.count {
            XCTAssertNil(ErgFTMSParser.parse(Data(full.prefix(len))), "長度 \(len) 截斷應回 nil")
        }
        XCTAssertNotNil(ErgFTMSParser.parse(Data(full)))
    }

    func test_ftms_trailingBytes_tolerated() throws {
        let full = fullRowerPacket()
        let baseParsed = try XCTUnwrap(ErgFTMSParser.parse(Data(full)))
        let withTrailing = try XCTUnwrap(ErgFTMSParser.parse(Data(full + [0xDE, 0xAD, 0xBE, 0xEF])))
        XCTAssertEqual(withTrailing, baseParsed)
    }
}

// MARK: - 7. ErgSessionController（@MainActor + 注入時間）

final class ErgSessionControllerTests: XCTestCase {

    @MainActor
    func test_controller_fullLifecycle_startPauseResumeFinish() throws {
        let c = ErgSessionController(preferences: ErgPreferences(metersPerStroke: 2.5))
        XCTAssertEqual(c.state, .idle)
        XCTAssertNil(c.finish(now: ergAt(0)))

        XCTAssertTrue(c.start(now: ergAt(0)))
        XCTAssertEqual(c.state, .running)
        // 重複 start 忽略
        XCTAssertFalse(c.start(now: ergAt(1)))

        let sid = try XCTUnwrap(c.sessionID)
        // 進行 10 秒：每 2 秒手錶送一次更新（60 SPM，共 10 槳，心率 145）
        for s in 1...10 {
            if s % 2 == 0 {
                let msg = ErgWatchUpdateMessage(sessionID: sid, strokeCount: s, spm: 60,
                                                heartRateBpm: 145, elapsedSec: Double(s),
                                                isRunning: true, sentAt: ergAt(Double(s)))
                XCTAssertEqual(c.ingestWatchUpdate(msg, now: ergAt(Double(s))), .accepted)
            }
            c.tick(now: ergAt(Double(s)))
        }
        XCTAssertEqual(c.movingSec, 10.0, accuracy: 1e-9)
        XCTAssertEqual(c.points.count, 10)

        // 暫停 20 秒：elapsed 前進、movingSec 與 points 凍結
        c.pause(now: ergAt(10))
        XCTAssertEqual(c.state, .paused)
        c.tick(now: ergAt(20))
        c.tick(now: ergAt(30))
        XCTAssertEqual(c.movingSec, 10.0, accuracy: 1e-9)
        XCTAssertEqual(c.elapsedSec, 30.0, accuracy: 1e-9)
        XCTAssertEqual(c.points.count, 10)

        // 恢復再划 5 秒（累計 15 槳）
        c.resume(now: ergAt(30))
        XCTAssertEqual(c.state, .running)
        for s in 31...35 {
            let count = 10 + (s - 30)
            let msg = ErgWatchUpdateMessage(sessionID: sid, strokeCount: count, spm: 60,
                                            heartRateBpm: 155, elapsedSec: Double(s),
                                            isRunning: true, sentAt: ergAt(Double(s)))
            c.ingestWatchUpdate(msg, now: ergAt(Double(s)))
            c.tick(now: ergAt(Double(s)))
        }

        let summary = try XCTUnwrap(c.finish(now: ergAt(35)))
        XCTAssertEqual(c.state, .finished)
        XCTAssertEqual(summary.movingSec, 15.0, accuracy: 1e-9)
        XCTAssertEqual(summary.strokeCount, 15)
        XCTAssertEqual(try XCTUnwrap(summary.averageSPM), 60.0, accuracy: 1e-9)
        XCTAssertEqual(summary.maxSPM, 60)
        XCTAssertEqual(summary.distanceMeters, 37.5, accuracy: 1e-9)
        XCTAssertEqual(summary.distanceSource, .estimated)
        XCTAssertEqual(summary.strokeSource, .watch)
        XCTAssertEqual(summary.maxHeartRate, 155)
        XCTAssertEqual(c.points.count, 15)

        // finish 後不可 resume，也不可再次 finish
        c.resume(now: ergAt(40))
        XCTAssertEqual(c.state, .finished)
        XCTAssertNil(c.finish(now: ergAt(40)))
    }

    @MainActor
    func test_controller_backwardsTimestamp_ignored() {
        let c = ErgSessionController()
        c.start(now: ergAt(100))
        c.tick(now: ergAt(110))
        XCTAssertEqual(c.movingSec, 10.0, accuracy: 1e-9)

        // 時間倒退不增減 movingSec，也不覆寫 lastTickSec
        c.tick(now: ergAt(105))
        XCTAssertEqual(c.movingSec, 10.0, accuracy: 1e-9)
        XCTAssertEqual(c.points.count, 10)

        c.tick(now: ergAt(112))
        XCTAssertEqual(c.movingSec, 12.0, accuracy: 1e-9)
        XCTAssertEqual(c.points.count, 12)
    }

    @MainActor
    func test_controller_targetDistanceAndDuration_announcedOnceEachWithHighPriority() throws {
        let prefs = ErgPreferences(
            metersPerStroke: 5.0,
            targetDistanceMeters: 25.0,
            targetDurationSec: 10.0
        )
        let c = ErgSessionController(preferences: prefs)
        var announcements: [(String, AnnouncementPriority)] = []
        c.onAnnouncement = { announcements.append(($0, $1)) }

        c.start(now: ergAt(0))
        let sid = try XCTUnwrap(c.sessionID)
        // t=5：5 槳 × 5m = 25m → 觸發目標距離播報
        c.ingestWatchUpdate(ErgWatchUpdateMessage(sessionID: sid, strokeCount: 5, spm: 60,
                                                  elapsedSec: 5, isRunning: true, sentAt: ergAt(5)),
                            now: ergAt(5))
        c.tick(now: ergAt(5))
        XCTAssertTrue(c.targetDistanceReached)
        XCTAssertFalse(c.targetDurationReached)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].1, .high)
        XCTAssertTrue(announcements[0].0.contains("目標距離"))

        // 後續再越距離不重複播報；t=10 達成目標時間播報一次
        c.tick(now: ergAt(8))
        XCTAssertEqual(announcements.count, 1)
        c.tick(now: ergAt(10))
        XCTAssertTrue(c.targetDurationReached)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].1, .high)
        XCTAssertTrue(announcements[1].0.contains("目標時間"))

        // t=15 兩者皆不重播
        c.tick(now: ergAt(15))
        XCTAssertEqual(announcements.count, 2)
    }

    @MainActor
    func test_controller_workoutPlan_segmentAnnouncementsCompletionAndSummary() throws {
        let dragonPlan = WorkoutPlan(
            name: "龍舟間歇",
            intervals: [
                WorkoutInterval(durationSeconds: 10, targetHeartRate: 140),
                WorkoutInterval(durationSeconds: 15, targetHeartRate: 165),
            ],
            sportMode: .dragonBoat
        )

        let c = ErgSessionController()
        var announcements: [(String, AnnouncementPriority)] = []
        c.onAnnouncement = { announcements.append(($0, $1)) }

        c.start(plan: dragonPlan, now: ergAt(0))
        XCTAssertEqual(c.workoutProgress?.currentIndex, 0)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].0, "第1段，共2段，目標心率140，10秒")
        XCTAssertEqual(announcements[0].1, .high)

        c.tick(now: ergAt(10))
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].0, "第2段，共2段，目標心率165，15秒")
        XCTAssertEqual(announcements[1].1, .high)

        c.tick(now: ergAt(25))
        XCTAssertEqual(c.workoutProgress?.isCompleted, true)
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements[2].0, WorkoutAnnouncementText.completed)
        XCTAssertEqual(announcements[2].1, .high)

        let summary = try XCTUnwrap(c.finish(now: ergAt(25)))
        XCTAssertEqual(summary.workoutName, "龍舟間歇")
        let execSummary = try XCTUnwrap(WorkoutExecutionSummary.decode(c.workoutSummaryJSON))
        XCTAssertTrue(execSummary.isCompleted)
        XCTAssertEqual(execSummary.completedSegments, 2)

        // 非龍舟課表或空段落不啟動課表引擎
        let runPlan = WorkoutPlan(name: "跑步課表",
                                  intervals: [WorkoutInterval(durationSeconds: 60, targetHeartRate: 150)],
                                  sportMode: .running)
        let c2 = ErgSessionController()
        c2.start(plan: runPlan, now: ergAt(0))
        XCTAssertNil(c2.workoutProgress)
    }

    @MainActor
    func test_controller_workoutControls_skipAndEndEarly() {
        let plan = WorkoutPlan(
            name: "三段課表",
            intervals: [
                WorkoutInterval(durationSeconds: 30, targetHeartRate: 130),
                WorkoutInterval(durationSeconds: 30, targetHeartRate: 150),
                WorkoutInterval(durationSeconds: 30, targetHeartRate: 170),
            ],
            sportMode: .dragonBoat
        )
        let c = ErgSessionController()
        var texts: [String] = []
        c.onAnnouncement = { text, _ in texts.append(text) }

        c.start(plan: plan, now: ergAt(0))
        c.tick(now: ergAt(5))
        c.skipWorkoutSegment(now: ergAt(5))
        XCTAssertEqual(c.workoutProgress?.currentIndex, 1)
        XCTAssertEqual(texts.last, "第2段，共3段，目標心率150，30秒")

        c.endWorkoutEarly(now: ergAt(10))
        XCTAssertEqual(c.workoutProgress?.isEndedEarly, true)
        XCTAssertEqual(texts.last, WorkoutAnnouncementText.endedEarly)
        // 課表提前結束後場次本身仍繼續進行
        XCTAssertEqual(c.state, .running)
    }

    @MainActor
    func test_controller_perSecondPoints_speedCadenceHRPowerAndPauseExclusion() throws {
        let c = ErgSessionController(preferences: ErgPreferences(metersPerStroke: 2.5))
        c.start(now: ergAt(0))
        let sid = try XCTUnwrap(c.sessionID)

        // 第 1 秒：手錶 60 SPM、HR 140 → speedKmh = 60 * 2.5 * 3.6 / 60 = 9.0 km/h，powerWatts = nil
        c.ingestWatchUpdate(ErgWatchUpdateMessage(sessionID: sid, strokeCount: 1, spm: 60,
                                                  heartRateBpm: 140, elapsedSec: 1,
                                                  isRunning: true, sentAt: ergAt(1)),
                            now: ergAt(1))
        c.tick(now: ergAt(1))
        XCTAssertEqual(c.points.count, 1)
        let p1 = c.points[0]
        XCTAssertEqual(p1.speedKmh, 9.0, accuracy: 1e-9)
        XCTAssertEqual(p1.cadenceSpm, 60)
        XCTAssertEqual(p1.heartRateBpm, 140)
        XCTAssertEqual(p1.latitude, 0)
        XCTAssertEqual(p1.longitude, 0)
        XCTAssertEqual(p1.altitudeMeters, 0)
        XCTAssertNil(p1.powerWatts)

        // 第 2 秒：FTMS 介入（pace 120 s/500m → 1800/120 = 15.0 km/h，power 220W，SPM 65.6 → 66）
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 65.6, strokeCount: 3, totalDistanceMeters: 100,
                                 instantaneousPaceSecPer500m: 120, instantaneousPowerWatts: 220,
                                 heartRateBpm: 150),
                     now: ergAt(2))
        c.tick(now: ergAt(2))
        XCTAssertEqual(c.points.count, 2)
        let p2 = c.points[1]
        XCTAssertEqual(p2.speedKmh, 15.0, accuracy: 1e-9)
        XCTAssertEqual(p2.cadenceSpm, 66)
        XCTAssertEqual(p2.powerWatts, 220)
        // watch HR（t=1，age=1s ≤ 10s）優先於 ftms HR（150）
        XCTAssertEqual(p2.heartRateBpm, 140)

        // 暫停期間不產點
        c.pause(now: ergAt(2))
        c.tick(now: ergAt(5))
        XCTAssertEqual(c.points.count, 2)
    }

    @MainActor
    func test_controller_heartRatePriorityAndFreshness_watchOverFTMSOverHealthKit() {
        let c = ErgSessionController()
        c.start(now: ergAt(0))

        // 三來源同時存在：watch(10s) > ftms(10s) > healthKit(60s)
        c.ingestHeartRate(bpm: 130, source: .healthKit, at: ergAt(0))
        XCTAssertEqual(c.heartRateBpm, 130)

        c.ingestHeartRate(bpm: 145, source: .ftms, at: ergAt(2))
        XCTAssertEqual(c.heartRateBpm, 145)

        c.ingestHeartRate(bpm: 155, source: .watch, at: ergAt(0))
        XCTAssertEqual(c.heartRateBpm, 155)

        // t=10：watch 恰 10s 仍新鮮
        c.tick(now: ergAt(10))
        XCTAssertEqual(c.heartRateBpm, 155)

        // t=11：watch 逾時（11s > 10s），退回仍新鮮的 ftms（age=9s ≤ 10s）
        c.tick(now: ergAt(11))
        XCTAssertEqual(c.heartRateBpm, 145)

        // t=13：ftms 逾時（11s > 10s），退回仍新鮮的 healthKit（age=13s ≤ 60s）
        c.tick(now: ergAt(13))
        XCTAssertEqual(c.heartRateBpm, 130)

        // t=60：healthKit 恰 60s 仍新鮮；t=61：全部過期回 nil
        c.tick(now: ergAt(60))
        XCTAssertEqual(c.heartRateBpm, 130)
        c.tick(now: ergAt(61))
        XCTAssertNil(c.heartRateBpm)
    }

    @MainActor
    func test_controller_metronomeCallback_firesOnScheduleAndStopsOnPauseOrDisable() {
        let prefs = ErgPreferences(metronomeEnabled: true, metronomeSPM: 60)
        let c = ErgSessionController(preferences: prefs)
        var beatCount = 0
        c.onMetronomeBeat = { beatCount += 1 }

        c.start(now: ergAt(0))
        c.tick(now: ergAt(0.5))
        XCTAssertEqual(beatCount, 0)
        c.tick(now: ergAt(1.0))
        XCTAssertEqual(beatCount, 1)
        c.tick(now: ergAt(2.0))
        XCTAssertEqual(beatCount, 2)

        // 暫停期間不觸發
        c.pause(now: ergAt(2.2))
        c.tick(now: ergAt(5.0))
        XCTAssertEqual(beatCount, 2)

        // 恢復並即時改為 120 SPM（0.5s 一拍）
        c.resume(now: ergAt(5.0))
        c.setMetronomeSPM(120, now: ergAt(5.0))
        c.tick(now: ergAt(5.5))
        XCTAssertEqual(beatCount, 3)

        // 即時關閉節拍器後不再觸發
        c.setMetronomeEnabled(false, now: ergAt(5.5))
        c.tick(now: ergAt(7.0))
        XCTAssertEqual(beatCount, 3)
    }

    @MainActor
    func test_controller_metronomeEnabledDuringPause_resumesAtConfiguredSPM() {
        // 初始關閉節拍器但偏好設為 90 SPM（不同於預設 70 SPM；間隔 2/3 秒 ≈ 0.6667s）
        let prefs = ErgPreferences(metronomeEnabled: false, metronomeSPM: 90)
        let c = ErgSessionController(preferences: prefs)
        var beatTimes: [Double] = []
        var currentTime = 0.0
        c.onMetronomeBeat = { beatTimes.append(currentTime) }

        c.start(now: ergAt(0))
        currentTime = 2.0
        c.tick(now: ergAt(currentTime))
        XCTAssertTrue(beatTimes.isEmpty)

        // 暫停期間開啟節拍器（不應於暫停期間發拍）
        c.pause(now: ergAt(2.0))
        c.setMetronomeEnabled(true, now: ergAt(3.0))
        currentTime = 5.0
        c.tick(now: ergAt(currentTime))
        XCTAssertTrue(beatTimes.isEmpty)

        // 於 t=5.0 恢復：應以設定的 90 SPM 啟動，首拍在 5.6667s（而非預設 70 SPM 的 5.857s）
        c.resume(now: ergAt(5.0))
        currentTime = 5.60
        c.tick(now: ergAt(currentTime))
        XCTAssertEqual(beatTimes.count, 0)

        currentTime = 5.70
        c.tick(now: ergAt(currentTime))
        XCTAssertEqual(beatTimes.count, 1, "90 SPM 首拍應在 resume 後約 0.667s 觸發")

        // 以 0.1s 步進推至 t=9.0（共 4.0s）：90 SPM 應精準觸發 6 拍（70 SPM 只會觸發 4 拍）
        for step in 8...40 {
            currentTime = 5.0 + Double(step) * 0.1
            c.tick(now: ergAt(currentTime))
        }
        XCTAssertEqual(beatTimes.count, 6)

        // 暫停期間改速為 120 SPM（間隔 0.5s）後恢復，應依新 SPM 發拍
        c.pause(now: ergAt(9.0))
        c.setMetronomeSPM(120, now: ergAt(9.5))
        c.resume(now: ergAt(10.0))

        currentTime = 10.45
        c.tick(now: ergAt(currentTime))
        XCTAssertEqual(beatTimes.count, 6)
        currentTime = 10.50
        c.tick(now: ergAt(currentTime))
        XCTAssertEqual(beatTimes.count, 7)
        currentTime = 11.00
        c.tick(now: ergAt(currentTime))
        XCTAssertEqual(beatTimes.count, 8)
    }

    @MainActor
    func test_controller_ftmsStrokeCount_firstValueBaselineOffsetAndMonotonic() throws {
        let c = ErgSessionController(preferences: ErgPreferences(metersPerStroke: 2.5))
        c.start(now: ergAt(0))

        // 首筆 FTMS strokeCount=200 作為起點 offset → 顯示 0 槳
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 64, strokeCount: 200), now: ergAt(1))
        XCTAssertEqual(c.activeStrokeSource, .ftms)
        XCTAssertEqual(c.displayCount, 0)
        XCTAssertEqual(c.distanceMeters, 0, accuracy: 1e-9)

        // 遞增至 208 → 累計 8 槳（無 FTMS 距離時亦以增量估算 20m）
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 66, strokeCount: 208), now: ergAt(2))
        XCTAssertEqual(c.displayCount, 8)
        XCTAssertEqual(c.distanceMeters, 20.0, accuracy: 1e-9)

        // 倒退或低於 baseline 忽略，維持 8 槳
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 66, strokeCount: 205), now: ergAt(3))
        XCTAssertEqual(c.displayCount, 8)
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 66, strokeCount: 10), now: ergAt(4))
        XCTAssertEqual(c.displayCount, 8)

        // 續增至 215 → 累計 15 槳
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 68, strokeCount: 215), now: ergAt(5))
        XCTAssertEqual(c.displayCount, 15)
        XCTAssertEqual(c.distanceMeters, 37.5, accuracy: 1e-9)

        let summary = try XCTUnwrap(c.finish(now: ergAt(5)))
        XCTAssertEqual(summary.strokeCount, 15)
    }

    @MainActor
    func test_controller_distanceAdvancesAcrossWatchDisconnectToManualAndReconnect() throws {
        let c = ErgSessionController(preferences: ErgPreferences(metersPerStroke: 2.5))
        c.start(now: ergAt(0))
        let sid = try XCTUnwrap(c.sessionID)

        // 手錶累計 50 槳 → 估算距離 125m
        c.ingestWatchUpdate(ErgWatchUpdateMessage(sessionID: sid, strokeCount: 50, spm: 60,
                                                  elapsedSec: 40, isRunning: true, sentAt: ergAt(40)),
                            now: ergAt(40))
        XCTAssertEqual(c.activeStrokeSource, .watch)
        XCTAssertEqual(c.displayCount, 50)
        XCTAssertEqual(c.distanceMeters, 125.0, accuracy: 1e-9)

        // 手錶斷線超過 5 秒（t=46），改用手動點按：首下（計數 1 < 50）不應被忽略，距離立即推進至 127.5m
        XCTAssertTrue(c.tapManualStroke(now: ergAt(46)))
        XCTAssertEqual(c.activeStrokeSource, .manual)
        XCTAssertEqual(c.displayCount, 1)
        XCTAssertEqual(c.distanceMeters, 127.5, accuracy: 1e-9)

        XCTAssertTrue(c.tapManualStroke(now: ergAt(47)))
        XCTAssertEqual(c.distanceMeters, 130.0, accuracy: 1e-9)

        XCTAssertTrue(c.tapManualStroke(now: ergAt(48)))
        XCTAssertEqual(c.distanceMeters, 132.5, accuracy: 1e-9)

        // 手錶於 t=50 重連並回報 51 槳（較上次手錶值 +1）：重錨後再進 1 槳 → 135m
        c.ingestWatchUpdate(ErgWatchUpdateMessage(sessionID: sid, strokeCount: 51, spm: 62,
                                                  elapsedSec: 50, isRunning: true, sentAt: ergAt(50)),
                            now: ergAt(50))
        XCTAssertEqual(c.activeStrokeSource, .watch)
        XCTAssertEqual(c.displayCount, 51)
        XCTAssertEqual(c.distanceMeters, 135.0, accuracy: 1e-9)

        let summary = try XCTUnwrap(c.finish(now: ergAt(50)))
        XCTAssertEqual(summary.distanceMeters, 135.0, accuracy: 1e-9)
    }

    @MainActor
    func test_controller_sourceSwitching_manualToWatchToFTMSAndGateRejection() throws {
        let c = ErgSessionController()
        c.start(now: ergAt(0))
        let sid = try XCTUnwrap(c.sessionID)

        // 手動點按
        XCTAssertTrue(c.tapManualStroke(now: ergAt(1)))
        XCTAssertTrue(c.tapManualStroke(now: ergAt(2)))
        XCTAssertEqual(c.activeStrokeSource, .manual)
        XCTAssertEqual(c.displayCount, 2)

        // 手錶同場次更新 → 切換至 .watch
        let watchMsg = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 5, spm: 62,
                                             elapsedSec: 3, isRunning: true, sentAt: ergAt(3))
        XCTAssertEqual(c.ingestWatchUpdate(watchMsg, now: ergAt(3)), .accepted)
        XCTAssertEqual(c.activeStrokeSource, .watch)
        XCTAssertEqual(c.displayCount, 5)

        // 異場次手錶封包 → 拒絕且標記 foreignWatchSessionActive
        let foreignMsg = ErgWatchUpdateMessage(sessionID: UUID(), strokeCount: 99, spm: 80,
                                               elapsedSec: 3, isRunning: true, sentAt: ergAt(3))
        XCTAssertEqual(c.ingestWatchUpdate(foreignMsg, now: ergAt(3)), .foreignSession)
        XCTAssertTrue(c.foreignWatchSessionActive)
        XCTAssertEqual(c.displayCount, 5)

        // 倒退槳數 → staleCount 拒絕
        let staleMsg = ErgWatchUpdateMessage(sessionID: sid, strokeCount: 4, spm: 60,
                                             elapsedSec: 4, isRunning: true, sentAt: ergAt(4))
        XCTAssertEqual(c.ingestWatchUpdate(staleMsg, now: ergAt(4)), .staleCount)

        // FTMS 進入 → 切換至 .ftms（首筆 strokeCount 作為起點 offset = 0，後續遞增）
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 70, strokeCount: 10, totalDistanceMeters: 500),
                     now: ergAt(4))
        XCTAssertEqual(c.activeStrokeSource, .ftms)
        XCTAssertEqual(c.displayCount, 0)
        c.ingestFTMS(ErgFTMSData(strokeRateSPM: 70, strokeCount: 20, totalDistanceMeters: 530),
                     now: ergAt(4.5))
        XCTAssertEqual(c.displayCount, 10)

        // t=10：FTMS（age=5.5s）與 watch（age=7s）皆逾時 → 退回 .manual
        c.tick(now: ergAt(10))
        XCTAssertEqual(c.activeStrokeSource, .manual)
        XCTAssertEqual(c.displayCount, 2)
    }

    @MainActor
    func test_controller_manualDistanceCorrection_updatesDistanceAndSource() throws {
        let c = ErgSessionController(preferences: ErgPreferences(metersPerStroke: 2.5))
        c.start(now: ergAt(0))
        XCTAssertTrue(c.tapManualStroke(now: ergAt(1)))
        XCTAssertTrue(c.tapManualStroke(now: ergAt(2)))
        XCTAssertEqual(c.distanceMeters, 5.0, accuracy: 1e-9)

        c.setManualDistance(250.0, now: ergAt(2))
        XCTAssertEqual(c.distanceMeters, 250.0, accuracy: 1e-9)
        XCTAssertEqual(c.distanceSource, .manualCorrected)

        // 再點 2 槳：250 + 2 * 2.5 = 255m
        XCTAssertTrue(c.tapManualStroke(now: ergAt(3)))
        XCTAssertTrue(c.tapManualStroke(now: ergAt(4)))
        XCTAssertEqual(c.distanceMeters, 255.0, accuracy: 1e-9)

        let summary = try XCTUnwrap(c.finish(now: ergAt(4)))
        XCTAssertEqual(summary.distanceMeters, 255.0, accuracy: 1e-9)
        XCTAssertEqual(summary.distanceSource, .manualCorrected)
    }

    @MainActor
    func test_controller_finishWithoutPower_decouplingNil_andShortSessionAvgSPMNil() throws {
        let c = ErgSessionController()
        c.start(now: ergAt(0))
        let sid = try XCTUnwrap(c.sessionID)
        for s in 1...5 {
            c.ingestWatchUpdate(ErgWatchUpdateMessage(sessionID: sid, strokeCount: s, spm: 60,
                                                      heartRateBpm: 145, elapsedSec: Double(s),
                                                      isRunning: true, sentAt: ergAt(Double(s))),
                                now: ergAt(Double(s)))
            c.tick(now: ergAt(Double(s)))
        }
        let summary = try XCTUnwrap(c.finish(now: ergAt(5)))
        XCTAssertNil(summary.averageSPM, "movingSec < 10s 時 averageSPM 應為 nil")
        XCTAssertNil(summary.averagePowerWatts)
        XCTAssertNil(summary.maxPowerWatts)
        XCTAssertNil(summary.decouplingPercent)
    }

    @MainActor
    func test_controller_finishWithFTMSPowerAndHR_computesDecouplingPercent() throws {
        // 20 分 10 秒（1210 秒）穩定 200W：前段（含熱身與前半主段 t<=905）HR=140，後半（t>=906）HR=154
        // EF1 = 200/140、EF2 = 200/154 → decoupling = (EF1 - EF2)/EF1 * 100 = 100/11 ≈ 9.0909%
        let c = ErgSessionController()
        c.start(now: ergAt(0))
        for s in 1...1210 {
            let hr = s <= 905 ? 140 : 154
            c.ingestFTMS(ErgFTMSData(strokeRateSPM: 60, strokeCount: s,
                                     totalDistanceMeters: Double(1000 + s * 3),
                                     instantaneousPowerWatts: 200,
                                     heartRateBpm: hr),
                         now: ergAt(Double(s)))
            c.tick(now: ergAt(Double(s)))
        }
        let summary = try XCTUnwrap(c.finish(now: ergAt(1210)))
        XCTAssertEqual(try XCTUnwrap(summary.averagePowerWatts), 200.0, accuracy: 1e-9)
        XCTAssertEqual(summary.maxPowerWatts, 200)
        let decoupling = try XCTUnwrap(summary.decouplingPercent)
        XCTAssertEqual(decoupling, 100.0 / 11.0, accuracy: 0.05)
    }

    @MainActor
    func test_controller_discard_resetsStatePreservingPreferences() {
        let prefs = ErgPreferences(sensitivityRaw: ErgSensitivity.high.rawValue,
                                   wristRaw: ErgWristSide.right.rawValue,
                                   metersPerStroke: 3.2)
        let c = ErgSessionController(preferences: prefs)
        c.start(now: ergAt(0))
        c.tapManualStroke(now: ergAt(1))
        c.tick(now: ergAt(5))

        c.discard()
        XCTAssertEqual(c.state, .idle)
        XCTAssertEqual(c.movingSec, 0)
        XCTAssertEqual(c.displayCount, 0)
        XCTAssertTrue(c.points.isEmpty)
        XCTAssertNil(c.lastSummary)
        XCTAssertEqual(c.preferences, prefs)
    }
}

// MARK: - 8. SwiftData 紀錄隔離與持久化（In-Memory ModelContainer）

final class ErgPersistenceAndIsolationTests: XCTestCase {

    @MainActor
    func test_ergPersistence_insertAndFetch_setsIsIndoorErgAndFieldsAndSummaryRoundTrip() throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext

        let summary = makeSampleSummary(
            movingSec: 600,
            strokeCount: 600,
            averageSPM: 60.0,
            maxSPM: 72,
            distanceMeters: 1500,
            distanceSource: .ftms,
            strokeSource: .ftms,
            averageHeartRate: 150,
            maxHeartRate: 168,
            averagePowerWatts: 210.0,
            maxPowerWatts: 260,
            workoutName: "200m 衝刺",
            decouplingPercent: 3.5
        )
        let points = [
            PendingDataPoint(timestamp: ergAt(1), speedKmh: 9.0, cadenceSpm: 60, heartRateBpm: 145,
                             latitude: 0, longitude: 0, altitudeMeters: 0, powerWatts: 200),
            PendingDataPoint(timestamp: ergAt(2), speedKmh: 12.5, cadenceSpm: 72, heartRateBpm: 168,
                             latitude: 0, longitude: 0, altitudeMeters: 0, powerWatts: 260),
        ]

        XCTAssertTrue(DataStore.insertErgActivity(points: points, summary: summary,
                                                  workoutSummaryJSON: nil, into: ctx))

        let fetched = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(fetched.count, 1)
        let a = try XCTUnwrap(fetched.first)

        XCTAssertEqual(a.id, summary.activityUUID)
        XCTAssertTrue(a.name.hasPrefix("室內測功儀 "))
        XCTAssertEqual(a.sportModeRaw, SportMode.dragonBoat.rawValue)
        XCTAssertEqual(a.sportMode, .dragonBoat)
        XCTAssertTrue(a.isIndoorErg)
        XCTAssertEqual(a.ergSummary, summary)
        XCTAssertEqual(a.movingDurationSec ?? 0, 600, accuracy: 1e-9)
        XCTAssertEqual(a.totalDistanceMeters, 1500, accuracy: 1e-9)
        XCTAssertEqual(a.averageSpeedKmh, 1500.0 / 600.0 * 3.6, accuracy: 1e-9)
        XCTAssertEqual(a.maxSpeedKmh, 12.5, accuracy: 1e-9)
        XCTAssertEqual(a.averageCadence, 60.0, accuracy: 1e-9)
        XCTAssertEqual(a.maxCadence, 72)
        XCTAssertEqual(a.averageHeartRate, 150)
        XCTAssertEqual(a.maxHeartRate, 168)
        XCTAssertEqual(a.averagePowerWatts, 210.0)
        XCTAssertEqual(a.maxPowerWatts, 260)
        XCTAssertEqual(a.workoutName, "200m 衝刺")
        XCTAssertEqual(a.dataPoints.count, 2)
        let powers = a.dataPoints.sorted { $0.timestamp < $1.timestamp }.map(\.powerWatts)
        XCTAssertEqual(powers, [200, 260])

        // sweetSpotSampleJSON 一律為 sample: nil envelope（防污染公路車甜蜜點）
        let ssData = try XCTUnwrap(a.sweetSpotSampleJSON)
        let env = try XCTUnwrap(SweetSpotSampleEnvelope.decode(ssData))
        XCTAssertNil(env.sample)
    }

    @MainActor
    func test_ergPersistence_idempotentByActivityUUID() throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext
        let summary = makeSampleSummary()
        let pts = [
            PendingDataPoint(timestamp: ergAt(1), speedKmh: 9.0, cadenceSpm: 60, heartRateBpm: 140,
                             latitude: 0, longitude: 0, altitudeMeters: 0),
        ]

        XCTAssertTrue(DataStore.insertErgActivity(points: pts, summary: summary,
                                                  workoutSummaryJSON: nil, into: ctx))
        XCTAssertTrue(DataStore.insertErgActivity(points: pts, summary: summary,
                                                  workoutSummaryJSON: nil, into: ctx))

        let all = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(all.count, 1)
    }

    @MainActor
    func test_activityModeFilter_dragonBoatExcludesErg_andLegacyUnchanged() throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext

        // 1) 舊版龍舟紀錄（sportModeRaw == nil，ergSummaryJSON == nil）
        let legacyBoat = DragonBoatActivity(name: "舊龍舟", startTime: ergAt(0), endTime: ergAt(600),
                                            totalDistanceMeters: 2000, averageSpeedKmh: 12, maxSpeedKmh: 15,
                                            averageCadence: 62, maxCadence: 70, averageHeartRate: 145, maxHeartRate: 160)
        // 2) 新版水上龍舟紀錄（sportModeRaw == "dragonBoat"，ergSummaryJSON == nil）
        let waterBoat = DragonBoatActivity(name: "水上龍舟", startTime: ergAt(1000), endTime: ergAt(1600),
                                           totalDistanceMeters: 3000, averageSpeedKmh: 13, maxSpeedKmh: 16,
                                           averageCadence: 64, maxCadence: 72, averageHeartRate: 150, maxHeartRate: 165)
        waterBoat.sportModeRaw = SportMode.dragonBoat.rawValue
        // 3) 跑步紀錄
        let run = DragonBoatActivity(name: "跑步", startTime: ergAt(2000), endTime: ergAt(2600),
                                     totalDistanceMeters: 2000, averageSpeedKmh: 12, maxSpeedKmh: 14,
                                     averageCadence: 175, maxCadence: 185, averageHeartRate: 155, maxHeartRate: 170)
        run.sportModeRaw = SportMode.running.rawValue
        // 4) 公路車紀錄
        let bike = DragonBoatActivity(name: "公路車", startTime: ergAt(3000), endTime: ergAt(3600),
                                      totalDistanceMeters: 5000, averageSpeedKmh: 30, maxSpeedKmh: 38,
                                      averageCadence: 88, maxCadence: 100, averageHeartRate: 148, maxHeartRate: 165)
        bike.sportModeRaw = SportMode.roadCycling.rawValue

        ctx.insert(legacyBoat)
        ctx.insert(waterBoat)
        ctx.insert(run)
        ctx.insert(bike)
        try ctx.save()

        // 5) 室內測功儀紀錄（sportModeRaw == "dragonBoat"，ergSummaryJSON != nil）
        let ergSummary = makeSampleSummary(startedAt: ergAt(4000), endedAt: ergAt(4600))
        XCTAssertTrue(DataStore.insertErgActivity(points: [], summary: ergSummary,
                                                  workoutSummaryJSON: nil, into: ctx))

        let all = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(all.count, 5)

        // 龍舟篩選：保留舊龍舟與水上龍舟，排除測功儀
        let dragonFiltered = ActivityModeFilter.activities(all, for: .dragonBoat)
        XCTAssertEqual(Set(dragonFiltered.map(\.name)), Set(["舊龍舟", "水上龍舟"]))
        XCTAssertTrue(dragonFiltered.allSatisfy { !$0.isIndoorErg })

        // 跑步 / 公路車亦不含測功儀
        XCTAssertEqual(ActivityModeFilter.activities(all, for: .running).map(\.name), ["跑步"])
        XCTAssertEqual(ActivityModeFilter.activities(all, for: .roadCycling).map(\.name), ["公路車"])

        // indoorErgActivities 僅回傳測功儀紀錄
        let ergOnly = ActivityModeFilter.indoorErgActivities(all)
        XCTAssertEqual(ergOnly.count, 1)
        XCTAssertEqual(ergOnly.first?.id, ergSummary.activityUUID)
    }

    @MainActor
    func test_legacyActivity_isNotIndoorErg_andSummaryNil() {
        let legacy = DragonBoatActivity(name: "舊紀錄", startTime: ergAt(0), totalDistanceMeters: 1000,
                                        averageSpeedKmh: 10, maxSpeedKmh: 12, averageCadence: 60,
                                        maxCadence: 68, averageHeartRate: 140, maxHeartRate: 155)
        XCTAssertFalse(legacy.isIndoorErg)
        XCTAssertNil(legacy.ergSummaryJSON)
        XCTAssertNil(legacy.ergSummary)
        XCTAssertEqual(legacy.sportMode, .dragonBoat)
    }

    @MainActor
    func test_ergActivity_doesNotPolluteSweetSpotBackfill() throws {
        let container = try makeInMemoryContainer()
        let ctx = container.mainContext

        // 寫入 25 分鐘含功率與心率之測功儀紀錄，確認公路車與跑步甜蜜點補算絕不納入
        let points = (1...1500).map { s in
            PendingDataPoint(timestamp: ergAt(Double(s)), speedKmh: 12.0, cadenceSpm: 60,
                             heartRateBpm: 145, latitude: 0, longitude: 0, altitudeMeters: 0,
                             powerWatts: 200)
        }
        let summary = makeSampleSummary(movingSec: 1500, averagePowerWatts: 200, maxPowerWatts: 200,
                                        decouplingPercent: 2.0)
        XCTAssertTrue(DataStore.insertErgActivity(points: points, summary: summary,
                                                  workoutSummaryJSON: nil, into: ctx))

        let cyclingSamples = DataStore.backfillSweetSpotSamples(for: .roadCycling, in: ctx)
        let runningSamples = DataStore.backfillSweetSpotSamples(for: .running, in: ctx)
        XCTAssertTrue(cyclingSamples.isEmpty)
        XCTAssertTrue(runningSamples.isEmpty)
    }

    func test_ergSessionSummary_jsonRoundTripAndFallbackComputedProperties() throws {
        let s = makeSampleSummary(
            averagePowerWatts: nil,
            maxPowerWatts: nil,
            decouplingPercent: nil,
            sensitivity: .high,
            wrist: .right
        )
        let json = try XCTUnwrap(s.encodedJSON())
        let decoded = try XCTUnwrap(ErgSessionSummary.decode(json))
        XCTAssertEqual(decoded, s)
        XCTAssertNil(decoded.decouplingPercent)
        XCTAssertEqual(decoded.sensitivity, .high)
        XCTAssertEqual(decoded.wrist, .right)
        XCTAssertTrue(decoded.isEstimatedDistance)

        XCTAssertNil(ErgSessionSummary.decode(nil))
        XCTAssertNil(ErgSessionSummary.decode(Data("not-json".utf8)))

        // 未知 rawValue 安全退回預設
        var unknown = s
        unknown.distanceSourceRaw = "bogus"
        unknown.strokeSourceRaw = "bogus"
        unknown.sensitivityRaw = "bogus"
        unknown.wristRaw = "bogus"
        XCTAssertEqual(unknown.distanceSource, .estimated)
        XCTAssertEqual(unknown.strokeSource, .watch)
        XCTAssertEqual(unknown.sensitivity, .medium)
        XCTAssertEqual(unknown.wrist, .left)
    }
}

// MARK: - 9. ErgPreferences

final class ErgPreferencesTests: XCTestCase {

    func test_preferences_defaults() {
        let p = ErgPreferences()
        XCTAssertEqual(p.sensitivity, .medium)
        XCTAssertEqual(p.wrist, .left)
        XCTAssertEqual(p.metersPerStroke, 2.5, accuracy: 1e-9)
        XCTAssertFalse(p.metronomeEnabled)
        XCTAssertEqual(p.metronomeSPM, 70)
        XCTAssertTrue(p.metronomeHaptic)
        XCTAssertNil(p.targetDistanceMeters)
        XCTAssertNil(p.targetDurationSec)
    }

    func test_preferences_clamped_enforcesRangesAndSanitizesInvalidValues() {
        let low = ErgPreferences(
            sensitivityRaw: "invalid",
            wristRaw: "invalid",
            metersPerStroke: 0.2,
            metronomeEnabled: true,
            metronomeSPM: 10,
            metronomeHaptic: false,
            targetDistanceMeters: -100,
            targetDurationSec: 0
        ).clamped()
        XCTAssertEqual(low.sensitivity, .medium)
        XCTAssertEqual(low.wrist, .left)
        XCTAssertEqual(low.metersPerStroke, 1.0, accuracy: 1e-9)
        XCTAssertEqual(low.metronomeSPM, 30)
        XCTAssertNil(low.targetDistanceMeters)
        XCTAssertNil(low.targetDurationSec)

        let high = ErgPreferences(
            metersPerStroke: 9.5,
            metronomeSPM: 240,
            targetDistanceMeters: 999_999,
            targetDurationSec: 200_000
        ).clamped()
        XCTAssertEqual(high.metersPerStroke, 5.0, accuracy: 1e-9)
        XCTAssertEqual(high.metronomeSPM, 120)
        XCTAssertEqual(high.targetDistanceMeters, ErgPreferences.maxTargetDistanceMeters)
        XCTAssertEqual(high.targetDurationSec, ErgPreferences.maxTargetDurationSec)

        let nonFinite = ErgPreferences(
            metersPerStroke: .nan,
            targetDistanceMeters: .infinity,
            targetDurationSec: .nan
        ).clamped()
        XCTAssertEqual(nonFinite.metersPerStroke, ErgPreferences.defaultMetersPerStroke, accuracy: 1e-9)
        XCTAssertNil(nonFinite.targetDistanceMeters)
        XCTAssertNil(nonFinite.targetDurationSec)
    }

    func test_preferences_corruptedOrPartialJSON_fallsBackSafely() throws {
        // 空 JSON 退回全預設
        let empty = try JSONDecoder().decode(ErgPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, ErgPreferences())

        // 部分欄位 + 越界值：缺欄補預設、越界值 clamp
        let partialJSON = #"{"metronomeSPM": 999, "metersPerStroke": 0.1, "wristRaw": "right"}"#
        let partial = try JSONDecoder().decode(ErgPreferences.self, from: Data(partialJSON.utf8))
        XCTAssertEqual(partial.metronomeSPM, 120)
        XCTAssertEqual(partial.metersPerStroke, 1.0, accuracy: 1e-9)
        XCTAssertEqual(partial.wrist, .right)
        XCTAssertEqual(partial.sensitivity, .medium)
        XCTAssertTrue(partial.metronomeHaptic)

        // UserDefaults 內為損毀位元組 → 退回預設值
        let defaults = ergMakeDefaults()
        defaults.set(Data([0xFF, 0x00, 0xAB]), forKey: ErgPreferences.storageKey)
        XCTAssertEqual(ErgPreferences.load(from: defaults), ErgPreferences())
    }

    func test_preferences_userDefaultsRoundTrip() {
        let defaults = ergMakeDefaults()
        let saved = ErgPreferences(
            sensitivityRaw: ErgSensitivity.high.rawValue,
            wristRaw: ErgWristSide.right.rawValue,
            metersPerStroke: 3.4,
            metronomeEnabled: true,
            metronomeSPM: 84,
            metronomeHaptic: false,
            targetDistanceMeters: 2000,
            targetDurationSec: 900
        )
        saved.save(to: defaults)
        let loaded = ErgPreferences.load(from: defaults)
        XCTAssertEqual(loaded, saved)
    }
}

// MARK: - 配戴手腕 × 槳側校準

final class ErgPaddleSideCalibrationTests: XCTestCase {

    func test_calibration_bottomHandVsTopHand() {
        let bottom = ErgStrokeCalibration(wrist: .left, paddleSide: .left)
        XCTAssertTrue(bottom.watchOnPaddleSide)
        XCTAssertEqual(bottom.floorMultiplier, 1.15, accuracy: 0.0001)
        XCTAssertEqual(bottom.displayText, "左槳 · 手錶左手（下手）")

        let top = ErgStrokeCalibration(wrist: .left, paddleSide: .right)
        XCTAssertFalse(top.watchOnPaddleSide)
        XCTAssertEqual(top.floorMultiplier, 0.8, accuracy: 0.0001)
        XCTAssertGreaterThan(top.stillGyroMultiplier, bottom.stillGyroMultiplier)
        XCTAssertEqual(top.displayText, "右槳 · 手錶左手（上手）")
    }

    func test_calibration_signalSign_mirrorCombos() {
        XCTAssertEqual(ErgStrokeCalibration(wrist: .left, paddleSide: .left).signalSign, 1)
        XCTAssertEqual(ErgStrokeCalibration(wrist: .right, paddleSide: .right).signalSign, -1)
        XCTAssertEqual(ErgStrokeCalibration(wrist: .right, paddleSide: .left).signalSign, -1)
        XCTAssertEqual(ErgStrokeCalibration(wrist: .left, paddleSide: .right).signalSign, 1)
    }

    func test_detector_thresholdFloor_dependsOnPaddleSideCombo() {
        var bottom = ErgStrokeDetector(sensitivity: .medium,
                                       calibration: ErgStrokeCalibration(wrist: .right, paddleSide: .right))
        var top = ErgStrokeDetector(sensitivity: .medium,
                                    calibration: ErgStrokeCalibration(wrist: .right, paddleSide: .left))
        XCTAssertEqual(bottom.currentThreshold, 0.18 * 1.15, accuracy: 0.0001)
        XCTAssertEqual(top.currentThreshold, 0.18 * 0.8, accuracy: 0.0001)
        // 切換槳側即時改變門檻，不重置計數
        bottom.setCalibration(ErgStrokeCalibration(wrist: .right, paddleSide: .left))
        XCTAssertEqual(bottom.currentThreshold, 0.18 * 0.8, accuracy: 0.0001)
        _ = top
    }

    func test_detector_smallAmplitude_topHandCounts_bottomHandRejects() {
        // 0.17g 正弦低通後峰值約 0.159g：上手門檻 0.144g 可計，下手門檻 0.207g 不計
        var top = ErgStrokeDetector(sensitivity: .medium,
                                    calibration: ErgStrokeCalibration(wrist: .left, paddleSide: .right))
        var bottom = ErgStrokeDetector(sensitivity: .medium,
                                       calibration: ErgStrokeCalibration(wrist: .left, paddleSide: .left))
        feedSineX(into: &top, spm: 60, durationSec: 15.0, amplitude: 0.17)
        feedSineX(into: &bottom, spm: 60, durationSec: 15.0, amplitude: 0.17)
        XCTAssertTrue(abs(top.strokeCount - 15) <= 1, "上手應計 15±1，實得 \(top.strokeCount)")
        XCTAssertEqual(bottom.strokeCount, 0)
    }

    func test_detector_mirroredWaveform_rightPaddle_countsSame() {
        // 右槳鏡像波形（x 軸翻號）+ 右槳校準，計數與左槳相同
        var left = ErgStrokeDetector(sensitivity: .medium,
                                     calibration: ErgStrokeCalibration(wrist: .left, paddleSide: .left))
        var right = ErgStrokeDetector(sensitivity: .medium,
                                      calibration: ErgStrokeCalibration(wrist: .right, paddleSide: .right))
        feedSineX(into: &left, spm: 60, durationSec: 15.0, amplitude: 0.8)
        feedSineX(into: &right, spm: 60, durationSec: 15.0, amplitude: -0.8)
        XCTAssertEqual(left.strokeCount, right.strokeCount)
    }

    func test_preferences_paddleSideRoundTripAndLegacyDefault() throws {
        let defaults = ergMakeDefaults()
        var prefs = ErgPreferences()
        prefs.paddleSide = .right
        prefs.save(to: defaults)
        XCTAssertEqual(ErgPreferences.load(from: defaults).paddleSide, .right)

        // 舊版 JSON 無 paddleSideRaw → 預設左槳
        let legacy = #"{"wristRaw": "right"}"#
        let decoded = try JSONDecoder().decode(ErgPreferences.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.paddleSide, .left)
        XCTAssertEqual(decoded.calibration.displayText, "左槳 · 手錶右手（上手）")
    }

    func test_watchCommand_paddleSideRoundTripAndSanitize() {
        let cmd = ErgWatchCommandMessage.setPaddleSide(.right)
        let decoded = ErgWatchCommandMessage(dictionary: cmd.dictionary())
        XCTAssertEqual(decoded?.commandKind, .setPaddleSide)
        XCTAssertEqual(decoded?.paddleSide, .right)

        let bogus = ErgWatchCommandMessage(kind: "setPaddleSide", paddleSideRaw: "middle")
        XCTAssertNil(ErgWatchCommandMessage(dictionary: bogus.dictionary())?.paddleSideRaw)
    }
}
