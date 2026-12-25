import Foundation
import Combine

// MARK: - 約騎模式控制器
//
// 身分：沿用隊友追蹤的 UserDefaults key（TeamTrackingController.deviceIdKey / nicknameKey），
// 同一支手機在隊友追蹤 / 教練模式 / 約騎是同一個 device_id。
// 伺服器：固定內建（TeamSupabaseConfig.builtIn），不讀使用者覆寫、不提供選擇。
//
// 生命週期：
// - 名單輪詢只在詳情頁顯示期間執行（由畫面 `.task` 呼叫 `pollSignups(rideId:)`，離開頁面 / App 進背景時
//   SwiftUI 取消該 task → 迴圈結束），控制器本身不持有背景 Timer。
// - 競態：詳情頁以 `detailRide` 標記目前顯示的團；回應抵達時若已切到別團則丟棄，不蓋掉新畫面。
//   名單另以 `signupsGeneration` 防護：openDetail / closeDetail / 本機報名或取消寫入時遞增，
//   較早發出的名單請求（輪詢）晚到時丟棄，不蓋掉剛報名 / 取消的結果。
//   清單載入以 `listGeneration` 丟棄過期回應。
// - 提示訊息為 GroupRideBanner（文字 + 語意 tone），畫面依 tone 配色。
// - 所有錯誤經 GroupRideErrorText 轉為中文訊息（含資料表未建立的友善訊息）；CancellationError 靜默。

@MainActor
final class GroupRideController: ObservableObject {

    enum ListState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    // MARK: Published state

    @Published var nickname: String
    let deviceId: String

    @Published private(set) var myRides: [GroupRide] = []
    @Published private(set) var listState: ListState = .idle
    /// 操作類（查團 / 開團 / 報名 / 取消）進行中：防重入
    @Published private(set) var isBusy = false
    /// 一般提示（成功 / 失敗）
    @Published var statusMessage: GroupRideBanner? = nil

    /// 詳情頁目前顯示的團與名單
    @Published private(set) var detailRide: GroupRide? = nil
    @Published private(set) var signups: [RideSignup] = []
    @Published private(set) var hasLoadedSignups = false
    /// 名單載入 / 輪詢錯誤（保留既有名單，只更新此提示）
    @Published private(set) var signupsError: String? = nil
    /// 詳情頁操作錯誤 / 提示
    @Published var detailMessage: GroupRideBanner? = nil

    /// Deep link 待處理狀態（bonkfree://ride / checkin）。App 層長期持有，冷啟動時於畫面就緒前先保存。
    @Published private(set) var deepLinkInbox = GroupRideDeepLinkInbox()

    /// 約騎首頁 NavigationStack 目前 push 的詳情（nil = 停在約騎首頁）。
    /// 由控制器（App 層）持有而非 GroupRideView @State：deep link 消費 task 掛在 AppView，
    /// 詳情頁蓋住首頁（首頁 onDisappear）時仍需讀寫此值。離開 .groupRide route 時由 AppView 清空。
    @Published var selectedRide: GroupRide? = nil
    /// 開團表單忙碌中（sheet 開著，或剛建團待 sheet onDismiss push 詳情）：由 GroupRideView 同步。
    /// deep link 消費等此旗標放下才開啟，不在表單底下推詳情、不與 onDismiss 的 push 搶 selectedRide。
    @Published var isCreateSheetActive = false

    static let maxCodeAttempts = 5
    static let pollInterval: TimeInterval = 10

    private let defaults: UserDefaults
    private let client: GroupRideSupabaseClient?
    private var listGeneration = 0
    /// 名單世代：openDetail / closeDetail / 本機寫入時遞增；loadSignups 回應世代不符即丟棄
    private(set) var signupsGeneration = 0

    /// 實際連線的伺服器（診斷 / 測試用；App 端固定為內建伺服器）
    var serverURL: URL? { client?.base.config.url }

