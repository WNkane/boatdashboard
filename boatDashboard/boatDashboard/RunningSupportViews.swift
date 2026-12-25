import SwiftUI

// MARK: - Sport Mode Style

extension SportMode {
    var iconName: String {
        switch self {
        case .dragonBoat:  return "oar.2.crossed"
        case .running:     return "figure.run"
        case .roadCycling: return "bicycle"
        }
    }
    // 模式色統一使用 DesignTokens 的 accentColor / onAccentColor / accentContainerColor（舊 tint 已移除）
}

// MARK: - Sport Mode Picker（SideMenu 頂端膠囊）

struct SportModePicker: View {
    @EnvironmentObject var sportSettings: SportSettingsStore
    @EnvironmentObject var locationManager: LocationManager

    private var locked: Bool { locationManager.isRiding }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            HStack(spacing: DSSpacing.xxs) {
                ForEach(SportMode.allCases) { mode in
                    modeButton(mode)
                }
            }
            .padding(DSSpacing.xxs)
            .background(Capsule().fill(DSColor.surfaceMuted))

            if locked {
                Label("運動進行中，無法切換模式", systemImage: "lock.fill")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    @ViewBuilder
    private func modeButton(_ mode: SportMode) -> some View {
        let selected   = sportSettings.sportMode == mode
        let selectable = SportSettingsStore.isSelectable(mode)
        Button {
            sportSettings.select(mode, isSessionActive: locked)
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: DSSpacing.xxs) {
                    Image(systemName: mode.iconName).font(DSFont.caption)
                    Text(mode.displayName).font(DSFont.label)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                if !selectable {
                    Text("開發中").font(DSFont.caption).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            // 未開放模式為停用元件（tertiaryText，WCAG 停用豁免）；選取中為模式色填滿 + on 色字
            .foregroundStyle(selected ? mode.onAccentColor : (selectable ? DSColor.onSurface : DSColor.tertiaryText))
            .frame(maxWidth: .infinity, minHeight: DSSize.minTouchTarget)
            .padding(.horizontal, DSSpacing.xxs / 2)
            .background(Capsule().fill(selected ? mode.accentColor : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!selectable || (locked && !selected))
        .accessibilityLabel(selectable ? mode.displayName : "\(mode.displayName)（開發中）")
    }
}

// MARK: - Sport Mode Badge（紀錄列表）

struct SportModeBadge: View {
    let mode: SportMode

    var body: some View {
        DSTag(text: mode.displayName, systemImage: mode.iconName, tint: mode.accentColor)
    }
}

// MARK: - Running Settings (.settings)

struct RunningSettingsView: View {
    @EnvironmentObject var sportSettings: SportSettingsStore
    @EnvironmentObject var fuelingStore: FuelingPlanStore

    /// 目前選用的補給計畫是否附可用 GPX 路線（與開跑時 controller 建立投影引擎的條件一致）
    private var selectedPlanHasRoute: Bool {
        sportSettings.running.selectedFuelingPlanID
            .flatMap { fuelingStore.plan(id: $0) }?
            .hasUsableGPXRoute ?? false
    }

    var body: some View {
        Form {
            Section {
                Stepper(value: $sportSettings.running.highHRThresholdBpm,
                        in: RunningPreferences.highHRThresholdRange) {
                    HStack {
                        Text("高心率警報門檻")
                        Spacer()
                        Text("\(sportSettings.running.highHRThresholdBpm) bpm")
                            .foregroundStyle(DSColor.danger).monospacedDigit()
                    }
                }
            } header: {
                Text("心率警報")
            } footer: {
                Text("建議設為 LTHR + 3 bpm。預設 \(RunningPreferences.defaultHighHRThresholdBpm) bpm 為暫定值（TBD），請依實測乳酸閾值心率調整。持續超標 30 秒（上坡 45 秒）才播報，冷卻 3 分鐘。")
            }

            Section {
                Toggle("心率漂移提醒", isOn: $sportSettings.running.driftAlertEnabled)
                Stepper(value: $sportSettings.running.driftAlertThresholdBpm,
                        in: RunningPreferences.driftAlertThresholdRange) {
                    HStack {
                        Text("漂移門檻")
                        Spacer()
                        Text("+\(sportSettings.running.driftAlertThresholdBpm) bpm")
                            .foregroundStyle(sportSettings.running.driftAlertEnabled ? DSColor.warning : DSColor.secondaryText)
                            .monospacedDigit()
                    }
                }
                .disabled(!sportSettings.running.driftAlertEnabled)
            } header: {
                Text("心率漂移")
            } footer: {
                Text("前 22 分鐘為熱身與基準建立期（第 12 分鐘起累計基準），之後才開始評估提醒。若同配速下心率上升達門檻（已依配速變化校正），且連續約 3 分鐘的評估皆達標，播報「心率漂移」提醒；冷卻 10 分鐘。配速忽快忽慢（間歇）或心率 / 速度訊號中斷時不判定；高心率警報期間不播報，回落後需重新連續達標。設定從下一場開始生效。")
            }

            Section {
                Toggle("甜蜜點超限提醒", isOn: $sportSettings.running.sweetSpotAlertEnabled)
            } header: {
                Text("輸出甜蜜點")
            } footer: {
                Text("累積至少 3 場 20 分鐘以上紀錄後推估各時長的心率上限。開跑 10 分鐘後，若近 1 分鐘平均心率持續超過對應剩餘時長的上限即語音提醒降一點配速；最後 10 分鐘不提醒，冷卻 10 分鐘。與心率漂移提醒 5 分鐘內不重複播報，高心率警報優先。設定從下一場開始生效。")
            }

            Section {
                Toggle("每公里報時", isOn: $sportSettings.running.kmSplitAnnouncementEnabled)
            } header: {
                Text("語音")
            } footer: {
                Text("水站預告與高心率警報為高優先，不會被每公里報時打斷。播報時才壓低音樂，播畢立即恢復。")
            }

            Section {
                HStack {
                    Text("目標配速")
                    Spacer()
                    Text("\(RunFormat.pace(Double(sportSettings.running.targetPaceSecPerKm))) /km")
                        .foregroundStyle(DSColor.secondaryText).monospacedDigit()
                }
            } footer: {
                Text("用於心率漂移計算：低於目標配速 75% 的慢速路段不納入漂移紀錄與提醒判定。")
            }

            Section {
                // Stepper 的 in: 範圍與 RunningPreferences 的 clamp 範圍一致，UI 直接改值也不會超出
                Stepper(value: $sportSettings.running.targetFinishTimeSec,
                        in: RunningPreferences.targetFinishTimeSecRange,
                        step: RunningPreferences.targetFinishTimeStepSec) {
                    HStack {
                        Text("目標完賽時間")
                        Spacer()
                        Text(RunFormat.hms(Double(sportSettings.running.targetFinishTimeSec)))
                            .foregroundStyle(SportMode.running.accentColor).monospacedDigit()
                    }
                }
                // 步進只加減 100 m，不對齊整數：21.0975 km 會變成 21.1975 / 20.9975 km，保留小數尾數
                Stepper(value: $sportSettings.running.targetDistanceMeters,
                        in: RunningPreferences.targetDistanceMetersRange,
                        step: RunningPreferences.targetDistanceStepMeters) {
                    HStack {
                        Text("目標距離")
                        Spacer()
                        Text("\(RunFormat.km(sportSettings.running.targetDistanceMeters)) km")
                            .foregroundStyle(DSColor.onSurface).monospacedDigit()
                    }
                }
                Menu {
                    ForEach(RunningTargetDistancePreset.allCases) { preset in
                        Button(preset.label) { sportSettings.running.targetDistanceMeters = preset.meters }
                    }
                } label: {
                    Label("套用常用距離", systemImage: "flag.checkered")
                }
            } header: {
                Text("預估完賽")
            } footer: {
                Text("跑步中依近 3 分鐘配速（混合全程平均）推估完賽時間，並與目標時間比較。若選用的補給計畫有公告距離，該場以計畫距離為準，覆蓋此處的目標距離。設定變更從下一場開始生效。")
            }

            routeCorrectionSection

            WeatherAnnouncementSettingsSection()

            AppearanceSettingsSection()
        }
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .tint(SportMode.running.accentColor)
        .navigationTitle("跑步設定")
    }

    /// 路線校正：無可用路線時只擋「開啟」，已開啟（例如換了計畫）仍可關閉
    private var routeCorrectionSection: some View {
        let enabled = sportSettings.running.routeCorrectionEnabled
        let hasRoute = selectedPlanHasRoute
        return Section {
            Toggle("路線校正模式", isOn: $sportSettings.running.routeCorrectionEnabled)
                .disabled(!hasRoute && !enabled)
            if !hasRoute {
                if enabled {
                    Label("目前選用的計畫沒有 GPX 路線，下一場將自動改用 GPS 距離", systemImage: "exclamationmark.triangle.fill")
                        .font(DSFont.caption).foregroundStyle(DSColor.warning)
                } else {
                    Text("需先在補給計畫匯入 GPX 路線並選用該計畫，才能開啟")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
        } header: {
            Text("路線校正")
        } footer: {
            Text("開啟後，投影到 GPX 路線上的距離會成為主距離：水站提醒、預估完賽、間歇段落與配速都以它為準。偏離路線超過約 80 公尺並持續 10 秒（超過 200 公尺則約 3 秒）會自動退回 GPS 距離並語音提示，回到路線附近後自動切回。經過里程牌時仍可手動校正覆寫。設定從下一場開始生效。")
        }
    }
}

// MARK: - 外觀設定 Section（跑步 / 龍舟設定、公路車設定共用）

/// 外觀模式三選一。與 AppView 根層綁定同一個 key，切換即時套用全 App。
struct AppearanceSettingsSection: View {
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = AppAppearance.defaultValue

    var body: some View {
        Section {
            // menu 樣式：整列為觸控目標（Form 列高 ≥ 44pt），長字級下不會像 segmented 被截斷
            Picker(selection: $appearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            } label: {
                Label("外觀模式", systemImage: "circle.lefthalf.filled")
                    .foregroundStyle(DSColor.onSurface)
            }
            .pickerStyle(.menu)
        } header: {
            Text("外觀")
        } footer: {
            Text("預設跟隨系統的淺色 / 深色設定。車表畫面固定深色，以維持戶外高對比。")
        }
    }
}

// MARK: - Running Standby Card（首頁，跑步模式）

struct RunningStandbyCard: View {
    @EnvironmentObject var sportSettings: SportSettingsStore
    @EnvironmentObject var fuelingStore: FuelingPlanStore
    @EnvironmentObject var locationManager: LocationManager
    let onOpen: () -> Void

    private var plan: FuelingPlan? {
        sportSettings.running.selectedFuelingPlanID.flatMap { fuelingStore.plan(id: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                Label("跑步模式", systemImage: "figure.run")
                    .font(DSFont.label).foregroundStyle(SportMode.running.accentColor)
                Spacer()
                HStack(spacing: DSSpacing.xxs) {
                    Circle()
                        .fill(locationManager.hrManager.connectionState.isConnected ? DSColor.success : DSColor.tertiaryText)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(locationManager.hrManager.connectionState.isConnected ? "心率帶已連線" : "心率帶未連線")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            DSDivider()

            if let plan {
                Text(plan.name).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                ForEach(plan.sortedStations.prefix(5)) { station in
                    HStack {
                        Text("\(RunFormat.kmLabel(station.distanceMeters)) km")
                            .font(DSFont.caption.monospacedDigit()).foregroundStyle(SportMode.running.accentColor)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .frame(minWidth: 60, alignment: .leading)
                        Text(station.name).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        FuelingActionIcons(actions: station.actions, size: 11)
                    }
                }
                if plan.stations.count > 5 {
                    Text("另有 \(plan.stations.count - 5) 站…").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            } else {
                Text("未選擇補給計畫（可於跑步儀表板選擇）")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }

            Button(action: onOpen) {
                Label("前往跑步儀表板", systemImage: "play.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(mode: .running))
        }
        .bonkCard()
    }
}

// MARK: - Checkpoint Recovery Prompt

/// 未完成跑步紀錄的復原提示。App 啟動與開始新場次前都會檢查。
struct CheckpointRecoveryPrompt: ViewModifier {
    @EnvironmentObject var dataStore: DataStore
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var sportSettings: SportSettingsStore

    @Binding var decision: CheckpointRecoveryDecision
    /// 「繼續記錄」後的導頁（例如切到跑步儀表板）
    var onResume: () -> Void = {}

    @State private var saveFailed = false

    private var isPresented: Binding<Bool> {
        Binding(get: { decision != .none },
                set: { if !$0 { decision = .none } })
    }

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: isPresented) {
                switch decision {
                case .resumable(let cp):
                    Button("繼續記錄") { resume(cp) }
                    Button("結束並儲存目前進度") { saveAndClear(cp) }
                    Button("放棄此未完成紀錄", role: .destructive) { clear() }
                case .stale(let cp):
                    Button("補結案封存") { saveAndClear(cp) }
                    Button("刪除清理", role: .destructive) { clear() }
                case .unreadable:
                    Button("清除", role: .destructive) { clear() }
                case .none:
                    EmptyView()
                }
            } message: {
                Text(message)
            }
            .alert("儲存失敗", isPresented: $saveFailed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("未完成紀錄已保留，下次啟動時可再次處理。")
            }
    }

    private var title: String {
        switch decision {
        case .resumable: return "發現未完成的跑步紀錄"
        case .stale:     return "發現過期的未完成紀錄"
        case .unreadable: return "無法讀取未完成紀錄"
        case .none:      return ""
        }
    }

    private var message: String {
        switch decision {
        case .resumable(let cp), .stale(let cp):
            let fmt = DateFormatter()
            fmt.dateStyle = .short
            fmt.timeStyle = .short
            fmt.locale = Locale(identifier: "zh_TW")
            return "開始於 \(fmt.string(from: cp.startedAt))，已記錄 \(RunFormat.km(max(0, cp.effectiveDistanceMeters))) km。中斷期間的定位不會補算距離。"
        case .unreadable:
            return "資料格式無法辨識，只能清除。"
        case .none:
            return ""
        }
    }

    /// 「繼續記錄」：復原成功後才同步運動模式為跑步並導頁；失敗（已有進行中場次等）不切換
    private func resume(_ cp: ActiveSessionCheckpoint) {
        decision = .none
        guard cp.sportMode == .running else { return }
        let estimate = dataStore.sweetSpotEstimate(for: .running)
        guard locationManager.resumeRun(from: cp, preferences: sportSettings.running,
                                        sweetSpotEstimate: estimate) else { return }
        sportSettings.forceSelectForRecovery(.running)
        onResume()
    }

    private func saveAndClear(_ cp: ActiveSessionCheckpoint) {
        decision = .none
        // 摘要含 checkpoint 內的累計極速 / 心率統計（舊版 checkpoint 無此欄位時為 0）
        let summary = RunningSessionSummary.fromCheckpoint(cp, now: Date())
        let ok = dataStore.saveRunningActivity(points: [], summary: summary)
        if ok {
            SessionCheckpointStore().clear()
            locationManager.cleanupOrphanLiveActivities()
        } else {
            saveFailed = true
        }
    }

    private func clear() {
        decision = .none
        SessionCheckpointStore().clear()
        locationManager.cleanupOrphanLiveActivities()
    }
}

extension View {
    func checkpointRecoveryPrompt(_ decision: Binding<CheckpointRecoveryDecision>,
                                  onResume: @escaping () -> Void = {}) -> some View {
        modifier(CheckpointRecoveryPrompt(decision: decision, onResume: onResume))
    }
}
