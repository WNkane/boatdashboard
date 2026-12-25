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

    /// 本畫面 accent = 公路車模式色
    private var accent: DSAccent { SportMode.roadCycling.accent }
    /// 車表大字基準字級：2x2 格內依 GeometryReader 格高以 minimumScaleFactor 縮放，
    /// 為專用大字模式，刻意大於 DSFont.displayLarge（56）
    private var computerValueSize: CGFloat { 96 }

    var body: some View {
        ZStack {
            // 車表固定深色（高對比黑底，見下方 preferredColorScheme），background 於深色為 #000
            DSColor.background.ignoresSafeArea()

            VStack(spacing: DSSpacing.xs) {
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
            .padding(.horizontal, DSSpacing.sm)
            .padding(.vertical, DSSpacing.xs)

            if isLocked {
                lockOverlay
            }
        }
        .overlay {
            if isLocked {
                Rectangle()
                    .stroke(DSColor.warning, lineWidth: 4)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        // 例外：車表刻意固定深色（戶外陽光下黑底大字高對比、省電），不跟隨外觀設定；全 App 其他畫面皆依設定頁「外觀模式」（跟隨系統 / 淺色 / 深色）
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
        // 置於所有 sheet 之後：欄位選單 sheet 內容才會繼承模式色
        .dsAccent(.roadCycling)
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
        case .idle:    return DSColor.secondaryText
        case .running: return DSColor.success
        case .paused:  return DSColor.warning
        }
    }

    private var statusBar: some View {
        HStack(spacing: DSSpacing.xs) {
            Circle().fill(statusColor).frame(width: 10, height: 10)
            Text(session.isActive ? session.statusLabel : "預覽（尚未開始騎乘）")
                .font(DSFont.headline)
                .foregroundStyle(statusColor)
            Spacer()
            if session.isMuted {
                Image(systemName: "speaker.slash.fill").foregroundStyle(DSColor.secondaryText)
            }
            if isLocked {
                Label("已鎖定", systemImage: "lock.fill")
                    .font(DSFont.label)
                    .foregroundStyle(DSColor.warning)
            }
        }
    }

    @ViewBuilder
    private var banners: some View {
        if session.isAutoPaused {
            banner("自動暫停中・速度回升後自動繼續", icon: "pause.circle.fill",
                   color: DSColor.warning, textColor: DSColor.background)
        } else if session.isPaused {
            banner("已暫停（手動）・按「繼續」恢復記錄", icon: "pause.circle.fill",
                   color: DSColor.warning, textColor: DSColor.background)
        }
        if session.autoPauseSpeedUnavailable {
            banner(CyclingSessionController.autoPauseSpeedUnavailableText,
                   icon: "location.slash.fill", color: DSColor.secondaryText, textColor: DSColor.background)
        }
        if session.isOverPowerSustained {
            banner("超過門檻 \(Int(session.overPowerThresholdWatts.rounded())) W，請降低強度",
                   icon: "exclamationmark.triangle.fill", color: DSColor.danger, textColor: DSColor.onDanger)
        }
        if let progress = session.workoutProgress {
            workoutSummary(progress)
        }
    }

    /// 實心橫幅（戶外瞥視用高對比）。車表固定深色：warning / secondaryText 於深色為亮色，
    /// 其上文字用 background（深色 #000）；danger 用成對的 onDanger。
    private func banner(_ text: String, icon: String, color: Color, textColor: Color) -> some View {
        Label(text, systemImage: icon)
            .font(DSFont.headline)
            .foregroundStyle(textColor)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xs)
            .background(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous).fill(color))
    }

    /// 課表段落摘要（只讀；跳段 / 提前結束請回儀表板操作）
    private func workoutSummary(_ p: WorkoutProgress) -> some View {
        HStack(spacing: DSSpacing.xs) {
            Image(systemName: "list.number").foregroundStyle(accent.color)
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
                        .foregroundStyle(DSColor.heartRateZone(HRZone.zone(for: cur.targetHeartRate)))
                }
            }
            Spacer(minLength: 0)
        }
        .font(DSFont.headline.monospacedDigit())
        .foregroundStyle(DSColor.onSurface)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xs)
        .background(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous).fill(DSColor.surfaceElevated))
    }

    // MARK: - Grid

    private var grid: some View {
        let snap = snapshot
        return GeometryReader { geo in
            let spacing: CGFloat = DSSpacing.xs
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
            VStack(spacing: DSSpacing.xxs / 2) {
                HStack {
                    Text(field.title)
                        .font(DSFont.headline)
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    if !isLocked {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                    }
                }
                Spacer(minLength: 0)
                Text(field.formattedValue(snap))
                    .font(.system(size: computerValueSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor(field, snap))
                    .lineLimit(1)
                    .minimumScaleFactor(0.25)
                if !field.unit.isEmpty {
                    Text(field.unit)
                        .font(DSFont.unit)
                        .foregroundStyle(DSColor.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(DSSpacing.sm)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous).fill(DSColor.surface))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous).strokeBorder(DSColor.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(field.title) \(field.formattedValue(snap)) \(field.unit)")
    }

    private func valueColor(_ field: CyclingComputerField, _ snap: CyclingComputerSnapshot) -> Color {
        switch field {
        case .power3s:
            // 功率區間色（PowerZone 固定色相）
            return session.powerZone?.color ?? DSColor.onSurface
        case .heartRate:
            guard let bpm = snap.heartRateBpm, bpm > 0 else { return DSColor.onSurface }
            return DSColor.heartRateZone(HRZone.zone(for: bpm))
        default:
            return DSColor.onSurface
        }
    }

    // MARK: - Controls（未鎖定）

    private var controls: some View {
        HStack(spacing: DSSpacing.xs) {
            controlButton("儀表板", icon: "chevron.down", fg: DSColor.onSurface, bg: DSColor.surfaceMuted) {
                onClose(nil)
            }
            if session.isActive {
                // 暫停 / 繼續 = 模式色主按鈕
                controlButton(session.isPaused ? "繼續" : "暫停",
                              icon: session.isPaused ? "play.fill" : "pause.fill",
                              fg: accent.onColor, bg: accent.color) {
                    session.isPaused ? locationManager.resumeCyclingAfterPause() : locationManager.pauseCycling()
                }
                controlButton("結束", icon: "stop.fill", fg: DSColor.onDanger, bg: DSColor.danger) {
                    showEndDialog = true
                }
            }
            // 鎖定：反白（onSurface 填滿 + surface 字），與其他控制區隔
            controlButton("鎖定", icon: "lock.fill", fg: DSColor.surface, bg: DSColor.onSurface) {
                cancelLockHint()
                isLocked = true
            }
        }
        .frame(height: 64)
    }

    private func controlButton(_ title: String, icon: String, fg: Color, bg: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: DSSpacing.xxs / 2) {
                Image(systemName: icon).font(.title3.bold())
                Text(title).font(DSFont.label)
            }
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous).fill(bg))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Lock overlay

    /// 鎖定時攔截所有觸控：一般點擊只顯示提示；只有長按底部解鎖區 1.5 秒才解鎖
    private var lockOverlay: some View {
        VStack(spacing: DSSpacing.xs) {
            // 近乎透明的觸控攔截層（不可見，僅承接點擊）
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { flashLockHint() }
            if lockHintVisible {
                Text("已鎖定：長按下方鎖頭 \(String(format: "%.1f", Self.unlockHoldSec)) 秒解鎖")
                    .font(DSFont.headline)
                    .foregroundStyle(DSColor.background)
                    .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xs)
                    .background(Capsule().fill(DSColor.warning))
                    .allowsHitTesting(false)
            }
            unlockPad
        }
        .padding(.horizontal, DSSpacing.sm)
        .padding(.vertical, DSSpacing.xs)
    }

    private var unlockPad: some View {
        let shape = RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
        return ZStack(alignment: .leading) {
            shape.fill(DSColor.surfaceMuted)
            GeometryReader { g in
                shape
                    .fill(DSColor.warning.opacity(0.55))
                    .frame(width: g.size.width * unlockProgress)
            }
            HStack(spacing: DSSpacing.xs) {
                Image(systemName: "lock.fill")
                Text(unlockPressing ? "保持按住…" : "長按解鎖")
            }
            .font(DSFont.titleSmall)
            .foregroundStyle(DSColor.onSurface)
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
                                Text(field.title).foregroundStyle(DSColor.onSurface)
                                if !field.unit.isEmpty {
                                    Text(field.unit).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                                }
                                Spacer()
                                if layout.fields[slot] == field {
                                    Image(systemName: "checkmark").foregroundStyle(SportMode.roadCycling.accentColor)
                                } else if let other = layout.fields.firstIndex(of: field) {
                                    Text("第 \(other + 1) 格（將交換）").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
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
                    Button("完成") { dismiss() }.foregroundStyle(SportMode.roadCycling.accentColor)
                }
            }
        }
        // 例外：欄位選單 sheet 疊在車表上，與車表一致固定深色，避免切換時淺深閃爍
        .preferredColorScheme(.dark)
    }
}
