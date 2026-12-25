import SwiftUI

// MARK: - Workout Editor

struct WorkoutEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var intervals: [WorkoutInterval]
    @State private var note: String

    private let existingPlan: WorkoutPlan?
    /// 課表所屬模式：編輯既有課表時沿用其模式；新增時為目前運動模式
    private let sportMode: SportMode
    private let copy: WorkoutEditorCopy
    var onSave: (WorkoutPlan) -> Void

    /// - Parameters:
    ///   - currentMode: 目前運動模式，新課表歸屬此模式（編輯既有課表時不採用）
    ///   - ftpWatts: 公路車提示用的目前 FTP；其他模式忽略
    init(plan: WorkoutPlan?, currentMode: SportMode, ftpWatts: Int? = nil,
         onSave: @escaping (WorkoutPlan) -> Void) {
        let mode = plan?.sportMode ?? currentMode
        self.existingPlan = plan
        self.sportMode    = mode
        self.copy         = WorkoutEditorCopy(mode: mode, ftpWatts: ftpWatts)
        self.onSave = onSave
        _name      = State(initialValue: plan?.name ?? WorkoutEditorCopy(mode: mode, ftpWatts: ftpWatts).defaultName)
        _intervals = State(initialValue: plan?.intervals ?? [WorkoutInterval(durationSeconds: 300, targetHeartRate: 130)])
        _note      = State(initialValue: plan?.note ?? "")
    }

    /// 組出要儲存的課表（純函式，可單元測試）。
    /// 既有課表：保留 id 與原模式標記（含舊資料的 nil），只更新名稱 / 區間 / 備註。
    /// 新課表：歸屬 `currentMode`。備註去除空白後為空則存 nil。
    static func buildPlan(existing: WorkoutPlan?, currentMode: SportMode,
                          name: String, intervals: [WorkoutInterval], note: String) -> WorkoutPlan {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var plan = existing ?? WorkoutPlan(name: name, intervals: intervals, sportMode: currentMode)
        plan.name      = name
        plan.intervals = intervals
        plan.note      = trimmedNote.isEmpty ? nil : trimmedNote
        return plan
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("課表名稱", text: $name)
                        .foregroundStyle(DSColor.onSurface)
                        .listRowBackground(DSColor.surface)
                } header: { Text("名稱").foregroundStyle(DSColor.secondaryText) }

                Section {
                    TextField(copy.notePlaceholder, text: $note, axis: .vertical)
                        .lineLimit(2...5)
                        .foregroundStyle(DSColor.onSurface)
                        .listRowBackground(DSColor.surface)
                } header: {
                    Text("備註").foregroundStyle(DSColor.secondaryText)
                } footer: {
                    if let hint = copy.targetHint {
                        Text(hint).foregroundStyle(DSColor.secondaryText)
                    }
                }

                Section {
                    ForEach($intervals) { $interval in
                        IntervalEditorRow(interval: $interval, showsDistance: copy.supportsDistanceIntervals)
                            .listRowBackground(DSColor.surface)
                            .listRowSeparatorTint(DSColor.hairline)
                    }
                    .onMove { intervals.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { intervals.remove(atOffsets: $0) }

                    Button(action: addInterval) {
                        Label("加入區間", systemImage: "plus.circle.fill")
                            .font(DSFont.headline)
                            .foregroundStyle(sportMode.accentColor)
                            .frame(minHeight: DSSize.minTouchTarget)
                    }
                    .listRowBackground(DSColor.surface)
                } header: {
                    HStack {
                        Text(copy.intervalsHeader).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        EditButton().font(DSFont.label).foregroundStyle(sportMode.accentColor)
                    }
                } footer: {
                    if let footer = copy.intervalsFooter {
                        Text(footer).foregroundStyle(DSColor.secondaryText)
                    }
                }

                Section {
                    IntervalPreviewBar(intervals: intervals).frame(height: 44)
                        .listRowBackground(DSColor.surface)
                } header: { Text("課表預覽").foregroundStyle(DSColor.secondaryText) }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(DSColor.background.ignoresSafeArea())
            .tint(sportMode.accentColor)
            .navigationTitle(existingPlan == nil ? copy.newTitle : copy.editTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }.foregroundStyle(DSColor.secondaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("儲存") {
                        onSave(Self.buildPlan(existing: existingPlan, currentMode: sportMode,
                                              name: name, intervals: intervals, note: note))
                        dismiss()
                    }
                    .font(DSFont.button)
                    .foregroundStyle((name.isEmpty || intervals.isEmpty) ? DSColor.tertiaryText : sportMode.accentColor)
                    .disabled(name.isEmpty || intervals.isEmpty)
                }
            }
        }
        .dsAccent(sportMode)
    }

    private func addInterval() {
        intervals.append(WorkoutInterval(durationSeconds: 180, targetHeartRate: 148))
    }
}

