import XCTest
@testable import boatDashboard

// MARK: - Helpers

private func makeWeatherDefaults(_ name: String = #function) -> (UserDefaults, String) {
    let suite = "WeatherAnnouncementTests.\(name).\(UUID().uuidString)"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return (d, suite)
}

private func taipeiCalendar() -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Taipei")!
    return c
}

private func makeDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
    var comps = DateComponents()
    comps.year = y; comps.month = m; comps.day = d; comps.hour = h; comps.minute = min
    return taipeiCalendar().date(from: comps)!
}

private func makeWeather(apparent: Double = 22,
                         precipNow: Double? = 10,
                         precipMax: Double? = 20,
                         wind: Double = 3,
                         fetchedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
                         lat: Double = 24.9603,
                         lon: Double = 121.5399) -> DailyWeather {
    return DailyWeather(temperatureC: 21,
                        apparentTemperatureC: apparent,
                        precipitationProbabilityNow: precipNow,
                        precipitationProbabilityMax: precipMax,
                        windSpeedMps: wind,
                        highC: 25,
                        lowC: 15,
                        weatherCode: 1,
                        fetchedAt: fetchedAt,
                        latitude: lat,
                        longitude: lon)
}

private func advice(rainNow: Double? = 0, rainMax: Double? = 0,
                    apparent: Double = 22, wind: Double = 3) -> WeatherAdvice {
    return WeatherAdviceRules.advice(precipitationNow: rainNow, precipitationMax: rainMax,
                                     apparentC: apparent, windMps: wind)
}

private let fullFixture = """
{"latitude":24.96,"longitude":121.54,
 "current":{"time":"2026-12-25T09:45","interval":900,"temperature_2m":19.0,"apparent_temperature":20.1,"weather_code":51,"wind_speed_10m":2.27},
 "hourly":{"time":["2026-12-25T00:00","2026-12-25T08:00","2026-12-25T09:00","2026-12-25T10:00"],
           "precipitation_probability":[0,30,45,80]},
 "daily":{"time":["2026-12-25"],"temperature_2m_max":[20.1],"temperature_2m_min":[13.0],"precipitation_probability_max":[98]}}
"""

private func parse(_ json: String) throws -> DailyWeather {
    return try WeatherAnnouncementLogic.parse(data: Data(json.utf8),
                                              fetchedAt: Date(timeIntervalSince1970: 0),
                                              latitude: 24.96, longitude: 121.54)
}

// MARK: - Advice Rules

final class WeatherAdviceRulesTests: XCTestCase {

    func testGoodWeather() {
        XCTAssertEqual(advice().kind, .good)
    }

    func testRainAtThreshold60() {
        let a = advice(rainNow: 60, rainMax: 0)
        XCTAssertEqual(a.kind, .rain)
        XCTAssertTrue(a.message.contains("60%"))
    }

    func testRainBelowThreshold59IsNotRain() {
        XCTAssertEqual(advice(rainNow: 59.4, rainMax: 59).kind, .good)
    }

    func testRainUsesMaxOfNowAndDaily() {
        let a = advice(rainNow: 10, rainMax: 85)
        XCTAssertEqual(a.kind, .rain)
        XCTAssertTrue(a.message.contains("85%"))
        XCTAssertEqual(advice(rainNow: 70, rainMax: 20).kind, .rain)
    }

    func testRainNilBothFallsThrough() {
        XCTAssertEqual(advice(rainNow: nil, rainMax: nil).kind, .good)
        XCTAssertNil(WeatherAdviceRules.effectivePrecipitation(now: nil, max: nil))
        XCTAssertEqual(WeatherAdviceRules.effectivePrecipitation(now: nil, max: 40), 40)
    }

    func testExtremeHeatAtThreshold35() {
        XCTAssertEqual(advice(apparent: 35).kind, .extremeHeat)
        XCTAssertEqual(advice(apparent: 34.9).kind, .hot)
    }

    func testHotAtThreshold30() {
        XCTAssertEqual(advice(apparent: 30).kind, .hot)
        XCTAssertEqual(advice(apparent: 29.9).kind, .good)
    }

    func testColdAtThreshold10() {
        XCTAssertEqual(advice(apparent: 10).kind, .cold)
        XCTAssertEqual(advice(apparent: 10.1).kind, .good)
    }

    func testWindyAtThreshold10() {
        XCTAssertEqual(advice(wind: 10).kind, .windy)
        XCTAssertEqual(advice(wind: 9.9).kind, .good)
    }

