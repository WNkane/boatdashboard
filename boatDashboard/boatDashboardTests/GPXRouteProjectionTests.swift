import XCTest
import SwiftData
@testable import boatDashboard

// MARK: - Helpers

private enum GPXTestGeo {
    static let baseLat = 25.0
    static let baseLon = 121.5
    static let metersPerLatDeg = 111_195.08
    static var metersPerLonDeg: Double { metersPerLatDeg * cos(baseLat * Double.pi / 180) }

    /// 相對 (baseLat, baseLon) 向北 northMeters、向東 eastMeters 的座標
    static func coord(northMeters: Double, eastMeters: Double = 0) -> (lat: Double, lon: Double) {
        (baseLat + northMeters / metersPerLatDeg,
         baseLon + eastMeters / metersPerLonDeg)
    }

    /// 產生向北的直線路線（0...lengthMeters）
    static func straightNorthRoute(lengthMeters: Double, stepMeters: Double = 10, name: String? = "直線測試") -> GPXRoute {
        let count = max(1, Int((lengthMeters / stepMeters).rounded()))
        var lats: [Double] = []
        var lons: [Double] = []
        var pts: [GPXTrackPoint] = []
        for i in 0...count {
            let d = min(lengthMeters, Double(i) * stepMeters)
            let c = coord(northMeters: d)
            lats.append(c.lat)
            lons.append(c.lon)
            pts.append(GPXTrackPoint(latitude: c.lat, longitude: c.lon))
        }
        return GPXRoute(name: name,
                        latitudes: lats,
                        longitudes: lons,
                        totalDistanceMeters: GPXParser.totalDistance(pts),
                        sourcePointCount: pts.count,
                        importedAt: Date(timeIntervalSince1970: 1_000))
    }

    /// 產生同一條走廊上的折返路線（0 → turnMeters 向北，再 turnMeters → 0 向南）
    static func outAndBackRoute(turnMeters: Double, stepMeters: Double = 10) -> GPXRoute {
        let steps = max(1, Int((turnMeters / stepMeters).rounded()))
        var lats: [Double] = []
        var lons: [Double] = []
        var pts: [GPXTrackPoint] = []
        for i in 0...steps {
            let c = coord(northMeters: min(turnMeters, Double(i) * stepMeters))
            lats.append(c.lat); lons.append(c.lon)
            pts.append(GPXTrackPoint(latitude: c.lat, longitude: c.lon))
        }
        for i in 1...steps {
            let c = coord(northMeters: max(0, turnMeters - Double(i) * stepMeters))
            lats.append(c.lat); lons.append(c.lon)
            pts.append(GPXTrackPoint(latitude: c.lat, longitude: c.lon))
        }
        return GPXRoute(name: "折返測試",
                        latitudes: lats,
                        longitudes: lons,
                        totalDistanceMeters: GPXParser.totalDistance(pts),
                        sourcePointCount: pts.count,
                        importedAt: Date(timeIntervalSince1970: 1_000))
    }

    /// 依序連接多個 (north, east) 轉折點並依 stepMeters 細分（供自交路線測試用）
    static func polylineRoute(waypoints: [(north: Double, east: Double)],
                              stepMeters: Double = 10,
                              name: String = "自交測試") -> GPXRoute {
        var lats: [Double] = []
        var lons: [Double] = []
        var pts: [GPXTrackPoint] = []
        for idx in 0..<(waypoints.count - 1) {
            let a = waypoints[idx]
            let b = waypoints[idx + 1]
            let dn = b.north - a.north
            let de = b.east - a.east
            let dist = (dn * dn + de * de).squareRoot()
            let steps = max(1, Int((dist / stepMeters).rounded()))
            let startStep = idx == 0 ? 0 : 1
            for s in startStep...steps {
                let frac = Double(s) / Double(steps)
                let c = coord(northMeters: a.north + dn * frac,
                              eastMeters: a.east + de * frac)
                lats.append(c.lat)
                lons.append(c.lon)
                pts.append(GPXTrackPoint(latitude: c.lat, longitude: c.lon))
            }
        }
        return GPXRoute(name: name,
                        latitudes: lats,
                        longitudes: lons,
                        totalDistanceMeters: GPXParser.totalDistance(pts),
                        sourcePointCount: pts.count,
                        importedAt: Date(timeIntervalSince1970: 1_000))
    }
}

