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
// - 心率 / 功率（hr_bpm / power_w）隨位置上傳，同樣只存最新一筆、不存歷史、隊伍過期即刪；
//   預設分享、可關閉（shareMetrics，UserDefaults 持久化），關閉時立即送 null 覆寫舊值。
// - 伺服器未套用 hr_bpm / power_w migration 時自動降級為只送位置（見 upload(_:…)），位置共享不中斷。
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
    /// 隊友分享的心率 / 功率（無資料、未分享、舊版 App、伺服器未 migration 皆為 nil，UI 顯示 —）
    var hrBpm: Int? = nil
    var powerW: Int? = nil
}

/// 自己目前分享出去的狀態（隊友畫面「我」那列）
enum TeamSelfMetricsState: Equatable {
    /// 尚未成功上傳過任何位置
    case notSentYet
    /// 使用者關閉心率 / 功率分享
    case disabledByUser
    /// 伺服器尚未套用 hr_bpm / power_w migration，本次車隊只分享位置
    case serverUnsupported
    /// 最近一次成功送出的值（可能皆為 nil = 無感測器資料）
    case sent(TeamSharedMetrics, at: Date)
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
    /// deviceId → 最新位置（含自己，UI 以 deviceId 判斷）。每次變動餵入速度估算（排名用）
    @Published private(set) var positions: [String: TeamPosition] = [:] {
        didSet { ingestRankingSamples() }
    }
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

    /// 是否隨位置分享心率 / 功率（預設開啟，UserDefaults 持久化）。
    /// 關閉時立即送一筆 hr_bpm / power_w = null 覆寫伺服器舊值（見 `handleShareMetricsChanged`）。
    @Published var shareMetrics: Bool {
        didSet {
            guard shareMetrics != oldValue else { return }
            defaults.set(shareMetrics, forKey: Self.shareMetricsKey)
            handleShareMetricsChanged()
        }
    }
    /// 伺服器尚未套用 hr_bpm / power_w migration（本次車隊期間降級為只送位置；重新建立 / 加入車隊或換伺服器時重試）
    @Published private(set) var metricsServerUnsupported = false
    /// 最近一次「成功送出」的心率 / 功率（提前送比較基準，也是「我」那列顯示的值）
    @Published private(set) var lastSentMetrics: TeamSharedMetrics? = nil
    @Published private(set) var lastSentAt: Date? = nil

    /// 感測器讀值來源（App 層注入：LocationManager 的有效心率 / 功率）。未注入時一律視為無資料（送 null）。
    /// 於主執行緒呼叫（控制器為 @MainActor）。
    var metricsProvider: (() -> TeamSensorReading)?

    // MARK: Ranking（即時排名 / 誰在我旁邊 / 排名播報）

    /// 名次變化播報（被超越 / 名次上升，冷卻 60 秒）；預設關閉，UserDefaults 持久化。與定時播報互相獨立。
    /// 切換不重置名次基準：關閉期間 announcer 仍持續更新基準，重新開啟不會拿舊名次誤播。
    @Published var rankingEventAnnounceEnabled: Bool {
        didSet {
            guard rankingEventAnnounceEnabled != oldValue else { return }
            defaults.set(rankingEventAnnounceEnabled, forKey: Self.rankingEventAnnounceKey)
        }
    }
    /// 定時播報間隔（預設關閉，存分鐘數）；改變時重新起算首次到期
    @Published var rankingAnnounceInterval: TeamRankingAnnounceInterval {
        didSet {
            guard rankingAnnounceInterval != oldValue else { return }
            defaults.set(rankingAnnounceInterval.rawValue, forKey: Self.rankingIntervalKey)
            rankingAnnouncements.configure(interval: rankingAnnounceInterval, now: Date())
        }
    }

    /// 目前運動模式（App 層注入）。未注入 → 排名功能停用（snapshot 為 nil），避免龍舟誤用；
    /// 也決定速度估算的異常跳點上限（SportMode.maxReasonableSpeedMps）。
    var sportModeProvider: (() -> SportMode)?
    /// 排名用 GPX 路線（App 層注入；nil = 無路線，改用行進方向 / 直線距離）
    var rankingRouteProvider: (() -> GPXRoute?)?
    /// 排名播報出口（App 層注入：送進該場次的 TTS 佇列）。未注入時改用控制器自己的語音引擎。
    var rankingSpeechHandler: ((String, AnnouncementPriority) -> Void)?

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
    static let shareMetricsKey = "team_share_metrics"
    static let rankingEventAnnounceKey = "team_ranking_event_announce"
    static let rankingIntervalKey = "team_ranking_interval_minutes"
    /// 提前送 / 隱私清除若沒有新定位（停車時 distanceFilter 不回報），沿用最後定位的最長時間
    static let maxFixAgeForEarlySend: TimeInterval = 120
    static let metricsUnsupportedMessage = "伺服器尚未支援心率／功率欄位：請在 Supabase SQL Editor 貼上 migration 段落。目前只分享位置。"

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

