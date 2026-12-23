import Foundation
import CoreLocation
import Combine
import UIKit

// MARK: - 車隊追蹤控制器
//
// 整合三層：
// 1. TeamBLEManager + DropDetectionEngine：近距離掉隊（無伺服器亦可運作）
// 2. TeamSupabaseClient（REST）：建立 / 加入 / 離隊、上傳自己最新位置
// 3. TeamRealtimeClient：接收隊友位置變更
//
// 模式：
// - 有 Supabase 設定（App 內自訂 → plist → 內建預設，內建預設恆存在）：雲端位置共享 + BLE 掉隊。
// - 建立 / 加入時伺服器無法連線（網路失敗或 502/503/504/52x/540 等 5xx）：降級 BLE-only，只用 4 位數代碼。
//
// 隱私（誠實描述，UI 文案一致）：
// - 停止共享 / 離隊會「嘗試」刪除伺服器上的位置與成員資料；失敗或斷網時，
//   位置約 30 分鐘後不再顯示給隊友，並於清理函數執行時移除。
// - 無登入模式下 RLS 只有基本的過期過濾與欄位約束，不是嚴格存取控制：
//   知道 4 位數代碼的人可以讀寫同隊資料。
//
// 生命週期建議：由 App 層長期持有（例如 AppView 的 @StateObject 經 environmentObject 傳入），
// 避免切換頁面時被釋放而中斷共享。TeamTrackingView 也支援自行建立（預設）。
// 所有 async 錯誤轉為 statusMessage，不 crash。

/// 隊友清單列（UI 用，已排除自己）
struct TeamMateRow: Identifiable, Equatable {
    var id: String
    var nickname: String
    var coordinate: TeamCoordinate?
    var gap: TeamGap?
    var updatedAt: Date?
    var isDropped: Bool
    /// 只有 BLE 看得到（無伺服器 / 尚未上傳位置）
    var isBLEOnly: Bool
}

@MainActor
final class TeamTrackingController: ObservableObject {

    // MARK: Published state

    @Published var nickname: String {
        didSet {
            let clean = TeamNickname.sanitize(nickname, deviceId: deviceId)
            if clean != nickname, nickname.count > TeamNickname.maxLength { nickname = clean }
        }
    }
    let deviceId: String

    @Published private(set) var teamCode: String? = nil
    @Published private(set) var teamId: String? = nil
    @Published private(set) var isSharing = false
    @Published private(set) var isBusy = false
    @Published private(set) var members: [TeamMember] = []
    /// deviceId → 最新位置（含自己，UI 以 deviceId 判斷）
    @Published private(set) var positions: [String: TeamPosition] = [:]
    @Published private(set) var myCoordinate: TeamCoordinate? = nil
    @Published private(set) var bleDroppedKeys: Set<String> = []
    @Published private(set) var bleDroppedNames: [String] = []
    @Published private(set) var bleState: TeamBLEState = .idle
    @Published private(set) var bleSeen: [String: TeamBLESighting] = [:]
    @Published var statusMessage: String? = nil
    @Published private(set) var config: TeamSupabaseConfig? = nil
    /// 目前設定來源（內建 / 設定檔 / 自訂）
    @Published private(set) var configSource: TeamSupabaseConfig.Source? = nil
    @Published private(set) var locationDenied = false

    var isConfigured: Bool { config != nil }
    /// UserDefaults 有 App 內自訂覆寫（才顯示「恢復內建設定」）
    var hasCustomConfig: Bool { configSource == .custom }
    var isInTeam: Bool { teamCode != nil }
    /// 已加入雲端車隊（有 team uuid）
    var isCloudTeam: Bool { teamId != nil && config != nil }
    var shortDeviceID: String { TeamDeviceID.shortID(deviceId) }

    // MARK: Dependencies

    static let deviceIdKey = "team_device_id"
    static let nicknameKey = "team_nickname"

