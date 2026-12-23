import SwiftUI
import SwiftData
import Charts

// MARK: - Records List

struct RecordsView: View {
    @Query(sort: \DragonBoatActivity.startTime, order: .reverse)
    private var activities: [DragonBoatActivity]
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject var sportSettings: SportSettingsStore
    @State private var selectedActivity: DragonBoatActivity? = nil

    private var modeActivities: [DragonBoatActivity] {
        ActivityModeFilter.activities(activities, for: sportSettings.sportMode)
    }

    var body: some View {
        Group {
            if activities.isEmpty {
                VStack(spacing: 16) {
                    if sportSettings.sportMode != .dragonBoat {
                        SweetSpotCardView(mode: sportSettings.sportMode,
                                          activityCount: 0,
                                          latestActivityID: nil)
                            .padding(.horizontal)
                            .padding(.top, 12)
                    }
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 44)).foregroundStyle(.gray)
                        Text("尚無訓練紀錄")
                            .font(.headline).foregroundStyle(.white)
                        Text("完成第一次訓練後紀錄將出現在這裡")
                            .font(.caption).foregroundStyle(.gray).multilineTextAlignment(.center)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
            } else {
                List {
                    if sportSettings.sportMode != .dragonBoat {
                        SweetSpotCardView(mode: sportSettings.sportMode,
                                          activityCount: modeActivities.count,
                                          latestActivityID: modeActivities.first?.id)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .listRowBackground(Color.black)
                            .listRowSeparator(.hidden)
                    }
                    ForEach(activities) { activity in
                        ActivityRow(activity: activity)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedActivity = activity }
                            .listRowBackground(Color(white: 0.1))
                            .listRowSeparatorTint(Color.gray.opacity(0.3))
                    }
                    .onDelete(perform: deleteActivities)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Color.black.ignoresSafeArea())
            }
        }
        .navigationTitle("訓練紀錄")
        .toolbarColorScheme(.dark, for: .navigationBar)
        .navigationDestination(item: $selectedActivity) { activity in
            ActivityDetailView(activity: activity)
        }
    }

    private func deleteActivities(at offsets: IndexSet) {
        for index in offsets {
            modelContext.delete(activities[index])
        }
        try? modelContext.save()
    }
}

// MARK: - Activity Row

struct ActivityRow: View {
    let activity: DragonBoatActivity

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if activity.isIndoorErg {
                        ErgActivityBadge()
                    } else {
                        SportModeBadge(mode: activity.sportMode)
                    }
                    Text(activity.dateFormatted)
                        .font(.subheadline.bold()).foregroundStyle(.white)
                    if activity.isRecoveredFromCrash == true {
                        Image(systemName: "arrow.clockwise.circle")
                            .font(.caption).foregroundStyle(.yellow)
                            .accessibilityLabel("由未完成紀錄復原")
                    }
                    if let name = activity.workoutName {
                        Text(name)
                            .font(.caption).foregroundStyle(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15))
                            .clipShape(Capsule())
                    }
                }
                HStack(spacing: 14) {
                    Label(String(format: "%.2f km", activity.distanceKm),
                          systemImage: "arrow.triangle.swap")
                        .font(.caption).foregroundStyle(.gray)
                    if activity.sportMode == .running {
                        Label("\(RunFormat.pace(activity.averagePaceSecPerKm)) /km",
                              systemImage: "speedometer")
                            .font(.caption).foregroundStyle(.gray)
                    } else {
                        Label(String(format: "%.1f km/h", activity.averageSpeedKmh),
                              systemImage: "speedometer")
                            .font(.caption).foregroundStyle(.gray)
                    }
                    Label(activity.durationFormatted, systemImage: "timer")
                        .font(.caption).foregroundStyle(.gray)
                    if activity.sportMode == .roadCycling, let np = activity.normalizedPowerWatts {
                        Label("NP \(CyclingFormat.watts(np)) W", systemImage: "bolt.fill")
                            .font(.caption).foregroundStyle(.gray)
                    }
                }
                if let erg = activity.ergSummary {
                    // 室內測功儀：距離來源標註（估算 / 手動校正 / FTMS）
                    Text("距離來源：\(erg.distanceSource.label)・\(erg.strokeCount) 槳")
                        .font(.caption2)
                        .foregroundStyle(erg.isEstimatedDistance ? Color.yellow : Color.gray)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if activity.maxHeartRate > 0 {
                    let zone = HRZone.zone(for: activity.maxHeartRate)
                    Text("\(activity.maxHeartRate)")
                        .font(.headline.bold()).foregroundStyle(zone.color)
                    HStack(spacing: 4) {
                        Text(zone.label)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(zone.color))
                        Text("bpm").font(.caption2).foregroundStyle(.gray)
                    }
                } else {
                    Text("--").font(.headline.bold()).foregroundStyle(.gray)
                    Text("最高心率").font(.caption2).foregroundStyle(.gray)
                }
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Indoor Erg Badge

/// 室內測功儀紀錄徽章（取代龍舟 SportModeBadge，與水上紀錄區隔）
struct ErgActivityBadge: View {
    var body: some View {
        Label("室內測功儀", systemImage: "figure.rower")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Color.teal))
    }
}
