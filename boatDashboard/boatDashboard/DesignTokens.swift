import SwiftUI
import UIKit

// MARK: - Design Tokens
// 全 App 共用的設計 token（色彩、字級、間距、圓角、尺寸）與基礎元件。
// 規格說明見 repo 根目錄 DESIGN-SYSTEM.md。
// 原則：深色優先、語意 token 同時支援淺色；每畫面一個 accent（當前運動模式色）；
//      卡片以 surface 明度階梯 + hairline 區分層級，不使用重陰影。
// 僅使用 iOS 17.5 可用 API。

// MARK: - 深淺色雙值輔助

private extension UIColor {
    /// 以 0xRRGGBB 建立 sRGB 色彩
    convenience init(dsHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

extension Color {
    /// 依系統外觀（深 / 淺色）自動切換的語意色。
    /// - Parameters:
    ///   - light: 淺色模式 0xRRGGBB
    ///   - dark: 深色模式 0xRRGGBB
    init(dsLight light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(dsHex: dark)
                : UIColor(dsHex: light)
        })
    }
}

// MARK: - 色彩 Token

/// 語意色彩 token。畫面一律引用這裡的語意名稱，不直接寫 hex 或 `.blue` 等系統色。
enum DSColor {

    // MARK: Surface 明度階梯（取代陰影區分層級）

    /// 畫面底色（最底層）
    static let background      = Color(dsLight: 0xF2F4F7, dark: 0x000000)
    /// 一般卡片 / 內容容器
    static let surface         = Color(dsLight: 0xFFFFFF, dark: 0x121417)
    /// 浮起層：sheet、卡片內再分區、選取中的項目
    static let surfaceElevated = Color(dsLight: 0xFFFFFF, dark: 0x1B1E22)
    /// 低強調填色：輸入框底、未選取 segment、進度條軌道
    static let surfaceMuted    = Color(dsLight: 0xE8EBEF, dark: 0x24282D)

    // MARK: 文字

    /// 主要文字 / 圖示（on surface）
    static let onSurface     = Color(dsLight: 0x0E1116, dark: 0xF5F7FA)
    /// 次要文字：標籤、單位、說明
    static let secondaryText = Color(dsLight: 0x555E6A, dark: 0xA3AAB4)
    /// 第三層文字：時間戳、停用狀態提示（僅用於非關鍵資訊）
    static let tertiaryText  = Color(dsLight: 0x636B77, dark: 0x7F8791)

    // MARK: 線條

    /// 1px hairline：卡片外框、列表分隔線（裝飾性）
    static let hairline = Color(dsLight: 0xDDE1E6, dark: 0x2A2F36)
    /// 較強邊框：輸入框、可互動元件邊界（非文字對比需 ≥ 3:1）
    static let border   = Color(dsLight: 0x8A939F, dark: 0x5E6672)

    // MARK: 品牌底色

    /// 深海軍藍品牌底（App Icon、啟動畫面、品牌區塊）；深淺色固定不變
    static let brandNavy   = Color(dsLight: 0x0B1F33, dark: 0x0B1F33)
    /// 品牌底上的文字
    static let onBrandNavy = Color(dsLight: 0xFFFFFF, dark: 0xFFFFFF)

    // MARK: 運動模式品牌色（每畫面一個 accent）

    /// 龍舟 teal / cyan
    static let dragonBoat        = Color(dsLight: 0x0F766E, dark: 0x2DD4BF)
    /// 龍舟色填滿時其上的文字
    static let onDragonBoat      = Color(dsLight: 0xFFFFFF, dark: 0x04201C)
    /// 龍舟色低強調容器（tonal container）
    static let dragonBoatContainer = Color(dsLight: 0xCCF2EC, dark: 0x0D3B36)

    /// 跑步 orange
    static let running           = Color(dsLight: 0xC2410C, dark: 0xFF8A3D)
    /// 跑步色填滿時其上的文字
    static let onRunning         = Color(dsLight: 0xFFFFFF, dark: 0x1F0A00)
    /// 跑步色低強調容器（淺色值確保 running 文字在其上 ≥ 4.5:1）
    static let runningContainer  = Color(dsLight: 0xFFF0E6, dark: 0x45210A)

    /// 公路車 lime
    static let cycling           = Color(dsLight: 0x4D7C0F, dark: 0xA3E635)
    /// 公路車色填滿時其上的文字
    static let onCycling         = Color(dsLight: 0xFFFFFF, dark: 0x132000)
    /// 公路車色低強調容器（淺色值確保 cycling 文字在其上 ≥ 4.5:1）
    static let cyclingContainer  = Color(dsLight: 0xF0FADF, dark: 0x2A3D0B)

