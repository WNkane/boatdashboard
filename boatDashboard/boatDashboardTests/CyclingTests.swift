import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private let base = Date(timeIntervalSinceReferenceDate: 810_000_000)
private func at(_ sec: Double) -> Date { base.addingTimeInterval(sec) }

private func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
private func le16s(_ v: Int16) -> [UInt8] { le16(UInt16(bitPattern: v)) }
private func le32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
}

private func makeDefaults(_ name: String = "CyclingTests") -> UserDefaults {
    let suite = "\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

/// 帶 flags 0x1FFF（所有欄位 + offset compensation indicator）的完整封包，共 34 bytes
private func fullPacket() -> [UInt8] {
    var b: [UInt8] = []
    b += le16(0x1FFF)
    b += le16s(321)                 // power
    b += [101]                      // balance → 50.5 %
    b += le16(96)                   // torque → 3.0 Nm
    b += le32(123_456) + le16(4096) // wheel
    b += le16(777) + le16(2048)     // crank
    b += le16s(500) + le16s(-20)    // extreme force
    b += le16s(64) + le16s(-32)     // extreme torque
    b += [0x12, 0x34, 0x56]         // extreme angles (UINT12 × 2)
    b += le16(10)                   // top dead spot
    b += le16(190)                  // bottom dead spot
    b += le16(42)                   // accumulated energy kJ
    return b
}

// MARK: - 0x2A63 Parser

final class CyclingPowerParserTests: XCTestCase {

    func test_minimalPacket_powerOnly() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0) + le16s(200))))
        XCTAssertEqual(m.instantaneousPowerWatts, 200)
        XCTAssertNil(m.pedalPowerBalancePercent)
        XCTAssertNil(m.accumulatedTorqueNm)
        XCTAssertNil(m.cumulativeWheelRevolutions)
        XCTAssertNil(m.cumulativeCrankRevolutions)
        XCTAssertFalse(m.hasCrankData)
        XCTAssertFalse(m.offsetCompensationIndicator)
    }

    func test_negativePower_parsedAsSigned_andClampedToZero() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0) + le16s(-100))))
        XCTAssertEqual(m.instantaneousPowerWatts, -100)
        XCTAssertEqual(CyclingPowerParser.clampedPowerWatts(m.instantaneousPowerWatts), 0)
    }

    func test_pedalBalance_withLeftReference() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0x0003) + le16s(250) + [100])))
        XCTAssertEqual(m.pedalPowerBalancePercent, 50.0)
        XCTAssertTrue(m.pedalBalanceReferenceIsLeft)
    }

    func test_pedalBalance_unknownReference() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0x0001) + le16s(250) + [99])))
        XCTAssertEqual(m.pedalPowerBalancePercent, 49.5)
        XCTAssertFalse(m.pedalBalanceReferenceIsLeft)
    }

    func test_accumulatedTorque_andSource() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0x000C) + le16s(180) + le16(64))))
        XCTAssertEqual(m.accumulatedTorqueNm, 2.0)
        XCTAssertTrue(m.accumulatedTorqueSourceIsCrank)
    }

    func test_crankOnly_offsetDirectlyAfterPower() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0x0020) + le16s(150) + le16(10) + le16(1024))))
        XCTAssertEqual(m.cumulativeCrankRevolutions, 10)
        XCTAssertEqual(m.lastCrankEventTime, 1024)
        XCTAssertTrue(m.hasCrankData)
    }

    func test_wheelAndCrank_crankOffsetShiftedBySixBytes() throws {
        let bytes = le16(0x0030) + le16s(150) + le32(0x0001_0203) + le16(2048) + le16(10) + le16(1024)
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(bytes)))
        XCTAssertEqual(m.cumulativeWheelRevolutions, 0x0001_0203)
        XCTAssertEqual(m.lastWheelEventTime, 2048)
        XCTAssertEqual(m.cumulativeCrankRevolutions, 10)
        XCTAssertEqual(m.lastCrankEventTime, 1024)
    }

    func test_balanceTorqueAndCrank_dynamicOffsets() throws {
        // flags: balance(1) + torque(2) + crank → crank 起點 = 4 + 1 + 2 = 7
        let bytes = le16(0x0025) + le16s(300) + [120] + le16(32) + le16(65_535) + le16(60_000)
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(bytes)))
        XCTAssertEqual(m.pedalPowerBalancePercent, 60.0)
        XCTAssertEqual(m.accumulatedTorqueNm, 1.0)
        XCTAssertEqual(m.cumulativeCrankRevolutions, 65_535)
        XCTAssertEqual(m.lastCrankEventTime, 60_000)
    }

    func test_allFlags_parsesEveryFieldAtCorrectOffset() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(fullPacket())))
        XCTAssertEqual(fullPacket().count, 34)
        XCTAssertEqual(m.instantaneousPowerWatts, 321)
        XCTAssertEqual(m.pedalPowerBalancePercent, 50.5)
        XCTAssertTrue(m.pedalBalanceReferenceIsLeft)
        XCTAssertEqual(m.accumulatedTorqueNm, 3.0)
        XCTAssertTrue(m.accumulatedTorqueSourceIsCrank)
        XCTAssertEqual(m.cumulativeWheelRevolutions, 123_456)
        XCTAssertEqual(m.lastWheelEventTime, 4096)
        XCTAssertEqual(m.cumulativeCrankRevolutions, 777)
        XCTAssertEqual(m.lastCrankEventTime, 2048)
        XCTAssertEqual(m.accumulatedEnergyKJ, 42)
        XCTAssertTrue(m.offsetCompensationIndicator)
    }

    func test_energyOnly_afterSkippedUnusedFields() throws {
        // 只宣告 dead spot 角度 + energy：energy 必須在跳過 4 bytes 後讀取
        let bytes = le16(0x0E00) + le16s(100) + le16(10) + le16(190) + le16(7)
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(bytes)))
        XCTAssertEqual(m.accumulatedEnergyKJ, 7)
    }

    func test_truncatedAtEveryLength_isRejected() {
        let full = fullPacket()
        for len in 0..<full.count {
            XCTAssertNil(CyclingPowerParser.parse(Data(full.prefix(len))), "長度 \(len) 應拒收")
        }
        XCTAssertNotNil(CyclingPowerParser.parse(Data(full)))
    }

    func test_truncatedDeclaredCrank_isRejected() {
        XCTAssertNil(CyclingPowerParser.parse(Data(le16(0x0020) + le16s(150) + le16(10))))
        XCTAssertNil(CyclingPowerParser.parse(Data(le16(0x0010) + le16s(150) + le32(1))))
        XCTAssertNil(CyclingPowerParser.parse(Data(le16(0x0001) + le16s(150))))
    }

    func test_trailingBytes_ignored() throws {
        let m = try XCTUnwrap(CyclingPowerParser.parse(Data(le16(0) + le16s(99) + [0xAA, 0xBB])))
        XCTAssertEqual(m.instantaneousPowerWatts, 99)
    }

    func test_implausiblePower_rejected() {
        XCTAssertNil(CyclingPowerParser.parse(Data(le16(0) + le16s(3001))))
        XCTAssertNotNil(CyclingPowerParser.parse(Data(le16(0) + le16s(3000))))
    }
}

