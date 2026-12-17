import XCTest
@testable import boatDashboard

final class GarminConfigCodeTests: XCTestCase {

    // 與 garmin/source/ConfigParserTest.mc 共用的標準範例向量
    private let specExampleCode = "v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B"

    func test_crc8_standardCheckVector() {
        // CRC-8 (poly=0x07, init=0x00, refin=false, refout=false, xorout=0x00)
        // 標準測試向量 "123456789" -> 0xF4
        XCTAssertEqual(GarminConfigCode.crc8("123456789"), 0xF4)
        XCTAssertEqual(GarminConfigCode.hexByte(0xF4), "F4")
        XCTAssertEqual(GarminConfigCode.hexByte(0x0B), "0B", "小於 0x10 須補零為兩位大寫 hex")
    }

    func test_encode_matchesSpecExampleVectorAndMonkeyC() {
        let plan = FuelingPlan(
            name: "範例賽道",
            preAlertMeters: 200,
            stations: [
                AidStation(name: "2.5K", distanceMeters: 2_500, actions: [.water]),
                AidStation(name: "5K",   distanceMeters: 5_000, actions: [.water, .gel]), // 故意反序，驗證輸出固定為 GW
                AidStation(name: "7.5K", distanceMeters: 7_500, actions: [.water]),
                AidStation(name: "10K",  distanceMeters: 10_000, actions: [.salt, .gel, .water]),
                AidStation(name: "15K",  distanceMeters: 15_000, actions: [.gel, .water]),
            ]
        )

        let result = GarminConfigCode.encode(plan)
        XCTAssertEqual(result, .success(specExampleCode))

        if case .success(let code) = result {
            XCTAssertLessThanOrEqual(code.utf8.count, GarminConfigCode.maxByteLength)
            XCTAssertTrue(code.hasSuffix("#0B"))
        }
    }

    func test_encode_nationalHighwayHalfMarathonTemplate() {
        let template = FuelingPlan.nationalHighwayHalfMarathonTemplate()
        let result = GarminConfigCode.encode(template)
        XCTAssertEqual(result, .success("v1|p200|5000:GW|10000:GW|15000:GW|17500:WS#51"))
    }

    func test_encode_allFourActions_andSorting() {
        let plan = FuelingPlan(
            name: "全動作與排序測試",
            preAlertMeters: 300,
            stations: [
                AidStation(name: "5K", distanceMeters: 5_000, actions: [.bar, .salt, .water, .gel, .gel]),
            ]
        )
        XCTAssertEqual(GarminConfigCode.encode(plan), .success("v1|p300|5000:GWSB#81"))
    }

    func test_encode_unsortedStations_emitsAscending() {
        let plan = FuelingPlan(
            name: "未排序輸入",
            preAlertMeters: 200,
            stations: [
                AidStation(name: "15K",  distanceMeters: 15_000, actions: [.gel, .water]),
                AidStation(name: "2.5K", distanceMeters: 2_500,  actions: [.water]),
                AidStation(name: "10K",  distanceMeters: 10_000, actions: [.gel, .water, .salt]),
                AidStation(name: "5K",   distanceMeters: 5_000,  actions: [.gel, .water]),
                AidStation(name: "7.5K", distanceMeters: 7_500,  actions: [.water]),
            ]
        )
        XCTAssertEqual(GarminConfigCode.encode(plan), .success(specExampleCode))
    }

    func test_encode_errorCases() {
        let empty = FuelingPlan(name: "空白", stations: [])
        XCTAssertEqual(GarminConfigCode.encode(empty), .failure(.emptyStations))

        let badDist = FuelingPlan(name: "異常距離", stations: [
            AidStation(name: "0K", distanceMeters: 0, actions: [.water])
        ])
        XCTAssertEqual(GarminConfigCode.encode(badDist),
                       .failure(.invalidStationDistance(stationName: "0K", distanceMeters: 0)))

        let noAction = FuelingPlan(name: "無動作", stations: [
            AidStation(name: "5K", distanceMeters: 5_000, actions: [])
        ])
        XCTAssertEqual(GarminConfigCode.encode(noAction), .failure(.emptyActions(stationName: "5K")))

        // 超過 180 bytes 上限
        let manyStations = (1...25).map { idx in
            AidStation(name: "\(idx)K", distanceMeters: Double(idx * 1_000), actions: [.gel, .water, .salt])
        }
        let oversized = FuelingPlan(name: "超長計畫", preAlertMeters: 200, stations: manyStations)
        if case .failure(.exceedsMaxLength(let actual, let max)) = GarminConfigCode.encode(oversized) {
            XCTAssertGreaterThan(actual, max)
            XCTAssertEqual(max, 180)
        } else {
            XCTFail("超過 180 bytes 應回傳 exceedsMaxLength")
        }
    }

    func test_decode_roundTrip_andRejectsCorruptOrOversized() throws {
        let decoded = try XCTUnwrap(GarminConfigCode.decode(specExampleCode))
        XCTAssertEqual(decoded.preAlertMeters, 200)
        XCTAssertEqual(decoded.stations.count, 5)
        XCTAssertEqual(decoded.stations[0], DecodedGarminStation(distanceMeters: 2_500, actions: [.water]))
        XCTAssertEqual(decoded.stations[3], DecodedGarminStation(distanceMeters: 10_000, actions: [.gel, .water, .salt]))

        // CRC 錯誤、小寫 hex、缺 '#'、版本錯、未知動作碼、無水站、超長字串一律拒絕
        let invalidCodes = [
            "",
            "v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#FF", // CRC 錯誤
            "v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0b", // 小寫 hex
            "v1|p200|2500:W|5000:GW",                              // 缺少 CRC
            "v2|p200|5000:W#49",                                   // 版本錯誤（正確 CRC）
            "v1|p200|5000:X#DF",                                   // 未知動作碼（正確 CRC）
            "v1|p200|5000:Z#D1",                                   // 未知動作碼（正確 CRC）
            "v1|p200#13",                                          // 無水站（正確 CRC）
            String(repeating: "A", count: 181),                    // 超過 180 bytes
        ]
        for bad in invalidCodes {
            XCTAssertNil(GarminConfigCode.decode(bad), "應拒絕無效設定碼：\(bad)")
        }
    }
}
