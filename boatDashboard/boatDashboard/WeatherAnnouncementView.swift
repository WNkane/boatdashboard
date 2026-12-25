import SwiftUI

// MARK: - 首頁天氣公告卡

struct WeatherAnnouncementCard: View {
    @ObservedObject var controller: WeatherAnnouncementController
    /// 定位已授權（authorizedAlways / authorizedWhenInUse）
    let locationAuthorized: Bool
    /// 已授權且已取得座標
    let hasCoordinate: Bool
    /// 手動重新整理（僅在已授權且有座標時可按；絕不跳授權）
    let onRefresh: () -> Void

    /// 無權限或尚無座標時重新整理不會有任何效果 → 停用並淡化
    private var canRefresh: Bool { locationAuthorized && hasCoordinate }

    @State private var dontShowToday: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            header
            DSDivider()
            content
            DSDivider()
            footer
        }
        .bonkCard(radius: DSRadius.lg)
    }

    /// 卡片 accent = 當前畫面模式色（由首頁根節點 `.dsAccent` 注入）
    @Environment(\.dsAccent) private var accent

    // MARK: Header

    private var header: some View {
        HStack(spacing: DSSpacing.xs) {
            Label("今日天氣", systemImage: "cloud.sun.fill")
                .font(DSFont.label)
                .foregroundStyle(accent.color)
            // controller.dayKey 跨日改變時觸發重繪，此處取當下日期
            Text(WeatherAnnouncementLogic.dateText(Date(), calendar: Calendar.current))
                .font(DSFont.caption)
                .foregroundStyle(DSColor.tertiaryText)
            Spacer()
            refreshButton
        }
    }

    private var refreshButton: some View {
        Group {
            if controller.isLoading {
                ProgressView()
                    .tint(DSColor.onSurface)
                    .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
            } else {
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(DSFont.label)
                        .foregroundStyle(DSColor.onSurface)
                        .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canRefresh)
                .opacity(canRefresh ? 1.0 : 0.3)
                .accessibilityLabel("重新整理天氣")
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if !locationAuthorized {
            messageView(icon: "location.slash",
                        title: "尚未授權定位，無法取得天氣",
                        detail: "可至「設定」App 開啟本 App 的定位權限，不影響其他功能使用。")
        } else if !hasCoordinate {
            messageView(icon: "location",
                        title: "正在取得定位…",
                        detail: "取得位置後會自動載入天氣。")
        } else if let weather = controller.displayedWeather {
            WeatherAnnouncementDetail(weather: weather, isStale: controller.isStale,
                                      dayKey: controller.dayKey)
        } else if controller.isFailed {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                messageView(icon: "wifi.exclamationmark",
                            title: "無法取得天氣",
                            detail: "請檢查網路連線後重新整理。")
                Button(action: onRefresh) {
                    Label("重新整理", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SecondaryPillButtonStyle(fullWidth: false, height: DSSize.pillButtonHeightCompact))
            }
        } else {
            HStack(spacing: DSSpacing.xs) {
                ProgressView().tint(DSColor.onSurface)
                Text("載入天氣中…")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    private func messageView(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: DSSpacing.sm) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(DSColor.secondaryText)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(title)
                    .font(DSFont.headline)
                    .foregroundStyle(DSColor.onSurface)
                Text(detail)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button(action: { dontShowToday.toggle() }) {
                HStack(spacing: DSSpacing.xs) {
                    Image(systemName: dontShowToday ? "checkmark.square.fill" : "square")
                        .foregroundStyle(dontShowToday ? accent.color : DSColor.secondaryText)
                    Text("今天不顯示")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.onSurface)
                }
                .frame(minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dontShowToday ? "今天不顯示，已勾選" : "今天不顯示，未勾選")

            Spacer()

            Button(action: close) {
                Text("知道了")
            }
            .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.secondaryText,
                                                  fullWidth: false,
                                                  height: DSSize.pillButtonHeightCompact))
        }
    }

    private func close() {
        if dontShowToday {
            controller.dismissToday(now: Date())
        } else {
            controller.closeForSession()
        }
    }
}

// MARK: - 天氣內容

struct WeatherAnnouncementDetail: View {
    let weather: DailyWeather
    let isStale: Bool
    /// 跨日回前景時即使天氣與 isStale 未變，也強制重算資料時間標註（HH:mm → M/d HH:mm）
    let dayKey: String