    /// 最近一筆合法定位（提前送 / 隱私清除在沒有新定位時沿用）
    private struct Fix {
        var coord: TeamCoordinate
        var speedKmh: Double?
        var heading: Double?
        var at: Date
    }
    private var lastFix: Fix?
    /// 關閉心率 / 功率分享後，尚待送出一筆 null 覆寫伺服器舊值（當下無定位或上傳中時延後）
    private var pendingMetricsClear = false

    /// 隊友速度估算（positions 每次變動時餵入；離隊 / 換隊清空）
    private var speedEstimator = TeamSpeedEstimator()
    /// 同 device 已餵過的樣本（去重：同一筆位置不重複餵入；缺 updated_at 時以座標判斷）
    private var lastIngestedSample: [String: (at: Date?, coord: TeamCoordinate)] = [:]
    /// 名次變化 / 定時播報狀態
    private var rankingAnnouncements = TeamRankingAnnouncementCoordinator()
    /// 排名路線快取（GPX 最多 1 萬點，避免每秒重算累計里程）
    private var rankingRouteCache: (key: RankingRouteKey, route: TeamRankingRoute?)?
    private struct RankingRouteKey: Equatable {
        var importedAt: Date
        var pointCount: Int
        var totalMeters: Double
        var name: String?
    }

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
        // 預設分享（未設定過 → true）；init 內賦值不觸發 didSet
        shareMetrics = (defaults.object(forKey: Self.shareMetricsKey) as? Bool) ?? true
        // 排名播報：兩個設定皆預設關閉（init 內賦值不觸發 didSet）
        rankingEventAnnounceEnabled = (defaults.object(forKey: Self.rankingEventAnnounceKey) as? Bool) ?? false
        rankingAnnounceInterval = TeamRankingAnnounceInterval.fromStored(defaults.integer(forKey: Self.rankingIntervalKey))
        // 伺服器固定使用內建設定，不給使用者選擇：清掉舊版可能存下的自訂覆寫，
        // 避免移除設定 UI 後仍默默連到自訂伺服器。自訂 API 僅保留開發者 / 測試入口。
        TeamSupabaseConfig.clear(defaults: defaults)
        let resolved = TeamSupabaseConfig.loadWithSource(defaults: defaults)
        config = resolved?.config
        configSource = resolved?.source
        client = resolved.map { TeamSupabaseClient(config: $0.config) }
        rankingAnnouncements.configure(interval: rankingAnnounceInterval, now: Date())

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

    /// 開發者 / 測試入口：儲存自訂 Supabase 設定（一般使用者畫面不提供此功能，啟動時會清除覆寫回到內建）。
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
        metricsServerUnsupported = false  // 換伺服器：重新嘗試帶心率 / 功率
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
        resetMetricsUploadState()
        // 排名從開始共享起算（定時播報首次到期 = 開始共享 + 間隔）
        resetRankingState()
        ingestRankingSamples()   // 已在 positions 的隊友重新 seed 速度樣本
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

    // MARK: - Metrics sharing（心率 / 功率）

    /// 「我」那列：自己目前分享出去的狀態
    var selfMetricsState: TeamSelfMetricsState {
        if metricsServerUnsupported { return .serverUnsupported }
        if !shareMetrics { return .disabledByUser }
        guard let lastSentMetrics, let lastSentAt else { return .notSentYet }
        return .sent(lastSentMetrics, at: lastSentAt)
    }

    /// 此刻要隨位置送出的值（已套用隱私開關、範圍清理；伺服器不支援時為 none）
    private func currentSharedMetrics() -> TeamSharedMetrics {
        guard !metricsServerUnsupported else { return TeamSharedMetrics.empty }
        let raw: TeamSensorReading = metricsProvider?() ?? TeamSensorReading.empty
        return TeamSharedMetrics.resolve(heartRateBpm: raw.heartRateBpm, powerWatts: raw.powerWatts,
                                         shareEnabled: shareMetrics)
    }