// MARK: - Feature / Control Point

final class CyclingPowerControlPointTests: XCTestCase {

    func test_feature_offsetCompensationBit9() throws {
        let supported = try XCTUnwrap(CyclingPowerFeature.parse(Data(le32(1 << 9))))
        XCTAssertTrue(supported.offsetCompensationSupported)
        let notSupported = try XCTUnwrap(CyclingPowerFeature.parse(Data(le32(1 << 3))))
        XCTAssertFalse(notSupported.offsetCompensationSupported)
        XCTAssertTrue(notSupported.crankRevolutionDataSupported)
        XCTAssertNil(CyclingPowerFeature.parse(Data([0x00, 0x02, 0x00])))
    }

    func test_request_isOpCode0x0C() {
        XCTAssertEqual(CyclingPowerControlPoint.startOffsetCompensationRequest, Data([0x0C]))
    }

    func test_response_success_withSignedOffset() throws {
        let r = try XCTUnwrap(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C, 0x01] + le16s(-5))))
        XCTAssertEqual(r.requestOpCode, 0x0C)
        XCTAssertEqual(r.result, .success)
        XCTAssertEqual(r.offsetParameter, -5)
    }

    func test_response_success_withoutParameter() throws {
        let r = try XCTUnwrap(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C, 0x01])))
        XCTAssertEqual(r.result, .success)
        XCTAssertNil(r.offsetParameter)
    }

    func test_response_notSupported_andUnknownCodes() throws {
        XCTAssertEqual(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C, 0x02]))?.result, .opCodeNotSupported)
        XCTAssertEqual(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C, 0x04]))?.result, .operationFailed)
        let unknown = try XCTUnwrap(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C, 0x09])))
        XCTAssertNil(unknown.result)
        XCTAssertEqual(unknown.rawResult, 0x09)
    }

    func test_response_malformed_returnsNil() {
        XCTAssertNil(CyclingPowerControlPoint.parseResponse(Data()))
        XCTAssertNil(CyclingPowerControlPoint.parseResponse(Data([0x0C, 0x01, 0x01])))
        XCTAssertNil(CyclingPowerControlPoint.parseResponse(Data([0x20, 0x0C])))
    }
}

// MARK: - Crank Cadence (wrap / 歸零)

final class CrankCadenceCalculatorTests: XCTestCase {

    func test_firstPacketOnlyBaseline_thenRpm() {
        var c = CrankCadenceCalculator()
        XCTAssertFalse(c.hasReceivedData)
        XCTAssertEqual(c.ingest(revolutions: 100, eventTime: 1000, receivedAt: at(0)), 0)
        XCTAssertTrue(c.hasReceivedData)
        XCTAssertEqual(c.ingest(revolutions: 101, eventTime: 2024, receivedAt: at(1)), 60)
        XCTAssertEqual(c.ingest(revolutions: 103, eventTime: 3048, receivedAt: at(2)), 120)
    }