// MARK: - Editor Copy (per sport mode)

/// 編輯器依運動模式調整的文案。區間模型為「時間（或距離）+ 目標心率」；
/// 距離欄位僅跑步 / 公路車顯示，龍舟編輯器維持「時間 + 目標心率」。
/// 跑步配速、公路車功率 / 踏頻僅以提示文字引導寫入名稱或備註。
struct WorkoutEditorCopy {
    let mode: SportMode
    var ftpWatts: Int? = nil

    /// 是否顯示每段距離欄位（龍舟執行流程不支援距離段）
    var supportsDistanceIntervals: Bool { mode != .dragonBoat }

    var defaultName: String {
        switch mode {
        case .dragonBoat:  return "新課表"
        case .running:     return "新跑步課表"
        case .roadCycling: return "新公路車課表"
        }
    }

    var newTitle: String {
        mode == .dragonBoat ? "新增課表" : "新增\(mode.displayName)課表"
    }

    var editTitle: String {
        mode == .dragonBoat ? "編輯課表" : "編輯\(mode.displayName)課表"
    }

    var intervalsHeader: String {
        switch mode {
        case .dragonBoat:  return "訓練區間"
        case .running:     return "訓練區間（時間或距離 · 目標心率）"
        case .roadCycling: return "訓練區間（時間或距離 · 目標心率）"
        }
    }

    var intervalsFooter: String? {
        switch mode {
        case .dragonBoat:
            return nil
        case .running:
            return "每段可設距離（公尺），填 0 或留空則依時間切換。距離段的時間僅供預覽估算，例：400m @ 4:00/km 配速 ≈ 96 秒。"
        case .roadCycling:
            return "每段可設距離（公尺），填 0 或留空則依時間切換。功率（%FTP）與踏頻目標請寫在備註。"
        }
    }

    var notePlaceholder: String {
        switch mode {
        case .dragonBoat:  return "備註（選填）"
        case .running:     return "例：每趟 400m 配速 3:50–4:00/km，組間慢跑 90 秒"
        case .roadCycling: return "例：主課 88–94% FTP，踏頻 85–95 rpm"
        }
    }

    var targetHint: String? {
        switch mode {
        case .dragonBoat:
            return nil
        case .running:
            return "配速提示可寫在備註，區間目標目前以心率記錄。"
        case .roadCycling:
            if let ftp = ftpWatts {
                return "功率提示寫在備註；目前 FTP \(ftp) W（可於公路車設定調整）。"
            }
            return "功率提示寫在備註，以公路車設定的 FTP 換算。"
        }
    }
}

// MARK: - Interval Editor Row

struct IntervalEditorRow: View {
    @Binding var interval: WorkoutInterval
    /// 顯示每段距離欄位（僅跑步 / 公路車）；龍舟為 false，畫面與既有相同
    var showsDistance: Bool = false

    /// 距離欄位上限（公尺）
    static let maxDistanceMeters = 1_000_000

    /// 模型 → 欄位文字：nil / 非有限 / ≤0 為空白；先 clamp 再轉 Int，避免極大值溢位崩潰
    static func distanceText(from meters: Double?) -> String {
        guard let d = meters, d.isFinite, d > 0 else { return "" }
        let clamped = min(d.rounded(), Double(maxDistanceMeters))
        let v = Int(clamped)
        return v > 0 ? String(v) : ""
    }

    /// 欄位文字 → 模型：只保留 0–9 數字；空白或 0 → nil（依時間觸發）；超過上限 clamp
    static func distanceMeters(fromText text: String) -> Double? {
        let digits = text.filter { $0.isASCII && $0.isNumber }
        let trimmed = String(digits.drop(while: { $0 == "0" }))
        guard !trimmed.isEmpty else { return nil }
        // 位數過多時 Int(_:) 回 nil（溢位），直接視為上限
        let v = trimmed.count > 9 ? maxDistanceMeters : min(Int(trimmed) ?? maxDistanceMeters, maxDistanceMeters)
        return Double(v)
    }

    /// 距離（公尺）輸入：String 即時綁定，每次按鍵立即寫回 `interval.targetDistanceMeters`
    /// （不依賴失焦提交，直接點「儲存」也不會遺失輸入）。0 或空白 = 依時間觸發（存 nil）。
    private var distanceBinding: Binding<String> {
        Binding(
            get: { Self.distanceText(from: interval.targetDistanceMeters) },
            set: { interval.targetDistanceMeters = Self.distanceMeters(fromText: $0) }
        )
    }

