import SwiftUI
import SwiftData

// MARK: - 教練模式畫面
//
// 區塊：狀態訊息 → 暱稱 → 教練隊（建立 / 代碼加入 / 身分標示 / 離開）
//      → [教練] 派課表、教練看板（燈號 / 未完成名單 / 覆寫）
//      → [學員] 我的待辦（帶入執行）、完成回報（從最近紀錄對應 pending）
// 樣式比照 TeamTrackingView：DSColor.background 底、DSColor.surface 列背景、模式色 accent（由上層 .dsAccent 注入）。
// 本畫面不自帶 NavigationStack，由上層路由包覆。
//
// 接線（由路由端負責）：
// - 需在環境中提供 DataStore（.environmentObject）與 SwiftData modelContainer（@Query 讀紀錄）。
// - onStartPlan(plan, assignment)：路由到既有跑步 / 公路車間歇執行流程；本畫面在呼叫前已記錄 pending。

/// 教練畫面列背景（surface 層）
private let coachRowBackground = DSColor.surface

/// 整個 struct 標 @MainActor：helper（startAction / reportCandidates 等）存取 @MainActor 控制器，
/// 不依賴 SDK 版本是否已把 View 協定標為 @MainActor。
@MainActor
struct CoachModeView: View {
    @StateObject private var controller: CoachModeController
    @EnvironmentObject private var dataStore: DataStore
    @Query(sort: \DragonBoatActivity.startTime, order: .reverse)
    private var activities: [DragonBoatActivity]
    /// 目前運動模式色
    @Environment(\.dsAccent) private var accent

    private let onStartPlan: (WorkoutPlan, CoachAssignment) -> Void

    @State private var joinCode = ""
    @State private var showLeaveConfirm = false
    @State private var selectedPlanId: UUID? = nil
    @State private var targetDeviceId = ""          // "" = 全隊
    @State private var dueAt = Date().addingTimeInterval(7 * 24 * 3600)
    @State private var greenPercent = 90
    @State private var yellowPercent = 60
    @State private var overrideTarget: CoachOverrideTarget? = nil
    @State private var didAutoReport = false
    @FocusState private var focusedField: Field?

    private enum Field { case nickname, joinCode }

    /// 自行建立控制器。拆成兩個 @MainActor init（同 TeamTrackingView）：
    /// 預設參數值在非隔離環境求值，不能直接呼叫 @MainActor 的 CoachModeController()。
    @MainActor
    init(onStartPlan: @escaping (WorkoutPlan, CoachAssignment) -> Void = { _, _ in }) {
        _controller = StateObject(wrappedValue: CoachModeController())
        self.onStartPlan = onStartPlan
    }

    /// 由 App 層傳入長期持有的控制器
    @MainActor
    init(controller: CoachModeController,
         onStartPlan: @escaping (WorkoutPlan, CoachAssignment) -> Void = { _, _ in }) {
        _controller = StateObject(wrappedValue: controller)
        self.onStartPlan = onStartPlan
    }