    func test_uint16Wrap_onRevolutionsAndEventTime() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 65_535, eventTime: 65_000, receivedAt: at(0))
        // 圈數 65535 → 1（+2），時間 65000 → 488（+1024）
        XCTAssertEqual(c.ingest(revolutions: 1, eventTime: 488, receivedAt: at(1)), 120)
    }

    func test_noNewCrankEvent_forThreeSeconds_dropsToZero() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 10, eventTime: 0, receivedAt: at(0))
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(1)), 60)
        // 滑行：圈數 / 事件時間不變
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(2)), 60)
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(3.9)), 60)
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(4)), 0)
        // 恢復踩踏
        XCTAssertEqual(c.ingest(revolutions: 12, eventTime: 2048, receivedAt: at(5)), 60)
    }

    func test_rpmNow_zeroWhenPacketsStop() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 0, eventTime: 0, receivedAt: at(0))
        c.ingest(revolutions: 1, eventTime: 1024, receivedAt: at(1))
        XCTAssertEqual(c.rpm(now: at(3.5)), 60)
        XCTAssertEqual(c.rpm(now: at(4)), 0)
    }

    func test_implausibleDelta_ignored_keepsPreviousRpm() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 0, eventTime: 0, receivedAt: at(0))
        c.ingest(revolutions: 1, eventTime: 1024, receivedAt: at(1))
        // 10 圈 / 0.1 秒 = 6000 rpm → 不採用
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1126, receivedAt: at(1.5)), 60)
    }

    func test_longPacketGap_resetsBaseline() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 0, eventTime: 0, receivedAt: at(0))
        c.ingest(revolutions: 1, eventTime: 1024, receivedAt: at(1))
        XCTAssertEqual(c.ingest(revolutions: 80, eventTime: 50_000, receivedAt: at(100)), 0)
        XCTAssertEqual(c.ingest(revolutions: 81, eventTime: 51_024, receivedAt: at(101)), 60)
    }

    func test_longCoastWithContinuousPackets_eventTimeWrap_noFakeSpike() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 10, eventTime: 0, receivedAt: at(0))
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(1)), 60)
        // 滑行 64 秒：封包每秒持續到達（間隔 < maxPacketGapSec），圈數 / 事件時間不變
        for t in 2...65 {
            XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(Double(t))), t >= 4 ? 0 : 60)
        }
        // 真實事件間隔 64.5 秒 = 66048 ticks → 回繞後 eventTime = 1536，若直接相減會得到 512 ticks = 120 rpm 假尖峰
        let wrappedTime = UInt16(truncatingIfNeeded: 1024 + 66_048)
        XCTAssertEqual(wrappedTime, 1536)
        XCTAssertEqual(c.ingest(revolutions: 12, eventTime: wrappedTime, receivedAt: at(65.5)), 0)
        XCTAssertEqual(c.rpm(now: at(65.5)), 0)
        // 下一圈起以新基準恢復正常推算
        XCTAssertEqual(c.ingest(revolutions: 13, eventTime: wrappedTime &+ 1024, receivedAt: at(66.5)), 60)
        XCTAssertEqual(c.rpm(now: at(66.6)), 60)
    }

    func test_coastWithinWrapWindow_stillComputesFromEventTime() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 10, eventTime: 0, receivedAt: at(0))
        c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(1))
        for t in 2...30 { c.ingest(revolutions: 11, eventTime: 1024, receivedAt: at(Double(t))) }
        // 30 秒滑行後一圈：事件時間差 30 秒（未回繞）→ 2 rpm，屬真實值
        XCTAssertEqual(c.ingest(revolutions: 12, eventTime: 1024 + 30 * 1024, receivedAt: at(31)), 2)
        XCTAssertEqual(c.ingest(revolutions: 13, eventTime: 1024 + 31 * 1024, receivedAt: at(32)), 60)
    }

    func test_persistentImplausibleRpm_doesNotRefreshStaleTimer() {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 0, eventTime: 0, receivedAt: at(0))
        XCTAssertEqual(c.ingest(revolutions: 1, eventTime: 1024, receivedAt: at(1)), 60)
        // 每包 +10 圈 / +0.1 秒 ≈ 6000 rpm：持續異常，不得無限延長上一個有效值
        XCTAssertEqual(c.ingest(revolutions: 11, eventTime: 1126, receivedAt: at(2)), 60)
        XCTAssertEqual(c.ingest(revolutions: 21, eventTime: 1228, receivedAt: at(3)), 60)
        XCTAssertEqual(c.rpm(now: at(3.5)), 60)
        XCTAssertEqual(c.ingest(revolutions: 31, eventTime: 1330, receivedAt: at(4)), 0)
        XCTAssertEqual(c.rpm(now: at(4)), 0)
        // 有圈數但時間差為 0 也同樣不刷新
        XCTAssertEqual(c.ingest(revolutions: 32, eventTime: 1330, receivedAt: at(5)), 0)
        // 恢復合理資料後立即採用
        XCTAssertEqual(c.ingest(revolutions: 33, eventTime: 2354, receivedAt: at(6)), 60)
    }

    func test_cscCrankFields_boundsChecked() {
        XCTAssertNil(BluetoothCadenceManager.crankFields(Data([0x01] + le32(5) + le16(1))))  // wheel only
        let crankOnly = BluetoothCadenceManager.crankFields(Data([0x02] + le16(7) + le16(1024)))
        XCTAssertEqual(crankOnly?.revolutions, 7)
        XCTAssertEqual(crankOnly?.eventTime, 1024)
        let both = BluetoothCadenceManager.crankFields(Data([0x03] + le32(5) + le16(1) + le16(8) + le16(2048)))
        XCTAssertEqual(both?.revolutions, 8)
        XCTAssertEqual(both?.eventTime, 2048)
        XCTAssertNil(BluetoothCadenceManager.crankFields(Data([0x03] + le32(5) + le16(1) + le16(8))))
        XCTAssertNil(BluetoothCadenceManager.crankFields(Data()))
    }
}

// MARK: - Sensor Fusion（歸零 / 來源優先序）

final class CyclingSensorFusionTests: XCTestCase {

    private func calculator(rpmAt t: Double) -> CrankCadenceCalculator {
        var c = CrankCadenceCalculator()
        c.ingest(revolutions: 0, eventTime: 0, receivedAt: at(t - 1))
        c.ingest(revolutions: 1, eventTime: 1024, receivedAt: at(t))
        return c
    }

    func test_power_nilWithoutSensor_zeroWhenStale() {
        XCTAssertNil(CyclingSensorFusion.powerWatts(isConnected: false, lastPacketAt: at(0), latestWatts: 200, now: at(0)))
        XCTAssertEqual(CyclingSensorFusion.powerWatts(isConnected: true, lastPacketAt: at(0), latestWatts: 200, now: at(2.9)), 200)
        XCTAssertEqual(CyclingSensorFusion.powerWatts(isConnected: true, lastPacketAt: at(0), latestWatts: 200, now: at(3)), 0)
        XCTAssertEqual(CyclingSensorFusion.powerWatts(isConnected: true, lastPacketAt: nil, latestWatts: nil, now: at(0)), 0)
        XCTAssertEqual(CyclingSensorFusion.powerWatts(isConnected: true, lastPacketAt: at(0), latestWatts: -40, now: at(1)), 0)
    }

