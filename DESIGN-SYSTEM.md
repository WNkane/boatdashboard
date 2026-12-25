# 設計系統（Design System）

本文件定義 App 的視覺 token 與基礎元件規格。iOS 實作位於
`boatDashboard/boatDashboard/DesignTokens.swift`；新畫面與重構畫面一律引用語意 token，
不直接寫 hex、`Color(white:)` 或 `.blue` 等系統色。

- 方向：**深色優先的運動儀表美學**，語意 token 同時完整支援淺色模式。
- 品牌：深海軍藍品牌底（App Icon）；三個運動模式各有品牌色——龍舟 teal/cyan、跑步 orange、公路車 lime。
- 最低版本：iOS 17.5。不使用 iOS 26 專屬 API（Liquid Glass 只在層級概念上參考）。

---

## 1. 色彩 Token

所有色彩皆為「淺色 / 深色」雙值，由 `Color(dsLight:dark:)`（UIColor dynamic provider）依系統外觀自動切換。

### 1.1 Surface 明度階梯

以明度差區分層級，**取代陰影**。

| Token | 用途 | 淺色 | 深色 |
|---|---|---|---|
| `DSColor.background` | 畫面底色（最底層） | `#F2F4F7` | `#000000` |
| `DSColor.surface` | 一般卡片 / 內容容器 | `#FFFFFF` | `#121417` |
| `DSColor.surfaceElevated` | 浮起層：sheet、卡片內分區、選取項 | `#FFFFFF` | `#1B1E22` |
| `DSColor.surfaceMuted` | 低強調填色：輸入框底、未選取 segment、進度軌道 | `#E8EBEF` | `#24282D` |

### 1.2 文字與線條

| Token | 用途 | 淺色 | 深色 |
|---|---|---|---|
| `DSColor.onSurface` | 主要文字 / 圖示 | `#0E1116` | `#F5F7FA` |
| `DSColor.secondaryText` | 標籤、單位、說明 | `#555E6A` | `#A3AAB4` |
| `DSColor.tertiaryText` | 時間戳、停用提示（非關鍵資訊） | `#636B77` | `#7F8791` |
| `DSColor.hairline` | 1px 卡片外框、列表分隔線（裝飾性） | `#DDE1E6` | `#2A2F36` |
| `DSColor.border` | 輸入框、可互動元件邊界（≥ 3:1） | `#8A939F` | `#5E6672` |

### 1.3 品牌色

| Token | 用途 | 淺色 | 深色 |
|---|---|---|---|
| `DSColor.brandNavy` | 品牌底（App Icon、品牌區塊），深淺色固定 | `#0B1F33` | `#0B1F33` |
| `DSColor.onBrandNavy` | 品牌底上的文字 | `#FFFFFF` | `#FFFFFF` |

### 1.4 運動模式色（accent）

淺色模式使用較深的色階以確保在白底上的文字對比；深色模式使用高亮 neon 色階。
`on*` 為該色填滿時其上的文字色；`*Container` 為低強調 tonal 容器色。

| 模式 | Token | 淺色 | 深色 |
|---|---|---|---|
| 龍舟 teal | `DSColor.dragonBoat` | `#0F766E` | `#2DD4BF` |
| | `DSColor.onDragonBoat` | `#FFFFFF` | `#04201C` |
| | `DSColor.dragonBoatContainer` | `#CCF2EC` | `#0D3B36` |
| 跑步 orange | `DSColor.running` | `#C2410C` | `#FF8A3D` |
| | `DSColor.onRunning` | `#FFFFFF` | `#1F0A00` |
| | `DSColor.runningContainer` | `#FFF0E6` | `#45210A` |
| 公路車 lime | `DSColor.cycling` | `#4D7C0F` | `#A3E635` |
| | `DSColor.onCycling` | `#FFFFFF` | `#132000` |
| | `DSColor.cyclingContainer` | `#F0FADF` | `#2A3D0B` |