    var body: some View {
        List {
            if let msg = controller.statusMessage {
                Section {
                    Text(msg)
                        .font(DSFont.bodySmall)
                        .foregroundStyle(msg.contains("失敗") ? DSColor.danger : DSColor.warning)
                        .listRowBackground(coachRowBackground)
                }
            }

            nicknameSection
            teamSection

            if controller.isInTeam {
                if controller.isCoach {
                    assignSection
                    boardSection
                } else {
                    todoSection
                    reportSection
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .navigationTitle("教練模式")
        .tint(accent.color)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        .onChange(of: focusedField) { old, _ in
            if old == .nickname { controller.commitNickname() }
        }
        .refreshable { await controller.refresh() }
        .task {
            await controller.restoreIfNeeded()
            await autoReportIfNeeded()
        }
        .confirmationDialog("確定離開教練隊？", isPresented: $showLeaveConfirm, titleVisibility: .visible) {
            Button("離開", role: .destructive) {
                Task { await controller.leaveTeam() }
            }
        } message: {
            Text(controller.isCoach
                 ? "離開後此裝置不再顯示看板；隊伍與已派課表仍保留在伺服器上，直到過期。可再輸入代碼回來。"
                 : "離開後不再收到此教練的派課。")
        }
        .sheet(item: $overrideTarget) { target in
            CoachOverrideSheet(target: target) { light, reason in
                Task {
                    await controller.overrideLight(assignment: target.assignment, deviceId: target.row.deviceId,
                                              nickname: target.row.nickname, light: light, reason: reason)
                }
            }
        }
    }

    // MARK: - Nickname

    private var nicknameSection: some View {
        Section {
            HStack {
                Text("暱稱").foregroundStyle(DSColor.onSurface)
                TextField("1–20 字", text: $controller.nickname)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(DSColor.onSurface)
                    .focused($focusedField, equals: .nickname)
                    .submitLabel(.done)
                    .onSubmit { controller.commitNickname() }
            }
            .listRowBackground(coachRowBackground)
        } footer: {
            Text("與「車隊追蹤」共用暱稱與本機識別碼（\(TeamDeviceID.shortID(controller.deviceId))）。")
        }
    }

    // MARK: - Team

    @ViewBuilder
    private var teamSection: some View {
        if let team = controller.team {
            Section("教練隊") {
                VStack(spacing: DSSpacing.xs) {
                    Text("代碼").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                    Text(team.code)
                        .font(DSFont.display)
                        .foregroundStyle(accent.color)
                        .tracking(8)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .textSelection(.enabled)
                    if controller.isCoach {
                        DSTag(text: "我是教練", systemImage: "megaphone.fill", tint: accent.color)
                    } else {
                        Text("教練：\(team.coachNickname ?? "未知")")
                            .font(DSFont.bodySmall).foregroundStyle(DSColor.onSurface)
                    }
                    if let exp = team.expiresAt {
                        Text("有效至 \(exp.formatted(date: .abbreviated, time: .omitted))")
                            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, DSSpacing.xs)
                .listRowBackground(coachRowBackground)

                Button {
                    Task { await controller.refresh() }
                } label: {
                    Label("重新整理", systemImage: "arrow.clockwise")
                }
                .disabled(controller.isBusy)
                .listRowBackground(coachRowBackground)

                Button("離開教練隊", role: .destructive) { showLeaveConfirm = true }
                    .disabled(controller.isBusy)
                    .listRowBackground(coachRowBackground)
            }
        } else {
            Section {
                Button {
                    Task { await controller.createCoachTeam() }
                } label: {
                    Label("建立教練隊（我是教練）", systemImage: "person.3.sequence.fill")
                }
                .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
                .disabled(controller.isBusy || !controller.isConfigured)
                .listRowBackground(coachRowBackground)

                HStack {
                    TextField("輸入 4 位數代碼", text: $joinCode)
                        .keyboardType(.numberPad)
                        .font(.system(.title3, design: .monospaced))
                        .foregroundStyle(DSColor.onSurface)
                        .focused($focusedField, equals: .joinCode)
                        .onChange(of: joinCode) { _, new in
                            let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(TeamCode.length))
                            if digits != new { joinCode = digits }
                        }
                    Button("加入") {
                        focusedField = nil
                        Task { await controller.joinTeam(code: joinCode) }
                    }
                    .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                                          height: DSSize.pillButtonHeightCompact))
                    .disabled(!TeamCode.isValid(joinCode) || controller.isBusy || !controller.isConfigured)
                }
                .listRowBackground(coachRowBackground)

                if controller.isBusy {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowBackground(coachRowBackground)
                }
            } header: {
                Text("教練隊")
            } footer: {
                Text("建立教練隊的裝置即為教練，代碼 90 天有效。無需登入：知道代碼的人都能讀寫同隊資料（包含冒充教練或學員），僅適合熟人小團體。")
            }
        }
    }

    // MARK: - Coach: assign

    private var assignablePlans: [WorkoutPlan] {
        dataStore.workouts.filter { !$0.intervals.isEmpty && $0.sportMode != .dragonBoat } // 龍舟無間歇摘要，無法回報完成率
    }

    private var students: [TeamMember] {
        controller.members.filter {
            $0.deviceId.lowercased() != controller.deviceId.lowercased()
        }
    }

    private var assignSection: some View {
        Section("派課表") {
            Picker("課表", selection: $selectedPlanId) {
                Text("請選擇").tag(UUID?.none)
                ForEach(assignablePlans) { plan in
                    Text("\(plan.sportMode.displayName)・\(plan.name)").tag(UUID?.some(plan.id))
                }
            }
            .listRowBackground(coachRowBackground)

            Picker("對象", selection: $targetDeviceId) {
                Text("全隊").tag("")
                ForEach(students) { m in
                    Text(m.nickname).tag(m.deviceId)
                }
            }
            .listRowBackground(coachRowBackground)

            DatePicker("期限", selection: $dueAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .listRowBackground(coachRowBackground)

            Stepper("綠燈門檻 \(greenPercent)%", value: $greenPercent, in: 5...100, step: 5)
                .onChange(of: greenPercent) { _, new in
                    if yellowPercent > new { yellowPercent = new }
                }
                .listRowBackground(coachRowBackground)
            Stepper("黃燈門檻 \(yellowPercent)%", value: $yellowPercent, in: 0...greenPercent, step: 5)
                .listRowBackground(coachRowBackground)

            Button {
                guard let id = selectedPlanId, let plan = assignablePlans.first(where: { $0.id == id }) else { return }
                Task {
                    let ok = await controller.assign(plan: plan, dueAt: dueAt,
                                                     targetDeviceId: targetDeviceId.isEmpty ? nil : targetDeviceId,
                                                     green: Double(greenPercent) / 100,
                                                     yellow: Double(yellowPercent) / 100)
                    if ok { selectedPlanId = nil }
                }
            } label: {
                Label("派出課表", systemImage: "paperplane.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
            .disabled(selectedPlanId == nil || controller.isBusy)
            .listRowBackground(coachRowBackground)
        }
    }

    // MARK: - Coach: board

    private var boardSection: some View {
        Section {
            if controller.assignments.isEmpty {
                Text("尚未派出任何課表")
                    .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(coachRowBackground)
            } else {
                ForEach(controller.assignments) { a in
                    CoachAssignmentBoardView(
                        assignment: a,
                        rows: controller.boardRows(for: a),
                        incomplete: controller.incompleteMembers(for: a),
                        targetName: targetName(for: a),
                        onSelect: { row in overrideTarget = CoachOverrideTarget(assignment: a, row: row) }
                    )
                    .listRowBackground(coachRowBackground)
                    .swipeActions {
                        Button("刪除", role: .destructive) {
                            Task { await controller.deleteAssignment(a) }
                        }
                    }
                }
            }
        } header: {
            Text("教練看板")
        } footer: {
            Text("點學員可手動調整燈號並填寫原因。左滑可刪除派課（學員回報一併刪除）。")
        }
    }

    private func targetName(for a: CoachAssignment) -> String {
        guard let t = a.targetDeviceId, !t.isEmpty else { return "全隊" }
        return controller.members.first(where: { $0.deviceId.lowercased() == t.lowercased() })?.nickname
            ?? "學員 \(TeamDeviceID.shortID(t).prefix(4))"
    }

    // MARK: - Student: todo

    private var todoSection: some View {
        Section("我的待辦") {
            let list = controller.myAssignments
            if list.isEmpty {
                Text("目前沒有派給你的課表")
                    .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(coachRowBackground)
            } else {
                ForEach(list) { a in
                    CoachTodoRow(assignment: a,
                                 light: controller.myLight(for: a),
                                 rate: controller.myCompletion(for: a)?.completionRate,
                                 isPending: controller.isPending(a),
                                 onStart: startAction(for: a))
                    .listRowBackground(coachRowBackground)
                }
            }
        }
    }

    /// 「帶入執行」：先存 pending 再交給路由端執行；課表無法解析時回傳 nil（按鈕不顯示）
    private func startAction(for a: CoachAssignment) -> (() -> Void)? {
        guard let plan = a.plan else { return nil }
        let action: () -> Void = {
            controller.markStarted(a, planId: plan.id)
            onStartPlan(plan, a)
        }
        return action
    }

    // MARK: - Student: report

    /// 最近紀錄中可對應到 pending 派課者（只看最近 30 筆）
    private var reportCandidates: [CoachReportCandidate] {
        var out: [CoachReportCandidate] = []
        for act in activities.prefix(30) {
            if let a = controller.pendingAssignment(forSummaryJSON: act.workoutSummaryJSON,
                                                    activityStart: act.startTime) {
                out.append(CoachReportCandidate(activity: act, assignment: a))
            }
        }
        return out
    }

    private var reportSection: some View {
        Section {
            let candidates = reportCandidates
            if candidates.isEmpty {
                Text(controller.pending.isEmpty ? "按「帶入執行」完成課表後，可在此回報完成率" : "等待執行紀錄…（完成並儲存紀錄後出現）")
                    .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(coachRowBackground)
            } else {
                ForEach(candidates) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                            Text(item.assignment.title).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                            Text(item.activity.startTime.formatted(date: .abbreviated, time: .shortened))
                                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                            if let s = WorkoutExecutionSummary.decode(item.activity.workoutSummaryJSON) {
                                Text("完成率 \(Int((CompletionRate.calculate(summary: s) * 100).rounded()))%（\(s.completedSegments)/\(s.totalSegments) 段）")
                                    .font(DSFont.caption.monospacedDigit()).foregroundStyle(accent.color)
                            }
                        }
                        Spacer()
                        Button("回報") {
                            Task {
                                await controller.reportFromActivity(summaryJSON: item.activity.workoutSummaryJSON,
                                                                    activityStart: item.activity.startTime)
                            }
                        }
                        .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor,
                                                            fullWidth: false, height: DSSize.pillButtonHeightCompact))
                        .disabled(controller.isBusy)
                    }
                    .listRowBackground(coachRowBackground)
                }
            }
        } header: {
            Text("完成回報")
        } footer: {
            Text("開啟本頁時會自動回報對應的紀錄；未成功時可手動按「回報」。")
        }
    }

    /// 進入畫面時自動回報一次（每個畫面實例只跑一次）
    private func autoReportIfNeeded() async {
        guard !didAutoReport, controller.isInTeam, !controller.isCoach else { return }
        didAutoReport = true
        for item in reportCandidates {
            await controller.reportFromActivity(summaryJSON: item.activity.workoutSummaryJSON,
                                                activityStart: item.activity.startTime)
        }
    }
}