    func test_cadence_cscPreferredOverPowerMeter() {
        let csc = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(10), calculator: calculator(rpmAt: 10))
        var pmCalc = CrankCadenceCalculator()
        pmCalc.ingest(revolutions: 0, eventTime: 0, receivedAt: at(9))
        pmCalc.ingest(revolutions: 2, eventTime: 1024, receivedAt: at(10))   // 120 rpm
        let pm = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(10), calculator: pmCalc)
        XCTAssertEqual(CyclingSensorFusion.cadence(csc: csc, powerMeter: pm, now: at(10.5)),
                       CyclingCadenceReading(rpm: 60, source: .csc))
    }

    func test_cadence_staleCsc_zeroes_doesNotMixPowerMeterValue() {
        let csc = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(10), calculator: calculator(rpmAt: 10))
        let pm  = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(13), calculator: calculator(rpmAt: 13))
        XCTAssertEqual(CyclingSensorFusion.cadence(csc: csc, powerMeter: pm, now: at(13)),
                       CyclingCadenceReading(rpm: 0, source: .csc))
    }

    func test_cadence_fallsBackToPowerMeter_whenCscAbsentOrNoCrankData() {
        let pm = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(10), calculator: calculator(rpmAt: 10))
        let disconnected = CyclingSensorFusion.CadenceInput(isConnected: false, lastPacketAt: nil, calculator: CrankCadenceCalculator())
        XCTAssertEqual(CyclingSensorFusion.cadence(csc: disconnected, powerMeter: pm, now: at(10)),
                       CyclingCadenceReading(rpm: 60, source: .powerMeter))
        let wheelOnlyCsc = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: nil, calculator: CrankCadenceCalculator())
        XCTAssertEqual(CyclingSensorFusion.cadence(csc: wheelOnlyCsc, powerMeter: pm, now: at(10))?.source, .powerMeter)
    }

    func test_cadence_nilWithoutAnySource_andPowerMeterStaleZero() {
        let none = CyclingSensorFusion.CadenceInput(isConnected: false, lastPacketAt: nil, calculator: CrankCadenceCalculator())
        XCTAssertNil(CyclingSensorFusion.cadence(csc: none, powerMeter: none, now: at(0)))
        let pm = CyclingSensorFusion.CadenceInput(isConnected: true, lastPacketAt: at(10), calculator: calculator(rpmAt: 10))
        XCTAssertEqual(CyclingSensorFusion.cadence(csc: none, powerMeter: pm, now: at(13))?.rpm, 0)
    }
}

// MARK: - 3s / NP / IF / TSS / Zone

final class CyclingPowerMetricsTests: XCTestCase {

    func test_threeSecondAverage_includesZeros() {
        var a = RollingPowerAverage(windowSize: 3)
        XCTAssertNil(a.average)
        a.add(300)
        XCTAssertEqual(a.average, 300)
        a.add(0)
        a.add(0)
        XCTAssertEqual(a.average, 100)
        a.add(300)
        XCTAssertEqual(a.average, 100)   // [0, 0, 300]
        a.add(-50)                        // 負值以 0 計
        XCTAssertEqual(a.average, 100)   // [0, 300, 0]
        a.reset()
        XCTAssertNil(a.average)
    }

    func test_np_nilUntilThirtySamples() {
        var np = NormalizedPowerCalculator()
        for _ in 0..<29 { np.add(250) }
        XCTAssertNil(np.normalizedPower)
        np.add(250)
        XCTAssertEqual(np.normalizedPower!, 250, accuracy: 1e-9)
    }

    func test_np_constantPower_oneHourAtFTP_givesIF1_TSS100() {
        var np = NormalizedPowerCalculator()
        for _ in 0..<3600 { np.add(200) }
        let value = np.normalizedPower!
        XCTAssertEqual(value, 200, accuracy: 1e-9)
        XCTAssertEqual(np.averagePower!, 200, accuracy: 1e-9)
        XCTAssertEqual(np.maxPower, 200)
        XCTAssertEqual(TrainingLoad.intensityFactor(normalizedPower: value, ftpWatts: 200)!, 1.0, accuracy: 1e-9)
        XCTAssertEqual(TrainingLoad.trainingStressScore(durationSec: Double(np.sampleCount),
                                                        normalizedPower: value, ftpWatts: 200)!, 100, accuracy: 1e-6)
    }

    func test_np_stepChange_matchesCogganDefinition() {
        // 30 秒 100 W + 30 秒 200 W → 共 31 個 30 秒滑動平均：100 + j·100/30（j = 0…30）
        var np = NormalizedPowerCalculator()
        for _ in 0..<30 { np.add(100) }
        for _ in 0..<30 { np.add(200) }
        let rolling = (0...30).map { 100.0 + Double($0) * 100.0 / 30.0 }
        let expected = pow(rolling.map { pow($0, 4) }.reduce(0, +) / Double(rolling.count), 0.25)
        XCTAssertEqual(np.normalizedPower!, expected, accuracy: 1e-9)
        XCTAssertEqual(np.normalizedPower!, 158.3, accuracy: 1.5)   // 手算近似值（數量級檢查）
        XCTAssertEqual(np.averagePower!, 150, accuracy: 1e-9)       // 平均功率 150，NP > 平均
    }

