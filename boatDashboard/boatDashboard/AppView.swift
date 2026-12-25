import SwiftUI
import SwiftData

// MARK: - Route

enum AppRoute: Equatable {
    case dashboard
    case workout
    case records
    case live(WorkoutPlan?)
    /// 跑步儀表板（待機 + 運動中）。獨立 route 不與龍舟 `.live` / `.dashboard` 共用，確保龍舟畫面零回歸。
    /// 帶課表時於開始跑步時依課表執行；nil = 不依課表
    case runningLive(WorkoutPlan?)
    /// 賽事補給與水站
    case fuelingPlans
    /// 跑步設定（高心率門檻、每公里報時）
    case settings
    /// 公路車儀表板（待機 + 騎乘中）。獨立 route，不影響龍舟 / 跑步畫面。
    /// 帶課表時於開始騎乘時依課表執行；nil = 不依課表
    case cyclingLive(WorkoutPlan?)
    /// 公路車設定（FTP、超功率警戒、定時補給）
    case cyclingSettings
    /// 隊友追蹤（BLE 掉隊 + Supabase 位置共享）
    case teamTracking
    /// 教練模式（派課表 / 完成燈號）
    case coachMode
    /// 龍舟室內測功儀（手錶感應 / 手動點按 / FTMS）。獨立 route，不影響水上龍舟 `.live` 畫面。
    /// 帶課表時於開始時依課表執行；nil = 不依課表
    case ergLive(WorkoutPlan?)
    /// 約騎（開團 / 報名），僅公路車模式
    case groupRide

    /// 運動模式切換後應停留的 route（純邏輯，供 `AppView` 的 `onChange` 與測試共用）。
    /// - 隊友追蹤：新模式不支援隊友追蹤 → 導回首頁。
    /// - 賽事補給與水站：新模式不支援補給提醒 → 導回首頁。
    /// - 公路車設定（含 FTP / 超功率等功率項目與定時補給開關）：切到非公路車（跑步 / 龍舟）→ 導回首頁，
    ///   避免在漢堡選單切換模式後，跑步 / 龍舟仍停在含功率項目的公路車設定頁。
    /// - 約騎：切到非公路車（跑步 / 龍舟）→ 導回首頁。
    /// - 其餘 route 維持不變。僅決定導頁，不自動離隊或停止共享（使用者可能切回原模式）。
    static func resolvedAfterModeChange(current: AppRoute, newMode: SportMode) -> AppRoute {
        switch current {
        case .teamTracking where !newMode.supportsTeamTracking,
             .fuelingPlans where !newMode.supportsFuelingReminders,
             .cyclingSettings where !newMode.supportsPower,
             .groupRide where !newMode.supportsGroupRide:
            return .dashboard
        default:
            return current
        }
    }
}

// MARK: - App Root

struct AppView: View {
    @StateObject private var dataStore = DataStore()
    @StateObject private var sportSettings = SportSettingsStore()
    @StateObject private var fuelingStore = FuelingPlanStore()
    /// App 層長期持有：切頁不中斷位置共享 / 教練隊狀態（控制器為 @MainActor，AppView 於主執行緒建立）
    @StateObject private var teamTrackingController = MainActor.assumeIsolated { TeamTrackingController() }
    @StateObject private var coachModeController = MainActor.assumeIsolated { CoachModeController() }
    /// 約騎：App 層持有清單快取；名單輪詢只在詳情頁顯示期間執行（見 GroupRideController）
    @StateObject private var groupRideController = MainActor.assumeIsolated { GroupRideController() }
    @State private var currentRoute: AppRoute = .dashboard
    @State private var menuOpen = false
    @State private var recoveryDecision: CheckpointRecoveryDecision = .none
    @State private var didCheckRecovery = false
    /// 外觀偏好（跟隨系統 / 淺色 / 深色）；缺值或未知值時為跟隨系統
    @AppStorage(AppAppearance.storageKey) private var appearance: AppAppearance = AppAppearance.defaultValue
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        ZStack {
            // 全域畫面底色（最底層 surface）
            DSColor.background
                .ignoresSafeArea()

            mainContent
                .disabled(menuOpen)
                .blur(radius: menuOpen ? 1.5 : 0)
                .animation(.easeInOut(duration: 0.2), value: menuOpen)

            if menuOpen {
                // 側選單遮罩：保留半透明黑（scrim 在深淺色皆為壓暗語意）
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation { menuOpen = false } }
                    .transition(.opacity)
            }

