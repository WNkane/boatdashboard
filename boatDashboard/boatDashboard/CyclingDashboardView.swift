import SwiftUI

// MARK: - Power Zone Style

extension PowerZone {
    /// 功率區間色（Coggan 7 區，固定色相）。設計系統尚無功率區間 token，且本色組亦被
    /// 課表進度等其他畫面使用，本階段保留系統色不變。
    var color: Color {
        switch self {
        case .z1: return Color(white: 0.6)
        case .z2: return .blue
        case .z3: return .green
        case .z4: return .yellow
        case .z5: return .orange
        case .z6: return .red
        case .z7: return .purple
        }
    }
}

enum CyclingFormat {
    static func watts(_ w: Double?) -> String {
        guard let w, w.isFinite else { return "--" }
        return "\(Int(w.rounded()))"
    }

    static func percent(_ p: Double?) -> String {
        guard let p, p.isFinite else { return "--" }
        return "\(Int(p.rounded()))%"
    }

    static func intensity(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "--" }
        return String(format: "%.2f", v)
    }

    static func tss(_ v: Double?) -> String {
        guard let v, v.isFinite else { return "--" }
        return String(format: "%.0f", v)
    }

    /// nil = GPS 速度不可用 / 過期（顯示 `--`）。非 Optional 呼叫端可直接傳入（隱式提升）。
    static func speed(_ kmh: Double?) -> String {
        guard let kmh, kmh.isFinite, kmh >= 0 else { return "--" }
        return String(format: "%.1f", kmh)
    }
}

// MARK: - Cycling Dashboard (.cyclingLive)

/// 公路車儀表板：待機（感測器 / 零點校準 / 設定摘要）與騎乘中
/// （3 秒功率 W / %FTP / 區間、踏頻、心率、速度 / 距離、NP / IF / TSS、補給倒數、暫停 / 結束）。
struct CyclingDashboardView: View {
    @EnvironmentObject var dataStore: DataStore
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var session: CyclingSessionController
    @EnvironmentObject var sportSettings: SportSettingsStore
    @Binding var currentRoute: AppRoute
    /// 從課表清單帶入的課表（待機可移除的副本）；只在「開始騎乘」時傳給控制器。
    /// 已有進行中場次或走 checkpoint 復原流程時不套用（不覆寫進行中 / 復原場次的課表狀態）。
    /// 待機時可移除，移除後即為自由騎；場次進行中不顯示待機卡，無法移除。
    @State private var workoutPlan: WorkoutPlan?

    @State private var showHRPicker = false
    @State private var showCadencePicker = false
    @State private var showPowerPicker = false
    @State private var showCalibration = false
    @State private var showEndDialog = false
    @State private var showSavedSheet = false
    /// 臨時車表模式（fullScreenCover；不重建場次，只讀控制器狀態）
    @State private var showComputer = false
    /// 車表內選擇的結束動作：cover 收起後（onDismiss）才執行，避免在 cover 上疊加儲存結果 sheet / alert
    @State private var computerExitAction: CyclingComputerExitAction?
    @State private var pendingSave: PendingSave?
    @State private var recovery: CyclingRecovery?
    /// 「繼續記錄」復原失敗（checkpoint 保留）
    @State private var resumeFailed = false

    init(currentRoute: Binding<AppRoute>, workoutPlan: WorkoutPlan? = nil) {
        self._currentRoute = currentRoute
        self._workoutPlan  = State(initialValue: workoutPlan)
    }

    /// 儲存失敗時保留結果供重試。checkpoint 會保留到儲存成功或使用者放棄為止。
    struct PendingSave: Identifiable {
        let id = UUID()
        let points: [PendingDataPoint]
        let summary: CyclingSessionSummary
    }

    /// 未處理的公路車 checkpoint（上一場未儲存 / 未放棄）
    struct CyclingRecovery: Identifiable {
        let id = UUID()
        /// nil = 資料存在但無法讀取
        let checkpoint: CyclingSessionCheckpoint?
    }