private func makeTestDefaults(_ name: String = #function) -> UserDefaults {
    let suite = "GPXRouteProjectionTests.\(name)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}

// MARK: - 1. GPX Parser / Total Distance / Scale / Route Thinning

final class GPXParserAndScaleTests: XCTestCase {

    private func buildGPX(name: String? = "台北馬",
                          points: [(lat: Double, lon: Double, ele: Double?, time: String?)],
                          prefix: String = "") -> Data {
        let p = prefix.isEmpty ? "" : "\(prefix):"
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<\(p)gpx version=\"1.1\">\n"
        xml += "  <\(p)trk>\n"
        if let name { xml += "    <\(p)name>\(name)</\(p)name>\n" }
        xml += "    <\(p)trkseg>\n"
        for pt in points {
            xml += "      <\(p)trkpt lat=\"\(pt.lat)\" lon=\"\(pt.lon)\">"
            if let ele = pt.ele { xml += "<\(p)ele>\(ele)</\(p)ele>" }
            if let t = pt.time { xml += "<\(p)time>\(t)</\(p)time>" }
            xml += "</\(p)trkpt>\n"
        }
        xml += "    </\(p)trkseg>\n  </\(p)trk>\n</\(p)gpx>"
        return Data(xml.utf8)
    }

    func test_parse_validGPX_extractsNamePointsEleTimeAndHaversineTotal() throws {
        // 12 點向北每次 100 m → 總長 1100 m
        let pts: [(Double, Double, Double?, String?)] = (0..<12).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 100)
            let timeStr = i % 2 == 0
                ? String(format: "2026-12-17T08:00:%02dZ", i)
                : String(format: "2026-12-17T08:00:%02d.500Z", i)
            return (c.lat, c.lon, 10.0 + Double(i), timeStr)
        }
        let result = GPXParser.parse(data: buildGPX(points: pts))
        guard case .success(let parsed) = result else {
            return XCTFail("預期解析成功，實際：\(result)")
        }
        XCTAssertEqual(parsed.name, "台北馬")
        XCTAssertEqual(parsed.points.count, 12)
        XCTAssertEqual(parsed.skippedPointCount, 0)
        XCTAssertEqual(parsed.points.first?.elevationMeters, 10.0)
        XCTAssertNotNil(parsed.points[0].time)
        XCTAssertNotNil(parsed.points[1].time, "應支援含小數秒的 ISO 8601 時間")
        XCTAssertEqual(parsed.totalDistanceMeters, 1_100, accuracy: 5.0)
    }

    func test_parse_namespacedTags_andSkipsInvalidCoordinates() {
        var pts: [(Double, Double, Double?, String?)] = (0..<10).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 20)
            return (c.lat, c.lon, nil, nil)
        }
        // 插入 2 筆超出經緯度範圍的點
        pts.insert((95.0, 121.5, nil, nil), at: 2)
        pts.insert((25.0, -181.0, nil, nil), at: 5)

        let data = buildGPX(name: "命名空間測試", points: pts, prefix: "gpx")
        let result = GPXParser.parse(data: data)
        guard case .success(let parsed) = result else {
            return XCTFail("預期解析成功，實際：\(result)")
        }
        XCTAssertEqual(parsed.name, "命名空間測試")
        XCTAssertEqual(parsed.points.count, 10)
        XCTAssertEqual(parsed.skippedPointCount, 2)
        XCTAssertEqual(parsed.totalDistanceMeters, 180, accuracy: 3.0)
    }

    func test_parse_rejectsEmptyOversizedMalformedNonGPXAndTooFewPoints() {
        XCTAssertEqual(GPXParser.parse(data: Data()), .failure(.empty))

        let oversized = Data(count: GPXParser.maxFileBytes + 1)
        XCTAssertEqual(GPXParser.parse(data: oversized), .failure(.fileTooLarge(bytes: GPXParser.maxFileBytes + 1)))

        let truncated = Data("<gpx><trk><trkseg><trkpt lat=\"25\" lon=\"121.5\">".utf8)
        XCTAssertEqual(GPXParser.parse(data: truncated), .failure(.malformed))

        let notGPX = Data("<?xml version=\"1.0\"?><kml><Document/></kml>".utf8)
        XCTAssertEqual(GPXParser.parse(data: notGPX), .failure(.malformed))

        // 僅 9 點（低於 10 點門檻）
        let ninePoints: [(Double, Double, Double?, String?)] = (0..<9).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 20)
            return (c.lat, c.lon, nil, nil)
        }
        XCTAssertEqual(GPXParser.parse(data: buildGPX(points: ninePoints)), .failure(.tooFewPoints(valid: 9)))
    }

    func test_gpxRoute_make_thinsPointsPreservesEndpointsAndRejectsZeroLength() throws {
        // 100 m 內每 2 m 一點（51 點）→ 以 5 m 抽稀後應明顯減少且保留首尾
        let densePoints: [GPXTrackPoint] = (0...50).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 2)
            return GPXTrackPoint(latitude: c.lat, longitude: c.lon)
        }
        let parsed = GPXParseResult(name: "抽稀", points: densePoints, skippedPointCount: 0,
                                    totalDistanceMeters: GPXParser.totalDistance(densePoints))
        let route = try XCTUnwrap(GPXRoute.make(from: parsed, importedAt: Date(timeIntervalSince1970: 1_000)))
        XCTAssertTrue(route.isUsable)
        XCTAssertEqual(route.sourcePointCount, 51)
        XCTAssertLessThan(route.pointCount, 30)
        XCTAssertEqual(route.totalDistanceMeters, 100, accuracy: 2.0)

        // 10 個完全相同的座標（總長 0）→ make 回傳 nil
        let zeroPoints = Array(repeating: GPXTrackPoint(latitude: 25.0, longitude: 121.5), count: 10)
        let zeroParsed = GPXParseResult(name: "零長", points: zeroPoints, skippedPointCount: 0, totalDistanceMeters: 0)
        XCTAssertNil(GPXRoute.make(from: zeroParsed, importedAt: Date()))
    }

    func test_gpxRoute_make_denseZigzagAdaptiveThinningCap_andLongNameTruncation() throws {
        // 1. 密集鋸齒路線（15,000 點，每步向北 1 m 且東西 ±12 m，單步距離 ~12 m > 5 m）：
        //    單純 5 m 抽稀會保留全部 15,000 點；自適應抽稀必須壓在 <= maxStoredPoints (10,000) 且保留首尾
        let zigzagCount = 15_000
        let zigzagPoints: [GPXTrackPoint] = (0..<zigzagCount).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i), eastMeters: (i % 2 == 0) ? 0.0 : 12.0)
            return GPXTrackPoint(latitude: c.lat, longitude: c.lon)
        }
        let longName = String(repeating: "台北馬", count: 120) // 360 字元 > 200 上限
        let parsed = GPXParseResult(name: longName,
                                    points: zigzagPoints,
                                    skippedPointCount: 0,
                                    totalDistanceMeters: GPXParser.totalDistance(zigzagPoints))
        let route = try XCTUnwrap(GPXRoute.make(from: parsed, importedAt: Date(timeIntervalSince1970: 2_000)))
        XCTAssertTrue(route.isUsable)
        XCTAssertEqual(route.sourcePointCount, zigzagCount)
        XCTAssertLessThanOrEqual(route.pointCount, GPXRoute.maxStoredPoints)
        XCTAssertGreaterThanOrEqual(route.pointCount, 2)
        XCTAssertEqual(route.latitudes.first ?? 0, zigzagPoints.first!.latitude, accuracy: 1e-5)
        XCTAssertEqual(route.latitudes.last ?? 0, zigzagPoints.last!.latitude, accuracy: 1e-5)
        XCTAssertEqual(route.name?.count, GPXRoute.maxNameLength)
        XCTAssertEqual(route.name, String(longName.prefix(GPXRoute.maxNameLength)))

        // 2. 固定小範圍密集來回震盪（12,000 點在相距 12 m 的兩點間來回）：仍不得超過點數上限
        let boundedZigzag: [GPXTrackPoint] = (0..<12_000).map { i in
            let c = GPXTestGeo.coord(northMeters: 0, eastMeters: (i % 2 == 0) ? 0.0 : 12.0)
            return GPXTrackPoint(latitude: c.lat, longitude: c.lon)
        }
        let boundedParsed = GPXParseResult(name: "   \n\t  ",
                                           points: boundedZigzag,
                                           skippedPointCount: 0,
                                           totalDistanceMeters: GPXParser.totalDistance(boundedZigzag))
        let boundedRoute = try XCTUnwrap(GPXRoute.make(from: boundedParsed, importedAt: Date(timeIntervalSince1970: 2_000)))
        XCTAssertTrue(boundedRoute.isUsable)
        XCTAssertLessThanOrEqual(boundedRoute.pointCount, GPXRoute.maxStoredPoints)
        XCTAssertNil(boundedRoute.name, "純空白名稱應正規化為 nil")

        // 3. 剛好 200 字元名稱不應被截斷
        let exactName = String(repeating: "A", count: GPXRoute.maxNameLength)
        let shortPoints: [GPXTrackPoint] = (0..<10).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 10)
            return GPXTrackPoint(latitude: c.lat, longitude: c.lon)
        }
        let exactParsed = GPXParseResult(name: exactName,
                                         points: shortPoints,
                                         skippedPointCount: 0,
                                         totalDistanceMeters: GPXParser.totalDistance(shortPoints))
        let exactRoute = try XCTUnwrap(GPXRoute.make(from: exactParsed, importedAt: Date(timeIntervalSince1970: 2_000)))
        XCTAssertEqual(exactRoute.name, exactName)
    }

    func test_gpxFileLoader_readBounded_enforcesLimitAndHandlesEOF() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GPXBoundedRead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data((0..<200).map { UInt8($0 % 251) })
        let binURL = tempDir.appendingPathComponent("sample.bin")
        try payload.write(to: binURL)

        let truncated = try XCTUnwrap(GPXFileLoader.readBounded(url: binURL, limit: 64))
        XCTAssertEqual(truncated.count, 64)
        XCTAssertEqual(truncated, payload.prefix(64))

        let full = try XCTUnwrap(GPXFileLoader.readBounded(url: binURL, limit: 512))
        XCTAssertEqual(full, payload)

        // 透過 GPXFileLoader.load 讀取合法暫存 .gpx 檔
        let pts: [(Double, Double, Double?, String?)] = (0..<10).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 20)
            return (c.lat, c.lon, nil, nil)
        }
        let gpxURL = tempDir.appendingPathComponent("valid.gpx")
        try buildGPX(name: "有界讀取測試", points: pts).write(to: gpxURL)
        guard case .success(let parsed) = GPXFileLoader.load(url: gpxURL) else {
            return XCTFail("預期 GPXFileLoader.load 解析成功")
        }
        XCTAssertEqual(parsed.name, "有界讀取測試")
        XCTAssertEqual(parsed.points.count, 10)
    }

    func test_scaleFactor_andFivePercentConfirmationThreshold() {
        // official / gpxTotal
        XCTAssertEqual(GPXRouteScale.factor(officialMeters: 21_097.5, routeMeters: 20_000),
                       21_097.5 / 20_000, accuracy: 1e-6)
        // 無公告距離時比例固定為 1，不需確認
        XCTAssertEqual(GPXRouteScale.factor(officialMeters: nil, routeMeters: 20_000), 1.0)
        XCTAssertNil(GPXRouteScale.deviationRatio(officialMeters: nil, routeMeters: 20_000))
        XCTAssertFalse(GPXRouteScale.requiresConfirmation(officialMeters: nil, routeMeters: 20_000))

        // 剛好 5%：不觸發（條件為 > 5%）
        XCTAssertFalse(GPXRouteScale.requiresConfirmation(officialMeters: 10_000, routeMeters: 10_500))
        XCTAssertFalse(GPXRouteScale.requiresConfirmation(officialMeters: 10_000, routeMeters: 9_500))

        // 超過 ±5%：需使用者確認
        XCTAssertTrue(GPXRouteScale.requiresConfirmation(officialMeters: 10_000, routeMeters: 10_510))
        XCTAssertTrue(GPXRouteScale.requiresConfirmation(officialMeters: 10_000, routeMeters: 9_490))
        let dev = GPXRouteScale.deviationRatio(officialMeters: 10_000, routeMeters: 9_400)
        XCTAssertEqual(dev ?? 0, -0.06, accuracy: 1e-6)
    }
}

