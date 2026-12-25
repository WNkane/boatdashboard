import SwiftUI
import UniformTypeIdentifiers

// MARK: - 約騎畫面（公路車模式專屬）
//
// 約騎首頁：狀態訊息 → 暱稱 → 輸入團碼 / 開團 → 我的約騎（載入中 / 空 / 錯誤 / 清單）
// 開團表單：sheet（自帶 NavigationStack，比照 FuelingPlanEditorView 等表單 sheet）
// 詳情頁：在 AppView 根層 NavigationStack 內以 navigationDestination(item:) push（比照 RecordsView）
// 樣式：DSColor.background 底、DSColor.surface 列背景、模式色 accent（由上層 .dsAccent 注入）。
// 本畫面不自帶 NavigationStack，由上層路由包覆。
// 詳情頁「邀請」區塊：分享邀請（ShareLink，單一字串 = 摘要 + 落地頁連結，理由見 GroupRideInvite.swift）+ 邀請 QR。
// 點名 / 出發屬後續階段；掃到點名 QR 時本階段只提示「即將開放」。

private let rideRowBackground = DSColor.surface

// MARK: - 共用格式

enum GroupRideFormat {
    static func startText(_ date: Date?) -> String {
        guard let date else { return "時間未定" }
        return date.formatted(.dateTime.month().day().weekday(.abbreviated).hour().minute())
    }

    static func distanceText(_ meters: Double?) -> String? {
        guard let meters, meters.isFinite, meters > 0 else { return nil }
        return String(format: "%.1f km", meters / 1000)
    }

    static func ascentText(_ meters: Double?) -> String? {
        guard let meters, meters.isFinite, meters >= 0 else { return nil }
        // -0.0 通過 >= 0，但 %.0f 會輸出「-0」：正規化為 +0
        return String(format: "%.0f m", meters == 0 ? 0 : meters)
    }

    /// 提示訊息配色：依語意型別，不從文字內容反推
    static func bannerColor(_ tone: GroupRideBanner.Tone) -> Color {
        switch tone {
        case .success: return DSColor.success
        case .info:    return DSColor.info
        case .warning: return DSColor.warning
        case .error:   return DSColor.danger
        }
    }

    static func bannerIcon(_ tone: GroupRideBanner.Tone) -> String {
        switch tone {
        case .success: return "checkmark.circle.fill"
        case .info:    return "info.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .error:   return "exclamationmark.triangle.fill"
        }
    }

    static func statusTint(_ status: GroupRideStatus, accent: Color) -> Color {
        switch status {
        case .open:      return accent
        case .departed:  return DSColor.info
        case .finished:  return DSColor.secondaryText
        case .cancelled: return DSColor.danger
        case .unknown:   return DSColor.warning
        }
    }
}

// MARK: - 約騎首頁

@MainActor
struct GroupRideView: View {
    @ObservedObject var controller: GroupRideController
    @Environment(\.dsAccent) private var accent

    @State private var codeInput = ""
    @State private var showCreate = false
    @State private var createdRide: GroupRide? = nil
    @FocusState private var focusedField: Field?

    private enum Field { case nickname, code }