    // MARK: 功能色（固定語意，不隨模式改變）

    /// 成功 / 已連線 / 達標
    static let success = Color(dsLight: 0x047857, dark: 0x34D399)
    /// 警告 / 注意（如訊號弱、電量低）
    static let warning = Color(dsLight: 0xB45309, dark: 0xFBBF24)
    /// 危險 / 錯誤 / 停止 / 高心率警示
    static let danger  = Color(dsLight: 0xB91C1C, dark: 0xF87171)
    /// 資訊提示
    static let info    = Color(dsLight: 0x1D4ED8, dark: 0x60A5FA)

    /// 危險色填滿（如停止按鈕）時其上的文字
    static let onDanger = Color(dsLight: 0xFFFFFF, dark: 0x2A0505)

    // MARK: 心率區間（固定色相：灰 / 藍 / 綠 / 橘 / 紅）

    /// Z1–Z5 心率區間色，index 0 = Z1
    static let heartRateZones: [Color] = [
        Color(dsLight: 0x5B6270, dark: 0x9CA3AF), // Z1 恢復
        Color(dsLight: 0x2563EB, dark: 0x60A5FA), // Z2 有氧基礎
        Color(dsLight: 0x047857, dark: 0x34D399), // Z3 有氧
        Color(dsLight: 0xC2410C, dark: 0xFB923C), // Z4 臨界
        Color(dsLight: 0xB91C1C, dark: 0xF87171), // Z5 最大強度（與 danger 一致）
    ]

    /// 取得心率區間色（不更動 `HRZone.color` 既有行為，新 UI 改用此函式）
    static func heartRateZone(_ zone: HRZone) -> Color {
        let index = min(max(zone.rawValue - 1, 0), heartRateZones.count - 1)
        return heartRateZones[index]
    }

    // MARK: 功率區間（Coggan 7 區，固定色相：灰 / 藍 / 綠 / 黃 / 橘 / 紅 / 紫）

    /// Z1–Z7 功率區間色，index 0 = Z1。
    /// 淺色取深色階（於白底 surface 當文字 ≥ 4.5:1，填滿時配白字）；深色取亮色階（於黑底 ≥ 4.5:1，填滿時配深色字）
    static let powerZones: [Color] = [
        Color(dsLight: 0x5B6270, dark: 0x9CA3AF), // Z1 恢復
        Color(dsLight: 0x2563EB, dark: 0x60A5FA), // Z2 耐力
        Color(dsLight: 0x047857, dark: 0x34D399), // Z3 節奏
        Color(dsLight: 0xA16207, dark: 0xFACC15), // Z4 閾值
        Color(dsLight: 0xC2410C, dark: 0xFB923C), // Z5 最大攝氧
        Color(dsLight: 0xB91C1C, dark: 0xF87171), // Z6 無氧
        Color(dsLight: 0x7E22CE, dark: 0xC084FC), // Z7 神經肌肉
    ]
    /// 功率區間色填滿（如區間徽章）時其上的文字
    static let onPowerZone = Color(dsLight: 0xFFFFFF, dark: 0x000000)
}

// MARK: - 外觀模式

/// 使用者外觀偏好（設定頁「外觀」）。以 rawValue 持久化於 UserDefaults `appAppearance_v1`。
enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    /// UserDefaults / @AppStorage key
    static let storageKey = "appAppearance_v1"
    /// 缺值或未知值時的預設
    static let defaultValue: AppAppearance = .system

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟隨系統"
        case .light:  return "淺色"
        case .dark:   return "深色"
        }
    }

    /// SwiftUI 對應值；跟隨系統為 nil（供 ImageRenderer 等需要 ColorScheme 的地方參考）
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    /// 寫入 `UIWindow.overrideUserInterfaceStyle` 的值；跟隨系統為 `.unspecified`。
    /// App 根層外觀以 window override 套用，而不用 `preferredColorScheme`：
    /// iOS 17 上 `preferredColorScheme` 由 `.dark` / `.light` 切回 `nil` 時不會清除既有 override，
    /// 畫面會停在上一個外觀，必須重啟 App 才恢復跟隨系統。
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    /// 將外觀套用到所有已連線 UIWindowScene 的每個 window（含之後呈現的 sheet / fullScreenCover，
    /// 它們繼承所在 window 的 trait）。個別 presentation 自行設定的 `preferredColorScheme` 仍優先。
    @MainActor
    func applyToWindows() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = userInterfaceStyle
            }
        }
    }

    /// 由持久化字串解析；nil / 未知值回傳預設（跟隨系統）
    static func resolve(_ rawValue: String?) -> AppAppearance {
        rawValue.flatMap(AppAppearance.init(rawValue:)) ?? defaultValue
    }
}

