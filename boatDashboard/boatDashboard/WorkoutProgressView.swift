import SwiftUI

// MARK: - Workout Format

/// 課表卡片 / 紀錄摘要的顯示格式（純函式）
enum WorkoutFormat {
    /// 段落目標：距離段「800 m」/「2.00 km」；時間段「3:00」
    static func target(of interval: WorkoutInterval) -> String {
        if interval.isDistanceBased, let m = interval.targetDistanceMeters {
            return meters(m)
        }
        return RunFormat.duration(Double(max(0, interval.durationSeconds)))
    }

    /// 四捨五入後 ≥ 1000 m 一律以 km 顯示（999.5 → "1.00 km"，不出現 "1000 m"）
    static func meters(_ m: Double) -> String {
        guard m.isFinite else { return "--" }
        let v = max(0, m)
        if v.rounded() >= 1000 { return String(format: "%.2f km", v / 1000) }
        return "\(Int(v.rounded())) m"
    }

    /// 段落紀錄的目標文字
    static func target(of record: WorkoutSegmentRecord) -> String {
        switch record.trigger {
        case .distance: return meters(record.targetMeters ?? 0)
        case .time:     return RunFormat.duration(Double(record.targetSeconds ?? 0))
        }
    }
}

// MARK: - Workout Progress Card（跑步 / 公路車儀表板共用）

/// 課表進度卡：目前段 / 總段數、目標心率、剩餘時間或距離、下一段預告、跳段與結束課表。
/// 跳段 / 結束課表按鈕僅在場次進行中且課表未結束時顯示。
struct WorkoutProgressView: View {
    let progress: WorkoutProgress
    let isSessionActive: Bool
    let onSkip: () -> Void
    let onEndEarly: () -> Void

    @State private var confirmEnd = false
    /// 儀表板注入的模式色
    @Environment(\.dsAccent) private var accent

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            header

            if progress.isFinished {
                finishedContent
            } else if let current = progress.currentInterval {
                currentContent(current)
                if let next = progress.nextInterval {
                    nextPreview(next)
                } else {
                    Text("最後一段").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
                if isSessionActive {
                    actionButtons
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard(padding: DSSpacing.sm, outline: progress.isFinished)
        // 進行中以目前段心率區間色外框標示（取代 hairline）
        .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
            .strokeBorder(zoneColor.opacity(progress.isFinished ? 0 : 1), lineWidth: 2))
        .confirmationDialog("結束課表？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("結束課表（繼續記錄）", role: .destructive) { onEndEarly() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("剩餘段落不再執行，本次運動會繼續記錄。")
        }
    }

    private var zoneColor: Color {
        guard let hr = progress.currentInterval?.targetHeartRate else { return DSColor.hairline }
        return DSColor.heartRateZone(HRZone.zone(for: hr))
    }

    private var header: some View {
        HStack {
            Label(progress.planName, systemImage: "list.bullet.clipboard")
                .font(DSFont.label).foregroundStyle(accent.color)
                .lineLimit(1)
            Spacer()
            if !progress.isFinished {
                Text("第 \(progress.displayIndex) / \(progress.totalSegments) 段")
                    .font(DSFont.label.monospacedDigit()).foregroundStyle(DSColor.onSurface)
            }
        }
    }

    private func currentContent(_ current: WorkoutInterval) -> some View {
        let zone = HRZone.zone(for: current.targetHeartRate)
        let zoneColor = DSColor.heartRateZone(zone)
        return HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text("目標心率").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                HStack(alignment: .lastTextBaseline, spacing: DSSpacing.xxs) {
                    Text("\(current.targetHeartRate)")
                        .font(DSFont.displayScaled)
                        .foregroundStyle(zoneColor)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("bpm").font(DSFont.unit).foregroundStyle(DSColor.secondaryText)
                }
                DSTag(text: "\(zone.label) \(zone.name)", tint: zoneColor)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
                Text(current.isDistanceBased ? "本段剩餘距離" : "本段剩餘時間")
                    .font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(remainingText)
                    .font(DSFont.displayScaled)
                    .foregroundStyle(DSColor.onSurface)
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("目標 \(WorkoutFormat.target(of: current))")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    private var remainingText: String {
        if let m = progress.remainingMeters { return WorkoutFormat.meters(m) }
        if let s = progress.remainingSeconds { return RunFormat.duration(s) }
        return "--"
    }

    private func nextPreview(_ next: WorkoutInterval) -> some View {
        let zone = HRZone.zone(for: next.targetHeartRate)
        return HStack(spacing: DSSpacing.xs) {
            Text("下一段").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            Circle().fill(DSColor.heartRateZone(zone)).frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("目標心率 \(next.targetHeartRate) · \(WorkoutFormat.target(of: next))")
                .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.onSurface)
            Spacer(minLength: 0)
        }
    }

    /// 兩個次要操作：outline pill（運動中的主按鈕由儀表板控制列提供）
    private var actionButtons: some View {
        HStack(spacing: DSSpacing.sm) {
            Button(action: onSkip) {
                Label("跳過此段", systemImage: "forward.end.fill")
            }
            .buttonStyle(SecondaryPillButtonStyle(height: DSSize.pillButtonHeightCompact))
            Button { confirmEnd = true } label: {
                Label("結束課表", systemImage: "flag.checkered")
            }
            .buttonStyle(SecondaryPillButtonStyle(height: DSSize.pillButtonHeightCompact))
        }
    }

    private var finishedContent: some View {
        HStack(spacing: DSSpacing.xs) {
            Image(systemName: progress.isCompleted ? "checkmark.seal.fill" : "flag.checkered")
                .foregroundStyle(progress.isCompleted ? DSColor.success : DSColor.warning)
            Text(progress.isCompleted ? "課表完成" : "課表已提前結束")
                .font(DSFont.headline).foregroundStyle(DSColor.onSurface)
            Spacer()
            Text("完成 \(progress.completedSegments) / \(progress.totalSegments) 段")
                .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
        }
    }
}

// MARK: - Workout Plan Standby Card（待機畫面：即將執行的課表）

/// 待機畫面顯示從課表清單帶入的課表。課表模式與儀表板不符時提示不會套用；
/// 課表沒有段落時提示不會執行（控制器以無課表開始）。`onClear` 有值時顯示「移除」按鈕，改為自由跑 / 騎。
struct WorkoutPlanStandbyCard: View {
    let plan: WorkoutPlan
    let dashboardMode: SportMode
    var onClear: (() -> Void)? = nil