    func test_np_variablePower_higherThanAverage() {
        // 30 秒 400 W / 30 秒 0 W 交替 10 分鐘：平均 200 W，NP 明顯高於平均
        var np = NormalizedPowerCalculator()
        for i in 0..<600 { np.add((i / 30) % 2 == 0 ? 400 : 0) }
        XCTAssertEqual(np.averagePower!, 200, accuracy: 1e-9)
        XCTAssertGreaterThan(np.normalizedPower!, 230)
    }

    func test_tss_knownValues() {
        XCTAssertEqual(TrainingLoad.trainingStressScore(durationSec: 1800, normalizedPower: 250, ftpWatts: 250)!, 50, accuracy: 1e-9)
        // IF 0.8 × 1 小時 = 64
        XCTAssertEqual(TrainingLoad.trainingStressScore(durationSec: 3600, normalizedPower: 160, ftpWatts: 200)!, 64, accuracy: 1e-9)
        XCTAssertEqual(TrainingLoad.intensityFactor(normalizedPower: 160, ftpWatts: 200)!, 0.8, accuracy: 1e-12)
        XCTAssertNil(TrainingLoad.trainingStressScore(durationSec: 3600, normalizedPower: nil, ftpWatts: 200))
        XCTAssertNil(TrainingLoad.intensityFactor(normalizedPower: 200, ftpWatts: 0))
    }

    func test_percentFTP_andZones() {
        XCTAssertEqual(TrainingLoad.percentFTP(watts: 198, ftpWatts: 180)!, 110, accuracy: 1e-9)
        XCTAssertNil(TrainingLoad.percentFTP(watts: nil, ftpWatts: 180))
        XCTAssertEqual(PowerZone.zone(percentFTP: 0), .z1)
        XCTAssertEqual(PowerZone.zone(percentFTP: 55), .z1)
        XCTAssertEqual(PowerZone.zone(percentFTP: 55.1), .z2)
        XCTAssertEqual(PowerZone.zone(percentFTP: 75), .z2)
        XCTAssertEqual(PowerZone.zone(percentFTP: 90), .z3)
        XCTAssertEqual(PowerZone.zone(percentFTP: 105), .z4)
        XCTAssertEqual(PowerZone.zone(percentFTP: 106), .z5)
        XCTAssertEqual(PowerZone.zone(percentFTP: 120), .z5)
        XCTAssertEqual(PowerZone.zone(percentFTP: 150), .z6)
        XCTAssertEqual(PowerZone.zone(percentFTP: 151), .z7)
        XCTAssertEqual(PowerZone.zone(watts: 180, ftpWatts: 180), .z4)
        XCTAssertNil(PowerZone.zone(watts: nil, ftpWatts: 180))
    }
}

// MARK: - 超功率警戒狀態機

final class PowerOverThresholdAlertTests: XCTestCase {

    private func engine(sustain: Double = 5, cooldown: Double = 30) -> PowerOverThresholdAlertEngine {
        PowerOverThresholdAlertEngine(config: PowerOverThresholdAlertConfig(thresholdWatts: 200,
                                                                            sustainSec: sustain,
                                                                            cooldownSec: cooldown))
    }

    func test_announcesAfterSustain_thenCooldown_thenRepeats() {
        var e = engine()
        var announcedAt: [Int] = []
        for t in 0..<40 {
            let d = e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 250)
            if d.shouldAnnounce { announcedAt.append(t) }
            if t == 3 { XCTAssertFalse(d.isSustainedOver) }
            if t == 4 { XCTAssertTrue(d.isSustainedOver) }
        }
        XCTAssertEqual(announcedAt, [4, 34])
    }

    func test_equalToThreshold_isNotOver() {
        var e = engine()
        for t in 0..<10 {
            XCTAssertFalse(e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 200).isSustainedOver)
        }
    }

    func test_dipBelowThreshold_restartsCount() {
        var e = engine()
        var announcedAt: [Int] = []
        for t in 0..<12 {
            let p: Double = t == 4 ? 150 : 250
            if e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: p).shouldAnnounce { announcedAt.append(t) }
        }
        XCTAssertEqual(announcedAt, [9])
    }

    func test_missingPower_resetsCount() {
        var e = engine()
        for t in 0..<4 { _ = e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 250) }
        XCTAssertEqual(e.ingest(timestamp: at(4), threeSecPowerWatts: nil).consecutiveOverSec, 0)
        XCTAssertEqual(e.ingest(timestamp: at(5), threeSecPowerWatts: 250).consecutiveOverSec, 1)
    }

    func test_sampleGap_restartsCount_andDuplicateIgnored() {
        var e = engine()
        _ = e.ingest(timestamp: at(0), threeSecPowerWatts: 250)
        _ = e.ingest(timestamp: at(1), threeSecPowerWatts: 250)
        let dup = e.ingest(timestamp: at(1.2), threeSecPowerWatts: 250)
        XCTAssertTrue(dup.sampleIgnored)
        XCTAssertEqual(dup.consecutiveOverSec, 2)
        XCTAssertEqual(e.ingest(timestamp: at(5), threeSecPowerWatts: 250).consecutiveOverSec, 1)
    }

    func test_clockRollback_resetsAndKeepsWorking() {
        var e = engine()
        for t in 0..<3 { _ = e.ingest(timestamp: at(1000 + Double(t)), threeSecPowerWatts: 250) }
        var announced = false
        for t in 0..<5 {
            let d = e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 250)
            XCTAssertFalse(d.sampleIgnored)
            announced = announced || d.shouldAnnounce
        }
        XCTAssertTrue(announced)
    }

    func test_resetWindow_keepsCooldown() {
        var e = engine()
        for t in 0..<5 { _ = e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 250) }
        XCTAssertEqual(e.lastAlertAt, at(4))
        e.resetWindow()
        var announced = false
        for t in 10..<20 {
            announced = announced || e.ingest(timestamp: at(Double(t)), threeSecPowerWatts: 250).shouldAnnounce
        }
        XCTAssertFalse(announced, "冷卻 30 秒內（至 t=34）不得重播")
    }
}

