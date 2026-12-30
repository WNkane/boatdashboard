import SwiftUI
import MapKit

// MARK: - 車隊追蹤畫面
//
// 區塊：狀態訊息 → 暱稱 → 車隊（建立 / 加入 / 代碼 / 共享 / 離隊）→ 地圖 → 即時排名（誰在我旁邊 + 排名表）
//      → 排名播報設定 → 隊友清單 → 藍牙狀態（排名兩區只在雲端車隊顯示）
// 伺服器固定使用內建設定，不提供使用者選擇（自訂設定僅保留底層開發者入口，不出現在畫面）
// 樣式套用設計系統：DSColor.background 底、DSColor.surface 列背景、模式色 accent（由上層 .dsAccent 注入）。
// 本畫面不自帶 NavigationStack，由上層路由包覆。

/// 車隊畫面列背景（surface 層）
private let teamRowBackground = DSColor.surface

@MainActor
struct TeamTrackingView: View {
    @StateObject private var controller: TeamTrackingController

    @State private var joinCode = ""
    @State private var showLeaveConfirm = false
    @State private var cameraPosition: MapCameraPosition = .automatic
    @FocusState private var focusedField: Field?
    /// 目前運動模式色
    @Environment(\.dsAccent) private var accent
    @EnvironmentObject private var sportSettings: SportSettingsStore

    /// 功率僅公路車模式顯示 / 分享；跑步模式隊友頁只顯示心率
    private var showsPower: Bool { sportSettings.sportMode.supportsPower }
    private var metricsLabel: String { showsPower ? "心率／功率" : "心率" }

    private enum Field { case nickname, joinCode }

    /// 自行建立控制器（離開畫面即釋放，共享會中斷）。
    /// 拆成兩個 @MainActor init：預設參數值在非隔離環境求值，無法呼叫 @MainActor 的 TeamTrackingController()。
    @MainActor
    init() {
        _controller = StateObject(wrappedValue: TeamTrackingController())
    }

    /// 建議：由 App 層傳入長期持有的實例（切頁不中斷共享）
    @MainActor
    init(controller: TeamTrackingController) {
        _controller = StateObject(wrappedValue: controller)
    }

