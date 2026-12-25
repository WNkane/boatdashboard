import SwiftUI
import SwiftData
import Charts
import CoreLocation

// MARK: - Dashboard Home

struct DashboardHomeView: View {
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var sportSettings: SportSettingsStore
    /// 首頁天氣公告（共用 shared：與設定頁同一份狀態，route 切換不遺失本次關閉狀態）
    @ObservedObject private var weatherAnnouncement: WeatherAnnouncementController = WeatherAnnouncementController.shared
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \DragonBoatActivity.startTime, order: .reverse)
    private var activities: [DragonBoatActivity]

    /// 跑步模式待機卡的「前往跑步儀表板」動作
    var onOpenRunning: () -> Void
    /// 公路車模式待機卡的「前往公路車儀表板」動作
    var onOpenCycling: () -> Void

    /// 明確 init：新參數有預設值，既有 `DashboardHomeView()` 呼叫不受影響
    init(onOpenRunning: @escaping () -> Void = {}, onOpenCycling: @escaping () -> Void = {}) {
        self.onOpenRunning = onOpenRunning
        self.onOpenCycling = onOpenCycling
    }

    /// 首頁統計只看目前運動模式（龍舟首頁不混入跑步里程；舊紀錄 sportModeRaw == nil 視為龍舟）
    private var modeActivities: [DragonBoatActivity] {
        ActivityModeFilter.activities(activities, for: sportSettings.sportMode)
    }

    private var lastActivity: DragonBoatActivity? { modeActivities.first }

    private var weeklyData: [(day: String, km: Double)] {
        let calendar = Calendar.current
        let now = Date()
        let weekdays = ["週一", "週二", "週三", "週四", "週五", "週六", "週日"]
        let source = modeActivities
        return (0..<7).map { offset in
            let date = calendar.date(byAdding: .day, value: -(6 - offset), to: now)!
            let weekdayIdx = (calendar.component(.weekday, from: date) + 5) % 7
            let km = source
                .filter { calendar.isDate($0.startTime, inSameDayAs: date) }
                .reduce(0) { $0 + $1.distanceKm }
            return (day: weekdays[weekdayIdx], km: km)
        }
    }

    private var weekTotalKm: Double { weeklyData.reduce(0) { $0 + $1.km } }

    // MARK: Weather announcement

    /// 只讀授權狀態，絕不主動請求授權
    private var weatherLocationAuthorized: Bool {
        let status = locationManager.authorizationStatus
        return status == .authorizedAlways || status == .authorizedWhenInUse
    }

    private var weatherCoordinate: CLLocationCoordinate2D? {
        guard weatherLocationAuthorized else { return nil }
        return locationManager.currentCoordinateForWeather
    }

    /// 自動載入 trigger：Bool（授權且有座標），座標每秒變化不會重複觸發
    private var weatherReady: Bool { weatherCoordinate != nil }

    /// 公告卡是否顯示（以 controller.dayKey 為今天）。dayKey（跨日）/ dismissedDay /
    /// closedThisSession / isEnabled 任一改變都會讓 body 重算，此值隨之更新。
    private var weatherCardVisible: Bool { weatherAnnouncement.isCardVisible }

    /// 進首頁 / App 回前景：重讀設定與日期（跨日恢復顯示、標題日期更新），並視快取是否過期重抓
    /// （load 內部以快取新鮮度判定，1 小時內不會打網路）。
    /// 若 reloadSettings 讓卡片由隱藏變顯示，交給 onChange(of: weatherCardVisible) 載入，避免雙抓。
    private func refreshWeatherAnnouncement() {
        let wasVisible = weatherCardVisible
        weatherAnnouncement.reloadSettings()
        if wasVisible { loadWeatherAnnouncement(force: false) }
    }

    private func loadWeatherAnnouncement(force: Bool) {
        guard weatherCardVisible else { return }
        guard let coordinate = weatherCoordinate else { return }
        weatherAnnouncement.load(latitude: coordinate.latitude,
                                 longitude: coordinate.longitude,
                                 force: force)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: DSSpacing.md) {
                WeatherStatusRow(weather: locationManager.stationWeather)
                    .padding(.horizontal, DSSpacing.xxs)

                if weatherCardVisible {
                    WeatherAnnouncementCard(controller: weatherAnnouncement,
                                            locationAuthorized: weatherLocationAuthorized,
                                            hasCoordinate: weatherReady,
                                            onRefresh: { loadWeatherAnnouncement(force: true) })
                }

                // 跑步模式：待機摘要卡（龍舟模式不顯示，維持既有首頁）
                if sportSettings.sportMode == .running {
                    RunningStandbyCard(onOpen: onOpenRunning)
                    SweetSpotCardView(mode: .running,
                                      activityCount: modeActivities.count,
                                      latestActivityID: lastActivity?.id)
                } else if sportSettings.sportMode == .roadCycling {
                    CyclingStandbyCard(onOpen: onOpenCycling)
                    SweetSpotCardView(mode: .roadCycling,
                                      activityCount: modeActivities.count,
                                      latestActivityID: lastActivity?.id)
                }

                if let activity = lastActivity {
                    LastPerformanceCard(activity: activity)
                } else {
                    NoRideCard(mode: sportSettings.sportMode)
                }
                WeeklyMileageChart(data: weeklyData, totalKm: weekTotalKm)
                Spacer(minLength: DSSpacing.xl)
            }
            .padding(DSSpacing.md)
        }
        .background(DSColor.background.ignoresSafeArea())
        .dsAccent(sportSettings.sportMode)
        .onAppear { refreshWeatherAnnouncement() }
        .onChange(of: weatherReady) { _, ready in
            if ready { loadWeatherAnnouncement(force: false) }
        }
        .onChange(of: weatherCardVisible) { _, visible in
            // 隱藏 → 顯示（跨日恢復、設定頁重新顯示等）：補載入，避免停在 idle 永久轉圈
            if visible { loadWeatherAnnouncement(force: false) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshWeatherAnnouncement() }
        }
        .navigationTitle("首頁")
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

