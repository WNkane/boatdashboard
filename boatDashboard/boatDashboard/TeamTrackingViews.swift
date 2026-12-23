import SwiftUI
import MapKit

// MARK: - 車隊追蹤畫面
//
// 區塊：狀態訊息 → 伺服器設定 → 暱稱 → 車隊（建立 / 加入 / 代碼 / 共享 / 離隊）→ 地圖 → 隊友清單 → 藍牙狀態
// 深色風格比照 FuelingPlanListView（黑底、Color(white: 0.1) 列背景、orange accent）。
// 本畫面不自帶 NavigationStack，由上層路由包覆。

@MainActor
struct TeamTrackingView: View {
    @StateObject private var controller: TeamTrackingController

    @State private var joinCode = ""
    @State private var urlInput = ""
    @State private var keyInput = ""
    @State private var showLeaveConfirm = false
    @State private var showCustomServer = false
    @State private var cameraPosition: MapCameraPosition = .automatic
    @FocusState private var focusedField: Field?

    private enum Field { case nickname, joinCode, url, key }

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
                        .font(.subheadline)
                        .foregroundStyle(msg.hasPrefix("⚠️") ? .red : .yellow)
                        .listRowBackground(Color(white: 0.1))
                }
            }

            configSection
            nicknameSection
            teamSection

            if controller.isInTeam {
                if controller.isCloudTeam { mapSection }
                matesSection
                bleSection
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("車隊追蹤")
        .toolbarColorScheme(.dark, for: .navigationBar)
        .tint(.orange)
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

    // MARK: - Config

    private var configSection: some View {
        Section {
            if let config = controller.config {
                HStack {
                    Label(controller.configSource?.label ?? "已設定",
                          systemImage: controller.hasCustomConfig ? "gearshape.fill" : "checkmark.icloud.fill")
                        .foregroundStyle(controller.hasCustomConfig ? .orange : .green)
                    Spacer()
                    Text(config.host).font(.caption).foregroundStyle(.gray).lineLimit(1)
                }
                .listRowBackground(Color(white: 0.1))
            } else {
                // 內建預設恆存在，理論上不會走到這裡；保留以防內建常數被改壞
                Label("尚未設定伺服器（僅藍牙近距離模式）", systemImage: "icloud.slash")
                    .foregroundStyle(.orange)
                    .listRowBackground(Color(white: 0.1))
            }

            DisclosureGroup("自訂伺服器", isExpanded: $showCustomServer) {
                TextField("Project URL（https://xxxx.supabase.co）", text: $urlInput)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .url)
                SecureField("publishable key（sb_publishable_…）", text: $keyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .key)
                Button("儲存並使用自訂伺服器") {
                    focusedField = nil
                    if controller.saveConfig(url: urlInput, anonKey: keyInput) {
                        urlInput = ""
                        keyInput = ""
                        showCustomServer = false
                    }
                }
                .disabled(urlInput.isEmpty || keyInput.isEmpty || controller.isInTeam)
            }
            .foregroundStyle(.white)
            .disabled(controller.isInTeam)
            .listRowBackground(Color(white: 0.1))

            if controller.hasCustomConfig {
                Button("恢復內建設定", role: .destructive) { controller.clearConfig() }
                    .disabled(controller.isInTeam)
                    .listRowBackground(Color(white: 0.1))
            }
        } header: {
            Text("位置共享伺服器（Supabase）")
        } footer: {
            Text("無登入模式下伺服器只做基本的過期過濾與欄位檢查，不是嚴格的存取控制：知道車隊代碼的人可以讀寫同隊資料。請只與信任的隊友分享代碼。\(controller.isInTeam ? "（車隊進行中無法變更伺服器）" : "")")
        }
    }

    // MARK: - Nickname

    private var nicknameSection: some View {
        Section {
            HStack {
                Text("暱稱").foregroundStyle(.white)
                TextField("1–20 字", text: $controller.nickname)
                    .multilineTextAlignment(.trailing)
                    .focused($focusedField, equals: .nickname)
                    .submitLabel(.done)
                    .onSubmit { controller.commitNickname() }
            }
            .listRowBackground(Color(white: 0.1))
        } footer: {
            Text("隊友看到的名稱。本機識別碼：\(controller.shortDeviceID)")
        }
    }

    // MARK: - Team

    @ViewBuilder
    private var teamSection: some View {
        if let code = controller.teamCode {
            Section("我的車隊") {
                VStack(spacing: 6) {
                    Text("車隊代碼").font(.caption).foregroundStyle(.gray)
                    Text(code)
                        .font(.system(size: 56, weight: .heavy, design: .monospaced))
                        .foregroundStyle(.orange)
                        .tracking(8)
                        .textSelection(.enabled)
                    Text(controller.isCloudTeam ? "雲端位置共享＋藍牙近距離" : "僅藍牙近距離（未連線伺服器）")
                        .font(.caption).foregroundStyle(.gray)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color(white: 0.1))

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
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.isSharing ? .gray : .orange)
                    .listRowBackground(Color(white: 0.1))

                    if controller.locationDenied {
                        Text("未授權定位：請至「設定」允許本 App 使用位置")
                            .font(.caption).foregroundStyle(.red)
                            .listRowBackground(Color(white: 0.1))
                    }
                }

                Button("離開車隊", role: .destructive) { showLeaveConfirm = true }
                    .disabled(controller.isBusy)
                    .listRowBackground(Color(white: 0.1))
            }
        } else {
            Section {
                Button {
                    Task { await controller.createTeam() }
                } label: {
                    Label("建立車隊", systemImage: "person.3.fill")
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.isBusy)
                .listRowBackground(Color(white: 0.1))

                HStack {
                    TextField("輸入 4 位數代碼", text: $joinCode)
                        .keyboardType(.numberPad)
                        .font(.system(.title3, design: .monospaced))
                        .focused($focusedField, equals: .joinCode)
                        .onChange(of: joinCode) { _, new in
                            let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(TeamCode.length))
                            if digits != new { joinCode = digits }
                        }
                    Button("加入") {
                        focusedField = nil
                        Task { await controller.joinTeam(code: joinCode) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!TeamCode.isValid(joinCode) || controller.isBusy)
                }
                .listRowBackground(Color(white: 0.1))

                if controller.isBusy {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowBackground(Color(white: 0.1))
                }
            } header: {
                Text("車隊")
            } footer: {
                Text("代碼 12 小時後過期。位置只在你按下「開始共享」後上傳；停止或離隊時會嘗試刪除，若失敗或斷網，約 30 分鐘後不再顯示，並於清理時移除。")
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
                            Circle()
                                .fill(isMe ? Color.orange : (controller.isDeviceDropped(p.deviceId) ? Color.red : Color.cyan))
                                .frame(width: 16, height: 16)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        }
                    }
                    if let me = controller.myCoordinate, controller.positions[controller.deviceId] == nil {
                        Annotation("我", coordinate: CLLocationCoordinate2D(latitude: me.lat, longitude: me.lng)) {
                            Circle().fill(Color.orange).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        }
                    }
                }
                .mapStyle(.standard(pointsOfInterest: .excludingAll))
                .frame(height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                Button {
                    cameraPosition = .automatic
                } label: {
                    Image(systemName: "scope")
                        .padding(8)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(8)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.black)
            .onChange(of: controller.positions.count) { _, _ in
                // 有人加入 / 離開：重新框住所有人
                cameraPosition = .automatic
            }
        } header: {
            Text("地圖")
        }
    }

    // MARK: - Mates

    private var matesSection: some View {
        Section("隊友") {
            let rows = controller.mateRows
            if rows.isEmpty {
                Text(controller.isCloudTeam ? "等待隊友加入或開始共享…" : "等待藍牙偵測到隊友…")
                    .font(.subheadline).foregroundStyle(.gray)
                    .listRowBackground(Color(white: 0.1))
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: 10) {
                        ForEach(rows) { row in
                            TeamMateRowView(row: row, now: context.date)
                            if row.id != rows.last?.id { Divider().background(Color.gray.opacity(0.3)) }
                        }
                    }
                }
                .listRowBackground(Color(white: 0.1))
            }
        }
    }

    // MARK: - BLE

    private var bleSection: some View {
        Section("藍牙近距離偵測") {
            HStack(spacing: 8) {
                Image(systemName: controller.bleState.isWorking
                      ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    .foregroundStyle(controller.bleState.isWorking ? .green : .orange)
                Text(controller.bleState.description)
                    .font(.caption).foregroundStyle(.white)
                Spacer()
                if controller.bleState.isWorking {
                    Text("附近 \(controller.bleNearbyCount) 人").font(.caption).foregroundStyle(.gray)
                }
            }
            .listRowBackground(Color(white: 0.1))

            if !controller.bleDroppedNames.isEmpty {
                Text("可能掉隊：" + controller.bleDroppedNames.joined(separator: "、"))
                    .font(.subheadline.bold()).foregroundStyle(.red)
                    .listRowBackground(Color(white: 0.1))
            }

            Text("藍牙偵測需保持 App 在前景；約 18 秒收不到隊友訊號即提醒。")
                .font(.caption2).foregroundStyle(.gray)
                .listRowBackground(Color(white: 0.1))
        }
    }
}

// MARK: - Row

private struct TeamMateRowView: View {
    let row: TeamMateRow
    let now: Date

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: row.isBLEOnly ? "dot.radiowaves.left.and.right" : "person.fill")
                .foregroundStyle(row.isDropped ? .red : .orange)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.nickname)
                    .font(.headline)
                    .foregroundStyle(row.isDropped ? .red : .white)
                if row.isDropped {
                    Text("可能掉隊").font(.caption.bold()).foregroundStyle(.red)
                } else if let age = ageText {
                    Text(age).font(.caption).foregroundStyle(.gray)
                }
            }
            Spacer()
            Text(row.gap?.text ?? (row.isBLEOnly ? "附近（藍牙）" : "--"))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.white)
        }
    }

    private var ageText: String? {
        guard let t = row.updatedAt else { return row.isBLEOnly ? nil : "尚未共享位置" }
        let s = max(0, Int(now.timeIntervalSince(t)))
        if s < 60 { return "\(s) 秒前更新" }
        return "\(s / 60) 分鐘前更新"
    }
}
