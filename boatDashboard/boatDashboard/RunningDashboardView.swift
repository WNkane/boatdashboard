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

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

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
                    .padding(.horizontal, 16)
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
            Text(session.isPaused ? "跑步（已暫停）" : "跑步")
                .font(.headline)
                .foregroundStyle(session.isPaused ? .yellow : .white)
            Spacer()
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
                    WorkoutPlanStandbyCard(plan: plan, dashboardMode: .running) {
                        // 只在待機（無進行中場次）可移除
                        if !session.isActive { workoutPlan = nil }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label("補給計畫", systemImage: "drop.fill")
                        .font(.caption.bold()).foregroundStyle(.orange)
                    Picker("補給計畫", selection: $sportSettings.running.selectedFuelingPlanID) {
                        Text("不使用補給計畫").tag(UUID?.none)
                        ForEach(fuelingStore.plans) { plan in
                            Text(plan.name).tag(UUID?.some(plan.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.white)

                    if let plan = selectedPlan {
                        ForEach(plan.sortedStations) { station in
                            AidStationRow(station: station)
                        }
                        if plan.stations.isEmpty {
                            Text("此計畫尚未設定水站").font(.caption).foregroundStyle(.gray)
                        }
                        Text("預告距離 \(plan.preAlertMeters) m · 水站公里數請依大會公告核對")
                            .font(.caption2).foregroundStyle(.gray)
                    } else if fuelingStore.plans.isEmpty {
                        Button("前往建立補給計畫") { currentRoute = .fuelingPlans }
                            .font(.caption.bold()).foregroundStyle(.orange)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))

                standbyFinishTargetCard

                VStack(alignment: .leading, spacing: 8) {
                    Label("感測器與警報", systemImage: "sensor.fill")
                        .font(.caption.bold()).foregroundStyle(.orange)
                    HStack {
                        Text("心率來源").foregroundStyle(.gray)
                        Spacer()
                        Text(heartRateSourceLabel).foregroundStyle(.white)
                    }
                    HStack {
                        Text("高心率門檻").foregroundStyle(.gray)
                        Spacer()
                        Text("\(sportSettings.running.highHRThresholdBpm) bpm").foregroundStyle(.red)
                    }
                    HStack {
                        Text("每公里報時").foregroundStyle(.gray)
                        Spacer()
                        Text(sportSettings.running.kmSplitAnnouncementEnabled ? "開" : "關").foregroundStyle(.white)
                    }
                    if sportSettings.running.routeCorrectionEnabled {
                        // 與 startRun() 傳給控制器的同一份計畫判斷：無路線時本場主距離走 GPS
                        let hasRoute = selectedPlan?.hasUsableGPXRoute ?? false
                        HStack {
                            Text("路線校正").foregroundStyle(.gray)
                            Spacer()
                            Text(hasRoute ? "開（計畫含 GPX 路線）" : "開，但計畫無 GPX 路線")
                                .foregroundStyle(hasRoute ? Color.green : Color.yellow)
                        }
                        if !hasRoute {
                            Text("本場將以 GPS 計算距離；請選用已匯入 GPX 路線的補給計畫")
                                .font(.caption2).foregroundStyle(.yellow)
                        }
                    }
                    Button("調整跑步設定") { currentRoute = .settings }
                        .font(.caption.bold()).foregroundStyle(.orange)
                }
                .font(.subheadline)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))

                Button(action: startRun) {
                    Label("開始跑步", systemImage: "play.fill")
                        .font(.title3.bold()).foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Capsule().fill(Color.orange))
                }
                .padding(.top, 8)
            }
            .padding()
        }
    }

    /// 開跑前確認完賽目標：與 `startRun()` 傳給控制器的計畫 / 偏好設定同一來源，結果一致
    private var standbyFinishTargetCard: some View {
        let target = FinishTimeTarget.resolve(planOfficialDistanceMeters: selectedPlan?.officialDistanceMeters,
                                              preferences: sportSettings.running)
        return VStack(alignment: .leading, spacing: 8) {
            Label("完賽目標", systemImage: "flag.checkered")
                .font(.caption.bold()).foregroundStyle(.orange)
            HStack {
                Text("目標時間").foregroundStyle(.gray)
                Spacer()
                Text(RunFormat.hms(target.timeSec)).foregroundStyle(.white).monospacedDigit()
            }
            HStack {
                Text("目標距離").foregroundStyle(.gray)
                Spacer()
                Text("\(RunFormat.km(target.distanceMeters)) km").foregroundStyle(.cyan).monospacedDigit()
            }
            Text(target.distanceSource == .fuelingPlan
                 ? "距離來自補給計畫公告距離（覆蓋設定值）"
                 : "距離來自跑步設定（選用有公告距離的補給計畫時以計畫為準）")
                .font(.caption2).foregroundStyle(.gray)
        }
        .font(.subheadline)
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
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
                if session.gpsGapNoticePending {
                    HStack {
                        Label(DistancePipeline.gpsGapNoticeText, systemImage: "location.slash.fill")
                            .font(.caption.bold()).foregroundStyle(.black)
                        Spacer()
                        Button { session.acknowledgeGpsGapNotice() } label: {
                            Image(systemName: "xmark").foregroundStyle(.black)
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.yellow))
                }

                routeCorrectionBanner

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
                            .font(.system(size: 34, weight: .bold, design: .rounded))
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

                // 配速
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("即時配速").font(.caption).foregroundStyle(.gray)
                        HStack(alignment: .lastTextBaseline, spacing: 4) {
                            Text(RunFormat.pace(session.currentPaceSecPerKm))
                                .font(.system(size: 72, weight: .bold, design: .rounded))
                                .foregroundStyle(.orange).monospacedDigit()
                                .minimumScaleFactor(0.6).lineLimit(1)
                            Text("/km").font(.title3).foregroundStyle(.gray)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("平均配速").font(.caption).foregroundStyle(.gray)
                        Text(RunFormat.pace(session.averagePaceSecPerKm))
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white).monospacedDigit()
                    }
                }

                // 距離 + 心率
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.routeCorrectionStatus == .locked ? "距離（路線校正）" : "距離（校正後）")
                            .font(.caption2).foregroundStyle(.gray)
                        HStack(alignment: .lastTextBaseline, spacing: 4) {
                            Text(RunFormat.km(session.effectiveDistanceMeters))
                                .font(.system(size: 44, weight: .bold, design: .rounded))
                                .foregroundStyle(.cyan).monospacedDigit()
                                .minimumScaleFactor(0.6).lineLimit(1)
                            Text("km").foregroundStyle(.gray)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    heartRateCell
                        .frame(maxWidth: .infinity)
                        .onTapGesture { showHRPicker = true }
                }

                finishEstimateCard

                nextStationBar

                calibrationButtons

                controlButtons
                    .padding(.top, 4)

                Spacer(minLength: 120)
            }
            .padding(.horizontal, 16)
        }
    }

    /// 路線校正狀態列（.off 不顯示）。只用一行小字，避免擠壓大字配速 / 距離
    @ViewBuilder
    private var routeCorrectionBanner: some View {
        if let info = routeCorrectionBannerInfo {
            HStack(spacing: 6) {
                Image(systemName: info.icon)
                Text(info.text).lineLimit(2)
                Spacer(minLength: 0)
            }
            .font(.caption.bold())
            .foregroundStyle(info.color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(info.color.opacity(0.15)))
        }
    }

    private var routeCorrectionBannerInfo: (text: String, icon: String, color: Color)? {
        switch session.routeCorrectionStatus {
        case .off:                return nil
        case .locked:             return ("路線校正中", "map.fill", Color.green)
        case .searching:          return ("搜尋路線中，目前以 GPS 計算", "location.magnifyingglass", Color.gray)
        case .fallback:           return ("已偏離路線，距離改用 GPS", "exclamationmark.triangle.fill", Color.yellow)
        case .unavailableNoRoute: return ("路線校正已開啟但計畫無 GPX 路線，本場以 GPS 計算",
                                          "exclamationmark.triangle.fill", Color.yellow)
        }
    }

    private var heartRateCell: some View {
        // 與警報同一判斷：斷線後殘留的舊值顯示為 "--"（控制器每秒 Published 更新會帶動重算）
        let bpm = locationManager.validHeartRate() ?? 0
        let over = bpm > session.highHRThresholdBpm
        return VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text("心率").font(.caption2).foregroundStyle(.gray)
                if session.cadenceLockSuspected {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.yellow)
                }
            }
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(bpm > 0 ? "\(bpm)" : "--")
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .foregroundStyle(bpm > 0 ? (over ? .red : HRZone.zone(for: bpm).color) : .gray)
                    .monospacedDigit()
                Text("bpm").font(.caption2).foregroundStyle(.gray)
            }
            if session.cadenceLockSuspected {
                Text("疑似步頻鎖定，請檢查心率帶配戴")
                    .font(.system(size: 9)).foregroundStyle(.yellow)
            } else {
                Text("門檻 \(session.highHRThresholdBpm)")
                    .font(.system(size: 9)).foregroundStyle(.gray)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(session.isHighHeartRateSustained ? Color.red.opacity(0.25) : Color(white: 0.1)))
    }

    /// 預估完賽卡：不可用（含暫停）時顯示「計算中」，不顯示任何推估數字
    private var finishEstimateCard: some View {
        let prediction = session.finishEstimate.prediction
        let deltaColor: Color = {
            guard let d = prediction?.deltaSec, d.isFinite, abs(d) >= 0.5 else { return .white }
            return d > 0 ? .red : .green
        }()
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(prediction?.hasReachedTarget == true ? "完賽時間" : "預估完賽")
                    .font(.caption2).foregroundStyle(.gray)
                Text(prediction.map { RunFormat.hms($0.predictedFinishSec) } ?? "計算中")
                    .font(.system(size: prediction == nil ? 24 : 34, weight: .bold, design: .rounded))
                    .foregroundStyle(prediction == nil ? .gray : .white)
                    .monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(prediction.map { FinishTimeEstimator.deltaDescription($0.deltaSec) } ?? "--")
                    .font(.subheadline.bold())
                    .foregroundStyle(prediction == nil ? .gray : deltaColor)
                    .monospacedDigit()
                if let target = session.finishTarget {
                    Text("目標 \(RunFormat.hms(target.timeSec)) · \(RunFormat.km(target.distanceMeters)) km")
                        .font(.caption2).foregroundStyle(.gray)
                        .monospacedDigit()
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
    }

    @ViewBuilder
    private var nextStationBar: some View {
        if let next = session.nextStation {
            let highlight: Color = {
                switch next.status {
                case .arriving:   return .green
                case .preAlerted: return .orange
                default:          return Color(white: 0.3)
                }
            }()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(next.status == .arriving ? "即將進站" : "下一水站")
                        .font(.caption2.bold()).foregroundStyle(highlight)
                    Text(next.station.name).font(.subheadline.bold()).foregroundStyle(.white)
                    FuelingActionIcons(actions: next.station.actions, size: 18)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(alignment: .lastTextBaseline, spacing: 2) {
                        Text("\(Int(max(0, next.remainMeters).rounded()))")
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .foregroundStyle(next.status == .pending ? .white : highlight)
                            .monospacedDigit()
                        Text("m").foregroundStyle(.gray)
                    }
                    Text(next.etaSec.map { "約 \(RunFormat.duration($0)) 後抵達" } ?? "預估時間 --")
                        .font(.caption2).foregroundStyle(.gray)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(highlight, lineWidth: 2))
        } else if session.fuelingPlan != nil {
            Text("所有水站已通過")
                .font(.caption).foregroundStyle(.gray)
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
        } else {
            Text("未使用補給計畫")
                .font(.caption).foregroundStyle(.gray)
                .frame(maxWidth: .infinity)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
        }
    }

    @ViewBuilder
    private var calibrationButtons: some View {
        if let t = session.calibrationTargets {
            VStack(alignment: .leading, spacing: 6) {
                Text("經過里程牌時對齊").font(.caption2).foregroundStyle(.gray)
                HStack(spacing: 8) {
                    calibrationButton(km: t.nearestKm, delta: t.nearestDeltaMeters, primary: true)
                    if let otherKm = t.otherKm, let otherDelta = t.otherDeltaMeters {
                        calibrationButton(km: otherKm, delta: otherDelta, primary: false)
                    }
                    Button { showCustomKm = true } label: {
                        Text("自訂 km")
                            .font(.subheadline.bold()).foregroundStyle(.white)
                            .frame(maxHeight: .infinity)
                            .padding(.horizontal, 12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.18)))
                    }
                }
                .frame(height: 58)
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
            VStack(spacing: 2) {
                Text("對齊 \(km) km").font(primary ? .headline : .subheadline.bold())
                Text(RunFormat.signedMeters(delta)).font(.caption.monospacedDigit())
            }
            .foregroundStyle(primary ? Color.black : Color.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12).fill(primary ? Color.cyan : Color(white: 0.18)))
        }
    }

    private var controlButtons: some View {
        HStack(spacing: 12) {
            Button {
                session.isPaused ? locationManager.resumeRunAfterPause() : locationManager.pauseRun()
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
            HStack {
                Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(.cyan)
                Text("已校正距離").font(.subheadline).foregroundStyle(.white)
                Spacer()
                Button {
                    session.undoCalibration(now: Date())
                } label: {
                    Text("復原校正（\(Int(ceil(remain)))）")
                        .font(.subheadline.bold()).foregroundStyle(.black)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.cyan))
                }
                .disabled(remain <= 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.15)))
            .shadow(color: .black.opacity(0.5), radius: 8, y: 4)
        }
    }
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
                        Text("\(RunFormat.km(session.effectiveDistanceMeters)) km").foregroundStyle(.cyan)
                    }
                    Stepper(value: $targetKm, in: 1...DistanceCalibrator.maxTargetKm) {
                        HStack {
                            Text("對齊里程牌")
                            Spacer()
                            Text("\(targetKm) km").foregroundStyle(.orange).monospacedDigit()
                        }
                    }
                    if let p = preview {
                        HStack {
                            Text("修正量")
                            Spacer()
                            Text(RunFormat.signedMeters(p.delta))
                                .foregroundStyle(p.risk == .normal ? .white : .red)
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