// MARK: - Accent（模式色組）

/// 一組 accent 色：填滿色、其上文字色、低強調容器色。
struct DSAccent: Equatable, Sendable {
    let color: Color
    let onColor: Color
    let container: Color
}

extension SportMode {
    /// 該運動模式的 accent 色組（每畫面一個 accent = 當前模式色）
    var accent: DSAccent {
        switch self {
        case .dragonBoat:
            return DSAccent(color: DSColor.dragonBoat, onColor: DSColor.onDragonBoat, container: DSColor.dragonBoatContainer)
        case .running:
            return DSAccent(color: DSColor.running, onColor: DSColor.onRunning, container: DSColor.runningContainer)
        case .roadCycling:
            return DSAccent(color: DSColor.cycling, onColor: DSColor.onCycling, container: DSColor.cyclingContainer)
        }
    }

    /// 模式主色
    var accentColor: Color { accent.color }
    /// 模式主色填滿時其上的文字色
    var onAccentColor: Color { accent.onColor }
    /// 模式低強調容器色
    var accentContainerColor: Color { accent.container }
}

private struct DSAccentKey: EnvironmentKey {
    static let defaultValue: DSAccent = SportMode.dragonBoat.accent
}

extension EnvironmentValues {
    /// 目前畫面的 accent 色組；未設定時為龍舟色
    var dsAccent: DSAccent {
        get { self[DSAccentKey.self] }
        set { self[DSAccentKey.self] = newValue }
    }
}

extension View {
    /// 設定子畫面的 accent 色組（建議在每個模式畫面的根節點呼叫一次）
    func dsAccent(_ accent: DSAccent) -> some View {
        environment(\.dsAccent, accent)
    }

    /// 以運動模式設定子畫面的 accent 色組
    func dsAccent(_ mode: SportMode) -> some View {
        environment(\.dsAccent, mode.accent)
    }
}

// MARK: - 字級 Token

/// 字級 token。除 hero 大字外皆使用 text style，隨 Dynamic Type 縮放。
enum DSFont {
    /// Hero 即時數據大字（56pt 基準，rounded bold、等寬數字）。
    /// 固定 size；需搭配 `lineLimit(1)` + `minimumScaleFactor` 或使用 `MetricTile`。
    static let displayLarge = Font.system(size: 56, weight: .bold, design: .rounded).monospacedDigit()
    /// 次級大字（40pt 基準），用法同 displayLarge
    static let display      = Font.system(size: 40, weight: .bold, design: .rounded).monospacedDigit()
    /// 可隨 Dynamic Type 縮放的大字（largeTitle 34pt 基準）
    static let displayScaled = Font.system(.largeTitle, design: .rounded, weight: .bold).monospacedDigit()

    /// 畫面 / 區塊大標（title 28pt）
    static let title      = Font.system(.title, design: .default, weight: .bold)
    /// 卡片標題（title2 22pt）
    static let titleSmall = Font.system(.title2, design: .default, weight: .bold)
    /// 列表主文字、強調段落（headline 17pt semibold）
    static let headline   = Font.system(.headline, design: .default, weight: .semibold)
    /// 內文（body 17pt）
    static let body       = Font.system(.body)
    /// 次要內文（subheadline 15pt）
    static let bodySmall  = Font.system(.subheadline)
    /// 說明文字（caption 12pt）
    static let caption    = Font.system(.caption)
    /// 數據上方小標籤（footnote 13pt semibold）
    static let label      = Font.system(.footnote, design: .default, weight: .semibold)
    /// 單位文字（subheadline 15pt semibold rounded）
    static let unit       = Font.system(.subheadline, design: .rounded, weight: .semibold)
    /// 按鈕文字（headline 17pt semibold）
    static let button     = Font.system(.headline, design: .default, weight: .semibold)
    /// 內文中的數字（body，等寬數字）
    static let numeric    = Font.system(.body, design: .rounded, weight: .semibold).monospacedDigit()
}

// MARK: - 間距 Token（4pt grid）

