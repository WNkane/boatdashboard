import SwiftUI
import MapKit
#if canImport(ActivityKit)
import ActivityKit
#endif

// MARK: - Live Dashboard

struct LiveDashboardView: View {
    @EnvironmentObject var dataStore: DataStore
    @EnvironmentObject var locationManager: LocationManager
    @Binding var currentRoute: AppRoute

    let workoutPlan: WorkoutPlan?

    @State private var position: MapCameraPosition = .userLocation(
        followsHeading: true, fallback: .automatic
    )
    @State private var showSummary    = false

    // Audio
    @StateObject private var audioManager = TrainingAudioManager()

    // Device pickers
    @State private var showHRPicker      = false
    @State private var showCadencePicker = false

    // Live Activity
    #if canImport(ActivityKit)
    @State private var liveActivity: Activity<DragonBoatActivityAttributes>?
    #endif

    // Workout session
    @State private var currentIntervalIndex = 0
    @State private var intervalElapsed: TimeInterval = 0
    @State private var sessionElapsed:  TimeInterval = 0
    @State private var rideStartTime:   Date? = nil
    @State private var timer: Timer? = nil

    private var currentInterval: WorkoutInterval? {
        guard let plan = workoutPlan,
              currentIntervalIndex < plan.intervals.count
        else { return nil }
        return plan.intervals[currentIntervalIndex]
    }

