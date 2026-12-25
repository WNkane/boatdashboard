import Foundation
import Combine

// MARK: - 首頁天氣公告（Open-Meteo）
//
// 與既有 CWA 測站天氣（WeatherService / WeatherStatusRow）完全獨立：
// - 資料來源：Open-Meteo 免金鑰預報 API（目前 / 每小時 / 今日）
// - 純邏輯（URL 組裝、解析、訓練建議、顯示判定、快取過期）皆為 static 純函式，可單元測試
// - 本功能絕不呼叫任何定位授權請求；座標由呼叫端在「已授權」時提供

// MARK: - Data

/// 今日天氣快照。缺關鍵欄位時解析器直接 throw，不以 0 假造。
struct DailyWeather: Codable, Equatable {
    /// 目前溫度 °C
    var temperatureC: Double
    /// 目前體感溫度 °C
    var apparentTemperatureC: Double
    /// 目前小時降雨機率 %（hourly 對齊目前小時；找不到退今日最大值；皆無為 nil）
    var precipitationProbabilityNow: Double?
    /// 今日降雨機率最大值 %（無資料為 nil）
    var precipitationProbabilityMax: Double?
    /// 風速 m/s（10 m 高）
    var windSpeedMps: Double
    /// 今日高溫 °C
    var highC: Double
    /// 今日低溫 °C
    var lowC: Double
    /// WMO 天氣代碼（缺失容忍）
    var weatherCode: Int?
    /// 抓取時間（快取判定用）
    var fetchedAt: Date
    var latitude: Double
    var longitude: Double
}

enum WeatherAnnouncementError: Error, Equatable {
    case invalidJSON
    case missingField(String)
    case badResponse
    case httpStatus(Int)
    case invalidURL
}

// MARK: - Training Advice

enum WeatherAdviceKind: String, Equatable {
    case rain
    case extremeHeat
    case hot
    case cold
    case windy
    case good
}

struct WeatherAdvice: Equatable {
    let kind: WeatherAdviceKind
    let message: String
}

/// 訓練建議規則：門檻集中於此，優先序 雨 > 酷熱 > 高溫 > 寒冷 > 強風 > 適合戶外。
enum WeatherAdviceRules {
    /// 降雨機率（目前小時與今日最大取較大者）>= 此值 → 雨天
    static let rainProbabilityPercent: Double = 60
    /// 體感 >= 此值 → 酷熱
    static let extremeHeatApparentC: Double = 35
    /// 體感 >= 此值 → 高溫
    static let hotApparentC: Double = 30
    /// 體感 <= 此值 → 寒冷
    static let coldApparentC: Double = 10
    /// 風速 >= 此值 → 強風
    static let strongWindMps: Double = 10

    static func advice(for weather: DailyWeather) -> WeatherAdvice {
        return advice(precipitationNow: weather.precipitationProbabilityNow,
                      precipitationMax: weather.precipitationProbabilityMax,
                      apparentC: weather.apparentTemperatureC,
                      windMps: weather.windSpeedMps)
    }

    /// 判定用降雨機率：兩者取較大；皆無為 nil
    static func effectivePrecipitation(now: Double?, max: Double?) -> Double? {
        if let a = now, let b = max { return Swift.max(a, b) }
        if let a = now { return a }
        if let b = max { return b }
        return nil
    }

    static func advice(precipitationNow: Double?,
                       precipitationMax: Double?,
                       apparentC: Double,
                       windMps: Double) -> WeatherAdvice {
        if let rain = effectivePrecipitation(now: precipitationNow, max: precipitationMax),
           rain >= rainProbabilityPercent {
            let pct = Int(rain.rounded())
            return WeatherAdvice(kind: .rain,
                                 message: "降雨機率 \(pct)%，建議改室內訓練或跑步機")
        }
        let feels = String(format: "%.0f", apparentC)
        if apparentC >= extremeHeatApparentC {
            return WeatherAdvice(kind: .extremeHeat,
                                 message: "體感 \(feels)°C 酷熱：加強補水並降低強度，避開正午時段")
        }
        if apparentC >= hotApparentC {
            return WeatherAdvice(kind: .hot,
                                 message: "體感 \(feels)°C 偏熱：適度降低強度並記得補水")
        }
        if apparentC <= coldApparentC {
            return WeatherAdvice(kind: .cold,
                                 message: "體感 \(feels)°C 寒冷：注意保暖、分層穿著並充分熱身")
        }
        if windMps >= strongWindMps {
            let wind = String(format: "%.1f", windMps)
            return WeatherAdvice(kind: .windy,
                                 message: "風速 \(wind) m/s 強風：注意側風與逆風配速，公路車請小心")
        }
        return WeatherAdvice(kind: .good, message: "天氣條件良好，適合戶外訓練")
    }
}