// MARK: - 2. Route Projection Engine (Straight / Turnaround / Heading / Off-Route & Relock / Scale / Monotonic)

final class RouteProjectionEngineTests: XCTestCase {

    func test_straightRoute_projectsMonotonically_andAppliesScaleFactor() throws {
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 1_000, stepMeters: 10)
        var engine = try XCTUnwrap(RouteProjectionEngine(route: route, scaleFactor: 1.05))
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 沿路線向北前進 0 → 300 m（每步 10 m，輕微偏東 5 m）
        var prevDist = 0.0
        for i in 0...30 {
            let c = GPXTestGeo.coord(northMeters: Double(i) * 10, eastMeters: 5)
            let step = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(Double(i)),
                                                     latitude: c.lat, longitude: c.lon,
                                                     course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                     gpsDeltaMeters: i == 0 ? 0 : 10))
            XCTAssertEqual(step.mode, .locked)
            XCTAssertEqual(step.headingSource, .course)
            XCTAssertGreaterThanOrEqual(step.distanceMeters, prevDist, "輸出距離必須單調不回退")
            prevDist = step.distanceMeters
        }
        XCTAssertEqual(engine.lastMatchedAlongMeters, 300, accuracy: 2.0)
        XCTAssertEqual(engine.distanceMeters, 300 * 1.05, accuracy: 3.0)

        // GPS 往後跳 20 m（仍在 [lastMatched-50, lastMatched+250] 視窗內）：距離不得倒退
        let backCoord = GPXTestGeo.coord(northMeters: 280, eastMeters: 2)
        let backStep = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(31),
                                                     latitude: backCoord.lat, longitude: backCoord.lon,
                                                     course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                     gpsDeltaMeters: 0))
        XCTAssertEqual(backStep.mode, .locked)
        XCTAssertEqual(backStep.distanceMeters, prevDist, accuracy: 1e-6, "向後雜訊不可使距離回退")
    }

    func test_longSingleSegment_clipsProjectionToMonotonicWindow() throws {
        // 僅首尾 2 點的 1000 m 直線段（無中間頂點）
        let p0 = GPXTestGeo.coord(northMeters: 0)
        let p1 = GPXTestGeo.coord(northMeters: 1_000)
        let route = GPXRoute(name: "單一長線段",
                             latitudes: [p0.lat, p1.lat],
                             longitudes: [p0.lon, p1.lon],
                             totalDistanceMeters: GeoMath.distanceMeters(lat1: p0.lat, lon1: p0.lon, lat2: p1.lat, lon2: p1.lon),
                             sourcePointCount: 2,
                             importedAt: Date(timeIntervalSince1970: 1_000))
        var engine = try XCTUnwrap(RouteProjectionEngine(route: route, scaleFactor: 1.0))
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 先鎖定在 100 m（視窗為 [50, 350]）
        let c100 = GPXTestGeo.coord(northMeters: 100)
        _ = engine.ingest(RouteMatchInput(timestamp: t0, latitude: c100.lat, longitude: c100.lon,
                                          course: RouteCourse(degrees: 0, accuracyDegrees: 10), gpsDeltaMeters: 0))
        XCTAssertEqual(engine.mode, .locked)
        XCTAssertEqual(engine.lastMatchedAlongMeters, 100, accuracy: 1.0)

        // 定位點在 355 m（超出 hi=350 僅 5 m）：線段裁切至 hi=350，crossTrack≈5m <= 80m，不應誤判 offRoute
        let c355 = GPXTestGeo.coord(northMeters: 355)
        let step = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(1),
                                                 latitude: c355.lat, longitude: c355.lon,
                                                 course: RouteCourse(degrees: 0, accuracyDegrees: 10), gpsDeltaMeters: 0))
        XCTAssertEqual(step.mode, .locked)
        XCTAssertEqual(engine.lastMatchedAlongMeters, 350, accuracy: 2.0)
    }

    func test_headingFallback_courseThenDisplacement15to25mThenNone() throws {
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 500, stepMeters: 10)
        var engine = try XCTUnwrap(RouteProjectionEngine(route: route, scaleFactor: 1.0))
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 1. course accuracy <= 45 → .course
        let c0 = GPXTestGeo.coord(northMeters: 0)
        let s0 = engine.ingest(RouteMatchInput(timestamp: t0, latitude: c0.lat, longitude: c0.lon,
                                               course: RouteCourse(degrees: 0, accuracyDegrees: 45), gpsDeltaMeters: 0))
        XCTAssertEqual(s0.headingSource, .course)

        // 2. course accuracy > 45（46°）且位移僅 6 m（< 15 m）→ .none
        let c6 = GPXTestGeo.coord(northMeters: 6)
        let s1 = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(1), latitude: c6.lat, longitude: c6.lon,
                                               course: RouteCourse(degrees: 0, accuracyDegrees: 46), gpsDeltaMeters: 6))
        XCTAssertEqual(s1.headingSource, .none)

        // 3. 移動至 18 m（距離起點 18 m 落在 15–25 m）且無效 course → .displacement
        let c18 = GPXTestGeo.coord(northMeters: 18)
        let s2 = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(2), latitude: c18.lat, longitude: c18.lon,
                                               course: RouteCourse(degrees: -1, accuracyDegrees: -1), gpsDeltaMeters: 12))
        XCTAssertEqual(s2.headingSource, .displacement)

        // 4. 單步跳 30 m（最近歷史點距離 30 m > 25 m）且無效 course → .none（跳過航向過濾）
        let c48 = GPXTestGeo.coord(northMeters: 48)
        let s3 = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(3), latitude: c48.lat, longitude: c48.lon,
                                               course: nil, gpsDeltaMeters: 30))
        XCTAssertEqual(s3.headingSource, .none)
        XCTAssertEqual(s3.mode, .locked)
    }

    func test_outAndBackRoute_respectsHeadingBeforeAndAfterTurnaround() throws {
        // 0 → 500 m 向北，500 → 1000 m 同路徑向南折返
        let route = GPXTestGeo.outAndBackRoute(turnMeters: 500, stepMeters: 10)
        var engine = try XCTUnwrap(RouteProjectionEngine(route: route, scaleFactor: 1.0))
        let t0 = Date(timeIntervalSince1970: 1_000)
        var sec = 0

        // 去程：0 → 490 m（向北 0°）。即使 400–490 m 處折返段（510–600 m）落在 +250 m 視窗內，
        // 因航向相反（夾角 180° > 90°），不得提早跳到回程
        for d in stride(from: 0.0, through: 490.0, by: 10.0) {
            sec += 1
            let c = GPXTestGeo.coord(northMeters: d)
            let step = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(Double(sec)),
                                                     latitude: c.lat, longitude: c.lon,
                                                     course: RouteCourse(degrees: 0, accuracyDegrees: 15),
                                                     gpsDeltaMeters: d == 0 ? 0 : 10))
            XCTAssertEqual(step.mode, .locked)
            XCTAssertEqual(engine.lastMatchedAlongMeters, d, accuracy: 3.0, "去程 \(d)m 不得跳至折返段")
        }

        // 通過折返點 500 m，改向南 180° 回到 100 m（路線位置 500 → 900 m）
        for north in stride(from: 500.0, through: 100.0, by: -10.0) {
            sec += 1
            let c = GPXTestGeo.coord(northMeters: north)
            let expectedAlong = 1_000.0 - north
            let step = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(Double(sec)),
                                                     latitude: c.lat, longitude: c.lon,
                                                     course: RouteCourse(degrees: 180, accuracyDegrees: 15),
                                                     gpsDeltaMeters: 10))
            XCTAssertEqual(step.mode, .locked)
            XCTAssertEqual(engine.lastMatchedAlongMeters, expectedAlong, accuracy: 5.0)
        }
        XCTAssertEqual(engine.distanceMeters, 900, accuracy: 5.0)
    }

    func test_offRouteFallbackToGpsDelta_hysteresis_andRelockWithin40m() throws {
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 1_000, stepMeters: 10)
        var engine = try XCTUnwrap(RouteProjectionEngine(route: route, scaleFactor: 1.0))
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 1. 在 100 m 鎖定
        let c100 = GPXTestGeo.coord(northMeters: 100, eastMeters: 0)
        let sLock = engine.ingest(RouteMatchInput(timestamp: t0, latitude: c100.lat, longitude: c100.lon,
                                                  course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                  gpsDeltaMeters: 0))
        XCTAssertEqual(sLock.mode, .locked)
        XCTAssertEqual(sLock.distanceMeters, 100, accuracy: 2.0)

        // 2. 偏離 95 m（> 80 m）→ 轉為 .offRoute，改累加 GPS 增量 (+20 m)
        let cOff1 = GPXTestGeo.coord(northMeters: 120, eastMeters: 95)
        let sOff1 = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(5),
                                                  latitude: cOff1.lat, longitude: cOff1.lon,
                                                  course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                  gpsDeltaMeters: 20))
        XCTAssertEqual(sOff1.mode, .offRoute)
        XCTAssertEqual(sOff1.distanceMeters, 120, accuracy: 2.0)

        // 3. 移到 60 m 偏離（介於 40–80 m 遲滯帶）→ 維持 .offRoute，續累加 GPS 增量 (+15 m)
        let cMid = GPXTestGeo.coord(northMeters: 135, eastMeters: 60)
        let sMid = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(10),
                                                 latitude: cMid.lat, longitude: cMid.lon,
                                                 course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                 gpsDeltaMeters: 15))
        XCTAssertEqual(sMid.mode, .offRoute, "60 m 尚未進入 40 m 重鎖門檻，應維持 offRoute")
        XCTAssertEqual(sMid.distanceMeters, 135, accuracy: 2.0)

        // 4. 繞路累積大量 GPS 增量 (+80 m → 215 m) 後在 180 m 處回到 30 m 內（<= 40 m）→ 重鎖且距離不回退
        let cRelock = GPXTestGeo.coord(northMeters: 180, eastMeters: 30)
        let sRelock = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(20),
                                                    latitude: cRelock.lat, longitude: cRelock.lon,
                                                    course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                    gpsDeltaMeters: 80))
        XCTAssertEqual(sRelock.mode, .locked, "回到 40 m 內應重新鎖定")
        XCTAssertEqual(engine.lastMatchedAlongMeters, 180, accuracy: 3.0)
        XCTAssertEqual(sRelock.distanceMeters, 215, accuracy: 2.0, "重鎖時投影 180 m 小於偏離期間累加的 215 m，不得倒退")

        // 5. 繼續沿路線推進至 260 m → 追上並改由投影推進
        let c260 = GPXTestGeo.coord(northMeters: 260, eastMeters: 5)
        let sAhead = engine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(40),
                                                   latitude: c260.lat, longitude: c260.lon,
                                                   course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                   gpsDeltaMeters: 80))
        XCTAssertEqual(sAhead.mode, .locked)
        XCTAssertEqual(sAhead.distanceMeters, 260, accuracy: 3.0)
    }

    func test_selfIntersectingRoute_doesNotJumpAhead_duringLockedOrRelock() throws {
        let t0 = Date(timeIntervalSince1970: 1_000)

        // 1. 大環自交路線：第 1 圈經過 (N=0..200, E=0)（along 0..200 m，向北），
        //    繞大環 1.8 km 後第 2 圈同向經過 (N=0..300, E=2)（along ~1998..2298 m，向北）。
        //    模擬在 100 m 偏離且歷時 15 分鐘（過去會以 dt*8m/s 擴張至全路線）後回到交叉口偏東 2 m 處：
        //    重鎖視窗必須被限制在 expectedAlong ± 250 m 內，不得跳到第 2 圈 ~2128 m。
        let largeLoop = GPXTestGeo.polylineRoute(waypoints: [
            (0, 0), (200, 0),
            (200, 800), (0, 800), (0, 2),
            (300, 2)
        ], stepMeters: 10, name: "大環自交")
        var largeEngine = try XCTUnwrap(RouteProjectionEngine(route: largeLoop, scaleFactor: 1.0))

        let c100 = GPXTestGeo.coord(northMeters: 100, eastMeters: 0)
        let lockStep = largeEngine.ingest(RouteMatchInput(timestamp: t0,
                                                          latitude: c100.lat, longitude: c100.lon,
                                                          course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                          gpsDeltaMeters: 0))
        XCTAssertEqual(lockStep.mode, .locked)
        XCTAssertEqual(largeEngine.lastMatchedAlongMeters, 100, accuracy: 2.0)

        // 偏離 100 m 進入 offRoute
        let cOff = GPXTestGeo.coord(northMeters: 110, eastMeters: -100)
        let offStep = largeEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(5),
                                                         latitude: cOff.lat, longitude: cOff.lon,
                                                         course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                         gpsDeltaMeters: 20))
        XCTAssertEqual(offStep.mode, .offRoute)

        // 15 分鐘後以極小 GPS 增量回到交叉口 (N=130, E=2)（距離第 2 圈 0 m、距離第 1 圈 2 m）
        let cCross = GPXTestGeo.coord(northMeters: 130, eastMeters: 2)
        let relockStep = largeEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(900),
                                                            latitude: cCross.lat, longitude: cCross.lon,
                                                            course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                            gpsDeltaMeters: 20))
        XCTAssertEqual(relockStep.mode, .locked)
        XCTAssertEqual(largeEngine.lastMatchedAlongMeters, 130, accuracy: 5.0,
                       "偏離時間拉長不得擴張視窗至全路線而跳到第 2 圈")

        // 2. 小環自交路線：第 1 圈 (N=100..150, E=0)（along 100..150 m）與第 2 圈 (N=100..150, E=2)（along ~298..348 m）
        //    兩段皆在 ±250 m 視窗內且同為向北 0°。前向偏離懲罰必須防止在鎖定中或重鎖時跳段。
        let smallLoop = GPXTestGeo.polylineRoute(waypoints: [
            (0, 0), (150, 0),
            (150, 50), (100, 50), (100, 2),
            (300, 2)
        ], stepMeters: 10, name: "小環自交")
        var lockedEngine = try XCTUnwrap(RouteProjectionEngine(route: smallLoop, scaleFactor: 1.0))

        let c110 = GPXTestGeo.coord(northMeters: 110, eastMeters: 0)
        _ = lockedEngine.ingest(RouteMatchInput(timestamp: t0,
                                                latitude: c110.lat, longitude: c110.lon,
                                                course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                gpsDeltaMeters: 0))
        XCTAssertEqual(lockedEngine.mode, .locked)

        // 鎖定中行經 (N=120, E=2)：第 2 圈 crossTrack=0 m、第 1 圈 crossTrack=2 m，但第 2 圈超前預期位置 ~198 m
        let cSmallCross = GPXTestGeo.coord(northMeters: 120, eastMeters: 2)
        let stayStep = lockedEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(3),
                                                           latitude: cSmallCross.lat, longitude: cSmallCross.lon,
                                                           course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                           gpsDeltaMeters: 10))
        XCTAssertEqual(stayStep.mode, .locked)
        XCTAssertEqual(lockedEngine.lastMatchedAlongMeters, 120, accuracy: 5.0,
                       "視窗內自交點應受前向偏離懲罰而不跳段")

        // 同樣在小環自交路線上測試 offRoute 重鎖不跳段
        var relockEngine = try XCTUnwrap(RouteProjectionEngine(route: smallLoop, scaleFactor: 1.0))
        _ = relockEngine.ingest(RouteMatchInput(timestamp: t0,
                                                latitude: c100.lat, longitude: c100.lon,
                                                course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                gpsDeltaMeters: 0))
        _ = relockEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(5),
                                                latitude: cOff.lat, longitude: cOff.lon,
                                                course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                gpsDeltaMeters: 10))
        XCTAssertEqual(relockEngine.mode, .offRoute)
        let smallRelock = relockEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(10),
                                                              latitude: cSmallCross.lat, longitude: cSmallCross.lon,
                                                              course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                              gpsDeltaMeters: 10))
        XCTAssertEqual(smallRelock.mode, .locked)
        XCTAssertEqual(relockEngine.lastMatchedAlongMeters, 120, accuracy: 5.0,
                       "重鎖時視窗內自交點同樣不得跳到後段")

        // 3. 合法長繞路重鎖（含 scaleFactor != 1）：GPS 累計 500 m、scaleFactor=1.25 → 預期位置 100 + 400 = 500 m
        let straight = GPXTestGeo.straightNorthRoute(lengthMeters: 2_000, stepMeters: 10)
        var scaledEngine = try XCTUnwrap(RouteProjectionEngine(route: straight, scaleFactor: 1.25))
        _ = scaledEngine.ingest(RouteMatchInput(timestamp: t0,
                                                latitude: c100.lat, longitude: c100.lon,
                                                course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                gpsDeltaMeters: 0))
        _ = scaledEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(10),
                                                latitude: cOff.lat, longitude: cOff.lon,
                                                course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                gpsDeltaMeters: 250))
        XCTAssertEqual(scaledEngine.mode, .offRoute)
        let c500 = GPXTestGeo.coord(northMeters: 500, eastMeters: 10)
        let detourRelock = scaledEngine.ingest(RouteMatchInput(timestamp: t0.addingTimeInterval(100),
                                                               latitude: c500.lat, longitude: c500.lon,
                                                               course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                                                               gpsDeltaMeters: 250))
        XCTAssertEqual(detourRelock.mode, .locked)
        XCTAssertEqual(scaledEngine.lastMatchedAlongMeters, 500, accuracy: 5.0)
    }
}

