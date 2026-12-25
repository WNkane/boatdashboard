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
                VStack(spacing: DSSpacing.md) {
                    if sportSettings.sportMode != .dragonBoat {
                        SweetSpotCardView(mode: sportSettings.sportMode,
                                          activityCount: 0,
                                          latestActivityID: nil)
                            .padding(.horizontal, DSSpacing.md)
                            .padding(.top, DSSpacing.sm)
                    }
                    Spacer()
                    VStack(spacing: DSSpacing.sm) {
                        Image(systemName: "tray")
                            .font(DSFont.displayScaled).foregroundStyle(DSColor.secondaryText)
                            .accessibilityHidden(true)
                        Text("尚無訓練紀錄")
                            .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                        Text("完成第一次訓練後紀錄將出現在這裡")
                            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText).multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, DSSpacing.md)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DSColor.background.ignoresSafeArea())
            } else {
                List {
                    if sportSettings.sportMode != .dragonBoat {
                        SweetSpotCardView(mode: sportSettings.sportMode,
                                          activityCount: modeActivities.count,
                                          latestActivityID: modeActivities.first?.id)
                            .listRowInsets(EdgeInsets(top: DSSpacing.xs, leading: DSSpacing.md,
                                                      bottom: DSSpacing.xs, trailing: DSSpacing.md))
                            .listRowBackground(DSColor.background)
                            .listRowSeparator(.hidden)
                    }
                    ForEach(activities) { activity in
                        ActivityRow(activity: activity)
                            .contentShape(Rectangle())
                            .onTapGesture { selectedActivity = activity }
                            .listRowBackground(DSColor.surface)
                            .listRowSeparatorTint(DSColor.hairline)
                    }
                    .onDelete(perform: deleteActivities)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(DSColor.background.ignoresSafeArea())
            }
        }
        .navigationTitle("訓練紀錄")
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
        HStack(spacing: DSSpacing.sm) {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                HStack(spacing: DSSpacing.xs) {
                    if activity.isIndoorErg {
                        ErgActivityBadge()
                    } else {
                        SportModeBadge(mode: activity.sportMode)
                    }
                    Text(activity.dateFormatted)
                        .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    if activity.isRecoveredFromCrash == true {
                        Image(systemName: "arrow.clockwise.circle")
                            .font(DSFont.caption).foregroundStyle(DSColor.warning)
                            .accessibilityLabel("由未完成紀錄復原")
                    }
                    if let name = activity.workoutName {
                        DSTag(text: name, tint: activity.sportMode.accentColor)
                    }
                }
                HStack(spacing: DSSpacing.sm) {
                    Label(String(format: "%.2f km", activity.distanceKm),
                          systemImage: "arrow.triangle.swap")
                        .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                    if activity.sportMode == .running {
                        Label("\(RunFormat.pace(activity.averagePaceSecPerKm)) /km",
                              systemImage: "speedometer")
                            .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                    } else {
                        Label(String(format: "%.1f km/h", activity.averageSpeedKmh),
                              systemImage: "speedometer")
                            .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                    }
                    Label(activity.durationFormatted, systemImage: "timer")
                        .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                    if activity.sportMode == .roadCycling, let np = activity.normalizedPowerWatts {
                        Label("NP \(CyclingFormat.watts(np)) W", systemImage: "bolt.fill")
                            .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                    }
                }
                if let erg = activity.ergSummary {
                    // 室內測功儀：距離來源標註（估算 / 手動校正 / FTMS）
                    Text("距離來源：\(erg.distanceSource.label)・\(erg.strokeCount) 槳")
                        .font(DSFont.caption)
                        .foregroundStyle(erg.isEstimatedDistance ? DSColor.warning : DSColor.secondaryText)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
                if activity.maxHeartRate > 0 {
                    let zone = HRZone.zone(for: activity.maxHeartRate)
                    let zoneColor = DSColor.heartRateZone(zone)
                    Text("\(activity.maxHeartRate)")
                        .font(DSFont.numeric).foregroundStyle(zoneColor)
                    HStack(spacing: DSSpacing.xxs) {
                        DSTag(text: zone.label, tint: zoneColor)
                        Text("bpm").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    }
                } else {
                    Text("--").font(DSFont.numeric).foregroundStyle(DSColor.secondaryText)
                    Text("最高心率").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
        }
        .padding(.vertical, DSSpacing.xs)
    }
}

// MARK: - Indoor Erg Badge

/// 室內測功儀紀錄徽章（取代龍舟 SportModeBadge，與水上紀錄區隔；龍舟模式色）
struct ErgActivityBadge: View {
    var body: some View {
        DSTag(text: "室內測功儀", systemImage: "figure.rower", tint: SportMode.dragonBoat.accentColor)
    }
}
