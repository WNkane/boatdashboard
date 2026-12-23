import SwiftUI
import AVFoundation
import UIKit

// MARK: - 室內測功儀儀表板（手機）
//
// 槳頻來源（由 ErgSessionController 仲裁，優先序 FTMS > 手錶 > 手動）：
// - 手錶感應（主力）：Apple Watch 加速度 / 陀螺儀偵測划槳，經 WatchConnectivity 回傳。
// - 藍牙 FTMS（加分）：少數支援標準 FTMS Rower 的測功儀可直接提供槳頻 / 距離 / 功率。
// - 手動點按（備案）：手機不做加速度偵測——室內測功儀時手機通常固定在支架上看儀表板，
//   拿在手上揮動既不安全也不切實際，因此改以「每划一槳點一下」作為無手錶、無 FTMS 時的備案。
//
// 生命週期：控制器 / 手錶連線 / FTMS / 語音 / HealthKit 皆由本畫面以 StateObject 持有，
// 場次存活期間綁定本畫面，因此進行中隱藏返回鍵（側選單在 live route 亦隱藏），只有待機時可離開。

// MARK: - Metronome Beeper

/// 節拍器嗶聲（AVAudioEngine 880Hz / 60ms）＋震動。
/// 音訊類別沿用 `.playback + .mixWithOthers`，不中斷使用者正在播放的音樂。
@MainActor
final class ErgMetronomeBeeper {
    static let frequencyHz: Double = 880
    static let durationSec: Double = 0.06
    static let sampleRate: Double = 44_100

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var isConfigured = false
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    /// 預先啟動音訊引擎與震動，降低第一拍延遲
    func prepare() {
        haptic.prepare()
        _ = ensureEngineRunning()
    }

    /// 播放一拍：`playSound == false`（例如 TTS 播報中）時只震動不出聲，並停止音訊引擎避免佔住 AVAudioSession 妨礙動態壓低解除
    func beat(playSound: Bool, useHaptic: Bool) {
        if useHaptic {
            haptic.impactOccurred()
            haptic.prepare()
        }
        guard playSound else {
            stop()
            return
        }
        guard ensureEngineRunning(), let buffer else { return }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        if !player.isPlaying {
            player.play()
        }
    }

    func stop() {
        if isConfigured {
            player.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
    }

    private func configureIfNeeded() -> Bool {
        if isConfigured { return true }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1),
              let beep = Self.makeBeepBuffer(format: format) else { return false }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        buffer = beep
        isConfigured = true
        return true
    }

