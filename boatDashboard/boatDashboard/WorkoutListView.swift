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

    /// 目前只有龍舟儀表板接上課表執行（間歇計時 / 語音 / Live Activity）。
    /// 跑步 / 公路車儀表板尚未接線，不提供「執行」以免誤用龍舟儀表板記錄成龍舟活動。
    private var canExecute: Bool { mode == .dragonBoat }

    var body: some View {
        Group {
            if plans.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.largeTitle).foregroundStyle(.gray)
                    Text("尚無\(mode.displayName)課表").font(.headline).foregroundStyle(.white)
                    Button(action: { editingPlan = nil; showEditor = true }) {
                        Label("新增課表", systemImage: "plus")
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
            } else {
                List {
                    Section {
                        ForEach(plans) { plan in
                            WorkoutRow(plan: plan,
                                       onExecute: canExecute ? { currentRoute = .live(plan) } : nil,
                                       onEdit: {
                                           editingPlan = plan
                                           showEditor = true
                                       })
                            .listRowBackground(Color(white: 0.1))
                            .listRowSeparatorTint(Color.gray.opacity(0.3))
                        }
                        .onDelete(perform: deletePlans)
                    } footer: {
                        if !canExecute {
                            Text("\(mode.displayName)儀表板尚未支援依課表執行（間歇計時與語音提示），目前課表僅供建立與參考。")
                                .font(.caption2)
                                .foregroundStyle(.gray)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Color.black.ignoresSafeArea())
            }
        }
        .navigationTitle("\(mode.displayName)課表")
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: { editingPlan = nil; showEditor = true }) {
                    Image(systemName: "plus").foregroundStyle(.orange)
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
    /// nil = 此模式尚未支援執行，不顯示「執行」按鈕
    let onExecute: (() -> Void)?
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.name)
                        .font(.headline).foregroundStyle(.white)
                    Text("\(plan.intervals.count) 組  ·  \(plan.totalDurationFormatted)")
                        .font(.caption).foregroundStyle(.gray)
                }
                Spacer()
                Button(action: onEdit) {
                    Image(systemName: "pencil.circle")
                        .foregroundStyle(.gray).font(.title3)
                }
                .buttonStyle(.plain)

                if let onExecute {
                    Button(action: onExecute) {
                        Label("執行", systemImage: "play.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.orange)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if let note = plan.note, !note.isEmpty {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.gray)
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
                        RoundedRectangle(cornerRadius: 2)
                            .fill(LinearGradient(
                                colors: [zone.color.opacity(0.7), zone.color],
                                startPoint: .bottom, endPoint: .top
                            ))
                            .frame(width: max(w - 1, 2))
                            .overlay(alignment: .bottom) {
                                if w > 32 {
                                    Text("\(interval.targetHeartRate)")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.black.opacity(0.7))
                                        .padding(.bottom, 2)
                                }
                            }
                    }
                }
                .frame(height: 28)
            }
            .frame(height: 28)
        }
        .padding(.vertical, 10)
    }
}