enum DSSpacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat  = 8
    static let sm: CGFloat  = 12
    /// 預設：卡片 padding、畫面左右邊距
    static let md: CGFloat  = 16
    static let lg: CGFloat  = 24
    static let xl: CGFloat  = 32
}

// MARK: - 圓角 Token

enum DSRadius {
    /// 小元件：標籤內的區塊、輸入框、小 tile
    static let sm: CGFloat = 12
    /// 預設卡片
    static let md: CGFloat = 16
    /// 大卡片 / hero 卡
    static let lg: CGFloat = 20
    /// Sheet、大型容器區塊
    static let xl: CGFloat = 28
    // pill：使用 `Capsule()`
}

// MARK: - 尺寸 Token

enum DSSize {
    /// 最小觸控目標（Apple HIG 44pt）
    static let minTouchTarget: CGFloat = 44
    /// Pill 主 / 次按鈕高度（48–52 區間取 50）
    static let pillButtonHeight: CGFloat = 50
    /// 小型 pill 按鈕高度（仍符合 44pt 觸控目標）
    static let pillButtonHeightCompact: CGFloat = 44
}

// MARK: - 卡片 Modifier

/// 卡片所在的 surface 層級
enum DSSurfaceLevel {
    case surface
    case elevated
    case muted

    var color: Color {
        switch self {
        case .surface:  return DSColor.surface
        case .elevated: return DSColor.surfaceElevated
        case .muted:    return DSColor.surfaceMuted
        }
    }
}

private struct BonkCardModifier: ViewModifier {
    let padding: CGFloat
    let radius: CGFloat
    let level: DSSurfaceLevel
    let outline: Bool
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .padding(padding)
            .background(shape.fill(level.color))
            .overlay {
                if outline {
                    shape.strokeBorder(DSColor.hairline, lineWidth: 1 / max(displayScale, 1))
                }
            }
    }
}

extension View {
    /// 卡片樣式：surface 背景 + 1px hairline 外框 + 連續圓角 + 內距，無陰影。
    /// - Parameters:
    ///   - padding: 內距，預設 16
    ///   - radius: 圓角，預設 16
    ///   - level: surface 層級，預設 `.surface`
    ///   - outline: 是否畫 hairline 外框，預設 true
    func bonkCard(
        padding: CGFloat = DSSpacing.md,
        radius: CGFloat = DSRadius.md,
        level: DSSurfaceLevel = .surface,
        outline: Bool = true
    ) -> some View {
        modifier(BonkCardModifier(padding: padding, radius: radius, level: level, outline: outline))
    }
}

// MARK: - Pill 按鈕樣式

/// 主按鈕：模式色填滿的 pill。
/// 填滿色與其上文字色必須成對指定（避免只換底色造成文字對比不足），三種建立方式：
/// - `PrimaryPillButtonStyle()`：使用環境中的 `dsAccent`（color / onColor）
/// - `PrimaryPillButtonStyle(mode:)`：使用該運動模式的 accent / onAccent
/// - `PrimaryPillButtonStyle(tint:onTint:)`：自訂色，兩者皆必傳
struct PrimaryPillButtonStyle: ButtonStyle {
    /// 成對的填滿色 / 文字色；nil 時使用環境 `dsAccent`
    private let colors: (tint: Color, onTint: Color)?
    private let fullWidth: Bool
    private let height: CGFloat

    /// 使用環境中的 `dsAccent` 色組
    init(fullWidth: Bool = true, height: CGFloat = DSSize.pillButtonHeight) {
        self.colors = nil
        self.fullWidth = fullWidth
        self.height = height
    }

    /// 以運動模式色建立
    init(mode: SportMode, fullWidth: Bool = true, height: CGFloat = DSSize.pillButtonHeight) {
        self.colors = (mode.accentColor, mode.onAccentColor)
        self.fullWidth = fullWidth
        self.height = height
    }

    /// 以自訂色建立（如停止按鈕用 `DSColor.danger` / `DSColor.onDanger`）；tint 與 onTint 必須成對提供
    init(tint: Color, onTint: Color, fullWidth: Bool = true, height: CGFloat = DSSize.pillButtonHeight) {
        self.colors = (tint, onTint)
        self.fullWidth = fullWidth
        self.height = height
    }

    func makeBody(configuration: Configuration) -> some View {
        PrimaryPillBody(configuration: configuration, colors: colors, fullWidth: fullWidth, height: height)
    }

    private struct PrimaryPillBody: View {
        let configuration: ButtonStyleConfiguration
        let colors: (tint: Color, onTint: Color)?
        let fullWidth: Bool
        let height: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.dsAccent) private var accent