            SideMenuView(currentRoute: $currentRoute, menuOpen: $menuOpen)
        }
        .checkpointRecoveryPrompt($recoveryDecision) {
            // 復原成功：運動模式已由提示同步為跑步，再切到跑步儀表板
            currentRoute = .runningLive(nil)
        }
        .environmentObject(dataStore)
        .environmentObject(dataStore.locationManager)
        .environmentObject(dataStore.locationManager.runningSession)
        .environmentObject(dataStore.locationManager.cyclingSession)
        .environmentObject(sportSettings)
        .environmentObject(fuelingStore)
        // 每畫面一個 accent：根層注入當前運動模式色組，子畫面由 \.dsAccent 取得
        .dsAccent(sportSettings.sportMode)
        // 外觀模式：只用 window overrideUserInterfaceStyle 套用（不在根層用 preferredColorScheme，
        // iOS 17 切回跟隨系統時 preferredColorScheme(nil) 不會清除 override，見 AppAppearance.userInterfaceStyle）。
        // 其上呈現的 sheet / fullScreenCover 繼承 window trait；車表 fullScreenCover 另以 .dark 固定（自身 presentation 範圍）。
        .onChange(of: appearance) { _, newValue in
            MainActor.assumeIsolated { newValue.applyToWindows() }
        }
        .onChange(of: sportSettings.sportMode) { _, newMode in
            // 切到不支援的模式（龍舟）時，若停在隊友追蹤 / 補給 / 公路車設定頁則導回首頁（規則見 AppRoute）。
            let resolved = AppRoute.resolvedAfterModeChange(current: currentRoute, newMode: newMode)
            if resolved != currentRoute { currentRoute = resolved }
        }
        .onAppear {
            // 啟動時套用已儲存的外觀（之後的切換由 onChange(of: appearance) 同步）
            let currentAppearance = appearance
            MainActor.assumeIsolated { currentAppearance.applyToWindows() }
            // ModelContext 必須先注入，提示中的「結束並儲存」才寫得進 SwiftData
            dataStore.modelContext = modelContext
            // 隊友追蹤：位置上傳附帶有效心率；功率僅公路車模式附帶（跑步不分享功率）。
            // 龍舟模式不提供隊友追蹤，若切到龍舟仍在共享也不帶數值。
            let lm = dataStore.locationManager
            let settings = sportSettings
            let controller = teamTrackingController
            MainActor.assumeIsolated {
                controller.metricsProvider = { [weak lm, weak settings] in
                    guard let lm, let settings, settings.sportMode.supportsTeamTracking else { return TeamSensorReading.empty }
                    let reading = lm.teamSensorReading()
                    guard settings.sportMode.supportsPower else {
                        return TeamSensorReading(heartRateBpm: reading.heartRateBpm, powerWatts: nil)
                    }
                    return reading
                }
            }
        }
        .task {
            // App 啟動後檢查未完成的跑步 checkpoint（僅一次）。用 .task 於畫面掛上後才觸發 alert；
            // 已有進行中場次時，現存 checkpoint 屬於本場次，不得提示。
            guard !didCheckRecovery else { return }
            didCheckRecovery = true
            if dataStore.modelContext == nil { dataStore.modelContext = modelContext }
            let lm = dataStore.locationManager
            guard !lm.isRiding, !lm.runningSession.isActive, !lm.cyclingSession.isActive else { return }
            let decision = SessionCheckpointStore().recoveryDecision()
            recoveryDecision = decision
            if decision == .none {
                // 無待復原跑步 checkpoint：清理啟動時殘留的跑步與龍舟孤兒 Live Activity
                lm.cleanupOrphanLiveActivities(includeDragonBoat: true)
            } else {
                // 有待復原跑步 checkpoint：保留跑步 Live Activity 待使用者選擇（繼續時 adopt，結案/清除時結束）；
                // 龍舟無 checkpoint 機制，啟動時若有必為孤兒，一併清理。
                lm.runningLiveActivity.endAllDragonBoatOrphans()
            }
        }
    }

    private var isLive: Bool {
        switch currentRoute {
        case .live, .runningLive, .cyclingLive, .ergLive: return true
        default:                                return false
        }
    }

    private var mainContent: some View {
        NavigationStack {
            routeView
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if !isLive {
                            Button(action: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                    menuOpen.toggle()
                                }
                            }) {
                                Image(systemName: menuOpen ? "xmark" : "line.3.horizontal")
                                    .foregroundStyle(sportSettings.sportMode.accentColor)
                                    .font(.title3)
                                    .frame(minWidth: DSSize.minTouchTarget, minHeight: DSSize.minTouchTarget)
                                    .contentShape(Rectangle())
                                    .animation(.easeInOut(duration: 0.2), value: menuOpen)
                            }
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var routeView: some View {
        switch currentRoute {
        case .dashboard:
            DashboardHomeView(onOpenRunning: { currentRoute = .runningLive(nil) },
                              onOpenCycling: { currentRoute = .cyclingLive(nil) })
        case .workout:
            WorkoutListView(currentRoute: $currentRoute)
        case .records:
            RecordsView()
        case .live(let plan):
            LiveDashboardView(currentRoute: $currentRoute, workoutPlan: plan)
                .toolbar(.hidden, for: .navigationBar)
        case .runningLive(let plan):
            RunningDashboardView(currentRoute: $currentRoute, workoutPlan: plan)
                .toolbar(.hidden, for: .navigationBar)
        case .fuelingPlans:
            FuelingPlanListView()
        case .settings:
            RunningSettingsView()
        case .cyclingLive(let plan):
            CyclingDashboardView(currentRoute: $currentRoute, workoutPlan: plan)
                .toolbar(.hidden, for: .navigationBar)
        case .cyclingSettings:
            CyclingSettingsView()
        case .teamTracking:
            TeamTrackingView(controller: teamTrackingController)
                .navigationTitle("隊友追蹤")
        case .coachMode:
            CoachModeView(controller: coachModeController) { plan, _ in
                switch plan.sportMode {
                case .running:     currentRoute = .runningLive(plan)
                case .roadCycling: currentRoute = .cyclingLive(plan)
                case .dragonBoat:  currentRoute = .live(plan)
                }
            }
            .navigationTitle("教練模式")
        case .ergLive(let plan):
            ErgDashboardView(currentRoute: $currentRoute, workoutPlan: plan)
                .toolbar(.hidden, for: .navigationBar)
        case .groupRide:
            GroupRideView(controller: groupRideController)
                .navigationTitle("約騎")
        }
    }
}