淺色 `*Container` 的取值條件：模式色文字放在容器上仍 ≥ 4.5:1（見 §1.7）。

Swift 取用：`SportMode.accent`（`DSAccent` 色組，`Equatable`、`Sendable`）、`mode.accentColor`、`mode.onAccentColor`、
`mode.accentContainerColor`；畫面根節點呼叫 `.dsAccent(mode)` 後，子元件可由環境值 `\.dsAccent` 取得。

### 1.5 功能色（固定語意，不隨模式改變）

| Token | 語意 | 淺色 | 深色 |
|---|---|---|---|
| `DSColor.success` | 成功 / 已連線 / 達標 | `#047857` | `#34D399` |
| `DSColor.warning` | 警告 / 注意（訊號弱、電量低） | `#B45309` | `#FBBF24` |
| `DSColor.danger` | 危險 / 錯誤 / 停止 / 高心率警示 | `#B91C1C` | `#F87171` |
| `DSColor.onDanger` | 危險色填滿時其上的文字 | `#FFFFFF` | `#2A0505` |
| `DSColor.info` | 資訊提示 | `#1D4ED8` | `#60A5FA` |

### 1.6 心率區間色（固定色相）

色相與既有 `HRZone.color` 一致（灰 / 藍 / 綠 / 橘 / 紅），改為深淺色雙值。
淺色 Z1 / Z5 取較深色階，確保作為 `DSTag` 文字時於預設底色上 ≥ 4.5:1；淺色 Z5 與 `danger` 同值。
取用：`DSColor.heartRateZone(zone)` 或 `DSColor.heartRateZones[index]`（index 0 = Z1）。
`HRZone.color` 既有實作不變。

| 區間 | 名稱 | 淺色 | 深色 |
|---|---|---|---|
| Z1 | 恢復 | `#5B6270` | `#9CA3AF` |
| Z2 | 有氧基礎 | `#2563EB` | `#60A5FA` |
| Z3 | 有氧 | `#047857` | `#34D399` |
| Z4 | 臨界 | `#C2410C` | `#FB923C` |
| Z5 | 最大強度 | `#B91C1C` | `#F87171` |

### 1.6.1 功率區間色（Coggan 7 區，固定色相）

色相與原 `PowerZone.color` 系統色一致（灰 / 藍 / 綠 / 黃 / 橘 / 紅 / 紫），改為深淺色雙值；
`PowerZone.color` 直接對映 `DSColor.powerZones[rawValue - 1]`。淺色取深色階（白底文字 ≥ 4.5:1），深色取亮色階（黑底文字 ≥ 4.5:1）。
區間色填滿的徽章，其上文字用 `DSColor.onPowerZone`（淺色白字 `#FFFFFF` / 深色黑字 `#000000`）。
車表固定深色，因此車表上一律為深色值。

| 區間 | 名稱 | 淺色 | 深色 |
|---|---|---|---|
| Z1 | 恢復 | `#5B6270` | `#9CA3AF` |
| Z2 | 耐力 | `#2563EB` | `#60A5FA` |
| Z3 | 節奏 | `#047857` | `#34D399` |
| Z4 | 閾值 | `#A16207` | `#FACC15` |
| Z5 | 最大攝氧 | `#C2410C` | `#FB923C` |
| Z6 | 無氧 | `#B91C1C` | `#F87171` |
| Z7 | 神經肌肉 | `#7E22CE` | `#C084FC` |

### 1.7 對比度（WCAG 2.x AA）

以下為依 WCAG 相對亮度公式手算的估計值，交付前需以 Xcode Accessibility Inspector 實測確認。

