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

    /// 是否為運動儀表板（龍舟 / 跑步 / 公路車 / 室內測功儀；含待機與結算 sheet）
    var isLiveDashboard: Bool {
        switch self {
        case .live, .runningLive, .cyclingLive, .ergLive: return true
        default:                                         return false
        }
    }

    /// route 變更時是否重新評估延後中的 deep link：只在離開運動儀表板時。
    /// 運動中收到的連結因停在儀表板而延後（運動中儀表板無返回鈕，離開即代表場次已結束），離開後自動開啟；
    /// 一般 route 切換（含離開約騎頁）不重評，避免使用者被強制導回約騎頁。
    static func shouldReevaluateDeepLink(old: AppRoute, new: AppRoute) -> Bool {
        old.isLiveDashboard && !new.isLiveDashboard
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
            // Deep link 會「先切公路車、再設 .groupRide」：此處 newMode == .roadCycling，.groupRide 維持不變，不會被導回首頁。
            let resolved = AppRoute.resolvedAfterModeChange(current: currentRoute, newMode: newMode)
            if resolved != currentRoute { currentRoute = resolved }
        }
        // Deep link（bonkfree://ride/CODE、bonkfree://checkin/CODE/DEVICE）。放在 AppView 而非 boatDashboardApp：
        // 導頁需要的 currentRoute / sportSettings / locationManager / groupRideController 都由 AppView 持有。
        // 冷啟動時 SwiftUI 於根畫面掛上後才遞送 URL；先存 pending，條件不允許時（運動中 / 復原提示未處理）延後。
        .onOpenURL { url in
            guard let link = GroupRideLink.parse(url: url) else { return }   // 非法 / 非約騎 URL：忽略
            MainActor.assumeIsolated { groupRideController.receiveDeepLink(link) }
            routePendingDeepLink()
        }
        // 延後中的 pending：離開運動儀表板或復原提示處理完後重新評估（冷啟動另由下方啟動 .task 評估）
        .onChange(of: currentRoute) { old, new in
            // 離開約騎 route：清掉 push 中的詳情 / 開團表單旗標與未開啟的連結（App 層持有，畫面卸下不會自動重設）
            if old == .groupRide && new != .groupRide {
                let controller = groupRideController
                MainActor.assumeIsolated { controller.leaveGroupRideRoute() }
            }
            // 只在離開運動儀表板時重評；一般切頁不重評，否則仍有 pending 時會把使用者彈回約騎頁
            if AppRoute.shouldReevaluateDeepLink(old: old, new: new) {
                routePendingDeepLink()
            }
        }
        .onChange(of: recoveryDecision) { _, _ in routePendingDeepLink() }
        // Deep link 消費（查團 → push 詳情）：掛在 AppView 而非約騎首頁 / 詳情頁。
        // 約騎首頁是 NavigationStack 根頁，push 詳情時根頁 onDisappear 會取消其 task；詳情頁切團時本身會被移除。
        // key = (token, 是否在 .groupRide)：收到新連結或進出約騎 route 才重啟 / 取消；
        // route 內 push / pop 詳情、切團（selectedRide = nil → 新團）都不影響本 task。
        // 冷啟動：進入 .groupRide 時 key 變動即消費已保存的 pending。
        .task(id: deepLinkConsumeKey) {
            guard currentRoute == .groupRide else { return }
            let controller = groupRideController
            await controller.openPendingDeepLink()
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
            // 隊友即時排名：運動模式（龍舟 → 排名停用）、排名路線、播報出口
            let fuelingPlans = fuelingStore
            MainActor.assumeIsolated {
                controller.sportModeProvider = { [weak settings] in settings?.sportMode ?? .dragonBoat }
                // 只有跑步有「選擇補給計畫」入口：取所選計畫的 GPX（可用才回）。
                // 限制：公路車目前沒有 GPX 計畫選擇入口 → nil，排名走行進方向基準。
                controller.rankingRouteProvider = { [weak settings, weak fuelingPlans] in
                    guard let settings, let fuelingPlans, settings.sportMode == .running,
                          let id = settings.running.selectedFuelingPlanID,
                          let route = fuelingPlans.plan(id: id)?.gpxRoute, route.isUsable else { return nil }
                    return route
                }
                // 送進該模式場次的 TTS 佇列（與補給 / 間歇同一優先佇列）；場次靜音時不播；龍舟不播
                controller.rankingSpeechHandler = { [weak settings, weak lm] text, priority in
                    guard let settings, let lm else { return }
                    switch settings.sportMode {
                    case .running:     lm.runningSession.speakTeamRanking(text, priority: priority)
                    case .roadCycling: lm.cyclingSession.speakTeamRanking(text, priority: priority)
                    case .dragonBoat:  break
                    }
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
            // 冷啟動：URL 可能比復原檢查早到，檢查完成後再評估一次
            routePendingDeepLink()
        }
    }

    // MARK: - Deep link 導頁

    /// 是否暫緩 deep link 導頁：停在任一運動儀表板（含待機 / 結算 sheet；室內測功儀的場次狀態在畫面內部無法得知，
    /// 一律視為忙碌）、任一場次進行中、或啟動復原檢查未完成 / 提示未處理。
    private var deepLinkBusy: Bool {
        let lm = dataStore.locationManager
        return isLive || lm.isRiding || lm.runningSession.isActive || lm.cyclingSession.isActive
            || !didCheckRecovery || recoveryDecision != .none
    }

    /// Deep link 消費 task 的 key：token 變（新連結）或進出 .groupRide route 時重啟
    private var deepLinkConsumeKey: GroupRideDeepLinkConsumeKey {
        let controller = groupRideController
        let token = MainActor.assumeIsolated { controller.deepLinkToken }
        return GroupRideDeepLinkConsumeKey(token: token, isOnGroupRide: currentRoute == .groupRide)
    }

    /// 依 pending deep link 切模式 / 導到約騎頁（查團與 push 詳情由上方 .task(id: deepLinkConsumeKey) 消費 pending 時處理）
    private func routePendingDeepLink() {
        let controller = groupRideController
        let link = MainActor.assumeIsolated { controller.pendingDeepLink }
        switch GroupRideDeepLinkRouter.action(for: link, currentMode: sportSettings.sportMode, isBusy: deepLinkBusy) {
        case .ignore, .wait:
            return
        case .openGroupRide(let switchToRoadCycling):
            if switchToRoadCycling {
                // 沿用既有鎖定規則（運動中不可切模式）；被拒絕則保持 pending 等下次評估
                let lm = dataStore.locationManager
                let sessionActive = lm.isRiding || lm.runningSession.isActive || lm.cyclingSession.isActive
                guard sportSettings.select(.roadCycling, isSessionActive: sessionActive) else { return }
            }
            if menuOpen { withAnimation { menuOpen = false } }
            if currentRoute != .groupRide { currentRoute = .groupRide }
        }
    }

    // MARK: - 約騎 → 隊友追蹤

    /// 約騎出發後加入隊友追蹤：只接線既有 TeamTrackingController.joinTeam(code:)，不複製追蹤邏輯。
    /// 車隊由約騎建在固定內建專案；隊友追蹤啟動時已清除自訂覆寫，正常即為內建伺服器。
    /// 若連到其他伺服器（設定檔 / 開發者入口），不加入（該伺服器上沒有這個車隊），只切頁並提示。
    /// 已在其他車隊時不自動離隊（可能正在共享位置），切頁並提示先離開。
    private func joinTrackingTeam(code: String) {
        let tc = teamTrackingController
        let plan = MainActor.assumeIsolated {
            GroupRideTrackingJoinPlan.decide(targetCode: code, currentTeamCode: tc.teamCode,
                                             trackingServer: tc.config?.url,
                                             builtInServer: TeamSupabaseConfig.builtIn?.url)
        }
        switch plan {
        case .invalidCode:
            return
        case .alreadyInTeam:
            currentRoute = .teamTracking
        case .inOtherTeam(let current):
            MainActor.assumeIsolated {
                tc.statusMessage = "你目前在車隊 \(current)：請先離開，再輸入約騎車隊 \(code) 加入"
            }
            currentRoute = .teamTracking
        case .serverMismatch:
            MainActor.assumeIsolated {
                tc.statusMessage = "隊友追蹤目前連到非內建伺服器，無法加入約騎車隊 \(code)；請恢復內建伺服器後再加入"
            }
            currentRoute = .teamTracking
        case .join(let target):
            currentRoute = .teamTracking
            Task { @MainActor in await tc.joinTeam(code: target) }
        }
    }

    private var isLive: Bool { currentRoute.isLiveDashboard }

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
            GroupRideView(controller: groupRideController, onJoinTracking: { code in joinTrackingTeam(code: code) })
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
