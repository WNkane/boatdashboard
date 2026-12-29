import SwiftUI

// MARK: - 騎完摘要頁（sheet，自帶 NavigationStack）
//
// 由詳情頁（departed / finished）開啟。內容：摘要欄位未啟用提示 → 操作提示 → 統計卡 → 路線 / 時間 →
// 名單分組（完騎 / 已到未完騎 / 未到 / 已取消）→ 分享文字摘要。規則見 GroupRideSummary.swift。
// 名單由 controller.pollSummary 每 10 秒更新（sheet 關閉或 App 進背景時 task 取消）；
// 團資訊沿用詳情頁的輪詢（detailRide）。

private let summaryRowBackground = DSColor.surface

@MainActor
struct GroupRideSummarySheet: View {
    @ObservedObject var controller: GroupRideController
    let rideId: String
    /// 詳情狀態切走時的退回值（正常情況使用 controller.detailRide）
    let fallbackRide: GroupRide

    @Environment(\.dsAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// 標記完騎對話框的對象與輸入
    @State private var markTarget: RideSignup? = nil
    @State private var distanceText = ""
    @State private var durationText = ""
    /// 取消完騎確認
    @State private var undoTarget: RideSignup? = nil

    private var ride: GroupRide {
        if let r = controller.detailRide, r.id == rideId { return r }
        return fallbackRide
    }

    var body: some View {
        let r = ride
        let now = Date()
        let summary = controller.summary(for: r, now: now)
        NavigationStack {
            List {
                bannerSection
                statsSection(summary)
                timeSection(r, summary: summary)
                rosterSections(r, summary: summary)
                shareSection(r, summary: summary, now: now)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(DSColor.background.ignoresSafeArea())
            .tint(accent.color)
            .navigationTitle("騎完摘要")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
            .refreshable { await controller.loadSummary(rideId: rideId) }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await controller.pollSummary(rideId: rideId)
        }
        .alert("標記完騎",
               isPresented: Binding(get: { markTarget != nil }, set: { if !$0 { markTarget = nil } }),
               presenting: markTarget) { target in
            TextField("個人距離（km，選填）", text: $distanceText)
                .keyboardType(.decimalPad)
            TextField("個人用時（分鐘，選填）", text: $durationText)
                .keyboardType(.numberPad)
            Button("標記完騎") { submitMark(target) }
            Button("取消", role: .cancel) { markTarget = nil }
        } message: { target in
            Text("為「\(GroupRideScanDecision.displayName(target.nickname))」標記完騎。距離預填計畫距離、用時預填推算值，可修改或清空。")
        }
        .confirmationDialog("取消完騎標記？",
                            isPresented: Binding(get: { undoTarget != nil }, set: { if !$0 { undoTarget = nil } }),
                            titleVisibility: .visible,
                            presenting: undoTarget) { target in
            Button("取消「\(GroupRideScanDecision.displayName(target.nickname))」的完騎", role: .destructive) {
                let deviceId = target.deviceId
                let r = ride
                undoTarget = nil
                Task { await controller.setFinished(r, deviceId: deviceId, finished: false) }
            }
            Button("保留", role: .cancel) { undoTarget = nil }
        } message: { _ in
            Text("完騎時間與個人距離 / 用時會一併清除。")
        }
    }

    // MARK: 提示

    @ViewBuilder
    private var bannerSection: some View {
        let unavailable = controller.summaryFieldsAvailable == false
        if unavailable || controller.summaryMessage != nil || controller.summaryError != nil {
            Section {
                if unavailable {
                    Label(GroupRideSummaryMessages.fieldsUnavailableBanner, systemImage: "exclamationmark.circle.fill")
                        .font(DSFont.bodySmall)
                        .foregroundStyle(DSColor.warning)
                        .listRowBackground(summaryRowBackground)
                }
                if let banner = controller.summaryMessage {
                    Label(banner.text, systemImage: GroupRideFormat.bannerIcon(banner.tone))
                        .font(DSFont.bodySmall)
                        .foregroundStyle(GroupRideFormat.bannerColor(banner.tone))
                        .listRowBackground(summaryRowBackground)
                }
                if let err = controller.summaryError {
                    HStack(alignment: .center, spacing: DSSpacing.sm) {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(DSFont.caption)
                            .foregroundStyle(DSColor.danger)
                        Spacer(minLength: 0)
                        Button("重試") {
                            Task { await controller.loadSummary(rideId: rideId) }
                        }
                        .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                                              height: DSSize.pillButtonHeightCompact))
                    }
                    .listRowBackground(summaryRowBackground)
                }
            }
        }
    }