    /// 隱私開關切換：
    /// - 關閉且正在共享 → 標記待清除並立即嘗試送一筆 null（繞過節流；仍需有定位、遵守失敗退避）。
    ///   當下無定位或上傳進行中 → 保留標記，下次定位 / tick（每 2 秒）再送；之後的每筆上傳本來就帶 null。
    /// - 開啟 → 取消待清除；下一筆上傳（一般節流或提前送）自然帶上數值。
    private func handleShareMetricsChanged() {
        if shareMetrics {
            pendingMetricsClear = false
            evaluateUpload(fromNewLocation: false)
            return
        }
        guard isSharing else { return }
        // 伺服器沒有這兩欄：沒有舊值可清
        pendingMetricsClear = !metricsServerUnsupported
        evaluateUpload(fromNewLocation: false)
        if pendingMetricsClear, lastFix == nil {
            statusMessage = "已關閉心率／功率分享，取得定位後會清除伺服器上的舊值"
        }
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
                                           isDropped: isDropped(p.deviceId), isBLEOnly: false,
                                           hrBpm: p.hrBpm, powerW: p.powerW)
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

    // MARK: - Ranking（即時排名 / 誰在我旁邊）

    /// 即時排名快照（UI 每秒、播報每 2 秒 tick 呼叫）。以下情況回傳 nil（UI 顯示「開始共享位置後顯示排名」）：
    /// - 未注入運動模式，或模式不支援隊友追蹤（龍舟）。
    /// - 非雲端車隊（BLE-only 無位置資料）或自己未在共享位置。
    /// - 自己無合法座標（myCoordinate 優先，否則用自己最後上傳的 position）。
    /// 我的行進方向：自己最近樣本位移（≥ 15 m）方位 → 自己上傳的 heading（speed_kmh ≥ 3 才採信）→ 無（直線距離排序）。
    func rankingSnapshot(now: Date) -> TeamRankingSnapshot? {
        guard let mode = sportModeProvider?(), mode.supportsTeamTracking else { return nil }
        guard isCloudTeam, isSharing else { return nil }
        let mine = positions[deviceId]
        guard let myCoord = myCoordinate ?? mine?.coordinate, myCoord.isValid else { return nil }
        // 功率僅公路車：其他模式一律不帶入排名列
        let showsPower = mode.supportsPower
        var participants = [TeamRankingParticipant(deviceId: deviceId, nickname: nickname, coordinate: myCoord,
                                                   updatedAt: mine?.updatedAt, hrBpm: mine?.hrBpm,
                                                   powerW: showsPower ? mine?.powerW : nil, isMe: true)]
        for p in sortedPositions where p.deviceId != deviceId && p.coordinate.isValid {
            participants.append(TeamRankingParticipant(deviceId: p.deviceId, nickname: p.nickname,
                                                       coordinate: p.coordinate, updatedAt: p.updatedAt,
                                                       hrBpm: p.hrBpm, powerW: showsPower ? p.powerW : nil,
                                                       isMe: false))
        }
        // 方向優先用即時定位（lastFix，10 m 粒度）；上傳的 heading 每 50 m 才更新，轉彎後會滯後
        let freshFix = lastFix.flatMap { now.timeIntervalSince($0.at) <= 30 ? $0 : nil }
        let heading = TeamRankingHeading.resolve(recentSamples: speedEstimator.history(for: deviceId),
                                                 reportedHeading: freshFix?.heading ?? mine?.heading,
                                                 reportedSpeedKmh: freshFix?.speedKmh ?? mine?.speedKmh)
        return TeamRankingEngine.snapshot(participants: participants, route: currentRankingRoute(),
                                          headingDegrees: heading, now: now,
                                          speeds: speedEstimator.speeds(now: now))
    }

    /// 由 tick 驅動：名次變化（medium）與定時（low）播報。只在雲端車隊時播（BLE-only 無位置資料）。
    /// 播報進同一個優先佇列，不打斷補給 / 間歇 / 高心率等 high 播報。
    private func evaluateRankingAnnouncements(now: Date) {
        guard isInTeam, isCloudTeam else { return }
        let snapshot = rankingSnapshot(now: now)
        let items = rankingAnnouncements.tick(snapshot: snapshot, now: now, eventEnabled: rankingEventAnnounceEnabled)
        for item in items {
            speakRanking(item.text, priority: item.priority)
        }
    }