| 組合 | 估計對比 | 標準 |
|---|---|---|
| 深色 onSurface / secondaryText 於 `surface` | 約 17 / 7.9 | 文字 4.5 ✓ |
| 深色 tertiaryText 於 `surface` / `surfaceElevated` | 約 5.1 / 4.6 | 文字 4.5 ✓（**不可**放在 `surfaceMuted` 上，約 4.1） |
| 深色 模式色（teal / orange / lime）於 `surface` | 約 9.9 / 7.9 / 12 | 文字 4.5 ✓ |
| 深色 模式色填滿 + `on*` 深色字 | 約 9.2 / 8.1 / 11 | 文字 4.5 ✓ |
| 淺色 secondaryText 於白底 / `surfaceMuted` | 約 6.5 / 5.5 | 文字 4.5 ✓ |
| 淺色 tertiaryText 於白底 / `background` | 約 5.4 / 4.9 | 文字 4.5 ✓ |
| 淺色 模式色於白底（teal / orange / lime） | 約 5.5 / 5.2 / 5.0 | 文字 4.5 ✓ |
| 淺色 模式色填滿 + 白字 | 約 5.5 / 5.2 / 5.0 | 文字 4.5 ✓ |
| 淺色 模式色於 `*Container`（teal / orange / lime） | 約 4.6 / 4.65 / 4.6 | 文字 4.5 ✓ |
| 淺色 warning / success 於白底 | 約 5.02 / 5.48 | 文字 4.5 ✓（放在 `surfaceMuted` 上會低於 4.5，避免） |
| 淺色 心率區間 Z1 / Z2 / Z3 / Z4 / Z5 於白底 | 約 6.1 / 5.2 / 5.5 / 5.2 / 6.5 | 文字 4.5 ✓ |
| 淺色 功率區間 Z1–Z7 於白底（= 填滿 + 白字） | 約 6.1 / 5.2 / 5.5 / 4.9 / 5.2 / 6.5 / 7.0 | 文字 4.5 ✓（Z4 放在 `background` 上約 4.5，限用於 `surface` 卡片內） |
| 深色 功率區間 Z1–Z7 於 `#000`（= 填滿 + 黑字） | 約 8.3 / 8.0 / 10.8 / 13.6 / 9.2 / 7.3 / 7.6 | 文字 4.5 ✓（於 `surface` 約 ×0.88，仍 ≥ 6.4） |
| `DSTag` 預設底色（淺色 7% 疊白底）：secondary / teal / orange / lime | 約 5.96 / 4.97 / 4.68 / 4.56 | 文字 4.5 ✓ |
| `DSTag` 預設底色（淺色 7% 疊白底）：success / warning / danger / info | 約 4.97 / 4.57 / 5.74 / 6.02 | 文字 4.5 ✓ |
| `DSTag` 預設底色（淺色 7% 疊白底）：Z1 / Z2 / Z3 / Z4 / Z5 | 約 5.57 / 4.69 / 4.97 / 4.68 / 5.74 | 文字 4.5 ✓ |
| `DSTag` 預設底色（深色 15% 疊 `surface`）：功能色、模式色、心率區間色、secondary | ≥ 5.0（最低 Z1 約 5.1） | 文字 4.5 ✓ |
| `DSTag` 預設底色（深色 15% 疊 `surfaceElevated`）：同上 | ≥ 4.8（最低 danger / Z5 約 4.83） | 文字 4.5 ✓（tertiaryText 約 4.2 ✗，不作為 tag 色） |
| `border` 於 `surface`（淺 / 深） | 約 3.1 / 3.2 | 非文字 3:1 ✓ |
| 停用主按鈕：tertiaryText 於 `surfaceMuted`（淺 / 深） | 約 4.5 / 4.1 | 豁免（見下） |

`hairline` 為裝飾性分隔，不作為唯一的可互動邊界，不適用 3:1 要求。

停用狀態的按鈕屬 inactive UI component，依 WCAG 2.x SC 1.4.3 / 1.4.11 豁免對比要求；
因此 `PrimaryPillButtonStyle` 停用時的 `tertiaryText` on `surfaceMuted` 不受「不可放在 `surfaceMuted` 上」限制。
此豁免僅限停用元件，啟用中的文字仍須 ≥ 4.5:1。

---

## 2. 字級