    // MARK: 統計卡

    private func statsSection(_ s: GroupRideSummary) -> some View {
        Section {
            HStack(spacing: DSSpacing.xs) {
                statTile("報名", value: s.registeredCount, tint: DSColor.onSurface)
                statTile("到場", value: s.checkedInCount, tint: accent.color)
                statTile("完騎", value: s.finishedCount, tint: DSColor.success)
                statTile("未到", value: s.noShowCount, tint: DSColor.secondaryText)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DSSpacing.xs)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("報名 \(s.registeredCount) 人，到場 \(s.checkedInCount) 人，完騎 \(s.finishedCount) 人，未到 \(s.noShowCount) 人")
            .listRowBackground(summaryRowBackground)

            HStack(spacing: DSSpacing.lg) {
                rateItem("到場率", GroupRideSummaryFormat.rateText(s.attendanceRate))
                rateItem("完騎率", GroupRideSummaryFormat.rateText(s.completionRate))
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(summaryRowBackground)

            if !controller.hasLoadedSummary && controller.summaryError == nil {
                HStack(spacing: DSSpacing.sm) {
                    ProgressView()
                    Text("讀取完整名單…").foregroundStyle(DSColor.secondaryText)
                }
                .listRowBackground(summaryRowBackground)
            }
        } header: {
            Text(GroupRideShareText.title(ride))
        } footer: {
            Text("到場率 = 到場 ÷ 報名；完騎率 = 完騎 ÷ 到場。" + (s.cancelledCount > 0 ? "已取消報名 \(s.cancelledCount) 人不列入計算。" : ""))
        }
    }

    private func statTile(_ label: String, value: Int, tint: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(value)")
                .font(DSFont.displayScaled)
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text(label).font(DSFont.label).foregroundStyle(DSColor.secondaryText)
        }
        .frame(maxWidth: .infinity)
    }

