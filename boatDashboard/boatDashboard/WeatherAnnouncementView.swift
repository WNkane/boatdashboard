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
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider().background(Color.gray.opacity(0.3))
            content
            Divider().background(Color.gray.opacity(0.3))
            footer
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Label("今日天氣", systemImage: "cloud.sun.fill")
                .font(.caption.bold())
                .foregroundStyle(.cyan)
            // controller.dayKey 跨日改變時觸發重繪，此處取當下日期
            Text(WeatherAnnouncementLogic.dateText(Date(), calendar: Calendar.current))
                .font(.caption2)
                .foregroundStyle(.gray)
            Spacer()
            refreshButton
        }
    }

    private var refreshButton: some View {
        Group {
            if controller.isLoading {
                ProgressView()
                    .tint(.white)
                    .frame(width: 28, height: 28)
            } else {
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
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
            VStack(alignment: .leading, spacing: 8) {
                messageView(icon: "wifi.exclamationmark",
                            title: "無法取得天氣",
                            detail: "請檢查網路連線後重新整理。")
                Button(action: onRefresh) {
                    Label("重新整理", systemImage: "arrow.clockwise")
                        .font(.caption.bold())
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("載入天氣中…")
                    .font(.caption)
                    .foregroundStyle(.gray)
            }
        }
    }

    private func messageView(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(.gray)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.gray)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Button(action: { dontShowToday.toggle() }) {
                HStack(spacing: 6) {
                    Image(systemName: dontShowToday ? "checkmark.square.fill" : "square")
                        .foregroundStyle(dontShowToday ? Color.cyan : Color.gray)
                    Text("今天不顯示")
                        .font(.caption)
                        .foregroundStyle(.white)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dontShowToday ? "今天不顯示，已勾選" : "今天不顯示，未勾選")

            Spacer()

            Button(action: close) {
                Text("知道了")
                    .font(.caption.bold())
            }
            .buttonStyle(.bordered)
            .tint(.gray)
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

    private var adviceColor: Color {
        switch advice.kind {
        case .rain:        return .cyan
        case .extremeHeat: return .red
        case .hot:         return .orange
        case .cold:        return .blue
        case .windy:       return .yellow
        case .good:        return .green
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: WeatherAnnouncementLogic.conditionSymbol(code: weather.weatherCode))
                    .font(.system(size: 34))
                    .foregroundStyle(.yellow)
                Text(String(format: "%.0f°", weather.temperatureC))
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    if let condition = WeatherAnnouncementLogic.conditionText(code: weather.weatherCode) {
                        Text(condition)
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                    }
                    Text(String(format: "體感 %.0f°C", weather.apparentTemperatureC))
                        .font(.caption)
                        .foregroundStyle(.gray)
                    Text(String(format: "高 %.0f° / 低 %.0f°", weather.highC, weather.lowC))
                        .font(.caption)
                        .foregroundStyle(.gray)
                }
                Spacer()
            }

            HStack(spacing: 16) {
                metric(label: "降雨（目前）",
                       value: WeatherAnnouncementLogic.percentText(weather.precipitationProbabilityNow))
                metric(label: "降雨（今日最高）",
                       value: WeatherAnnouncementLogic.percentText(weather.precipitationProbabilityMax))
                metric(label: "風速",
                       value: String(format: "%.1f m/s", weather.windSpeedMps))
            }

            Text(advice.message)
                .font(.subheadline.bold())
                .foregroundStyle(adviceColor)
                .fixedSize(horizontal: false, vertical: true)

            // 離線警示獨立一行，避免小螢幕與資料時間擠在同列
            if isStale {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("更新失敗，顯示離線資料")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 6) {
                Text("資料時間 " + WeatherAnnouncementLogic.fetchedAtText(weather.fetchedAt,
                                                                       now: Date(),
                                                                       calendar: Calendar.current))
                    .font(.caption2)
                    .foregroundStyle(.gray)
                Spacer()
                Text("Open-Meteo")
                    .font(.caption2)
                    .foregroundStyle(.gray)
            }
        }
    }

    private func metric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.gray)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .monospacedDigit()
        }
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