    var body: some View {
        List {
            if let banner = controller.statusMessage {
                Section {
                    Label(banner.text, systemImage: GroupRideFormat.bannerIcon(banner.tone))
                        .font(DSFont.bodySmall)
                        .foregroundStyle(GroupRideFormat.bannerColor(banner.tone))
                        .listRowBackground(rideRowBackground)
                }
            }

            nicknameSection
            joinSection
            myRidesSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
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
        .task { await controller.loadMyRides() }
        // Deep link 由 AppView 的 task 消費（本頁是 NavigationStack 根頁，push 詳情時 onDisappear 會取消本頁 task）。
        // 本頁只同步開團表單忙碌狀態給消費端，並在 push 詳情時收起鍵盤。
        .onChange(of: showCreate || createdRide != nil, initial: true) { _, active in
            controller.isCreateSheetActive = active
        }
        .onChange(of: controller.selectedRide?.id) { _, new in
            if new != nil { focusedField = nil }
        }
        .refreshable { await controller.loadMyRides() }
        .sheet(isPresented: $showCreate, onDismiss: {
            // sheet 完全關閉後才 push 詳情，避免 dismiss 與 push 動畫互相干擾
            if let ride = createdRide {
                createdRide = nil
                controller.selectedRide = ride
            }
        }) {
            GroupRideCreateView(controller: controller) { ride in
                createdRide = ride
            }
            .environment(\.dsAccent, accent)
        }
        .navigationDestination(item: $controller.selectedRide) { ride in
            GroupRideDetailView(controller: controller, ride: ride)
                .environment(\.dsAccent, accent)
        }
    }

    // MARK: Nickname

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
            .listRowBackground(rideRowBackground)
        } footer: {
            Text("報名名單顯示此暱稱；與「隊友追蹤」「教練模式」共用。")
        }
    }

    // MARK: Join / create

    private var normalizedCode: String { GroupRideCode.normalized(codeInput) }

    private var joinSection: some View {
        Section {
            HStack {
                TextField("輸入 6 碼團碼", text: $codeInput)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(DSColor.onSurface)
                    .focused($focusedField, equals: .code)
                    .submitLabel(.search)
                    .onSubmit { lookup() }
                    .onChange(of: codeInput) { _, new in
                        // 只限制長度（含空白容忍），大小寫與空白於查詢時正規化
                        if new.count > 12 { codeInput = String(new.prefix(12)) }
                    }
                Button("查詢") { lookup() }
                    .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                                          height: DSSize.pillButtonHeightCompact))
                    .disabled(normalizedCode.isEmpty || controller.isBusy)
            }
            .listRowBackground(rideRowBackground)

            if !codeInput.isEmpty && normalizedCode.count >= GroupRideCode.length && !GroupRideCode.isValid(normalizedCode) {
                Text("團碼為 6 碼英數字，不含 I、L、O、0、1")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.danger)
                    .listRowBackground(rideRowBackground)
            }

            Button {
                focusedField = nil
                showCreate = true
            } label: {
                Label("開團", systemImage: "plus.circle.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
            .disabled(controller.isBusy || !controller.isConfigured)
            .listRowBackground(rideRowBackground)

            if controller.isBusy {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowBackground(rideRowBackground)
            }
        } header: {
            Text("加入或開團")
        } footer: {
            Text("無需登入：知道團碼的人都能看到團資訊與報名名單（暱稱），團碼只分享給信任的人。")
        }
    }

    private func lookup() {
        focusedField = nil
        let raw = codeInput
        Task {
            if let ride = await controller.findRide(code: raw) {
                codeInput = ""
                controller.selectedRide = ride
            }
        }
    }

    // MARK: My rides

    @ViewBuilder
    private var myRidesSection: some View {
        Section {
            // 注意：`case .a, .b where cond` 的 where 只套用在最後一個 pattern，故兩個都明寫
            switch controller.listState {
            case .idle where controller.myRides.isEmpty,
                 .loading where controller.myRides.isEmpty:
                HStack(spacing: DSSpacing.sm) {
                    ProgressView()
                    Text("載入中…").foregroundStyle(DSColor.secondaryText)
                }
                .listRowBackground(rideRowBackground)
            default:
                if case .failed(let msg) = controller.listState {
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Label(msg, systemImage: "exclamationmark.triangle.fill")
                            .font(DSFont.bodySmall)
                            .foregroundStyle(DSColor.danger)
                        Button("重試") { Task { await controller.loadMyRides() } }
                            .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                                                  height: DSSize.pillButtonHeightCompact))
                    }
                    .padding(.vertical, DSSpacing.xxs)
                    .listRowBackground(rideRowBackground)
                }
                if controller.myRides.isEmpty {
                    if controller.listState == .loaded {
                        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                            Text("還沒有約騎").font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                            Text("輸入朋友給你的團碼加入，或按「開團」揪團。")
                                .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                        }
                        .padding(.vertical, DSSpacing.xxs)
                        .listRowBackground(rideRowBackground)
                    }
                } else {
                    ForEach(controller.myRides) { ride in
                        Button { controller.selectedRide = ride } label: {
                            GroupRideRowView(ride: ride, isLeader: controller.isLeader(ride))
                        }
                        .listRowBackground(rideRowBackground)
                    }
                }
            }
        } header: {
            Text("我的約騎")
        } footer: {
            Text("列出你開的團與報名中的團；已過期的團不顯示。")
        }
    }
}