    /// 本畫面 accent = 公路車模式色
    private let accent = SportMode.roadCycling.accent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            DSColor.background.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                if session.isActive {
                    activeContent
                } else {
                    standbyContent
                }
            }
        }
        .sheet(isPresented: $showHRPicker) {
            HeartRateDevicePickerView(hrManager: locationManager.hrManager)
        }
        .sheet(isPresented: $showCadencePicker) {
            CadenceDevicePickerView(cadenceManager: locationManager.cadenceManager)
        }
        .sheet(isPresented: $showPowerPicker) {
            PowerMeterPickerView(powerManager: locationManager.powerManager)
        }
        .sheet(isPresented: $showCalibration) {
            PowerCalibrationSheet(powerManager: locationManager.powerManager)
        }
        .sheet(isPresented: $showSavedSheet) {
            RideSavedSheet(onDismiss: { showSavedSheet = false; currentRoute = .records })
        }
        .confirmationDialog("結束騎乘？", isPresented: $showEndDialog, titleVisibility: .visible) {
            Button("結束並儲存") { finishAndSave() }
            Button("放棄此紀錄", role: .destructive) { locationManager.discardCycling() }
            Button("取消", role: .cancel) {}
        }
        .alert(item: $pendingSave) { pending in
            Alert(title: Text("儲存失敗"),
                  message: Text("紀錄尚未寫入。放棄後將無法復原。"),
                  primaryButton: .default(Text("重試")) { retrySave(pending) },
                  secondaryButton: .destructive(Text("放棄")) { session.clearCheckpoint() })
        }
        .background(
            // 與儲存失敗提示分開掛載，避免同一 view 上兩個 alert 互相吞掉
            Color.clear.alert(item: $recovery) { item in
                recoveryAlert(item)
            }
        )
        .overlay(
            // 復原失敗提示：獨立掛載；checkpoint 保留，可重試或放棄
            Color.clear
                .allowsHitTesting(false)
                .alert("無法繼續上次的騎乘", isPresented: $resumeFailed) {
                    Button("重試") { retryResume() }
                    Button("放棄紀錄", role: .destructive) { CyclingCheckpointStore().clear() }
                    Button("稍後", role: .cancel) {}
                } message: {
                    Text("目前可能有其他運動場次進行中。上次的騎乘紀錄仍保留，可稍後重試或放棄。")
                }
        )
        .fullScreenCover(isPresented: $showComputer, onDismiss: handleComputerDismiss) {
            CyclingComputerView(onClose: { action in
                computerExitAction = action
                showComputer = false
            })
            .environmentObject(locationManager)
            .environmentObject(session)
        }
        .onAppear { checkPendingCheckpoint() }
        // 置於所有 sheet / alert / cover 之後：sheet 內容（如 RideSavedSheet、CadenceDevicePickerView）才會繼承模式色
        .dsAccent(.roadCycling)
    }

    // MARK: - Cycling computer

    /// 車表收起後執行其要求的結束動作（走既有結束 / 放棄流程）
    private func handleComputerDismiss() {
        guard let action = computerExitAction else { return }
        computerExitAction = nil
        DispatchQueue.main.async {
            switch action {
            case .finishAndSave: finishAndSave()
            case .discard:       locationManager.discardCycling()
            }
        }
    }

    // MARK: - Checkpoint recovery

    /// 進入儀表板時：未在騎乘中且有未處理的 checkpoint → 提示「繼續記錄 / 放棄」（不覆寫）
    private func checkPendingCheckpoint() {
        guard !session.isActive, !locationManager.isRiding else { return }
        let store = CyclingCheckpointStore()
        guard store.hasStoredData else { return }
        recovery = CyclingRecovery(checkpoint: store.load())
    }

    private func recoveryAlert(_ item: CyclingRecovery) -> Alert {
        guard let cp = item.checkpoint else {
            return Alert(title: Text("無法讀取上次的騎乘紀錄"),
                         message: Text("上次未完成的騎乘資料已損毀，無法復原。清除後才能開始新的騎乘。"),
                         primaryButton: .destructive(Text("清除")) { CyclingCheckpointStore().clear() },
                         secondaryButton: .cancel(Text("稍後")))
        }
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        fmt.locale = Locale(identifier: "zh_TW")
        var message = "開始於 \(fmt.string(from: cp.startedAt))，距離 \(RunFormat.km(cp.distanceMeters)) km，"
            + "移動時間 \(RunFormat.duration(cp.movingDurationSec))。"
        if let name = cp.workoutState?.plan.planName {
            message += "\n課表「\(name)」將接續目前段落。"
        }
        message += "\n繼續後為暫停狀態；功率統計（NP / TSS）從復原時重新累計。"
        return Alert(title: Text("發現未完成的騎乘"),
                     message: Text(message),
                     primaryButton: .default(Text("繼續記錄")) { resumeFromCheckpoint(cp) },
                     secondaryButton: .destructive(Text("放棄")) { CyclingCheckpointStore().clear() })
    }

    /// 復原失敗（例如有其他運動場次進行中）時不清 checkpoint，提示使用者可重試或放棄
    private func resumeFromCheckpoint(_ cp: CyclingSessionCheckpoint) {
        let estimate = dataStore.sweetSpotEstimate(for: .roadCycling)
        guard !locationManager.resumeCycling(from: cp, preferences: sportSettings.cycling,
                                             sweetSpotEstimate: estimate) else { return }
        // 等復原提示收起後再顯示，避免連續 alert 被吞掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { resumeFailed = true }
    }

    /// 重試：重新讀取 checkpoint 後再走一次復原提示
    private func retryResume() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let store = CyclingCheckpointStore()
            guard store.hasStoredData else { return }
            recovery = CyclingRecovery(checkpoint: store.load())
        }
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
            Text(session.isPaused ? "公路車（\(session.statusLabel)）" : "公路車")
                .font(DSFont.headline)
                // 自動暫停與手動暫停皆屬「注意」狀態，使用 warning
                .foregroundStyle(session.isPaused || session.isAutoPaused ? DSColor.warning : DSColor.onSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer()
            Button { showComputer = true } label: {
                topBarIcon("square.grid.2x2.fill", color: DSColor.onSurface)
            }
            .accessibilityLabel("車表模式")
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

    /// 狀態橫幅（語意色文字 + surface 上淡底 + 同色外框）
    private func statusBanner(_ title: String, systemImage: String, color: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(DSFont.label).foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DSSpacing.sm)
            .background(statusBackground(color))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous).strokeBorder(color, lineWidth: 1))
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
                    WorkoutPlanStandbyCard(plan: plan, dashboardMode: .roadCycling) {
                        // 只在待機（無進行中場次）可移除
                        if !session.isActive { workoutPlan = nil }
                    }
                }

                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    cardTitle("感測器", systemImage: "sensor.fill")
                    PowerMeterStatusRow(powerManager: locationManager.powerManager) { showPowerPicker = true }
                    CadenceSensorStatusRow(cadenceManager: locationManager.cadenceManager) { showCadencePicker = true }
                    HStack {
                        Text("心率來源").foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        Button(heartRateSourceLabel) { showHRPicker = true }
                            .foregroundStyle(DSColor.onSurface)
                            .frame(minHeight: DSSize.minTouchTarget)
                    }
                    Text("踏頻來源：獨立踏頻器優先，未連線時才使用功率計內建踏頻；3 秒無資料歸零。")
                        .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                    CalibrationEntryButton(powerManager: locationManager.powerManager) { showCalibration = true }
                }
                .font(DSFont.bodySmall)
                .frame(maxWidth: .infinity, alignment: .leading)
                .bonkCard()

                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    cardTitle("功率與提醒", systemImage: "bolt.fill")
                    settingRow("FTP", "\(sportSettings.cycling.ftpWatts) W")
                    settingRow("超功率警戒",
                               sportSettings.cycling.overPowerAlertEnabled
                                   ? "\(sportSettings.cycling.overPowerPercentFTP)% FTP（\(Int(sportSettings.cycling.overPowerThresholdWatts.rounded())) W）持續 \(sportSettings.cycling.overPowerSustainSec) 秒"
                                   : "關")
                    settingRow("補水提醒",
                               sportSettings.cycling.drinkReminderEnabled ? "每 \(sportSettings.cycling.drinkIntervalMin) 分鐘" : "關")
                    settingRow("能量膠提醒",
                               sportSettings.cycling.gelReminderEnabled ? "每 \(sportSettings.cycling.gelIntervalMin) 分鐘" : "關")
                    settingRow("自動暫停", sportSettings.cycling.autoPauseEnabled ? "開" : "關")
                    linkButton("車表欄位預覽 / 設定") { showComputer = true }
                    linkButton("調整公路車設定") { currentRoute = .cyclingSettings }
                }
                .font(DSFont.bodySmall)
                .frame(maxWidth: .infinity, alignment: .leading)
                .bonkCard()

                Button(action: startRide) {
                    Label("開始騎乘", systemImage: "play.fill")
                }
                .buttonStyle(PrimaryPillButtonStyle(mode: .roadCycling))
                .padding(.top, DSSpacing.xs)
            }
            .padding(DSSpacing.md)
        }
    }

    private func settingRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(DSColor.secondaryText)
            Spacer()
            Text(value).foregroundStyle(DSColor.onSurface).multilineTextAlignment(.trailing)
        }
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
                if session.isAutoPaused {
                    statusBanner("自動暫停中・速度回升後自動繼續", systemImage: "pause.circle.fill",
                                 color: DSColor.warning)
                }
                if session.autoPauseSpeedUnavailable {
                    statusBanner(CyclingSessionController.autoPauseSpeedUnavailableText,
                                 systemImage: "location.slash.fill",
                                 color: DSColor.secondaryText)
                }

                Button { showComputer = true } label: {
                    Label("切換車表模式（大字 / 鎖定 / 常亮）", systemImage: "square.grid.2x2.fill")
                }
                .buttonStyle(SecondaryPillButtonStyle(mode: .roadCycling, height: DSSize.pillButtonHeightCompact))

                if session.gpsGapNoticePending {
                    HStack {
                        Label(CyclingSessionController.gpsGapNoticeText, systemImage: "location.slash.fill")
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

                powerHero

                HStack(spacing: DSSpacing.sm) {
                    metricCell(title: cadenceTitle,
                               value: session.cadence.map { "\($0.rpm)" } ?? "--",
                               unit: "rpm", color: DSColor.onSurface)
                    heartRateCell
                }

                HStack(spacing: DSSpacing.sm) {
                    metricCell(title: "速度", value: CyclingFormat.speed(locationManager.effectiveGPSSpeedKmh),
                               unit: "km/h", color: DSColor.onSurface)
                    metricCell(title: "距離", value: RunFormat.km(session.distanceMeters),
                               unit: "km", color: DSColor.onSurface)
                }

                HStack(spacing: DSSpacing.sm) {
                    metricCell(title: "NP", value: CyclingFormat.watts(session.normalizedPowerWatts),
                               unit: "W", color: DSColor.onSurface, compact: true)
                    metricCell(title: "IF", value: CyclingFormat.intensity(session.intensityFactor),
                               unit: "", color: DSColor.onSurface, compact: true)
                    metricCell(title: "TSS", value: CyclingFormat.tss(session.trainingStressScore),
                               unit: "", color: DSColor.onSurface, compact: true)
                }

                fuelingCountdown

                controlButtons
                    .padding(.top, DSSpacing.xxs)

                Spacer(minLength: 60)
            }
            .padding(.horizontal, DSSpacing.md)
        }
    }

    private var cadenceTitle: String {
        guard let source = session.cadence?.source else { return "踏頻" }
        return "踏頻（\(source.label)）"
    }

    private var powerHero: some View {
        let zone = session.powerZone
        let shape = RoundedRectangle(cornerRadius: DSRadius.lg, style: .continuous)
        return VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            HStack {
                Text("3 秒功率").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Spacer()
                if let zone {
                    // 功率區間標籤：區間色填滿 + 黑字（PowerZone 為固定亮色系統色，維持既有對比做法）
                    Text("\(zone.label) \(zone.name)")
                        .font(DSFont.label).foregroundStyle(Color.black)
                        .padding(.horizontal, DSSpacing.xs).padding(.vertical, DSSpacing.xxs / 2)
                        .background(Capsule().fill(zone.color))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(CyclingFormat.watts(session.threeSecPowerWatts))
                    .font(DSFont.displayLarge)
                    .foregroundStyle(zone?.color ?? DSColor.tertiaryText)
                    .minimumScaleFactor(0.5).lineLimit(1)
                Text("W").font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text(CyclingFormat.percent(session.percentFTP))
                        .font(DSFont.displayScaled)
                        .foregroundStyle(DSColor.onSurface)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("FTP \(session.ftpWatts) W").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            if session.isOverPowerSustained {
                Label("超過門檻 \(Int(session.overPowerThresholdWatts.rounded())) W，請降低強度",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(DSFont.label).foregroundStyle(DSColor.danger)
            } else if let hint = session.powerStatusHint {
                Text(hint).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
        .padding(DSSpacing.md)
        // 持續超功率：surface 底疊危險色淡底 + 危險色外框；平時為一般卡片
        .background {
            ZStack {
                shape.fill(DSColor.surface)
                if session.isOverPowerSustained {
                    shape.fill(statusFill(DSColor.danger))
                }
            }
        }
        .overlay(shape.strokeBorder(session.isOverPowerSustained ? DSColor.danger : DSColor.hairline,
                                    lineWidth: session.isOverPowerSustained ? 2 : 1))
    }

    private var heartRateCell: some View {
        let bpm = session.heartRateBpm ?? 0
        return metricCell(title: "心率", value: bpm > 0 ? "\(bpm)" : "--", unit: "bpm",
                          color: bpm > 0 ? DSColor.heartRateZone(HRZone.zone(for: bpm)) : DSColor.tertiaryText)
            .onTapGesture { showHRPicker = true }
    }

    private func metricCell(title: String, value: String, unit: String, color: Color,
                            compact: Bool = false) -> some View {
        MetricTile(label: title,
                   value: value,
                   unit: unit.isEmpty ? nil : unit,
                   accent: color,
                   size: compact ? .compact : .large,
                   showsBackground: false,
                   alignment: .center)
            .bonkCard(padding: DSSpacing.sm)
    }

    @ViewBuilder
    private var fuelingCountdown: some View {
        if session.nextDrinkInSec != nil || session.nextGelInSec != nil {
            HStack(spacing: DSSpacing.sm) {
                if let s = session.nextDrinkInSec {
                    fuelingCell(icon: "drop.fill", title: "下次補水", seconds: s, color: DSColor.info)
                }
                if let s = session.nextGelInSec {
                    fuelingCell(icon: "bolt.heart.fill", title: "下次能量膠", seconds: s, color: accent.color)
                }
            }
        } else {
            Text("補給提醒已關閉")
                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                .frame(maxWidth: .infinity)
                .bonkCard(padding: DSSpacing.sm)
        }
    }

    private func fuelingCell(icon: String, title: String, seconds: Double, color: Color) -> some View {
        HStack(spacing: DSSpacing.xs) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(RunFormat.duration(seconds))
                    .font(DSFont.titleSmall).monospacedDigit()
                    .foregroundStyle(DSColor.onSurface)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .bonkCard(padding: DSSpacing.sm)
    }

    /// 暫停 / 繼續為本畫面唯一主按鈕（模式色）；結束為危險色外框次按鈕（另有確認對話框）
    private var controlButtons: some View {
        HStack(spacing: DSSpacing.sm) {
            Button {
                session.isPaused ? locationManager.resumeCyclingAfterPause() : locationManager.pauseCycling()
            } label: {
                Label(session.isPaused ? "繼續" : "暫停",
                      systemImage: session.isPaused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(mode: .roadCycling))
            Button { showEndDialog = true } label: {
                Label("結束", systemImage: "stop.fill")
            }
            .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger))
        }
    }

    // MARK: - Actions

    private func startRide() {
        // 開始前檢查是否有未處理的 checkpoint，避免覆寫未保存紀錄
        let store = CyclingCheckpointStore()
        if store.hasStoredData {
            recovery = CyclingRecovery(checkpoint: store.load())
            return
        }
        let estimate = dataStore.sweetSpotEstimate(for: .roadCycling)
        // 課表只在新場次套用；模式不符的課表由控制器忽略
        if !locationManager.startCycling(preferences: sportSettings.cycling, workoutPlan: workoutPlan,
                                         sweetSpotEstimate: estimate),
           store.hasStoredData {
            // 檢查後到啟動前出現 checkpoint：改走復原提示，不覆寫
            recovery = CyclingRecovery(checkpoint: store.load())
        }
    }

    private func finishAndSave() {
        guard let result = locationManager.finishCycling() else { return }
        save(PendingSave(points: result.points, summary: result.summary))
    }

    private func retrySave(_ pending: PendingSave) {
        // 等 alert 收起後再處理，避免連續 alert 被吞掉
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { save(pending) }
    }

    private func save(_ pending: PendingSave) {
        if dataStore.saveCyclingActivity(points: pending.points, summary: pending.summary) {
            // 先持久化再清 checkpoint（比照跑步）
            session.clearCheckpoint()
            showSavedSheet = true
        } else {
            pendingSave = PendingSave(points: pending.points, summary: pending.summary)
        }
    }
}

// MARK: - Sensor status rows

struct PowerMeterStatusRow: View {
    @ObservedObject var powerManager: BluetoothPowerManager
    let onTap: () -> Void

    var body: some View {
        HStack {
            Text("功率計").foregroundStyle(DSColor.secondaryText)
            Spacer()
            Button(action: onTap) {
                HStack(spacing: DSSpacing.xs) {
                    Circle().fill(powerManager.connectionState.isConnected ? DSColor.success : DSColor.tertiaryText)
                        .frame(width: 6, height: 6)
                    Text(label).foregroundStyle(DSColor.onSurface)
                }
                .frame(minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
            }
        }
    }

    private var label: String {
        guard powerManager.connectionState.isConnected else { return powerManager.connectionState.label }
        let w = powerManager.latestPowerWatts.map { "\($0) W" } ?? "等待數據…"
        return "\(powerManager.connectionState.label)（\(w)）"
    }
}

struct CadenceSensorStatusRow: View {
    @ObservedObject var cadenceManager: BluetoothCadenceManager
    let onTap: () -> Void

    var body: some View {
        HStack {
            Text("踏頻器").foregroundStyle(DSColor.secondaryText)
            Spacer()
            Button(action: onTap) {
                HStack(spacing: DSSpacing.xs) {
                    Circle().fill(cadenceManager.connectionState.isConnected ? DSColor.success : DSColor.tertiaryText)
                        .frame(width: 6, height: 6)
                    Text(cadenceManager.connectionState.label).foregroundStyle(DSColor.onSurface)
                }
                .frame(minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
            }
        }
    }
}

/// 零點校準入口：僅待機畫面提供；功率計未連線時停用
struct CalibrationEntryButton: View {
    @ObservedObject var powerManager: BluetoothPowerManager
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Label("功率計零點校準", systemImage: "scope")
                .font(DSFont.label)
                .foregroundStyle(powerManager.connectionState.isConnected
                                 ? SportMode.roadCycling.accentColor : DSColor.tertiaryText)
                .frame(minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
        }
        .disabled(!powerManager.connectionState.isConnected)
    }
}

// MARK: - Power Meter Picker

struct PowerMeterPickerView: View {
    @ObservedObject var powerManager: BluetoothPowerManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                DSColor.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Label("功率計配對說明", systemImage: "info.circle")
                            .font(DSFont.label).foregroundStyle(accent.color)
                        Text("1. 轉動曲柄喚醒功率計\n2. 確認未被其他裝置（碼表 / 手錶）以 BLE 佔用\n3. 點擊下方「掃描裝置」")
                            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("支援 BLE Cycling Power 標準裝置（0x1818）")
                            .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .bonkCard()
                    .padding(DSSpacing.md)

                    if powerManager.connectionState.isConnected {
                        HStack(spacing: DSSpacing.sm) {
                            Image(systemName: "bolt.circle.fill").foregroundStyle(DSColor.success).font(.title3)
                            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                                Text(powerManager.connectionState.label)
                                    .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                                Text(powerManager.latestPowerWatts.map { "\($0) W" } ?? "等待數據…")
                                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                            }
                            Spacer()
                            Button("斷開") { powerManager.disconnect() }
                                .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger,
                                                                      fullWidth: false,
                                                                      height: DSSize.pillButtonHeightCompact))
                        }
                        .bonkCard(level: .elevated)
                        .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
                            .strokeBorder(DSColor.success, lineWidth: 1))
                        .padding(.horizontal, DSSpacing.md)
                    }

                    HStack {
                        Text(scanLabel).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        if case .scanning = powerManager.connectionState {
                            ProgressView().tint(accent.color).padding(.trailing, DSSpacing.xxs)
                            scanActionButton("停止") { powerManager.stopScanning() }
                        } else if !powerManager.connectionState.isConnected {
                            scanActionButton("掃描裝置") { powerManager.startScanning() }
                        }
                    }
                    .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xxs)

                    if powerManager.discoveredDevices.isEmpty {
                        Spacer()
                        Text("尚未發現裝置").font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                    } else {
                        List(powerManager.discoveredDevices) { device in
                            HStack(spacing: DSSpacing.sm) {
                                Image(systemName: "bolt.circle.fill").font(.title2).foregroundStyle(accent.color)
                                VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                                    Text(device.name).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                                    Text("訊號 \(device.rssi) dBm").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                                }
                                Spacer()
                                Button("連接") {
                                    powerManager.connect(device)
                                    dismiss()
                                }
                                .buttonStyle(PrimaryPillButtonStyle(mode: .roadCycling,
                                                                    fullWidth: false,
                                                                    height: DSSize.pillButtonHeightCompact))
                            }
                            .padding(.vertical, DSSpacing.xxs)
                            .listRowBackground(DSColor.surface)
                        }
                        .listStyle(.plain).scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("連接功率計")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundStyle(accent.color)
                }
            }
        }
        .dsAccent(.roadCycling)
        .preferredColorScheme(.dark)
        .onAppear { if !powerManager.connectionState.isConnected { powerManager.startScanning() } }
        .onDisappear { powerManager.stopScanning() }
    }

    /// 功率計配對畫面僅在公路車模式使用，accent 固定為公路車色
    private var accent: DSAccent { SportMode.roadCycling.accent }

    /// 掃描列文字按鈕（模式色、44pt 觸控高度）
    private func scanActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DSFont.label).foregroundStyle(accent.color)
                .frame(minWidth: DSSize.minTouchTarget, minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
        }
    }

    private var scanLabel: String {
        switch powerManager.connectionState {
        case .scanning:     return "掃描 BLE 功率計中…"
        case .connecting:   return "連線中…"
        case .bluetoothOff: return "請開啟藍牙"
        default:            return "附近裝置（\(powerManager.discoveredDevices.count) 個）"
        }
    }
}