    private var advice: WeatherAdvice { WeatherAdviceRules.advice(for: weather) }

    /// 訓練建議色：一律使用固定語意功能色
    private var adviceColor: Color {
        switch advice.kind {
        case .rain:        return DSColor.info
        case .extremeHeat: return DSColor.danger
        case .hot:         return DSColor.warning
        case .cold:        return DSColor.info
        case .windy:       return DSColor.warning
        case .good:        return DSColor.success
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack(alignment: .center, spacing: DSSpacing.sm) {
                Image(systemName: WeatherAnnouncementLogic.conditionSymbol(code: weather.weatherCode))
                    .font(.largeTitle)
                    // 天氣圖示使用系統多色渲染（太陽黃、雲白灰等），深淺色皆自動適配
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
                Text(String(format: "%.0f°", weather.temperatureC))
                    .font(DSFont.display)
                    .foregroundStyle(DSColor.onSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                    if let condition = WeatherAnnouncementLogic.conditionText(code: weather.weatherCode) {
                        Text(condition)
                            .font(DSFont.headline)
                            .foregroundStyle(DSColor.onSurface)
                    }
                    Text(String(format: "體感 %.0f°C", weather.apparentTemperatureC))
                        .font(DSFont.caption)
                        .monospacedDigit()
                        .foregroundStyle(DSColor.secondaryText)
                    Text(String(format: "高 %.0f° / 低 %.0f°", weather.highC, weather.lowC))
                        .font(DSFont.caption)
                        .monospacedDigit()
                        .foregroundStyle(DSColor.secondaryText)
                }
                Spacer()
            }

            HStack(alignment: .top, spacing: DSSpacing.md) {
                metric(label: "降雨（目前）",
                       value: WeatherAnnouncementLogic.percentText(weather.precipitationProbabilityNow))
                metric(label: "降雨（今日最高）",
                       value: WeatherAnnouncementLogic.percentText(weather.precipitationProbabilityMax))
                metric(label: "風速",
                       value: String(format: "%.1f m/s", weather.windSpeedMps))
            }

            Text(advice.message)
                .font(DSFont.headline)
                .foregroundStyle(adviceColor)
                .fixedSize(horizontal: false, vertical: true)

            // 離線警示獨立一行，避免小螢幕與資料時間擠在同列
            if isStale {
                HStack(spacing: DSSpacing.xxs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.warning)
                    Text("更新失敗，顯示離線資料")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.warning)
                }
            }

            HStack(spacing: DSSpacing.xxs) {
                Text("資料時間 " + WeatherAnnouncementLogic.fetchedAtText(weather.fetchedAt,
                                                                       now: Date(),
                                                                       calendar: Calendar.current))
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
                Spacer()
                Text("Open-Meteo")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
            }
        }
    }

    private func metric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
            Text(label)
                .font(DSFont.caption)
                .foregroundStyle(DSColor.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(value)
                .font(DSFont.numeric)
                .foregroundStyle(DSColor.onSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 設定 Section（跑步 / 龍舟設定、公路車設定共用）

struct WeatherAnnouncementSettingsSection: View {
    @ObservedObject private var controller: WeatherAnnouncementController = WeatherAnnouncementController.shared

    private var enabledBinding: Binding<Bool> {
        Binding<Bool>(
            get: { controller.isEnabled },
            set: { newValue in controller.setEnabled(newValue) }
        )
    }

    var body: some View {
        Section {
            Toggle("首頁天氣公告", isOn: enabledBinding)
            // 勾「今天不顯示」或未勾直接按「知道了」關閉，都可在此恢復
            if controller.isEnabled
                && (controller.isDismissedToday(now: Date()) || controller.closedThisSession) {
                Button(action: { controller.clearDismissed() }) {
                    Label("重新顯示首頁天氣公告", systemImage: "arrow.uturn.backward")
                }
            }
        } header: {
            Text("天氣公告")
        } footer: {
            Text("首頁顯示今日天氣與訓練建議，資料來自 Open-Meteo，需定位權限（本功能不會主動要求授權）。資料快取 1 小時。勾選「今天不顯示」後當天隱藏、隔天自動恢復；未勾選直接關閉則本次開啟 App 期間隱藏。兩者都可在此重新顯示。")
        }
        .onAppear { controller.reloadSettings() }
    }
}