    /// 語音播報的動態壓低結束時可能停用 AVAudioSession 導致引擎停止，故每拍前確認並必要時重啟
    private func ensureEngineRunning() -> Bool {
        guard configureIfNeeded() else { return false }
        if engine.isRunning { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
            engine.prepare()
            try engine.start()
            return true
        } catch {
            print("ErgMetronomeBeeper start failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 880Hz 正弦波，頭尾 5ms 線性淡入淡出避免爆音
    private static func makeBeepBuffer(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(sampleRate * durationSec)
        guard frameCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = frameCount
        let total = Int(frameCount)
        let fadeFrames = max(1.0, sampleRate * 0.005)
        for i in 0..<total {
            let t = Double(i) / sampleRate
            let edge = Double(min(i, total - 1 - i))
            let envelope = min(1.0, edge / fadeFrames)
            channel[i] = Float(sin(2.0 * Double.pi * frequencyHz * t) * 0.6 * envelope)
        }
        return buf
    }
}

// MARK: - Finished Item

/// 結束摘要 sheet 的 item 包裝（ErgSessionSummary 本身不需 Identifiable）
struct ErgFinishedItem: Identifiable {
    let id = UUID()
    let summary: ErgSessionSummary
}

// MARK: - Dashboard View

@MainActor
struct ErgDashboardView: View {
    @EnvironmentObject var dataStore: DataStore
    @Binding var currentRoute: AppRoute

    @StateObject private var controller: ErgSessionController
    @StateObject private var link: ErgWatchLink
    @StateObject private var ftms: ErgFTMSManager
    @StateObject private var audio: TrainingAudioManager
    @StateObject private var healthKit: HealthKitHeartRateManager

    /// 從課表帶入的龍舟課表（待機可移除）；只在「開始」時交給控制器
    @State private var workoutPlan: WorkoutPlan?
    /// 使用者偏好（變更即存檔並同步控制器 / 手錶）
    @State private var prefs: ErgPreferences
    @State private var beeper: ErgMetronomeBeeper
    @State private var tickTimer: Timer?

    @State private var showEndDialog = false
    @State private var showDiscardAlert = false
    @State private var showDistanceAlert = false
    @State private var distanceInput: String = ""
    @State private var finished: ErgFinishedItem?

    private let manualTapHaptic = UIImpactFeedbackGenerator(style: .light)

    @MainActor
    init(currentRoute: Binding<AppRoute>, workoutPlan: WorkoutPlan? = nil) {
        let loaded = ErgPreferences.load()
        self._currentRoute = currentRoute
        self._workoutPlan  = State(initialValue: workoutPlan)
        self._prefs        = State(initialValue: loaded)
        self._beeper       = State(initialValue: ErgMetronomeBeeper())
        self._controller   = StateObject(wrappedValue: ErgSessionController(preferences: loaded))
        self._link         = StateObject(wrappedValue: ErgWatchLink())
        self._ftms         = StateObject(wrappedValue: ErgFTMSManager())
        self._audio        = StateObject(wrappedValue: TrainingAudioManager(dynamicDucking: true))
        self._healthKit    = StateObject(wrappedValue: HealthKitHeartRateManager())
    }

    private var isActive: Bool {
        controller.state == .running || controller.state == .paused
    }

    // MARK: Body

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ScrollView {
                    VStack(spacing: 14) {
                        if isActive {
                            activeContent
                        } else {
                            standbyContent
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                if isActive {
                    controlBar
                }
            }
        }
        .onAppear { handleAppear() }
        .onDisappear { handleDisappear() }
        .onChange(of: prefs) { oldValue, newValue in
            handlePreferencesChange(old: oldValue, new: newValue)
        }
        .onChange(of: controller.state) { _, newState in
            updateIdleTimer(for: newState)
        }
        .onReceive(healthKit.$heartRate) { bpm in
            // HealthKit 心率（手錶 workout 寫入）作為最低優先備援；手錶 / FTMS 新鮮時由控制器優先採用
            guard bpm > 0 else { return }
            controller.ingestHeartRate(bpm: bpm, source: .healthKit, at: Date())
        }
        .confirmationDialog("結束本次測功儀訓練？", isPresented: $showEndDialog, titleVisibility: .visible) {
            Button("結束並查看摘要") { finishSession() }
            Button("取消", role: .cancel) {}
        }
        .alert("放棄本次紀錄？", isPresented: $showDiscardAlert) {
            Button("放棄", role: .destructive) { discardSession() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本次測功儀訓練資料將不會儲存。")
        }
        .alert("手動校正距離", isPresented: $showDistanceAlert) {
            TextField("公尺", text: $distanceInput)
                .keyboardType(.decimalPad)
            Button("套用") { applyDistanceInput() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("輸入測功儀螢幕顯示的累計距離（公尺）。之後依槳數 × 每槳距離繼續估算。")
        }
        .sheet(item: $finished) { item in
            ErgFinishSheet(
                summary: item.summary,
                onSave: { saveFinished(item.summary) },
                onDontSave: { dontSaveFinished() }
            )
            .interactiveDismissDisabled(true)
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack {
            if !isActive && finished == nil {
                Button(action: { currentRoute = .dashboard }) {
                    Image(systemName: "chevron.left")
                        .font(.title3.bold())
                        .foregroundStyle(.orange)
                }
            } else {
                // 進行中不可離開：場次綁定本畫面生命週期
                Image(systemName: "chevron.left")
                    .font(.title3.bold())
                    .foregroundStyle(Color.clear)
            }
            Spacer()
            Label("室內測功儀", systemImage: "figure.rower")
                .font(.headline)
                .foregroundStyle(.white)
            Spacer()
            Image(systemName: link.isReachable ? "applewatch.radiowaves.left.and.right" : "applewatch")
                .font(.title3)
                .foregroundStyle(link.isReachable ? Color.green : Color.gray)
                .accessibilityLabel(link.isReachable ? "手錶已連線" : "手錶未連線")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(white: 0.06))
    }

    // MARK: Standby

    @ViewBuilder
    private var standbyContent: some View {
        watchStatusCard
        ftmsCard
        if let plan = workoutPlan {
            WorkoutPlanStandbyCard(plan: plan, dashboardMode: .dragonBoat, onClear: { workoutPlan = nil })
        }
        settingsCard
        Button(action: startSession) {
            Label("開始", systemImage: "play.fill")
                .font(.title3.bold())
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color.orange))
        }
        .buttonStyle(.plain)
        calibrationFooter
    }

    private var watchStatusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("手錶感應（主要槳頻來源）", systemImage: "applewatch")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            if !link.isSupported {
                Text("此裝置不支援 Apple Watch 連線，請使用手動點按或藍牙 FTMS。")
                    .font(.caption).foregroundStyle(.yellow)
            } else {
                statusLine("已配對 Apple Watch", ok: link.isPaired)
                statusLine("手錶已安裝 App", ok: link.isWatchAppInstalled)
                statusLine("即時連線", ok: link.isReachable)
                if !link.isPaired {
                    Text("未配對手錶：可改用手動點按或藍牙 FTMS 計槳。")
                        .font(.caption2).foregroundStyle(.gray)
                } else if !link.isWatchAppInstalled {
                    Text("請在手錶上安裝本 App 以啟用槳頻感應。")
                        .font(.caption2).foregroundStyle(.gray)
                } else if !link.isReachable {
                    Text("請在手錶上開啟本 App；開始後指令會在手錶可連線時送達。")
                        .font(.caption2).foregroundStyle(.gray)
                }
            }
            if controller.foreignWatchSessionActive {
                Text("手錶上有一場獨立開始的測功儀紀錄進行中，本機不會自動接續。請先在手錶結束，或直接在本機開始新場次。")
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1)))
    }

    private func statusLine(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(ok ? Color.green : Color.gray)
            Text(title)
                .font(.caption)
                .foregroundStyle(ok ? Color.white : Color.gray)
        }
    }