    /// App 層注入的場次 TTS 佇列優先；未注入時用控制器自己的動態壓低語音引擎
    private func speakRanking(_ text: String, priority: AnnouncementPriority) {
        if let handler = rankingSpeechHandler {
            handler(text, priority)
            return
        }
        if audio == nil { audio = TrainingAudioManager(dynamicDucking: true) }
        audio?.speak(text, priority: priority)
    }

    /// positions 變動時餵速度樣本：以 updated_at 為樣本時間（缺 updated_at 用現在時間）；
    /// 同 device 同時間戳（或缺時間戳且座標未變）不重複餵入。異常跳點上限依當下運動模式。
    private func ingestRankingSamples() {
        // 已不在 positions 的裝置（離隊 / 停止共享 / 伺服器刪除）：清掉樣本
        for id in Array(lastIngestedSample.keys) where positions[id] == nil {
            lastIngestedSample[id] = nil
            speedEstimator.forget(id)
        }
        guard let mode = sportModeProvider?(), mode.supportsTeamTracking else { return }
        let now = Date()
        for p in positions.values where p.deviceId != deviceId {
            // 自己改由 handleLocation 即時餵入（10 m 粒度），不走上傳節奏（每 50 m）
            let coord = p.coordinate
            if let last = lastIngestedSample[p.deviceId] {
                if let at = p.updatedAt, let lastAt = last.at {
                    // Realtime 回聲的時間戳經毫秒截斷，可能與本機值差 < 1 ms：座標相同視為同一筆
                    if lastAt == at || (last.coord == coord && abs(lastAt.timeIntervalSince(at)) < 0.05) { continue }
                } else if p.updatedAt == nil, last.at == nil, last.coord == coord {
                    continue
                }
            }
            lastIngestedSample[p.deviceId] = (p.updatedAt, coord)
            speedEstimator.ingest(deviceId: p.deviceId, coordinate: coord, at: p.updatedAt ?? now,
                                  maxSpeedMps: mode.maxReasonableSpeedMps)
        }
    }

    /// 進出車隊 / 開始共享：清空速度樣本、名次基準與冷卻；定時播報以目前間隔重新起算
    private func resetRankingState() {
        speedEstimator.reset()
        lastIngestedSample = [:]
        rankingAnnouncements.reset(now: Date())
        rankingRouteCache = nil
    }

    /// 可用的 GPX 路線（以匯入時間 / 點數 / 總長 / 名稱判斷是否同一條，命中快取不重算累計里程）
    private func currentRankingRoute() -> TeamRankingRoute? {
        guard let gpx = rankingRouteProvider?(), gpx.isUsable else {
            rankingRouteCache = nil
            return nil
        }
        let key = RankingRouteKey(importedAt: gpx.importedAt, pointCount: gpx.pointCount,
                                  totalMeters: gpx.totalDistanceMeters, name: gpx.name)
        if let cached = rankingRouteCache, cached.key == key { return cached.route }
        let route = TeamRankingRoute(gpxRoute: gpx)
        rankingRouteCache = (key, route)
        return route
    }

    // MARK: - Private: team enter / exit

    private func enterTeam(code: String, teamId: String?) {
        teamCode = code
        self.teamId = teamId
        metricsServerUnsupported = false  // 每次車隊 session 重新嘗試帶心率 / 功率（使用者可能剛貼完 migration）
        resetMetricsUploadState()
        resetRankingState()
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
        metricsServerUnsupported = false  // 下次車隊 / 伺服器重新嘗試帶心率 / 功率
        resetMetricsUploadState()
        resetRankingState()
    }

    /// 清除上傳相關的心率 / 功率狀態（開始 / 停止共享、進出車隊）
    private func resetMetricsUploadState() {
        lastFix = nil
        lastSentMetrics = nil
        lastSentAt = nil
        pendingMetricsClear = false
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
        let now = Date()
        // 心率 / 功率提前送與隱私清除：不必等新定位（停車時 distanceFilter 不回報）
        evaluateUpload(fromNewLocation: false)
        // 排名播報走 Supabase 位置資料，與藍牙無關：放在藍牙判斷之前，不被藍牙狀態擋住
        evaluateRankingAnnouncements(now: now)
        // 藍牙未運作時不判定掉隊（關閉藍牙不應讓所有隊友「掉隊」）
        guard bleState.isWorking else { return }
        handleDropEvents(dropEngine.tick(now: now))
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
        myCoordinate = nil   // 不留舊座標：地圖「我」標記與排名不得沿用停止共享前的位置
        lastUpload = nil
        uploadRetryAfter = nil
        resetMetricsUploadState()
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
        guard isSharing else { return }
        let speedKmh: Double? = loc.speed >= 0 ? loc.speed * 3.6 : nil
        lastFix = Fix(coord: coord, speedKmh: speedKmh,
                      heading: loc.course >= 0 && loc.course < 360 ? loc.course : nil,
                      at: Date())
        // 自己即時餵入排名速度 / 方向樣本（10 m 粒度，不等 50 m 上傳節奏）
        if let mode = sportModeProvider?(), mode.supportsTeamTracking {
            speedEstimator.ingest(deviceId: deviceId, coordinate: coord, at: Date(),
                                  maxSpeedMps: mode.maxReasonableSpeedMps)
        }
        evaluateUpload(fromNewLocation: true)
    }

