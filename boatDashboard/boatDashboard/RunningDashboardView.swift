import SwiftUI

// MARK: - Running Dashboard (.runningLive)

/// 跑步儀表板：待機（選擇補給計畫、感測器狀態）與運動中（大字配速 / 校正後距離 / 心率 / 計時 /
/// 下一水站倒數 / 里程牌校正 / 8 秒 Undo / 暫停 / 結束）。
struct RunningDashboardView: View {
    @EnvironmentObject var dataStore: DataStore
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var session: RunningSessionController
    @EnvironmentObject var sportSettings: SportSettingsStore
    @EnvironmentObject var fuelingStore: FuelingPlanStore
    @Binding var currentRoute: AppRoute
    /// 從課表清單帶入的課表（待機可移除的副本）；只在「開始跑步」時傳給控制器。
    /// 已有進行中場次或走復原流程時不套用（不覆寫進行中 / 復原場次的課表狀態）。
    /// 待機時可移除，移除後即為自由跑；場次進行中不顯示待機卡，無法移除。
    @State private var workoutPlan: WorkoutPlan?

    init(currentRoute: Binding<AppRoute>, workoutPlan: WorkoutPlan? = nil) {
        self._currentRoute = currentRoute
        self._workoutPlan  = State(initialValue: workoutPlan)
    }

    @State private var showHRPicker = false
    @State private var showEndDialog = false
    @State private var showSavedSheet = false
    @State private var saveFailed = false
    @State private var recoveryDecision: CheckpointRecoveryDecision = .none

    // 校正
    @State private var pendingConfirmation: PendingCalibration?
    @State private var rejectedDelta: Double?
    @State private var showCustomKm = false

    struct PendingCalibration: Identifiable {
        let id = UUID()
        let targetKm: Int
        let deltaMeters: Double
        let entry: CalibrationEntry
        let distanceBefore: Double
        /// 經過里程牌當下的快照：確認時以此計算修正量，對話框開著期間前進的距離不會被吃掉
        let reference: RunningSessionController.CalibrationReference?
    }

    private var selectedPlan: FuelingPlan? {
        sportSettings.running.selectedFuelingPlanID.flatMap { fuelingStore.plan(id: $0) }
    }

