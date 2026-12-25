import SwiftUI

// MARK: - Power Zone Style

extension PowerZone {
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

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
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
        HStack {
            if !session.isActive {
                Button {
                    currentRoute = .dashboard
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.title3.bold()).foregroundStyle(.white)
                        .padding(10).background(Color.white.opacity(0.1)).clipShape(Circle())
                }
            }
            Text(session.isPaused ? "公路車（\(session.statusLabel)）" : "公路車")
                .font(.headline)
                .foregroundStyle(session.isAutoPaused ? Color.orange : (session.isPaused ? Color.yellow : Color.white))
            Spacer()
            Button { showComputer = true } label: {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .padding(10).background(Color.white.opacity(0.1)).clipShape(Circle())
            }
            .accessibilityLabel("車表模式")
            Button { showHRPicker = true } label: {
                Image(systemName: "heart.fill")
                    .font(.title3.bold())
                    .foregroundStyle(locationManager.heartRateSource == .none ? .gray : .red)
                    .padding(10).background(Color.white.opacity(0.1)).clipShape(Circle())
            }
            Button { session.isMuted.toggle() } label: {
                Image(systemName: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.title3.bold())
                    .foregroundStyle(session.isMuted ? .gray : .white)
                    .padding(10).background(Color.white.opacity(0.1)).clipShape(Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: - Standby

    private var standbyContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let plan = workoutPlan {
                    WorkoutPlanStandbyCard(plan: plan, dashboardMode: .roadCycling) {
                        // 只在待機（無進行中場次）可移除
                        if !session.isActive { workoutPlan = nil }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label("感測器", systemImage: "sensor.fill")
                        .font(.caption.bold()).foregroundStyle(.green)
                    PowerMeterStatusRow(powerManager: locationManager.powerManager) { showPowerPicker = true }
                    CadenceSensorStatusRow(cadenceManager: locationManager.cadenceManager) { showCadencePicker = true }
                    HStack {
                        Text("心率來源").foregroundStyle(.gray)
                        Spacer()
                        Button(heartRateSourceLabel) { showHRPicker = true }
                            .foregroundStyle(.white)
                    }
                    Text("踏頻來源：獨立踏頻器優先，未連線時才使用功率計內建踏頻；3 秒無資料歸零。")
                        .font(.caption2).foregroundStyle(.gray)
                    CalibrationEntryButton(powerManager: locationManager.powerManager) { showCalibration = true }
                }
                .font(.subheadline)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))

                VStack(alignment: .leading, spacing: 8) {
                    Label("功率與提醒", systemImage: "bolt.fill")
                        .font(.caption.bold()).foregroundStyle(.green)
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
                    Button("車表欄位預覽 / 設定") { showComputer = true }
                        .font(.caption.bold()).foregroundStyle(.green)
                    Button("調整公路車設定") { currentRoute = .cyclingSettings }
                        .font(.caption.bold()).foregroundStyle(.green)
                }
                .font(.subheadline)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))

                Button(action: startRide) {
                    Label("開始騎乘", systemImage: "play.fill")
                        .font(.title3.bold()).foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Capsule().fill(Color.green))
                }
                .padding(.top, 8)
            }
            .padding()
        }
    }

    private func settingRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.gray)
            Spacer()
            Text(value).foregroundStyle(.white).multilineTextAlignment(.trailing)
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
            VStack(spacing: 12) {
                if session.isAutoPaused {
                    Label("自動暫停中・速度回升後自動繼續", systemImage: "pause.circle.fill")
                        .font(.caption.bold()).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange))
                }
                if session.autoPauseSpeedUnavailable {
                    Label(CyclingSessionController.autoPauseSpeedUnavailableText, systemImage: "location.slash.fill")
                        .font(.caption.bold()).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.75)))
                }

                Button { showComputer = true } label: {
                    Label("切換車表模式（大字 / 鎖定 / 常亮）", systemImage: "square.grid.2x2.fill")
                        .font(.subheadline.bold()).foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.15)))
                }

                if session.gpsGapNoticePending {
                    HStack {
                        Label(CyclingSessionController.gpsGapNoticeText, systemImage: "location.slash.fill")
                            .font(.caption.bold()).foregroundStyle(.black)
                        Spacer()
                        Button { session.acknowledgeGpsGapNotice() } label: {
                            Image(systemName: "xmark").foregroundStyle(.black)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.yellow))
                }

                if let progress = session.workoutProgress {
                    WorkoutProgressView(progress: progress,
                                        isSessionActive: session.isActive,
                                        onSkip: { session.skipWorkoutSegment(now: Date()) },
                                        onEndEarly: { session.endWorkoutEarly(now: Date()) })
                }

                // 計時
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("移動時間").font(.caption2).foregroundStyle(.gray)
                        Text(RunFormat.duration(session.movingDurationSec))
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .foregroundStyle(.white).monospacedDigit()
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("總經過").font(.caption2).foregroundStyle(.gray)
                        Text(RunFormat.duration(session.elapsedDurationSec))
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(.gray).monospacedDigit()
                    }
                }

                powerHero

                HStack(spacing: 12) {
                    metricCell(title: cadenceTitle,
                               value: session.cadence.map { "\($0.rpm)" } ?? "--",
                               unit: "rpm", color: .purple)
                    heartRateCell
                }

                HStack(spacing: 12) {
                    metricCell(title: "速度", value: CyclingFormat.speed(locationManager.effectiveGPSSpeedKmh),
                               unit: "km/h", color: .orange)
                    metricCell(title: "距離", value: RunFormat.km(session.distanceMeters),
                               unit: "km", color: .cyan)
                }

                HStack(spacing: 12) {
                    metricCell(title: "NP", value: CyclingFormat.watts(session.normalizedPowerWatts),
                               unit: "W", color: .white, compact: true)
                    metricCell(title: "IF", value: CyclingFormat.intensity(session.intensityFactor),
                               unit: "", color: .white, compact: true)
                    metricCell(title: "TSS", value: CyclingFormat.tss(session.trainingStressScore),
                               unit: "", color: .white, compact: true)
                }

                fuelingCountdown

                controlButtons
                    .padding(.top, 4)

                Spacer(minLength: 60)
            }
            .padding(.horizontal, 16)
        }
    }

    private var cadenceTitle: String {
        guard let source = session.cadence?.source else { return "踏頻" }
        return "踏頻（\(source.label)）"
    }

    private var powerHero: some View {
        let zone = session.powerZone
        return VStack(spacing: 4) {
            HStack {
                Text("3 秒功率").font(.caption).foregroundStyle(.gray)
                Spacer()
                if let zone {
                    Text("\(zone.label) \(zone.name)")
                        .font(.caption.bold()).foregroundStyle(.black)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Capsule().fill(zone.color))
                }
            }
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text(CyclingFormat.watts(session.threeSecPowerWatts))
                    .font(.system(size: 80, weight: .bold, design: .rounded))
                    .foregroundStyle(zone?.color ?? .gray)
                    .monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("W").font(.title2).foregroundStyle(.gray)
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text(CyclingFormat.percent(session.percentFTP))
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(.white).monospacedDigit()
                    Text("FTP \(session.ftpWatts) W").font(.caption2).foregroundStyle(.gray)
                }
            }
            if session.isOverPowerSustained {
                Label("超過門檻 \(Int(session.overPowerThresholdWatts.rounded())) W，請降低強度",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.bold()).foregroundStyle(.red)
            } else if let hint = session.powerStatusHint {
                Text(hint).font(.caption2).foregroundStyle(.gray)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14)
            .fill(session.isOverPowerSustained ? Color.red.opacity(0.25) : Color(white: 0.1)))
    }

    private var heartRateCell: some View {
        let bpm = session.heartRateBpm ?? 0
        return metricCell(title: "心率", value: bpm > 0 ? "\(bpm)" : "--", unit: "bpm",
                          color: bpm > 0 ? HRZone.zone(for: bpm).color : .gray)
            .onTapGesture { showHRPicker = true }
    }

    private func metricCell(title: String, value: String, unit: String, color: Color,
                            compact: Bool = false) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.gray)
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: compact ? 26 : 40, weight: .bold, design: .rounded))
                    .foregroundStyle(color).monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                if !unit.isEmpty { Text(unit).font(.caption2).foregroundStyle(.gray) }
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
    }

    @ViewBuilder
    private var fuelingCountdown: some View {
        if session.nextDrinkInSec != nil || session.nextGelInSec != nil {
            HStack(spacing: 12) {
                if let s = session.nextDrinkInSec {
                    fuelingCell(icon: "drop.fill", title: "下次補水", seconds: s, color: .cyan)
                }
                if let s = session.nextGelInSec {
                    fuelingCell(icon: "bolt.heart.fill", title: "下次能量膠", seconds: s, color: .orange)
                }
            }
        } else {
            Text("補給提醒已關閉")
                .font(.caption).foregroundStyle(.gray)
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
        }
    }

    private func fuelingCell(icon: String, title: String, seconds: Double, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.caption2).foregroundStyle(.gray)
                Text(RunFormat.duration(seconds))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.white).monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
    }

    private var controlButtons: some View {
        HStack(spacing: 12) {
            Button {
                session.isPaused ? locationManager.resumeCyclingAfterPause() : locationManager.pauseCycling()
            } label: {
                Label(session.isPaused ? "繼續" : "暫停",
                      systemImage: session.isPaused ? "play.fill" : "pause.fill")
                    .font(.headline).foregroundStyle(.black)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Capsule().fill(session.isPaused ? Color.green : Color.yellow))
            }
            Button { showEndDialog = true } label: {
                Label("結束", systemImage: "stop.fill")
                    .font(.headline).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Capsule().fill(Color.red))
            }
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
            Text("功率計").foregroundStyle(.gray)
            Spacer()
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Circle().fill(powerManager.connectionState.isConnected ? Color.green : Color.gray)
                        .frame(width: 6, height: 6)
                    Text(label).foregroundStyle(.white)
                }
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
            Text("踏頻器").foregroundStyle(.gray)
            Spacer()
            Button(action: onTap) {
                HStack(spacing: 6) {
                    Circle().fill(cadenceManager.connectionState.isConnected ? Color.green : Color.gray)
                        .frame(width: 6, height: 6)
                    Text(cadenceManager.connectionState.label).foregroundStyle(.white)
                }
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
                .font(.caption.bold())
                .foregroundStyle(powerManager.connectionState.isConnected ? Color.green : Color.gray)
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
                Color.black.ignoresSafeArea()
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("功率計配對說明", systemImage: "info.circle")
                            .font(.caption.bold()).foregroundStyle(.green)
                        Text("1. 轉動曲柄喚醒功率計\n2. 確認未被其他裝置（碼表 / 手錶）以 BLE 佔用\n3. 點擊下方「掃描裝置」")
                            .font(.caption2).foregroundStyle(.gray)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("支援 BLE Cycling Power 標準裝置（0x1818）")
                            .font(.caption2).foregroundStyle(.gray.opacity(0.7))
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(white: 0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding()

                    if powerManager.connectionState.isConnected {
                        HStack(spacing: 12) {
                            Image(systemName: "bolt.circle.fill").foregroundStyle(.green).font(.title3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(powerManager.connectionState.label)
                                    .font(.subheadline.bold()).foregroundStyle(.white)
                                Text(powerManager.latestPowerWatts.map { "\($0) W" } ?? "等待數據…")
                                    .font(.caption).foregroundStyle(.gray)
                            }
                            Spacer()
                            Button("斷開") { powerManager.disconnect() }
                                .font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color.red.opacity(0.8)).clipShape(Capsule())
                        }
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.12)))
                        .padding(.horizontal)
                    }

                    HStack {
                        Text(scanLabel).font(.caption).foregroundStyle(.gray)
                        Spacer()
                        if case .scanning = powerManager.connectionState {
                            ProgressView().tint(.green).padding(.trailing, 4)
                            Button("停止") { powerManager.stopScanning() }
                                .font(.caption.bold()).foregroundStyle(.green)
                        } else if !powerManager.connectionState.isConnected {
                            Button("掃描裝置") { powerManager.startScanning() }
                                .font(.caption.bold()).foregroundStyle(.green)
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 8)

                    if powerManager.discoveredDevices.isEmpty {
                        Spacer()
                        Text("尚未發現裝置").font(.subheadline).foregroundStyle(.gray)
                        Spacer()
                    } else {
                        List(powerManager.discoveredDevices) { device in
                            HStack(spacing: 12) {
                                Image(systemName: "bolt.circle.fill").font(.title2).foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name).font(.subheadline.bold()).foregroundStyle(.white)
                                    Text("訊號 \(device.rssi) dBm").font(.caption2).foregroundStyle(.gray)
                                }
                                Spacer()
                                Button("連接") {
                                    powerManager.connect(device)
                                    dismiss()
                                }
                                .font(.caption.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Color.green).clipShape(Capsule())
                            }
                            .padding(.vertical, 6)
                            .listRowBackground(Color(white: 0.1))
                        }
                        .listStyle(.plain).scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("連接功率計")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundStyle(.green)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { if !powerManager.connectionState.isConnected { powerManager.startScanning() } }
        .onDisappear { powerManager.stopScanning() }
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
            Text(powerManager.connectionState.isConnected ? "尚未校準" : "功率計未連線").foregroundStyle(.gray)
        case .inProgress:
            HStack { ProgressView(); Text("校準中…") }
        case .succeeded(let offset):
            Label(offset.map { "校準完成（原始 offset：\($0)）" } ?? "校準完成", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .unsupported:
            Label("此功率計不支援 App 校準，請使用原廠 App 進行零點校準", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
        case .failed(let reason):
            Label("校準失敗：\(reason)", systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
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
                        Text("\(sportSettings.cycling.ftpWatts) W").foregroundStyle(.green).monospacedDigit()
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
                            .foregroundStyle(.red).monospacedDigit()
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
        .background(Color.black.ignoresSafeArea())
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
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("公路車模式", systemImage: "bicycle")
                    .font(.caption.bold()).foregroundStyle(.green)
                Spacer()
                PowerMeterBadge(powerManager: locationManager.powerManager)
            }
            Divider().background(Color.gray.opacity(0.3))
            HStack {
                Text("FTP").font(.caption).foregroundStyle(.gray)
                Spacer()
                Text("\(sportSettings.cycling.ftpWatts) W").font(.subheadline.bold()).foregroundStyle(.white)
            }
            Button(action: onOpen) {
                Label("前往公路車儀表板", systemImage: "play.fill")
                    .font(.headline).foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color.green))
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }
}

struct PowerMeterBadge: View {
    @ObservedObject var powerManager: BluetoothPowerManager

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(powerManager.connectionState.isConnected ? Color.green : Color.gray)
                .frame(width: 6, height: 6)
            Text(powerManager.connectionState.isConnected ? "功率計已連線" : "功率計未連線")
                .font(.caption2).foregroundStyle(.gray)
        }
    }
}