    func testPriorityRainOverHeat() {
        XCTAssertEqual(advice(rainNow: 80, apparent: 38).kind, .rain)
    }

    func testPriorityHeatOverWind() {
        XCTAssertEqual(advice(apparent: 36, wind: 15).kind, .extremeHeat)
        XCTAssertEqual(advice(apparent: 31, wind: 15).kind, .hot)
    }

    func testPriorityColdOverWind() {
        XCTAssertEqual(advice(apparent: 5, wind: 15).kind, .cold)
    }

    func testAdviceFromWeatherStruct() {
        let w = makeWeather(apparent: 22, precipNow: 10, precipMax: 65, wind: 3)
        XCTAssertEqual(WeatherAdviceRules.advice(for: w).kind, .rain)
    }
}

// MARK: - shouldShow

final class WeatherAnnouncementShouldShowTests: XCTestCase {
    private let cal = taipeiCalendar()

    func testDisabledNeverShows() {
        XCTAssertFalse(WeatherAnnouncementLogic.shouldShow(enabled: false, dismissedDay: nil,
                                                           today: makeDate(2026, 12, 25), calendar: cal))
    }

    func testNoDismissedShows() {
        XCTAssertTrue(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: nil,
                                                          today: makeDate(2026, 12, 25), calendar: cal))
    }

    func testDismissedTodayHides() {
        XCTAssertFalse(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: "2026-12-25",
                                                           today: makeDate(2026, 12, 25, 23, 59), calendar: cal))
    }

    func testDismissedYesterdayShows() {
        XCTAssertTrue(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: "2026-12-24",
                                                          today: makeDate(2026, 12, 25, 0, 1), calendar: cal))
    }

    /// 時鐘回撥：dismissed 為未來日期 → 視為非今天，顯示（不讓使用者卡在隱藏）
    func testDismissedTomorrowShows() {
        XCTAssertTrue(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: "2026-12-26",
                                                          today: makeDate(2026, 12, 25), calendar: cal))
    }

    func testCrossMonthNextDayShows() {
        XCTAssertTrue(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: "2026-11-30",
                                                          today: makeDate(2026, 12, 1), calendar: cal))
    }

    func testCrossYearNextDayShows() {
        XCTAssertTrue(WeatherAnnouncementLogic.shouldShow(enabled: true, dismissedDay: "2026-12-31",
                                                          today: makeDate(2027, 1, 1, 0, 0), calendar: cal))
    }

    func testDayKeyFormatUsesCalendarTimeZone() {
        XCTAssertEqual(WeatherAnnouncementLogic.dayKey(for: makeDate(2027, 1, 5, 0, 30), calendar: cal), "2027-01-05")
    }
}

// MARK: - Cache freshness

final class WeatherAnnouncementCacheTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func fresh(ageSec: TimeInterval, lat: Double = 24.9603, lon: Double = 121.5399) -> Bool {
        let w = makeWeather(fetchedAt: base)
        return WeatherAnnouncementLogic.isCacheFresh(w, now: base.addingTimeInterval(ageSec),
                                                     latitude: lat, longitude: lon)
    }

    func testAge3599IsFresh() { XCTAssertTrue(fresh(ageSec: 3599)) }

    func testAge3600IsExpired() { XCTAssertFalse(fresh(ageSec: 3600)) }

    func testFutureFetchedAtIsExpired() { XCTAssertFalse(fresh(ageSec: -1)) }

    func testDistanceOver10kmIsExpired() {
        // 緯度 +0.1° ≈ 11.1 km
        XCTAssertFalse(fresh(ageSec: 60, lat: 24.9603 + 0.1))
    }

    func testDistanceWithin10kmIsFresh() {
        // 緯度 +0.08° ≈ 8.9 km
        XCTAssertTrue(fresh(ageSec: 60, lat: 24.9603 + 0.08))
    }

    func testHaversineKnownDistance() {
        // 緯度 1° ≈ 111.19 km
        let d = WeatherAnnouncementLogic.haversineMeters(lat1: 0, lon1: 0, lat2: 1, lon2: 0)
        XCTAssertEqual(d, 111_195, accuracy: 100)
        XCTAssertEqual(WeatherAnnouncementLogic.haversineMeters(lat1: 25, lon1: 121, lat2: 25, lon2: 121), 0, accuracy: 0.001)
    }
}