// MARK: - 定時補給狀態機

final class CyclingFuelingReminderTests: XCTestCase {

    func test_intervals_andCombinedDue() {
        var r = CyclingFuelingReminder(config: CyclingFuelingReminderConfig(drinkIntervalSec: 900, gelIntervalSec: 2700))
        XCTAssertEqual(r.ingest(movingSec: 899), [])
        XCTAssertEqual(r.ingest(movingSec: 900), [.drink])
        XCTAssertEqual(r.ingest(movingSec: 901), [])
        XCTAssertEqual(r.remainingSec(.drink, movingSec: 1000), 800)
        XCTAssertEqual(r.remainingSec(.gel, movingSec: 1000), 1700)
        XCTAssertEqual(r.ingest(movingSec: 1800), [.drink])
        XCTAssertEqual(r.ingest(movingSec: 2700), [.drink, .gel])
        XCTAssertEqual(r.nextDrinkAtSec, 3600)
        XCTAssertEqual(r.nextGelAtSec, 5400)
    }

    func test_jumpOverSeveralIntervals_announcesOnce_andAdvances() {
        var r = CyclingFuelingReminder(config: CyclingFuelingReminderConfig(drinkIntervalSec: 900, gelIntervalSec: nil))
        XCTAssertEqual(r.ingest(movingSec: 2000), [.drink])
        XCTAssertEqual(r.nextDrinkAtSec, 2700)
        XCTAssertEqual(r.ingest(movingSec: 2100), [])
    }

    func test_disabled_neverFires() {
        var r = CyclingFuelingReminder(config: CyclingFuelingReminderConfig(drinkIntervalSec: nil, gelIntervalSec: nil))
        XCTAssertEqual(r.ingest(movingSec: 100_000), [])
        XCTAssertNil(r.remainingSec(.drink, movingSec: 0))
        XCTAssertNil(r.remainingSec(.gel, movingSec: 0))
    }

    func test_movingTimeGoingBackwards_orNonFinite_ignored() {
        var r = CyclingFuelingReminder(config: CyclingFuelingReminderConfig(drinkIntervalSec: 900, gelIntervalSec: nil))
        _ = r.ingest(movingSec: 500)
        XCTAssertEqual(r.ingest(movingSec: 100), [])
        XCTAssertEqual(r.ingest(movingSec: .nan), [])
        XCTAssertEqual(r.ingest(movingSec: 900), [.drink])
    }

    func test_announcementText_andPriority() {
        XCTAssertEqual(CyclingAnnouncement.fueling([.drink, .gel]).text, "補給時間，請吃能量膠並補水")
        XCTAssertEqual(CyclingAnnouncement.fueling([.gel]).text, "補給時間，請吃能量膠")
        XCTAssertEqual(CyclingAnnouncement.fueling([.drink]).text, "補水時間，請喝水")
        XCTAssertEqual(CyclingAnnouncement.overPower(watts: 260, thresholdWatts: 198).text,
                       "功率過高，目前260瓦，超過門檻198瓦，請降低強度")
        XCTAssertEqual(CyclingAnnouncement.overPower(watts: 1, thresholdWatts: 1).priority, .high)
        XCTAssertEqual(CyclingAnnouncement.fueling([.drink]).priority, .high)
        XCTAssertEqual(CyclingAnnouncement.start.priority, .low)
    }
}

// MARK: - Preferences

final class CyclingPreferencesTests: XCTestCase {