    private var ftmsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("藍牙測功儀（FTMS）", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                Spacer()
                Text(ftms.deviceName ?? ftms.stateLabel)
                    .font(.caption)
                    .foregroundStyle(ftms.isConnected ? Color.green : Color.gray)
                    .lineLimit(1)
            }
            Button(action: toggleFTMS) {
                Text(ftms.isConnected || ftms.isScanning ? "中斷 / 停止搜尋" : "搜尋測功儀")
                    .font(.caption.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(ftms.isConnected || ftms.isScanning ? Color.gray : Color.orange))
            }
            .buttonStyle(.plain)
            Text("多數龍舟測功儀沒有藍牙輸出；只有支援標準 FTMS Rower 的機種能連線並提供槳頻、距離與功率。找不到裝置屬正常，請改用手錶感應或手動點按。")
                .font(.caption2)
                .foregroundStyle(.gray)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1)))
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("設定", systemImage: "slider.horizontal.3")
                .font(.caption.bold())
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 4) {
                Text("手錶偵測靈敏度").font(.caption).foregroundStyle(.gray)
                Picker("靈敏度", selection: $prefs.sensitivity) {
                    ForEach(ErgSensitivity.allCases) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("手錶配戴").font(.caption).foregroundStyle(.gray)
                Picker("配戴手", selection: $prefs.wrist) {
                    ForEach(ErgWristSide.allCases) { w in
                        Text(w.displayName).tag(w)
                    }
                }
                .pickerStyle(.segmented)
            }

            Divider().background(Color.gray.opacity(0.3))

            Stepper(value: metersPerStrokeBinding, in: ErgPreferences.metersPerStrokeRange, step: 0.1) {
                Text(String(format: "每槳距離 %.1f m", prefs.metersPerStroke))
                    .font(.subheadline).foregroundStyle(.white)
            }
            Text("無 FTMS 時距離 = 槳數 × 每槳距離，屬估算值；可在訓練中依測功儀螢幕手動校正。")
                .font(.caption2).foregroundStyle(.gray)
                .fixedSize(horizontal: false, vertical: true)

            Divider().background(Color.gray.opacity(0.3))

            Toggle(isOn: targetDistanceEnabled) {
                Text("目標距離").font(.subheadline).foregroundStyle(.white)
            }
            if prefs.targetDistanceMeters != nil {
                Stepper(value: targetDistanceBinding, in: 100...42_000, step: 100) {
                    Text("\(Int(targetDistanceBinding.wrappedValue)) m")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.cyan)
                }
            }

            Toggle(isOn: targetDurationEnabled) {
                Text("目標時間").font(.subheadline).foregroundStyle(.white)
            }
            if prefs.targetDurationSec != nil {
                Stepper(value: targetDurationMinutesBinding, in: 1...300, step: 1) {
                    Text("\(targetDurationMinutesBinding.wrappedValue) 分鐘")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.cyan)
                }
            }

            Divider().background(Color.gray.opacity(0.3))

            Toggle(isOn: $prefs.metronomeEnabled) {
                Text("節拍器").font(.subheadline).foregroundStyle(.white)
            }
            if prefs.metronomeEnabled {
                Stepper(value: $prefs.metronomeSPM, in: ErgPreferences.metronomeSPMRange, step: 1) {
                    Text("目標槳頻 \(prefs.metronomeSPM) SPM")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.purple)
                }
                Toggle(isOn: $prefs.metronomeHaptic) {
                    Text("震動").font(.subheadline).foregroundStyle(.white)
                }
                Text("嗶聲與音樂混音；語音播報期間暫停嗶聲（震動照常）。")
                    .font(.caption2).foregroundStyle(.gray)
            }
        }
        .tint(.orange)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1)))
    }

    private var calibrationFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("手錶感應配戴與校準", systemImage: "info.circle")
                .font(.caption.bold())
                .foregroundStyle(.gray)
            Text("• 手錶戴緊、錶面朝外，避免划槳時晃動。")
            Text("• 漏算槳數時調高靈敏度；多算（例如回槳或晃動被計入）時調低。")
            Text("• 偵測參數尚待真機校準，初期請對照測功儀螢幕的槳數確認準確度。")
            Text("• 手動點按：無手錶、無 FTMS 時每划一槳點一下大按鈕。手機不做加速度偵測——測功儀訓練時手機多放在支架看儀表板，拿在手上揮動不安全也不切實際。手錶或 FTMS 有資料時以感測器為準，點按不覆蓋。")
        }
        .font(.caption2)
        .foregroundStyle(.gray)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.07)))
    }

    // MARK: Active

    @ViewBuilder
    private var activeContent: some View {
        if controller.state == .paused {
            Text("已暫停")
                .font(.headline)
                .foregroundStyle(.yellow)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.yellow.opacity(0.15)))
        }

        HStack(spacing: 10) {
            ErgMetricTile(label: "槳頻", value: spmText, unit: "SPM", color: .purple, large: true)
            ErgMetricTile(label: "時間", value: RunFormat.duration(controller.movingSec), unit: "", color: .white, large: true)
        }
        HStack(spacing: 10) {
            ErgMetricTile(label: "距離", value: String(format: "%.0f", controller.distanceMeters), unit: "m",
                          color: .cyan, large: false,
                          caption: controller.distanceSource.label,
                          captionColor: controller.distanceSource.isEstimated ? .yellow : .green)
            ErgMetricTile(label: "心率", value: controller.heartRateBpm.map { "\($0)" } ?? "--", unit: "bpm",
                          color: HRZone.zone(for: controller.heartRateBpm ?? 0).color, large: false)
            ErgMetricTile(label: "槳數", value: "\(controller.displayCount)", unit: "", color: .white, large: false)
        }

        sourceRow

        if controller.powerWatts != nil || controller.paceSecPer500m != nil {
            HStack(spacing: 10) {
                ErgMetricTile(label: "功率", value: controller.powerWatts.map { "\($0)" } ?? "--", unit: "W",
                              color: .green, large: false)
                ErgMetricTile(label: "500m 配速", value: RunFormat.pace(controller.paceSecPer500m), unit: "/500m",
                              color: .orange, large: false)
            }
        }

        targetProgress

        if let progress = controller.workoutProgress {
            WorkoutProgressView(progress: progress,
                                isSessionActive: isActive,
                                onSkip: { controller.skipWorkoutSegment(now: Date()) },
                                onEndEarly: { controller.endWorkoutEarly(now: Date()) })
        }

        metronomeRow

        manualStrokeButton

        if controller.distanceSource != .ftms {
            Button(action: {
                distanceInput = String(format: "%.0f", controller.distanceMeters)
                showDistanceAlert = true
            }) {
                Label("手動校正距離", systemImage: "ruler")
                    .font(.subheadline.bold())
                    .foregroundStyle(.cyan)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.1)))
            }
            .buttonStyle(.plain)
        }

        if controller.foreignWatchSessionActive {
            Text("手錶上另有獨立場次進行中，該場資料不會併入本次紀錄。")
                .font(.caption2)
                .foregroundStyle(.yellow)
        }
    }

    private var spmText: String {
        guard let v = controller.displaySPM, v.isFinite else { return "--" }
        return String(format: "%.0f", v)
    }

    private var sourceRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.path")
                .foregroundStyle(.gray)
            Text("計槳來源：\(controller.activeStrokeSource?.displayName ?? "等待槳頻…")")
                .font(.caption)
                .foregroundStyle(.white)
            Spacer()
            if ftms.isConnected {
                Text("FTMS 已連線")
                    .font(.caption2).foregroundStyle(.green)
            } else if link.isReachable {
                Text("手錶已連線")
                    .font(.caption2).foregroundStyle(.green)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }

    @ViewBuilder
    private var targetProgress: some View {
        if let target = prefs.targetDistanceMeters, target > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("目標距離 \(Int(target)) m")
                        .font(.caption).foregroundStyle(.gray)
                    Spacer()
                    if controller.targetDistanceReached {
                        Text("已達成").font(.caption.bold()).foregroundStyle(.green)
                    }
                }
                ProgressView(value: min(1.0, max(0.0, controller.distanceMeters / target)))
                    .tint(.cyan)
            }
        }
        if let target = prefs.targetDurationSec, target > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("目標時間 \(RunFormat.duration(target))")
                        .font(.caption).foregroundStyle(.gray)
                    Spacer()
                    if controller.targetDurationReached {
                        Text("已達成").font(.caption.bold()).foregroundStyle(.green)
                    }
                }
                ProgressView(value: min(1.0, max(0.0, controller.movingSec / target)))
                    .tint(.orange)
            }
        }
    }

    private var metronomeRow: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $prefs.metronomeEnabled) {
                Label("節拍器", systemImage: "metronome")
                    .font(.subheadline)
                    .foregroundStyle(.white)
            }
            .tint(.purple)
            .fixedSize()
            Spacer()
            Button(action: { adjustMetronomeSPM(by: -1) }) {
                Image(systemName: "minus.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.purple)
            Text("\(prefs.metronomeSPM)")
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(.white)
                .frame(minWidth: 40)
            Button(action: { adjustMetronomeSPM(by: 1) }) {
                Image(systemName: "plus.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.purple)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }

    private var manualStrokeButton: some View {
        Button(action: tapManualStroke) {
            VStack(spacing: 4) {
                Image(systemName: "hand.tap.fill")
                    .font(.system(size: 34))
                Text("手動計槳（每划一槳點一下）")
                    .font(.subheadline.bold())
            }
            .foregroundStyle(controller.state == .running ? Color.black : Color.gray)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .background(RoundedRectangle(cornerRadius: 18)
                .fill(controller.state == .running ? Color.orange : Color(white: 0.15)))
        }
        .buttonStyle(.plain)
        .disabled(controller.state != .running)
    }

    private var controlBar: some View {
        HStack(spacing: 12) {
            Button(action: { showDiscardAlert = true }) {
                Image(systemName: "trash")
                    .font(.title3)
                    .foregroundStyle(.red)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color(white: 0.12)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("放棄")

            Button(action: togglePause) {
                Label(controller.state == .running ? "暫停" : "繼續",
                      systemImage: controller.state == .running ? "pause.fill" : "play.fill")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(RoundedRectangle(cornerRadius: 14)
                        .fill(controller.state == .running ? Color.yellow : Color.green))
            }
            .buttonStyle(.plain)

            Button(action: { showEndDialog = true }) {
                Label("結束", systemImage: "stop.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.red))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(white: 0.06))
    }

    // MARK: Bindings

    private var metersPerStrokeBinding: Binding<Double> {
        Binding<Double>(
            get: { prefs.metersPerStroke },
            set: { newValue in prefs.metersPerStroke = (newValue * 10).rounded() / 10 }
        )
    }

    private var targetDistanceEnabled: Binding<Bool> {
        Binding<Bool>(
            get: { prefs.targetDistanceMeters != nil },
            set: { on in prefs.targetDistanceMeters = on ? 2000 : nil }
        )
    }

    private var targetDistanceBinding: Binding<Double> {
        Binding<Double>(
            get: { prefs.targetDistanceMeters ?? 2000 },
            set: { newValue in prefs.targetDistanceMeters = newValue }
        )
    }

    private var targetDurationEnabled: Binding<Bool> {
        Binding<Bool>(
            get: { prefs.targetDurationSec != nil },
            set: { on in prefs.targetDurationSec = on ? 1200 : nil }
        )
    }

    private var targetDurationMinutesBinding: Binding<Int> {
        Binding<Int>(
            get: { Int(((prefs.targetDurationSec ?? 1200) / 60).rounded()) },
            set: { minutes in prefs.targetDurationSec = Double(max(1, minutes)) * 60 }
        )
    }

    // MARK: Lifecycle

    private func handleAppear() {
        let c = controller
        let a = audio
        let b = beeper

        link.onUpdate = { msg in
            MainActor.assumeIsolated {
                // 全部轉交控制器，由 ErgWatchUpdateGate 判定場次 / 槳數倒退 / 手錶獨立場次提示
                _ = c.ingestWatchUpdate(msg, now: Date())
            }
        }
        link.activate()

        ftms.onData = { data in
            MainActor.assumeIsolated {
                c.ingestFTMS(data, now: Date())
            }
        }

        controller.onAnnouncement = { text, priority in
            MainActor.assumeIsolated {
                // 播報前先停節拍器，避免 AVAudioEngine 佔住 AVAudioSession 妨礙動態壓低
                b.stop()
                a.speak(text, priority: priority)
            }
        }
        controller.onMetronomeBeat = { [weak c] in
            MainActor.assumeIsolated {
                let useHaptic = c?.preferences.metronomeHaptic ?? true
                // TTS 播報中跳過嗶聲，避免蓋過語音（震動照常）
                b.beat(playSound: !a.isSpeaking, useHaptic: useHaptic)
            }
        }

        healthKit.requestAuthorization()
        // 待機不預熱節拍器（避免佔住 AVAudioSession），僅進行中重進畫面且非播報中才預熱
        if controller.state == .running && prefs.metronomeEnabled && !audio.isSpeaking {
            beeper.prepare()
        }
        manualTapHaptic.prepare()
        startTimer()
        updateIdleTimer(for: controller.state)
    }

    /// 離開畫面：停 timer、恢復自動鎖定、停節拍器與感測器。
    /// 進行中時 UI 不提供離開入口；若仍因系統因素消失，不主動結束場次（資料保留在控制器），但節拍器停止。
    private func handleDisappear() {
        stopTimer()
        UIApplication.shared.isIdleTimerDisabled = false
        beeper.stop()
        audio.stopSpeaking()
        healthKit.stop()
        if !isActive {
            ftms.stop()
        }
    }

    private func startTimer() {
        tickTimer?.invalidate()
        let c = controller
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                c.tick(now: Date())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// 進行中（含暫停）保持螢幕常亮；結束 / 待機恢復自動鎖定
    private func updateIdleTimer(for state: ErgSessionState) {
        UIApplication.shared.isIdleTimerDisabled = (state == .running || state == .paused)
    }

    // MARK: Actions

    private func startSession() {
        guard controller.state == .idle || controller.state == .finished else { return }
        let now = Date()
        // 播開始 / 首段語音前先停節拍器且不預熱（避免搶 AVAudioSession，等下一拍自行 ensure）
        beeper.stop()
        guard controller.start(plan: workoutPlan, now: now), let id = controller.sessionID else { return }
        link.send(command: .start(sessionID: id,
                                  sensitivity: prefs.sensitivity,
                                  wrist: prefs.wrist,
                                  sentAt: now))
        // 依課表執行時控制器已播報第 1 段；自由划才播「開始」
        if controller.workoutProgress == nil {
            audio.speak("開始", priority: .high)
        }
    }

    private func togglePause() {
        let now = Date()
        guard let id = controller.sessionID else { return }
        switch controller.state {
        case .running:
            controller.pause(now: now)
            beeper.stop()
            link.send(command: .pause(sessionID: id, sentAt: now))
        case .paused:
            controller.resume(now: now)
            if prefs.metronomeEnabled && !audio.isSpeaking { beeper.prepare() }
            link.send(command: .resume(sessionID: id, sentAt: now))
        case .idle, .finished:
            break
        }
    }

    private func finishSession() {
        let now = Date()
        let id = controller.sessionID
        guard let summary = controller.finish(now: now) else { return }
        if let id {
            link.send(command: .stop(sessionID: id, sentAt: now))
        }
        beeper.stop()
        finished = ErgFinishedItem(summary: summary)
    }

    private func discardSession() {
        let now = Date()
        if let id = controller.sessionID {
            link.send(command: .stop(sessionID: id, sentAt: now))
        }
        beeper.stop()
        controller.discard()
    }

    /// 儲存（冪等：同 activityUUID 已存在亦回 true）；失敗時保留摘要供重試
    private func saveFinished(_ summary: ErgSessionSummary) -> Bool {
        let ok = dataStore.saveErgActivity(points: controller.points,
                                           summary: summary,
                                           workoutSummaryJSON: controller.workoutSummaryJSON)
        if ok {
            controller.discard()
            finished = nil
        }
        return ok
    }

    private func dontSaveFinished() {
        controller.discard()
        finished = nil
    }

    private func tapManualStroke() {
        if controller.tapManualStroke(now: Date()) {
            manualTapHaptic.impactOccurred()
            manualTapHaptic.prepare()
        }
    }

    private func adjustMetronomeSPM(by delta: Int) {
        prefs.metronomeSPM = ErgMetronomeEngine.clampedSPM(prefs.metronomeSPM + delta)
    }

    private func toggleFTMS() {
        if ftms.isConnected || ftms.isScanning {
            ftms.stop()
        } else {
            ftms.startScanning()
        }
    }

    private func applyDistanceInput() {
        let normalized = distanceInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let meters = Double(normalized), meters.isFinite, meters >= 0,
              meters <= ErgPreferences.maxTargetDistanceMeters else { return }
        controller.setManualDistance(meters, now: Date())
    }

    /// 偏好變更：夾範圍 → 存檔 → 同步控制器（節拍器即時生效）→ 靈敏度 / 手別同步手錶
    private func handlePreferencesChange(old: ErgPreferences, new: ErgPreferences) {
        let clamped = new.clamped()
        if clamped != new {
            prefs = clamped   // 觸發下一次 onChange 再處理
            return
        }
        clamped.save()
        controller.updatePreferences(clamped, now: Date())

        let activeID: UUID? = isActive ? controller.sessionID : nil
        if old.sensitivityRaw != clamped.sensitivityRaw {
            link.send(command: .setSensitivity(clamped.sensitivity, sessionID: activeID))
        }
        if old.wristRaw != clamped.wristRaw {
            link.send(command: .setWrist(clamped.wrist, sessionID: activeID))
        }
        if clamped.metronomeEnabled && !old.metronomeEnabled {
            if controller.state == .running && !audio.isSpeaking {
                beeper.prepare()
            }
        } else if !clamped.metronomeEnabled && old.metronomeEnabled {
            beeper.stop()
        }
    }
}

// MARK: - Metric Tile

struct ErgMetricTile: View {
    let label: String
    let value: String
    let unit: String
    let color: Color
    var large: Bool = false
    var caption: String? = nil
    var captionColor: Color = .gray

    var body: some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.gray)
            HStack(alignment: .lastTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: large ? 56 : 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(.gray)
                }
            }
            if let caption {
                Text(caption)
                    .font(.caption2.bold())
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, large ? 14 : 10)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1)))
    }
}

// MARK: - Finish Sheet

/// 結束摘要：儲存 / 不儲存。儲存失敗時留在本頁可重試。
struct ErgFinishSheet: View {
    let summary: ErgSessionSummary
    let onSave: () -> Bool
    let onDontSave: () -> Void

    @State private var saveFailed = false
    @State private var confirmDontSave = false

    private var avgSPMText: String {
        guard let v = summary.averageSPM, v.isFinite else { return "--" }
        return String(format: "%.0f", v)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("測功儀訓練完成", systemImage: "figure.rower")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                if let name = summary.workoutName {
                    Label(name, systemImage: "list.bullet.clipboard")
                        .font(.caption).foregroundStyle(.orange)
                }

                HStack(spacing: 10) {
                    ErgMetricTile(label: "時間", value: RunFormat.duration(summary.movingSec), unit: "", color: .white)
                    ErgMetricTile(label: "距離", value: String(format: "%.0f", summary.distanceMeters), unit: "m",
                                  color: .cyan, caption: summary.distanceSource.label,
                                  captionColor: summary.isEstimatedDistance ? .yellow : .green)
                }
                HStack(spacing: 10) {
                    ErgMetricTile(label: "槳數", value: "\(summary.strokeCount)", unit: "", color: .white)
                    ErgMetricTile(label: "均槳頻", value: avgSPMText, unit: "spm", color: .purple)
                    ErgMetricTile(label: "最高槳頻", value: summary.maxSPM > 0 ? "\(summary.maxSPM)" : "--",
                                  unit: "spm", color: .purple)
                }
                HStack(spacing: 10) {
                    ErgMetricTile(label: "平均心率", value: summary.averageHeartRate > 0 ? "\(summary.averageHeartRate)" : "--",
                                  unit: "bpm", color: HRZone.zone(for: summary.averageHeartRate).color)
                    ErgMetricTile(label: "最高心率", value: summary.maxHeartRate > 0 ? "\(summary.maxHeartRate)" : "--",
                                  unit: "bpm", color: HRZone.zone(for: summary.maxHeartRate).color)
                }
                if let avgPower = summary.averagePowerWatts, avgPower.isFinite {
                    HStack(spacing: 10) {
                        ErgMetricTile(label: "平均功率", value: String(format: "%.0f", avgPower), unit: "W", color: .green)
                        ErgMetricTile(label: "最大功率", value: summary.maxPowerWatts.map { "\($0)" } ?? "--",
                                      unit: "W", color: .green)
                        if let d = summary.decouplingPercent, d.isFinite {
                            ErgMetricTile(label: "解耦", value: String(format: "%.1f", d), unit: "%", color: .orange)
                        }
                    }
                }

                Text("計槳來源：\(summary.strokeSource.displayName)")
                    .font(.caption).foregroundStyle(.gray)
                if summary.isEstimatedDistance {
                    Text(String(format: "距離為估算值（每槳 %.1f m），紀錄會標註「室內測功儀」並不計入水上龍舟統計。",
                                summary.metersPerStroke))
                        .font(.caption2).foregroundStyle(.gray)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button(action: {
                    if !onSave() { saveFailed = true }
                }) {
                    Label("儲存紀錄", systemImage: "square.and.arrow.down")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.orange))
                }
                .buttonStyle(.plain)

                Button(action: { confirmDontSave = true }) {
                    Text("不儲存")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }
            .padding(20)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("儲存失敗", isPresented: $saveFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("紀錄尚未寫入，請稍後再按一次「儲存紀錄」。")
        }
        .alert("確定不儲存？", isPresented: $confirmDontSave) {
            Button("不儲存", role: .destructive) { onDontSave() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本次測功儀訓練資料將被捨棄。")
        }
    }
}