// MARK: - Side Menu

struct SideMenuView: View {
    @EnvironmentObject var sportSettings: SportSettingsStore
    @Binding var currentRoute: AppRoute
    @Binding var menuOpen: Bool

    /// `id` 為穩定識別（不隨顯示文字 / 運動模式變動），切換模式時「開始」項目原地更新而非重建。
    /// internal 以便單元測試透過 `@testable` 讀取 `id` 驗證選單組裝。
    struct MenuItem: Identifiable {
        let id: String
        let route: AppRoute
        let title: String
        let icon: String
    }

    private var items: [MenuItem] {
        Self.menuItems(for: sportSettings.sportMode)
    }

    /// 依運動模式組裝側選單項目（純邏輯，供畫面與測試共用）。
    /// 「開始」與「設定」項目依運動模式切換：龍舟 → `.live(nil)`（既有）；跑步 → `.runningLive(nil)`；
    /// 公路車 → `.cyclingLive(nil)` / `.cyclingSettings`。
    /// 「賽事補給與水站」「隊友追蹤」依 `SportMode` 能力旗標顯示（龍舟不顯示）。
    /// 純值運算、不讀任何狀態，標 `nonisolated` 讓非 MainActor 的測試可直接呼叫。
    nonisolated static func menuItems(for mode: SportMode) -> [MenuItem] {
        let start: MenuItem
        let settings: MenuItem
        switch mode {
        case .running:
            start    = MenuItem(id: "start", route: .runningLive(nil), title: "開始跑步", icon: "figure.run")
            settings = MenuItem(id: "settings", route: .settings, title: "跑步設定", icon: "gearshape.fill")
        case .roadCycling:
            start    = MenuItem(id: "start", route: .cyclingLive(nil), title: "開始騎乘", icon: "bicycle")
            settings = MenuItem(id: "settings", route: .cyclingSettings, title: "公路車設定", icon: "gearshape.fill")
        case .dragonBoat:
            start    = MenuItem(id: "start", route: .live(nil), title: "開始划槳", icon: "oar.2.crossed")
            settings = MenuItem(id: "settings", route: .settings, title: "跑步設定", icon: "gearshape.fill")
        }
        var result: [MenuItem] = [
            MenuItem(id: "dashboard",    route: .dashboard,    title: "首頁",         icon: "house.fill"),
            MenuItem(id: "workout",      route: .workout,      title: "課表",         icon: "list.bullet.clipboard"),
        ]
        if mode.supportsFuelingReminders {
            result.append(MenuItem(id: "fuelingPlans", route: .fuelingPlans, title: "賽事補給與水站", icon: "drop.fill"))
        }
        result.append(MenuItem(id: "records",      route: .records,      title: "訓練紀錄",     icon: "chart.bar.fill"))
        if mode.supportsTeamTracking {
            result.append(MenuItem(id: "teamTracking", route: .teamTracking, title: "隊友追蹤",     icon: "person.2.fill"))
        }
        if mode.supportsGroupRide {
            result.append(MenuItem(id: "groupRide",    route: .groupRide,    title: "約騎",         icon: "person.3.fill"))
        }
        result += [
            MenuItem(id: "coachMode",    route: .coachMode,    title: "教練模式",     icon: "megaphone.fill"),
            settings,
            start,
            MenuItem(id: "ergLive",      route: .ergLive(nil), title: "室內測功儀",   icon: "figure.rower"),
        ]
        return result
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {

                // App header with DragonBoatIcon
                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    DragonBoatIcon(size: 64, showLabel: false)
                    Text("零撞牆")
                        .font(DSFont.titleSmall)
                        .foregroundStyle(DSColor.onSurface)
                    Text("BonkFree")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.secondaryText)
                }
                .padding(.top, 64)
                .padding(.horizontal, DSSpacing.lg)
                .padding(.bottom, DSSpacing.md)

