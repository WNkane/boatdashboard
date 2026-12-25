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

    /// 距離過濾管線的異常跳點速度上限（m/s）
    var maxReasonableSpeedMps: Double {
        switch self {
        case .dragonBoat:  return 7.0
        case .running:     return 7.5
        case .roadCycling: return 28.0
        }
    }

    /// 是否提供隊友追蹤（BLE 掉隊 + 位置共享）。龍舟全隊同船，無隊友追蹤需求。
    var supportsTeamTracking: Bool {
        switch self {
        case .dragonBoat:            return false
        case .running, .roadCycling: return true
        }
    }

    /// 是否提供功率相關功能（功率計連線 / FTP / 超功率警戒）。功率僅屬於公路車；
    /// 跑步與龍舟（含室內測功儀）不顯示功率入口、不分享功率。
    var supportsPower: Bool {
        self == .roadCycling
    }

    /// 是否提供約騎（開團 / 報名）。約騎為公路車團騎情境，僅公路車模式顯示入口（比照 supportsPower）。
    var supportsGroupRide: Bool {
        self == .roadCycling
    }

    /// 是否提供賽事補給與水站（補水 / 補給提醒）。龍舟訓練與賽事無補水規劃。
    var supportsFuelingReminders: Bool {
        switch self {
        case .dragonBoat:            return false
        case .running, .roadCycling: return true
        }
    }
}