// MARK: - Pure Logic

enum WeatherAnnouncementLogic {
    /// 快取有效期（秒）：age < 此值才算新鮮
    static let cacheMaxAgeSec: TimeInterval = 3600
    /// 座標與快取相距超過此距離（公尺）視為過期
    static let cacheMaxDistanceMeters: Double = 10_000

    // MARK: URL

    /// 非有限值或超出範圍（緯度 ±90、經度 ±180）→ nil
    static func forecastURL(latitude: Double, longitude: Double) -> URL? {
        guard latitude.isFinite, longitude.isFinite,
              latitude >= -90, latitude <= 90,
              longitude >= -180, longitude <= 180 else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.open-meteo.com"
        components.path = "/v1/forecast"
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,apparent_temperature,weather_code,wind_speed_10m"),
            URLQueryItem(name: "hourly", value: "precipitation_probability"),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "1"),
            URLQueryItem(name: "wind_speed_unit", value: "ms")
        ]
        return components.url
    }

    // MARK: Parse

    private struct RawResponse: Decodable {
        let current: RawCurrent?
        let hourly: RawHourly?
        let daily: RawDaily?
    }

    private struct RawCurrent: Decodable {
        let time: String?
        let temperature: Double?
        let apparentTemperature: Double?
        let weatherCode: Double?
        let windSpeed: Double?

        enum CodingKeys: String, CodingKey {
            case time
            case temperature = "temperature_2m"
            case apparentTemperature = "apparent_temperature"
            case weatherCode = "weather_code"
            case windSpeed = "wind_speed_10m"
        }
    }

    private struct RawHourly: Decodable {
        let time: [String]?
        let precipitationProbability: [Double?]?

        enum CodingKeys: String, CodingKey {
            case time
            case precipitationProbability = "precipitation_probability"
        }
    }

    private struct RawDaily: Decodable {
        let temperatureMax: [Double?]?
        let temperatureMin: [Double?]?
        let precipitationProbabilityMax: [Double?]?

        enum CodingKeys: String, CodingKey {
            case temperatureMax = "temperature_2m_max"
            case temperatureMin = "temperature_2m_min"
            case precipitationProbabilityMax = "precipitation_probability_max"
        }
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let v = value, v.isFinite else { return nil }
        return v
    }

    private static func firstFinite(_ values: [Double?]?) -> Double? {
        guard let values = values, let first = values.first else { return nil }
        return finite(first)
    }

    /// 解析 Open-Meteo 回應。錯誤 JSON 或缺關鍵欄位（目前溫度 / 體感 / 風速 / 今日高低溫）→ throw。
    static func parse(data: Data, fetchedAt: Date, latitude: Double, longitude: Double) throws -> DailyWeather {
        let raw: RawResponse
        do {
            raw = try JSONDecoder().decode(RawResponse.self, from: data)
        } catch {
            throw WeatherAnnouncementError.invalidJSON
        }

        guard let current = raw.current else { throw WeatherAnnouncementError.missingField("current") }
        guard let temperature = finite(current.temperature) else {
            throw WeatherAnnouncementError.missingField("temperature_2m")
        }
        guard let apparent = finite(current.apparentTemperature) else {
            throw WeatherAnnouncementError.missingField("apparent_temperature")
        }
        guard let wind = finite(current.windSpeed) else {
            throw WeatherAnnouncementError.missingField("wind_speed_10m")
        }
        guard let daily = raw.daily else { throw WeatherAnnouncementError.missingField("daily") }
        guard let high = firstFinite(daily.temperatureMax) else {
            throw WeatherAnnouncementError.missingField("temperature_2m_max")
        }
        guard let low = firstFinite(daily.temperatureMin) else {
            throw WeatherAnnouncementError.missingField("temperature_2m_min")
        }

        let dailyMax = firstFinite(daily.precipitationProbabilityMax)
        var now = hourlyValue(currentTime: current.time,
                              times: raw.hourly?.time,
                              values: raw.hourly?.precipitationProbability)
        if now == nil { now = dailyMax }

        var code: Int? = nil
        if let c = finite(current.weatherCode) { code = Int(c) }

        return DailyWeather(temperatureC: temperature,
                            apparentTemperatureC: apparent,
                            precipitationProbabilityNow: now,
                            precipitationProbabilityMax: dailyMax,
                            windSpeedMps: wind,
                            highC: high,
                            lowC: low,
                            weatherCode: code,
                            fetchedAt: fetchedAt,
                            latitude: latitude,
                            longitude: longitude)
    }

    /// 依 current.time 的小時前綴（"yyyy-MM-ddTHH"）對齊 hourly 陣列；找不到或該格為 null → nil
    static func hourlyValue(currentTime: String?, times: [String]?, values: [Double?]?) -> Double? {
        guard let currentTime = currentTime, currentTime.count >= 13,
              let times = times, let values = values else { return nil }
        let prefix = String(currentTime.prefix(13))
        let index: Int? = times.firstIndex(where: { $0.hasPrefix(prefix) })
        guard let i = index, i < values.count else { return nil }
        return finite(values[i])
    }

    // MARK: Show / Dismiss

    /// 日期字串 yyyy-MM-dd（以注入的 Calendar 計算，不受語系影響）
    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// 是否顯示公告卡：
    /// - enabled == false → 不顯示
    /// - dismissedDay == 今天 → 不顯示
    /// - 其餘（無 dismissed、昨天或更早、未來日期＝時鐘回撥）→ 顯示（不讓使用者被卡在隱藏狀態）
    static func shouldShow(enabled: Bool, dismissedDay: String?, today: Date, calendar: Calendar) -> Bool {
        guard enabled else { return false }
        guard let dismissed = dismissedDay else { return true }
        return dismissed != dayKey(for: today, calendar: calendar)
    }

    // MARK: Cache

    /// 兩點大圓距離（公尺，haversine）
    static func haversineMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6_371_000.0
        let p1 = lat1 * Double.pi / 180
        let p2 = lat2 * Double.pi / 180
        let dp = (lat2 - lat1) * Double.pi / 180
        let dl = (lon2 - lon1) * Double.pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        let c = 2 * atan2(sqrt(a), sqrt(Swift.max(0, 1 - a)))
        return r * c
    }

    /// 快取是否新鮮：0 <= age < 3600 且距離 <= 10 km。fetchedAt 在未來（時鐘回撥）視為過期。
    static func isCacheFresh(_ cache: DailyWeather, now: Date, latitude: Double, longitude: Double) -> Bool {
        let age = now.timeIntervalSince(cache.fetchedAt)
        if age < 0 { return false }
        if age >= cacheMaxAgeSec { return false }
        let distance = haversineMeters(lat1: cache.latitude, lon1: cache.longitude,
                                       lat2: latitude, lon2: longitude)
        return distance <= cacheMaxDistanceMeters
    }

    // MARK: Display helpers

    /// "HH:mm"（以注入的 Calendar 計算）
    static func timeText(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// 資料時間（日期感知）：
    /// - 與 now 同一天 → "HH:mm"
    /// - 不同天、同年 → "M/d HH:mm"
    /// - 不同年 → "yyyy/M/d HH:mm"
    static func fetchedAtText(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = timeText(date, calendar: calendar)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let nowYear = calendar.component(.year, from: now)
        if let y = c.year, y != nowYear {
            return "\(y)/\(c.month ?? 0)/\(c.day ?? 0) \(time)"
        }
        return "\(c.month ?? 0)/\(c.day ?? 0) \(time)"
    }

    /// "M/d（週X）"
    static func dateText(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.month, .day, .weekday], from: date)
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let w = c.weekday ?? 1
        let name = (w >= 1 && w <= 7) ? names[w - 1] : ""
        return "\(c.month ?? 0)/\(c.day ?? 0)（週\(name)）"
    }

    static func percentText(_ value: Double?) -> String {
        guard let v = value else { return "--" }
        return "\(Int(v.rounded()))%"
    }

    /// WMO 天氣代碼 → 簡短描述（未知 / 缺失為 nil）
    static func conditionText(code: Int?) -> String? {
        guard let code = code else { return nil }
        switch code {
        case 0: return "晴"
        case 1, 2: return "晴時多雲"
        case 3: return "陰"
        case 45, 48: return "霧"
        case 51, 53, 55, 56, 57: return "毛毛雨"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "雨"
        case 71, 73, 75, 77, 85, 86: return "雪"
        case 95, 96, 99: return "雷雨"
        default: return nil
        }
    }

    /// WMO 天氣代碼 → SF Symbol
    static func conditionSymbol(code: Int?) -> String {
        guard let code = code else { return "thermometer.medium" }
        switch code {
        case 0: return "sun.max.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "thermometer.medium"
        }
    }
}