除 hero 大字外皆使用 text style（`Font.system(_:design:weight:)`），隨 Dynamic Type 縮放。
數字一律 `monospacedDigit()`（tabular numerals），避免即時數據跳動。

| Token | 基準 | 樣式 | 用途 |
|---|---|---|---|
| `DSFont.displayLarge` | 56pt 固定 | bold rounded，等寬數字 | 運動中 hero 數據 |
| `DSFont.display` | 40pt 固定 | bold rounded，等寬數字 | 次級大數據 |
| `DSFont.displayScaled` | largeTitle 34pt | bold rounded，等寬數字 | 可縮放的大數據 |
| `DSFont.title` | title 28pt | bold | 畫面 / 區塊大標 |
| `DSFont.titleSmall` | title2 22pt | bold | 卡片標題 |
| `DSFont.headline` | headline 17pt | semibold | 列表主文字、強調段落 |
| `DSFont.body` | body 17pt | regular | 內文 |
| `DSFont.bodySmall` | subheadline 15pt | regular | 次要內文 |
| `DSFont.caption` | caption 12pt | regular | 說明文字（配 `secondaryText`） |
| `DSFont.label` | footnote 13pt | semibold | 數據上方小標籤 |
| `DSFont.unit` | subheadline 15pt | semibold rounded | 數據單位 |
| `DSFont.button` | headline 17pt | semibold | 按鈕文字 |
| `DSFont.numeric` | body 17pt | semibold rounded，等寬數字 | 內文中的數字 |

固定 size 的 display 字級必須搭配 `lineLimit(1)` + `minimumScaleFactor`；`MetricTile` 已內建處理，
並在 init 以 `ScaledMetric(wrappedValue: size.baseValueSize, relativeTo: .largeTitle)` 直接縮放基準字級
（不以 1 為基準再乘字級，避免放大像素量化誤差），讓數值隨 Dynamic Type 等比放大。

---

## 3. 間距（4pt grid）

| Token | 值 | 常見用途 |
|---|---|---|
| `DSSpacing.xxs` | 4 | 標籤與數值間、圖示與文字間 |
| `DSSpacing.xs` | 8 | 同組元素間、tag 之間 |
| `DSSpacing.sm` | 12 | 卡片之間（網格）、卡片內段落 |
| `DSSpacing.md` | 16 | 卡片 padding、畫面左右邊距（預設） |
| `DSSpacing.lg` | 24 | 區塊之間、按鈕水平內距 |
| `DSSpacing.xl` | 32 | 大區塊分隔、畫面頂部留白 |

## 4. 圓角

一律使用 `.continuous` 連續圓角。巢狀元件採同心圓角：內層圓角 ≈ 外層圓角 − 內距。

| Token | 值 | 用途 |
|---|---|---|
| `DSRadius.sm` | 12 | 小 tile、輸入框、卡片內區塊 |
| `DSRadius.md` | 16 | 預設卡片 |
| `DSRadius.lg` | 20 | 大卡片 / hero 卡 |
| `DSRadius.xl` | 28 | Sheet、大型容器 |
| pill | `Capsule()` | 按鈕、標籤、segment |

## 5. 尺寸

| Token | 值 | 說明 |
|---|---|---|
| `DSSize.minTouchTarget` | 44 | 最小觸控目標 |
| `DSSize.pillButtonHeight` | 50 | 主 / 次 pill 按鈕高度（48–52 區間） |
| `DSSize.pillButtonHeightCompact` | 44 | 小型 pill 按鈕 |

---

## 6. 元件規格

### 6.1 卡片 `.bonkCard()`

- 背景：`DSSurfaceLevel`（`.surface` 預設 / `.elevated` / `.muted`）。
- 外框：`DSColor.hairline`，實體 1px（`1 / displayScale`）。
- 圓角：預設 16（可傳 12–28）；內距：預設 16。
- **無陰影**。
- 參數：`bonkCard(padding:radius:level:outline:)`。