// MARK: - 3. Plan GPX Compatibility / Shadow Isolation / Persistence / Checkpoint Restore

final class RouteShadowIntegrationTests: XCTestCase {

    func test_fuelingPlan_gpxCompatibility_andCorruptRouteResilience() throws {
        // 1. 舊版計畫 JSON（無 gpxRoute 欄位）可正常解碼
        let planID = UUID()
        let legacyJSON = """
        {
          "id": "\(planID.uuidString)",
          "name": "舊版計畫",
          "sportMode": "running",
          "officialDistanceMeters": 21097.5,
          "preAlertMeters": 200,
          "stations": []
        }
        """
        let legacy = try JSONDecoder().decode(FuelingPlan.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.id, planID)
        XCTAssertNil(legacy.gpxRoute)

        // 2. gpxRoute 欄位損毀時僅捨棄路線，不讓整份計畫解碼失敗
        let corruptJSON = """
        {
          "id": "\(planID.uuidString)",
          "name": "路線損毀計畫",
          "sportMode": "running",
          "preAlertMeters": 200,
          "stations": [],
          "gpxRoute": { "broken": true }
        }
        """
        let recovered = try JSONDecoder().decode(FuelingPlan.self, from: Data(corruptJSON.utf8))
        XCTAssertEqual(recovered.name, "路線損毀計畫")
        XCTAssertNil(recovered.gpxRoute)

        // 3. FuelingPlanStore 持久化含 GPX 的計畫
        let defaults = makeTestDefaults()
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 5_000, stepMeters: 50, name: "河濱5K")
        let plan = FuelingPlan(name: "含路線計畫", officialDistanceMeters: 5_000, stations: [], gpxRoute: route)
        let store = FuelingPlanStore(defaults: defaults)
        store.save(plan)