// MARK: - Parse

final class WeatherAnnouncementParseTests: XCTestCase {

    func testFullResponseAlignsCurrentHour() throws {
        let w = try parse(fullFixture)
        XCTAssertEqual(w.temperatureC, 19.0)
        XCTAssertEqual(w.apparentTemperatureC, 20.1)
        XCTAssertEqual(w.windSpeedMps, 2.27)
        XCTAssertEqual(w.highC, 20.1)
        XCTAssertEqual(w.lowC, 13.0)
        XCTAssertEqual(w.weatherCode, 51)
        // current 09:45 → hourly 09:00 → 45
        XCTAssertEqual(w.precipitationProbabilityNow, 45)
        XCTAssertEqual(w.precipitationProbabilityMax, 98)
        XCTAssertEqual(w.latitude, 24.96)
        XCTAssertEqual(w.fetchedAt, Date(timeIntervalSince1970: 0))
    }

    func testHourlyNullElementFallsBackToDailyMax() throws {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "hourly":{"time":["2026-12-25T08:00","2026-12-25T09:00"],"precipitation_probability":[30,null]},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0],"precipitation_probability_max":[70]}}
        """
        let w = try parse(json)
        XCTAssertEqual(w.precipitationProbabilityNow, 70)
    }

    func testHourlyMissingFallsBackToDailyMax() throws {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0],"precipitation_probability_max":[55]}}
        """
        let w = try parse(json)
        XCTAssertEqual(w.precipitationProbabilityNow, 55)
        XCTAssertEqual(w.precipitationProbabilityMax, 55)
    }

    func testNoPrecipitationAnywhereIsNil() throws {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0]}}
        """
        let w = try parse(json)
        XCTAssertNil(w.precipitationProbabilityNow)
        XCTAssertNil(w.precipitationProbabilityMax)
        XCTAssertEqual(WeatherAnnouncementLogic.percentText(w.precipitationProbabilityNow), "--")
    }

    func testDailyEmptyArrayThrows() {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[],"temperature_2m_min":[],"precipitation_probability_max":[]}}
        """
        XCTAssertThrowsError(try parse(json)) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.missingField("temperature_2m_max"))
        }
    }

    func testDailyMaxNullElementThrows() {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[null],"temperature_2m_min":[13.0]}}
        """
        XCTAssertThrowsError(try parse(json)) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.missingField("temperature_2m_max"))
        }
    }

    /// hourly 機率陣列比 time 陣列短：對齊到的索引越界 → 退今日最大值
    func testHourlyValuesShorterThanTimesFallsBackToDailyMax() throws {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "hourly":{"time":["2026-12-25T08:00","2026-12-25T09:00","2026-12-25T10:00"],"precipitation_probability":[30]},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0],"precipitation_probability_max":[66]}}
        """
        let w = try parse(json)
        XCTAssertEqual(w.precipitationProbabilityNow, 66)
        XCTAssertEqual(w.precipitationProbabilityMax, 66)
    }

    func testDailyMissingFieldThrows() {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1]}}
        """
        XCTAssertThrowsError(try parse(json)) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.missingField("temperature_2m_min"))
        }
    }

    func testDailyMissingEntirelyThrows() {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27}}
        """
        XCTAssertThrowsError(try parse(json)) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.missingField("daily"))
        }
    }

    func testCurrentMissingTemperatureThrows() {
        let json = """
        {"current":{"time":"2026-12-25T09:45","apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0]}}
        """
        XCTAssertThrowsError(try parse(json)) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.missingField("temperature_2m"))
        }
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try parse("not json {")) { error in
            XCTAssertEqual(error as? WeatherAnnouncementError, WeatherAnnouncementError.invalidJSON)
        }
        XCTAssertThrowsError(try parse("{\"current\": \"oops\"}"))
    }

    func testMissingWeatherCodeTolerated() throws {
        let json = """
        {"current":{"time":"2026-12-25T09:45","temperature_2m":19.0,"apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0]}}
        """
        let w = try parse(json)
        XCTAssertNil(w.weatherCode)
        XCTAssertNil(WeatherAnnouncementLogic.conditionText(code: w.weatherCode))
    }

    func testHourlyValueNoMatchingHourIsNil() {
        let v = WeatherAnnouncementLogic.hourlyValue(currentTime: "2026-12-25T23:15",
                                                     times: ["2026-12-25T00:00"], values: [10])
        XCTAssertNil(v)
    }
}