// MARK: - Report candidate

/// 一筆可回報的執行紀錄（SwiftData 物件 + 對應派課）
struct CoachReportCandidate: Identifiable {
    let activity: DragonBoatActivity
    let assignment: CoachAssignment
    var id: UUID { activity.id }
}

// MARK: - Override target / sheet

struct CoachOverrideTarget: Identifiable {
    var assignment: CoachAssignment
    var row: CoachBoardRow
    var id: String { assignment.id + "|" + row.deviceId }
}

private struct CoachOverrideSheet: View {
    let target: CoachOverrideTarget
    let onSave: (CoachLight?, String) -> Void

    @Environment(\.dismiss) private var dismiss
    /// 呈現端注入的模式色（sheet 繼承環境）
    @Environment(\.dsAccent) private var accent
    @State private var selection: CoachLight?
    @State private var reason: String

    init(target: CoachOverrideTarget, onSave: @escaping (CoachLight?, String) -> Void) {
        self.target = target
        self.onSave = onSave
        _selection = State(initialValue: target.row.completion?.statusOverride)
        _reason = State(initialValue: target.row.completion?.overrideReason ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("學員", value: target.row.nickname)
                    LabeledContent("課表", value: target.assignment.title)
                    LabeledContent("完成率", value: target.row.rate.map { "\(Int(($0 * 100).rounded()))%" } ?? "未回報")
                }
                .listRowBackground(coachRowBackground)
                Section("燈號") {
                    Picker("燈號", selection: $selection) {
                        Text("自動判定（清除覆寫）").tag(CoachLight?.none)
                        ForEach(CoachLight.overridable) { l in
                            Label(l.label, systemImage: "circle.fill")
                                .foregroundStyle(l.color)
                                .tag(CoachLight?.some(l))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .listRowBackground(coachRowBackground)
                Section("原因") {
                    TextField("例：身體不適已請假", text: $reason, axis: .vertical)
                        .lineLimit(2...4)
                        .foregroundStyle(DSColor.onSurface)
                }
                .listRowBackground(coachRowBackground)
            }
            .scrollContentBackground(.hidden)
            .background(DSColor.background.ignoresSafeArea())
            .navigationTitle("調整燈號")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        onSave(selection, reason)
                        dismiss()
                    }
                }
            }
        }
        .tint(accent.color)
    }
}