// MARK: - Last Performance Card

struct LastPerformanceCard: View {
    let activity: DragonBoatActivity

    /// 卡片 accent = 該紀錄的運動模式色
    private var accent: Color { activity.sportMode.accentColor }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                Label("最近一次表現", systemImage: "flame.fill")
                    .font(DSFont.label)
                    .foregroundStyle(accent)
                Spacer()
                Text(activity.dateFormatted)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
            }

            DSDivider()

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                spacing: DSSpacing.sm
            ) {
                SummaryMetric(label: "距離",    value: String(format: "%.2f", activity.distanceKm),       unit: "km",   color: accent)
                if activity.sportMode == .running {
                    SummaryMetric(label: "配速", value: RunFormat.pace(activity.averagePaceSecPerKm), unit: "/km", color: DSColor.onSurface)
                } else {
                    SummaryMetric(label: "均速", value: String(format: "%.1f", activity.averageSpeedKmh), unit: "km/h", color: DSColor.onSurface)
                }
                SummaryMetric(label: "時間",    value: activity.durationFormatted,                        unit: "",     color: DSColor.onSurface)
                SummaryMetric(label: "平均心率", value: activity.averageHeartRate > 0 ? "\(activity.averageHeartRate)" : "--",
                              unit: "bpm", color: DSColor.heartRateZone(HRZone.zone(for: activity.averageHeartRate)))
                SummaryMetric(label: "最高心率", value: activity.maxHeartRate > 0 ? "\(activity.maxHeartRate)" : "--",
                              unit: "bpm", color: DSColor.heartRateZone(HRZone.zone(for: activity.maxHeartRate)))
                if activity.sportMode == .roadCycling {
                    SummaryMetric(label: "踏頻", value: String(format: "%.0f", activity.averageCadence),
                                  unit: "rpm", color: DSColor.onSurface)
                    SummaryMetric(label: "NP", value: CyclingFormat.watts(activity.normalizedPowerWatts),
                                  unit: "W", color: DSColor.onSurface)
                    SummaryMetric(label: "平均功率", value: CyclingFormat.watts(activity.averagePowerWatts),
                                  unit: "W", color: DSColor.onSurface)
                    SummaryMetric(label: "TSS", value: CyclingFormat.tss(activity.trainingStressScore),
                                  unit: "", color: DSColor.onSurface)
                } else {
                    SummaryMetric(label: activity.sportMode == .running ? "步頻" : "槳頻",
                                  value: String(format: "%.0f", activity.averageCadence), unit: "spm", color: DSColor.onSurface)
                }
            }

            if let name = activity.workoutName {
                Label(name, systemImage: "list.bullet.clipboard")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                    .padding(.top, DSSpacing.xxs / 2)
            }
        }
        .bonkCard(radius: DSRadius.lg)
    }
}