    private let defaults: UserDefaults
    private let ble = TeamBLEManager()
    private var dropEngine = DropDetectionEngine()
    private var client: TeamSupabaseClient?
    private var realtime: TeamRealtimeClient?
    private var audio: TrainingAudioManager?
    private let locationFeed = TeamLocationFeed()
    private var tickTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    /// 上次「成功」上傳的基準（失敗不更新，避免停車時被節流擋住重試）
    private var lastUpload: (coord: TeamCoordinate, at: Date)?
    /// 上傳失敗後的短退避截止時間
    private var uploadRetryAfter: Date?
    static let uploadRetryBackoff: TimeInterval = 10
    private var uploadTask: Task<Void, Never>?
    private var membersRefreshTask: Task<Void, Never>?
    private var isLeaving = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let id: String
        if let saved = defaults.string(forKey: Self.deviceIdKey), !saved.isEmpty {
            id = saved
        } else {
            id = UUID().uuidString
            defaults.set(id, forKey: Self.deviceIdKey)
        }
        deviceId = id
        nickname = TeamNickname.sanitize(defaults.string(forKey: Self.nicknameKey) ?? "", deviceId: id)
        let resolved = TeamSupabaseConfig.loadWithSource(defaults: defaults)
        config = resolved?.config
        configSource = resolved?.source
        client = resolved.map { TeamSupabaseClient(config: $0.config) }