// MARK: - Board

private struct CoachAssignmentBoardView: View {
    let assignment: CoachAssignment
    let rows: [CoachBoardRow]
    let incomplete: [TeamMember]
    let targetName: String
    let onSelect: (CoachBoardRow) -> Void

    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if rows.isEmpty {
                Text("尚無學員加入").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            } else {
                ForEach(rows) { row in
                    Button { onSelect(row) } label: {
                        HStack(spacing: DSSpacing.sm) {
                            Circle().fill(row.light.color).frame(width: 12, height: 12)
                                .accessibilityHidden(true)
                            Text(row.nickname).foregroundStyle(DSColor.onSurface)
                            if row.isOverridden {
                                Image(systemName: "hand.raised.fill").font(DSFont.caption).foregroundStyle(DSColor.warning)
                            }
                            Spacer()
                            Text(row.rate.map { "\(Int(($0 * 100).rounded()))%" } ?? row.light.label)
                                .font(DSFont.bodySmall.monospacedDigit())
                                .foregroundStyle(DSColor.secondaryText)
                        }
                        .frame(minHeight: DSSize.minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if !incomplete.isEmpty {
                    Text("未完成：" + incomplete.map(\.nickname).joined(separator: "、"))
                        .font(DSFont.label)
                        .foregroundStyle(CoachLight.isOverdue(dueAt: assignment.dueAt, now: Date()) ? DSColor.danger : DSColor.warning)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(assignment.title).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text("\(targetName)・期限 \(assignment.dueAt.formatted(date: .abbreviated, time: .shortened))・綠 \(Int((assignment.greenThreshold * 100).rounded()))% / 黃 \(Int((assignment.yellowThreshold * 100).rounded()))%")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
    }
}

// MARK: - Todo row

private struct CoachTodoRow: View {
    let assignment: CoachAssignment
    let light: CoachLight
    let rate: Double?
    let isPending: Bool
    /// nil = 課表內容無法解析，不能帶入執行
    let onStart: (() -> Void)?
    @Environment(\.dsAccent) private var accent

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            Circle().fill(light.color).frame(width: 14, height: 14)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(assignment.title).font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text("期限 \(assignment.dueAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(DSFont.caption)
                    .foregroundStyle(CoachLight.isOverdue(dueAt: assignment.dueAt, now: Date()) ? DSColor.danger : DSColor.secondaryText)
                Text(rate.map { "\(light.label)・完成率 \(Int(($0 * 100).rounded()))%" }
                     ?? (isPending ? "執行中／待回報" : light.label))
                    .font(DSFont.caption).foregroundStyle(light.color)
            }
            Spacer()
            if let onStart {
                Button("帶入執行", action: onStart)
                    .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor,
                                                        fullWidth: false, height: DSSize.pillButtonHeightCompact))
            } else {
                Text("課表無法讀取").font(DSFont.caption).foregroundStyle(DSColor.danger)
            }
        }
    }
}

// MARK: - Light color

extension CoachLight {
    /// 燈號色：固定功能色語意（綠 success / 黃 warning / 紅 danger）；待回報為次要文字色（亦作文字色，需 ≥ 4.5:1）
    var color: Color {
        switch self {
        case .green:   return DSColor.success
        case .yellow:  return DSColor.warning
        case .red:     return DSColor.danger
        case .pending: return DSColor.secondaryText
        }
    }
}