    /// 判斷是否上傳（新定位 / tick / 隱私開關切換時呼叫），規則見 `TeamPositionUploadDecision`
    private func evaluateUpload(fromNewLocation: Bool) {
        guard isSharing, uploadTask == nil, let client, let teamId, let fix = lastFix else { return }
        let now = Date()
        if let retry = uploadRetryAfter, now < retry { return }
        let metrics = currentSharedMetrics()
        guard let reason = TeamPositionUploadDecision.decide(
            fromNewLocation: fromNewLocation, lastUpload: lastUpload,
            fixCoord: fix.coord, fixAt: fix.at, speedKmh: fix.speedKmh, now: now,
            maxFixAge: Self.maxFixAgeForEarlySend,
            lastSentMetrics: lastSentMetrics, currentMetrics: metrics,
            pendingMetricsClear: pendingMetricsClear)
        else { return }

        let position = TeamPosition(teamId: teamId, deviceId: deviceId, nickname: nickname,
                                    lat: fix.coord.lat, lng: fix.coord.lng,
                                    speedKmh: fix.speedKmh.map { min($0, 200) },
                                    heading: fix.heading,
                                    updatedAt: now,
                                    hrBpm: metrics.hrBpm, powerW: metrics.powerW)
        upload(position, coord: fix.coord, now: now, reason: reason, client: client, teamId: teamId)
    }

    /// 送出位置；伺服器未套用 hr_bpm / power_w migration 時自動降級（流程見 `TeamPositionUploader`）：
    /// 降級重送成功（或第一次錯誤已明確點名 hr_bpm / power_w）才記住本次車隊降級，位置共享不中斷。
    private func upload(_ position: TeamPosition, coord: TeamCoordinate, now: Date, reason: TeamUploadReason,
                        client: TeamSupabaseClient, teamId: String) {
        let includeMetrics = !metricsServerUnsupported
        // 樂觀更新自己的位置（地圖即時移動），但心率 / 功率只帶「已確認送出」的值：
        // 上傳失敗或降級時不會殘留伺服器上不存在的徽章數值；成功後才換成本次送出的值。
        positions[deviceId] = Self.withMetrics(position, includeMetrics ? (lastSentMetrics ?? .empty) : .empty)
        uploadTask = Task { [weak self] in
            let result: Result<TeamPositionUploader.Outcome, Error>
            do {
                result = .success(try await TeamPositionUploader.upload(position, includeMetrics: includeMetrics,
                                                                        client: client))
            } catch {
                result = .failure(error)
            }
            // 被取消時由 cancelPendingUpload / exitTeamLocally 負責清除，避免覆寫之後新建的 task
            guard let self, !Task.isCancelled else { return }
            // 先清 uploadTask 再處理結果：finishUpload 可能立即排下一筆（隱私清除補送）
            self.uploadTask = nil
            self.finishUpload(result, position: position, coord: coord, now: now, reason: reason, teamId: teamId)
        }
    }