/// 摘要數據格（標籤在上、等寬大字 + 單位）；改用 `MetricTile` compact 樣式，嵌在卡片內不另加背景
struct SummaryMetric: View {
    let label: String
    let value: String
    let unit: String
    let color: Color

    var body: some View {
        MetricTile(label: label,
                   value: value,
                   unit: unit.isEmpty ? nil : unit,
                   accent: color,
                   size: .compact,
                   showsBackground: false,
                   alignment: .center)
    }
}

// MARK: - Activity Mode Filter

/// 依運動模式篩選活動（純函式，可單元測試）。`sportModeRaw == nil` 的既有紀錄視為龍舟。
/// 龍舟模式排除室內測功儀紀錄（`isIndoorErg`）：測功儀距離多為估算、無 GPS，
/// 不混入水上龍舟的首頁最近表現 / 本週里程等統計。
enum ActivityModeFilter {
    static func activities(_ all: [DragonBoatActivity], for mode: SportMode) -> [DragonBoatActivity] {
        all.filter { activity in
            guard activity.sportMode == mode else { return false }
            if mode == .dragonBoat && activity.isIndoorErg { return false }
            return true
        }
    }

    /// 室內測功儀紀錄（依原順序）
    static func indoorErgActivities(_ all: [DragonBoatActivity]) -> [DragonBoatActivity] {
        all.filter { $0.isIndoorErg }
    }
}

struct NoRideCard: View {
    var mode: SportMode = .dragonBoat

    var body: some View {
        VStack(spacing: DSSpacing.sm) {
            if mode == .running {
                Image(systemName: "figure.run")
                    .font(.system(size: emptyIconSize)).foregroundStyle(mode.accentColor)
                Text("尚無跑步紀錄")
                    .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text("點擊選單的「開始跑步」開始你的第一趟訓練")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    .multilineTextAlignment(.center)
            } else if mode == .roadCycling {
                Image(systemName: "bicycle")
                    .font(.system(size: emptyIconSize)).foregroundStyle(mode.accentColor)
                Text("尚無騎乘紀錄")
                    .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text("點擊選單的「開始騎乘」開始你的第一趟訓練")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    .multilineTextAlignment(.center)
            } else {
                DragonBoatIcon(size: 72, showLabel: false)
                Text("尚無划槳紀錄")
                    .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text("點擊選單的「開始划槳」開始你的第一趟訓練")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .bonkCard(padding: DSSpacing.xl, radius: DSRadius.lg)
    }

    /// 空狀態插圖圖示尺寸（裝飾性 SF Symbol，非文字）
    private var emptyIconSize: CGFloat { 56 }
}

// MARK: - Weekly Mileage Chart

struct WeeklyMileageChart: View {
    let data: [(day: String, km: Double)]
    let totalKm: Double
    /// 圖表 accent = 當前畫面模式色（由首頁根節點 `.dsAccent` 注入）
    @Environment(\.dsAccent) private var accent

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                Label("本週里程", systemImage: "road.lanes")
                    .font(DSFont.label)
                    .foregroundStyle(accent.color)
                Spacer()
                Text(String(format: "%.1f km", totalKm))
                    .font(DSFont.label)
                    .monospacedDigit()
                    .foregroundStyle(DSColor.onSurface)
            }

            Chart(data, id: \.day) { item in
                BarMark(
                    x: .value("日期", item.day),
                    y: .value("里程", item.km)
                )
                .foregroundStyle(item.km > 0 ? accent.color : DSColor.surfaceMuted)
                .cornerRadius(4)
            }
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel().foregroundStyle(DSColor.secondaryText)
                }
            }
            .chartYAxis {
                AxisMarks { _ in
                    AxisGridLine(stroke: StrokeStyle(dash: [4]))
                        .foregroundStyle(DSColor.hairline)
                    AxisValueLabel().foregroundStyle(DSColor.secondaryText)
                }
            }
            .frame(height: 160)
        }
        .bonkCard(radius: DSRadius.lg)
    }
}