        let reloaded = FuelingPlanStore(defaults: defaults)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.gpxRoute, route)
    }

    @MainActor
    func test_shadowMode_isStrictlyIsolatedFromMainDistanceAidStationsAndCalibration_andPersists() throws {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let stations = [AidStation(name: "1公里水站", distanceMeters: 1_000, actions: [.water])]
        let basePlan = FuelingPlan(name: "測試計畫", officialDistanceMeters: 1_100, preAlertMeters: 200, stations: stations)
        // 故意使路線總長 1000 m、公告 1100 m（scaleFactor = 1.1），讓投影距離明顯不同於 GPS 主距離
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 1_000, stepMeters: 10, name: "測試路線")
        var planWithRoute = basePlan
        planWithRoute.gpxRoute = route

        let cpA = SessionCheckpointStore(defaults: makeTestDefaults("isoA"))
        let cpB = SessionCheckpointStore(defaults: makeTestDefaults("isoB"))
        let ctrlA = RunningSessionController(checkpointStore: cpA)
        let ctrlB = RunningSessionController(checkpointStore: cpB)
        var announcementsA: [RunningAnnouncement] = []
        var announcementsB: [RunningAnnouncement] = []
        ctrlA.onAnnouncement = { announcementsA.append($0) }
        ctrlB.onAnnouncement = { announcementsB.append($0) }
        ctrlA.onStopAnnouncements = {}
        ctrlB.onStopAnnouncements = {}

        XCTAssertTrue(ctrlA.start(plan: basePlan, preferences: RunningPreferences(), now: t0))
        XCTAssertTrue(ctrlB.start(plan: planWithRoute, preferences: RunningPreferences(), now: t0))
        XCTAssertNil(ctrlA.routeShadowDistanceMeters)
        XCTAssertNotNil(ctrlB.routeShadowDistanceMeters)

        var pointsB: [PendingDataPoint] = []
        // 跑 300 秒、每秒 3 m（共 ~900 m，足以觸發 1K 水站預告）
        for s in 1...300 {
            let now = t0.addingTimeInterval(Double(s))
            let c = GPXTestGeo.coord(northMeters: Double(s) * 3.0)
            let fix = DistanceFix(timestamp: now, latitude: c.lat, longitude: c.lon,
                                  horizontalAccuracy: 5, speedMps: 3.0)
            let course = RouteCourse(degrees: 0, accuracyDegrees: 10)
            _ = ctrlA.ingest(fix: fix, course: course, now: now)
            _ = ctrlB.ingest(fix: fix, course: course, now: now)
            ctrlA.tick(now: now, heartRateBpm: 150, cadenceSpm: 176)
            ctrlB.tick(now: now, heartRateBpm: 150, cadenceSpm: 176)
            pointsB.append(PendingDataPoint(timestamp: now, speedKmh: 10.8, cadenceSpm: 176,
                                            heartRateBpm: 150, latitude: c.lat, longitude: c.lon,
                                            altitudeMeters: 12,
                                            routeMatchedDistanceMeters: ctrlB.routeShadowDistanceMeters))
        }

        // 執行一次里程牌校正（1 km）：兩者校正行為與結果必須完全一致
        let calTime = t0.addingTimeInterval(301)
        let resA = ctrlA.calibrate(targetKm: 1, entry: .quickButton, confirmed: false, now: calTime)
        let resB = ctrlB.calibrate(targetKm: 1, entry: .quickButton, confirmed: false, now: calTime)
        if case (.applied(let evA), .applied(let evB)) = (resA, resB) {
            XCTAssertEqual(evA.targetKm, evB.targetKm)
            XCTAssertEqual(evA.deltaMeters, evB.deltaMeters, accuracy: 1e-6)
            XCTAssertEqual(evA.offsetAfter, evB.offsetAfter, accuracy: 1e-6)
        } else {
            XCTFail("預期兩者皆套用校正，實際：\(resA) / \(resB)")
        }
        XCTAssertEqual(ctrlA.effectiveDistanceMeters, ctrlB.effectiveDistanceMeters, accuracy: 1e-6)
        XCTAssertEqual(ctrlA.stationStates, ctrlB.stationStates)
        XCTAssertEqual(ctrlA.nextStation, ctrlB.nextStation)
        XCTAssertEqual(announcementsA, announcementsB, "Shadow 模式不得改變任何語音播報與水站預告")

        // Shadow 摘要應有偏差統計且寫入 SwiftData
        let summaryB = try XCTUnwrap(ctrlB.finish(now: t0.addingTimeInterval(302)))
        let decodedShadow = try XCTUnwrap(RouteShadowSummary.decode(summaryB.routeShadowSummaryJSON))
        XCTAssertEqual(decodedShadow.routeName, "測試路線")
        XCTAssertEqual(decodedShadow.sampleCount, 300)
        XCTAssertGreaterThan(decodedShadow.averageAbsDeviationMeters ?? 0, 10)
        XCTAssertGreaterThanOrEqual(decodedShadow.maxAbsDeviationMeters, decodedShadow.averageAbsDeviationMeters ?? 0)
        XCTAssertGreaterThan(decodedShadow.lockedRatio ?? 0, 0.9)

        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        XCTAssertTrue(DataStore.insertRunningActivity(points: pointsB, summary: summaryB, into: ctx))
        let saved = try XCTUnwrap(try ctx.fetch(FetchDescriptor<DragonBoatActivity>()).first)
        XCTAssertEqual(RouteShadowSummary.decode(saved.routeShadowSummaryJSON), decodedShadow)
        let savedPoints = saved.dataPoints.sorted { $0.timestamp < $1.timestamp }
        XCTAssertEqual(savedPoints.count, 300)
        XCTAssertNotNil(savedPoints.last?.routeMatchedDistanceMeters)
        XCTAssertGreaterThan(savedPoints.last?.routeMatchedDistanceMeters ?? 0, 900)
    }

    func test_checkpointRestore_preservesRouteShadowEngineAndSummary() throws {
        let t0 = Date(timeIntervalSince1970: 20_000)
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 1_000, stepMeters: 10, name: "復原路線")
        let plan = FuelingPlan(name: "復原計畫", officialDistanceMeters: 1_000, stations: [], gpxRoute: route)
        let cpStore = SessionCheckpointStore(defaults: makeTestDefaults())

        let ctrl1 = RunningSessionController(checkpointStore: cpStore)
        ctrl1.onAnnouncement = { _ in }
        ctrl1.onStopAnnouncements = {}
        XCTAssertTrue(ctrl1.start(plan: plan, preferences: RunningPreferences(), now: t0))

        for s in 1...40 {
            let now = t0.addingTimeInterval(Double(s))
            let c = GPXTestGeo.coord(northMeters: Double(s) * 4.0)
            ctrl1.ingest(fix: DistanceFix(timestamp: now, latitude: c.lat, longitude: c.lon,
                                          horizontalAccuracy: 5, speedMps: 4.0),
                         course: RouteCourse(degrees: 0, accuracyDegrees: 10),
                         now: now)
            ctrl1.tick(now: now, heartRateBpm: 145, cadenceSpm: 172)
        }
        // 暫停以確保當下狀態已寫入 checkpoint
        ctrl1.pause(now: t0.addingTimeInterval(41))
        let savedDist = try XCTUnwrap(ctrl1.routeShadowDistanceMeters)
        let savedSamples = try XCTUnwrap(ctrl1.routeShadowSummary?.sampleCount)
        let cp = try XCTUnwrap(cpStore.load())

        let ctrl2 = RunningSessionController(checkpointStore: cpStore)
        ctrl2.onAnnouncement = { _ in }
        ctrl2.onStopAnnouncements = {}
        XCTAssertTrue(ctrl2.restore(from: cp, preferences: RunningPreferences(), now: t0.addingTimeInterval(50)))
        XCTAssertEqual(ctrl2.routeShadowDistanceMeters ?? 0, savedDist, accuracy: 1e-6)
        XCTAssertEqual(ctrl2.routeShadowMode, .locked)
        XCTAssertEqual(ctrl2.routeShadowSummary?.sampleCount, savedSamples)
    }

    func test_checkpointLoad_discardsCorruptRouteShadowState_andStillRecoversSession() throws {
        let t0 = Date(timeIntervalSince1970: 30_000)
        let route = GPXTestGeo.straightNorthRoute(lengthMeters: 1_000, stepMeters: 10, name: "容錯路線")
        let plan = FuelingPlan(name: "容錯計畫", officialDistanceMeters: 1_000, stations: [], gpxRoute: route)
        let defaults = makeTestDefaults()
        let cpStore = SessionCheckpointStore(defaults: defaults)

        var cp = ActiveSessionCheckpoint(activityUUID: UUID(),
                                         sportMode: .running,
                                         startedAt: t0,
                                         state: .running,
                                         fuelingPlanSnapshotJSON: plan.snapshotJSON())
        cp.rawDistanceMeters = 3_456
        cp.movingDurationSec = 1_200
        try cpStore.save(cp, now: t0.addingTimeInterval(1_200))

        // 將 UserDefaults 中已儲存的 checkpoint JSON 注入損毀的 routeShadowState
        let rawData = try XCTUnwrap(defaults.data(forKey: SessionCheckpointStore.storageKey))
        var jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        jsonObj["routeShadowState"] = [
            "engine": ["mode": "invalid_corrupt_mode"],
            "summary": "not_a_dictionary"
        ]
        let corruptData = try JSONSerialization.data(withJSONObject: jsonObj)
        defaults.set(corruptData, forKey: SessionCheckpointStore.storageKey)

        // 應可正常 load 與判斷為 resumable，僅捨棄損毀的 routeShadowState
        let loaded = try XCTUnwrap(cpStore.load(), "損毀的 routeShadowState 不得拖垮整份 checkpoint 解碼")
        XCTAssertEqual(loaded.activityUUID, cp.activityUUID)
        XCTAssertEqual(loaded.rawDistanceMeters, 3_456, accuracy: 1e-6)
        XCTAssertEqual(loaded.movingDurationSec, 1_200, accuracy: 1e-6)
        XCTAssertNil(loaded.routeShadowState)

        let decision = cpStore.recoveryDecision(now: t0.addingTimeInterval(1_260))
        guard case .resumable(let recoveredCP) = decision else {
            return XCTFail("預期 .resumable，實際：\(decision)")
        }
        XCTAssertEqual(recoveredCP.activityUUID, cp.activityUUID)
        XCTAssertNil(recoveredCP.routeShadowState)

        // Controller 復原主場次應成功且保有主距離，Shadow 引擎改由計畫重新初始化
        let ctrl = RunningSessionController(checkpointStore: cpStore)
        ctrl.onAnnouncement = { _ in }
        ctrl.onStopAnnouncements = {}
        XCTAssertTrue(ctrl.restore(from: recoveredCP, preferences: RunningPreferences(), now: t0.addingTimeInterval(1_260)))
        XCTAssertEqual(ctrl.effectiveDistanceMeters, 3_456, accuracy: 1e-6)
        XCTAssertEqual(ctrl.routeShadowMode, .searching)
    }
}