        ble.$bluetoothState.receive(on: RunLoop.main).sink { [weak self] state in
            guard let self else { return }
            self.bleState = state
            // 藍牙關閉 / 未授權期間收不到任何廣播：清空出現紀錄，避免重新開啟時所有隊友同時「掉隊」
            if !state.isWorking { self.resetBLEPresence() }
        }
        .store(in: &cancellables)
        // App 進背景後 BLE 掃描 / 計時器暫停，回前景時 lastSeenAt 皆已過期：前後各重置一次避免誤報
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.resetBLEPresence() }
            .store(in: &cancellables)
        ble.onSighting = { [weak self] s in
            Task { @MainActor in self?.handleSighting(s) }
        }
        locationFeed.onLocation = { [weak self] loc in
            Task { @MainActor in self?.handleLocation(loc) }
        }
        locationFeed.onAuthorization = { [weak self] status in
            Task { @MainActor in self?.handleAuthorization(status) }
        }
    }

    // MARK: - Config

    /// 儲存 App 內貼上的自訂 Supabase 設定（立即生效）；回傳是否成功。車隊進行中不允許切換。
    @discardableResult
    func saveConfig(url: String, anonKey: String) -> Bool {
        guard !isInTeam else {
            statusMessage = "請先離開車隊再變更伺服器設定"
            return false
        }
        guard TeamSupabaseConfig.save(url: url, anonKey: anonKey, defaults: defaults) != nil else {
            statusMessage = "設定不正確：URL 須為 https:// 開頭，金鑰請貼上完整 publishable key（sb_publishable_…）或 anon key"
            return false
        }
        reloadConfig()
        statusMessage = "已改用自訂伺服器（\(config?.host ?? "")）"
        return true
    }

    /// 移除 App 內自訂覆寫，退回設定檔或內建預設
    func clearConfig() {
        guard !isInTeam else {
            statusMessage = "請先離開車隊再變更伺服器設定"
            return
        }
        TeamSupabaseConfig.clear(defaults: defaults)
        reloadConfig()
        statusMessage = "已恢復\(configSource?.label ?? "內建伺服器")設定"
    }

    private func reloadConfig() {
        let resolved = TeamSupabaseConfig.loadWithSource(defaults: defaults)
        config = resolved?.config
        configSource = resolved?.source
        client = resolved.map { TeamSupabaseClient(config: $0.config) }
    }

    func commitNickname() {
        nickname = TeamNickname.sanitize(nickname, deviceId: deviceId)
        defaults.set(nickname, forKey: Self.nicknameKey)
        // 已在雲端車隊：同步暱稱（best-effort）
        guard let client, let teamId else { return }
        let name = nickname
        Task {
            do { try await client.joinTeam(teamId: teamId, deviceId: deviceId, nickname: name) }
            catch { statusMessage = "暱稱同步失敗：\(describe(error))" }
        }
    }

    // MARK: - Team lifecycle

    func createTeam() async {
        guard !isInTeam, !isBusy else { return }
        commitNickname()
        isBusy = true
        defer { isBusy = false }

        guard let client else {
            enterTeam(code: TeamCode.generate(), teamId: nil)
            statusMessage = "已建立車隊（僅藍牙近距離模式，尚未設定 Supabase）"
            return
        }

        try? await client.cleanupExpired()  // best-effort，失敗不影響
        var lastError: Error?
        for _ in 0..<5 {
            let code = TeamCode.generate()
            do {
                let team = try await client.createTeam(code: code)
                try await client.joinTeam(teamId: team.id, deviceId: deviceId, nickname: nickname)
                enterTeam(code: team.code, teamId: team.id)
                statusMessage = "已建立車隊，請隊友輸入代碼 \(team.code)"
                await refreshMembersAndPositions()
                return
            } catch let e as TeamSupabaseError where e.isConflict {
                lastError = e
                continue  // 代碼撞號，換一組
            } catch {
                lastError = error
                break
            }
        }
        if let e = lastError as? TeamSupabaseError, e.isServerUnavailable {
            enterTeam(code: TeamCode.generate(), teamId: nil)
            statusMessage = "伺服器暫時無法使用（\(describe(e))），已改為僅藍牙近距離模式"
        } else {
            statusMessage = "建立車隊失敗：\(describe(lastError))"
        }
    }

    func joinTeam(code raw: String) async {
        guard !isInTeam, !isBusy else { return }
        let code = TeamCode.normalized(raw)
        guard TeamCode.isValid(code) else {
            statusMessage = "請輸入 4 位數字代碼"
            return
        }
        commitNickname()
        isBusy = true
        defer { isBusy = false }

        guard let client else {
            enterTeam(code: code, teamId: nil)
            statusMessage = "已加入車隊 \(code)（僅藍牙近距離模式，尚未設定 Supabase）"
            return
        }

        do {
            guard let team = try await client.fetchTeam(code: code) else {
                // 對方可能未設定伺服器（BLE-only 建立）或代碼已過期：仍可用藍牙
                enterTeam(code: code, teamId: nil)
                statusMessage = "伺服器上找不到代碼 \(code)（可能已過期或對方未設定伺服器），僅啟用藍牙近距離模式"
                return
            }
            try await client.joinTeam(teamId: team.id, deviceId: deviceId, nickname: nickname)
            enterTeam(code: team.code, teamId: team.id)
            statusMessage = "已加入車隊 \(team.code)"
            await refreshMembersAndPositions()
        } catch let e as TeamSupabaseError where e.isServerUnavailable {
            enterTeam(code: code, teamId: nil)
            statusMessage = "伺服器暫時無法使用（\(describe(e))），僅啟用藍牙近距離模式"
        } catch {
            statusMessage = "加入車隊失敗：\(describe(error))"
        }
    }

    func leaveTeam() async {
        // 防重入：確認對話框連點或離隊進行中再按
        guard isInTeam, !isLeaving else { return }
        isLeaving = true
        isBusy = true
        defer { isBusy = false; isLeaving = false }
        stopLocation()
        isSharing = false
        // 先等進行中的上傳結束（取消），避免 DELETE 之後才抵達的 upsert 把位置寫回伺服器
        await cancelPendingUpload()
        var failure: String?
        if let client, let teamId {
            do { try await client.leaveTeam(teamId: teamId, deviceId: deviceId) }
            catch is CancellationError { failure = "刪除請求被取消" }
            catch { failure = describe(error) }
        }
        exitTeamLocally()
        if let failure {
            statusMessage = "已離隊，但伺服器資料刪除失敗：\(failure)（位置約 30 分鐘後不再顯示，清理時移除）"
        } else {
            statusMessage = "已離開車隊"
        }
    }

    // MARK: - Sharing

    func startSharing() {
        guard isInTeam else { statusMessage = "請先建立或加入車隊"; return }
        guard isCloudTeam else {
            statusMessage = "位置共享需要 Supabase 設定；目前僅藍牙近距離偵測"
            return
        }
        guard !isSharing else { return }
        isSharing = true
        lastUpload = nil
        uploadRetryAfter = nil
        locationFeed.start()
        statusMessage = "開始共享位置"
    }

    func stopSharing() async {
        guard isSharing else { return }
        stopLocation()
        isSharing = false
        positions.removeValue(forKey: deviceId)
        await cancelPendingUpload()
        guard let client, let teamId else { return }
        do {
            try await client.deleteMyPosition(teamId: teamId, deviceId: deviceId)
            statusMessage = "已停止共享，並刪除伺服器上的位置"
        } catch is CancellationError {
            statusMessage = "已停止共享（刪除請求被取消；位置約 30 分鐘後不再顯示，清理時移除）"
        } catch {
            statusMessage = "已停止共享，但刪除位置失敗：\(describe(error))（位置約 30 分鐘後不再顯示，清理時移除）"
        }
    }

    /// 取消進行中的位置上傳並等待它結束（之後再送 DELETE 才不會被晚到的 upsert 覆寫）
    private func cancelPendingUpload() async {
        guard let task = uploadTask else { return }
        task.cancel()
        await task.value
        uploadTask = nil
    }

    // MARK: - Derived

    /// 暱稱：Supabase 名單 → 位置列 → 「隊友 + 短 ID」
    func displayName(forDeviceKey key: String) -> String? {
        if key.hasPrefix("id:") {
            let short = String(key.dropFirst(3))
            if let m = members.first(where: { TeamDeviceID.matches(shortID: short, deviceId: $0.deviceId) }) {
                return m.nickname
            }
            if let p = positions.values.first(where: { TeamDeviceID.matches(shortID: short, deviceId: $0.deviceId) }) {
                return p.nickname
            }
            return "隊友 \(short.prefix(4))"
        }
        return nil  // 只有 peripheral identifier：無從得知暱稱
    }

    /// 某完整 device_id 是否被 BLE 判定掉隊（直接查 bleDroppedKeys，O(1)；地圖標記用）
    func isDeviceDropped(_ deviceId: String) -> Bool {
        bleDroppedKeys.contains(TeamBLEManager.deviceKey(shortID: TeamDeviceID.shortID(deviceId), peripheralID: ""))
    }

    /// 地圖用位置清單：依 deviceId 排序，ForEach 順序穩定（Dictionary.values 順序不固定會造成標記閃動）
    var sortedPositions: [TeamPosition] {
        positions.values.sorted { $0.deviceId < $1.deviceId }
    }

    /// 藍牙「附近」人數：近期有效訊號且未判定掉隊
    var bleNearbyCount: Int {
        bleSeen.keys.filter { !bleDroppedKeys.contains($0) }.count
    }

    /// 隊友清單（排除自己），掉隊者排最前、其餘依距離
    var mateRows: [TeamMateRow] {
        var rows: [String: TeamMateRow] = [:]

        func isDropped(_ deviceId: String) -> Bool { isDeviceDropped(deviceId) }

        for m in members where m.deviceId != deviceId {
            rows[m.deviceId] = TeamMateRow(id: m.deviceId, nickname: m.nickname, coordinate: nil, gap: nil,
                                           updatedAt: nil, isDropped: isDropped(m.deviceId), isBLEOnly: false)
        }
        for p in positions.values where p.deviceId != deviceId {
            let gap = myCoordinate.flatMap { TeamDistance.gapDescription(from: $0, to: p.coordinate) }
            rows[p.deviceId] = TeamMateRow(id: p.deviceId, nickname: p.nickname, coordinate: p.coordinate,
                                           gap: gap, updatedAt: p.updatedAt,
                                           isDropped: isDropped(p.deviceId), isBLEOnly: false)
        }
        // BLE 看得到但不在名單內（BLE-only 模式或尚未同步）
        for (key, s) in bleSeen {
            if let short = s.shortID,
               rows.keys.contains(where: { TeamDeviceID.matches(shortID: short, deviceId: $0) }) { continue }
            let name = displayName(forDeviceKey: key) ?? "隊友 \(s.peripheralID.prefix(4))"
            rows[key] = TeamMateRow(id: key, nickname: name, coordinate: nil, gap: nil,
                                    updatedAt: s.at, isDropped: bleDroppedKeys.contains(key), isBLEOnly: true)
        }
        // 已警告但 bleSeen 中已無資料的 identifier key
        for key in bleDroppedKeys where rows[key] == nil && !key.hasPrefix("id:") {
            rows[key] = TeamMateRow(id: key, nickname: "隊友 \(key.prefix(4))", coordinate: nil, gap: nil,
                                    updatedAt: nil, isDropped: true, isBLEOnly: true)
        }
        return rows.values.sorted {
            if $0.isDropped != $1.isDropped { return $0.isDropped }
            let a = $0.gap?.meters ?? .infinity, b = $1.gap?.meters ?? .infinity
            if a != b { return a < b }
            return $0.id < $1.id  // 同距離（含皆未知）時依 id，順序穩定
        }
    }

    // MARK: - Private: team enter / exit

    private func enterTeam(code: String, teamId: String?) {
        teamCode = code
        self.teamId = teamId
        dropEngine.reset()
        bleDroppedKeys = []
        bleDroppedNames = []
        ble.start(code: code, deviceId: deviceId)
        startTickTimer()
        if let teamId, let config {
            let rt = TeamRealtimeClient(config: config)
            rt.onEvent = { [weak self] event in self?.handleRealtime(event) }
            rt.onStatus = { [weak self] msg in self?.statusMessage = msg }
            // 斷線期間的位置變更不會補送：重連成功後補拉名單與位置
            rt.onReconnected = { [weak self] in
                Task { @MainActor in await self?.refreshMembersAndPositions() }
            }
            rt.start(teamId: teamId)
            realtime = rt
        }
    }

    private func exitTeamLocally() {
        realtime?.stop()
        realtime = nil
        ble.stop()
        tickTimer?.invalidate()
        tickTimer = nil
        membersRefreshTask?.cancel()
        membersRefreshTask = nil
        dropEngine.reset()
        teamCode = nil
        teamId = nil
        members = []
        positions = [:]
        bleDroppedKeys = []
        bleDroppedNames = []
        bleSeen = [:]
        lastUpload = nil
        uploadRetryAfter = nil
        uploadTask?.cancel()
        uploadTask = nil
    }

    private func refreshMembersAndPositions() async {
        guard let client, let teamId else { return }
        do {
            let memberList = try await client.fetchMembers(teamId: teamId)
            let list = try await client.fetchPositions(teamId: teamId)
            // 期間已離隊 / 換隊：丟棄結果
            guard self.teamId == teamId else { return }
            members = memberList
            var dict: [String: TeamPosition] = [:]
            for p in list { dict[p.deviceId] = p }
            // 自己正在共享時保留本機最新位置（伺服器那筆可能較舊）
            if isSharing, let mine = positions[deviceId] { dict[deviceId] = mine }
            positions = dict
        } catch is CancellationError {
            return
        } catch {
            statusMessage = "隊友資料讀取失敗：\(describe(error))"
        }
    }

    /// 收到名單外的新隊友位置時，延遲 2 秒合併刷新名單
    private func scheduleMembersRefresh() {
        guard membersRefreshTask == nil else { return }
        membersRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.membersRefreshTask = nil
            guard let client = self.client, let teamId = self.teamId else { return }
            if let list = try? await client.fetchMembers(teamId: teamId),
               !Task.isCancelled, self.teamId == teamId {
                self.members = list
            }
        }
    }

    // MARK: - Private: Realtime

    private func handleRealtime(_ event: TeamRealtimeEvent) {
        guard let teamId else { return }
        switch event {
        case .upsert(let p):
            guard p.teamId.lowercased() == teamId.lowercased() else { return }
            positions[p.deviceId] = p
            if p.deviceId != deviceId, !members.contains(where: { $0.deviceId == p.deviceId }) {
                scheduleMembersRefresh()
            }
        case .delete(let tid, let did):
            // DELETE 不套用 filter：team_id 存在時須比對；缺 team_id 時以 device_id 判斷（device_id 為隨機 UUID）
            if let tid, tid.lowercased() != teamId.lowercased() { return }
            positions.removeValue(forKey: did)
        }
    }

    // MARK: - Private: BLE

    private func startTickTimer() {
        tickTimer?.invalidate()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    /// 清空 BLE 出現紀錄、附近清單與掉隊標記（不播報）
    private func resetBLEPresence() {
        dropEngine.reset()
        bleDroppedKeys = []
        bleDroppedNames = []
        bleSeen = [:]
    }

    private func handleSighting(_ s: TeamBLESighting) {
        guard isInTeam else { return }
        // 同一 peripheral 先前缺 local name 時以 identifier 為 key；解析出短 ID 後丟掉舊 key，避免舊 key 誤報掉隊
        if s.shortID != nil, s.deviceKey != s.peripheralID {
            dropEngine.forget(s.peripheralID)
            bleSeen.removeValue(forKey: s.peripheralID)
            if bleDroppedKeys.remove(s.peripheralID) != nil {
                bleDroppedNames = bleDroppedKeys.sorted().map { displayName(forDeviceKey: $0) ?? "隊友 \($0.prefix(4))" }
            }
        }
        // 弱訊號不納入「附近」清單（與掉隊判定同一門檻）；同裝置每秒最多更新一次 UI
        if dropEngine.countsAsSeen(rssi: s.rssi) {
            if let prev = bleSeen[s.deviceKey], s.at.timeIntervalSince(prev.at) < 1 {
                // 略過：避免過度刷新
            } else {
                bleSeen[s.deviceKey] = s
            }
        }
        handleDropEvents(dropEngine.seen(deviceKey: s.deviceKey, rssi: s.rssi, at: s.at))
    }

    private func tick() {
        guard isInTeam else { return }
        // 藍牙未運作時不判定掉隊（關閉藍牙不應讓所有隊友「掉隊」）
        guard bleState.isWorking else { return }
        handleDropEvents(dropEngine.tick(now: Date()))
    }

    private func handleDropEvents(_ events: [DropDetectionEngine.Event]) {
        for e in events {
            switch e {
            case .dropped(let key, _):
                bleDroppedKeys.insert(key)
                let name = displayName(forDeviceKey: key)
                let speech = name.map { "注意，\($0)可能掉隊了" } ?? "注意，隊友可能掉隊了"
                speak(speech)
                statusMessage = "⚠️ " + (name.map { "\($0) 可能掉隊了" } ?? "有隊友可能掉隊了")
            case .recovered(let key):
                bleDroppedKeys.remove(key)
                let name = displayName(forDeviceKey: key) ?? "隊友"
                statusMessage = "\(name) 已回到附近"
            }
        }
        bleDroppedNames = bleDroppedKeys.sorted().map { displayName(forDeviceKey: $0) ?? "隊友 \($0.prefix(4))" }
    }

    private func speak(_ text: String) {
        if audio == nil { audio = TrainingAudioManager(dynamicDucking: true) }
        audio?.speak(text, priority: .high)
    }

    // MARK: - Private: Location

    private func stopLocation() {
        locationFeed.stop()
        lastUpload = nil
        uploadRetryAfter = nil
    }

    private func handleAuthorization(_ status: CLAuthorizationStatus) {
        locationDenied = (status == .denied || status == .restricted)
        if locationDenied && isSharing {
            statusMessage = "未授權定位：請至「設定」允許本 App 使用位置，才能共享位置"
        }
    }

    private func handleLocation(_ loc: CLLocation) {
        let coord = TeamCoordinate(lat: loc.coordinate.latitude, lng: loc.coordinate.longitude)
        guard coord.isValid, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 100 else { return }
        myCoordinate = coord
        guard isSharing, uploadTask == nil, let client, let teamId else { return }

        let speedKmh: Double? = loc.speed >= 0 ? loc.speed * 3.6 : nil
        let now = Date()
        if let retry = uploadRetryAfter, now < retry { return }
        guard PositionUploadThrottle.shouldUpload(last: lastUpload, newCoord: coord, now: now,
                                                  speedKmh: speedKmh) else { return }
        let position = TeamPosition(teamId: teamId, deviceId: deviceId, nickname: nickname,
                                    lat: coord.lat, lng: coord.lng,
                                    speedKmh: speedKmh.map { min($0, 200) },
                                    heading: loc.course >= 0 && loc.course < 360 ? loc.course : nil,
                                    updatedAt: now)
        positions[deviceId] = position
        uploadTask = Task { [weak self] in
            do {
                try await client.upsertPosition(position)
                guard let self, !Task.isCancelled, self.isSharing, self.teamId == teamId else { return }
                // 成功才更新節流基準；失敗時下次定位（短退避後）可立即重試，停車也不會被「靜止不送」擋住
                self.lastUpload = (coord, now)
                self.uploadRetryAfter = nil
            } catch is CancellationError {
                // 停止共享 / 離隊時主動取消：靜默
            } catch {
                guard let self, !Task.isCancelled, self.isSharing else { return }
                self.uploadRetryAfter = Date().addingTimeInterval(Self.uploadRetryBackoff)
                self.statusMessage = "位置上傳失敗：\(self.describe(error))"
            }
            // 被取消時由 cancelPendingUpload / exitTeamLocally 負責清除，避免覆寫之後新建的 task
            if let self, !Task.isCancelled { self.uploadTask = nil }
        }
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "未知錯誤" }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

// MARK: - Location Feed

/// 車隊專用定位來源（與 LocationManager 分離，只在共享時啟動；When-In-Use、distanceFilter 10 m）
final class TeamLocationFeed: NSObject, CLLocationManagerDelegate {
    var onLocation: ((CLLocation) -> Void)?
    var onAuthorization: ((CLAuthorizationStatus) -> Void)?

    private var manager: CLLocationManager?

    func start() {
        let m = manager ?? CLLocationManager()
        manager = m
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyBest
        m.distanceFilter = 10
        m.activityType = .fitness
        if m.authorizationStatus == .notDetermined {
            m.requestWhenInUseAuthorization()
        }
        m.startUpdatingLocation()
    }

    func stop() {
        manager?.stopUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        onLocation?(last)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        onAuthorization?(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // kCLErrorLocationUnknown 為暫時性，忽略；其餘交由授權狀態回報
    }
}