// MARK: - 清單列

struct GroupRideRowView: View {
    let ride: GroupRide
    let isLeader: Bool
    @Environment(\.dsAccent) private var accent

    var body: some View {
        HStack(alignment: .top, spacing: DSSpacing.sm) {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(ride.title.isEmpty ? "未命名約騎" : ride.title)
                    .font(DSFont.headline)
                    .foregroundStyle(DSColor.onSurface)
                    .lineLimit(2)
                Text(GroupRideFormat.startText(ride.startAt))
                    .font(DSFont.bodySmall)
                    .foregroundStyle(DSColor.secondaryText)
                if let mp = ride.meetingPoint {
                    Label(mp, systemImage: "mappin.and.ellipse")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(1)
                }
                HStack(spacing: DSSpacing.xxs) {
                    DSTag(text: ride.intensity.displayName, tint: accent.color)
                    DSTag(text: ride.status.displayName,
                          tint: GroupRideFormat.statusTint(ride.status, accent: accent.color))
                    if isLeader {
                        DSTag(text: "團長", systemImage: "crown.fill", tint: DSColor.warning)
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(DSFont.caption)
                .foregroundStyle(DSColor.tertiaryText)
                .padding(.top, DSSpacing.xxs)
        }
        .padding(.vertical, DSSpacing.xxs)
        .contentShape(Rectangle())
    }
}

// MARK: - 開團表單

@MainActor
struct GroupRideCreateView: View {
    @ObservedObject var controller: GroupRideController
    let onCreated: (GroupRide) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dsAccent) private var accent

    @State private var draft: GroupRideDraft
    @State private var issues: [GroupRideFormIssue] = []
    @State private var submitError: String? = nil
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var gpxError: String? = nil
    /// 表單開啟時間（DatePicker 範圍基準）。用 @State：父層重繪重建 struct 時不會被重設成新的 Date()
    @State private var openedAt: Date

    init(controller: GroupRideController, onCreated: @escaping (GroupRide) -> Void) {
        _controller = ObservedObject(wrappedValue: controller)
        self.onCreated = onCreated
        let now = Date()
        _openedAt = State(initialValue: now)
        _draft = State(initialValue: GroupRideDraft(startAt: Self.defaultStart(now: now)))
    }

    /// 預設開始時間：至少 1 小時後的整點
    static func defaultStart(now: Date) -> Date {
        let cal = Calendar.current
        let later = now.addingTimeInterval(3600)
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: later)
        let floored = cal.date(from: comps) ?? later
        return floored < later ? floored.addingTimeInterval(3600) : floored
    }