    func test_defaults_andDecodeMissingFields() throws {
        let p = CyclingPreferences()
        XCTAssertEqual(p.ftpWatts, 180)
        XCTAssertEqual(p.overPowerThresholdWatts, 198, accuracy: 1e-9)
        XCTAssertEqual(try JSONDecoder().decode(CyclingPreferences.self, from: Data("{}".utf8)), p)
        let clamped = try JSONDecoder().decode(CyclingPreferences.self, from: Data(#"{"ftpWatts":9999,"drinkIntervalMin":1}"#.utf8))
        XCTAssertEqual(clamped.ftpWatts, CyclingPreferences.ftpRange.upperBound)
        XCTAssertEqual(clamped.drinkIntervalMin, CyclingPreferences.drinkIntervalRange.lowerBound)
    }

    func test_reminderConfig_disabledIsNil() {
        var p = CyclingPreferences()
        p.drinkReminderEnabled = false
        XCTAssertNil(p.fuelingReminderConfig.drinkIntervalSec)
        XCTAssertEqual(p.fuelingReminderConfig.gelIntervalSec, 2700)
    }

    func test_store_persistsCyclingPreferences_separatelyFromRunning() {
        let d = makeDefaults()
        let store = SportSettingsStore(defaults: d)
        store.cycling.ftpWatts = 250
        store.running.highHRThresholdBpm = 181
        let reloaded = SportSettingsStore(defaults: d)
        XCTAssertEqual(reloaded.cycling.ftpWatts, 250)
        XCTAssertEqual(reloaded.running.highHRThresholdBpm, 181)
    }
}

// MARK: - Cycling Session Controller

final class CyclingSessionControllerTests: XCTestCase {

    private var spoken: [CyclingAnnouncement] = []

    override func setUp() {
        super.setUp()
        spoken = []
    }

    private func makeController() -> CyclingSessionController {
        // 每個測試使用獨立 checkpoint 儲存，避免殘留 checkpoint 擋下下一場開始
        let c = CyclingSessionController(checkpointStore: CyclingCheckpointStore(defaults: makeDefaults()))
        c.onAnnouncement = { [weak self] in self?.spoken.append($0) }
        c.onStopAnnouncements = {}
        return c
    }

    private func prefs(ftp: Int = 200, overPct: Int = 100, sustain: Int = 5,
                       drink: Bool = false, gel: Bool = false) -> CyclingPreferences {
        CyclingPreferences(ftpWatts: ftp, overPowerAlertEnabled: true, overPowerPercentFTP: overPct,
                           overPowerSustainSec: sustain, overPowerCooldownSec: 180,
                           drinkReminderEnabled: drink, drinkIntervalMin: 5,
                           gelReminderEnabled: gel, gelIntervalMin: 10)
    }

    func test_start_isExclusive_andAnnounces() {
        let c = makeController()
        XCTAssertTrue(c.start(preferences: prefs(), now: at(0)))
        XCTAssertFalse(c.start(preferences: prefs(), now: at(1)))
        XCTAssertEqual(c.phase, .running)
        XCTAssertEqual(spoken, [.start])
    }

    func test_tick_publishesThreeSecPercentZone_andNP() {
        let c = makeController()
        c.start(preferences: prefs(ftp: 200, overPct: 200), now: at(0))
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: 300, cadence: nil, heartRateBpm: 150))
        c.tick(now: at(2), input: CyclingTickInput(powerWatts: 0, cadence: nil, heartRateBpm: 150))
        c.tick(now: at(3), input: CyclingTickInput(powerWatts: 0, cadence: nil, heartRateBpm: 150))
        XCTAssertEqual(c.threeSecPowerWatts!, 100, accuracy: 1e-9)
        XCTAssertEqual(c.percentFTP!, 50, accuracy: 1e-9)
        XCTAssertEqual(c.powerZone, .z1)
        XCTAssertNil(c.normalizedPowerWatts)
        for t in 4...40 {
            c.tick(now: at(Double(t)), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: nil))
        }
        XCTAssertNotNil(c.normalizedPowerWatts)
        XCTAssertNotNil(c.intensityFactor)
        XCTAssertNotNil(c.trainingStressScore)
    }

    func test_noPowerMeter_threeSecIsNil() {
        let c = makeController()
        c.start(preferences: prefs(), now: at(0))
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: 250, cadence: nil, heartRateBpm: nil))
        c.tick(now: at(2), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        XCTAssertNil(c.threeSecPowerWatts)
        XCTAssertNil(c.powerZone)
    }

    func test_powerStatusHint_noFalseNotConnected_onFirstSecondOrPause() {
        let c = makeController()
        XCTAssertNil(c.powerStatusHint)                       // 未開始
        c.start(preferences: prefs(), now: at(0))
        XCTAssertNil(c.threeSecPowerWatts)
        XCTAssertNil(c.powerStatusHint)                       // 首個 tick 前：狀態未知，不顯示「未連接」
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: nil))
        XCTAssertNil(c.powerStatusHint)                       // 有數值
        c.pause(now: at(1))
        XCTAssertNil(c.threeSecPowerWatts)
        XCTAssertEqual(c.powerStatusHint, "已暫停，功率暫停計算")
        c.tick(now: at(2), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: nil))
        XCTAssertEqual(c.powerStatusHint, "已暫停，功率暫停計算")
        c.resume(now: at(3))
        XCTAssertEqual(c.powerStatusHint, "等待功率資料…")      // 已連線、視窗剛清空
        c.tick(now: at(4), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        XCTAssertEqual(c.powerStatusHint, "未連接功率計")       // tick 明確回報無功率計
        c.tick(now: at(5), input: CyclingTickInput(powerWatts: 0, cadence: nil, heartRateBpm: nil))
        XCTAssertNil(c.powerStatusHint)                       // 連線但無封包 → 0 W，屬有效數值
    }

    func test_gpsGapNoticeText_cyclingSpecific_noMileMarkerCalibration() {
        XCTAssertFalse(CyclingSessionController.gpsGapNoticeText.contains("里程牌"))
        XCTAssertNotEqual(CyclingSessionController.gpsGapNoticeText, DistancePipeline.gpsGapNoticeText)
    }

    func test_overPowerAlert_announcedViaController() {
        let c = makeController()
        c.start(preferences: prefs(ftp: 200, overPct: 100, sustain: 5), now: at(0))
        for t in 1...6 {
            c.tick(now: at(Double(t)), input: CyclingTickInput(powerWatts: 300, cadence: nil, heartRateBpm: nil))
        }
        XCTAssertEqual(spoken.filter { if case .overPower = $0 { return true } else { return false } },
                       [.overPower(watts: 300, thresholdWatts: 200)])
        XCTAssertTrue(c.isOverPowerSustained)
    }

    func test_fuelingReminder_usesMovingTime_excludingPause() {
        let c = makeController()
        c.start(preferences: prefs(drink: true), now: at(0))
        c.tick(now: at(100), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        c.pause(now: at(100))
        c.tick(now: at(200), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        c.resume(now: at(200))
        // 移動時間 = 299 秒：尚未到 5 分鐘
        c.tick(now: at(399), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        XCTAssertFalse(spoken.contains(.fueling([.drink])))
        XCTAssertEqual(c.nextDrinkInSec!, 1, accuracy: 1e-9)
        c.tick(now: at(400), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        XCTAssertTrue(spoken.contains(.fueling([.drink])))
    }

    func test_pause_doesNotAccumulatePower() {
        let c = makeController()
        c.start(preferences: prefs(), now: at(0))
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: nil))
        c.pause(now: at(1))
        c.tick(now: at(2), input: CyclingTickInput(powerWatts: 500, cadence: nil, heartRateBpm: nil))
        XCTAssertEqual(c.np.sampleCount, 1)
        XCTAssertNil(c.threeSecPowerWatts)
    }

    func test_distance_viaRoadCyclingPipeline_acceptsBikeSpeed() {
        let c = makeController()
        c.start(preferences: prefs(), now: at(0))
        let step = 12.0   // 12 m/s：超過跑步上限 7.5，公路車 28 可接受
        let f1 = DistanceFix(timestamp: at(1), latitude: 25, longitude: 121.5, horizontalAccuracy: 5, speedMps: step)
        let f2 = DistanceFix(timestamp: at(2), latitude: 25 + step / 111_195, longitude: 121.5,
                             horizontalAccuracy: 5, speedMps: step)
        XCTAssertEqual(c.ingest(fix: f1, now: at(1)), .referenceSet)
        guard case .accepted? = c.ingest(fix: f2, now: at(2)) else { return XCTFail("應接受") }
        XCTAssertEqual(c.distanceMeters, step, accuracy: 0.2)
        XCTAssertEqual(c.stats.maxSpeedKmh, step * 3.6, accuracy: 1e-9)
    }

    func test_finish_summary_andReentrancy() {
        let c = makeController()
        c.start(preferences: prefs(ftp: 200, overPct: 200), now: at(0))
        for t in 1...60 {
            c.tick(now: at(Double(t)), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: 140))
        }
        let s = c.finish(now: at(60))
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.ftpWatts, 200)
        XCTAssertEqual(s?.averagePowerWatts ?? 0, 200, accuracy: 1e-9)
        XCTAssertEqual(s?.maxPowerWatts, 200)
        XCTAssertEqual(s?.normalizedPowerWatts ?? 0, 200, accuracy: 1e-9)
        XCTAssertEqual(s?.intensityFactor ?? 0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s?.trainingStressScore ?? 0, 100.0 * 60 / 3600, accuracy: 1e-9)
        XCTAssertEqual(s?.averageHeartRate, 140)
        XCTAssertEqual(s?.powerSampleSec, 60)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertNil(c.finish(now: at(61)))
        XCTAssertEqual(spoken.last, .finish)
    }

    func test_finish_withoutPowerMeter_powerFieldsNil() {
        let c = makeController()
        c.start(preferences: prefs(), now: at(0))
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: nil, cadence: nil, heartRateBpm: nil))
        let s = c.finish(now: at(2))
        XCTAssertNil(s?.averagePowerWatts)
        XCTAssertNil(s?.maxPowerWatts)
        XCTAssertNil(s?.normalizedPowerWatts)
        XCTAssertNil(s?.trainingStressScore)
    }

    func test_discard_resetsState() {
        let c = makeController()
        c.start(preferences: prefs(), now: at(0))
        c.tick(now: at(1), input: CyclingTickInput(powerWatts: 200, cadence: nil, heartRateBpm: nil))
        c.discard()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertNil(c.threeSecPowerWatts)
        XCTAssertEqual(c.np.sampleCount, 0)
        XCTAssertTrue(c.start(preferences: prefs(), now: at(10)))
    }
}