    private var matches: Bool { plan.sportMode == dashboardMode }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            HStack {
                Label("依課表執行", systemImage: "list.bullet.clipboard")
                    .font(DSFont.label).foregroundStyle(dashboardMode.accentColor)
                Spacer()
                if let onClear {
                    Button(action: onClear) {
                        Label("移除課表", systemImage: "xmark.circle.fill")
                            .font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                            .frame(minHeight: DSSize.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(plan.name).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
            if !matches {
                Text("此課表屬於\(plan.sportMode.displayName)模式，本次\(dashboardMode.displayName)不會套用。")
                    .font(DSFont.caption).foregroundStyle(DSColor.warning)
            } else if plan.intervals.isEmpty {
                Text("此課表沒有任何段落，本次不會依課表執行。")
                    .font(DSFont.caption).foregroundStyle(DSColor.warning)
            } else {
                Text("\(plan.intervals.count) 段 · 開始後依段落自動切換並語音提示")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                IntervalPreviewBar(intervals: plan.intervals).frame(height: 24)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard()
    }
}

// MARK: - Workout Summary Card（訓練紀錄詳情）

/// 紀錄詳情的課表執行摘要：課表名稱、完成段數與各段結果（完成 / 跳過 / 提前結束、實際時間或距離）
struct WorkoutSummaryCard: View {
    let summary: WorkoutExecutionSummary
    /// 紀錄詳情頁注入的模式色
    @Environment(\.dsAccent) private var accent

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            HStack {
                Label(summary.planName, systemImage: "list.bullet.clipboard")
                    .font(DSFont.label).foregroundStyle(accent.color)
                    .lineLimit(1)
                Spacer()
                DSTag(text: statusText, tint: statusColor)
            }
            Text("完成 \(summary.completedSegments) / \(summary.totalSegments) 段")
                .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.onSurface)

            // 每段兩行：第 1 行段號 / 目標 / 結果標籤；第 2 行實際時間與距離（窄螢幕不擠壓）
            ForEach(summary.segments, id: \.index) { record in
                VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                    HStack(spacing: DSSpacing.xs) {
                        Circle().fill(DSColor.heartRateZone(HRZone.zone(for: record.targetHeartRate))).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text("第\(record.index + 1)段")
                            .font(DSFont.label.monospacedDigit()).foregroundStyle(DSColor.onSurface)
                            .fixedSize()
                        Text("目標 \(WorkoutFormat.target(of: record)) · \(record.targetHeartRate) bpm")
                            .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: DSSpacing.xxs)
                        DSTag(text: record.result.label, tint: color(for: record.result))
                            .fixedSize()
                    }
                    Text("實際 \(RunFormat.duration(record.actualSeconds)) · \(WorkoutFormat.meters(record.actualMeters))")
                        .font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.onSurface)
                        .padding(.leading, 14)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard(padding: DSSpacing.sm)
    }

    private var statusText: String {
        if summary.isCompleted { return "課表完成" }
        if summary.isEndedEarly { return "提前結束" }
        return "未完成"
    }

    private var statusColor: Color {
        if summary.isCompleted { return DSColor.success }
        return DSColor.warning
    }

    private func color(for result: WorkoutSegmentResult) -> Color {
        switch result {
        case .completed:  return DSColor.success
        case .skipped:    return DSColor.secondaryText
        case .endedEarly: return DSColor.warning
        }
    }
}