    private func finishUpload(_ result: Result<TeamPositionUploader.Outcome, Error>, position: TeamPosition,
                              coord: TeamCoordinate, now: Date, reason: TeamUploadReason, teamId: String) {
        switch result {
        case .success(let outcome):
            guard isSharing, self.teamId == teamId else { return }
            if outcome.detectedServerUnsupported { markMetricsServerUnsupported() }
            // 成功才更新節流基準；失敗時下次定位（短退避後）可立即重試，停車也不會被「靜止不送」擋住
            lastUpload = (coord, now)
            uploadRetryAfter = nil
            let sent = outcome.includedMetrics ? position.metrics : TeamSharedMetrics.empty
            lastSentMetrics = sent
            lastSentAt = now
            positions[deviceId] = Self.withMetrics(position, sent)
            // 這筆是在關閉分享後組成（null）或伺服器根本沒有欄位：舊值已清除
            if pendingMetricsClear, sent.isEmpty, !outcome.includedMetrics || !shareMetrics {
                pendingMetricsClear = false
                if reason == .privacyClear, outcome.includedMetrics {
                    statusMessage = "已停止分享心率／功率，伺服器上的舊值已清除"
                }
            }
        case .failure(let error):
            var underlying = error
            var confirmedUnsupported = false
            if let e = error as? TeamPositionUploader.DegradedResendError {
                underlying = e.underlying
                confirmedUnsupported = e.serverUnsupportedConfirmed
            }
            if underlying is CancellationError { return }
            guard isSharing, self.teamId == teamId else { return }
            if confirmedUnsupported { markMetricsServerUnsupported() }
            // 短退避：不立即重試（降級重送也只送一次，不會無限重試）
            uploadRetryAfter = Date().addingTimeInterval(Self.uploadRetryBackoff)
            statusMessage = "位置上傳失敗：\(describe(underlying))"
                + (confirmedUnsupported ? "（伺服器尚未支援心率／功率，之後只分享位置）" : "")
        }
        // 上傳期間關閉了心率 / 功率分享：上一筆結束後立即補送清除（不等下一次 tick）。
        // evaluateUpload 只會建立新的 Task，不會同步遞迴；失敗時有 uploadRetryAfter 擋住。
        if pendingMetricsClear {
            evaluateUpload(fromNewLocation: false)
        }
    }

    private func markMetricsServerUnsupported() {
        guard !metricsServerUnsupported else { return }
        metricsServerUnsupported = true
        pendingMetricsClear = false  // 伺服器沒有這兩欄，沒有舊值可清
        lastSentMetrics = lastSentMetrics.map { _ in TeamSharedMetrics.empty }
        // 自己的地圖徽章不可顯示伺服器上不存在的數值
        if let mine = positions[deviceId] { positions[deviceId] = Self.withMetrics(mine, .empty) }
        statusMessage = Self.metricsUnsupportedMessage
        print("[TeamTracking] positions 缺 hr_bpm / power_w 欄位，本次車隊降級為只分享位置；請套用 migration SQL")
    }

    private static func withMetrics(_ p: TeamPosition, _ m: TeamSharedMetrics) -> TeamPosition {
        var q = p
        q.hrBpm = m.hrBpm
        q.powerW = m.powerW
        return q
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "未知錯誤" }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

#if DEBUG
// MARK: - 測試注入（僅 DEBUG；單元測試以 URLProtocol stub 驅動真實上傳 / 降級流程）
//
// 跳過 BLE、Realtime 與 CLLocationManager，只開放「進入共享狀態」與「餵定位」兩個入口；
// 上傳判定、降級、隱私清除走與正式版相同的 private 路徑。
extension TeamTrackingController {
    /// 直接進入「雲端車隊 + 共享中」狀態，REST 改用注入的 session（不啟動 BLE / Realtime / 定位）
    func enterSharingForTesting(teamId: String, code: String = "1234",
                                config: TeamSupabaseConfig, session: URLSession) {
        self.config = config
        client = TeamSupabaseClient(config: config, session: session)
        teamCode = code
        self.teamId = teamId
        metricsServerUnsupported = false
        resetMetricsUploadState()
        lastUpload = nil
        uploadRetryAfter = nil
        isSharing = true
    }

    /// 模擬一筆新定位（等同 handleLocation 通過精度過濾後）
    func feedLocationForTesting(_ coord: TeamCoordinate, speedKmh: Double? = nil) {
        myCoordinate = coord
        lastFix = Fix(coord: coord, speedKmh: speedKmh, heading: nil, at: Date())
        evaluateUpload(fromNewLocation: true)
    }

    /// 清除節流基準與失敗退避，讓下一筆定位必送（測「之後的上傳」用）
    func resetUploadThrottleForTesting() {
        lastUpload = nil
        uploadRetryAfter = nil
    }

    var isUploadInFlightForTesting: Bool { uploadTask != nil }

    /// 等待進行中的上傳（含其結束時立即排出的下一筆）全部完成
    func waitForUploadsForTesting() async {
        while let t = uploadTask {
            await t.value
            if uploadTask == t { break }  // 被取消的 task 不會清除自己，避免死迴圈
        }
    }
}
#endif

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