    var body: some View {
        NavigationStack {
            Form {
                if !issues.isEmpty || submitError != nil {
                    Section {
                        ForEach(issues.indices, id: \.self) { i in
                            Label(issues[i].message, systemImage: "exclamationmark.circle.fill")
                                .font(DSFont.bodySmall)
                                .foregroundStyle(DSColor.danger)
                        }
                        if let submitError {
                            Label(submitError, systemImage: "exclamationmark.triangle.fill")
                                .font(DSFont.bodySmall)
                                .foregroundStyle(DSColor.danger)
                        }
                    } header: {
                        Text("請修正以下項目")
                    }
                    .listRowBackground(rideRowBackground)
                }

                Section {
                    TextField("例：週六碧潭—石碇", text: $draft.title)
                    counter(GroupRideValidation.charCount(GroupRideValidation.trimmed(draft.title)),
                            max: GroupRideValidation.titleMax)
                } header: {
                    Text("標題（必填）")
                }
                .listRowBackground(rideRowBackground)

                Section {
                    DatePicker("開始時間", selection: $draft.startAt,
                               in: GroupRideValidation.pickerRange(now: openedAt),
                               displayedComponents: [.date, .hourAndMinute])
                    TextField("集合點（選填）", text: $draft.meetingPoint)
                    counter(GroupRideValidation.charCount(GroupRideValidation.trimmed(draft.meetingPoint)),
                            max: GroupRideValidation.meetingPointMax)
                } header: {
                    Text("時間與集合")
                } footer: {
                    Text("團會在開始時間 7 天後自動過期。")
                }
                .listRowBackground(rideRowBackground)

                intensitySection

                Section {
                    TextField("配速、補給點、天候備案…（選填）", text: $draft.notes, axis: .vertical)
                        .lineLimit(3...8)
                    counter(GroupRideValidation.charCount(GroupRideValidation.trimmed(draft.notes)),
                            max: GroupRideValidation.notesMax)
                } header: {
                    Text("備註")
                }
                .listRowBackground(rideRowBackground)

                gpxSection
            }
            .scrollContentBackground(.hidden)
            .background(DSColor.background.ignoresSafeArea())
            .tint(accent.color)
            .navigationTitle("開團")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(controller.isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if controller.isBusy {
                        ProgressView()
                    } else {
                        Button("建立") { submit() }
                            .disabled(isImporting)
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: GPXFileType.importTypes,
                          allowsMultipleSelection: false) { result in
                handleImport(result)
            }
            .interactiveDismissDisabled(controller.isBusy)
        }
    }

    private func counter(_ count: Int, max: Int) -> some View {
        Text("\(count) / \(max)")
            .font(DSFont.caption.monospacedDigit())
            .foregroundStyle(count > max ? DSColor.danger : DSColor.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var intensitySection: some View {
        Section {
            ForEach(GroupRideIntensity.allCases) { level in
                Button {
                    draft.intensity = level
                } label: {
                    HStack(alignment: .top, spacing: DSSpacing.sm) {
                        Image(systemName: draft.intensity == level ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(draft.intensity == level ? accent.color : DSColor.tertiaryText)
                            .font(DSFont.body)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(level.displayName)
                                .font(DSFont.headline)
                                .foregroundStyle(DSColor.onSurface)
                            Text(level.summary)
                                .font(DSFont.caption)
                                .foregroundStyle(DSColor.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(draft.intensity == level ? .isSelected : [])
            }
        } header: {
            Text("強度")
        } footer: {
            Text("均速為平路參考，實際依路線、風向與團員狀況調整。")
        }
        .listRowBackground(rideRowBackground)
    }

    private var gpxSection: some View {
        Section {
            if let gpx = draft.gpx {
                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    Text(gpx.fileName).foregroundStyle(DSColor.onSurface).lineLimit(1)
                    let dist = GroupRideFormat.distanceText(gpx.distanceMeters) ?? "—"
                    let ascent = GroupRideFormat.ascentText(gpx.ascentMeters) ?? "—（檔案無高度資料）"
                    Text("距離 \(dist)・爬升 \(ascent)")
                        .font(DSFont.caption.monospacedDigit())
                        .foregroundStyle(DSColor.secondaryText)
                }
                Button(role: .destructive) {
                    draft.gpx = nil
                    gpxError = nil
                } label: {
                    Label("移除路線", systemImage: "trash")
                }
            }
            Button {
                gpxError = nil
                showImporter = true
            } label: {
                if isImporting {
                    HStack { ProgressView(); Text("解析中…") }
                } else {
                    Label(draft.gpx == nil ? "匯入 GPX" : "更換 GPX", systemImage: "map")
                }
            }
            .disabled(isImporting || controller.isBusy)
            if let gpxError {
                Label(gpxError, systemImage: "exclamationmark.triangle.fill")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.danger)
            }
        } header: {
            Text("GPX 路線（選填）")
        } footer: {
            Text("檔案上限 1.5 MB；過大時請用路線工具精簡軌跡點，或移除時間 / 心率等延伸資料。")
        }
        .listRowBackground(rideRowBackground)
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure(let error) = result { gpxError = "無法開啟檔案：\(error.localizedDescription)" }
            return
        }
        isImporting = true
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                GroupRideGPXLoader.load(url: url)
            }.value
            isImporting = false
            switch outcome {
            case .success(let attachment):
                draft.gpx = attachment
                gpxError = nil
                issues.removeAll { issue in
                    switch issue {
                    case .gpxTooLarge, .gpxTooManyCharacters, .gpxNotText,
                         .gpxDistanceOutOfRange, .gpxAscentOutOfRange:
                        return true
                    default:
                        return false
                    }
                }
            case .failure(let error):
                gpxError = error.message
            }
        }
    }

    private func submit() {
        submitError = nil
        let snapshot = draft
        Task {
            let result = await controller.createRide(snapshot)
            issues = result.issues
            submitError = result.error
            if let outcome = result.outcome {
                onCreated(outcome.ride)
                dismiss()
            }
        }
    }
}

// MARK: - 詳情頁

@MainActor
struct GroupRideDetailView: View {
    @ObservedObject var controller: GroupRideController
    let ride: GroupRide

    @Environment(\.dsAccent) private var accent
    @Environment(\.scenePhase) private var scenePhase
    @State private var showCancelConfirm = false

    /// 控制器內同一團的最新資料（狀態可能被團長更新）；切團期間退回傳入值
    private var current: GroupRide {
        if let r = controller.detailRide, r.id == ride.id { return r }
        return ride
    }

    private struct PollKey: Equatable {
        let rideId: String
        let active: Bool
    }

    var body: some View {
        List {
            infoSection
            inviteSection
            signupSection
            rosterSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .tint(accent.color)
        .navigationTitle(current.title.isEmpty ? "約騎" : current.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            controller.openDetail(ride)
            // openDetail 切團時會清 detailMessage，點名提示須在其後設定
            controller.showPendingCheckinNotice(for: ride)
        }
        .onDisappear { controller.closeDetail(ride.id) }
        // TODO(階段3)：此處在查團前就消費同團待點名（離線時提示會被隨後的查團錯誤覆蓋）；
        // 真點名改由 openPendingDeepLink 查團成功後觸發，屆時移除此 onChange 消費。
        .onChange(of: controller.pendingCheckin) { _, new in
            if new != nil { controller.showPendingCheckinNotice(for: current) }
        }
        // 輪詢生命週期綁定畫面：離開頁面或 App 不在前景時 task 被取消，回到前景時重新整理並恢復輪詢
        .task(id: PollKey(rideId: ride.id, active: scenePhase == .active)) {
            controller.openDetail(ride)
            guard scenePhase == .active else { return }
            await controller.refreshDetail(rideId: ride.id)
            await controller.pollSignups(rideId: ride.id, startImmediately: false)
        }
        .refreshable { await controller.refreshDetail(rideId: ride.id) }
        .confirmationDialog("確定取消報名？", isPresented: $showCancelConfirm, titleVisibility: .visible) {
            Button("取消報名", role: .destructive) {
                Task { await controller.cancelSignup(current) }
            }
            Button("保留報名", role: .cancel) {}
        } message: {
            Text("取消後可以再重新報名。")
        }
    }

    // MARK: Info

    private var infoSection: some View {
        let r = current
        return Section {
            VStack(spacing: DSSpacing.xs) {
                Text("團碼").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(r.code)
                    .font(DSFont.display)
                    .foregroundStyle(accent.color)
                    .tracking(6)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                    .accessibilityLabel("團碼 \(r.code.map { String($0) }.joined(separator: " "))")
                HStack(spacing: DSSpacing.xxs) {
                    DSTag(text: r.status.displayName, tint: GroupRideFormat.statusTint(r.status, accent: accent.color))
                    DSTag(text: "強度：\(r.intensity.displayName)", tint: accent.color)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DSSpacing.xs)
            .listRowBackground(rideRowBackground)

            infoRow("時間", value: GroupRideFormat.startText(r.startAt), icon: "calendar")
            infoRow("集合點", value: r.meetingPoint ?? "未提供", icon: "mappin.and.ellipse")
            infoRow("團長", value: r.leaderNickname ?? "未知", icon: "crown.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text("強度說明").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                Text(r.intensity.summary).font(DSFont.bodySmall).foregroundStyle(DSColor.onSurface)
            }
            .listRowBackground(rideRowBackground)

            if let dist = GroupRideFormat.distanceText(r.distanceMeters) {
                let ascent = GroupRideFormat.ascentText(r.ascentMeters).map { "・爬升 \($0)" } ?? ""
                infoRow("路線", value: "\(dist)\(ascent)", icon: "map")
            }
            if let notes = r.notes {
                VStack(alignment: .leading, spacing: 2) {
                    Text("備註").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                    Text(notes).font(DSFont.bodySmall).foregroundStyle(DSColor.onSurface)
                        .textSelection(.enabled)
                }
                .listRowBackground(rideRowBackground)
            }
        } footer: {
            Text("知道團碼的人都能看到此頁與報名名單，團碼只分享給信任的人。")
        }
    }

    // MARK: Invite（分享 + QR）

    /// 只在報名中顯示：已出發 / 結束 / 取消 / 未知狀態的團無法報名，不再提供邀請
    @ViewBuilder
    private var inviteSection: some View {
        let r = current
        if r.status == .open {
            Section {
                if let url = GroupRideInvite.landingURL(for: r) {
                    ShareLink(item: GroupRideShareText.make(ride: r),
                              subject: Text(GroupRideShareText.subject(for: r))) {
                        Label("分享邀請", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
                    .listRowBackground(rideRowBackground)

                    GroupRideInviteQRView(payload: url.absoluteString,
                                          code: GroupRideLink.linkCode(r.code) ?? r.code)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DSSpacing.xs)
                        .listRowBackground(rideRowBackground)
                } else {
                    Label("團碼格式異常，無法產生邀請連結", systemImage: "exclamationmark.triangle.fill")
                        .font(DSFont.bodySmall)
                        .foregroundStyle(DSColor.warning)
                        .listRowBackground(rideRowBackground)
                }
            } header: {
                Text("邀請")
            } footer: {
                Text("分享到 LINE 等 App 會附上活動摘要與報名連結；面對面可直接讓朋友掃 QR。")
            }
        }
    }

    private func infoRow(_ label: String, value: String, icon: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
            Label(label, systemImage: icon)
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.secondaryText)
            Spacer(minLength: DSSpacing.sm)
            Text(value)
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.onSurface)
                .multilineTextAlignment(.trailing)
        }
        .listRowBackground(rideRowBackground)
    }

    // MARK: Signup

    @ViewBuilder
    private var signupSection: some View {
        let r = current
        Section {
            if let banner = controller.detailMessage {
                Label(banner.text, systemImage: GroupRideFormat.bannerIcon(banner.tone))
                    .font(DSFont.bodySmall)
                    .foregroundStyle(GroupRideFormat.bannerColor(banner.tone))
                    .listRowBackground(rideRowBackground)
            }
            if !controller.hasLoadedSignups {
                if let err = controller.signupsError {
                    // 初次載入失敗：不可卡在 loading，顯示錯誤與手動重試
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(DSFont.bodySmall)
                            .foregroundStyle(DSColor.danger)
                        retryButton
                    }
                    .padding(.vertical, DSSpacing.xxs)
                    .listRowBackground(rideRowBackground)
                } else {
                    HStack(spacing: DSSpacing.sm) {
                        ProgressView()
                        Text("讀取報名狀態…").foregroundStyle(DSColor.secondaryText)
                    }
                    .listRowBackground(rideRowBackground)
                }
            } else {
                signupControl(for: r)
                    .listRowBackground(rideRowBackground)
            }
        } header: {
            Text("報名")
        }
    }

    @ViewBuilder
    private func signupControl(for r: GroupRide) -> some View {
        switch controller.signupAction(for: r) {
        case .signUp:
            let again = controller.mySignup?.status == .cancelled
            Button {
                Task { await controller.signUp(r) }
            } label: {
                Text(controller.isLeader(r) ? "報名（團長）" : (again ? "重新報名" : "報名"))
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
            .disabled(controller.isBusy)
        case .cancel:
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Label("你已報名", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(DSColor.success)
                Button("取消報名") { showCancelConfirm = true }
                    .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger))
                    .disabled(controller.isBusy)
            }
        case .leaderLocked:
            Label("你是團長，已在名單中（團長不能取消報名）", systemImage: "crown.fill")
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.onSurface)
        case .closed(let registered):
            Label("此團\(r.status.displayName)，無法報名或取消" + (registered ? "；你在名單中" : ""),
                  systemImage: "lock.fill")
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.secondaryText)
        }
    }

    /// 手動重試：重讀團資訊與名單（不依賴下一輪輪詢）
    private var retryButton: some View {
        Button("重試") {
            Task { await controller.refreshDetail(rideId: ride.id) }
        }
        .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                              height: DSSize.pillButtonHeightCompact))
    }

    // MARK: Roster

    private var rosterSection: some View {
        let rows = controller.rosterRows(for: current)
        return Section {
            // 初次載入失敗由報名區塊顯示錯誤 + 重試；這裡只處理「已有名單、後續更新失敗」
            if controller.hasLoadedSignups, let err = controller.signupsError {
                HStack(alignment: .center, spacing: DSSpacing.sm) {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.danger)
                    Spacer(minLength: 0)
                    retryButton
                }
                .listRowBackground(rideRowBackground)
            }
            if controller.hasLoadedSignups && rows.isEmpty {
                Text("目前還沒有人報名")
                    .foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(rideRowBackground)
            }
            ForEach(rows) { row in
                HStack(spacing: DSSpacing.sm) {
                    Image(systemName: "person.crop.circle.fill")
                        .foregroundStyle(row.isLeader ? DSColor.warning : DSColor.tertiaryText)
                    Text(row.signup.nickname.isEmpty ? "未命名" : row.signup.nickname)
                        .foregroundStyle(DSColor.onSurface)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if row.isMe { DSTag(text: "我", tint: accent.color) }
                    if row.isLeader { DSTag(text: "團長", systemImage: "crown.fill", tint: DSColor.warning) }
                }
                .listRowBackground(rideRowBackground)
            }
        } header: {
            Text(controller.hasLoadedSignups ? "報名名單（\(rows.count) 人）" : "報名名單")
        } footer: {
            Text("停留在此頁時每 10 秒自動更新。")
        }
    }
}