// MARK: - SwiftData

final class CyclingPersistenceTests: XCTestCase {

    func test_insertCyclingActivity_savesPowerSummaryAndPerSecondPower_idempotent() throws {
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let points = (0..<3).map { i in
            PendingDataPoint(timestamp: at(Double(i)), speedKmh: 30, cadenceSpm: 90, heartRateBpm: 150,
                             latitude: 25, longitude: 121.5, altitudeMeters: 10,
                             powerWatts: i == 2 ? nil : 200 + i)
        }
        let summary = CyclingSessionSummary(activityUUID: UUID(), startedAt: at(0), endedAt: at(3),
                                            distanceMeters: 25, movingDurationSec: 3, elapsedDurationSec: 3,
                                            gpsGapTotalSec: 0, maxSpeedKmh: 31, averageHeartRate: 150,
                                            maxHeartRate: 151, ftpWatts: 200, averagePowerWatts: 200.5,
                                            maxPowerWatts: 201, normalizedPowerWatts: 205, intensityFactor: 1.025,
                                            trainingStressScore: 0.09, powerSampleSec: 2)
        XCTAssertTrue(DataStore.insertCyclingActivity(points: points, summary: summary, into: context))
        XCTAssertTrue(DataStore.insertCyclingActivity(points: points, summary: summary, into: context))

        let all = try context.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(all.count, 1)
        let a = try XCTUnwrap(all.first)
        XCTAssertEqual(a.sportMode, .roadCycling)
        XCTAssertEqual(a.normalizedPowerWatts, 205)
        XCTAssertEqual(a.averagePowerWatts, 200.5)
        XCTAssertEqual(a.maxPowerWatts, 201)
        XCTAssertEqual(a.intensityFactor, 1.025)
        XCTAssertEqual(a.trainingStressScore, 0.09)
        XCTAssertEqual(a.ftpWattsSnapshot, 200)
        XCTAssertEqual(a.averageCadence, 90)
        let powers = a.dataPoints.sorted { $0.timestamp < $1.timestamp }.map(\.powerWatts)
        XCTAssertEqual(powers, [200, 201, nil])
    }

    func test_existingModesLeavePowerFieldsNil() {
        let p = PendingDataPoint(timestamp: at(0), speedKmh: 0, cadenceSpm: 0, heartRateBpm: 0,
                                 latitude: 0, longitude: 0, altitudeMeters: 0)
        XCTAssertNil(p.powerWatts)
        let a = DragonBoatActivity(name: "x", startTime: at(0), totalDistanceMeters: 0, averageSpeedKmh: 0,
                                   maxSpeedKmh: 0, averageCadence: 0, maxCadence: 0, averageHeartRate: 0,
                                   maxHeartRate: 0)
        XCTAssertEqual(a.sportMode, .dragonBoat)
        XCTAssertNil(a.normalizedPowerWatts)
        XCTAssertNil(a.trainingStressScore)
    }
}
