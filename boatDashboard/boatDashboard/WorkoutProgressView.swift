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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if progress.isFinished {
                finishedContent
            } else if let current = progress.currentInterval {
                currentContent(current)
                if let next = progress.nextInterval {
                    nextPreview(next)
                } else {
                    Text("最後一段").font(.caption2).foregroundStyle(.gray)
                }
                if isSessionActive {
                    actionButtons
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.1)))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .stroke(zoneColor.opacity(progress.isFinished ? 0 : 0.8), lineWidth: 2))
        .confirmationDialog("結束課表？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("結束課表（繼續記錄）", role: .destructive) { onEndEarly() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("剩餘段落不再執行，本次運動會繼續記錄。")
        }
    }

    private var zoneColor: Color {
        guard let hr = progress.currentInterval?.targetHeartRate else { return .gray }
        return HRZone.zone(for: hr).color
    }

    private var header: some View {
        HStack {
            Label(progress.planName, systemImage: "list.bullet.clipboard")
                .font(.caption.bold()).foregroundStyle(.orange)
                .lineLimit(1)
            Spacer()
            if !progress.isFinished {
                Text("第 \(progress.displayIndex) / \(progress.totalSegments) 段")
                    .font(.caption.bold().monospacedDigit()).foregroundStyle(.white)
            }
        }
    }

    private func currentContent(_ current: WorkoutInterval) -> some View {
        let zone = HRZone.zone(for: current.targetHeartRate)
        return HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                Text("目標心率").font(.caption2).foregroundStyle(.gray)
                HStack(alignment: .lastTextBaseline, spacing: 4) {
                    Text("\(current.targetHeartRate)")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(zone.color).monospacedDigit()
                    Text("bpm").font(.caption2).foregroundStyle(.gray)
                }
                Text("\(zone.label) \(zone.name)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(zone.color))
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(current.isDistanceBased ? "本段剩餘距離" : "本段剩餘時間")
                    .font(.caption2).foregroundStyle(.gray)
                Text(remainingText)
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundStyle(.white).monospacedDigit()
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("目標 \(WorkoutFormat.target(of: current))")
                    .font(.caption2).foregroundStyle(.gray)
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
        return HStack(spacing: 6) {
            Text("下一段").font(.caption2).foregroundStyle(.gray)
            Circle().fill(zone.color).frame(width: 6, height: 6)
            Text("目標心率 \(next.targetHeartRate) · \(WorkoutFormat.target(of: next))")
                .font(.caption.monospacedDigit()).foregroundStyle(.white)
            Spacer(minLength: 0)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button(action: onSkip) {
                Label("跳過此段", systemImage: "forward.end.fill")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Capsule().fill(Color(white: 0.2)))
            }
            Button { confirmEnd = true } label: {
                Label("結束課表", systemImage: "flag.checkered")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Capsule().fill(Color(white: 0.2)))
            }
        }
        .buttonStyle(.plain)
    }

    private var finishedContent: some View {
        HStack(spacing: 8) {
            Image(systemName: progress.isCompleted ? "checkmark.seal.fill" : "flag.checkered")
                .foregroundStyle(progress.isCompleted ? .green : .yellow)
            Text(progress.isCompleted ? "課表完成" : "課表已提前結束")
                .font(.subheadline.bold()).foregroundStyle(.white)
            Spacer()
            Text("完成 \(progress.completedSegments) / \(progress.totalSegments) 段")
                .font(.caption.monospacedDigit()).foregroundStyle(.gray)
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("依課表執行", systemImage: "list.bullet.clipboard")
                    .font(.caption.bold()).foregroundStyle(.orange)
                Spacer()
                if let onClear {
                    Button(action: onClear) {
                        Label("移除課表", systemImage: "xmark.circle.fill")
                            .font(.caption.bold()).foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(plan.name).font(.headline).foregroundStyle(.white)
            if !matches {
                Text("此課表屬於\(plan.sportMode.displayName)模式，本次\(dashboardMode.displayName)不會套用。")
                    .font(.caption).foregroundStyle(.yellow)
            } else if plan.intervals.isEmpty {
                Text("此課表沒有任何段落，本次不會依課表執行。")
                    .font(.caption).foregroundStyle(.yellow)
            } else {
                Text("\(plan.intervals.count) 段 · 開始後依段落自動切換並語音提示")
                    .font(.caption).foregroundStyle(.gray)
                IntervalPreviewBar(intervals: plan.intervals).frame(height: 24)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.1)))
    }
}

// MARK: - Workout Summary Card（訓練紀錄詳情）

/// 紀錄詳情的課表執行摘要：課表名稱、完成段數與各段結果（完成 / 跳過 / 提前結束、實際時間或距離）
struct WorkoutSummaryCard: View {
    let summary: WorkoutExecutionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(summary.planName, systemImage: "list.bullet.clipboard")
                    .font(.caption.bold()).foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer()
                Text(statusText)
                    .font(.caption2.bold()).foregroundStyle(statusColor)
            }
            Text("完成 \(summary.completedSegments) / \(summary.totalSegments) 段")
                .font(.caption.monospacedDigit()).foregroundStyle(.white)

            // 每段兩行：第 1 行段號 / 目標 / 結果標籤；第 2 行實際時間與距離（窄螢幕不擠壓）
            ForEach(summary.segments, id: \.index) { record in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Circle().fill(HRZone.zone(for: record.targetHeartRate).color).frame(width: 6, height: 6)
                        Text("第\(record.index + 1)段")
                            .font(.caption2.bold().monospacedDigit()).foregroundStyle(.white)
                            .fixedSize()
                        Text("目標 \(WorkoutFormat.target(of: record)) · \(record.targetHeartRate) bpm")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.gray)
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        Text(record.result.label)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(color(for: record.result)))
                            .fixedSize()
                    }
                    Text("實際 \(RunFormat.duration(record.actualSeconds)) · \(WorkoutFormat.meters(record.actualMeters))")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        .padding(.leading, 14)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }

    private var statusText: String {
        if summary.isCompleted { return "課表完成" }
        if summary.isEndedEarly { return "提前結束" }
        return "未完成"
    }

    private var statusColor: Color {
        if summary.isCompleted { return .green }
        return .yellow
    }

    private func color(for result: WorkoutSegmentResult) -> Color {
        switch result {
        case .completed:  return .green
        case .skipped:    return .gray
        case .endedEarly: return .yellow
        }
    }
}