    /// App 使用：固定內建伺服器（TeamSupabaseConfig.builtIn），不讀使用者覆寫
    convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, client: GroupRideSupabaseClient.builtIn())
    }

    /// 單元測試注入 stub session 的 client 用；App 端一律走上方 convenience init
    init(defaults: UserDefaults, client: GroupRideSupabaseClient?) {
        self.defaults = defaults
        let id: String
        if let saved = defaults.string(forKey: TeamTrackingController.deviceIdKey), !saved.isEmpty {
            id = saved
        } else {
            // 與 TeamTrackingController 相同規則：第一次使用時產生並寫入同一 key
            id = UUID().uuidString
            defaults.set(id, forKey: TeamTrackingController.deviceIdKey)
        }
        deviceId = id
        nickname = TeamNickname.sanitize(defaults.string(forKey: TeamTrackingController.nicknameKey) ?? "",
                                         deviceId: id)
        self.client = client
    }

    var isConfigured: Bool { client != nil }

    // MARK: - Nickname

    /// 清洗後寫回 team_nickname（與隊友追蹤 / 教練模式共用）。已送出的報名列暱稱不回溯更新，下次報名時帶新暱稱。
    func commitNickname() {
        nickname = TeamNickname.sanitize(nickname, deviceId: deviceId)
        defaults.set(nickname, forKey: TeamTrackingController.nicknameKey)
    }

    // MARK: - My rides

    func loadMyRides() async {
        guard let client else {
            listState = .failed("尚未設定伺服器")
            return
        }
        listGeneration += 1
        let gen = listGeneration
        if myRides.isEmpty { listState = .loading }
        do {
            let rides = try await client.fetchMyRides(deviceId: deviceId)
            guard gen == listGeneration else { return }
            myRides = rides
            listState = .loaded
        } catch {
            guard gen == listGeneration else { return }
            guard let msg = GroupRideErrorText.message(for: error, action: "載入我的約騎") else {
                // 取消：還原為可重試狀態，不顯示錯誤
                if listState == .loading { listState = .idle }
                return
            }
            // 已有清單時保留清單，只顯示錯誤
            listState = .failed(msg)
        }
    }

    // MARK: - Lookup by code

    /// 輸入團碼查團：正規化 + 驗證 → 查詢。成功回傳團（由畫面 push 詳情），失敗寫入 statusMessage。
    func findRide(code raw: String) async -> GroupRide? {
        let code = GroupRideCode.normalized(raw)
        guard GroupRideCode.isValid(code) else {
            statusMessage = .warning("團碼為 6 碼英數字（不含 I、L、O、0、1）")
            return nil
        }
        guard let client else { statusMessage = .error("尚未設定伺服器"); return nil }
        guard !isBusy else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            guard let ride = try await client.fetchRide(code: code) else {
                statusMessage = .warning("找不到團碼 \(code)（可能輸入錯誤或已過期）")
                return nil
            }
            statusMessage = nil
            return ride
        } catch {
            if let msg = GroupRideErrorText.message(for: error, action: "查詢團碼") { statusMessage = .error(msg) }
            return nil
        }
    }

    // MARK: - Create

    struct CreateOutcome {
        var ride: GroupRide
        /// 團長自動報名是否成功；false 時團已建立，需在詳情頁重試報名
        var leaderSignedUp: Bool
    }

    /// 開團：驗證 → 產生團碼 → 建團（409 換碼重試，上限 5 次）→ 團長自動報名。
    /// 驗證錯誤回傳於 `issues`（逐項提示）；建團失敗回傳 nil 並寫 statusMessage。
    /// 自動報名失敗：團已建立，回傳 leaderSignedUp=false，不假裝全成功。
    func createRide(_ draft: GroupRideDraft, now: Date = Date()) async -> (outcome: CreateOutcome?, issues: [GroupRideFormIssue], error: String?) {
        let issues = GroupRideValidation.validate(draft, now: now)
        guard issues.isEmpty else { return (nil, issues, nil) }
        guard let client else { return (nil, [], "尚未設定伺服器") }
        guard !isBusy else { return (nil, [], nil) }
        commitNickname()
        isBusy = true
        defer { isBusy = false }

        var created: GroupRide?
        var lastError: Error?
        for _ in 0..<Self.maxCodeAttempts {
            if Task.isCancelled { return (nil, [], nil) }
            let payload = GroupRideValidation.makePayload(draft, code: GroupRideCode.generate(),
                                                          leaderDeviceId: deviceId, leaderNickname: nickname)
            do {
                created = try await client.createRide(payload)
                break
            } catch let e as TeamSupabaseError where e.isConflict {
                lastError = e
                continue
            } catch is CancellationError {
                return (nil, [], nil)
            } catch {
                lastError = error
                break
            }
        }
        guard var ride = created else {
            let msg = lastError.flatMap { GroupRideErrorText.message(for: $0, action: "開團") } ?? "開團失敗：請再試一次"
            return (nil, [], msg)
        }
        // 伺服器若未回傳團長欄位（例如欄位權限），以本機送出的值補齊，確保團長判定正確
        if ride.leaderDeviceId.isEmpty { ride.leaderDeviceId = deviceId }
        if ride.leaderNickname == nil { ride.leaderNickname = nickname }
        insertOrReplace(ride)
        // 先切到新團的詳情狀態：畫面隨後 push 詳情頁時 openDetail 為同一團，不會清掉下方的自動報名結果提示
        openDetail(ride)

        do {
            let row = try await client.signUp(rideId: ride.id, deviceId: deviceId, nickname: nickname)
            if let row, detailRide?.id == ride.id {
                signupsGeneration += 1
                signups = GroupRideRoster.replacing(row, in: signups)
            }
            detailMessage = nil
            statusMessage = .success("已開團，團碼 \(ride.code)")
            return (CreateOutcome(ride: ride, leaderSignedUp: true), [], nil)
        } catch {
            var reason = GroupRideErrorText.message(for: error, action: "團長自動報名") ?? "團長自動報名被中斷"
            // 資料表未建立等訊息本身以「。」結尾，避免組句後出現「。。」
            while reason.hasSuffix("。") { reason.removeLast() }
            detailMessage = .warning("團已建立（團碼 \(ride.code)），但\(reason)。請按「報名」重試。")
            statusMessage = .warning("已開團，團碼 \(ride.code)（團長尚未完成報名）")
            return (CreateOutcome(ride: ride, leaderSignedUp: false), [], nil)
        }
    }

    // MARK: - Detail / signups

    func isLeader(_ ride: GroupRide) -> Bool {
        GroupRidePolicy.isLeader(ride: ride, deviceId: deviceId)
    }

    var mySignup: RideSignup? {
        GroupRidePolicy.mySignup(in: signups, deviceId: deviceId)
    }

    func signupAction(for ride: GroupRide) -> GroupRideSignupAction {
        GroupRidePolicy.signupAction(status: ride.status, mySignup: mySignup, isLeader: isLeader(ride))
    }

    func rosterRows(for ride: GroupRide) -> [GroupRideRosterRow] {
        GroupRideRoster.rows(signups: signups, leaderDeviceId: ride.leaderDeviceId, myDeviceId: deviceId)
    }

    /// 進入詳情頁：切團時清空舊名單（避免短暫顯示上一團名單）
    func openDetail(_ ride: GroupRide) {
        // 進入 / 重進（含回到前景重啟 task）都遞增：先前發出的名單請求一律作廢，隨後 refreshDetail 會重新讀取
        signupsGeneration += 1
        if detailRide?.id != ride.id {
            signups = []
            hasLoadedSignups = false
            signupsError = nil
            detailMessage = nil
        }
        detailRide = ride
    }

    /// 離開詳情頁：只在仍是同一團時清除，避免 push 新團後舊頁的 onDisappear 清掉新狀態
    func closeDetail(_ rideId: String) {
        guard detailRide?.id == rideId else { return }
        signupsGeneration += 1
        detailRide = nil
        signups = []
        hasLoadedSignups = false
        signupsError = nil
        detailMessage = nil
    }

    /// 重新讀取團資訊（狀態可能已變更）與名單
    func refreshDetail(rideId: String) async {
        guard let client, let current = detailRide, current.id == rideId else { return }
        do {
            if let fresh = try await client.fetchRide(code: current.code) {
                guard detailRide?.id == rideId else { return }
                detailRide = fresh
                insertOrReplaceIfPresent(fresh)
            }
        } catch {
            guard detailRide?.id == rideId else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "更新團資訊") { signupsError = msg }
        }
        await loadSignups(rideId: rideId)
    }

    /// 讀名單；失敗不清空既有名單，只更新 signupsError。
    /// 回應抵達時團或名單世代已變（切團 / 離開 / 本機剛報名或取消）即丟棄。
    func loadSignups(rideId: String) async {
        guard let client, detailRide?.id == rideId else { return }
        let gen = signupsGeneration
        do {
            let rows = try await client.fetchSignups(rideId: rideId)
            guard gen == signupsGeneration, detailRide?.id == rideId else { return }
            signups = rows
            hasLoadedSignups = true
            signupsError = nil
        } catch {
            guard gen == signupsGeneration, detailRide?.id == rideId else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "名單更新") { signupsError = msg }
        }
    }

    /// 詳情頁輪詢（每 10 秒）：由畫面 `.task` 呼叫，task 取消（離開頁面 / 進背景）即結束。
    /// `startImmediately == false`：先等一個間隔（呼叫端剛做過 refreshDetail 時避免重複請求）。
    func pollSignups(rideId: String, startImmediately: Bool = true) async {
        var first = startImmediately
        while !Task.isCancelled, detailRide?.id == rideId {
            if !first {
                do {
                    try await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled, detailRide?.id == rideId else { return }
            }
            first = false
            await loadSignups(rideId: rideId)
        }
    }

    func signUp(_ ride: GroupRide) async {
        guard let client, !isBusy else { return }
        guard GroupRidePolicy.canSignUp(status: ride.status, mySignup: mySignup) else {
            detailMessage = .warning("此團目前無法報名（\(ride.status.displayName)）")
            return
        }
        commitNickname()
        isBusy = true
        defer { isBusy = false }
        do {
            let row = try await client.signUp(rideId: ride.id, deviceId: deviceId, nickname: nickname)
            // 「我的約騎」清單與詳情頁無關：即使已離開詳情頁（返回首頁）也要反映報名結果
            insertOrReplace(ride)
            guard detailRide?.id == ride.id else { return }
            // 本機寫入：作廢進行中的輪詢，避免晚到的舊名單蓋掉剛報名的結果
            signupsGeneration += 1
            if let row { signups = GroupRideRoster.replacing(row, in: signups) }
            detailMessage = .success("已報名「\(ride.title)」")
            await loadSignups(rideId: ride.id)
        } catch {
            guard detailRide?.id == ride.id else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "報名") { detailMessage = .error(msg) }
        }
    }

    func cancelSignup(_ ride: GroupRide) async {
        guard let client, !isBusy else { return }
        guard GroupRidePolicy.canCancelSignup(status: ride.status, mySignup: mySignup, isLeader: isLeader(ride)) else {
            detailMessage = isLeader(ride) ? .info("團長不能取消自己的報名") : .warning("目前無法取消報名")
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let row = try await client.cancelSignup(rideId: ride.id, deviceId: deviceId)
            // 非團長取消後，此團不再屬於「我的約騎」（不論是否仍停在詳情頁）
            if !isLeader(ride) { myRides.removeAll { $0.id == ride.id } }
            guard detailRide?.id == ride.id else { return }
            signupsGeneration += 1
            if let row { signups = GroupRideRoster.replacing(row, in: signups) }
            detailMessage = .success("已取消報名")
            await loadSignups(rideId: ride.id)
        } catch {
            guard detailRide?.id == ride.id else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "取消報名") { detailMessage = .error(msg) }
        }
    }

    // MARK: - Deep link（pending 保存 / 消費）
    //
    // 流程：AppView.onOpenURL → receiveDeepLink（保存）→ AppView 依 GroupRideDeepLinkRouter 決定切模式 / 導到 .groupRide
    // → AppView `.task(id: (deepLinkToken, 是否在 .groupRide))` → openPendingDeepLink → takePendingDeepLink（只取一次）
    // → findRide → 設 selectedRide（GroupRideView 的 navigationDestination 綁此值 push 詳情）。
    // 消費 task 掛在 AppView（不掛約騎首頁 / 詳情頁）：route 內 push / pop 詳情、切團都不會取消；
    // 只有切離 .groupRide route 或收到新連結（token 變）才取消。
    // 點名連結另存 pendingCheckin，由詳情頁取出：
    // - 階段 2：showPendingCheckinNotice(for:) 只顯示「點名即將開放」提示，不寫入。
    // - 階段 3：詳情頁改呼叫 takePendingCheckin(rideCode:) 取得 (code, deviceId)，團長身分時執行點名。

    var deepLinkToken: Int { deepLinkInbox.token }
    var pendingDeepLink: GroupRideLink? { deepLinkInbox.pendingLink }
    var pendingCheckin: GroupRidePendingCheckin? { deepLinkInbox.pendingCheckin }

    func receiveDeepLink(_ link: GroupRideLink) {
        deepLinkInbox.receive(link)
    }

    /// 取出並清除待開啟連結（同一連結只會被消費一次）
    func takePendingDeepLink() -> GroupRideLink? {
        deepLinkInbox.takeLink()
    }

    func discardPendingDeepLink() {
        deepLinkInbox.discardLink()
    }

    /// （階段 3 入口）取出屬於此團的待點名；團碼不符回 nil 且保留
    func takePendingCheckin(rideCode: String) -> GroupRidePendingCheckin? {
        deepLinkInbox.takeCheckin(rideCode: rideCode)
    }

    func discardPendingCheckin(code: String) {
        deepLinkInbox.discardCheckin(code: code)
    }

    /// 階段 2 行為：詳情頁顯示此團時若有待點名，取出並顯示提示（不執行點名、不假裝已點名）
    // TODO(階段3)：目前詳情頁 onChange(pendingCheckin) 會在 openPendingDeepLink 查團前搶先消費同團待點名；
    // 離線掃同團點名 QR 時，提示先出現、隨後 findRide 失敗的錯誤（showOnDetail）再覆蓋 detailMessage。
    // 階段 3 實作真點名時，改為只在 openPendingDeepLink 查團成功後才取出待點名並執行，詳情頁不再自行消費。
    func showPendingCheckinNotice(for ride: GroupRide) {
        guard detailRide?.id == ride.id, let scanned = takePendingCheckin(rideCode: ride.code) else { return }
        detailMessage = GroupRideCheckinNotice.banner(scanned: scanned, isLeader: isLeader(ride), myDeviceId: deviceId)
    }

    /// 離開 .groupRide route：清掉 push 中的詳情與開團表單旗標（畫面已卸下，避免下次進入時殘留），
    /// 並放棄尚未開啟的連結 / 待點名——否則等待中（isBusy / 表單）切頁或切模式後，
    /// AppView 重評 pending 會把使用者強制導回約騎頁並切回公路車。
    /// 時序：本方法與 receiveDeepLink 皆在主執行緒序列執行；離開後才收到的新連結會重新保存並導頁，不受影響。
    /// 被取消的舊等待 task 只回傳 false、不寫回 pending，不會讓已清除的連結復活。
    func leaveGroupRideRoute() {
        selectedRide = nil
        isCreateSheetActive = false
        deepLinkInbox.clearPending()
    }

    /// pop / push 轉場與表單 dismiss 動畫的等待時間（測試可縮短）
    var deepLinkTransitionDelayNanos: UInt64 = 450_000_000
    /// 等待忙碌 / 表單結束的輪詢間隔（測試可縮短）
    var deepLinkPollNanos: UInt64 = 200_000_000

    /// 消費 pending deep link：查團 → 設 selectedRide push 詳情。由 AppView 在 .groupRide route 期間的 task 呼叫。
    /// 查不到 / 資料表未建立 / 網路錯誤由 findRide 寫入 statusMessage（約騎首頁頂端顯示），不會停在空白畫面；
    /// 同團詳情的失敗改寫 detailMessage（見 handleDeepLinkFailure）。
    func openPendingDeepLink() async {
        // 沒有待開啟連結（例如 route 進入時 / 已消費）：不進入等待迴圈
        guard pendingDeepLink != nil else { return }
        // 等其他操作與開團表單結束再取連結：
        // - isBusy：findRide 會因防重入直接返回，連結會被吃掉
        // - 開團表單忙碌（isCreateSheetActive）：不在表單底下推開詳情、不強制關表單（輸入保留），
        //   也不與 onDismiss 的 push 搶 selectedRide
        guard await waitUntilReadyForDeepLink() else { return }
        guard let link = takePendingDeepLink() else { return }
        let startToken = deepLinkToken
        let code = link.rideCode
        let opening = GroupRideBanner.info("正在開啟約騎 \(code)…")
        statusMessage = opening

        guard let ride = await findRide(code: code) else {
            handleDeepLinkFailure(code: code, startToken: startToken, opening: opening)
            return
        }
        guard !Task.isCancelled, deepLinkToken == startToken else {
            handleDeepLinkFailure(code: code, startToken: startToken, opening: opening)
            return
        }
        if let shown = selectedRide {
            if shown.id == ride.id {
                // 已在此團詳情：不重 push，直接顯示點名提示（若有）並重新整理
                showPendingCheckinNotice(for: shown)
                await refreshDetail(rideId: shown.id)
                return
            }
            // 正在看別團：先 pop 再 push，讓舊頁 onDisappear / 新頁 onAppear 依序執行。
            // 消費 task 掛在 AppView，selectedRide = nil 不會取消本 task。
            selectedRide = nil
            try? await Task.sleep(nanoseconds: deepLinkTransitionDelayNanos)
            guard !Task.isCancelled, deepLinkToken == startToken else {
                handleDeepLinkFailure(code: code, startToken: startToken, opening: opening)
                return
            }
        }
        selectedRide = ride
    }

    /// 等到可以開啟 deep link；task 被取消回 false（不清除 pending：若為新連結取代則保留新 pending，若為主動離開則由 leaveGroupRideRoute 清除）
    private func waitUntilReadyForDeepLink() async -> Bool {
        var waitedForSheet = false
        while true {
            if Task.isCancelled { return false }
            let sheetActive = isCreateSheetActive
            if sheetActive { waitedForSheet = true }
            if !isBusy && !sheetActive {
                guard waitedForSheet else { return true }
                // 表單剛關：等 dismiss 動畫結束再 push，避免兩段轉場互相干擾；之後重新檢查一次
                waitedForSheet = false
                try? await Task.sleep(nanoseconds: deepLinkTransitionDelayNanos)
                continue
            }
            try? await Task.sleep(nanoseconds: deepLinkPollNanos)
        }
    }

    /// 查團未成功（失敗 / 取消 / 被取代）的收尾：決策見 GroupRideDeepLinkFailurePlan
    private func handleDeepLinkFailure(code: String, startToken: Int, opening: GroupRideBanner) {
        let plan = GroupRideDeepLinkFailurePlan.decide(
            cancelled: Task.isCancelled,
            tokenChanged: deepLinkToken != startToken,
            failedCode: code,
            shownRideCode: selectedRide?.code)
        if plan.discardsCheckin { discardPendingCheckin(code: code) }

        switch plan {
        case .superseded, .abandoned:
            // 只清掉殘留的「正在開啟」；新連結的訊息由新 task 負責
            if statusMessage == opening { statusMessage = nil }
        case .showOnHome, .popToHome, .showOnDetail:
            // findRide 未寫入任何訊息（例如防重入直接返回 / 錯誤無對應文字）：不留下「正在開啟」假狀態
            let fallback = GroupRideBanner.warning("無法開啟約騎 \(code)，請稍後再試或手動輸入團碼")
            let written = statusMessage.flatMap { $0 == opening ? nil : $0 }
            let error = written ?? fallback
            if plan == .showOnDetail {
                // 同團詳情：錯誤搬到詳情頁（首頁不留，避免返回後看到過時錯誤）。
                // 會蓋掉同團點名提示，錯誤優先；點名本階段本就未執行。
                statusMessage = nil
                detailMessage = error
            } else {
                statusMessage = error
                // 正在看別團：退回首頁讓錯誤 banner 呈現（成功路徑不經過這裡，不會誤退同團頁）
                if plan == .popToHome { selectedRide = nil }
            }
        }
    }

    // MARK: - Private

    private func insertOrReplace(_ ride: GroupRide) {
        myRides.removeAll { $0.id == ride.id }
        myRides.append(ride)
        myRides.sort(by: GroupRideListMerge.order)
    }

    private func insertOrReplaceIfPresent(_ ride: GroupRide) {
        guard myRides.contains(where: { $0.id == ride.id }) else { return }
        insertOrReplace(ride)
    }
}
