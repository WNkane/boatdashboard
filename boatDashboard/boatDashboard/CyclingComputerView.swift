import SwiftUI
import UIKit

/// 從車表離開時要求儀表板執行的動作（於 fullScreenCover 收起後執行，避免在 cover 上疊加 sheet / alert）
enum CyclingComputerExitAction: Equatable {
    case finishAndSave
    case discard
}

// MARK: - 臨時車表模式（公路車）

/// 大字 2x2 車表：高對比黑底、每格可切換欄位（未鎖定時點格子）、防誤觸鎖定（長按解鎖）、
/// 顯示期間螢幕常亮。不擁有場次：只讀 `CyclingSessionController` 與 `LocationManager`，
/// 暫停 / 繼續走 `LocationManager` 既有入口，結束交由儀表板既有流程（`onClose(.finishAndSave)`）。
struct CyclingComputerView: View {
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var session: CyclingSessionController
    /// nil = 單純離開車表回儀表板
    let onClose: (CyclingComputerExitAction?) -> Void

    static let unlockHoldSec: Double = 1.5

    @State private var layout = CyclingComputerLayoutStore().load()
    @State private var editingSlot: EditingSlot?
    @State private var isLocked = false
    @State private var showEndDialog = false
    @State private var lockHintVisible = false
    @State private var lockHintToken = 0
    @State private var unlockPressing = false
    @State private var unlockProgress: CGFloat = 0

