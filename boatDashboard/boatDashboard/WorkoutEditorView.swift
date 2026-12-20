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
                        .foregroundStyle(.white)
                        .listRowBackground(Color(white: 0.15))
                } header: { Text("名稱").foregroundStyle(.gray) }

                Section {
                    TextField(copy.notePlaceholder, text: $note, axis: .vertical)
                        .lineLimit(2...5)
                        .foregroundStyle(.white)
                        .listRowBackground(Color(white: 0.15))
                } header: {
                    Text("備註").foregroundStyle(.gray)
                } footer: {
                    if let hint = copy.targetHint {
                        Text(hint).foregroundStyle(.gray)
                    }
                }

                Section {
                    ForEach($intervals) { $interval in
                        IntervalEditorRow(interval: $interval, showsDistance: copy.supportsDistanceIntervals)
                            .listRowBackground(Color(white: 0.12))
                            .listRowSeparatorTint(Color.gray.opacity(0.3))
                    }
                    .onMove { intervals.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { intervals.remove(atOffsets: $0) }

                    Button(action: addInterval) {
                        Label("加入區間", systemImage: "plus.circle.fill")
                            .foregroundStyle(.orange)
                    }
                    .listRowBackground(Color(white: 0.12))
                } header: {
                    HStack {
                        Text(copy.intervalsHeader).foregroundStyle(.gray)
                        Spacer()
                        EditButton().font(.caption).foregroundStyle(.orange)
                    }
                } footer: {
                    if let footer = copy.intervalsFooter {
                        Text(footer).foregroundStyle(.gray)
                    }
                }

                Section {
                    IntervalPreviewBar(intervals: intervals).frame(height: 44)
                        .listRowBackground(Color(white: 0.08))
                } header: { Text("課表預覽").foregroundStyle(.gray) }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(existingPlan == nil ? copy.newTitle : copy.editTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }.foregroundStyle(.gray)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("儲存") {
                        onSave(Self.buildPlan(existing: existingPlan, currentMode: sportMode,
                                              name: name, intervals: intervals, note: note))
                        dismiss()
                    }
                    .foregroundStyle(.orange)
                    .disabled(name.isEmpty || intervals.isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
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
        VStack(spacing: 10) {
            if showsDistance {
                HStack(spacing: 8) {
                    Label("距離", systemImage: "ruler")
                        .font(.caption).foregroundStyle(.gray).frame(width: 56, alignment: .leading)

                    TextField("0", text: distanceBinding)
                        .keyboardType(.numberPad).frame(width: 72).multilineTextAlignment(.center)
                        .foregroundStyle(.white)

                    Text("公尺").font(.caption).foregroundStyle(.gray)
                    Spacer()
                    Text(interval.isDistanceBased ? "依距離切換" : "依時間切換")
                        .font(.caption).foregroundStyle(interval.isDistanceBased ? .cyan : .gray)
                }
            }

            // Duration
            HStack(spacing: 8) {
                Label("時間", systemImage: "timer")
                    .font(.caption).foregroundStyle(.gray).frame(width: 56, alignment: .leading)

                TextField("分", value: Binding(
                    get: { interval.durationSeconds / 60 },
                    set: { interval.durationSeconds = $0 * 60 + (interval.durationSeconds % 60) }
                ), format: .number)
                .keyboardType(.numberPad).frame(width: 40).multilineTextAlignment(.center).foregroundStyle(.white)

                Text("分").font(.caption).foregroundStyle(.gray)

                TextField("秒", value: Binding(
                    get: { interval.durationSeconds % 60 },
                    set: { interval.durationSeconds = (interval.durationSeconds / 60) * 60 + min(max($0, 0), 59) }
                ), format: .number)
                .keyboardType(.numberPad).frame(width: 40).multilineTextAlignment(.center).foregroundStyle(.white)

                Text("秒").font(.caption).foregroundStyle(.gray)
                Spacer()
                Text(interval.durationFormatted).font(.caption).foregroundStyle(.gray)
            }

            // Heart Rate slider
            HStack(spacing: 8) {
                Label("目標心率", systemImage: "heart.fill")
                    .font(.caption).foregroundStyle(.gray).frame(width: 56, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { Double(interval.targetHeartRate) },
                        set: { interval.targetHeartRate = Int($0) }
                    ),
                    in: 80...195, step: 1
                )
                .tint(HRZone.zone(for: interval.targetHeartRate).color)

                Text("\(interval.targetHeartRate) bpm")
                    .font(.caption.bold())
                    .foregroundStyle(HRZone.zone(for: interval.targetHeartRate).color)
                    .frame(width: 60, alignment: .trailing)
            }

            // Zone indicator
            HStack {
                Spacer()
                let zone = HRZone.zone(for: interval.targetHeartRate)
                Text("\(zone.label) \(zone.name)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(zone.color))
            }
        }
        .padding(.vertical, 6)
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
                    RoundedRectangle(cornerRadius: 3)
                        .fill(hrGradient(zone.color))
                        .frame(width: max(w - 1, 0))
                        .overlay(alignment: .bottom) {
                            if w > 28 {
                                Text("\(interval.targetHeartRate)")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.7))
                                    .padding(.bottom, 2)
                            }
                        }
                }
            }
        }
    }

    private func hrGradient(_ c: Color) -> LinearGradient {
        LinearGradient(colors: [c.opacity(0.7), c], startPoint: .bottom, endPoint: .top)
    }
}