// MARK: - Store (UserDefaults)

struct WeatherAnnouncementStore {
    static let enabledKey = "weatherAnnouncementEnabled_v1"
    static let dismissedDayKey = "weatherAnnouncementDismissedDay_v1"
    static let cacheKey = "weatherAnnouncementCache_v1"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 缺值預設 true
    func isEnabled() -> Bool {
        return defaults.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    func dismissedDay() -> String? {
        return defaults.string(forKey: Self.dismissedDayKey)
    }

    func dismiss(today: Date, calendar: Calendar) {
        defaults.set(WeatherAnnouncementLogic.dayKey(for: today, calendar: calendar),
                     forKey: Self.dismissedDayKey)
    }

    func clearDismissed() {
        defaults.removeObject(forKey: Self.dismissedDayKey)
    }

    /// 損毀或不存在 → nil
    func loadCache() -> DailyWeather? {
        guard let data = defaults.data(forKey: Self.cacheKey) else { return nil }
        return try? JSONDecoder().decode(DailyWeather.self, from: data)
    }

    func saveCache(_ weather: DailyWeather) {
        guard let data = try? JSONEncoder().encode(weather) else { return }
        defaults.set(data, forKey: Self.cacheKey)
    }
}

// MARK: - Network (thin wrapper)

/// 抓取資料：完成回呼可能在任意執行緒，呼叫端負責切回主執行緒
typealias WeatherDataFetcher = (URL, @escaping (Result<Data, Error>) -> Void) -> Void

enum WeatherAnnouncementNetwork {
    static let timeoutSec: TimeInterval = 15

