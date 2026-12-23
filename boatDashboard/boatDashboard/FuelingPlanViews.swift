import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Fueling Action Icon

extension FuelingAction {
    var iconName: String {
        switch self {
        case .gel:   return "bolt.fill"
        case .water: return "drop.fill"
        case .salt:  return "circle.hexagongrid.fill"
        case .bar:   return "rectangle.portrait.fill"
        }
    }

    var tint: Color {
        switch self {
        case .gel:   return .orange
        case .water: return .cyan
        case .salt:  return .white
        case .bar:   return .yellow
        }
    }
}

struct FuelingActionIcons: View {
    let actions: [FuelingAction]
    var size: CGFloat = 14

    var body: some View {
        HStack(spacing: 4) {
            ForEach(actions) { action in
                Image(systemName: action.iconName)
                    .font(.system(size: size, weight: .bold))
                    .foregroundStyle(action.tint)
                    .accessibilityLabel(action.displayName)
            }
        }
    }
}

// MARK: - Fueling Plan List (.fuelingPlans)

struct FuelingPlanListView: View {
    @EnvironmentObject var fuelingStore: FuelingPlanStore
    @EnvironmentObject var sportSettings: SportSettingsStore

    @State private var editingPlan: FuelingPlan?
    @State private var showGenerator = false

    var body: some View {
        List {
            Section {
                Label("水站公里數一律以大會最新正式公告為準，內建範本僅供示意。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.yellow)
                    .listRowBackground(Color(white: 0.1))
            }

            Section {
                Button {
                    showGenerator = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "wand.and.stars")
                            .font(.title3).foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("補給計畫產生器").font(.subheadline.bold()).foregroundStyle(.white)
                            Text("輸入目標時間、體重與水站，自動算出膠、鹽錠與喝水")
                                .font(.caption).foregroundStyle(.gray)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.gray)
                    }
                }
                .listRowBackground(Color(white: 0.1))
            }

            if fuelingStore.plans.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "drop.circle")
                            .font(.system(size: 40)).foregroundStyle(.gray)
                        Text("尚無補給計畫").font(.headline).foregroundStyle(.white)
                        Text("點右上角「＋」新增空白計畫、加入國道馬半馬範本，或用上方產生器建立")
                            .font(.caption).foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .listRowBackground(Color(white: 0.1))
                }
            } else {
                Section("補給計畫") {
                    ForEach(fuelingStore.plans) { plan in
                        FuelingPlanRow(plan: plan,
                                       isSelected: sportSettings.running.selectedFuelingPlanID == plan.id)
                            .contentShape(Rectangle())
                            .onTapGesture { editingPlan = plan }
                            .listRowBackground(Color(white: 0.1))
                    }
                    .onDelete(perform: deletePlans)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("賽事補給與水站")
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        editingPlan = FuelingPlan(name: "新補給計畫")
                    } label: {
                        Label("新增空白計畫", systemImage: "plus")
                    }
                    Button {
                        let template = FuelingPlan.nationalHighwayHalfMarathonTemplate()
                        fuelingStore.save(template)
                        editingPlan = template
                    } label: {
                        Label("加入國道馬半馬範本", systemImage: "doc.on.doc")
                    }
                    Button {
                        showGenerator = true
                    } label: {
                        Label("補給計畫產生器", systemImage: "wand.and.stars")
                    }
                } label: {
                    Image(systemName: "plus").foregroundStyle(.orange)
                }
            }
        }
        .sheet(item: $editingPlan) { plan in
            FuelingPlanEditorView(plan: plan) { saved in
                fuelingStore.save(saved)
            }
        }
        .sheet(isPresented: $showGenerator) {
            FuelingPlanGeneratorView()
                .environmentObject(fuelingStore)
        }
    }

    private func deletePlans(at offsets: IndexSet) {
        let targets = offsets.map { fuelingStore.plans[$0] }
        for plan in targets {
            if sportSettings.running.selectedFuelingPlanID == plan.id {
                sportSettings.running.selectedFuelingPlanID = nil
            }
            fuelingStore.delete(plan)
        }
    }
}