### 6.2 主按鈕 `PrimaryPillButtonStyle`

- Capsule、模式色填滿、`on*` 文字色，`DSFont.button`。
- 高度 50（`minHeight`），預設滿寬；水平內距 24。
- Pressed：縮放 0.97 + 不透明度 0.85。
- Disabled：`surfaceMuted` 底 + `tertiaryText` 字（inactive UI，對比豁免，見 §1.7）。
- 建立方式（填滿色與文字色一律成對，不能只傳其一）：
  - `PrimaryPillButtonStyle()`：使用環境 `dsAccent` 的 `color` / `onColor`。
  - `PrimaryPillButtonStyle(mode: .running)`：使用該模式的 accent / onAccent。
  - `PrimaryPillButtonStyle(tint:onTint:)`：自訂色，兩者皆必傳，如停止按鈕
    `PrimaryPillButtonStyle(tint: DSColor.danger, onTint: DSColor.onDanger)`。
  - 三者皆可另傳 `fullWidth:`（預設 true）、`height:`（預設 `DSSize.pillButtonHeight`）。
- 每畫面最多一個主按鈕。

### 6.3 次按鈕 `SecondaryPillButtonStyle`

- Capsule、透明底、1.5pt 模式色外框、模式色文字。
- 高度、寬度、pressed 縮放同主按鈕；pressed 時底色為 `surfaceMuted`。

### 6.4 大字數據 `MetricTile`

- 結構：小標籤（`DSFont.label`，`secondaryText`）在上 → 大字數值（rounded bold、等寬數字）+ 單位（`DSFont.unit`）→ 可選副標（`DSFont.caption`）。
- 尺寸：`.hero` 56 / `.large` 40 / `.compact` 28（基準 pt，以 `@ScaledMetric` 直接縮放基準字級、relativeTo `.largeTitle`）。
- 數值 `lineLimit(1)` + `minimumScaleFactor(0.4)`；單位 `fixedSize()` 不被截斷。
- 可選 `accent`（數值顏色，例如模式色或心率區間色）；預設 `onSurface`。
- `showsBackground` 預設 true（套用 `.bonkCard()`）；嵌入其他卡片時設 false。
- 無障礙：合併為單一元素，朗讀「標籤 + 數值 + 單位 + 副標」。

### 6.5 標籤 `DSTag`

- Capsule、`DSFont.label`、水平內距 12、垂直內距 6。
- 底色預設為 tint 疊色，依 `@Environment(\.colorScheme)` 切換：**淺色 7%**、**深色 15%**
  （淺色 15% 會使多數語意色文字低於 4.5:1）；可傳 `background:` 覆寫；可帶 SF Symbol。
- 建立：`DSTag(text:systemImage:tint:background:)`，`tint` 預設 `secondaryText`。
- 用於狀態（success / warning / danger）、心率區間、模式名稱。
- 對比限制（見 §1.7）：預設底色僅在 `surface` / `surfaceElevated` 上驗證，淺色模式不要直接放在 `background` 上；
  核心 tag 色（功能色、模式色、Z1–Z5、`secondaryText`）在預設底色上淺深色皆 ≥ 4.5:1，無需改傳 `background:`；
  淺色最低為 lime / warning（約 4.56 / 4.57），調整這些 token 或疊色透明度時須重算；
  `tertiaryText` 不作為 tag 色。

### 6.6 分隔線 `DSDivider`

- 實體 1px、`DSColor.hairline`；不參與無障礙朗讀。

---

## 7. 使用原則

