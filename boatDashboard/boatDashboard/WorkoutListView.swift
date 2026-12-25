import SwiftUI

// MARK: - Workout List

/// 課表清單：只顯示目前運動模式（`SportSettingsStore.sportMode`）的課表；新增歸屬目前模式，
/// 刪除 / 編輯僅作用於本模式清單。切換模式時清單即切換，並於該模式首次進入時種子預設課表。
struct WorkoutListView: View {
    @EnvironmentObject var dataStore: DataStore
    @EnvironmentObject var sportSettings: SportSettingsStore
    @Binding var currentRoute: AppRoute
    @State private var showEditor = false
    @State private var editingPlan: WorkoutPlan? = nil

    private var mode: SportMode { sportSettings.sportMode }

    private var plans: [WorkoutPlan] { dataStore.workoutPlans(for: mode) }

    /// 依課表所屬模式導向對應儀表板（龍舟沿用既有 `.live`；跑步 / 公路車各自的儀表板），
    /// 不會把跑步 / 公路車課表送進龍舟儀表板記錄成龍舟活動。
    static func executeRoute(for plan: WorkoutPlan) -> AppRoute {
        switch plan.sportMode {
        case .dragonBoat:  return .live(plan)
        case .running:     return .runningLive(plan)
        case .roadCycling: return .cyclingLive(plan)
        }
    }

    /// 龍舟課表可改在室內測功儀執行；其他模式（或無段落的課表）回 nil = 不顯示入口
    static func ergExecuteRoute(for plan: WorkoutPlan) -> AppRoute? {
        guard plan.sportMode == .dragonBoat, !plan.intervals.isEmpty else { return nil }
        return .ergLive(plan)
    }

    var body: some View {
        Group {
            if plans.isEmpty {
                VStack(spacing: DSSpacing.sm) {
                    Image(systemName: "list.bullet.clipboard")
                        .font(DSFont.title).foregroundStyle(DSColor.secondaryText)
                        .accessibilityHidden(true)
                    Text("尚無\(mode.displayName)課表").font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                    Button(action: { editingPlan = nil; showEditor = true }) {
                        Label("新增課表", systemImage: "plus")
                    }
                    .buttonStyle(PrimaryPillButtonStyle(mode: mode, fullWidth: false))
                    .padding(.top, DSSpacing.xs)
                }
                .padding(DSSpacing.md)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DSColor.background.ignoresSafeArea())
            } else {
                List {
                    Section {
                        ForEach(plans) { plan in
                            WorkoutRow(plan: plan,
                                       onExecute: { currentRoute = Self.executeRoute(for: plan) },
                                       onEdit: {
                                           editingPlan = plan
                                           showEditor = true
                                       },
                                       onExecuteErg: ergAction(for: plan))
                            .listRowBackground(DSColor.surface)
                            .listRowSeparatorTint(DSColor.hairline)
                        }
                        .onDelete(perform: deletePlans)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(DSColor.background.ignoresSafeArea())
            }
        }
        .navigationTitle("\(mode.displayName)課表")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: { editingPlan = nil; showEditor = true }) {
                    Image(systemName: "plus").foregroundStyle(mode.accentColor)
                }
            }
        }
        .sheet(isPresented: $showEditor) {
            WorkoutEditorView(plan: editingPlan,
                              currentMode: mode,
                              ftpWatts: sportSettings.cycling.ftpWatts) { saved in
                dataStore.saveWorkout(saved)
            }
        }
        .onAppear { dataStore.ensureDefaultWorkouts(for: mode) }
        .onChange(of: sportSettings.sportMode) { _, newMode in
            dataStore.ensureDefaultWorkouts(for: newMode)
        }
    }

    /// 「測功儀執行」動作；非龍舟課表回 nil（不顯示按鈕）
    private func ergAction(for plan: WorkoutPlan) -> (() -> Void)? {
        guard let route = Self.ergExecuteRoute(for: plan) else { return nil }
        return { currentRoute = route }
    }

    /// 以本模式清單的索引刪除（先取出 id 再刪，避免刪除過程中索引位移）
    private func deletePlans(at offsets: IndexSet) {
        let visible = plans
        let targets = offsets.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
        targets.forEach { dataStore.deleteWorkout($0) }
    }
}

// MARK: - Workout Row

struct WorkoutRow: View {
    let plan: WorkoutPlan
    /// nil = 不顯示「執行」按鈕
    let onExecute: (() -> Void)?
    let onEdit: () -> Void
    /// 龍舟課表「測功儀執行」入口；nil = 不顯示（預設值讓既有呼叫端不受影響）
    var onExecuteErg: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            HStack(spacing: DSSpacing.xs) {
                VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                    Text(plan.name)
                        .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                    Text("\(plan.intervals.count) 組  ·  \(plan.totalDurationFormatted)")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
                Spacer()
                Button(action: onEdit) {
                    Image(systemName: "pencil.circle")
                        .foregroundStyle(DSColor.secondaryText).font(DSFont.titleSmall)
                        .frame(minWidth: DSSize.minTouchTarget, minHeight: DSSize.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let onExecute {
                    Button(action: onExecute) {
                        Label("執行", systemImage: "play.fill")
                    }
                    .buttonStyle(PrimaryPillButtonStyle(mode: plan.sportMode, fullWidth: false,
                                                        height: DSSize.pillButtonHeightCompact))
                }
            }

            if let onExecuteErg {
                Button(action: onExecuteErg) {
                    Label("測功儀執行", systemImage: "figure.rower")
                }
                .buttonStyle(SecondaryPillButtonStyle(mode: .dragonBoat, fullWidth: false,
                                                      height: DSSize.pillButtonHeightCompact))
            }

            if let note = plan.note, !note.isEmpty {
                Text(note)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                    .lineLimit(2)
            }

            // Interval preview bar (HR zone colors)
            GeometryReader { geo in
                HStack(spacing: 1) {
                    ForEach(plan.intervals) { interval in
                        let w = plan.totalDurationSeconds > 0
                            ? geo.size.width * CGFloat(interval.durationSeconds) / CGFloat(plan.totalDurationSeconds)
                            : 0
                        let zone = HRZone.zone(for: interval.targetHeartRate)
                        let zoneColor = DSColor.heartRateZone(zone)
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(zoneColor)
                            .frame(width: max(w - 1, 2))
                            .overlay(alignment: .bottom) {
                                if w > 32 {
                                    // 保留固定 9pt：標示在固定 28pt 高的預覽條內（裝飾性摘要，完整數值見編輯頁），
                                    // 放大會溢出色條。文字色取 surface：淺色為白（區間色偏深）、深色為近黑（區間色偏亮），兩者皆 ≥ 4.5:1
                                    Text("\(interval.targetHeartRate)")
                                        .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(DSColor.surface)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.7)
                                        .padding(.bottom, 2)
                                }
                            }
                    }
                }
                .frame(height: 28)
            }
            .frame(height: 28)
        }
        .padding(.vertical, DSSpacing.xs)
    }
}
