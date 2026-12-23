import SwiftUI
import SwiftData
import Charts

// MARK: - Dashboard Home

struct DashboardHomeView: View {
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var sportSettings: SportSettingsStore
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

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                WeatherStatusRow(weather: locationManager.stationWeather)
                    .padding(.horizontal, 4)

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
                Spacer(minLength: 40)
            }
            .padding()
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("首頁")
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

// MARK: - Last Performance Card

struct LastPerformanceCard: View {
    let activity: DragonBoatActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("最近一次表現", systemImage: "flame.fill")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Spacer()
                Text(activity.dateFormatted)
                    .font(.caption2)
                    .foregroundStyle(.gray)
            }

            Divider().background(Color.gray.opacity(0.3))

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                spacing: 14
            ) {
                SummaryMetric(label: "距離",    value: String(format: "%.2f", activity.distanceKm),       unit: "km",   color: .cyan)
                if activity.sportMode == .running {
                    SummaryMetric(label: "配速", value: RunFormat.pace(activity.averagePaceSecPerKm), unit: "/km", color: .orange)
                } else {
                    SummaryMetric(label: "均速", value: String(format: "%.1f", activity.averageSpeedKmh), unit: "km/h", color: .orange)
                }
                SummaryMetric(label: "時間",    value: activity.durationFormatted,                        unit: "",     color: .white)
                SummaryMetric(label: "平均心率", value: activity.averageHeartRate > 0 ? "\(activity.averageHeartRate)" : "--",
                              unit: "bpm", color: HRZone.zone(for: activity.averageHeartRate).color)
                SummaryMetric(label: "最高心率", value: activity.maxHeartRate > 0 ? "\(activity.maxHeartRate)" : "--",
                              unit: "bpm", color: HRZone.zone(for: activity.maxHeartRate).color)
                if activity.sportMode == .roadCycling {
                    SummaryMetric(label: "踏頻", value: String(format: "%.0f", activity.averageCadence),
                                  unit: "rpm", color: .purple)
                    SummaryMetric(label: "NP", value: CyclingFormat.watts(activity.normalizedPowerWatts),
                                  unit: "W", color: .green)
                    SummaryMetric(label: "平均功率", value: CyclingFormat.watts(activity.averagePowerWatts),
                                  unit: "W", color: .green)
                    SummaryMetric(label: "TSS", value: CyclingFormat.tss(activity.trainingStressScore),
                                  unit: "", color: .white)
                } else {
                    SummaryMetric(label: activity.sportMode == .running ? "步頻" : "槳頻",
                                  value: String(format: "%.0f", activity.averageCadence), unit: "spm", color: .purple)
                }
            }

            if let name = activity.workoutName {
                Label(name, systemImage: "list.bullet.clipboard")
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .padding(.top, 2)
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }
}

struct SummaryMetric: View {
    let label: String
    let value: String
    let unit: String
    let color: Color

    var body: some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.gray)
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .monospacedDigit()
                if !unit.isEmpty {
                    Text(unit).font(.system(size: 9)).foregroundStyle(.gray)
                }
            }
        }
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
        VStack(spacing: 12) {
            if mode == .running {
                Image(systemName: "figure.run")
                    .font(.system(size: 56)).foregroundStyle(.orange)
                Text("尚無跑步紀錄")
                    .font(.headline).foregroundStyle(.white)
                Text("點擊選單的「開始跑步」開始你的第一趟訓練")
                    .font(.caption).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
            } else if mode == .roadCycling {
                Image(systemName: "bicycle")
                    .font(.system(size: 56)).foregroundStyle(.green)
                Text("尚無騎乘紀錄")
                    .font(.headline).foregroundStyle(.white)
                Text("點擊選單的「開始騎乘」開始你的第一趟訓練")
                    .font(.caption).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
            } else {
                DragonBoatIcon(size: 72, showLabel: false)
                Text("尚無划槳紀錄")
                    .font(.headline).foregroundStyle(.white)
                Text("點擊選單的「開始划槳」開始你的第一趟訓練")
                    .font(.caption).foregroundStyle(.gray)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(32)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }
}

// MARK: - Weekly Mileage Chart

struct WeeklyMileageChart: View {
    let data: [(day: String, km: Double)]
    let totalKm: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本週里程", systemImage: "road.lanes")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Spacer()
                Text(String(format: "%.1f km", totalKm))
                    .font(.caption.bold())
                    .foregroundStyle(.white)
            }

            Chart(data, id: \.day) { item in
                BarMark(
                    x: .value("日期", item.day),
                    y: .value("里程", item.km)
                )
                .foregroundStyle(
                    item.km > 0
                        ? LinearGradient(colors: [.orange, .yellow], startPoint: .bottom, endPoint: .top)
                        : LinearGradient(colors: [Color(white: 0.2)], startPoint: .top, endPoint: .bottom)
                )
                .cornerRadius(4)
            }
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel().foregroundStyle(Color.gray)
                }
            }
            .chartYAxis {
                AxisMarks { _ in
                    AxisGridLine(stroke: StrokeStyle(dash: [4]))
                        .foregroundStyle(Color.gray.opacity(0.3))
                    AxisValueLabel().foregroundStyle(Color.gray)
                }
            }
            .chartPlotStyle { plot in
                plot.background(Color(white: 0.05))
            }
            .frame(height: 160)
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }
}