struct FuelingPlanRow: View {
    let plan: FuelingPlan
    var isSelected: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(plan.name).font(.subheadline.bold()).foregroundStyle(.white)
                if isSelected {
                    Text("使用中")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange))
                }
            }
            HStack(spacing: 12) {
                Label("\(plan.stations.count) 站", systemImage: "mappin.and.ellipse")
                Label("預告 \(plan.preAlertMeters) m", systemImage: "speaker.wave.2")
                if let d = plan.officialDistanceMeters {
                    Label("\(RunFormat.kmLabel(d)) km", systemImage: "flag.checkered")
                }
                if plan.gpxRoute != nil {
                    Label("GPX", systemImage: "map")
                }
            }
            .font(.caption).foregroundStyle(.gray)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Fueling Plan Editor

struct FuelingPlanEditorView: View {
    let onSave: (FuelingPlan) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: FuelingPlan
    @State private var officialKmText: String
    @State private var editingStation: AidStation?
    @State private var copiedGarminCode = false
    @State private var showGPXImporter = false
    @State private var isImportingGPX = false
    @State private var gpxImportError: String?
    /// 與公告距離差異 > 5% 時待使用者確認的路線
    @State private var pendingGPXRoute: GPXRoute?

    init(plan: FuelingPlan, onSave: @escaping (FuelingPlan) -> Void) {
        self.onSave = onSave
        _draft = State(initialValue: plan)
        _officialKmText = State(initialValue: plan.officialDistanceMeters.map { RunFormat.kmLabel($0) } ?? "")
    }

    private var officialKmValid: Bool {
        officialKmText.trimmingCharacters(in: .whitespaces).isEmpty || KmInput.parse(officialKmText) != nil
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty && officialKmValid
    }