    private var intervalRemaining: TimeInterval {
        guard let iv = currentInterval else { return 0 }
        return max(0, Double(iv.durationSeconds) - intervalElapsed)
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack(alignment: .center) {
                if isLandscape {
                    // ── Landscape: 地圖左 45% ／ 指標右 55% ──────────────
                    HStack(spacing: 0) {
                        Map(position: $position) {
                            if locationManager.routeCoordinates.count > 1 {
                                // 地圖航跡：模式色（龍舟 teal）
                                MapPolyline(coordinates: locationManager.routeCoordinates)
                                    .stroke(accent.color, lineWidth: 4)
                            }
                            UserAnnotation()
                        }
                        .mapControls {
                            MapUserLocationButton()
                            MapCompass()
                        }
                        .frame(width: geo.size.width * 0.45)

                        LiveMetricsView(
                            showCadencePicker: $showCadencePicker,
                            showHRPicker: $showHRPicker,
                            currentInterval: currentInterval,
                            intervalRemaining: intervalRemaining,
                            intervalIndex: currentIntervalIndex,
                            totalIntervals: workoutPlan?.intervals.count ?? 0,
                            isCompact: true
                        )
                        .frame(width: geo.size.width * 0.55)
                    }
                } else {
                    // ── Portrait: 地圖上 50% ／ 指標下 50% ───────────────
                    VStack(spacing: 0) {
                        Map(position: $position) {
                            if locationManager.routeCoordinates.count > 1 {
                                MapPolyline(coordinates: locationManager.routeCoordinates)
                                    .stroke(accent.color, lineWidth: 4)
                            }
                            UserAnnotation()
                        }
                        .mapControls {
                            MapUserLocationButton()
                            MapCompass()
                        }
                        .frame(height: geo.size.height * 0.5)

                        LiveMetricsView(
                            showCadencePicker: $showCadencePicker,
                            showHRPicker: $showHRPicker,
                            currentInterval: currentInterval,
                            intervalRemaining: intervalRemaining,
                            intervalIndex: currentIntervalIndex,
                            totalIntervals: workoutPlan?.intervals.count ?? 0,
                            isCompact: false
                        )
                        .frame(height: geo.size.height * 0.5)
                    }
                }

                // ── Top overlay: back + mute ──────────────────────────────
                VStack {
                    HStack {
                        Button(action: {
                            if locationManager.isRiding { endRide() }
                            currentRoute = .dashboard
                        }) {
                            mapControlIcon("chevron.left", color: DSColor.onSurface)
                        }
                        .padding(.leading, DSSpacing.md)
                        .padding(.top, isLandscape ? DSSpacing.md : 56)

                        Spacer()

                        Button(action: { audioManager.isMuted.toggle() }) {
                            mapControlIcon(audioManager.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                           color: audioManager.isMuted ? DSColor.secondaryText : DSColor.onSurface)
                        }
                        .padding(.trailing, isLandscape ? geo.size.width * 0.55 + DSSpacing.md : DSSpacing.md)
                        .padding(.top, isLandscape ? DSSpacing.md : 56)
                    }
                    Spacer()
                }
                .ignoresSafeArea()

                // ── Start / Stop 按鈕 ─────────────────────────────────────
                // 開始 = 模式色主按鈕；划槳中 = 危險色（結束）
                Button(action: toggleRide) {
                    Label(
                        locationManager.isRiding
                            ? "結束划槳"
                            : (workoutPlan != nil ? "開始課表" : "開始划槳"),
                        systemImage: locationManager.isRiding ? "stop.fill" : "play.fill"
                    )
                }
                .buttonStyle(locationManager.isRiding
                             ? PrimaryPillButtonStyle(tint: DSColor.danger, onTint: DSColor.onDanger, fullWidth: false)
                             : PrimaryPillButtonStyle(mode: .dragonBoat, fullWidth: false))
                .offset(
                    x: isLandscape ? geo.size.width * 0.225 : 0,
                    y: isLandscape ? geo.size.height * 0.5 - 36 : geo.size.height * 0.5 - 44
                )
            }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $showSummary) {
            RideSavedSheet(onDismiss: { showSummary = false; currentRoute = .records })
        }
        .sheet(isPresented: $showHRPicker) {
            HeartRateDevicePickerView(hrManager: locationManager.hrManager)
        }
        .sheet(isPresented: $showCadencePicker) {
            CadenceDevicePickerView(cadenceManager: locationManager.cadenceManager)
        }
        .onDisappear { stopTimer() }
        // 置於所有 sheet 之後：sheet 內容（如 RideSavedSheet、CadenceDevicePickerView）才會繼承模式色
        .dsAccent(.dragonBoat)
    }

    /// 本畫面 accent = 龍舟模式色
    private var accent: DSAccent { SportMode.dragonBoat.accent }

    /// 地圖上的浮動控制圖示：控制層使用 ultraThinMaterial（設計系統 §7.9），44pt 觸控目標
    private func mapControlIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.title3.bold())
            .foregroundStyle(color)
            .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(DSColor.hairline, lineWidth: 1))
            .contentShape(Circle())
    }

    // MARK: - Ride control

    private func toggleRide() {
        locationManager.isRiding ? endRide() : startRide()
    }

    private func startRide() {
        // 與跑步場次互斥：已有進行中場次時不啟動
        guard locationManager.startRide() else { return }
        rideStartTime = Date()
        currentIntervalIndex = 0
        intervalElapsed = 0
        sessionElapsed = 0
        audioManager.announceStart()
        if workoutPlan != nil {
            startTimer()
            // Announce first interval after "開始" finishes speaking
            if let iv = currentInterval {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    audioManager.announceNextInterval(index: 1, interval: iv)
                }
            }
        }
        startLiveActivity()
    }

    private func endRide() {
        let points = locationManager.stopRide()
        stopTimer()

        let endTime   = Date()
        let startTime = rideStartTime ?? endTime

        dataStore.saveActivity(
            points:               points,
            startTime:            startTime,
            endTime:              endTime,
            totalDistanceMeters:  locationManager.totalDistance,
            averageSpeedKmh:      locationManager.averageSpeed,
            maxSpeedKmh:          locationManager.maxSpeed,
            averageHeartRate:     locationManager.averageHeartRate,
            maxHeartRate:         locationManager.maxHeartRate,
            workoutName:          workoutPlan?.name
        )
        endLiveActivity()
        showSummary = true
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            sessionElapsed  += 1
            intervalElapsed += 1
            updateLiveActivity()

            guard let iv = currentInterval else { return }

            // Countdown beep at 3 / 2 / 1 seconds remaining
            let remaining = Double(iv.durationSeconds) - intervalElapsed
            if remaining >= 1 && remaining <= 3 {
                audioManager.playCountdown(Int(remaining))
            }

            if intervalElapsed >= Double(iv.durationSeconds) {
                intervalElapsed = 0
                currentIntervalIndex += 1

                if let plan = workoutPlan, currentIntervalIndex >= plan.intervals.count {
                    audioManager.announceFinish()
                    endRide()
                } else if let nextIv = currentInterval {
                    audioManager.announceNextInterval(
                        index: currentIntervalIndex + 1,
                        interval: nextIv
                    )
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Live Activity

    private func startLiveActivity() {
        #if canImport(ActivityKit)
        // 互斥保險：開始龍舟 Live Activity 前先清理任何殘留的跑步 Live Activity
        locationManager.runningLiveActivity.endAllOrphans()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let zone = HRZone.zone(for: locationManager.heartRate)
        let initialState = DragonBoatActivityAttributes.ContentState(
            speedKmh:                locationManager.speed,
            heartRate:               locationManager.heartRate,
            hrZoneName:              zone.name,
            hrZoneColorHex:          zone.colorHex,
            cadenceSpm:              locationManager.cadence,
            elapsedSeconds:          Int(sessionElapsed),
            distanceKm:              locationManager.totalDistance / 1000,
            intervalIndex:           currentIntervalIndex,
            totalIntervals:          workoutPlan?.intervals.count ?? 0,
            intervalRemainingSeconds: Int(intervalRemaining)
        )
        let attrs = DragonBoatActivityAttributes(
            workoutName: workoutPlan?.name,
            startTime:   rideStartTime ?? Date()
        )
        do {
            liveActivity = try Activity.request(
                attributes: attrs,
                content: .init(state: initialState, staleDate: nil)
            )
        } catch {
            // Live Activity not available (simulator / older OS) — silently skip
        }
        #endif
    }

    private func updateLiveActivity() {
        #if canImport(ActivityKit)
        guard let activity = liveActivity else { return }
        let zone = HRZone.zone(for: locationManager.heartRate)
        let state = DragonBoatActivityAttributes.ContentState(
            speedKmh:                locationManager.speed,
            heartRate:               locationManager.heartRate,
            hrZoneName:              zone.name,
            hrZoneColorHex:          zone.colorHex,
            cadenceSpm:              locationManager.cadence,
            elapsedSeconds:          Int(sessionElapsed),
            distanceKm:              locationManager.totalDistance / 1000,
            intervalIndex:           currentIntervalIndex,
            totalIntervals:          workoutPlan?.intervals.count ?? 0,
            intervalRemainingSeconds: Int(intervalRemaining)
        )
        Task {
            await activity.update(.init(state: state, staleDate: nil))
        }
        #endif
    }

    private func endLiveActivity() {
        #if canImport(ActivityKit)
        guard let activity = liveActivity else { return }
        Task {
            await activity.end(.init(state: activity.content.state, staleDate: nil), dismissalPolicy: .immediate)
        }
        liveActivity = nil
        #endif
    }
}

// MARK: - Live Metrics View

struct LiveMetricsView: View {
    @EnvironmentObject var locationManager: LocationManager
    @Binding var showCadencePicker: Bool
    @Binding var showHRPicker: Bool

    let currentInterval: WorkoutInterval?
    let intervalRemaining: TimeInterval
    let intervalIndex: Int
    let totalIntervals: Int
    var isCompact: Bool = false

    var body: some View {
        ZStack {
            DSColor.background.ignoresSafeArea()

            VStack(spacing: 0) {
                // Speed（hero：模式色）
                MetricTile(label: "時速",
                           value: String(format: "%.1f", locationManager.speed),
                           unit: "km/h",
                           accent: SportMode.dragonBoat.accentColor,
                           size: isCompact ? .large : .hero,
                           showsBackground: false,
                           alignment: .center)
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.top, isCompact ? DSSpacing.xs : DSSpacing.sm)

                DSDivider()
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.vertical, isCompact ? DSSpacing.xxs : DSSpacing.xs)

                // 2-column grid: 槳頻 | 心率區間
                HStack(spacing: DSSpacing.xxs) {
                    CadenceMetricCell(
                        spm: locationManager.cadence,
                        state: locationManager.cadenceManager.connectionState,
                        isCompact: isCompact
                    )
                    .onTapGesture { showCadencePicker = true }
                    .frame(maxWidth: .infinity)

                    Rectangle()
                        .fill(DSColor.hairline)
                        .frame(width: 1, height: isCompact ? 50 : 70)
                        .accessibilityHidden(true)

                    HRZoneCell(
                        bpm: locationManager.heartRate,
                        state: locationManager.hrManager.connectionState,
                        isCompact: isCompact
                    )
                    .onTapGesture { showHRPicker = true }
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, DSSpacing.xs)

                // Weather row
                WeatherStatusRow(weather: locationManager.stationWeather)
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.top, DSSpacing.xxs / 2)

                // Workout interval bar
                if let interval = currentInterval {
                    DSDivider()
                        .padding(.horizontal, DSSpacing.md)
                        .padding(.vertical, isCompact ? DSSpacing.xxs : DSSpacing.xs)
                    WorkoutIntervalBar(
                        targetHeartRate: interval.targetHeartRate,
                        currentHeartRate: locationManager.heartRate,
                        intervalRemaining: intervalRemaining,
                        intervalIndex: intervalIndex,
                        totalIntervals: totalIntervals
                    )
                    .padding(.horizontal, DSSpacing.sm)
                }

                Spacer()
            }
        }
    }
}