// MARK: - 4. GPX Export

final class GPXExportTests: XCTestCase {

    func test_gpxWriter_escapesXML_filtersZeroAndInvalidCoords_andRoundTripsThroughParser() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var points: [GPXTrackPoint] = (0..<12).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 50)
            return GPXTrackPoint(latitude: c.lat,
                                 longitude: c.lon,
                                 elevationMeters: 15.5 + Double(i),
                                 time: start.addingTimeInterval(Double(i * 10)))
        }
        // 插入無定位 (0, 0) 與非法座標，應在匯出時過濾
        points.insert(GPXTrackPoint(latitude: 0, longitude: 0, elevationMeters: 0, time: start), at: 0)
        points.append(GPXTrackPoint(latitude: 95, longitude: 121.5, elevationMeters: 0, time: start))

        let rawName = "國道 <半馬> & \"測試\" 'A'"
        let gpx = GPXWriter.makeGPX(name: rawName, startTime: start, points: points)
        XCTAssertTrue(gpx.contains("version=\"1.1\""))
        XCTAssertTrue(gpx.contains("&lt;半馬&gt; &amp; &quot;測試&quot; &apos;A&apos;"))

        // Round-trip：用 GPXParser 重新解析應還原 12 個有效點與名稱
        let parsedResult = GPXParser.parse(data: Data(gpx.utf8))
        guard case .success(let parsed) = parsedResult else {
            return XCTFail("匯出的 GPX 應可被 GPXParser 解析，實際：\(parsedResult)")
        }
        XCTAssertEqual(parsed.name, rawName)
        XCTAssertEqual(parsed.points.count, 12)
        XCTAssertEqual(parsed.skippedPointCount, 0)
        XCTAssertEqual(parsed.points.first?.elevationMeters ?? 0, 15.5, accuracy: 0.1)
        XCTAssertEqual(parsed.points.first?.time?.timeIntervalSince1970 ?? 0, start.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(parsed.totalDistanceMeters, 550, accuracy: 5.0)
    }

    func test_gpxWriter_fileNameSanitization_andWriteTemporaryFile() throws {
        XCTAssertEqual(GPXWriter.fileName(for: "跑步 2026/12/17 08:30"), "跑步_20261217_0830.gpx")
        XCTAssertEqual(GPXWriter.fileName(for: "   ///:::   "), "activity.gpx")

        let pts: [GPXTrackPoint] = (0..<10).map { i in
            let c = GPXTestGeo.coord(northMeters: Double(i) * 20)
            return GPXTrackPoint(latitude: c.lat, longitude: c.lon, elevationMeters: 10,
                                 time: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("GPXExportTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fileURL = try GPXWriter.writeTemporaryFile(name: "測試 活動",
                                                       startTime: Date(timeIntervalSince1970: 1_700_000_000),
                                                       points: pts,
                                                       directory: tempRoot)
        XCTAssertEqual(fileURL.lastPathComponent, "測試_活動.gpx")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let data = try Data(contentsOf: fileURL)
        guard case .success(let parsed) = GPXParser.parse(data: data) else {
            return XCTFail("暫存 .gpx 檔應可成功解析")
        }
        XCTAssertEqual(parsed.points.count, 10)

        let doc = GPXExportDocument(name: "測試 活動", startTime: Date(timeIntervalSince1970: 1_700_000_000), points: pts)
        XCTAssertEqual(doc.fileName, "測試_活動.gpx")
    }
}