    private var garminCodeResult: Result<String, GarminConfigCodeError> {
        GarminConfigCode.encode(draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("計畫") {
                    TextField("計畫名稱", text: $draft.name)
                    HStack {
                        Text("賽事距離")
                        Spacer()
                        TextField("選填", text: $officialKmText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                        Text("km").foregroundStyle(.gray)
                    }
                    if !officialKmValid {
                        Text("請輸入有效的公里數").font(.caption).foregroundStyle(.red)
                    }
                }

                Section {
                    Stepper(value: $draft.preAlertMeters,
                            in: FuelingPlan.preAlertMetersRange,
                            step: FuelingPlan.preAlertMetersStep) {
                        HStack {
                            Text("水站預告距離")
                            Spacer()
                            Text("\(draft.preAlertMeters) m")
                                .foregroundStyle(.orange).monospacedDigit()
                        }
                    }
                } footer: {
                    Text("距水站此距離時語音預告補給動作（100–500 m，每 50 m）。")
                }

                Section {
                    if draft.stations.isEmpty {
                        Text("尚未設定水站").foregroundStyle(.gray)
                    }
                    ForEach(draft.sortedStations) { station in
                        Button {
                            editingStation = station
                        } label: {
                            AidStationRow(station: station)
                        }
                    }
                    .onDelete(perform: deleteStations)

                    Button {
                        let nextKm = (draft.sortedStations.last?.distanceMeters ?? 0) + 5_000
                        editingStation = AidStation(name: "\(RunFormat.kmLabel(nextKm))公里水站",
                                                    distanceMeters: nextKm,
                                                    actions: [.water])
                    } label: {
                        Label("新增水站", systemImage: "plus.circle.fill")
                    }
                } header: {
                    Text("水站（依距離排序）")
                } footer: {
                    Text("水站公里數請依大會最新正式公告核對。")
                }

                gpxRouteSection

                Section {
                    switch garminCodeResult {
                    case .success(let code):
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = code
                            #endif
                            copiedGarminCode = true
                        } label: {
                            Label(copiedGarminCode ? "已複製 Garmin 設定碼" : "複製 Garmin 設定碼",
                                  systemImage: copiedGarminCode ? "checkmark.circle.fill" : "doc.on.doc")
                                .foregroundStyle(copiedGarminCode ? .green : .orange)
                        }
                        Text(code)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.gray)
                            .textSelection(.enabled)
                    case .failure(let error):
                        Label(error.errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.gray)
                    }
                } header: {
                    Text("Garmin 手錶設定碼")
                } footer: {
                    if case .success(let code) = garminCodeResult {
                        Text("長度 \(code.utf8.count)/\(GarminConfigCode.maxByteLength) bytes；複製後貼至 Garmin Connect App 的 DataField 設定。")
                    } else {
                        Text("設定至少一個有效水站後即可匯出給 Garmin Forerunner 955。")
                    }
                }
            }
            .onChange(of: draft) { _, _ in
                copiedGarminCode = false
            }
            .navigationTitle("編輯補給計畫")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        var plan = draft
                        plan.name = plan.name.trimmingCharacters(in: .whitespaces)
                        plan.officialDistanceMeters = KmInput.parse(officialKmText).map { $0 * 1000 }
                        plan.stations = plan.sortedStations
                        onSave(plan)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
            .sheet(item: $editingStation) { station in
                AidStationEditorView(station: station) { saved in
                    if let idx = draft.stations.firstIndex(where: { $0.id == saved.id }) {
                        draft.stations[idx] = saved
                    } else {
                        draft.stations.append(saved)
                    }
                }
            }
            .fileImporter(isPresented: $showGPXImporter,
                          allowedContentTypes: GPXFileType.importTypes,
                          allowsMultipleSelection: false) { result in
                handleGPXImport(result)
            }
            .alert("GPX 匯入失敗",
                   isPresented: Binding(get: { gpxImportError != nil },
                                        set: { if !$0 { gpxImportError = nil } })) {
                Button("確定", role: .cancel) { gpxImportError = nil }
            } message: {
                Text(gpxImportError ?? "")
            }
            .alert("GPX 距離與賽事距離不符",
                   isPresented: Binding(get: { pendingGPXRoute != nil },
                                        set: { if !$0 { pendingGPXRoute = nil } })) {
                Button("仍要使用") {
                    draft.gpxRoute = pendingGPXRoute
                    pendingGPXRoute = nil
                }
                Button("取消", role: .cancel) { pendingGPXRoute = nil }
            } message: {
                Text(pendingGPXRoute.map(mismatchMessage) ?? "")
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: GPX Route

    /// 編輯中的公告距離（公尺）：以輸入框為準，尚未按「儲存」也能即時比對
    private var editingOfficialMeters: Double? {
        KmInput.parse(officialKmText).map { $0 * 1000 }
    }

    @ViewBuilder
    private var gpxRouteSection: some View {
        Section {
            if let route = draft.gpxRoute {
                VStack(alignment: .leading, spacing: 4) {
                    Text(route.name ?? "未命名路線").foregroundStyle(.white)
                    Text("\(RunFormat.kmLabel(route.totalDistanceMeters)) km・\(route.sourcePointCount) 點")
                        .font(.caption).foregroundStyle(.gray)
                    let scale = GPXRouteScale.factor(officialMeters: editingOfficialMeters,
                                                     routeMeters: route.totalDistanceMeters)
                    Text(String(format: "距離比例 %.4f", scale))
                        .font(.caption.monospacedDigit()).foregroundStyle(.gray)
                    if GPXRouteScale.requiresConfirmation(officialMeters: editingOfficialMeters,
                                                          routeMeters: route.totalDistanceMeters) {
                        Label("與賽事距離差異超過 5%，投影距離會依比例縮放", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.yellow)
                    }
                }
                Button(role: .destructive) {
                    draft.gpxRoute = nil
                } label: {
                    Label("移除路線", systemImage: "trash")
                }
            }
            Button {
                showGPXImporter = true
            } label: {
                if isImportingGPX {
                    HStack { ProgressView(); Text("解析中…") }
                } else {
                    Label(draft.gpxRoute == nil ? "匯入 GPX" : "更換 GPX", systemImage: "map")
                }
            }
            .disabled(isImportingGPX)
        } header: {
            Text("GPX 路線")
        } footer: {
            Text("在跑步設定開啟「路線校正模式」並選用此計畫時，投影到路線上的距離會成為主距離（水站提醒、預估完賽、配速都以它為準）；未開啟時僅於背景記錄投影距離供紀錄比對。檔案上限 5 MB、至少 10 個軌跡點。")
        }
    }

    private func mismatchMessage(_ route: GPXRoute) -> String {
        let ratio = GPXRouteScale.deviationRatio(officialMeters: editingOfficialMeters,
                                                 routeMeters: route.totalDistanceMeters) ?? 0
        let official = editingOfficialMeters.map { RunFormat.kmLabel($0) } ?? "-"
        return String(format: "GPX 總長 %@ km，賽事距離 %@ km（差異 %+.1f%%）。使用後投影距離將依賽事距離等比例縮放。",
                      RunFormat.kmLabel(route.totalDistanceMeters), official, ratio * 100)
    }

    private func handleGPXImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure(let error) = result { gpxImportError = error.localizedDescription }
            return
        }
        isImportingGPX = true
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                GPXFileLoader.load(url: url)
            }.value
            await MainActor.run {
                isImportingGPX = false
                switch outcome {
                case .failure(let error):
                    gpxImportError = error.message
                case .success(let parsed):
                    guard let route = GPXRoute.make(from: parsed, importedAt: Date()) else {
                        gpxImportError = "無法建立路線：軌跡有效長度為 0"
                        return
                    }
                    if GPXRouteScale.requiresConfirmation(officialMeters: editingOfficialMeters,
                                                          routeMeters: route.totalDistanceMeters) {
                        pendingGPXRoute = route
                    } else {
                        draft.gpxRoute = route
                    }
                }
            }
        }
    }

    private func deleteStations(at offsets: IndexSet) {
        let sorted = draft.sortedStations
        let ids = Set(offsets.map { sorted[$0].id })
        draft.stations.removeAll { ids.contains($0.id) }
    }
}

