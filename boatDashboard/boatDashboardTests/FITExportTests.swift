import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Fixtures（固定時間 / 時區，不依賴現在時間與裝置時區）

/// 2026-12-23T11:30:00Z（台北 19:30）
private let fitT0 = Date(timeIntervalSince1970: 1_798_025_400)
private func ft(_ sec: Double) -> Date { fitT0.addingTimeInterval(sec) }
private let taipei = TimeZone(identifier: "Asia/Taipei")!
private let utc = TimeZone(identifier: "UTC")!
/// fitT0 的 FIT 時間戳
private let fitT0Stamp: UInt32 = 1_798_025_400 - 631_065_600

// MARK: - 測試用獨立實作：CRC-16/ARC（bitwise，與編碼器的 nibble table 實作互相驗證）

private func referenceCRC(_ bytes: [UInt8]) -> UInt16 {
    var crc: UInt16 = 0
    for b in bytes {
        crc ^= UInt16(b)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1
        }
    }
    return crc
}

private func le16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
private func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
}

// MARK: - 測試用最小 FIT parser

private struct FITMsg {
    let global: UInt16
    let fields: [UInt8: [UInt8]]
    let baseTypes: [UInt8: UInt8]

    func u8(_ n: UInt8) -> UInt8? { fields[n].map { $0[0] } }
    func u16(_ n: UInt8) -> UInt16? { fields[n].map { le16($0, 0) } }
    func u32(_ n: UInt8) -> UInt32? { fields[n].map { le32($0, 0) } }
    func s32(_ n: UInt8) -> Int32? { u32(n).map { Int32(bitPattern: $0) } }
    func string(_ n: UInt8) -> String? {
        fields[n].map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

private struct ParsedFIT {
    let bytes: [UInt8]
    let dataSize: Int
    let messages: [FITMsg]

    func all(_ global: UInt16) -> [FITMsg] { messages.filter { $0.global == global } }
    func one(_ global: UInt16) -> FITMsg? { all(global).first }
}

private enum ParseError: Error { case truncated, undefinedLocal, compressedHeader }

private func parseFIT(_ data: Data) throws -> ParsedFIT {
    let b = [UInt8](data)
    guard b.count >= 16 else { throw ParseError.truncated }
    let headerSize = Int(b[0])
    let dataSize = Int(le32(b, 4))
    let end = headerSize + dataSize
    guard end + 2 <= b.count else { throw ParseError.truncated }
    XCTAssertEqual(end + 2, b.count, "整檔長度 = header + data size + CRC 2 bytes，不可有尾端多餘位元組")

    var defs: [UInt8: (global: UInt16, fields: [(num: UInt8, size: UInt8, base: UInt8)])] = [:]
    var msgs: [FITMsg] = []
    var i = headerSize
    while i < end {
        let h = b[i]; i += 1
        guard h & 0x80 == 0 else { throw ParseError.compressedHeader }
        let local = h & 0x0F
        if h & 0x40 != 0 {
            i += 1                       // reserved
            XCTAssertEqual(b[i], 0)      // little endian
            i += 1
            let global = le16(b, i); i += 2
            let n = Int(b[i]); i += 1
            var fs: [(num: UInt8, size: UInt8, base: UInt8)] = []
            for _ in 0..<n { fs.append((b[i], b[i + 1], b[i + 2])); i += 3 }
            defs[local] = (global, fs)
        } else {
            guard let def = defs[local] else { throw ParseError.undefinedLocal }
            var fields: [UInt8: [UInt8]] = [:]
            var bases: [UInt8: UInt8] = [:]
            for f in def.fields {
                guard i + Int(f.size) <= end else { throw ParseError.truncated }
                fields[f.num] = Array(b[i..<(i + Int(f.size))])
                bases[f.num] = f.base
                i += Int(f.size)
            }
            msgs.append(FITMsg(global: def.global, fields: fields, baseTypes: bases))
        }
    }
    XCTAssertEqual(i, end, "records 區段長度需與 header data size 一致")
    return ParsedFIT(bytes: b, dataSize: dataSize, messages: msgs)
}

// MARK: - Activity fixtures

/// 公路車 21 點（0...20 秒），每秒向北 8.33 m、高度 10 m、心率 150、踏頻 90、功率 200
private func makeRide(summaryDistance: Double = 170) -> FITExportActivity {
    let points = (0...20).map { i in
        FITExportPoint(timestamp: ft(Double(i)),
                       latitude: 25.0 + Double(i) * 8.33 / 111_195.0,
                       longitude: 121.5,
                       altitudeMeters: 10,
                       speedKmh: 30,
                       heartRateBpm: 150,
                       cadence: 90,
                       powerWatts: 200)
    }
    return FITExportActivity(sportMode: .roadCycling, startTime: ft(0), endTime: ft(20),
                             movingDurationSec: 20, totalDistanceMeters: summaryDistance,
                             maxSpeedKmh: 35, averageHeartRate: 150, maxHeartRate: 170,
                             averageCadence: 90, maxCadence: 95,
                             averagePowerWatts: 200.4, maxPowerWatts: 450, normalizedPowerWatts: 210.6,
                             trainingStressScore: 55.5, intensityFactor: 0.85, points: points)
}

private enum G {
    static let fileId: UInt16 = 0, session: UInt16 = 18, lap: UInt16 = 19
    static let record: UInt16 = 20, event: UInt16 = 21, activity: UInt16 = 34
}

// MARK: - Tests

final class FITEncodingTests: XCTestCase {

    func test_crc16_matchesCRC16ARC_checkValue_andReference() {
        XCTAssertEqual(FITProtocol.crc16(Array("123456789".utf8)), 0xBB3D)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let bytes = (0..<Int.random(in: 0...64, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            XCTAssertEqual(FITProtocol.crc16(bytes), referenceCRC(bytes))
        }
    }

    func test_header_structure_sizes_andCRCs() throws {
        let data = FITEncoder.encode(makeRide(), timeZone: taipei)
        let b = [UInt8](data)
        XCTAssertEqual(b[0], 14)
        XCTAssertEqual(b[1], 0x20)
        XCTAssertEqual(le16(b, 2), 2132)
        XCTAssertEqual(Array(b[8..<12]), Array(".FIT".utf8))
        let dataSize = Int(le32(b, 4))
        XCTAssertEqual(dataSize, b.count - 14 - 2)
        // header CRC：前 12 bytes
        XCTAssertEqual(le16(b, 12), referenceCRC(Array(b[0..<12])))
        // file CRC：header + records（FIT SDK 定義）
        XCTAssertEqual(le16(b, b.count - 2), referenceCRC(Array(b[0..<(b.count - 2)])))
        // CRC 性質：含尾端 CRC 整檔重算為 0
        XCTAssertEqual(referenceCRC(b), 0)
        _ = try parseFIT(data)
    }

    func test_messageOrder_andDefinitionsRoundTrip() throws {
        let ride = makeRide()
        let p = try parseFIT(FITEncoder.encode(ride, timeZone: taipei))
        let globals = p.messages.map(\.global)
        XCTAssertEqual(globals.first, G.fileId)
        XCTAssertEqual(globals[1], G.event)
        XCTAssertEqual(Array(globals.suffix(4)), [G.event, G.lap, G.session, G.activity])
        XCTAssertEqual(p.all(G.record).count, ride.points.count)
        // base type 碼
        let rec = try XCTUnwrap(p.one(G.record))
        XCTAssertEqual(rec.baseTypes[253], 0x86)
        XCTAssertEqual(rec.baseTypes[0], 0x85)
        XCTAssertEqual(rec.baseTypes[2], 0x84)
        XCTAssertEqual(rec.baseTypes[3], 0x02)
        let fid = try XCTUnwrap(p.one(G.fileId))
        XCTAssertEqual(fid.baseTypes[0], 0x00)
        XCTAssertEqual(fid.baseTypes[8], 0x07)
    }

    func test_fileId_fields() throws {
        let p = try parseFIT(FITEncoder.encode(makeRide(), timeZone: taipei))
        let fid = try XCTUnwrap(p.one(G.fileId))
        XCTAssertEqual(fid.u8(0), 4)
        XCTAssertEqual(fid.u16(1), 255)
        XCTAssertEqual(fid.u16(2), 0)
        XCTAssertEqual(fid.u32(4), fitT0Stamp)
        XCTAssertEqual(fid.string(8), "BonkFree")
        XCTAssertEqual(fid.fields[8]?.count, "BonkFree".utf8.count + 1)
        XCTAssertEqual(fid.fields[8]?.last, 0)
    }

    func test_sportMapping_threeModes() throws {
        let expected: [(SportMode, UInt8, UInt8)] = [(.running, 1, 0), (.roadCycling, 2, 7), (.dragonBoat, 19, 0)]
        for (mode, sport, sub) in expected {
            var a = makeRide()
            a.sportMode = mode
            let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
            let session = try XCTUnwrap(p.one(G.session))
            XCTAssertEqual(session.u8(5), sport, "\(mode)")
            XCTAssertEqual(session.u8(6), sub, "\(mode)")
            XCTAssertEqual(p.one(G.lap)?.u8(25), sport, "\(mode)")
        }
    }

    func test_semicircles_knownValues_andClamp() {
        XCTAssertEqual(FITValue.semicircles(0, isLatitude: true), 0)
        XCTAssertEqual(FITValue.semicircles(25.0, isLatitude: true), 298_261_618)
        XCTAssertEqual(FITValue.semicircles(121.5, isLatitude: false), 1_449_551_462)
        XCTAssertEqual(FITValue.semicircles(-90, isLatitude: true), -1_073_741_824)
        // +180° = 2^31 溢位：clamp 至 Int32.max - 1（Int32.max 為 invalid）
        XCTAssertEqual(FITValue.semicircles(180, isLatitude: false), Int32.max - 1)
        XCTAssertEqual(FITValue.semicircles(-180, isLatitude: false), Int32.min)
        XCTAssertNil(FITValue.semicircles(91, isLatitude: true))
        XCTAssertNil(FITValue.semicircles(.nan, isLatitude: false))
        XCTAssertNil(FITValue.semicircles(.infinity, isLatitude: false))
    }

    func test_fitEpoch_conversion_andGuards() {
        XCTAssertEqual(FITValue.timestamp(Date(timeIntervalSince1970: 631_065_600)), 0)
        XCTAssertEqual(FITValue.timestamp(Date(timeIntervalSince1970: 631_065_601.9)), 1)
        XCTAssertEqual(FITValue.timestamp(fitT0), fitT0Stamp)
        XCTAssertEqual(FITValue.timestamp(Date(timeIntervalSince1970: 0)), 0)          // 早於 epoch clamp
        XCTAssertNil(FITValue.timestamp(Date(timeIntervalSince1970: .nan)))
        XCTAssertEqual(FITValue.timestamp(Date(timeIntervalSince1970: 1e12)), 0xFFFF_FFFE)
    }

    func test_scaling_andClamp() {
        XCTAssertEqual(FITValue.scaledUInt16(10, scale: 1000), 10_000)                    // speed m/s
        XCTAssertEqual(FITValue.scaledUInt16(300, scale: 1000), 0xFFFE)                   // clamp
        XCTAssertEqual(FITValue.scaledUInt32(300, scale: 1000), 300_000)
        XCTAssertEqual(FITValue.scaledUInt32(1234.56, scale: 100), 123_456)               // distance
        XCTAssertEqual(FITValue.scaledUInt16(12.4, scale: 5, offset: 500), 2562)          // altitude
        XCTAssertEqual(FITValue.scaledUInt16(-600, scale: 5, offset: 500), 0)             // clamp 下限
        XCTAssertNil(FITValue.scaledUInt16(.nan, scale: 5, offset: 500))
        XCTAssertNil(FITValue.scaledUInt32(nil, scale: 100))
        XCTAssertEqual(FITValue.uint8(300), 254)
        XCTAssertEqual(FITValue.uint8(-5), 0)
        XCTAssertEqual(FITValue.uint16(70_000), 0xFFFE)
    }

    func test_recordFields_scaledValues() throws {
        let a = FITExportActivity(sportMode: .roadCycling, startTime: ft(0), endTime: ft(1), points: [
            FITExportPoint(timestamp: ft(0), latitude: 25.0, longitude: 121.5, altitudeMeters: 12.4,
                           speedKmh: 36, heartRateBpm: 151, cadence: 88, powerWatts: 245),
        ])
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let r = try XCTUnwrap(p.one(G.record))
        XCTAssertEqual(r.u32(253), fitT0Stamp)
        XCTAssertEqual(r.s32(0), 298_261_618)
        XCTAssertEqual(r.s32(1), 1_449_551_462)
        XCTAssertEqual(r.u16(2), 2562)
        XCTAssertEqual(r.u32(78), 2562)
        XCTAssertEqual(r.u8(3), 151)
        XCTAssertEqual(r.u8(4), 88)
        XCTAssertEqual(r.u16(6), 10_000)
        XCTAssertEqual(r.u32(73), 10_000)
        XCTAssertEqual(r.u16(7), 245)
    }

    func test_missingValues_areInvalid_notZero() throws {
        let a = FITExportActivity(sportMode: .roadCycling, startTime: ft(0), endTime: ft(2), points: [
            // 無定位、速度 0、無心率、無功率計
            FITExportPoint(timestamp: ft(0), latitude: 0, longitude: 0, altitudeMeters: 0,
                           speedKmh: 0, heartRateBpm: 0, cadence: 0, powerWatts: nil),
            // 0 W 為真實值
            FITExportPoint(timestamp: ft(1), latitude: 0, longitude: 0, altitudeMeters: 0,
                           speedKmh: 0, heartRateBpm: 0, cadence: 0, powerWatts: 0),
        ])
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let recs = p.all(G.record)
        XCTAssertEqual(recs.count, 2)
        let r = recs[0]
        XCTAssertEqual(r.s32(0), 0x7FFF_FFFF)
        XCTAssertEqual(r.s32(1), 0x7FFF_FFFF)
        XCTAssertEqual(r.u16(2), 0xFFFF)
        XCTAssertEqual(r.u32(78), 0xFFFF_FFFF)
        XCTAssertEqual(r.u8(3), 0xFF)
        XCTAssertEqual(r.u8(4), 0xFF)            // 全程踏頻 0 → 無感測器
        XCTAssertEqual(r.u16(6), 0xFFFF)         // 無定位且速度 0
        XCTAssertEqual(r.u32(73), 0xFFFF_FFFF)
        XCTAssertEqual(r.u16(7), 0xFFFF)         // power nil
        XCTAssertEqual(r.u32(5), 0xFFFF_FFFF)    // 無距離資訊
        XCTAssertEqual(recs[1].u16(7), 0)        // 0 W 保留

        let s = try XCTUnwrap(p.one(G.session))
        XCTAssertEqual(s.u8(16), 0xFF)           // avg HR
        XCTAssertEqual(s.u8(17), 0xFF)
        XCTAssertEqual(s.u16(20), 0)             // avg power：摘要 nil，點位有一秒真實 0 W → 推導 0
        XCTAssertEqual(s.u16(34), 0xFFFF)        // NP
        XCTAssertEqual(s.u16(35), 0xFFFF)        // TSS
        XCTAssertEqual(s.u16(36), 0xFFFF)        // IF
        XCTAssertEqual(s.u32(9), 0xFFFF_FFFF)    // total distance
        XCTAssertEqual(s.s32(3), 0x7FFF_FFFF)    // start position
        XCTAssertEqual(s.u16(22), 0xFFFF)        // ascent（無高度）
    }

    func test_cadence_allZeroInvalid_vsCoastingZero() throws {
        func point(_ s: Double, _ cad: Int) -> FITExportPoint {
            FITExportPoint(timestamp: ft(s), latitude: 25, longitude: 121.5, speedKmh: 20, cadence: cad)
        }
        let noSensor = FITExportActivity(sportMode: .roadCycling, startTime: ft(0),
                                         points: [point(0, 0), point(1, 0)])
        let pa = try parseFIT(FITEncoder.encode(noSensor, timeZone: taipei))
        XCTAssertEqual(pa.all(G.record).map { $0.u8(4) }, [0xFF, 0xFF])
        XCTAssertEqual(pa.one(G.session)?.u8(18), 0xFF)

        let coasting = FITExportActivity(sportMode: .roadCycling, startTime: ft(0),
                                         points: [point(0, 90), point(1, 0)])
        let pb = try parseFIT(FITEncoder.encode(coasting, timeZone: taipei))
        XCTAssertEqual(pb.all(G.record).map { $0.u8(4) }, [90, 0])
        XCTAssertEqual(pb.one(G.session)?.u8(18), 90)   // 摘要缺：由非 0 點推導
    }

    func test_emptyActivity_noCrash_structureComplete() throws {
        let a = FITExportActivity(sportMode: .dragonBoat, startTime: ft(0))
        let data = FITEncoder.encode(a, timeZone: taipei)
        let p = try parseFIT(data)
        XCTAssertEqual(p.all(G.record).count, 0)
        XCTAssertEqual(p.messages.map(\.global), [G.fileId, G.event, G.event, G.lap, G.session, G.activity])
        let events = p.all(G.event)
        XCTAssertEqual(events.map { $0.u8(1) }, [0, 4])
        let s = try XCTUnwrap(p.one(G.session))
        XCTAssertEqual(s.u32(7), 0)              // elapsed 0
        XCTAssertEqual(s.u32(8), 0)
        XCTAssertEqual(s.u32(9), 0xFFFF_FFFF)
        XCTAssertEqual(s.u16(14), 0xFFFF)
        XCTAssertEqual(s.u8(5), 19)
        XCTAssertEqual(p.one(G.activity)?.u16(1), 1)
    }

    func test_noGPS_distanceFromSpeedIntegration() throws {
        let points = (0...9).map { i in
            FITExportPoint(timestamp: ft(Double(i)), speedKmh: 18, heartRateBpm: 140)
        }
        let a = FITExportActivity(sportMode: .running, startTime: ft(0), endTime: ft(9), points: points)
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let dist = p.all(G.record).compactMap { $0.u32(5) }
        XCTAssertEqual(dist.first, 0)
        XCTAssertEqual(dist.last, 4500)          // 9 秒 × 5 m/s = 45 m
        XCTAssertEqual(dist, dist.sorted())
        XCTAssertEqual(p.one(G.record)?.u16(6), 5000)   // 無座標但速度 > 0：保留
        XCTAssertEqual(p.one(G.session)?.u32(9), 4500)  // 摘要 0 → 推導值
    }

    func test_pauseGap_insertsStopAndStartEvents_inOrder() throws {
        let secs: [Double] = [0, 1, 2, 3, 4, 30, 31, 32, 33, 34]
        let points = secs.map {
            FITExportPoint(timestamp: ft($0), latitude: 25 + $0 * 1e-5, longitude: 121.5, speedKmh: 10)
        }
        let a = FITExportActivity(sportMode: .roadCycling, startTime: ft(0), endTime: ft(34), points: points)
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let seq = p.messages.filter { $0.global == G.event || $0.global == G.record }
        let desc = seq.map { m -> String in
            let ts = Int(m.u32(253)! - fitT0Stamp)
            return m.global == G.event ? "E\(m.u8(1)!)@\(ts)" : "R@\(ts)"
        }
        XCTAssertEqual(desc, ["E0@0", "R@0", "R@1", "R@2", "R@3", "R@4", "E1@4", "E0@30",
                              "R@30", "R@31", "R@32", "R@33", "R@34", "E4@34"])
        XCTAssertTrue(p.all(G.event).allSatisfy { $0.u8(0) == 0 && $0.u8(4) == 0 })
        // movingDuration nil：經過 34 秒扣除 26 秒暫停
        XCTAssertEqual(p.one(G.session)?.u32(8), 8000)
        XCTAssertEqual(p.one(G.session)?.u32(7), 34000)
        XCTAssertEqual(p.one(G.activity)?.u32(0), 8000)
    }

    func test_distance_monotonic_andAlignedToSummary() throws {
        let p = try parseFIT(FITEncoder.encode(makeRide(summaryDistance: 170), timeZone: taipei))
        let dist = p.all(G.record).compactMap { $0.u32(5) }
        XCTAssertEqual(dist.count, 21)
        XCTAssertEqual(dist, dist.sorted())
        XCTAssertEqual(dist.first, 0)
        XCTAssertEqual(dist.last, 17_000)
        XCTAssertEqual(p.one(G.session)?.u32(9), 17_000)
        XCTAssertEqual(p.one(G.lap)?.u32(9), 17_000)
    }

    func test_distance_scaleOutOfRange_notScaled() {
        let ride = makeRide(summaryDistance: 100_000)
        let d = FITDerivedActivity(ride)
        let last = d.cumulativeDistances.last!!
        XCTAssertEqual(last, 20 * 8.33, accuracy: 0.5)   // 推導值，不縮放
        XCTAssertEqual(d.totalDistanceMeters, 100_000)   // session 仍用摘要
    }

    func test_distance_implausibleJumpAndLongGap_skipped() {
        let points = [
            FITExportPoint(timestamp: ft(0), latitude: 25.0, longitude: 121.5),
            FITExportPoint(timestamp: ft(1), latitude: 25.0001, longitude: 121.5),     // ≈ 11 m
            FITExportPoint(timestamp: ft(2), latitude: 25.0101, longitude: 121.5),     // ≈ 1.1 km / 1 s：跳點
            FITExportPoint(timestamp: ft(3), latitude: 25.0102, longitude: 121.5),     // ≈ 11 m
            FITExportPoint(timestamp: ft(20), latitude: 25.0103, longitude: 121.5),    // 間隔 17 s：不累計
        ]
        let d = FITDerivedActivity.cumulativeDistances(points, sportMode: .roadCycling, summaryMeters: 0)
        let v = d.map { $0! }
        XCTAssertEqual(v[0], 0)
        XCTAssertEqual(v[1], 11.1, accuracy: 0.3)
        XCTAssertEqual(v[2], v[1], accuracy: 1e-9)
        XCTAssertEqual(v[3], v[1] * 2, accuracy: 0.3)
        XCTAssertEqual(v[4], v[3], accuracy: 1e-9)
    }

    func test_unsortedAndDuplicateTimestamps_sortedMonotonic() throws {
        var points = (0..<6).map { FITExportPoint(timestamp: ft(Double($0)), latitude: 25, longitude: 121.5,
                                                  speedKmh: 10, heartRateBpm: 100 + $0) }
        points.append(FITExportPoint(timestamp: ft(3), latitude: 25, longitude: 121.5, speedKmh: 10, heartRateBpm: 200))
        points.reverse()
        let a = FITExportActivity(sportMode: .running, startTime: ft(0), endTime: ft(5), points: points)
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let ts = p.all(G.record).compactMap { $0.u32(253) }
        XCTAssertEqual(ts.count, 7)              // 同秒多點保留
        XCTAssertEqual(ts, ts.sorted())
        XCTAssertEqual(ts.map { Int($0 - fitT0Stamp) }, [0, 1, 2, 3, 3, 4, 5])
    }

    func test_pointsBeforeStart_expandStartTime() throws {
        let a = FITExportActivity(sportMode: .running, startTime: ft(5), endTime: ft(6), points: [
            FITExportPoint(timestamp: ft(2), latitude: 25, longitude: 121.5, speedKmh: 10),
            FITExportPoint(timestamp: ft(6), latitude: 25, longitude: 121.5, speedKmh: 10),
        ])
        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        XCTAssertEqual(p.one(G.session)?.u32(2), fitT0Stamp + 2)
        XCTAssertEqual(p.all(G.event).first?.u32(253), fitT0Stamp + 2)
    }

    func test_sessionAndLap_summaryFields() throws {
        let p = try parseFIT(FITEncoder.encode(makeRide(), timeZone: taipei))
        let s = try XCTUnwrap(p.one(G.session))
        XCTAssertEqual(s.u16(254), 0)
        XCTAssertEqual(s.u32(253), fitT0Stamp + 20)
        XCTAssertEqual(s.u8(0), 8)
        XCTAssertEqual(s.u8(1), 1)
        XCTAssertEqual(s.u32(2), fitT0Stamp)
        XCTAssertEqual(s.s32(3), 298_261_618)
        XCTAssertEqual(s.u32(7), 20_000)
        XCTAssertEqual(s.u32(8), 20_000)
        XCTAssertEqual(s.u16(14), 8500)          // 170 m / 20 s
        XCTAssertEqual(s.u32(124), 8500)
        XCTAssertEqual(s.u16(15), 9722)          // 35 km/h
        XCTAssertEqual(s.u32(125), 9722)
        XCTAssertEqual(s.u8(16), 150)
        XCTAssertEqual(s.u8(17), 170)
        XCTAssertEqual(s.u8(18), 90)
        XCTAssertEqual(s.u8(19), 95)
        XCTAssertEqual(s.u16(20), 200)
        XCTAssertEqual(s.u16(21), 450)
        XCTAssertEqual(s.u16(22), 0)             // 平地：0 爬升（有高度）
        XCTAssertEqual(s.u16(25), 0)
        XCTAssertEqual(s.u16(26), 1)
        XCTAssertEqual(s.u16(34), 211)
        XCTAssertEqual(s.u16(35), 555)
        XCTAssertEqual(s.u16(36), 850)

        let lap = try XCTUnwrap(p.one(G.lap))
        XCTAssertEqual(lap.u8(0), 9)
        XCTAssertEqual(lap.u8(1), 1)
        XCTAssertEqual(lap.u16(13), 8500)        // lap avg_speed 為 13
        XCTAssertEqual(lap.u16(14), 9722)
        XCTAssertEqual(lap.u8(15), 150)
        XCTAssertEqual(lap.u16(19), 200)
        XCTAssertEqual(lap.s32(5), FITValue.semicircles(25.0 + 20 * 8.33 / 111_195.0, isLatitude: true))
    }

    func test_ascentDescent_deadband() {
        let alts: [Double] = [10, 11, 13, 12, 9]
        let pts = alts.enumerated().map { i, alt in
            FITExportPoint(timestamp: ft(Double(i)), latitude: 25, longitude: 121.5, altitudeMeters: alt)
        }
        let r = FITDerivedActivity.ascentDescent(pts)
        XCTAssertEqual(r?.ascent, 3)
        XCTAssertEqual(r?.descent, 4)
        // 無有效座標 → 無高度
        let noGPS = alts.enumerated().map { i, alt in FITExportPoint(timestamp: ft(Double(i)), altitudeMeters: alt) }
        XCTAssertNil(FITDerivedActivity.ascentDescent(noGPS))
    }

    func test_activity_localTimestamp_usesInjectedTimeZone() throws {
        let pt = try parseFIT(FITEncoder.encode(makeRide(), timeZone: taipei))
        let act = try XCTUnwrap(pt.one(G.activity))
        XCTAssertEqual(act.u32(253), fitT0Stamp + 20)
        XCTAssertEqual(act.u32(5), fitT0Stamp + 20 + 8 * 3600)
        XCTAssertEqual(act.u8(2), 0)
        XCTAssertEqual(act.u8(3), 26)
        XCTAssertEqual(act.u8(4), 1)
        let pu = try parseFIT(FITEncoder.encode(makeRide(), timeZone: utc))
        XCTAssertEqual(pu.one(G.activity)?.u32(5), fitT0Stamp + 20)
    }

    func test_fileName_format() {
        XCTAssertEqual(FITFileNaming.fileName(sportMode: .roadCycling, startTime: fitT0, timeZone: taipei),
                       "20261223-1930-公路車.fit")
        XCTAssertEqual(FITFileNaming.fileName(sportMode: .running, startTime: fitT0, timeZone: utc),
                       "20261223-1130-跑步.fit")
        XCTAssertEqual(FITFileNaming.fileName(sportMode: .dragonBoat, startTime: fitT0, timeZone: taipei),
                       "20261223-1930-龍舟.fit")
        XCTAssertEqual(FITFileNaming.sanitized("a/b:c d"), "abc_d")
        XCTAssertEqual(FITFileNaming.sanitized("///"), "activity")
    }

    func test_writeTemporaryFile_matchesEncoderOutput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ride = makeRide()
        let url = try FITWriter.writeTemporaryFile(activity: ride, timeZone: taipei, directory: dir)
        XCTAssertEqual(url.lastPathComponent, "20261223-1930-公路車.fit")
        XCTAssertEqual(try Data(contentsOf: url), FITEncoder.encode(ride, timeZone: taipei))
    }

    func test_legacyRecordMapping_nilFields() throws {
        // @Model 物件於 in-memory container 中建立（避免無 container 時的 SwiftData 執行期錯誤）
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let legacy = DragonBoatActivity(name: "舊龍舟", startTime: ft(0), endTime: ft(3),
                                        totalDistanceMeters: 30, averageSpeedKmh: 36, maxSpeedKmh: 40,
                                        averageCadence: 0, maxCadence: 0, averageHeartRate: 0, maxHeartRate: 0)
        let pts = (0...3).map { i in
            ActivityDataPoint(timestamp: ft(Double(i)), speedKmh: 36, cadenceSpm: 0, heartRateBpm: 0,
                              latitude: 25 + Double(i) * 1e-4, longitude: 121.5, altitudeMeters: 5)
        }
        context.insert(legacy)
        pts.forEach { context.insert($0) }
        let a = FITExportActivity(activity: legacy, points: pts)
        XCTAssertEqual(a.sportMode, .dragonBoat)       // sportModeRaw nil
        XCTAssertNil(a.movingDurationSec)
        XCTAssertNil(a.averagePowerWatts)
        XCTAssertTrue(a.points.allSatisfy { $0.powerWatts == nil })

        let p = try parseFIT(FITEncoder.encode(a, timeZone: taipei))
        let s = try XCTUnwrap(p.one(G.session))
        XCTAssertEqual(s.u8(5), 19)
        XCTAssertEqual(s.u16(20), 0xFFFF)
        XCTAssertEqual(s.u16(34), 0xFFFF)
        XCTAssertEqual(s.u8(16), 0xFF)
        XCTAssertEqual(s.u32(8), 3000)                 // moving nil：無暫停間隔 = 經過時間
        XCTAssertEqual(s.u32(9), 3000)
        XCTAssertEqual(p.all(G.record).last?.u32(5), 3000)
    }
}