    var body: some View {
        List {
            if let msg = controller.statusMessage {
                Section {
                    Text(msg)
                        .font(DSFont.bodySmall)
                        .foregroundStyle(msg.hasPrefix("⚠️") ? DSColor.danger : DSColor.warning)
                        .listRowBackground(teamRowBackground)
                }
            }

            nicknameSection
            teamSection

            if controller.isInTeam {
                if controller.isCloudTeam {
                    mapSection
                    rankingSection
                    rankingAnnounceSection
                }
                matesSection
                bleSection
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .navigationTitle("車隊追蹤")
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
        .confirmationDialog("確定離開車隊？", isPresented: $showLeaveConfirm, titleVisibility: .visible) {
            Button("離開車隊", role: .destructive) {
                Task { await controller.leaveTeam() }
            }
        } message: {
            Text("離隊時會嘗試刪除你在伺服器上的位置與成員資料；若刪除失敗或斷網，位置約 30 分鐘後不再顯示，並於清理時移除。")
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
            .listRowBackground(teamRowBackground)
        } footer: {
            Text("隊友看到的名稱。知道車隊代碼的人可以讀寫同隊資料，請只與信任的隊友分享代碼。")
        }
    }

    // MARK: - Team

    @ViewBuilder
    private var teamSection: some View {
        if let code = controller.teamCode {
            Section("我的車隊") {
                VStack(spacing: DSSpacing.xs) {
                    Text("車隊代碼").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                    Text(code)
                        .font(DSFont.displayLarge)
                        .foregroundStyle(accent.color)
                        .tracking(8)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .textSelection(.enabled)
                    Text(controller.isCloudTeam ? "雲端位置共享＋藍牙近距離" : "僅藍牙近距離（未連線伺服器）")
                        .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, DSSpacing.xs)
                .listRowBackground(teamRowBackground)

                if controller.isCloudTeam {
                    Button {
                        if controller.isSharing {
                            Task { await controller.stopSharing() }
                        } else {
                            controller.startSharing()
                        }
                    } label: {
                        Label(controller.isSharing ? "停止共享位置" : "開始共享位置",
                              systemImage: controller.isSharing ? "location.slash.fill" : "location.fill")
                    }
                    // 共享中：低強調（surfaceMuted 底 + onSurface 字）；未共享：模式色主按鈕
                    .buttonStyle(PrimaryPillButtonStyle(
                        tint: controller.isSharing ? DSColor.surfaceMuted : accent.color,
                        onTint: controller.isSharing ? DSColor.onSurface : accent.onColor))
                    .listRowBackground(teamRowBackground)

                    if controller.locationDenied {
                        Text("未授權定位：請至「設定」允許本 App 使用位置")
                            .font(DSFont.caption).foregroundStyle(DSColor.danger)
                            .listRowBackground(teamRowBackground)
                    }

                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        Toggle(isOn: $controller.shareMetrics) {
                            Label("分享\(metricsLabel)", systemImage: "heart.fill")
                                .foregroundStyle(DSColor.onSurface)
                        }
                        Text(controller.shareMetrics
                             ? "隨位置分享目前\(metricsLabel)（只存最新一筆，不存歷史）。關閉後會立即清除伺服器上的數值。"
                             : "不分享\(metricsLabel)，隊友只看得到你的位置。")
                            .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                        if controller.metricsServerUnsupported {
                            Text(TeamTrackingController.metricsUnsupportedMessage)
                                .font(DSFont.caption).foregroundStyle(DSColor.warning)
                        }
                    }
                    .listRowBackground(teamRowBackground)
                }

                Button("離開車隊", role: .destructive) { showLeaveConfirm = true }
                    .disabled(controller.isBusy)
                    .listRowBackground(teamRowBackground)
            }
        } else {
            Section {
                Button {
                    Task { await controller.createTeam() }
                } label: {
                    Label("建立車隊", systemImage: "person.3.fill")
                }
                .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
                .disabled(controller.isBusy)
                .listRowBackground(teamRowBackground)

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
                    .disabled(!TeamCode.isValid(joinCode) || controller.isBusy)
                }
                .listRowBackground(teamRowBackground)

                if controller.isBusy {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowBackground(teamRowBackground)
                }
            } header: {
                Text("車隊")
            } footer: {
                Text("代碼 12 小時後過期。位置只在你按下「開始共享」後上傳，預設一併分享\(metricsLabel)（可在車隊內關閉）；停止或離隊時會嘗試刪除，若失敗或斷網，約 30 分鐘後不再顯示，並於清理時移除。")
            }
        }
    }

    // MARK: - Map

    private var mapSection: some View {
        Section {
            ZStack(alignment: .topTrailing) {
                Map(position: $cameraPosition) {
                    ForEach(controller.sortedPositions) { p in
                        let isMe = p.deviceId == controller.deviceId
                        Annotation(isMe ? "我" : p.nickname,
                                   coordinate: CLLocationCoordinate2D(latitude: p.lat, longitude: p.lng)) {
                            VStack(spacing: 2) {
                                // 地圖標記：我 = 模式色、掉隊 = danger、隊友 = info；
                                // 白色外環刻意保留（地圖底圖深淺不定，白環確保標記輪廓可辨）
                                Circle()
                                    .fill(isMe ? accent.color : (controller.isDeviceDropped(p.deviceId) ? DSColor.danger : DSColor.info))
                                    .frame(width: 16, height: 16)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                if p.hrBpm != nil || (showsPower && p.powerW != nil) {
                                    // 每秒重算過期狀態（> 30 秒灰階）。
                                    // 取捨：每個有數值的標記各自一個 1Hz TimelineView。若改成共用計時，
                                    // 需把整個 Map 包進 TimelineView（每秒重建整張地圖內容，成本更高），
                                    // 或另加 @State 計時器驅動整個 mapSection 重繪，效果相同。
                                    // 車隊人數通常 < 20 且只有帶數值的標記才掛，維持現狀。
                                    TimelineView(.periodic(from: .now, by: 1)) { context in
                                        TeamMapMetricsBadge(hrBpm: p.hrBpm, powerW: showsPower ? p.powerW : nil,
                                                            isStale: TeamMetricsFreshness.isStale(updatedAt: p.updatedAt,
                                                                                                  now: context.date))
                                    }
                                }
                            }
                        }
                    }
                    if let me = controller.myCoordinate, controller.positions[controller.deviceId] == nil {
                        Annotation("我", coordinate: CLLocationCoordinate2D(latitude: me.lat, longitude: me.lng)) {
                            Circle().fill(accent.color).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))   // 同上：地圖標記白環保留
                        }
                    }
                }
                .mapStyle(.standard(pointsOfInterest: .excludingAll))
                .frame(height: 260)
                .clipShape(RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous))