// MARK: - GPX File

enum GPXFileType {
    /// `.gpx` 無系統內建 UTType：以副檔名動態型別 + 常見宣告 `com.topografix.gpx` + XML 涵蓋
    static var importTypes: [UTType] {
        var types: [UTType] = []
        if let byExt = UTType(filenameExtension: "gpx") { types.append(byExt) }
        if let topografix = UTType("com.topografix.gpx") { types.append(topografix) }
        types.append(.xml)
        return types
    }

    static var exportType: UTType {
        UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml
    }
}

enum GPXFileLoader {
    /// 讀取 security-scoped 檔案：先以檔案屬性擋下超過 5 MB 的檔案，再以有界讀取（上限 maxFileBytes + 1）
    /// 避免 `fileSizeKey` 缺漏或檔案變動時一次將過大檔案載入記憶體。
    static func load(url: URL) -> Result<GPXParseResult, GPXParseError> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > GPXParser.maxFileBytes {
            return .failure(.fileTooLarge(bytes: size))
        }
        guard let data = readBounded(url: url, limit: GPXParser.maxFileBytes + 1) else {
            return .failure(.malformed)
        }
        return GPXParser.parse(data: data)
    }

    /// 最多讀取 `limit` bytes；若檔案超過上限，由 `GPXParser.parse` 以 `.fileTooLarge` 拒收。
    static func readBounded(url: URL, limit: Int) -> Data? {
        guard limit >= 0 else { return nil }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var buffer = Data()
            let chunkSize = 64 * 1024
            while buffer.count < limit {
                let remaining = limit - buffer.count
                guard let chunk = try handle.read(upToCount: min(chunkSize, remaining)), !chunk.isEmpty else {
                    break
                }
                buffer.append(chunk)
            }
            return buffer
        } catch {
            return nil
        }
    }
}