// MARK: - URL

final class WeatherAnnouncementURLTests: XCTestCase {

    func testForecastURLComponents() throws {
        let url = try XCTUnwrap(WeatherAnnouncementLogic.forecastURL(latitude: 24.9603, longitude: 121.5399))
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "https")
        XCTAssertEqual(comps.host, "api.open-meteo.com")
        XCTAssertEqual(comps.path, "/v1/forecast")
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] { q[item.name] = item.value ?? "" }
        XCTAssertEqual(q["latitude"], "24.9603")
        XCTAssertEqual(q["longitude"], "121.5399")
        XCTAssertEqual(q["current"], "temperature_2m,apparent_temperature,weather_code,wind_speed_10m")
        XCTAssertEqual(q["hourly"], "precipitation_probability")
        XCTAssertEqual(q["daily"], "temperature_2m_max,temperature_2m_min,precipitation_probability_max")
        XCTAssertEqual(q["timezone"], "auto")
        XCTAssertEqual(q["forecast_days"], "1")
        XCTAssertEqual(q["wind_speed_unit"], "ms")
        XCTAssertFalse((q["current"] ?? "").contains("precipitation_probability"))
    }

    func testForecastURLRejectsNonFiniteCoordinates() {
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: Double.nan, longitude: 121.5))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: 25, longitude: Double.nan))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: Double.infinity, longitude: 121.5))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: 25, longitude: -Double.infinity))
    }

    func testForecastURLRejectsOutOfRangeCoordinates() {
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: 90.0001, longitude: 0))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: -91, longitude: 0))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: 0, longitude: 180.5))
        XCTAssertNil(WeatherAnnouncementLogic.forecastURL(latitude: 0, longitude: -181))
    }

    func testForecastURLAcceptsBoundaryCoordinates() {
        XCTAssertNotNil(WeatherAnnouncementLogic.forecastURL(latitude: 90, longitude: 180))
        XCTAssertNotNil(WeatherAnnouncementLogic.forecastURL(latitude: -90, longitude: -180))
    }
}

// MARK: - Store

final class WeatherAnnouncementStoreTests: XCTestCase {
    private var suiteName: String = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let pair = makeWeatherDefaults("suite")
        defaults = pair.0
        suiteName = pair.1
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testEnabledDefaultsTrue() {
        XCTAssertTrue(WeatherAnnouncementStore(defaults: defaults).isEnabled())
    }

    func testDisablePersists() {
        WeatherAnnouncementStore(defaults: defaults).setEnabled(false)
        XCTAssertFalse(WeatherAnnouncementStore(defaults: defaults).isEnabled())
        XCTAssertEqual(defaults.object(forKey: WeatherAnnouncementStore.enabledKey) as? Bool, false)
    }

    func testDismissAndClear() {
        let store = WeatherAnnouncementStore(defaults: defaults)
        XCTAssertNil(store.dismissedDay())
        store.dismiss(today: makeDate(2026, 12, 25), calendar: taipeiCalendar())
        XCTAssertEqual(store.dismissedDay(), "2026-12-25")
        store.clearDismissed()
        XCTAssertNil(store.dismissedDay())
    }

    func testCacheRoundTrip() {
        let store = WeatherAnnouncementStore(defaults: defaults)
        XCTAssertNil(store.loadCache())
        let w = makeWeather(precipNow: nil)
        store.saveCache(w)
        XCTAssertEqual(store.loadCache(), w)
    }

    func testCorruptedCacheReturnsNil() {
        defaults.set(Data("garbage".utf8), forKey: WeatherAnnouncementStore.cacheKey)
        XCTAssertNil(WeatherAnnouncementStore(defaults: defaults).loadCache())
    }
}

// MARK: - Controller（同步部分，不打網路）