// MARK: - Metric Cell (shared within this module)

struct MetricCell: View {
    let value: String
    let unit: String
    let label: String
    let color: Color
    var isCompact: Bool = false

    var body: some View {
        VStack(spacing: DSSpacing.xxs / 2) {
            Text(label).font(DSFont.label).foregroundStyle(DSColor.secondaryText)
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(value)
                    .font(isCompact ? DSFont.displayScaled : DSFont.display)
                    .foregroundStyle(color)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text(unit).font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
            }
        }
        .padding(.vertical, isCompact ? DSSpacing.xxs : DSSpacing.xs)
    }
}

/// BLE 連線狀態點顏色（功能色固定語意）
private func bleStatusDotColor(_ state: HRConnectionState) -> Color {
    switch state {
    case .connected:  return DSColor.success
    case .connecting: return DSColor.warning
    case .scanning:   return DSColor.info
    default:          return DSColor.tertiaryText
    }
}

// MARK: - Cadence Metric Cell (with BLE status dot)

struct CadenceMetricCell: View {
    let spm: Int
    let state: HRConnectionState
    var isCompact: Bool = false

    private var dotColor: Color { bleStatusDotColor(state) }

    var body: some View {
        VStack(spacing: DSSpacing.xxs / 2) {
            HStack(spacing: DSSpacing.xxs) {
                Text("槳頻").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Circle().fill(dotColor).frame(width: 6, height: 6)
            }
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(spm > 0 ? "\(spm)" : "--")
                    .font(isCompact ? DSFont.displayScaled : DSFont.display)
                    .foregroundStyle(spm > 0 ? DSColor.onSurface : DSColor.tertiaryText)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text("spm").font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
            }
        }
        .padding(.vertical, isCompact ? DSSpacing.xxs : DSSpacing.xs)
        .frame(minHeight: DSSize.minTouchTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - Heart Rate Zone Cell (with BLE status dot + zone badge)

struct HRZoneCell: View {
    let bpm: Int
    let state: HRConnectionState
    var isCompact: Bool = false

    private var zone: HRZone { HRZone.zone(for: bpm) }

    private var dotColor: Color { bleStatusDotColor(state) }
    private var zoneColor: Color { DSColor.heartRateZone(zone) }

    var body: some View {
        VStack(spacing: DSSpacing.xxs) {
            // Label + BLE dot
            HStack(spacing: DSSpacing.xxs) {
                Text("心率").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Circle().fill(dotColor).frame(width: 6, height: 6)
            }

            // Zone badge
            if bpm > 0 {
                DSTag(text: "\(zone.label) \(zone.name)", tint: zoneColor)
            }

            // BPM value
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                Text(bpm > 0 ? "\(bpm)" : "--")
                    .font(isCompact ? DSFont.displayScaled : DSFont.display)
                    .foregroundStyle(bpm > 0 ? zoneColor : DSColor.tertiaryText)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text("bpm").font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
            }

            // Source badge
            if let sourceLabel = sourceBadgeLabel {
                Text(sourceLabel)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
            }
        }
        .padding(.vertical, isCompact ? DSSpacing.xxs : DSSpacing.xs)
        .frame(maxWidth: .infinity, minHeight: DSSize.minTouchTarget)
        // 有心率時以 surface 為底（DSTag 預設疊色在 surface 上達標），區間色改由外框辨識，避免雙層疊色
        .background {
            if bpm > 0 {
                let shape = RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous)
                shape.fill(DSColor.surface)
                    .overlay(shape.strokeBorder(zoneColor, lineWidth: 1))
            }
        }
        .contentShape(Rectangle())
    }