    /// 本畫面 accent = 跑步模式色
    private let accent = SportMode.running.accent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .bottom) {
            DSColor.background.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                if session.isActive {
                    activeContent
                } else {
                    standbyContent
                }
            }

            if session.isActive, session.undoExpiresAt != nil {
                CalibrationUndoBar(session: session)
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.bottom, 110)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: session.undoExpiresAt)
        .sheet(isPresented: $showHRPicker) {
            HeartRateDevicePickerView(hrManager: locationManager.hrManager)
        }
        .sheet(isPresented: $showCustomKm) {
            CustomKmCalibrationSheet(session: session) { result, km, reference in
                handleCalibrationResult(result, entry: .customKm, targetKm: km, reference: reference)
            }
        }
        .sheet(isPresented: $showSavedSheet) {
            RideSavedSheet(onDismiss: { showSavedSheet = false; currentRoute = .records })
        }
        .confirmationDialog("結束跑步？", isPresented: $showEndDialog, titleVisibility: .visible) {
            Button("結束並儲存") { finishAndSave() }
            Button("放棄此紀錄", role: .destructive) { locationManager.discardRun() }
            Button("取消", role: .cancel) {}
        }
        .alert(item: $pendingConfirmation) { pending in
            Alert(
                title: Text("確認大幅校正"),
                message: Text(confirmationMessage(pending)),
                primaryButton: .cancel(Text("取消")),
                secondaryButton: .destructive(Text("確認大幅校正")) {
                    let r = session.calibrate(targetKm: pending.targetKm, entry: pending.entry,
                                              confirmed: true, now: Date(), reference: pending.reference)
                    handleCalibrationResult(r, entry: pending.entry, targetKm: pending.targetKm,
                                            reference: pending.reference)
                }
            )
        }
        .alert("修正量過大", isPresented: Binding(get: { rejectedDelta != nil },
                                              set: { if !$0 { rejectedDelta = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text("修正量 \(RunFormat.signedMeters(rejectedDelta ?? 0)) 超過 1500 m，疑似誤點。如確定需要，請改用「自訂 km」並二次輸入確認。")
        }
        .alert("儲存失敗", isPresented: $saveFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("本次紀錄已保留，下次啟動 App 時可選擇補存或放棄。")
        }
        .checkpointRecoveryPrompt($recoveryDecision)
        // 置於所有 sheet / alert 之後：sheet 內容（如 RideSavedSheet）才會繼承模式色
        .dsAccent(.running)
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: DSSpacing.xs) {
            if !session.isActive {
                Button {
                    currentRoute = .dashboard
                } label: {
                    topBarIcon("chevron.left", color: DSColor.onSurface)
                }
            }
            Text(session.isPaused ? "跑步（已暫停）" : "跑步")
                .font(DSFont.headline)
                .foregroundStyle(session.isPaused ? DSColor.warning : DSColor.onSurface)
            Spacer()
            Button { showHRPicker = true } label: {
                // 心率圖示：已連線用 danger 紅（心率語意色相），未連線為次要色
                topBarIcon("heart.fill",
                           color: locationManager.heartRateSource == .none ? DSColor.secondaryText : DSColor.danger)
            }
            Button { session.isMuted.toggle() } label: {
                topBarIcon(session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           color: session.isMuted ? DSColor.secondaryText : DSColor.onSurface)
            }
        }
        .padding(.horizontal, DSSpacing.md)
        .padding(.top, DSSpacing.xs)
        .padding(.bottom, DSSpacing.xxs)
    }

    /// 頂列圓形圖示按鈕（44pt 觸控目標、surfaceMuted 底）
    private func topBarIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.title3.bold())
            .foregroundStyle(color)
            .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
            .background(Circle().fill(DSColor.surfaceMuted))
            .contentShape(Circle())
    }

    /// 狀態橫幅底色：比照 DSTag 疊色透明度（淺色 7% / 深色 15%），確保文字對比
    private func statusFill(_ color: Color) -> Color {
        color.opacity(colorScheme == .dark ? DSTag.darkFillOpacity : DSTag.lightFillOpacity)
    }

    /// 狀態底：先填 surface 再疊 statusFill（疊色對比僅在 surface 上驗證，不可直接疊 background）
    private func statusBackground(_ color: Color, radius: CGFloat = DSRadius.sm) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return ZStack {
            shape.fill(DSColor.surface)
            shape.fill(statusFill(color))
        }
    }

    /// 卡片內「標籤 — 值」列
    private func infoRow(_ title: String, value: String, valueColor: Color = DSColor.onSurface) -> some View {
        HStack {
            Text(title).foregroundStyle(DSColor.secondaryText)
            Spacer()
            Text(value).foregroundStyle(valueColor).monospacedDigit()
        }
    }

    /// 卡片標題（模式色小標）
    private func cardTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(DSFont.label).foregroundStyle(accent.color)
    }

    /// 卡片內文字連結按鈕（模式色、44pt 觸控高度）
    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DSFont.label).foregroundStyle(accent.color)
                .frame(minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
        }
    }

    // MARK: - Standby

    private var standbyContent: some View {
        ScrollView {
            VStack(spacing: DSSpacing.md) {
                if let plan = workoutPlan {
                    WorkoutPlanStandbyCard(plan: plan, dashboardMode: .running) {
                        // 只在待機（無進行中場次）可移除
                        if !session.isActive { workoutPlan = nil }
                    }
                }

                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    cardTitle("補給計畫", systemImage: "drop.fill")
                    Picker("補給計畫", selection: $sportSettings.running.selectedFuelingPlanID) {
                        Text("不使用補給計畫").tag(UUID?.none)
                        ForEach(fuelingStore.plans) { plan in
                            Text(plan.name).tag(UUID?.some(plan.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(DSColor.onSurface)

                    if let plan = selectedPlan {
                        ForEach(plan.sortedStations) { station in
                            AidStationRow(station: station)
                        }
                        if plan.stations.isEmpty {
                            Text("此計畫尚未設定水站").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        }
                        Text("預告距離 \(plan.preAlertMeters) m · 水站公里數請依大會公告核對")
                            .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                    } else if fuelingStore.plans.isEmpty {
                        linkButton("前往建立補給計畫") { currentRoute = .fuelingPlans }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .bonkCard()

                standbyFinishTargetCard

                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    cardTitle("感測器與警報", systemImage: "sensor.fill")
                    infoRow("心率來源", value: heartRateSourceLabel)
                    infoRow("高心率門檻", value: "\(sportSettings.running.highHRThresholdBpm) bpm",
                            valueColor: DSColor.danger)
                    infoRow("每公里報時", value: sportSettings.running.kmSplitAnnouncementEnabled ? "開" : "關")
                    if sportSettings.running.routeCorrectionEnabled {
                        // 與 startRun() 傳給控制器的同一份計畫判斷：無路線時本場主距離走 GPS
                        let hasRoute = selectedPlan?.hasUsableGPXRoute ?? false
                        infoRow("路線校正",
                                value: hasRoute ? "開（計畫含 GPX 路線）" : "開，但計畫無 GPX 路線",
                                valueColor: hasRoute ? DSColor.success : DSColor.warning)
                        if !hasRoute {
                            Text("本場將以 GPS 計算距離；請選用已匯入 GPX 路線的補給計畫")
                                .font(DSFont.caption).foregroundStyle(DSColor.warning)
                        }
                    }
                    linkButton("調整跑步設定") { currentRoute = .settings }
                }
                .font(DSFont.bodySmall)
                .frame(maxWidth: .infinity, alignment: .leading)
                .bonkCard()

                Button(action: startRun) {
                    Label("開始跑步", systemImage: "play.fill")
                }
                .buttonStyle(PrimaryPillButtonStyle(mode: .running))
                .padding(.top, DSSpacing.xs)
            }
            .padding(DSSpacing.md)
        }
    }

    /// 開跑前確認完賽目標：與 `startRun()` 傳給控制器的計畫 / 偏好設定同一來源，結果一致
    private var standbyFinishTargetCard: some View {
        let target = FinishTimeTarget.resolve(planOfficialDistanceMeters: selectedPlan?.officialDistanceMeters,
                                              preferences: sportSettings.running)
        return VStack(alignment: .leading, spacing: DSSpacing.xs) {
            cardTitle("完賽目標", systemImage: "flag.checkered")
            infoRow("目標時間", value: RunFormat.hms(target.timeSec))
            infoRow("目標距離", value: "\(RunFormat.km(target.distanceMeters)) km")
            Text(target.distanceSource == .fuelingPlan
                 ? "距離來自補給計畫公告距離（覆蓋設定值）"
                 : "距離來自跑步設定（選用有公告距離的補給計畫時以計畫為準）")
                .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
        }
        .font(DSFont.bodySmall)
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard()
    }

    private var heartRateSourceLabel: String {
        switch locationManager.heartRateSource {
        case .ble:        return "BLE 心率帶（\(locationManager.heartRate) bpm）"
        case .appleWatch: return "Apple Watch（\(locationManager.heartRate) bpm）"
        case .none:       return "未連線"
        }
    }

    // MARK: - Active

    private var activeContent: some View {
        ScrollView {
            VStack(spacing: DSSpacing.sm) {
                if session.gpsGapNoticePending {
                    HStack {
                        Label(DistancePipeline.gpsGapNoticeText, systemImage: "location.slash.fill")
                            .font(DSFont.label).foregroundStyle(DSColor.warning)
                            .padding(.vertical, DSSpacing.xs)
                        Spacer()
                        Button { session.acknowledgeGpsGapNotice() } label: {
                            Image(systemName: "xmark")
                                .foregroundStyle(DSColor.warning)
                                .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                    }
                    .padding(.leading, DSSpacing.sm)
                    .background(statusBackground(DSColor.warning))
                    .overlay(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous)
                        .strokeBorder(DSColor.warning, lineWidth: 1))
                }

                routeCorrectionBanner

                if let progress = session.workoutProgress {
                    WorkoutProgressView(progress: progress,
                                        isSessionActive: session.isActive,
                                        onSkip: { session.skipWorkoutSegment(now: Date()) },
                                        onEndEarly: { session.endWorkoutEarly(now: Date()) })
                }

                // 計時
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    MetricTile(label: "移動時間",
                               value: RunFormat.duration(session.movingDurationSec),
                               size: .compact,
                               showsBackground: false)
                    MetricTile(label: "總經過",
                               value: RunFormat.duration(session.elapsedDurationSec),
                               accent: DSColor.secondaryText,
                               size: .compact,
                               showsBackground: false,
                               alignment: .trailing)
                }
                .bonkCard()

                // 配速（hero：模式色，滿寬；平均配速置於下方）
                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    MetricTile(label: "即時配速",
                               value: RunFormat.pace(session.currentPaceSecPerKm),
                               unit: "/km",
                               accent: accent.color,
                               size: .hero,
                               showsBackground: false)
                    DSDivider()
                    MetricTile(label: "平均配速",
                               value: RunFormat.pace(session.averagePaceSecPerKm),
                               size: .compact,
                               showsBackground: false)
                }
                .bonkCard(radius: DSRadius.lg)

                // 距離 + 心率
                HStack(spacing: DSSpacing.sm) {
                    MetricTile(label: session.routeCorrectionStatus == .locked ? "距離（路線校正）" : "距離（校正後）",
                               value: RunFormat.km(session.effectiveDistanceMeters),
                               unit: "km",
                               size: .large,
                               showsBackground: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .bonkCard()

                    heartRateCell
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onTapGesture { showHRPicker = true }
                }
                .fixedSize(horizontal: false, vertical: true)

                finishEstimateCard

                nextStationBar

                calibrationButtons

                controlButtons
                    .padding(.top, DSSpacing.xxs)

                Spacer(minLength: 120)
            }
            .padding(.horizontal, DSSpacing.md)
        }
    }

    /// 路線校正狀態列（.off 不顯示）。只用一行小字，避免擠壓大字配速 / 距離
    @ViewBuilder
    private var routeCorrectionBanner: some View {
        if let info = routeCorrectionBannerInfo {
            HStack(spacing: DSSpacing.xxs) {
                Image(systemName: info.icon)
                Text(info.text).lineLimit(2)
                Spacer(minLength: 0)
            }
            .font(DSFont.label)
            .foregroundStyle(info.color)
            .padding(.horizontal, DSSpacing.sm)
            .padding(.vertical, DSSpacing.xs)
            .background(statusBackground(info.color))
        }
    }

    private var routeCorrectionBannerInfo: (text: String, icon: String, color: Color)? {
        switch session.routeCorrectionStatus {
        case .off:                return nil
        case .locked:             return ("路線校正中", "map.fill", DSColor.success)
        case .searching:          return ("搜尋路線中，目前以 GPS 計算", "location.magnifyingglass", DSColor.secondaryText)
        case .fallback:           return ("已偏離路線，距離改用 GPS", "exclamationmark.triangle.fill", DSColor.warning)
        case .unavailableNoRoute: return ("路線校正已開啟但計畫無 GPX 路線，本場以 GPS 計算",
                                          "exclamationmark.triangle.fill", DSColor.warning)
        }
    }

    private var heartRateCell: some View {
        // 與警報同一判斷：斷線後殘留的舊值顯示為 "--"（控制器每秒 Published 更新會帶動重算）
        let bpm = locationManager.validHeartRate() ?? 0
        let over = bpm > session.highHRThresholdBpm
        let valueColor: Color = bpm > 0
            ? (over ? DSColor.danger : DSColor.heartRateZone(HRZone.zone(for: bpm)))
            : DSColor.tertiaryText
        let shape = RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
        return VStack(spacing: DSSpacing.xxs) {
            HStack(spacing: DSSpacing.xxs) {
                Text("心率").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                if session.cadenceLockSuspected {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(DSFont.caption).foregroundStyle(DSColor.warning)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(bpm > 0 ? "\(bpm)" : "--")
                    .font(DSFont.display)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text("bpm").font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
            }
            Group {
                if session.cadenceLockSuspected {
                    Text("疑似步頻鎖定，請檢查心率帶配戴")
                        .foregroundStyle(DSColor.warning)
                } else {
                    Text("門檻 \(session.highHRThresholdBpm)")
                        .foregroundStyle(DSColor.secondaryText)
                }
            }
            .font(DSFont.caption)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
        }
        .padding(DSSpacing.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 持續高心率：surface 底疊危險色淡底 + 危險色外框；平時為一般卡片
        .background {
            ZStack {
                shape.fill(DSColor.surface)
                if session.isHighHeartRateSustained {
                    shape.fill(statusFill(DSColor.danger))
                }
            }
        }
        .overlay(shape.strokeBorder(session.isHighHeartRateSustained ? DSColor.danger : DSColor.hairline,
                                    lineWidth: session.isHighHeartRateSustained ? 2 : 1))
    }

    /// 預估完賽卡：不可用（含暫停）時顯示「計算中」，不顯示任何推估數字
    private var finishEstimateCard: some View {
        let prediction = session.finishEstimate.prediction
        let deltaColor: Color = {
            guard let d = prediction?.deltaSec, d.isFinite, abs(d) >= 0.5 else { return DSColor.onSurface }
            return d > 0 ? DSColor.danger : DSColor.success
        }()
        return HStack(alignment: .center, spacing: DSSpacing.sm) {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(prediction?.hasReachedTarget == true ? "完賽時間" : "預估完賽")
                    .font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(prediction.map { RunFormat.hms($0.predictedFinishSec) } ?? "計算中")
                    .font(prediction == nil ? DSFont.titleSmall : DSFont.displayScaled)
                    .foregroundStyle(prediction == nil ? DSColor.tertiaryText : DSColor.onSurface)
                    .monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
                Text(prediction.map { FinishTimeEstimator.deltaDescription($0.deltaSec) } ?? "--")
                    .font(DSFont.headline)
                    .foregroundStyle(prediction == nil ? DSColor.tertiaryText : deltaColor)
                    .monospacedDigit()
                if let target = session.finishTarget {
                    Text("目標 \(RunFormat.hms(target.timeSec)) · \(RunFormat.km(target.distanceMeters)) km")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        .monospacedDigit()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .bonkCard()
    }

    @ViewBuilder
    private var nextStationBar: some View {
        if let next = session.nextStation {
            // 進站 = success；預告 = 模式色；其餘 = 一般邊框
            let highlight: Color = {
                switch next.status {
                case .arriving:   return DSColor.success
                case .preAlerted: return accent.color
                default:          return DSColor.border
                }
            }()
            let shape = RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
            HStack(spacing: DSSpacing.sm) {
                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    Text(next.status == .arriving ? "即將進站" : "下一水站")
                        .font(DSFont.label)
                        .foregroundStyle(next.status == .pending ? DSColor.secondaryText : highlight)
                    Text(next.station.name).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                    FuelingActionIcons(actions: next.station.actions, size: 18)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
                    HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                        Text("\(Int(max(0, next.remainMeters).rounded()))")
                            .font(DSFont.display)
                            .foregroundStyle(next.status == .pending ? DSColor.onSurface : highlight)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                        Text("m").font(DSFont.unit).foregroundStyle(DSColor.secondaryText)
                    }
                    Text(next.etaSec.map { "約 \(RunFormat.duration($0)) 後抵達" } ?? "預估時間 --")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            .padding(DSSpacing.md)
            .background(shape.fill(DSColor.surface))
            .overlay(shape.strokeBorder(highlight, lineWidth: 2))
        } else if session.fuelingPlan != nil {
            Text("所有水站已通過")
                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                .frame(maxWidth: .infinity)
                .bonkCard(padding: DSSpacing.sm)
        } else {
            Text("未使用補給計畫")
                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                .frame(maxWidth: .infinity)
                .bonkCard(padding: DSSpacing.sm)
        }
    }

    /// 里程牌校正按鈕最小高度（原固定 58pt，改為下限）
    private static let calibrationButtonMinHeight: CGFloat = 58

    @ViewBuilder
    private var calibrationButtons: some View {
        if let t = session.calibrationTargets {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text("經過里程牌時對齊").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                HStack(spacing: DSSpacing.xs) {
                    calibrationButton(km: t.nearestKm, delta: t.nearestDeltaMeters, primary: true)
                    if let otherKm = t.otherKm, let otherDelta = t.otherDeltaMeters {
                        calibrationButton(km: otherKm, delta: otherDelta, primary: false)
                    }
                    Button { showCustomKm = true } label: {
                        Text("自訂 km")
                            .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .padding(.vertical, DSSpacing.xs)
                            .frame(minHeight: Self.calibrationButtonMinHeight, maxHeight: .infinity)
                            .padding(.horizontal, DSSpacing.sm)
                            .background(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous)
                                .fill(DSColor.surfaceMuted))
                    }
                }
                // 各按鈕最小 58pt；大字級時依內容撐高（fixedSize 讓同列按鈕等高），避免固定高度裁切
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func calibrationButton(km: Int, delta: Double, primary: Bool) -> some View {
        Button {
            let now = Date()
            let reference = session.calibrationReference(now: now)
            let r = session.calibrate(targetKm: km, entry: .quickButton, confirmed: false, now: now,
                                      reference: reference)
            handleCalibrationResult(r, entry: .quickButton, targetKm: km, reference: reference)
        } label: {
            VStack(spacing: DSSpacing.xxs / 2) {
                Text("對齊 \(km) km").font(primary ? DSFont.headline : DSFont.bodySmall.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(RunFormat.signedMeters(delta)).font(DSFont.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(primary ? accent.onColor : DSColor.onSurface)
            .padding(.vertical, DSSpacing.xs)
            .padding(.horizontal, DSSpacing.xxs)
            .frame(maxWidth: .infinity, minHeight: Self.calibrationButtonMinHeight, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous)
                .fill(primary ? accent.color : DSColor.surfaceMuted))
        }
    }

    /// 暫停 / 繼續為本畫面唯一主按鈕（模式色）；結束為危險色外框次按鈕（另有確認對話框）
    private var controlButtons: some View {
        HStack(spacing: DSSpacing.sm) {
            Button {
                session.isPaused ? locationManager.resumeRunAfterPause() : locationManager.pauseRun()
            } label: {
                Label(session.isPaused ? "繼續" : "暫停",
                      systemImage: session.isPaused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(mode: .running))
            Button { showEndDialog = true } label: {
                Label("結束", systemImage: "stop.fill")
            }
            .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger))
        }
    }

    // MARK: - Actions

    private func startRun() {
        // 開始前檢查是否有未處理的 checkpoint，避免覆寫
        let decision = SessionCheckpointStore().recoveryDecision()
        guard decision == .none else {
            recoveryDecision = decision
            return
        }
        var plan = selectedPlan
        if plan == nil, sportSettings.running.selectedFuelingPlanID != nil {
            // 選用的計畫已被刪除
            sportSettings.running.selectedFuelingPlanID = nil
            plan = nil
        }
        // 開跑前補算並快照輸出甜蜜點推估（場次進行中不變）
        let estimate = dataStore.sweetSpotEstimate(for: .running)
        // 課表只在新場次套用；模式不符的課表由控制器忽略
        if !locationManager.startRun(plan: plan, preferences: sportSettings.running,
                                     workoutPlan: workoutPlan,
                                     sweetSpotEstimate: estimate) {
            // 檢查後到啟動前出現 checkpoint（或已有進行中場次）：改走復原提示，不覆寫
            let latest = SessionCheckpointStore().recoveryDecision()
            if latest != .none { recoveryDecision = latest }
        }
    }

    private func finishAndSave() {
        // finishRun 防重入：控制器已結束時回傳 nil
        guard let result = locationManager.finishRun() else { return }
        let ok = dataStore.saveRunningActivity(points: result.points, summary: result.summary)
        if ok {
            session.clearCheckpoint()
            showSavedSheet = true
        } else {
            saveFailed = true
        }
    }

    private func handleCalibrationResult(_ result: CalibrationResult, entry: CalibrationEntry, targetKm: Int,
                                         reference: RunningSessionController.CalibrationReference?) {
        switch result {
        case .applied, .invalidTarget, .invalidDistance:
            break
        case let .requiresConfirmation(delta, _):
            pendingConfirmation = PendingCalibration(targetKm: targetKm, deltaMeters: delta, entry: entry,
                                                     distanceBefore: reference?.effectiveDistanceMeters
                                                         ?? session.effectiveDistanceMeters,
                                                     reference: reference)
        case let .rejected(delta):
            rejectedDelta = delta
        }
    }

    private func confirmationMessage(_ p: PendingCalibration) -> String {
        let direction = p.deltaMeters < 0 ? "回調" : "增加"
        return "目前顯示 \(RunFormat.km(p.distanceBefore)) km，確定對齊 \(p.targetKm) km（\(direction) \(RunFormat.signedMeters(p.deltaMeters))）？"
    }
}

// MARK: - Undo Bar

struct CalibrationUndoBar: View {
    @ObservedObject var session: RunningSessionController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let remain = session.undoRemainingSec(now: context.date)
            HStack(spacing: DSSpacing.xs) {
                Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(accent.color)
                Text("已校正距離").font(DSFont.bodySmall).foregroundStyle(DSColor.onSurface)
                Spacer()
                Button {
                    session.undoCalibration(now: Date())
                } label: {
                    Text("復原校正（\(Int(ceil(remain)))）")
                        .monospacedDigit()
                }
                .buttonStyle(PrimaryPillButtonStyle(mode: .running,
                                                    fullWidth: false,
                                                    height: DSSize.pillButtonHeightCompact))
                .disabled(remain <= 0)
            }
            // 浮動控制層：以 surfaceElevated + hairline 區分層級，不用重陰影
            .bonkCard(padding: DSSpacing.sm, radius: DSRadius.lg, level: .elevated)
        }
    }

    /// 校正復原列只出現在跑步畫面，accent 固定為跑步模式色
    private var accent: DSAccent { SportMode.running.accent }
}

// MARK: - Custom Km Sheet

/// [自訂 km]：任選整數公里。350–1500m 需確認對話框；> 1500m 需二次輸入相同公里數才可套用。
struct CustomKmCalibrationSheet: View {
    @ObservedObject var session: RunningSessionController
    let onResult: (CalibrationResult, Int, RunningSessionController.CalibrationReference?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targetKm: Int = 1
    @State private var confirmText = ""
    /// 開啟表單（= 經過里程牌）當下的距離快照；選公里數期間前進的距離不計入修正量
    @State private var reference: RunningSessionController.CalibrationReference?

    private var preview: (delta: Double, risk: CalibrationRisk)? {
        session.calibrationPreview(targetKm: targetKm, reference: reference, now: Date())
    }

    private var isBlocked: Bool { preview?.risk == .blocked }

    private var canApply: Bool {
        guard preview != nil else { return false }
        if isBlocked { return Int(confirmText.trimmingCharacters(in: .whitespaces)) == targetKm }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("目前距離")
                        Spacer()
                        Text("\(RunFormat.km(session.effectiveDistanceMeters)) km")
                            .foregroundStyle(DSColor.onSurface).monospacedDigit()
                    }
                    Stepper(value: $targetKm, in: 1...DistanceCalibrator.maxTargetKm) {
                        HStack {
                            Text("對齊里程牌")
                            Spacer()
                            Text("\(targetKm) km").foregroundStyle(SportMode.running.accentColor).monospacedDigit()
                        }
                    }
                    if let p = preview {
                        HStack {
                            Text("修正量")
                            Spacer()
                            Text(RunFormat.signedMeters(p.delta))
                                .foregroundStyle(p.risk == .normal ? DSColor.onSurface : DSColor.danger)
                                .monospacedDigit()
                        }
                    }
                } footer: {
                    switch preview?.risk {
                    case .needsConfirmation?: Text("修正量超過 350 m，套用前需再次確認。")
                    case .blocked?:           Text("修正量超過 1500 m，疑似誤點；請在下方再次輸入目標公里數以確認。")
                    default:                  Text("修正量在 ±350 m 內，將立即套用並提供 8 秒復原。")
                    }
                }

                if isBlocked {
                    Section("二次確認") {
                        TextField("再次輸入目標公里數", text: $confirmText)
                            .keyboardType(.numberPad)
                    }
                }
            }
            .navigationTitle("自訂 km")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("套用") {
                        // > 1500m：二次輸入即為確認；350–1500m：交由確認對話框
                        let ref = reference
                        let r = session.calibrate(targetKm: targetKm, entry: .customKm,
                                                  confirmed: isBlocked, now: Date(), reference: ref)
                        dismiss()
                        // 等 sheet 收起後再彈確認對話框
                        let km = targetKm
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onResult(r, km, ref) }
                    }
                    .disabled(!canApply)
                }
            }
            .tint(SportMode.running.accentColor)
            .onAppear {
                let now = Date()
                reference = session.calibrationReference(now: now)
                targetKm = DistanceCalibrator.suggestedCustomKm(
                    effectiveDistance: reference?.effectiveDistanceMeters ?? session.effectiveDistanceMeters)
            }
        }
        .preferredColorScheme(.dark)
    }
}