struct AidStationRow: View {
    let station: AidStation

    var body: some View {
        HStack(spacing: 12) {
            Text("\(RunFormat.kmLabel(station.distanceMeters)) km")
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(.orange)
                .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(station.name).font(.subheadline).foregroundStyle(.white)
                Text(station.actions.map(\.displayName).joined(separator: "、"))
                    .font(.caption).foregroundStyle(.gray)
                if let note = station.note, !note.isEmpty {
                    Text(note).font(.caption2).foregroundStyle(.gray.opacity(0.7)).lineLimit(1)
                }
            }
            Spacer()
            FuelingActionIcons(actions: station.actions)
        }
    }
}

// MARK: - Aid Station Editor

struct AidStationEditorView: View {
    let onSave: (AidStation) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: AidStation
    @State private var kmText: String
    @State private var noteText: String

    init(station: AidStation, onSave: @escaping (AidStation) -> Void) {
        self.onSave = onSave
        _draft    = State(initialValue: station)
        _kmText   = State(initialValue: RunFormat.kmLabel(station.distanceMeters))
        _noteText = State(initialValue: station.note ?? "")
    }

    private var parsedKm: Double? { KmInput.parse(kmText) }

    private var canSave: Bool {
        parsedKm != nil
            && !draft.actions.isEmpty
            && !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("水站") {
                    TextField("名稱（例：10公里水站）", text: $draft.name)
                    HStack {
                        Text("距離")
                        Spacer()
                        TextField("公里", text: $kmText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                        Text("km").foregroundStyle(.gray)
                    }
                    if parsedKm == nil {
                        Text("請輸入 0–\(Int(KmInput.maxKm)) 之間的公里數").font(.caption).foregroundStyle(.red)
                    }
                }

                Section {
                    ForEach(FuelingAction.allCases) { action in
                        Toggle(isOn: binding(for: action)) {
                            Label(action.displayName, systemImage: action.iconName)
                                .foregroundStyle(action.tint)
                        }
                    }
                } header: {
                    Text("補給動作（可複選）")
                } footer: {
                    if draft.actions.isEmpty {
                        Text("至少選擇一個動作").foregroundStyle(.red)
                    } else {
                        Text("預告語音：「\(RunningAnnouncementText.preAlert(station: draft, remainMeters: 200, kind: .normal))」")
                    }
                }

                Section("備註") {
                    TextField("選填", text: $noteText, axis: .vertical)
                        .lineLimit(1...3)
                }
            }
            .navigationTitle("編輯水站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard let km = parsedKm else { return }
                        var station = draft
                        station.name = station.name.trimmingCharacters(in: .whitespaces)
                        station.distanceMeters = km * 1000
                        let note = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                        station.note = note.isEmpty ? nil : note
                        onSave(station)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    /// 多動作勾選；維持 FuelingAction.allCases 的固定順序，播報文案穩定
    private func binding(for action: FuelingAction) -> Binding<Bool> {
        Binding(
            get: { draft.actions.contains(action) },
            set: { on in
                var set = Set(draft.actions)
                if on { set.insert(action) } else { set.remove(action) }
                draft.actions = FuelingAction.allCases.filter { set.contains($0) }
            }
        )
    }
}

// MARK: - Km Input

enum KmInput {
    static let maxKm: Double = 300

    /// 解析使用者輸入的公里數（接受逗號小數點）；需為 (0, maxKm] 的有限值
    static func parse(_ text: String) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let v = Double(normalized), v.isFinite, v > 0, v <= maxKm else { return nil }
        return v
    }
}