1. **每畫面一個 accent**：accent = 當前運動模式色。其他強調只用功能色，且僅在有語意時使用。
2. **深色優先**：先在深色模式驗收版面與層級，再確認淺色模式；兩者都必須可用。
3. **無重陰影**：層級以 surface 明度階梯 + hairline 表達。
4. **功能色固定語意**：心率區間、警示紅、成功綠、警告琥珀不可挪作裝飾或品牌用途。
5. **即時數據可快速瞥視**：運動中畫面以 hero / large `MetricTile` 呈現關鍵數據，標籤在上、數值大且等寬。
6. **觸控目標 ≥ 44pt**：運動中的主要操作使用 50pt pill 按鈕。
7. **Dynamic Type 不破版**：使用 text style；固定大字配 `minimumScaleFactor`；在最大輔助字級下檢查一次。
8. **WCAG AA**：文字 ≥ 4.5:1、大字與非文字元件 ≥ 3:1；深淺色都要符合（見 §1.7 限制）。
9. **Liquid Glass 只模仿層級**：半透明材質僅用於導航 / 控制層（如浮動控制列，iOS 17 可用 `.ultraThinMaterial`），內容卡片不用。

---

## 8. 設計依據與來源

本系統綜合以下主流運動 App 與平台設計規範的共通做法：

- **Strava**：深色底 + 亮橘 accent；關鍵數據一眼可見。（App 介面觀察）
- **Nike Run Club**：高對比粗字體；為運動中快速瞥視設計；neon accent；大量留白。（App 介面觀察）
- **Garmin Connect**：深色優先的儀表艙風格；以 surface 明度階梯（`#000` → `#121417` → `#1B1E22`）取代陰影；緊湊數據格；功能色固定色相（心率區間）；hairline 分隔線。（App 介面觀察）
- **Whoop / Apple Fitness**：深色、大數字、卡片 tile。（App 介面觀察）
- **Apple Human Interface Guidelines（iOS 26）**：Liquid Glass 只用於導航 / 控制層、不用於內容卡；同心圓角；SF Pro；Large Title 34pt；16pt 邊距；capsule 控制項。本 App 最低 iOS 17.5，不使用 iOS 26 專屬 API，只模仿層級關係。
  來源：<https://developer.apple.com/design/human-interface-guidelines/>
- **Material 3 Expressive**：tonal color roles；高飽和與高對比；pill 按鈕；卡片圓角 12 / 16 / 28；強調字體（更粗、更緊）；containment 色塊圓角區域；8dp grid；48dp 觸控目標。
  來源：<https://m3.material.io/>
- **WCAG 2.2**：文字對比 4.5:1、大字與非文字對比 3:1。
  來源：<https://www.w3.org/TR/WCAG22/>

---

## 9. iOS / Android 對應

iOS 以 `DesignTokens.swift` 為唯一實作來源。Android 版之後以 Material 3 `ColorScheme`
（淺色 `lightColorScheme` / 深色 `darkColorScheme`）對映**同一組 hex**，每個運動模式產生一組 scheme
（primary 換成該模式色），其餘角色共用。

| 本系統 token | Material 3 color role |
|---|---|
| 模式色 `dragonBoat` / `running` / `cycling` | `primary` |
| `onDragonBoat` / `onRunning` / `onCycling` | `onPrimary` |
| `*Container` | `primaryContainer`（`onPrimaryContainer` 用模式色本身） |
| `background` | `background`、`surfaceContainerLowest` |
| `surface` | `surface`、`surfaceContainerLow` |
| `surfaceElevated` | `surfaceContainer` / `surfaceContainerHigh` |
| `surfaceMuted` | `surfaceContainerHighest`、`surfaceVariant` |
| `onSurface` | `onSurface`、`onBackground` |
| `secondaryText` | `onSurfaceVariant` |
| `hairline` | `outlineVariant` |
| `border` | `outline` |
| `danger` / `onDanger` | `error` / `onError` |
| `brandNavy` | `inverseSurface`（品牌區塊）或自訂 extended color |
| `success` / `warning` / `info`、心率區間色、功率區間色 | M3 無對應角色，以 extended colors（`CompositionLocal`）提供，hex 相同 |

其他對映：