    private func rateItem(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(DSFont.numeric).foregroundStyle(DSColor.onSurface)
            Text(label).font(DSFont.label).foregroundStyle(DSColor.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: 路線 / 時間

    @ViewBuilder
    private func timeSection(_ r: GroupRide, summary s: GroupRideSummary) -> some View {
        let route = GroupRideShareText.routeText(distanceMeters: r.distanceMeters, ascentMeters: r.ascentMeters)
        let departed = GroupRideCheckinFormat.timeText(s.departedAt)
        let finished = GroupRideCheckinFormat.timeText(s.finishedAt)
        if route != nil || departed != nil || finished != nil || s.groupDuration != nil {
            Section {
                if let route { infoRow("計畫路線", value: route, icon: "map") }
                if let departed { infoRow("出發", value: departed, icon: "flag.checkered") }
                if let finished { infoRow("結束", value: finished, icon: "flag.checkered.2.crossed") }
                if let g = s.groupDuration {
                    if g.isOngoing {
                        // 進行中：每秒更新顯示（以 now 推算）
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let live = GroupRideSummary.groupDuration(ride: r, now: context.date) ?? g
                            infoRow("團體用時", value: "\(GroupRideSummaryFormat.durationText(live.seconds))（進行中）",
                                    icon: "stopwatch")
                        }
                    } else {
                        infoRow("團體用時", value: GroupRideSummaryFormat.durationText(g.seconds), icon: "stopwatch")
                    }
                }
            } header: {
                Text("路線與時間")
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
                .monospacedDigit()
                .foregroundStyle(DSColor.onSurface)
                .multilineTextAlignment(.trailing)
        }
        .listRowBackground(summaryRowBackground)
    }

    // MARK: 名單

    @ViewBuilder
    private func rosterSections(_ r: GroupRide, summary s: GroupRideSummary) -> some View {
        ForEach(GroupRideMemberState.allCases, id: \.self) { state in
            let members = s.group(state)
            if !members.isEmpty {
                Section {
                    ForEach(members) { m in
                        memberRow(m, ride: r)
                            .listRowBackground(summaryRowBackground)
                    }
                } header: {
                    Text("\(state.title)（\(members.count)）")
                } footer: {
                    if state == .finished && members.contains(where: { $0.distance?.isPlanned == true }) {
                        Text("標註「計畫」的距離為團的計畫距離，非個人實際距離。")
                    }
                }
            }
        }
        if controller.hasLoadedSummary && s.members.isEmpty {
            Section {
                Text("目前還沒有人報名")
                    .foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(summaryRowBackground)
            }
        }
    }

    @ViewBuilder
    private func memberRow(_ m: GroupRideSummaryMember, ride r: GroupRide) -> some View {
        let inFlight = controller.isFinishMarkInFlight(rideId: r.id, deviceId: m.signup.deviceId)
        let canMark = controller.hasLoadedSummary && controller.canMarkFinished(r, signup: m.signup)
        HStack(spacing: DSSpacing.sm) {
            Image(systemName: icon(m.state))
                .foregroundStyle(iconTint(m.state))
                .font(DSFont.body)
            VStack(alignment: .leading, spacing: 2) {
                Text(m.displayName)
                    .foregroundStyle(DSColor.onSurface)
                    .lineLimit(1)
                if let detail = rowDetail(m) {
                    Text(detail)
                        .font(DSFont.caption)
                        .monospacedDigit()
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            Spacer(minLength: 0)
            if m.isMe { DSTag(text: "我", tint: accent.color) }
            if m.isLeader { DSTag(text: "團長", systemImage: "crown.fill", tint: DSColor.warning) }
            if inFlight {
                ProgressView().controlSize(.small)
            } else if canMark {
                if m.state == .finished {
                    Button("取消") { undoTarget = m.signup }
                        .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger, fullWidth: false,
                                                              height: DSSize.pillButtonHeightCompact))
                        .accessibilityLabel("取消 \(m.displayName) 的完騎")
                } else {
                    Button("完騎") { beginMark(m.signup, ride: r) }
                        .buttonStyle(SecondaryPillButtonStyle(tint: accent.color, fullWidth: false,
                                                              height: DSSize.pillButtonHeightCompact))
                        .accessibilityLabel("標記 \(m.displayName) 完騎")
                }
            }
        }
        .buttonStyle(.borderless)
        .opacity(m.state == .cancelled ? 0.5 : 1)
        .accessibilityElement(children: .contain)
    }

    private func rowDetail(_ m: GroupRideSummaryMember) -> String? {
        switch m.state {
        case .finished:
            var parts: [String] = []
            if let t = GroupRideCheckinFormat.timeText(m.signup.finishedAt) { parts.append("完騎 \(t)") }
            if let d = GroupRideSummaryFormat.memberDetail(m) { parts.append(d) }
            return parts.isEmpty ? nil : parts.joined(separator: "・")
        case .checkedInNotFinished:
            return GroupRideCheckinFormat.timeText(m.signup.checkedInAt).map { "已到 \($0)" }
        case .noShow:
            return "未點名"
        case .cancelled:
            return "已取消報名"
        }
    }

    private func icon(_ state: GroupRideMemberState) -> String {
        switch state {
        case .finished:             return "flag.checkered"
        case .checkedInNotFinished: return "checkmark.circle.fill"
        case .noShow:               return "circle.dashed"
        case .cancelled:            return "xmark.circle"
        }
    }

    private func iconTint(_ state: GroupRideMemberState) -> Color {
        switch state {
        case .finished:             return DSColor.success
        case .checkedInNotFinished: return accent.color
        case .noShow:               return DSColor.tertiaryText
        case .cancelled:            return DSColor.tertiaryText
        }
    }

    // MARK: 分享

    private func shareSection(_ r: GroupRide, summary s: GroupRideSummary, now: Date) -> some View {
        Section {
            ShareLink(item: GroupRideSummaryShareText.make(ride: r, summary: s, now: now),
                      subject: Text(GroupRideSummaryShareText.subject(for: r))) {
                Label("分享文字摘要", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
            .listRowBackground(summaryRowBackground)
        } footer: {
            Text("分享內容含人數與完騎名單（暱稱），只分享給團員或信任的人。停留在此頁時每 10 秒自動更新。")
        }
    }

    // MARK: 標記完騎

    private func beginMark(_ signup: RideSignup, ride r: GroupRide) {
        distanceText = GroupRideFinishInput.defaultDistanceText(ride: r)
        durationText = GroupRideFinishInput.defaultDurationText(ride: r, now: Date())
        markTarget = signup
    }

    private func submitMark(_ target: RideSignup) {
        markTarget = nil
        switch GroupRideFinishInput.parse(distanceText: distanceText, durationText: durationText) {
        case .failure(let issue):
            controller.summaryMessage = .warning(issue.message)
        case .success(let values):
            let r = ride
            let deviceId = target.deviceId
            Task { await controller.setFinished(r, deviceId: deviceId, finished: true, values: values) }
        }
    }
}