        var body: some View {
            // 停用狀態屬 inactive UI，依 WCAG 1.4.3 豁免文字對比要求
            let fill = isEnabled ? (colors?.tint ?? accent.color) : DSColor.surfaceMuted
            let text = isEnabled ? (colors?.onTint ?? accent.onColor) : DSColor.tertiaryText
            configuration.label
                .font(DSFont.button)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(text)
                .padding(.horizontal, DSSpacing.lg)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: height)
                .background(Capsule().fill(fill))
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.85 : 1)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

/// 次按鈕：outline pill（透明底 + 模式色外框與文字）。
/// 未指定 tint 時使用環境中的 `dsAccent`。
struct SecondaryPillButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var fullWidth: Bool = true
    var height: CGFloat = DSSize.pillButtonHeight

    /// 以運動模式色建立
    init(mode: SportMode, fullWidth: Bool = true, height: CGFloat = DSSize.pillButtonHeight) {
        self.tint = mode.accentColor
        self.fullWidth = fullWidth
        self.height = height
    }

    /// 以自訂色建立
    init(tint: Color? = nil, fullWidth: Bool = true, height: CGFloat = DSSize.pillButtonHeight) {
        self.tint = tint
        self.fullWidth = fullWidth
        self.height = height
    }

    func makeBody(configuration: Configuration) -> some View {
        SecondaryPillBody(configuration: configuration, tint: tint, fullWidth: fullWidth, height: height)
    }

    private struct SecondaryPillBody: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color?
        let fullWidth: Bool
        let height: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.dsAccent) private var accent

        var body: some View {
            let color = isEnabled ? (tint ?? accent.color) : DSColor.tertiaryText
            configuration.label
                .font(DSFont.button)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(color)
                .padding(.horizontal, DSSpacing.lg)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: height)
                .background(
                    Capsule().fill(configuration.isPressed ? DSColor.surfaceMuted : Color.clear)
                )
                .overlay(Capsule().strokeBorder(color, lineWidth: 1.5))
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

// MARK: - MetricTile（大字數據）

/// 即時 / 摘要數據格：小標籤在上、大字數值（等寬數字）、單位小字、可選副標。
/// 數值字級以 `@ScaledMetric` 隨 Dynamic Type 縮放，並以 `minimumScaleFactor` 避免破版。
struct MetricTile: View {

    /// 數值字級
    enum Size {
        /// Hero：56pt 基準（運動中主數據）
        case hero
        /// 一般：40pt 基準
        case large
        /// 緊湊：28pt 基準（多格網格）
        case compact

        var baseValueSize: CGFloat {
            switch self {
            case .hero:    return 56
            case .large:   return 40
            case .compact: return 28
            }
        }
    }

    let label: String
    let value: String
    let unit: String?
    /// 數值顏色；nil 時用 onSurface
    let accent: Color?
    /// 數值下方副標（如「平均 5'32"」）
    let caption: String?
    let size: Size
    /// 是否套用卡片背景（嵌在其他卡片內時設 false）
    let showsBackground: Bool
    let alignment: HorizontalAlignment

    /// 直接以基準字級縮放（避免以 1 為基準再相乘，放大像素量化誤差）
    @ScaledMetric private var scaledValueSize: CGFloat

    init(
        label: String,
        value: String,
        unit: String? = nil,
        accent: Color? = nil,
        caption: String? = nil,
        size: Size = .large,
        showsBackground: Bool = true,
        alignment: HorizontalAlignment = .leading
    ) {
        self.label = label
        self.value = value
        self.unit = unit
        self.accent = accent
        self.caption = caption
        self.size = size
        self.showsBackground = showsBackground
        self.alignment = alignment
        self._scaledValueSize = ScaledMetric(wrappedValue: size.baseValueSize, relativeTo: .largeTitle)
    }

    private var textAlignment: TextAlignment {
        switch alignment {
        case .center:   return .center
        case .trailing: return .trailing
        default:        return .leading
        }
    }

    private var frameAlignment: Alignment {
        switch alignment {
        case .center:   return .center
        case .trailing: return .trailing
        default:        return .leading
        }
    }