    private var sourceBadgeLabel: String? {
        switch state {
        case .connected: return "BLE"
        default:
            return bpm > 0 ? "Apple Watch" : nil
        }
    }
}

// MARK: - Workout Interval Bar (HR-based)

struct WorkoutIntervalBar: View {
    let targetHeartRate: Int
    let currentHeartRate: Int
    let intervalRemaining: TimeInterval
    let intervalIndex: Int
    let totalIntervals: Int

    private var targetZone: HRZone { HRZone.zone(for: targetHeartRate) }
    private var targetZoneColor: Color { DSColor.heartRateZone(targetZone) }
    private var delta: Int { currentHeartRate - targetHeartRate }
    /// 差值色：±5 內 = success；偏高 = warning；偏低 = info
    private var statusColor: Color {
        abs(delta) <= 5 ? DSColor.success : (delta > 0 ? DSColor.warning : DSColor.info)
    }

    private var remainingFormatted: String {
        let m = Int(intervalRemaining) / 60
        let s = Int(intervalRemaining) % 60
        return String(format: "%d:%02d", m, s)
    }

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            // Target HR + Zone badge
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text("目標心率").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xxs) {
                    Text("\(targetHeartRate)")
                        .font(DSFont.displayScaled)
                        .foregroundStyle(targetZoneColor)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("bpm").font(DSFont.unit).foregroundStyle(DSColor.secondaryText).fixedSize()
                }
                DSTag(text: "\(targetZone.label) \(targetZone.name)", tint: targetZoneColor)
            }

            // Delta
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text("差值").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(currentHeartRate > 0 ? String(format: "%+d", delta) : "--")
                    .font(DSFont.titleSmall).monospacedDigit()
                    .foregroundStyle(currentHeartRate > 0 ? statusColor : DSColor.tertiaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            // Remaining time
            VStack(alignment: .trailing, spacing: DSSpacing.xxs / 2) {
                Text("剩餘時間").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(remainingFormatted)
                    .font(DSFont.displayScaled)
                    .foregroundStyle(DSColor.onSurface)
                    .lineLimit(1).minimumScaleFactor(0.6)
            }

            // Progress ring
            VStack(spacing: DSSpacing.xxs / 2) {
                Text("\(intervalIndex + 1)/\(totalIntervals)")
                    .font(DSFont.caption).monospacedDigit().foregroundStyle(DSColor.secondaryText)
                ZStack {
                    Circle().stroke(targetZoneColor.opacity(0.2), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: totalIntervals > 0 ? Double(intervalIndex) / Double(totalIntervals) : 0)
                        .stroke(targetZoneColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 32, height: 32)
            }
        }
        .bonkCard(padding: DSSpacing.sm, level: .elevated)
    }
}