                Button {
                    cameraPosition = .automatic
                } label: {
                    Image(systemName: "scope")
                        .foregroundStyle(accent.color)
                        .frame(width: DSSize.minTouchTarget, height: DSSize.minTouchTarget)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(DSSpacing.xs)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(DSColor.background)
            .onChange(of: controller.positions.count) { _, _ in
                // 有人加入 / 離開：重新框住所有人
                cameraPosition = .automatic
            }
        } header: {
            Text("地圖")
        }
    }

    // MARK: - Ranking

    /// 誰在我旁邊 + 即時排名表（每秒重算；排名依 Supabase 位置資料，不受藍牙狀態影響）
    private var rankingSection: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                TeamRankingPanel(snapshot: controller.rankingSnapshot(now: context.date),
                                 now: context.date,
                                 mode: sportSettings.sportMode)
            }
            .listRowBackground(teamRowBackground)
        } header: {
            Text("即時排名")
        }
    }

    /// 排名播報設定：名次變化與定時播報各自獨立
    private var rankingAnnounceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Toggle(isOn: $controller.rankingEventAnnounceEnabled) {
                    Label("名次變化播報", systemImage: "arrow.up.arrow.down")
                        .foregroundStyle(DSColor.onSurface)
                }
                Text("被超越或名次上升時語音提醒，兩次提醒至少間隔 60 秒。")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
            .listRowBackground(teamRowBackground)

            Picker(selection: $controller.rankingAnnounceInterval) {
                ForEach(TeamRankingAnnounceInterval.allCases) { interval in
                    Text(interval.label).tag(interval)
                }
            } label: {
                Label("定時播報", systemImage: "timer")
                    .foregroundStyle(DSColor.onSurface)
            }
            .listRowBackground(teamRowBackground)
        } header: {
            Text("排名播報")
        } footer: {
            Text("定時播報內容例如「目前第 3 名，前方 120 公尺阿明，後方 80 公尺小華」。只有你一人、或方向未知（依直線距離排序）時不播；運動場次靜音時排名播報也不播。兩項設定互不影響。")
        }
    }

    // MARK: - Mates

    private var matesSection: some View {
        Section("隊友") {
            let rows = controller.mateRows
            if controller.isCloudTeam && controller.isSharing {
                // 自己分享出去的數值（隊友看到的就是這一筆）
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    TeamSelfMetricsRowView(state: controller.selfMetricsState, now: context.date, showsPower: showsPower)
                }
                .listRowBackground(teamRowBackground)
            }
            if rows.isEmpty {
                Text(controller.isCloudTeam ? "等待隊友加入或開始共享…" : "等待藍牙偵測到隊友…")
                    .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
                    .listRowBackground(teamRowBackground)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: DSSpacing.sm) {
                        ForEach(rows) { row in
                            TeamMateRowView(row: row, now: context.date, showsPower: showsPower)
                            if row.id != rows.last?.id { DSDivider() }
                        }
                    }
                }
                .listRowBackground(teamRowBackground)
            }
        }
    }

    // MARK: - BLE

    private var bleSection: some View {
        Section("藍牙近距離偵測") {
            HStack(spacing: DSSpacing.xs) {
                Image(systemName: controller.bleState.isWorking
                      ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    .foregroundStyle(controller.bleState.isWorking ? DSColor.success : DSColor.warning)
                Text(controller.bleState.description)
                    .font(DSFont.caption).foregroundStyle(DSColor.onSurface)
                Spacer()
                if controller.bleState.isWorking {
                    Text("附近 \(controller.bleNearbyCount) 人").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            .listRowBackground(teamRowBackground)

            if !controller.bleDroppedNames.isEmpty {
                Text("可能掉隊：" + controller.bleDroppedNames.joined(separator: "、"))
                    .font(DSFont.headline).foregroundStyle(DSColor.danger)
                    .listRowBackground(teamRowBackground)
            }

            Text("藍牙偵測需保持 App 在前景；約 18 秒收不到隊友訊號即提醒。")
                .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                .listRowBackground(teamRowBackground)
        }
    }
}

// MARK: - Ranking panel

/// 「誰在我旁邊」大字區 + 即時排名表。snapshot 為 nil（未共享 / 無定位）時只顯示提示。
private struct TeamRankingPanel: View {
    let snapshot: TeamRankingSnapshot?
    let now: Date
    let mode: SportMode
    @Environment(\.dsAccent) private var accent

    var body: some View {
        if let s = snapshot {
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                nearbyBlock(s)
                DSDivider()
                // 表頭：排序基準（distanceOnly 時名次是距離序，須明示不是前後）
                Text(s.basis.label)
                    .font(DSFont.label).foregroundStyle(DSColor.secondaryText)
                VStack(spacing: DSSpacing.xxs) {
                    ForEach(s.rows) { row in
                        TeamRankingRowView(row: row, basis: s.basis, now: now, mode: mode)
                    }
                }
                Text(Self.basisFootnote(s.basis, mode: mode))
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
            .padding(.vertical, DSSpacing.xs)
        } else {
            Text("開始共享位置後顯示排名")
                .font(DSFont.bodySmall).foregroundStyle(DSColor.secondaryText)
        }
    }

    static func basisFootnote(_ basis: TeamRankingBasis, mode: SportMode) -> String {
        switch basis {
        case .route:
            return "依補給計畫的 GPX 路線里程比較前後；偏離路線（超過 80 m）者排在最後。折返或交叉路線可能誤判前後。"
        case .heading:
            // 公路車沒有 GPX 計畫選擇入口，文案不提補給計畫
            return mode == .roadCycling
                ? "依你的行進方向估算前後，彎道或轉折處可能不準。"
                : "未選擇含路線的補給計畫：依你的行進方向估算前後，彎道或轉折處可能不準。"
        case .distanceOnly:
            return "名次只代表與你的直線距離遠近，不代表前後；開始移動後會改依行進方向估算。"
        }
    }

    // MARK: 誰在我旁邊

    private func nearbyBlock(_ s: TeamRankingSnapshot) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text("誰在我旁邊").font(DSFont.label).foregroundStyle(DSColor.secondaryText)
            if s.isSolo {
                Text("目前只有你一人")
                    .font(DSFont.titleSmall).foregroundStyle(DSColor.onSurface)
            } else if s.basis == .distanceOnly {
                // 方向未知：不給前後，只顯示最近的（未過時）隊友直線距離
                Text("方向未知，無法判斷前後")
                    .font(DSFont.titleSmall).foregroundStyle(DSColor.secondaryText)
                if let nearest = s.rows.first(where: { !$0.isMe && !$0.isStale }) {
                    nearbyLine(lead: "最近 " + TeamDistance.formatDistance(nearest.straightDistanceMeters),
                               name: nearest.participant.nickname)
                }
            } else {
                sideLine(s.nearestAhead, emptyText: "前方無人")
                sideLine(s.nearestBehind, emptyText: "後方無人")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func sideLine(_ row: TeamRankingRow?, emptyText: String) -> some View {
        if let row {
            nearbyLine(lead: TeamRankingFormat.gapText(signedMeters: row.signedGapMeters),
                       name: row.participant.nickname)
        } else {
            Text(emptyText).font(DSFont.titleSmall).foregroundStyle(DSColor.secondaryText)
        }
    }

    /// 「前方 120 m  阿明」：距離大字模式色、暱稱高對比
    private func nearbyLine(lead: String, name: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xs) {
            Text(lead)
                .font(DSFont.displayScaled)
                .foregroundStyle(accent.color)
                .layoutPriority(1)   // 長暱稱先截斷，不壓縮距離字樣
            Text(name)
                .font(DSFont.title)
                .foregroundStyle(DSColor.onSurface)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }
}

/// 排名表一列：名次、暱稱（自己「我」+ 模式色容器底）、前後距離、配速（跑步）/ 速度（公路車）、心率（功率僅公路車）。
/// 過時（> 30 秒）整列 tertiaryText 灰化並顯示「x 秒前更新」。
private struct TeamRankingRowView: View {
    let row: TeamRankingRow
    let basis: TeamRankingBasis
    let now: Date
    let mode: SportMode
    @Environment(\.dsAccent) private var accent

    private var primary: Color {
        if row.isStale { return DSColor.tertiaryText }
        return row.isMe ? accent.color : DSColor.onSurface
    }

    private var gapText: String {
        if row.isMe { return "—" }
        if basis == .distanceOnly { return "直線 " + TeamDistance.formatDistance(row.straightDistanceMeters) }
        return TeamRankingFormat.gapText(signedMeters: row.signedGapMeters)
    }

    private var paceOrSpeedText: String {
        mode == .roadCycling
            ? TeamRankingFormat.speedText(speedMps: row.speedMps)
            : TeamRankingFormat.paceText(speedMps: row.speedMps)
    }

    var body: some View {
        HStack(alignment: .center, spacing: DSSpacing.sm) {
            Text("\(row.rank)")
                .font(DSFont.numeric)
                .foregroundStyle(primary)
                .frame(minWidth: 24, alignment: .leading)
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(row.isMe ? "我" : row.participant.nickname)
                    .font(DSFont.headline)
                    .foregroundStyle(primary)
                    .lineLimit(1)
                if row.offRoute {
                    Text("偏離路線").font(DSFont.label)
                        .foregroundStyle(row.isStale ? DSColor.tertiaryText : DSColor.warning)
                }
                if row.isStale {
                    Text((TeamMetricsFreshness.ageText(updatedAt: row.participant.updatedAt, now: now) ?? "很久以前") + "更新")
                        .font(DSFont.caption).foregroundStyle(DSColor.tertiaryText)
                }
            }
            Spacer(minLength: DSSpacing.xs)
            VStack(alignment: .trailing, spacing: DSSpacing.xxs / 2) {
                Text(gapText)
                    .font(DSFont.bodySmall.monospacedDigit())
                    .foregroundStyle(primary)
                HStack(spacing: DSSpacing.xs) {
                    Text(paceOrSpeedText)
                        .font(DSFont.caption.monospacedDigit())
                        .foregroundStyle(row.isStale ? DSColor.tertiaryText : DSColor.onSurface)
                    TeamMetricsInlineView(hrBpm: row.participant.hrBpm, powerW: row.participant.powerW,
                                          isStale: row.isStale, showsPower: mode.supportsPower)
                }
            }
        }
        .padding(.horizontal, DSSpacing.xs)
        .padding(.vertical, DSSpacing.xxs)
        // 自己列：模式色 tonal 容器底（模式色文字於容器上 ≥ 4.5:1，見 DESIGN-SYSTEM §1.7）
        .background(row.isMe ? accent.container : Color.clear,
                    in: RoundedRectangle(cornerRadius: DSRadius.sm, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Row

private struct TeamMateRowView: View {
    let row: TeamMateRow
    let now: Date
    var showsPower: Bool = true

    var body: some View {
        HStack(alignment: .center, spacing: DSSpacing.sm) {
            // 隊友圖示與地圖隊友標記一致（info）；掉隊 danger
            Image(systemName: row.isBLEOnly ? "dot.radiowaves.left.and.right" : "person.fill")
                .foregroundStyle(row.isDropped ? DSColor.danger : DSColor.info)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(row.nickname)
                    .font(DSFont.headline)
                    .foregroundStyle(row.isDropped ? DSColor.danger : DSColor.onSurface)
                if row.isDropped {
                    Text("可能掉隊").font(DSFont.label).foregroundStyle(DSColor.danger)
                }
                // 掉隊時也顯示更新時間：判斷隊友數值 / 位置是否可信
                if let age = ageText {
                    Text(age).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: DSSpacing.xxs / 2) {
                Text(row.gap?.text ?? (row.isBLEOnly ? "附近（藍牙）" : "--"))
                    .font(DSFont.bodySmall.monospacedDigit())
                    .foregroundStyle(DSColor.onSurface)
                // BLE-only 列沒有伺服器資料，不顯示數值
                if !row.isBLEOnly {
                    TeamMetricsInlineView(hrBpm: row.hrBpm, powerW: row.powerW, isStale: isStale, showsPower: showsPower)
                }
            }
        }
    }

    /// 資料 > 30 秒未更新：數值灰階（「x 秒前更新」已在左側顯示）。
    /// 尚未共享位置（無 updatedAt）的隊友沒有任何數值可言，不視為「過時」（只顯示 —，不附過時文案）。
    private var isStale: Bool {
        guard row.updatedAt != nil else { return false }
        return TeamMetricsFreshness.isStale(updatedAt: row.updatedAt, now: now)
    }

    private var ageText: String? {
        guard let t = row.updatedAt else { return row.isBLEOnly ? nil : "尚未共享位置" }
        let text = (TeamMetricsFreshness.ageText(updatedAt: t, now: now) ?? "") + "更新"
        return isStale && !row.isBLEOnly ? text + "・數值可能已過時" : text
    }
}

/// 「♥ 142  ⚡ 230 W」；無資料顯示 —；過期灰階
private struct TeamMetricsInlineView: View {
    let hrBpm: Int?
    let powerW: Int?
    let isStale: Bool
    /// 功率僅公路車模式顯示；跑步模式不出現功率欄位
    var showsPower: Bool = true

    var body: some View {
        HStack(spacing: DSSpacing.xs) {
            HStack(spacing: 2) {
                // 心率圖示固定紅色語意（danger）；無資料 / 過期改 tertiaryText
                Image(systemName: "heart.fill")
                    .foregroundStyle(isStale || hrBpm == nil ? DSColor.tertiaryText : DSColor.danger)
                Text(TeamMetricsFreshness.heartRateText(hrBpm))
            }
            if showsPower {
            HStack(spacing: 2) {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(isStale || powerW == nil ? DSColor.tertiaryText : DSColor.onSurface)
                Text(TeamMetricsFreshness.powerText(powerW))
            }
            }
        }
        .font(DSFont.caption.monospacedDigit())
        // 過期：tertiaryText（不再疊 opacity，避免低於 4.5:1）
        .foregroundStyle(isStale ? DSColor.tertiaryText : DSColor.onSurface)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(showsPower
            ? "心率 \(hrBpm.map { "\($0)" } ?? "無資料")，功率 \(powerW.map { "\($0) 瓦" } ?? "無資料")\(isStale ? "，資料已過時" : "")"
            : "心率 \(hrBpm.map { "\($0)" } ?? "無資料")\(isStale ? "，資料已過時" : "")")
    }
}

/// 「我」那列：自己目前分享出去的心率 / 功率
private struct TeamSelfMetricsRowView: View {
    let state: TeamSelfMetricsState
    let now: Date
    var showsPower: Bool = true
    @Environment(\.dsAccent) private var accent

    var body: some View {
        HStack(alignment: .center, spacing: DSSpacing.sm) {
            Image(systemName: "location.fill")
                .foregroundStyle(accent.color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text("我（分享中）").font(DSFont.headline).foregroundStyle(DSColor.onSurface)
                Text(subtitle).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
            Spacer()
            switch state {
            case .sent(let m, let at):
                TeamMetricsInlineView(hrBpm: m.hrBpm, powerW: m.powerW,
                                      isStale: TeamMetricsFreshness.isStale(updatedAt: at, now: now),
                                      showsPower: showsPower)
            case .notSentYet:
                TeamMetricsInlineView(hrBpm: nil, powerW: nil, isStale: false, showsPower: showsPower)
            case .disabledByUser, .serverUnsupported:
                Text("—").font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    private var subtitle: String {
        switch state {
        case .notSentYet:        return "等待定位後上傳"
        case .disabledByUser:    return showsPower ? "未分享心率／功率" : "未分享心率"
        case .serverUnsupported: return showsPower ? "伺服器未支援心率／功率，只分享位置" : "伺服器未支援心率，只分享位置"
        case .sent(_, let at):   return "\(TeamMetricsFreshness.ageText(updatedAt: at, now: now) ?? "")送出"
        }
    }
}

/// 地圖標記下方的小徽章（只在有任一數值時顯示）
private struct TeamMapMetricsBadge: View {
    let hrBpm: Int?
    let powerW: Int?
    let isStale: Bool

    var body: some View {
        HStack(spacing: DSSpacing.xxs) {
            if let hrBpm { Text("♥\(hrBpm)") }
            if let powerW { Text("⚡\(powerW)") }
        }
        .font(DSFont.label.monospacedDigit())
        .foregroundStyle(isStale ? DSColor.secondaryText : DSColor.onSurface)
        .padding(.horizontal, DSSpacing.xxs)
        .padding(.vertical, 1)
        // 地圖上的浮動徽章：surface 底（深淺色自動切換）+ hairline 外框，於任何底圖上皆可讀
        .background(DSColor.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(DSColor.hairline, lineWidth: 1))
    }
}