- 字級：`displayLarge`/`display` → M3 `displayLarge`/`displayMedium`（加 `FontFeatureSettings "tnum"`）；`title` → `headlineMedium`；`titleSmall` → `titleLarge`；`headline` → `titleMedium`；`body` → `bodyLarge`；`bodySmall` → `bodyMedium`；`caption` → `bodySmall`；`label` → `labelLarge`。字型使用系統字並以 `sp` 單位支援字級縮放。
- 間距 4/8/12/16/24/32 → 相同 dp 值（符合 8dp grid 與 4dp 半格）。
- 圓角 12/16/20/28/pill → `Shapes`（small / medium / large / extraLarge）與 `CircleShape`/`RoundedCornerShape(50%)`。
- 觸控目標：iOS 44pt → Android 48dp（`minimumInteractiveComponentSize`）。
- 卡片：`OutlinedCard`，`elevation = 0`、`border = outlineVariant` 1dp。
- 主 / 次按鈕：`Button`（filled，高 48–52dp）/ `OutlinedButton`。

---

## 10. 外觀模式

使用者可在設定頁（跑步 / 龍舟設定、公路車設定皆有「外觀」區塊，兩處改同一設定）選擇外觀：

| 選項 | 儲存值 | 行為 |
|---|---|---|
| 跟隨系統（**預設**） | `system` | 依 iOS 系統淺色 / 深色設定，系統切換時即時跟隨 |
| 淺色 | `light` | 固定淺色 token |
| 深色 | `dark` | 固定深色 token |

- 型別：`AppAppearance`（`DesignTokens.swift`），`colorScheme`：跟隨系統為 `nil`；`userInterfaceStyle`：跟隨系統為 `.unspecified`、淺色 `.light`、深色 `.dark`。
- 持久化：UserDefaults key `appAppearance_v1`（存 rawValue）。缺值或未知值一律視為跟隨系統；日後增減選項時沿用「未知值 → 跟隨系統」，不需要 bump key。
- 套用：`AppView` 根層 `@AppStorage` 綁定，於 `onAppear` 與 `onChange(of: appearance)` 呼叫 `appearance.applyToWindows()`，把 `userInterfaceStyle` 寫入所有已連線 `UIWindowScene` 每個 window 的 `overrideUserInterfaceStyle`。作用範圍為整個 window，其上的 sheet / fullScreenCover / alert 一併繼承，切換即時生效。
- **根層不使用 `preferredColorScheme`**：iOS 17 上 `preferredColorScheme` 由 `.light` / `.dark` 切回 `nil`（跟隨系統）時不會清除既有 override，畫面會卡在上一個外觀直到重啟 App；因此根層只用 window override，兩者不並用以免互相覆寫。也不要用 `.id` 重建根 view 來強制刷新（會重置導覽與場次狀態）。其他畫面**不得**再自行寫 `preferredColorScheme` / `toolbarColorScheme` 硬鎖。
- **例外：車表（`CyclingComputerView`）固定深色**：戶外陽光下黑底大字高對比、省電，不受外觀設定影響；其欄位選單 sheet 同樣固定深色以免切換閃爍。此處的 `.preferredColorScheme(.dark)` 只作用於車表自身的 presentation，優先於 window override，且固定值不會切回 `nil`，不受上述 iOS 17 問題影響。
- 所有語意 token 皆有淺 / 深雙值，因此切換外觀不需要逐畫面調整；新增 token 時兩個值都必須提供並符合 §1.7 對比。

Android 對應：同一 key 語意（`system` / `light` / `dark`，預設 `system`）存於 DataStore / SharedPreferences，
啟動時以 `AppCompatDelegate.setDefaultNightMode()` 對映 `MODE_NIGHT_FOLLOW_SYSTEM` / `MODE_NIGHT_NO` / `MODE_NIGHT_YES`；
Compose 端以該值決定 `darkTheme`（跟隨系統時用 `isSystemInDarkTheme()`）再選 `lightColorScheme` / `darkColorScheme`。
Material You dynamic color 不採用（會覆蓋運動模式品牌色），維持 §9 的固定 hex 對映。車表畫面同樣固定深色。