// MARK: - Cadence Device Picker

struct CadenceDevicePickerView: View {
    @ObservedObject var cadenceManager: BluetoothCadenceManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                DSColor.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    // Instructions
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Label("Bryton 踏頻器配對說明", systemImage: "info.circle")
                            .font(DSFont.label).foregroundStyle(accent.color)
                        Text("1. 裝上踏頻器並確認電池充足\n2. 轉動曲柄或晃動感應器使其喚醒\n3. 點擊下方「掃描裝置」")
                            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("支援所有 BLE CSC 標準裝置（Bryton / Garmin / Wahoo 等）")
                            .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .bonkCard()
                    .padding(DSSpacing.md)

                    DSDivider()

                    // Connected banner
                    if cadenceManager.connectionState.isConnected {
                        HStack(spacing: DSSpacing.sm) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .foregroundStyle(DSColor.success).font(.title3)
                            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                                Text(cadenceManager.connectionState.label)
                                    .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                                Text(cadenceManager.cadence > 0 ? "\(cadenceManager.cadence) spm" : "等待數據…")
                                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                            }
                            Spacer()
                            Button("斷開") { cadenceManager.disconnect() }
                                .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger,
                                                                      fullWidth: false,
                                                                      height: DSSize.pillButtonHeightCompact))
                        }
                        .bonkCard(level: .elevated)
                        .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
                            .strokeBorder(DSColor.success, lineWidth: 1))
                        .padding(DSSpacing.md)
                    }

                    // Scan controls
                    HStack {
                        Text(scanLabel).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        if case .scanning = cadenceManager.connectionState {
                            ProgressView().tint(accent.color).padding(.trailing, DSSpacing.xxs)
                            scanActionButton("停止") { cadenceManager.stopScanning() }
                        } else if !cadenceManager.connectionState.isConnected {
                            scanActionButton("掃描裝置") { cadenceManager.startScanning() }
                        }
                    }
                    .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xxs)

                    // Device list
                    if cadenceManager.discoveredDevices.isEmpty {
                        Spacer()
                        VStack(spacing: DSSpacing.sm) {
                            Image(systemName: "arrow.clockwise.circle")
                                .font(.largeTitle).foregroundStyle(DSColor.tertiaryText)
                                .accessibilityHidden(true)
                            Text("尚未發現裝置").font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                            Text("請晃動踏頻器喚醒後再掃描")
                                .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                        }
                        Spacer()
                    } else {
                        List(cadenceManager.discoveredDevices) { device in
                            HStack(spacing: DSSpacing.sm) {
                                Image(systemName: "arrow.clockwise.circle.fill")
                                    .font(.title2).foregroundStyle(accent.color)
                                VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                                    Text(device.name).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                                    Text("訊號 \(device.rssi) dBm").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                                }
                                Spacer()
                                Button("連接") {
                                    cadenceManager.connect(device)
                                    dismiss()
                                }
                                .buttonStyle(PrimaryPillButtonStyle(tint: accent.color,
                                                                    onTint: accent.onColor,
                                                                    fullWidth: false,
                                                                    height: DSSize.pillButtonHeightCompact))
                            }
                            .padding(.vertical, DSSpacing.xxs)
                            .listRowBackground(DSColor.surface)
                            .listRowSeparatorTint(DSColor.hairline)
                        }
                        .listStyle(.plain).scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("連接踏頻裝置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundStyle(accent.color)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { if !cadenceManager.connectionState.isConnected { cadenceManager.startScanning() } }
        .onDisappear { cadenceManager.stopScanning() }
    }

    /// 共用於龍舟 / 公路車：accent 取呈現端注入的環境模式色（未注入時為龍舟色）
    @Environment(\.dsAccent) private var accent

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
        switch cadenceManager.connectionState {
        case .scanning:     return "掃描 BLE CSC 裝置中…"
        case .connecting:   return "連線中…"
        case .bluetoothOff: return "請開啟藍牙"
        default:            return "附近裝置（\(cadenceManager.discoveredDevices.count) 個）"
        }
    }
}