    struct EditingSlot: Identifiable {
        let index: Int
        var id: Int { index }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 8) {
                statusBar
                banners
                grid
                    .allowsHitTesting(!isLocked)
                if isLocked {
                    // 佔位：鎖定時控制列由解鎖區取代（實際觸控由上層 overlay 攔截）
                    Color.clear.frame(height: 64)
                } else {
                    controls
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            if isLocked {
                lockOverlay
            }
        }
        .overlay {
            if isLocked {
                Rectangle()
                    .stroke(Color.yellow, lineWidth: 4)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        // 螢幕常亮只在車表顯示期間；欄位選單 sheet 疊在 cover 上不會觸發 onDisappear
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(item: $editingSlot) { slot in
            CyclingComputerFieldPicker(slot: slot.index, layout: layout) { field in
                layout.assign(field, toSlot: slot.index)
                CyclingComputerLayoutStore().save(layout)
            }
        }
        .confirmationDialog("結束騎乘？", isPresented: $showEndDialog, titleVisibility: .visible) {
            Button("結束並儲存") { onClose(.finishAndSave) }
            Button("放棄此紀錄", role: .destructive) { onClose(.discard) }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Snapshot

    private var snapshot: CyclingComputerSnapshot {
        guard session.isActive else { return .empty }
        return CyclingComputerSnapshot(
            threeSecPowerWatts:   session.threeSecPowerWatts,
            speedKmh:             locationManager.effectiveGPSSpeedKmh,
            heartRateBpm:         session.heartRateBpm,
            movingDurationSec:    session.movingDurationSec,
            elapsedDurationSec:   session.elapsedDurationSec,
            cadenceRpm:           session.cadence?.rpm,
            distanceMeters:       session.distanceMeters,
            normalizedPowerWatts: session.normalizedPowerWatts,
            averagePowerWatts:    session.averagePowerWatts,
            percentFTP:           session.percentFTP,
            intensityFactor:      session.intensityFactor,
            trainingStressScore:  session.trainingStressScore
        )
    }

    // MARK: - Status / banners

    private var statusColor: Color {
        switch session.phase {
        case .idle:    return .gray
        case .running: return .green
        case .paused:  return session.isAutoPaused ? .orange : .yellow
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 10, height: 10)
            Text(session.isActive ? session.statusLabel : "預覽（尚未開始騎乘）")
                .font(.headline)
                .foregroundStyle(statusColor)
            Spacer()
            if session.isMuted {
                Image(systemName: "speaker.slash.fill").foregroundStyle(.gray)
            }
            if isLocked {
                Label("已鎖定", systemImage: "lock.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.yellow)
            }
        }
    }

    @ViewBuilder
    private var banners: some View {
        if session.isAutoPaused {
            banner("自動暫停中・速度回升後自動繼續", icon: "pause.circle.fill", color: .orange)
        } else if session.isPaused {
            banner("已暫停（手動）・按「繼續」恢復記錄", icon: "pause.circle.fill", color: .yellow)
        }
        if session.autoPauseSpeedUnavailable {
            banner(CyclingSessionController.autoPauseSpeedUnavailableText,
                   icon: "location.slash.fill", color: Color(white: 0.75))
        }
        if session.isOverPowerSustained {
            banner("超過門檻 \(Int(session.overPowerThresholdWatts.rounded())) W，請降低強度",
                   icon: "exclamationmark.triangle.fill", color: .red)
        }
        if let progress = session.workoutProgress {
            workoutSummary(progress)
        }
    }

    private func banner(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline.bold())
            .foregroundStyle(.black)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(color))
    }

    /// 課表段落摘要（只讀；跳段 / 提前結束請回儀表板操作）
    private func workoutSummary(_ p: WorkoutProgress) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "list.number").foregroundStyle(.green)
            if p.isFinished {
                Text(p.isCompleted ? "課表完成" : "課表已提前結束")
            } else {
                Text("第 \(p.displayIndex)/\(p.totalSegments) 段")
                if let m = p.remainingMeters {
                    Text("剩 \(WorkoutFormat.meters(m))")
                } else if let s = p.remainingSeconds {
                    Text("剩 \(RunFormat.duration(s))")
                }
                if let cur = p.currentInterval, cur.targetHeartRate > 0 {
                    Text("目標 \(cur.targetHeartRate) bpm")
                        .foregroundStyle(HRZone.zone(for: cur.targetHeartRate).color)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.subheadline.bold().monospacedDigit())
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.12)))
    }

    // MARK: - Grid

    private var grid: some View {
        let snap = snapshot
        return GeometryReader { geo in
            let spacing: CGFloat = 8
            let w = max(0, (geo.size.width - spacing) / 2)
            let h = max(0, (geo.size.height - spacing) / 2)
            VStack(spacing: spacing) {
                HStack(spacing: spacing) {
                    cell(slot: 0, snapshot: snap).frame(width: w, height: h)
                    cell(slot: 1, snapshot: snap).frame(width: w, height: h)
                }
                HStack(spacing: spacing) {
                    cell(slot: 2, snapshot: snap).frame(width: w, height: h)
                    cell(slot: 3, snapshot: snap).frame(width: w, height: h)
                }
            }
        }
    }

    private func cell(slot: Int, snapshot snap: CyclingComputerSnapshot) -> some View {
        let field = layout.fields[slot]
        return Button {
            guard !isLocked else { return }
            editingSlot = EditingSlot(index: slot)
        } label: {
            VStack(spacing: 2) {
                HStack {
                    Text(field.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(white: 0.75))
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    if !isLocked {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption).foregroundStyle(Color(white: 0.45))
                    }
                }
                Spacer(minLength: 0)
                Text(field.formattedValue(snap))
                    .font(.system(size: 96, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor(field, snap))
                    .lineLimit(1)
                    .minimumScaleFactor(0.25)
                if !field.unit.isEmpty {
                    Text(field.unit)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(white: 0.6))
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.07)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(white: 0.25), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(field.title) \(field.formattedValue(snap)) \(field.unit)")
    }

    private func valueColor(_ field: CyclingComputerField, _ snap: CyclingComputerSnapshot) -> Color {
        switch field {
        case .power3s:
            return session.powerZone?.color ?? .white
        case .heartRate:
            guard let bpm = snap.heartRateBpm, bpm > 0 else { return .white }
            return HRZone.zone(for: bpm).color
        default:
            return .white
        }
    }

    // MARK: - Controls（未鎖定）

    private var controls: some View {
        HStack(spacing: 8) {
            controlButton("儀表板", icon: "chevron.down", fg: .white, bg: Color(white: 0.2)) {
                onClose(nil)
            }
            if session.isActive {
                controlButton(session.isPaused ? "繼續" : "暫停",
                              icon: session.isPaused ? "play.fill" : "pause.fill",
                              fg: .black, bg: session.isPaused ? .green : .yellow) {
                    session.isPaused ? locationManager.resumeCyclingAfterPause() : locationManager.pauseCycling()
                }
                controlButton("結束", icon: "stop.fill", fg: .white, bg: .red) {
                    showEndDialog = true
                }
            }
            controlButton("鎖定", icon: "lock.fill", fg: .black, bg: .white) {
                cancelLockHint()
                isLocked = true
            }
        }
        .frame(height: 64)
    }

    private func controlButton(_ title: String, icon: String, fg: Color, bg: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.title3.bold())
                Text(title).font(.caption.bold())
            }
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(bg))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Lock overlay

    /// 鎖定時攔截所有觸控：一般點擊只顯示提示；只有長按底部解鎖區 1.5 秒才解鎖
    private var lockOverlay: some View {
        VStack(spacing: 8) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { flashLockHint() }
            if lockHintVisible {
                Text("已鎖定：長按下方鎖頭 \(String(format: "%.1f", Self.unlockHoldSec)) 秒解鎖")
                    .font(.subheadline.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Color.yellow))
                    .allowsHitTesting(false)
            }
            unlockPad
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var unlockPad: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.18))
            GeometryReader { g in
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.yellow.opacity(0.55))
                    .frame(width: g.size.width * unlockProgress)
            }
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                Text(unlockPressing ? "保持按住…" : "長按解鎖")
            }
            .font(.title3.bold())
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 64)
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: Self.unlockHoldSec, maximumDistance: 40, perform: {
            unlockPressing = false
            unlockProgress = 0
            cancelLockHint()
            isLocked = false
        }, onPressingChanged: { pressing in
            unlockPressing = pressing
            if pressing {
                withAnimation(.linear(duration: Self.unlockHoldSec)) { unlockProgress = 1 }
            } else {
                withAnimation(.easeOut(duration: 0.15)) { unlockProgress = 0 }
                if isLocked { flashLockHint() }
            }
        })
        .accessibilityLabel("長按解鎖")
    }

    /// 顯示鎖定提示 2 秒。以遞增 token 判斷：只有最新一次排程能關閉提示（舊排程不會提前關掉新提示）。
    private func flashLockHint() {
        lockHintToken &+= 1
        let token = lockHintToken
        lockHintVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard token == lockHintToken else { return }
            lockHintVisible = false
        }
    }

    /// 隱藏提示並作廢所有待執行的關閉排程（鎖定 / 解鎖時呼叫）
    private func cancelLockHint() {
        lockHintToken &+= 1
        lockHintVisible = false
    }
}

// MARK: - 欄位選單

struct CyclingComputerFieldPicker: View {
    let slot: Int
    let layout: CyclingComputerLayout
    let onSelect: (CyclingComputerField) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(CyclingComputerField.allCases) { field in
                        Button {
                            onSelect(field)
                            dismiss()
                        } label: {
                            HStack {
                                Text(field.title).foregroundStyle(.white)
                                if !field.unit.isEmpty {
                                    Text(field.unit).font(.caption).foregroundStyle(.gray)
                                }
                                Spacer()
                                if layout.fields[slot] == field {
                                    Image(systemName: "checkmark").foregroundStyle(.green)
                                } else if let other = layout.fields.firstIndex(of: field) {
                                    Text("第 \(other + 1) 格（將交換）").font(.caption).foregroundStyle(.gray)
                                }
                            }
                        }
                    }
                } footer: {
                    Text("選到其他格已使用的欄位時，兩格互換。設定會保留到下次。")
                }
            }
            .navigationTitle("第 \(slot + 1) 格欄位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundStyle(.green)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