    static let urlSessionFetcher: WeatherDataFetcher = { url, completion in
        var request = URLRequest(url: url)
        request.timeoutInterval = WeatherAnnouncementNetwork.timeoutSec
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(WeatherAnnouncementError.badResponse))
                return
            }
            guard http.statusCode == 200 else {
                completion(.failure(WeatherAnnouncementError.httpStatus(http.statusCode)))
                return
            }
            guard let data = data else {
                completion(.failure(WeatherAnnouncementError.badResponse))
                return
            }
            completion(.success(data))
        }
        task.resume()
    }
}

// MARK: - Controller

/// 首頁天氣公告控制器。
/// 採「主執行緒限定」約定（比照 LocationManager）：所有狀態只在主執行緒讀寫，
/// 網路回呼一律以 DispatchQueue.main.async 切回主執行緒後才更新。
/// `shared` 讓首頁與設定頁共用同一份狀態（route 切換時 view 重建，狀態不遺失）。
final class WeatherAnnouncementController: ObservableObject {
    enum LoadState: Equatable {
        case idle
        case loading
        /// isStale：抓取失敗，顯示的是過期快取
        case loaded(DailyWeather, isStale: Bool)
        /// 抓取失敗且無任何快取
        case failed
    }

    static let shared = WeatherAnnouncementController()

    @Published private(set) var state: LoadState = .idle
    /// 目前可顯示的天氣（新抓取或快取；loading 期間保留舊值）
    @Published private(set) var displayedWeather: DailyWeather?
    @Published private(set) var isEnabled: Bool
    @Published private(set) var dismissedDay: String?
    /// 未勾「今天不顯示」直接關閉：只在本次 App 執行期間隱藏
    @Published private(set) var closedThisSession: Bool = false
    /// 最近一次 reloadSettings 時的日期 key（yyyy-MM-dd）。
    /// 跨日時此值改變 → 觸發首頁 / 設定頁重繪，讓 dismissed 判定與標題日期跟著更新。
    @Published private(set) var dayKey: String

    private let store: WeatherAnnouncementStore
    private let fetcher: WeatherDataFetcher
    private let calendar: Calendar
    private let nowProvider: () -> Date

    init(store: WeatherAnnouncementStore = WeatherAnnouncementStore(),
         fetcher: @escaping WeatherDataFetcher = WeatherAnnouncementNetwork.urlSessionFetcher,
         calendar: Calendar = Calendar.current,
         nowProvider: @escaping () -> Date = { Date() }) {
        self.store = store
        self.fetcher = fetcher
        self.calendar = calendar
        self.nowProvider = nowProvider
        self.isEnabled = store.isEnabled()
        self.dismissedDay = store.dismissedDay()
        self.dayKey = WeatherAnnouncementLogic.dayKey(for: nowProvider(), calendar: calendar)
    }