// MARK: - Ride Saved Sheet

struct RideSavedSheet: View {
    let onDismiss: () -> Void
    /// 共用於龍舟 / 跑步 / 公路車：accent 取呈現端注入的環境模式色（未注入時為龍舟色）
    @Environment(\.dsAccent) private var accent

    var body: some View {
        NavigationStack {
            ZStack {
                DSColor.background.ignoresSafeArea()
                VStack(spacing: DSSpacing.md) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 64))   // 裝飾性大圖示（非文字）
                        .foregroundStyle(accent.color)
                        .accessibilityHidden(true)
                    Text("訓練已儲存")
                        .font(DSFont.titleSmall)
                        .foregroundStyle(DSColor.onSurface)
                    Text("前往訓練紀錄查看詳細圖表分析")
                        .font(DSFont.bodySmall)
                        .foregroundStyle(DSColor.secondaryText)
                        .multilineTextAlignment(.center)
                    Button(action: onDismiss) {
                        Text("查看紀錄")
                    }
                    .buttonStyle(PrimaryPillButtonStyle(fullWidth: false))
                    .padding(.top, DSSpacing.xs)
                }
                .padding(DSSpacing.md)
            }
            .navigationTitle("")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("關閉") { onDismiss() }.foregroundStyle(accent.color)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Weather Status Row

struct WeatherStatusRow: View {
    let weather: StationWeather?

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            if let wx = weather {
                // Temperature
                Label(String(format: "%.1f°C", wx.temperature), systemImage: "thermometer.medium")
                    .font(DSFont.label).monospacedDigit()
                    .foregroundStyle(DSColor.onSurface)

                // Wind direction + speed
                Label("\(wx.windDirectionLabel) \(String(format: "%.1f", wx.windSpeed)) m/s",
                      systemImage: "wind")
                    .font(DSFont.label).monospacedDigit()
                    .foregroundStyle(windColor(wx.windSpeed))

                // Weather description
                Text(wx.description)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)

                Spacer()

                // Station name
                Text(wx.stationName)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.tertiaryText)
            } else {
                Label("取得氣象中…", systemImage: "cloud")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                Spacer()
            }
        }
    }

    /// 風速色（功能色）：< 3 m/s 平穩 = success；< 7 m/s 注意 = warning；≥ 7 m/s = danger
    private func windColor(_ ms: Double) -> Color {
        switch ms {
        case ..<3:  return DSColor.success
        case ..<7:  return DSColor.warning
        default:    return DSColor.danger
        }
    }
}