final class WeatherAnnouncementControllerTests: XCTestCase {
    private var suiteName: String = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let pair = makeWeatherDefaults("suite")
        defaults = pair.0
        suiteName = pair.1
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testLoadDoesNotReenterWhileLoading() {
        var calls = 0
        // 永不回呼：模擬請求進行中
        let fetcher: WeatherDataFetcher = { _, _ in calls += 1 }
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: fetcher, calendar: taipeiCalendar())
        c.load(latitude: 24.96, longitude: 121.54, force: false)
        c.load(latitude: 24.96, longitude: 121.54, force: true)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(c.isLoading)
    }

    func testFreshCacheSkipsFetchButForceBypasses() {
        var calls = 0
        let fetcher: WeatherDataFetcher = { _, _ in calls += 1 }
        let store = WeatherAnnouncementStore(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        store.saveCache(makeWeather(fetchedAt: now.addingTimeInterval(-60), lat: 24.96, lon: 121.54))
        let c = WeatherAnnouncementController(store: store, fetcher: fetcher, calendar: taipeiCalendar())
        c.load(latitude: 24.96, longitude: 121.54, force: false, now: now)
        XCTAssertEqual(calls, 0)
        XCTAssertNotNil(c.displayedWeather)
        XCTAssertFalse(c.isStale)
        c.load(latitude: 24.96, longitude: 121.54, force: true, now: now)
        XCTAssertEqual(calls, 1)
    }

    func testCloseForSessionHidesWithoutPersisting() {
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: taipeiCalendar())
        let now = makeDate(2026, 12, 25)
        XCTAssertTrue(c.shouldShowCard(now: now))
        c.closeForSession()
        XCTAssertFalse(c.shouldShowCard(now: now))
        XCTAssertNil(WeatherAnnouncementStore(defaults: defaults).dismissedDay())
    }

    func testDismissTodayThenNextDayShowsAndClearRestores() {
        let cal = taipeiCalendar()
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: cal)
        let today = makeDate(2026, 12, 25)
        c.dismissToday(now: today)
        XCTAssertFalse(c.shouldShowCard(now: today))
        XCTAssertTrue(c.isDismissedToday(now: today))
        XCTAssertTrue(c.shouldShowCard(now: makeDate(2026, 12, 26, 0, 1)))
        c.clearDismissed()
        XCTAssertTrue(c.shouldShowCard(now: today))
    }

    func testSetEnabledPersistsAndReloads() {
        let store = WeatherAnnouncementStore(defaults: defaults)
        let c = WeatherAnnouncementController(store: store, fetcher: { _, _ in }, calendar: taipeiCalendar())
        XCTAssertTrue(c.isEnabled)
        c.setEnabled(false)
        XCTAssertFalse(store.isEnabled())
        XCTAssertFalse(c.shouldShowCard(now: makeDate(2026, 12, 25)))
        store.setEnabled(true)
        c.reloadSettings()
        XCTAssertTrue(c.isEnabled)
    }

    func testSetEnabledTrueClearsClosedThisSession() {
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: taipeiCalendar())
        c.closeForSession()
        XCTAssertTrue(c.closedThisSession)
        c.setEnabled(true)
        XCTAssertFalse(c.closedThisSession)
        XCTAssertTrue(c.isCardVisible)
    }

    func testClearDismissedAlsoClearsClosedThisSession() {
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: taipeiCalendar())
        c.closeForSession()
        XCTAssertFalse(c.isCardVisible)
        c.clearDismissed()
        XCTAssertFalse(c.closedThisSession)
        XCTAssertTrue(c.isCardVisible)
    }

    /// 前一天勾「今天不顯示」→ 隔天回前景 reloadSettings 更新 dayKey → isCardVisible 由 false 轉 true
    func testReloadSettingsAcrossDayUpdatesDayKeyAndRestoresCard() {
        let cal = taipeiCalendar()
        var now = makeDate(2026, 12, 24, 22, 0)
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: cal,
                                              nowProvider: { now })
        XCTAssertEqual(c.dayKey, "2026-12-24")
        c.dismissToday(now: now)
        XCTAssertFalse(c.isCardVisible)

        now = makeDate(2026, 12, 25, 7, 0)
        // 尚未 reload：仍以舊 dayKey 判定（確定性的單次轉換）
        XCTAssertFalse(c.isCardVisible)
        c.reloadSettings()
        XCTAssertEqual(c.dayKey, "2026-12-25")
        XCTAssertTrue(c.isCardVisible)
    }

    /// dayKey 尚未更新（跨午夜未回前景）時勾「今天不顯示」：dismissToday 會同步 dayKey，卡片確實隱藏
    func testDismissTodayWithStaleDayKeyStillHides() {
        let cal = taipeiCalendar()
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in }, calendar: cal,
                                              nowProvider: { makeDate(2026, 12, 24, 23, 59) })
        c.dismissToday(now: makeDate(2026, 12, 25, 0, 5))
        XCTAssertEqual(c.dayKey, "2026-12-25")
        XCTAssertFalse(c.isCardVisible)
    }

    func testLoadWithInvalidCoordinateNoCacheFailsWithoutFetching() {
        var calls = 0
        let c = WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                              fetcher: { _, _ in calls += 1 }, calendar: taipeiCalendar())
        c.load(latitude: Double.nan, longitude: 121.54, force: false)
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(c.isFailed)
    }
}