    var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    var isStale: Bool {
        if case .loaded(_, let stale) = state { return stale }
        return false
    }

    // MARK: Settings

    /// 重讀 UserDefaults 並更新日期 key（進首頁 / 設定頁、App 回前景時呼叫）
    func reloadSettings(now: Date? = nil) {
        let enabled = store.isEnabled()
        if enabled != isEnabled { isEnabled = enabled }
        let dismissed = store.dismissedDay()
        if dismissed != dismissedDay { dismissedDay = dismissed }
        let key = WeatherAnnouncementLogic.dayKey(for: now ?? nowProvider(), calendar: calendar)
        if key != dayKey { dayKey = key }
    }

    func setEnabled(_ enabled: Bool) {
        store.setEnabled(enabled)
        isEnabled = enabled
        if enabled { closedThisSession = false }
    }

    func isDismissedToday(now: Date) -> Bool {
        guard let d = dismissedDay else { return false }
        return d == WeatherAnnouncementLogic.dayKey(for: now, calendar: calendar)
    }

    func shouldShowCard(now: Date) -> Bool {
        if closedThisSession { return false }
        return WeatherAnnouncementLogic.shouldShow(enabled: isEnabled,
                                                   dismissedDay: dismissedDay,
                                                   today: now,
                                                   calendar: calendar)
    }

    /// 首頁用的顯示判定：以已發布的 dayKey 為「今天」（而非即時 Date()），
    /// 讓跨日只在 reloadSettings 更新 dayKey 時發生一次確定的 false → true 轉換。
    var isCardVisible: Bool {
        if closedThisSession { return false }
        guard isEnabled else { return false }
        guard let dismissed = dismissedDay else { return true }
        return dismissed != dayKey
    }

    /// 勾選「今天不顯示」後關閉：寫入 dismissedDay，隔天恢復
    func dismissToday(now: Date) {
        store.dismiss(today: now, calendar: calendar)
        let key = WeatherAnnouncementLogic.dayKey(for: now, calendar: calendar)
        if key != dayKey { dayKey = key }
        dismissedDay = store.dismissedDay()
    }

    /// 未勾選直接關閉：僅本次執行期間隱藏，不寫入 dismissed
    func closeForSession() {
        closedThisSession = true
    }

    /// 設定頁「今天重新顯示」
    func clearDismissed() {
        store.clearDismissed()
        dismissedDay = nil
        closedThisSession = false
    }

    // MARK: Loading

    /// 載入天氣。loading 中不重入（手動刷新亦同）。
    /// - Parameter force: true → 繞過快取強制抓取（手動重新整理）
    /// - Parameter now: 快取判定時間；nil → nowProvider()
    func load(latitude: Double, longitude: Double, force: Bool, now: Date? = nil) {
        if isLoading { return }
        let checkTime: Date = now ?? nowProvider()

        let cache = store.loadCache()
        if !force, let cache = cache,
           WeatherAnnouncementLogic.isCacheFresh(cache, now: checkTime, latitude: latitude, longitude: longitude) {
            displayedWeather = cache
            state = .loaded(cache, isStale: false)
            return
        }

        guard let url = WeatherAnnouncementLogic.forecastURL(latitude: latitude, longitude: longitude) else {
            finishWithFailure(cache: cache)
            return
        }

        if displayedWeather == nil, let cache = cache { displayedWeather = cache }
        state = .loading

        fetcher(url) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.handle(result: result, latitude: latitude, longitude: longitude, cache: cache)
            }
        }
    }

    private func handle(result: Result<Data, Error>, latitude: Double, longitude: Double, cache: DailyWeather?) {
        switch result {
        case .success(let data):
            do {
                let weather = try WeatherAnnouncementLogic.parse(data: data, fetchedAt: nowProvider(),
                                                                 latitude: latitude, longitude: longitude)
                store.saveCache(weather)
                displayedWeather = weather
                state = .loaded(weather, isStale: false)
            } catch {
                print("WeatherAnnouncement parse error: \(error)")
                finishWithFailure(cache: cache)
            }
        case .failure(let error):
            print("WeatherAnnouncement fetch error: \(error.localizedDescription)")
            finishWithFailure(cache: cache)
        }
    }

    private func finishWithFailure(cache: DailyWeather?) {
        // 有快取（即使過期）→ 顯示快取並標註離線；無快取 → failed
        let fallback = cache ?? displayedWeather
        if let fallback = fallback {
            displayedWeather = fallback
            state = .loaded(fallback, isStale: true)
        } else {
            state = .failed
        }
    }
}