                // 運動模式切換膠囊（運動進行中鎖定）
                SportModePicker()
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.bottom, DSSpacing.md)

                DSDivider()
                    .padding(.horizontal, DSSpacing.lg)
                    .padding(.bottom, DSSpacing.xs)

                // Menu items
                ForEach(items) { item in
                    Button(action: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { menuOpen = false }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                            currentRoute = item.route
                        }
                    }) {
                        HStack(spacing: DSSpacing.sm) {
                            Image(systemName: item.icon)
                                .font(DSFont.body)
                                .frame(width: 24)
                                .foregroundStyle(isActive(item.route) ? accentColor : DSColor.secondaryText)

                            Text(item.title)
                                .font(isActive(item.route) ? DSFont.headline : DSFont.body)
                                .foregroundStyle(isActive(item.route) ? DSColor.onSurface : DSColor.secondaryText)

                            Spacer()

                            if isActive(item.route) {
                                Capsule()
                                    .fill(accentColor)
                                    .frame(width: 4, height: 20)
                            }
                        }
                        .padding(.horizontal, DSSpacing.lg)
                        .padding(.vertical, DSSpacing.sm)
                        .frame(minHeight: DSSize.minTouchTarget)
                        .background(
                            isActive(item.route)
                                ? sportSettings.sportMode.accentContainerColor
                                : Color.clear
                        )
                        .contentShape(Rectangle())
                    }
                }

                Spacer()

                Text("v1.0  ·  BonkFree")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
                    .padding(.horizontal, DSSpacing.lg)
                    .padding(.bottom, DSSpacing.xl)
            }
            .frame(width: 270)
            .background(DSColor.surface)
            .overlay(alignment: .trailing) {
                // 右緣 1px hairline：以明度與線條區分層級，不用陰影
                Rectangle()
                    .fill(DSColor.hairline)
                    .frame(width: 1)
                    .accessibilityHidden(true)
            }
            .offset(x: menuOpen ? 0 : -270)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: menuOpen)

            Spacer()
        }
        .ignoresSafeArea()
    }

    /// 側選單 accent = 當前運動模式色
    private var accentColor: Color { sportSettings.sportMode.accentColor }

    private func isActive(_ route: AppRoute) -> Bool {
        switch (currentRoute, route) {
        case (.dashboard, .dashboard): return true
        case (.workout, .workout):     return true
        case (.records, .records):     return true
        case (.live, .live):           return true
        case (.runningLive, .runningLive):   return true
        case (.fuelingPlans, .fuelingPlans): return true
        case (.settings, .settings):         return true
        case (.cyclingLive, .cyclingLive):         return true
        case (.cyclingSettings, .cyclingSettings): return true
        case (.teamTracking, .teamTracking): return true
        case (.coachMode, .coachMode):       return true
        case (.ergLive, .ergLive):           return true
        case (.groupRide, .groupRide):       return true
        default:                      return false
        }
    }
}