// MARK: - Controller（非同步完成 / 失敗流程）
//
// mock fetcher 同步呼叫 completion；controller 以 DispatchQueue.main.async 切回主執行緒處理。
// 測試在 load 之後再排一個 DispatchQueue.main.async 斷言，靠 main queue FIFO 保證 handle 已先執行。

private final class MockWeatherFetcher {
    var results: [Result<Data, Error>]
    private(set) var calls = 0

    init(_ results: [Result<Data, Error>]) {
        self.results = results
    }

    var fetcher: WeatherDataFetcher {
        return { _, completion in
            self.calls += 1
            let result: Result<Data, Error> = self.results.isEmpty
                ? .failure(WeatherAnnouncementError.badResponse)
                : self.results.removeFirst()
            completion(result)
        }
    }
}

final class WeatherAnnouncementControllerAsyncTests: XCTestCase {
    private var suiteName: String = ""
    private var defaults: UserDefaults!
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let lat = 24.96
    private let lon = 121.54

    override func setUp() {
        super.setUp()
        let pair = makeWeatherDefaults("asyncSuite")
        defaults = pair.0
        suiteName = pair.1
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func makeController(_ mock: MockWeatherFetcher) -> WeatherAnnouncementController {
        let now = fixedNow
        return WeatherAnnouncementController(store: WeatherAnnouncementStore(defaults: defaults),
                                             fetcher: mock.fetcher,
                                             calendar: taipeiCalendar(),
                                             nowProvider: { now })
    }

    /// 2 小時前的快取（已過期，同座標）
    private func saveExpiredCache() -> DailyWeather {
        let cache = makeWeather(fetchedAt: fixedNow.addingTimeInterval(-7200), lat: lat, lon: lon)
        WeatherAnnouncementStore(defaults: defaults).saveCache(cache)
        return cache
    }

    private func afterMainQueue(_ block: @escaping () -> Void) {
        let exp = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            block()
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
    }

    private var networkError: Error {
        return NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: nil)
    }

    func testSuccessParsesSavesCacheAndUpdatesState() {
        let mock = MockWeatherFetcher([.success(Data(fullFixture.utf8))])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)
        XCTAssertTrue(c.isLoading)