// MARK: - Zero Offset Calibration

struct PowerCalibrationSheet: View {
    @ObservedObject var powerManager: BluetoothPowerManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("1. 下車，將曲柄停在垂直（6 點鐘）位置\n2. 校準期間不要踩踏或施力\n3. 按下「開始校準」並等待結果")
                        .font(.subheadline)
                } header: {
                    Text("校準前")
                }

                Section {
                    statusView
                } header: {
                    Text("狀態")
                }

                Section {
                    Button("開始校準") { powerManager.startZeroOffsetCalibration() }
                        .disabled(isInProgress || !powerManager.connectionState.isConnected)
                } footer: {
                    Text("使用 Cycling Power 控制點（Start Offset Compensation）。若功率計不支援，請改用原廠 App 校準。")
                }
            }
            .navigationTitle("零點校準")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .tint(SportMode.roadCycling.accentColor)
        }
        .preferredColorScheme(.dark)
        .onAppear { powerManager.resetCalibrationState() }
    }

    private var isInProgress: Bool {
        if case .inProgress = powerManager.calibrationState { return true }
        return false
    }

    @ViewBuilder
    private var statusView: some View {
        switch powerManager.calibrationState {
        case .idle:
            Text(powerManager.connectionState.isConnected ? "尚未校準" : "功率計未連線").foregroundStyle(DSColor.secondaryText)
        case .inProgress:
            HStack { ProgressView(); Text("校準中…") }
        case .succeeded(let offset):
            Label(offset.map { "校準完成（原始 offset：\($0)）" } ?? "校準完成", systemImage: "checkmark.circle.fill")
                .foregroundStyle(DSColor.success)
        case .unsupported:
            Label("此功率計不支援 App 校準，請使用原廠 App 進行零點校準", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(DSColor.warning)
        case .failed(let reason):
            Label("校準失敗：\(reason)", systemImage: "xmark.octagon.fill")
                .foregroundStyle(DSColor.danger)
        }
    }
}

