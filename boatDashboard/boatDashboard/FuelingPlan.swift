import Foundation
import Combine

// MARK: - Fueling Action

/// 水站補給動作。rawValue 會寫入持久化資料，不可更改既有 case 名稱。
enum FuelingAction: String, Codable, CaseIterable, Identifiable {
    case gel
    case water
    case salt
    case bar

    var id: String { rawValue }

    /// 繁體中文顯示名稱
    var displayName: String {
        switch self {
        case .gel:   return "能量膠"
        case .water: return "補水"
        case .salt:  return "鹽錠"
        case .bar:   return "能量棒"
        }
    }
}

// MARK: - Aid Station

struct AidStation: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    /// 水站距離（公尺），以大會正式公告為準
    var distanceMeters: Double
    /// 單站可同時設定多個動作，例如 [.gel, .water, .salt]
    var actions: [FuelingAction]
    var note: String?

    init(id: UUID = UUID(),
         name: String,
         distanceMeters: Double,
         actions: [FuelingAction],
         note: String? = nil) {
        self.id             = id
        self.name           = name
        self.distanceMeters = distanceMeters
        self.actions        = actions
        self.note           = note
    }
}

// MARK: - Fueling Plan

struct FuelingPlan: Identifiable, Codable, Equatable {
    /// 預告距離預設值與合法範圍（公尺，步進 50m）
    static let defaultPreAlertMeters = 200
    static let preAlertMetersRange   = 100...500
    static let preAlertMetersStep    = 50

    var id = UUID()
    var name: String
    var sportMode: SportMode
    var officialDistanceMeters: Double?
    /// 計畫層級的預告距離，為所有水站共用的唯一預告觸發基準
    var preAlertMeters: Int
    var stations: [AidStation]
    /// 選填 GPX 路線（路線投影 Shadow 模式用）。舊資料無此欄位時為 nil（decodeIfPresent，不需遞增 storage key 版本）
    var gpxRoute: GPXRoute?

    init(id: UUID = UUID(),
         name: String,
         sportMode: SportMode = .running,
         officialDistanceMeters: Double? = nil,
         preAlertMeters: Int = FuelingPlan.defaultPreAlertMeters,
         stations: [AidStation] = [],
         gpxRoute: GPXRoute? = nil) {
        self.id                     = id
        self.name                   = name
        self.sportMode              = sportMode
        self.officialDistanceMeters = officialDistanceMeters
        self.preAlertMeters         = FuelingPlan.normalizedPreAlertMeters(preAlertMeters)
        self.stations               = stations
        self.gpxRoute               = gpxRoute
    }

    // MARK: Codable（decode 時正規化 preAlertMeters）

    private enum CodingKeys: String, CodingKey {
        case id, name, sportMode, officialDistanceMeters, preAlertMeters, stations, gpxRoute
    }

    /// 自訂解碼：外部或舊版資料的 preAlertMeters 可能超出 100–500m 或未對齊 50m，
    /// 一律於解碼時正規化，確保任何來源（UserDefaults、checkpoint 快照）都不會帶入非法門檻。
    /// 欄位缺漏時使用預設值 200m。編碼沿用編譯器合成的 `encode(to:)`。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id                     = try c.decode(UUID.self, forKey: .id)
        self.name                   = try c.decode(String.self, forKey: .name)
        self.sportMode              = try c.decode(SportMode.self, forKey: .sportMode)
        self.officialDistanceMeters = try c.decodeIfPresent(Double.self, forKey: .officialDistanceMeters)
        let rawPreAlert             = try c.decodeIfPresent(Int.self, forKey: .preAlertMeters)
                                      ?? FuelingPlan.defaultPreAlertMeters
        self.preAlertMeters         = FuelingPlan.normalizedPreAlertMeters(rawPreAlert)
        self.stations               = try c.decode([AidStation].self, forKey: .stations)
        // 路線資料損毀時只捨棄路線，不可連帶讓整份計畫（與 Store 內所有計畫）解碼失敗
        self.gpxRoute               = try? c.decodeIfPresent(GPXRoute.self, forKey: .gpxRoute)
    }

    /// 依距離由近到遠排序的水站
    var sortedStations: [AidStation] {
        stations.sorted { $0.distanceMeters < $1.distanceMeters }
    }

    /// 將任意輸入夾到 100–500m 並對齊 50m 步進
    static func normalizedPreAlertMeters(_ value: Int) -> Int {
        let clamped = min(max(value, preAlertMetersRange.lowerBound), preAlertMetersRange.upperBound)
        let steps = (Double(clamped) / Double(preAlertMetersStep)).rounded()
        return Int(steps) * preAlertMetersStep
    }

    /// 開跑時鎖定的計畫快照（寫入 checkpoint / activity）
    func snapshotJSON() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func fromSnapshotJSON(_ data: Data) -> FuelingPlan? {
        try? JSONDecoder().decode(FuelingPlan.self, from: data)
    }
}

// MARK: - Fueling Plan Store (UserDefaults)

/// 補給計畫 CRUD。比照 `WorkoutPlan` 慣例以 JSON 存於 UserDefaults，key 帶版本；
/// 新增欄位時請遞增 key 版本以避免舊資料 decode 失敗。
///
/// 執行緒：主執行緒專用，與 `DataStore` / `SportSettingsStore` / `RunningSessionController` 採同一策略
/// （見 `LocationManager` 型別說明：Swift 5 語言模式、未開嚴格並行檢查，不在型別上標註 `@MainActor`）。
final class FuelingPlanStore: ObservableObject {
    static let storageKey = "savedFuelingPlans_v1"

    @Published private(set) var plans: [FuelingPlan] = []

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = FuelingPlanStore.storageKey) {
        self.defaults = defaults
        self.key      = key
        load()
    }

    func save(_ plan: FuelingPlan) {
        var normalized = plan
        normalized.preAlertMeters = FuelingPlan.normalizedPreAlertMeters(plan.preAlertMeters)
        if let idx = plans.firstIndex(where: { $0.id == normalized.id }) {
            plans[idx] = normalized
        } else {
            plans.append(normalized)
        }
        persist()
    }

    func delete(_ plan: FuelingPlan) {
        plans.removeAll { $0.id == plan.id }
        persist()
    }

    func plan(id: UUID) -> FuelingPlan? {
        plans.first { $0.id == id }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(plans) {
            defaults.set(data, forKey: key)
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([FuelingPlan].self, from: data)
        else { return }
        // 解碼時已正規化；此處再保險一次，確保 Store 對外永遠只暴露合法門檻
        plans = decoded.map { plan in
            var p = plan
            p.preAlertMeters = FuelingPlan.normalizedPreAlertMeters(plan.preAlertMeters)
            return p
        }
    }
}