        afterMainQueue {
            XCTAssertEqual(mock.calls, 1)
            XCTAssertFalse(c.isLoading)
            XCTAssertFalse(c.isStale)
            XCTAssertFalse(c.isFailed)
            let shown = c.displayedWeather
            XCTAssertEqual(shown?.temperatureC, 19.0)
            XCTAssertEqual(shown?.precipitationProbabilityNow, 45)
            XCTAssertEqual(shown?.fetchedAt, self.fixedNow)
            XCTAssertEqual(shown?.latitude, self.lat)
            let cached = WeatherAnnouncementStore(defaults: self.defaults).loadCache()
            XCTAssertEqual(cached, shown)
            if let shown = shown {
                XCTAssertEqual(c.state, .loaded(shown, isStale: false))
            }
        }
    }

    func testNetworkFailureWithExpiredCacheShowsStale() {
        let cache = saveExpiredCache()
        let mock = MockWeatherFetcher([.failure(networkError)])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)

        afterMainQueue {
            XCTAssertEqual(mock.calls, 1)
            XCTAssertFalse(c.isLoading)
            XCTAssertFalse(c.isFailed)
            XCTAssertTrue(c.isStale)
            XCTAssertEqual(c.displayedWeather, cache)
            XCTAssertEqual(c.state, .loaded(cache, isStale: true))
            XCTAssertEqual(WeatherAnnouncementStore(defaults: self.defaults).loadCache(), cache)
        }
    }

    func testNetworkFailureWithoutCacheFails() {
        let mock = MockWeatherFetcher([.failure(networkError)])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)

        afterMainQueue {
            XCTAssertEqual(mock.calls, 1)
            XCTAssertFalse(c.isLoading)
            XCTAssertTrue(c.isFailed)
            XCTAssertNil(c.displayedWeather)
        }
    }

    func testBadJSONWithCacheKeepsCacheAndShowsStale() {
        let cache = saveExpiredCache()
        let mock = MockWeatherFetcher([.success(Data("not json {".utf8))])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)

        afterMainQueue {
            XCTAssertTrue(c.isStale)
            XCTAssertFalse(c.isFailed)
            XCTAssertEqual(c.displayedWeather, cache)
            XCTAssertEqual(WeatherAnnouncementStore(defaults: self.defaults).loadCache(), cache)
        }
    }

    func testMissingFieldWithCacheKeepsCacheAndShowsStale() {
        let cache = saveExpiredCache()
        let json = """
        {"current":{"time":"2026-12-25T09:45","apparent_temperature":20.1,"wind_speed_10m":2.27},
         "daily":{"temperature_2m_max":[20.1],"temperature_2m_min":[13.0]}}
        """
        let mock = MockWeatherFetcher([.success(Data(json.utf8))])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: true)

        afterMainQueue {
            XCTAssertTrue(c.isStale)
            XCTAssertEqual(c.displayedWeather, cache)
            XCTAssertEqual(WeatherAnnouncementStore(defaults: self.defaults).loadCache(), cache)
        }
    }

    func testBadJSONWithoutCacheFails() {
        let mock = MockWeatherFetcher([.success(Data("{\"current\": \"oops\"}".utf8))])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)

        afterMainQueue {
            XCTAssertTrue(c.isFailed)
            XCTAssertNil(c.displayedWeather)
            XCTAssertNil(WeatherAnnouncementStore(defaults: self.defaults).loadCache())
        }
    }

    func testCanRefreshAgainAfterLoadingFinishes() {
        let mock = MockWeatherFetcher([.failure(networkError), .success(Data(fullFixture.utf8))])
        let c = makeController(mock)
        c.load(latitude: lat, longitude: lon, force: false)

        afterMainQueue {
            XCTAssertEqual(mock.calls, 1)
            XCTAssertTrue(c.isFailed)
        }

        c.load(latitude: lat, longitude: lon, force: true)
        XCTAssertEqual(mock.calls, 2)

        afterMainQueue {
            XCTAssertFalse(c.isLoading)
            XCTAssertFalse(c.isFailed)
            XCTAssertEqual(c.displayedWeather?.temperatureC, 19.0)
        }
    }
}

// MARK: - Display helpers

final class WeatherAnnouncementFormatTests: XCTestCase {

    func testTimeAndDateText() {
        let cal = taipeiCalendar()
        let d = makeDate(2026, 12, 25, 9, 5)
        XCTAssertEqual(WeatherAnnouncementLogic.timeText(d, calendar: cal), "09:05")
        XCTAssertEqual(WeatherAnnouncementLogic.dateText(d, calendar: cal), "12/25（週五）")
    }

    func testFetchedAtTextSameDayIsTimeOnly() {
        let cal = taipeiCalendar()
        XCTAssertEqual(WeatherAnnouncementLogic.fetchedAtText(makeDate(2026, 12, 25, 0, 5),
                                                              now: makeDate(2026, 12, 25, 23, 59),
                                                              calendar: cal), "00:05")
    }

    func testFetchedAtTextYesterdayIncludesDate() {
        let cal = taipeiCalendar()
        XCTAssertEqual(WeatherAnnouncementLogic.fetchedAtText(makeDate(2026, 12, 24, 23, 50),
                                                              now: makeDate(2026, 12, 25, 0, 10),
                                                              calendar: cal), "12/24 23:50")
    }

    func testFetchedAtTextCrossMonth() {
        let cal = taipeiCalendar()
        XCTAssertEqual(WeatherAnnouncementLogic.fetchedAtText(makeDate(2026, 11, 30, 18, 3),
                                                              now: makeDate(2026, 12, 1, 7, 0),
                                                              calendar: cal), "11/30 18:03")
    }

    func testFetchedAtTextCrossYearIncludesYear() {
        let cal = taipeiCalendar()
        XCTAssertEqual(WeatherAnnouncementLogic.fetchedAtText(makeDate(2026, 12, 31, 22, 0),
                                                              now: makeDate(2027, 1, 1, 8, 0),
                                                              calendar: cal), "2026/12/31 22:00")
    }

    func testPercentText() {
        XCTAssertEqual(WeatherAnnouncementLogic.percentText(44.6), "45%")
        XCTAssertEqual(WeatherAnnouncementLogic.percentText(nil), "--")
    }
}
