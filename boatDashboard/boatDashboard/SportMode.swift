import Foundation

// MARK: - Sport Mode
// 運動模式。僅作為模式切換的列舉，不引入 protocol / 插件系統。
// rawValue 會寫入持久化資料（checkpoint、補給計畫），不可更改既有 case 名稱。

enum SportMode: String, Codable, CaseIterable, Identifiable {
    case dragonBoat
    case running
    case roadCycling

    var id: String { rawValue }

    /// 繁體中文顯示名稱
    var displayName: String {
        switch self {
        case .dragonBoat:  return "龍舟"
        case .running:     return "跑步"
        case .roadCycling: return "公路車"
        }
    }

    /// 公路車模式於 MVP 階段標示為「開發中 / 實驗」
    var isExperimental: Bool { self == .roadCycling }

    /// 距離過濾管線的異常跳點速度上限（m/s）
    var maxReasonableSpeedMps: Double {
        switch self {
        case .dragonBoat:  return 7.0
        case .running:     return 7.5
        case .roadCycling: return 28.0
        }
    }
}