    var body: some View {
        VStack(spacing: DSSpacing.xs) {
            if showsDistance {
                HStack(spacing: DSSpacing.xs) {
                    fieldLabel("距離", systemImage: "ruler")

                    TextField("0", text: distanceBinding)
                        .keyboardType(.numberPad).frame(width: 72).multilineTextAlignment(.center)
                        .foregroundStyle(DSColor.onSurface)
                        .modifier(NumberFieldBackground())

                    Text("公尺").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    Spacer()
                    Text(interval.isDistanceBased ? "依距離切換" : "依時間切換")
                        .font(DSFont.caption)
                        .foregroundStyle(interval.isDistanceBased ? DSColor.info : DSColor.secondaryText)
                }
            }

            // Duration
            HStack(spacing: DSSpacing.xs) {
                fieldLabel("時間", systemImage: "timer")

                TextField("分", value: Binding(
                    get: { interval.durationSeconds / 60 },
                    set: { interval.durationSeconds = $0 * 60 + (interval.durationSeconds % 60) }
                ), format: .number)
                .keyboardType(.numberPad).frame(width: 40).multilineTextAlignment(.center)
                .foregroundStyle(DSColor.onSurface)
                .modifier(NumberFieldBackground())

                Text("分").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)

                TextField("秒", value: Binding(
                    get: { interval.durationSeconds % 60 },
                    set: { interval.durationSeconds = (interval.durationSeconds / 60) * 60 + min(max($0, 0), 59) }
                ), format: .number)
                .keyboardType(.numberPad).frame(width: 40).multilineTextAlignment(.center)
                .foregroundStyle(DSColor.onSurface)
                .modifier(NumberFieldBackground())

                Text("秒").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                Spacer()
                Text(interval.durationFormatted).font(DSFont.caption.monospacedDigit()).foregroundStyle(DSColor.secondaryText)
            }

            // Heart Rate slider
            HStack(spacing: DSSpacing.xs) {
                fieldLabel("目標心率", systemImage: "heart.fill")

                let zoneColor = DSColor.heartRateZone(HRZone.zone(for: interval.targetHeartRate))
                Slider(
                    value: Binding(
                        get: { Double(interval.targetHeartRate) },
                        set: { interval.targetHeartRate = Int($0) }
                    ),
                    in: 80...195, step: 1
                )
                .tint(zoneColor)

                Text("\(interval.targetHeartRate) bpm")
                    .font(DSFont.label.monospacedDigit())
                    .foregroundStyle(zoneColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: 64, alignment: .trailing)
            }

            // Zone indicator
            HStack {
                Spacer()
                let zone = HRZone.zone(for: interval.targetHeartRate)
                DSTag(text: "\(zone.label) \(zone.name)", tint: DSColor.heartRateZone(zone))
            }
        }
        .padding(.vertical, DSSpacing.xs)
    }

    /// 欄位左側小標（固定欄寬對齊；大字級時縮小而不換行）
    private func fieldLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            .lineLimit(1).minimumScaleFactor(0.6)
            .frame(width: 56, alignment: .leading)
    }
}

/// 數字輸入框底：surfaceMuted 填色 + border 外框（輸入框邊界 ≥ 3:1），最小高度 44pt 觸控
private struct NumberFieldBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(DSFont.numeric)
            .padding(.vertical, DSSpacing.xxs)
            .frame(minHeight: DSSize.minTouchTarget)
            .background(
                RoundedRectangle(cornerRadius: DSRadius.sm / 2, style: .continuous)
                    .fill(DSColor.surfaceMuted)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DSRadius.sm / 2, style: .continuous)
                    .strokeBorder(DSColor.border, lineWidth: 1)
            )
    }
}

// MARK: - Interval Preview Bar

struct IntervalPreviewBar: View {
    let intervals: [WorkoutInterval]
    private var total: Int { intervals.reduce(0) { $0 + $1.durationSeconds } }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(intervals) { interval in
                    let w = total > 0
                        ? geo.size.width * CGFloat(interval.durationSeconds) / CGFloat(total)
                        : 0
                    let zone = HRZone.zone(for: interval.targetHeartRate)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(DSColor.heartRateZone(zone))
                        .frame(width: max(w - 1, 0))
                        .overlay(alignment: .bottom) {
                            if w > 28 {
                                // 保留固定 9pt：標示在固定高度預覽條內，放大會溢出色條（完整數值見上方各區間列）。
                                // 文字色取 surface：淺色為白（區間色偏深）、深色為近黑（區間色偏亮），兩者皆 ≥ 4.5:1
                                Text("\(interval.targetHeartRate)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(DSColor.surface)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .padding(.bottom, 2)
                            }
                        }
                }
            }
        }
    }
}