// MARK: - Cycling Settings (.cyclingSettings)

struct CyclingSettingsView: View {
    @EnvironmentObject var sportSettings: SportSettingsStore

    var body: some View {
        Form {
            Section {
                Stepper(value: $sportSettings.cycling.ftpWatts, in: CyclingPreferences.ftpRange, step: 5) {
                    HStack {
                        Text("FTP")
                        Spacer()
                        Text("\(sportSettings.cycling.ftpWatts) W")
                            .foregroundStyle(SportMode.roadCycling.accentColor).monospacedDigit()
                    }
                }
            } header: {
                Text("功率")
            } footer: {
                Text("預設 \(CyclingPreferences.defaultFTPWatts) W。%FTP、功率區間（Coggan 7 區）、IF 與 TSS 皆以此計算；騎乘中變更於下一場生效。")
            }

            Section {
                Toggle("爬坡超功率警戒", isOn: $sportSettings.cycling.overPowerAlertEnabled)
                Stepper(value: $sportSettings.cycling.overPowerPercentFTP,
                        in: CyclingPreferences.overPowerPercentRange, step: 5) {
                    HStack {
                        Text("門檻")
                        Spacer()
                        Text("\(sportSettings.cycling.overPowerPercentFTP)% FTP（\(Int(sportSettings.cycling.overPowerThresholdWatts.rounded())) W）")
                            .foregroundStyle(DSColor.danger).monospacedDigit()
                    }
                }
                Stepper(value: $sportSettings.cycling.overPowerSustainSec,
                        in: CyclingPreferences.overPowerSustainRange, step: 5) {
                    HStack {
                        Text("持續")
                        Spacer()
                        Text("\(sportSettings.cycling.overPowerSustainSec) 秒").monospacedDigit()
                    }
                }
                Stepper(value: $sportSettings.cycling.overPowerCooldownSec,
                        in: CyclingPreferences.overPowerCooldownRange, step: 30) {
                    HStack {
                        Text("冷卻")
                        Spacer()
                        Text("\(sportSettings.cycling.overPowerCooldownSec) 秒").monospacedDigit()
                    }
                }
            } header: {
                Text("超功率警戒")
            } footer: {
                Text("3 秒平均功率連續超過門檻達設定秒數時語音提醒，冷卻期間不重複。預設值為暫定（TBD），請依實測調整。")
            }

            Section {
                Toggle("甜蜜點超限提醒", isOn: $sportSettings.cycling.sweetSpotAlertEnabled)
            } header: {
                Text("輸出甜蜜點")
            } footer: {
                Text("累積至少 3 場 20 分鐘以上有功率計紀錄後推估各時長的心率上限。騎乘 10 分鐘後，若近 1 分鐘平均心率持續超過對應時長上限即語音提醒降一點功率，冷卻 10 分鐘。超功率警戒期間不播報。設定從下一場開始生效。")
            }

            Section {
                Toggle("補水提醒", isOn: $sportSettings.cycling.drinkReminderEnabled)
                Stepper(value: $sportSettings.cycling.drinkIntervalMin,
                        in: CyclingPreferences.drinkIntervalRange, step: 5) {
                    HStack {
                        Text("補水間隔")
                        Spacer()
                        Text("\(sportSettings.cycling.drinkIntervalMin) 分鐘").monospacedDigit()
                    }
                }
                Toggle("能量膠提醒", isOn: $sportSettings.cycling.gelReminderEnabled)
                Stepper(value: $sportSettings.cycling.gelIntervalMin,
                        in: CyclingPreferences.gelIntervalRange, step: 5) {
                    HStack {
                        Text("能量膠間隔")
                        Spacer()
                        Text("\(sportSettings.cycling.gelIntervalMin) 分鐘").monospacedDigit()
                    }
                }
            } header: {
                Text("定時補給")
            } footer: {
                Text("依移動時間計算（暫停不計）。同時到期時合併為一則語音。")
            }

            Section {
                Toggle("自動暫停", isOn: $sportSettings.cycling.autoPauseEnabled)
            } header: {
                Text("自動暫停")
            } footer: {
                Text("騎乘中 GPS 速度低於 \(Int(AutoPauseConfig.defaultPauseBelowKmh)) km/h 持續 \(Int(AutoPauseConfig.defaultPauseAfterSec)) 秒自動暫停，高於 \(Int(AutoPauseConfig.defaultResumeAboveKmh)) km/h 持續 \(Int(AutoPauseConfig.defaultResumeAfterSec)) 秒自動繼續；開始後需先騎到 \(Int(AutoPauseConfig.defaultResumeAboveKmh)) km/h 以上才啟用。手動暫停不會自動繼續。GPS 速度不可用（隧道、訊號弱）時不自動暫停或繼續，畫面會顯示提示。設定從下一場開始生效。")
            }

            WeatherAnnouncementSettingsSection()
        }
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .tint(SportMode.roadCycling.accentColor)
        .navigationTitle("公路車設定")
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

// MARK: - Cycling Standby Card（首頁，公路車模式）

struct CyclingStandbyCard: View {
    @EnvironmentObject var sportSettings: SportSettingsStore
    @EnvironmentObject var locationManager: LocationManager
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                Label("公路車模式", systemImage: "bicycle")
                    .font(DSFont.label).foregroundStyle(SportMode.roadCycling.accentColor)
                Spacer()
                PowerMeterBadge(powerManager: locationManager.powerManager)
            }
            DSDivider()
            HStack {
                Text("FTP").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                Spacer()
                Text("\(sportSettings.cycling.ftpWatts) W")
                    .font(DSFont.numeric).foregroundStyle(DSColor.onSurface)
            }
            Button(action: onOpen) {
                Label("前往公路車儀表板", systemImage: "play.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(mode: .roadCycling))
        }
        .bonkCard(radius: DSRadius.lg)
    }
}

struct PowerMeterBadge: View {
    @ObservedObject var powerManager: BluetoothPowerManager

    var body: some View {
        HStack(spacing: DSSpacing.xxs) {
            Circle()
                .fill(powerManager.connectionState.isConnected ? DSColor.success : DSColor.tertiaryText)
                .frame(width: 6, height: 6)
            Text(powerManager.connectionState.isConnected ? "功率計已連線" : "功率計未連線")
                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
        }
    }
}