    var body: some View {
        let content = VStack(alignment: alignment, spacing: DSSpacing.xxs) {
            Text(label)
                .font(DSFont.label)
                .foregroundStyle(DSColor.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(value)
                    .font(.system(size: scaledValueSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(accent ?? DSColor.onSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                if let unit {
                    Text(unit)
                        .font(DSFont.unit)
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            if let caption {
                Text(caption)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
        }
        .multilineTextAlignment(textAlignment)
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue([value, unit, caption].compactMap { $0 }.joined(separator: " "))

        if showsBackground {
            content.bonkCard()
        } else {
            content
        }
    }
}

// MARK: - 標籤（Tag / Chip）

/// 小型狀態標籤：低強調容器底 + 色字，capsule 外形。
/// 例：「已連線」(success)、「Z3 有氧」(心率區間色)、模式名稱 (accent)。
/// 預設底色為 tint 透明度疊色：淺色 7%、深色 15%（淺色 15% 會使多數語意色文字低於 4.5:1）。
/// 預設底色的對比僅在 `surface` / `surfaceElevated` 上驗證；限制見 DESIGN-SYSTEM.md §6.5。
struct DSTag: View {
    let text: String
    let systemImage: String?
    /// 文字 / 圖示色
    let tint: Color
    /// 底色；nil 時以 tint 疊色（淺色 7% / 深色 15%）
    let background: Color?

    @Environment(\.colorScheme) private var colorScheme

    /// 淺色模式預設底色透明度
    static let lightFillOpacity: Double = 0.07
    /// 深色模式預設底色透明度
    static let darkFillOpacity: Double = 0.15

    init(
        text: String,
        systemImage: String? = nil,
        tint: Color = DSColor.secondaryText,
        background: Color? = nil
    ) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
        self.background = background
    }

    private var fill: Color {
        if let background { return background }
        return tint.opacity(colorScheme == .dark ? Self.darkFillOpacity : Self.lightFillOpacity)
    }

    var body: some View {
        HStack(spacing: DSSpacing.xxs) {
            if let systemImage {
                Image(systemName: systemImage)
                    .imageScale(.small)
            }
            Text(text)
                .lineLimit(1)
        }
        .font(DSFont.label)
        .foregroundStyle(tint)
        .padding(.horizontal, DSSpacing.sm)
        .padding(.vertical, DSSpacing.xxs + 2)
        .background(Capsule().fill(fill))
    }
}

// MARK: - 分隔線

/// 1px hairline 分隔線（依螢幕 scale 換算實體 1 像素）
struct DSDivider: View {
    let color: Color
    @Environment(\.displayScale) private var displayScale

    init(color: Color = DSColor.hairline) {
        self.color = color
    }

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1 / max(displayScale, 1))
            .accessibilityHidden(true)
    }
}

// MARK: - Preview

#Preview("Design Tokens") {
    ScrollView {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text("今日訓練")
                .font(DSFont.title)
                .foregroundStyle(DSColor.onSurface)

            HStack(spacing: DSSpacing.sm) {
                MetricTile(label: "速度", value: "12.4", unit: "km/h", accent: SportMode.dragonBoat.accentColor, size: .large)
                MetricTile(label: "心率", value: "148", unit: "bpm", accent: DSColor.heartRateZone(.zone3), caption: "Z3 有氧", size: .large)
            }

            MetricTile(label: "配速", value: "5'32\"", unit: "/km", caption: "平均 5'40\"", size: .hero)

            HStack(spacing: DSSpacing.xs) {
                DSTag(text: "已連線", systemImage: "heart.fill", tint: DSColor.success)
                DSTag(text: "訊號弱", tint: DSColor.warning)
                ForEach(SportMode.allCases) { mode in
                    DSTag(text: mode.displayName, tint: mode.accentColor)
                }
            }
            .bonkCard()

            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                Text("卡片標題").font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                DSDivider()
                Text("卡片內容使用 surface 背景與 hairline 外框。")
                    .font(DSFont.bodySmall)
                    .foregroundStyle(DSColor.secondaryText)
            }
            .bonkCard()

            ForEach(SportMode.allCases) { mode in
                Button("開始\(mode.displayName)") {}
                    .buttonStyle(PrimaryPillButtonStyle(mode: mode))
            }
            Button("次要動作") {}
                .buttonStyle(SecondaryPillButtonStyle(mode: .running))
            Button("環境 accent 主按鈕") {}
                .buttonStyle(PrimaryPillButtonStyle())
            Button("停止") {}
                .buttonStyle(PrimaryPillButtonStyle(tint: DSColor.danger, onTint: DSColor.onDanger))
            Button("停用") {}
                .buttonStyle(PrimaryPillButtonStyle(mode: .roadCycling))
                .disabled(true)
        }
        .padding(DSSpacing.md)
    }
    .background(DSColor.background)
    .dsAccent(.running)
}