// MARK: - 邀請 QR 區塊

/// 固定白底黑碼（深色模式也維持，確保相機可掃）+ 團碼大字 + 說明。
/// QR 以 nearest 取樣整數倍產生，顯示時 `.interpolation(.none)` 放大不糊。
struct GroupRideInviteQRView: View {
    let payload: String
    let code: String

    @State private var image: CGImage? = nil
    @State private var failed = false

    private static let side: CGFloat = 220

    var body: some View {
        VStack(spacing: DSSpacing.xs) {
            Group {
                if let image {
                    Image(image, scale: 1, label: Text("約騎邀請 QR Code，團碼 \(code)"))
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                } else if failed {
                    Label("無法產生 QR Code，請改用「分享邀請」或團碼", systemImage: "qrcode")
                        .font(DSFont.caption)
                        .foregroundStyle(Color.black.opacity(0.7))
                        .multilineTextAlignment(.center)
                } else {
                    ProgressView().tint(Color.black)
                }
            }
            .frame(width: Self.side, height: Self.side)

            Text(code)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .tracking(4)
                .foregroundStyle(Color.black)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .accessibilityLabel("團碼 \(code.map { String($0) }.joined(separator: " "))")
            Text("掃碼看約騎 / 報名")
                .font(DSFont.bodySmall)
                .foregroundStyle(Color.black.opacity(0.7))
        }
        .padding(DSSpacing.md)
        .background(RoundedRectangle(cornerRadius: DSRadius.md).fill(Color.white))
        // 區塊內固定淺色語意（ProgressView 等系統元件不隨深色模式反白）
        .environment(\.colorScheme, .light)
        .task(id: payload) {
            let generated = GroupRideQRCode.makeCGImage(from: payload)
            image = generated
            failed = generated == nil
        }
    }
}
