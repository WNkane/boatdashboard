import Foundation
import Combine

// MARK: - 約騎模式控制器
//
// 身分：沿用隊友追蹤的 UserDefaults key（TeamTrackingController.deviceIdKey / nicknameKey），
// 同一支手機在隊友追蹤 / 教練模式 / 約騎是同一個 device_id。
// 伺服器：固定內建（TeamSupabaseConfig.builtIn），不讀使用者覆寫、不提供選擇。
//
// 生命週期：
// - 詳情輪詢（團資訊 + 名單）只在詳情頁顯示期間執行（由畫面 `.task` 呼叫 `pollDetail(rideId:)`，離開頁面 / App 進背景時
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

    /// 進入詳情頁：切團時清空舊名單（避免短暫顯示上一團名單）。
    /// 同一團重進（onAppear / 回前景重啟 task / deep link 同團）**保留現有 detailRide**：
    /// 畫面傳入的 `ride` 是 push 當下的快照（例如出發前的 open），覆寫會把已出發 / 追蹤車隊碼蓋回舊值；
    /// 同團最新狀態一律交給 refreshDetail（伺服器）或本機寫入（出發）更新。
    /// `now`：判斷保存的出發車隊碼是否仍可沿用（測試注入固定時間）。
    func openDetail(_ ride: GroupRide, now: Date = Date()) {
        // 進入 / 重進（含回到前景重啟 task）都遞增：先前發出的名單請求一律作廢，隨後 refreshDetail 會重新讀取
        signupsGeneration += 1
        guard detailRide?.id != ride.id else { return }
        rideGeneration += 1
        signups = []
        hasLoadedSignups = false
        signupsError = nil
        detailMessage = nil
        checkinConfirmation = nil
        resetSummaryState()
        // inFlightCheckins 不清空：寫入仍在進行，由 writeCheckin 結束時自行移除；overlay 以 rideId 過濾，不影響別團
        // 上次出發建隊成功、寫回失敗（App 重開後仍保留車隊碼）：直接呈現「重試出發」
        if ride.status == .open, let p = pendingDepart(rideId: ride.id), p.isUsable(now: now) {
            departState = .partialFailure(teamCode: p.teamCode,
                                          message: "上次出發未完成：追蹤車隊 \(p.teamCode) 已建立，尚未寫回約騎狀態")
        } else {
            departState = .idle
        }
        detailRide = ride
    }

    /// 離開詳情頁：只在仍是同一團時清除，避免 push 新團後舊頁的 onDisappear 清掉新狀態
    func closeDetail(_ rideId: String) {
        guard detailRide?.id == rideId else { return }
        signupsGeneration += 1
        rideGeneration += 1
        detailRide = nil
        signups = []
        hasLoadedSignups = false
        signupsError = nil
        detailMessage = nil
        checkinConfirmation = nil
        resetSummaryState()
        // inFlightCheckins 不清空（同 openDetail）
        if departState != .inProgress { departState = .idle }
    }

    /// 團資訊世代：切團 / 離開 / 本機寫入團狀態（出發）時遞增。
    /// refreshDetail 的團資訊回應世代不符即丟棄：出發前發出的輪詢晚到時不會把 departed 蓋回 open。
    private(set) var rideGeneration = 0

    /// 重新讀取團資訊（狀態可能已變更）與名單。
    /// 失敗不清掉既有 detailRide / signups，只更新 signupsError（團資訊錯誤優先於名單成功時的清除）。
    /// 成功、失敗、取消三條路徑都以同一組守衛（世代 + 目前詳情團）把關：
    /// 期間切團 / 離開再進同團 / 本機出發寫入（rideGeneration 遞增）→ 整個回應作廢，
    /// 不寫 detailRide、不讀名單、不寫 signupsError（避免晚到的失敗蓋掉新畫面的錯誤狀態）。
    func refreshDetail(rideId: String) async {
        guard let client, let current = detailRide, current.id == rideId else { return }
        let gen = rideGeneration
        func isStillCurrent() -> Bool { gen == rideGeneration && detailRide?.id == rideId }
        var rideError: String? = nil
        do {
            if let fresh = try await client.fetchRide(code: current.code),
               fresh.id == rideId, isStillCurrent() {
                detailRide = fresh
                insertOrReplaceIfPresent(fresh)
            }
        } catch {
            // 取消（離開頁面 / 輪詢 task 結束）：靜默結束，不寫任何錯誤
            if error is CancellationError || Task.isCancelled { return }
            guard isStillCurrent() else { return }
            rideError = GroupRideErrorText.message(for: error, action: "更新團資訊")
        }
        syncSummaryAvailability()
        guard !Task.isCancelled, isStillCurrent() else { return }
        await loadSignups(rideId: rideId)
        if let rideError, !Task.isCancelled, isStillCurrent() { signupsError = rideError }
    }

    /// 讀名單；失敗不清空既有名單，只更新 signupsError。
    /// 回應抵達時團或名單世代已變（切團 / 離開 / 本機剛報名或取消）即丟棄。
    func loadSignups(rideId: String) async {
        guard let client, detailRide?.id == rideId else { return }
        let gen = signupsGeneration
        do {
            let rows = try await client.fetchSignups(rideId: rideId)
            syncSummaryAvailability()
            guard gen == signupsGeneration, detailRide?.id == rideId else { return }
            // 進行中的點名 / 完騎寫入以樂觀值覆蓋（輪詢回應可能是寫入前的舊資料），見 GroupRideCheckinOverlay
            signups = GroupRideFinishOverlay.apply(
                GroupRideCheckinOverlay.apply(rows, inFlight: inFlightCheckins, rideId: rideId),
                inFlight: inFlightFinishMarks, rideId: rideId)
            hasLoadedSignups = true
            signupsError = nil
        } catch {
            guard gen == signupsGeneration, detailRide?.id == rideId else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "名單更新") { signupsError = msg }
        }
    }

    /// 詳情頁輪詢（每 10 秒）：由畫面 `.task` 呼叫，task 取消（離開頁面 / 進背景）即結束。
    /// 每輪走 refreshDetail（團資訊 + 名單）：隊友停在詳情頁時，團長出發後 10 秒內即看到「已出發」與「加入隊友追蹤」。
    /// 團資訊以 rideGeneration、名單以 signupsGeneration + 點名 overlay 防護，不與本機寫入打架。
    /// `startImmediately == false`：先等一個間隔（呼叫端剛做過 refreshDetail 時避免重複請求）。
    func pollDetail(rideId: String, startImmediately: Bool = true) async {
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
            await refreshDetail(rideId: rideId)
        }
    }

    func signUp(_ ride: GroupRide) async {
        guard let client, !isBusy else { return }
        // 出發後（departed）不可報名：canSignUp 只允許 open（UI 亦不顯示報名鈕）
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
        // 出發後（departed）不可取消報名：canCancelSignup 只允許 open（UI 亦不顯示取消鈕）
        guard GroupRidePolicy.canCancelSignup(status: ride.status, mySignup: mySignup, isLeader: isLeader(ride)) else {
            detailMessage = isLeader(ride) ? .info("團長不能取消自己的報名") : .warning("目前無法取消報名")
            return
        }
        commitNickname()
        isBusy = true
        defer { isBusy = false }
        do {
            let row = try await client.cancelSignup(rideId: ride.id, deviceId: deviceId, nickname: nickname)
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
    // 點名連結另存 pendingCheckin：只在 openPendingDeepLink **查團成功後**才取出處理（processPendingCheckin），
    // 詳情頁不自行消費（避免查團失敗 / 離線時提示與錯誤互相覆蓋）。
    // - 團長、對象在名單且未點名 → 設 checkinConfirmation，詳情頁顯示確認對話框，確認後才寫入
    //   （連結可被轉傳 / 冒名，不在背景直接點名；相機現場掃碼則直接寫入）。
    // - 非團長掃到他人點名連結 → 明確提示不可代他人點名；自己的點名連結 → 提示需由團長掃描。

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

    /// 取出屬於此團的待點名；團碼不符回 nil 且保留
    func takePendingCheckin(rideCode: String) -> GroupRidePendingCheckin? {
        deepLinkInbox.takeCheckin(rideCode: rideCode)
    }

    func discardPendingCheckin(code: String) {
        deepLinkInbox.discardCheckin(code: code)
    }

    /// 查團成功後處理同團待點名：以伺服器最新名單判斷（不依賴畫面是否已載入），決策見 GroupRideDeepLinkCheckinPlan。
    /// 呼叫前須已 openDetail(ride)（訊息寫在詳情頁）。
    func processPendingCheckin(for ride: GroupRide) async {
        guard let scanned = takePendingCheckin(rideCode: ride.code) else { return }
        guard let client, detailRide?.id == ride.id else { return }
        let rows: [RideSignup]
        do {
            rows = try await client.fetchSignups(rideId: ride.id)
        } catch {
            guard detailRide?.id == ride.id else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "讀取名單（點名未執行）") { detailMessage = .error(msg) }
            return
        }
        guard detailRide?.id == ride.id else { return }
        signupsGeneration += 1
        signups = GroupRideCheckinOverlay.apply(rows, inFlight: inFlightCheckins, rideId: ride.id)
        hasLoadedSignups = true
        signupsError = nil
        let current = detailRide ?? ride
        switch GroupRideDeepLinkCheckinPlan.decide(scanned: scanned, ride: current, isLeader: isLeader(current),
                                                   myDeviceId: deviceId, signups: signups) {
        case .confirm(let target):
            checkinConfirmation = GroupRideCheckinConfirmation(rideId: ride.id, signup: target)
        case .notice(let banner):
            detailMessage = banner
        }
    }

    // MARK: - Check-in（點名 / 取消點名）

    /// Deep link 點名確認（詳情頁 confirmationDialog 綁此值）
    @Published var checkinConfirmation: GroupRideCheckinConfirmation? = nil

    /// 進行中的點名寫入（key = GroupRideCheckinOverlay.key，value = 樂觀列）。
    /// 生命週期只由 writeCheckin 管理（開始時加入、結束時移除）；openDetail / closeDetail 不清空——
    /// 否則離開再進入同團時，進行中的寫入失去 overlay 保護，且同一人可被重複送出。
    @Published private(set) var inFlightCheckins: [String: RideSignup] = [:]
    /// 每筆寫入的序號（與 inFlightCheckins 同 key）：結束時只移除自己那筆，舊請求不會移除新請求的追蹤
    private var inFlightCheckinSerials: [String: Int] = [:]
    private var checkinSerial = 0

    func isCheckinInFlight(rideId: String, deviceId: String) -> Bool {
        inFlightCheckins[GroupRideCheckinOverlay.key(rideId: rideId, deviceId: deviceId)] != nil
    }

    var checkinSummary: GroupRideCheckinSummary { GroupRideCheckinSummary.make(signups: signups) }

    enum CheckinWriteResult: Equatable {
        case done
        /// 條件不成立且重讀確認伺服器已是目標狀態（已被點名 / 本來就未點名）：冪等成功
        case alreadyDone
        /// 條件不成立，重讀發現對象已不在 registered 名單（取消報名）：未寫入
        case notRegistered
        case notAllowed(String)
        case failed(String)
        /// 請求被取消（task 取消 / URLSession 取消）：已回復樂觀值，呼叫端不顯示錯誤
        case cancelled
    }

    private func finishCheckinWrite(key: String, serial: Int) {
        guard inFlightCheckinSerials[key] == serial else { return }
        inFlightCheckinSerials.removeValue(forKey: key)
        inFlightCheckins.removeValue(forKey: key)
    }

    /// 回復樂觀列（詳情頁仍是此團時）
    private func revertCheckin(ride: GroupRide, target: RideSignup) {
        guard detailRide?.id == ride.id else { return }
        signupsGeneration += 1
        signups = GroupRideRoster.replacing(target, in: signups)   // 回復，不假打勾
    }

    /// 點名寫入核心（樂觀更新 + 失敗回復）。權限檢查由呼叫端（toggle / 掃碼 / 確認）負責。
    private func writeCheckin(ride: GroupRide, target: RideSignup, checkingIn: Bool, now: Date) async -> CheckinWriteResult {
        guard let client else { return .failed("尚未設定伺服器") }
        let key = GroupRideCheckinOverlay.key(rideId: ride.id, deviceId: target.deviceId)
        guard inFlightCheckins[key] == nil else { return .notAllowed("點名處理中，請稍候") }
        checkinSerial += 1
        let serial = checkinSerial
        var optimistic = target
        optimistic.checkedInAt = checkingIn ? now : nil
        optimistic.checkedInByDeviceId = checkingIn ? deviceId : nil
        inFlightCheckins[key] = optimistic
        inFlightCheckinSerials[key] = serial
        if detailRide?.id == ride.id {
            signupsGeneration += 1   // 作廢寫入前已發出的輪詢
            signups = GroupRideRoster.replacing(optimistic, in: signups)
        }
        let action = checkingIn ? "點名" : "取消點名"
        let payload = checkingIn ? RideCheckinPayload.checkIn(by: deviceId, now: now) : RideCheckinPayload.undo(now: now)
        let row: RideSignup?
        do {
            // 以名單上的 device_id 原字串寫入（QR 內的大小寫可能不同，PostgREST eq 區分大小寫）
            row = try await client.setCheckin(rideId: ride.id, deviceId: target.deviceId, payload: payload)
        } catch {
            finishCheckinWrite(key: key, serial: serial)
            revertCheckin(ride: ride, target: target)
            guard let msg = GroupRideErrorText.message(for: error, action: action) else { return .cancelled }
            return .failed(msg)
        }
        finishCheckinWrite(key: key, serial: serial)
        if let row {
            if detailRide?.id == ride.id {
                signupsGeneration += 1
                signups = GroupRideRoster.replacing(row, in: signups)
            }
            return .done
        }

        // 空列：條件（checked_in_at is null / not null）不成立，或該列已非 registered（取消報名）。
        // 先回復原列，再重讀伺服器名單判定實際原因；不可一律當成冪等成功。
        revertCheckin(ride: ride, target: target)
        let rows: [RideSignup]
        do {
            rows = try await client.fetchSignups(rideId: ride.id)
        } catch {
            guard let msg = GroupRideErrorText.message(for: error, action: "確認\(action)結果") else { return .cancelled }
            return .failed(msg)
        }
        if detailRide?.id == ride.id {
            signupsGeneration += 1
            signups = GroupRideCheckinOverlay.apply(rows, inFlight: inFlightCheckins, rideId: ride.id)
            hasLoadedSignups = true
            signupsError = nil
        }
        guard let fresh = GroupRideScanDecision.registeredSignup(deviceId: target.deviceId, in: rows) else {
            return .notRegistered
        }
        guard fresh.isCheckedIn == checkingIn else {
            return .failed("\(action)未完成：伺服器狀態未變更，請再試一次")
        }
        return .alreadyDone
    }

    private static let notRegisteredAfterWrite = GroupRideBanner.warning("此人已不在報名名單（未報名或已取消報名），點名未寫入")

    /// 團長手動切換已到 / 未到（隊友不可打勾別人：policy 只允許團長）
    func toggleCheckin(_ ride: GroupRide, deviceId target: String, now: Date = Date()) async {
        let r = (detailRide?.id == ride.id ? detailRide : nil) ?? ride
        guard GroupRidePolicy.canCheckIn(status: r.status, isLeader: isLeader(r)) else {
            detailMessage = isLeader(r) ? .warning("此團\(r.status.displayName)，無法點名") : .warning("只有團長可以為隊員點名")
            return
        }
        guard let current = GroupRideScanDecision.registeredSignup(deviceId: target, in: signups) else {
            detailMessage = .warning("此人已不在報名名單，無法點名")
            return
        }
        let checkingIn = !current.isCheckedIn
        let name = GroupRideScanDecision.displayName(current.nickname)
        switch await writeCheckin(ride: r, target: current, checkingIn: checkingIn, now: now) {
        case .done:
            detailMessage = .success(checkingIn ? "已為「\(name)」點名" : "已取消「\(name)」的點名")
        case .alreadyDone:
            detailMessage = .info(checkingIn ? "「\(name)」已由他人點名（未覆寫原點名時間）" : "「\(name)」本來就未點名")
        case .notRegistered:
            detailMessage = Self.notRegisteredAfterWrite
        case .notAllowed(let m):
            detailMessage = .info(m)
        case .failed(let m):
            detailMessage = .error(m)
        case .cancelled:
            break   // 已回復樂觀值；取消不顯示錯誤
        }
    }

    /// Deep link 點名確認後執行（團長）
    func confirmCheckin(_ confirmation: GroupRideCheckinConfirmation, now: Date = Date()) async {
        checkinConfirmation = nil
        guard let r = detailRide, r.id == confirmation.rideId else { return }
        guard GroupRidePolicy.canCheckIn(status: r.status, isLeader: isLeader(r)) else {
            detailMessage = .warning("此團\(r.status.displayName)或你不是團長，無法點名")
            return
        }
        guard let current = GroupRideScanDecision.registeredSignup(deviceId: confirmation.signup.deviceId, in: signups) else {
            detailMessage = GroupRideScanOutcome.notRegistered.banner
            return
        }
        let name = GroupRideScanDecision.displayName(current.nickname)
        if current.isCheckedIn {
            detailMessage = GroupRideScanOutcome.alreadyCheckedIn(nickname: current.nickname).banner
            return
        }
        switch await writeCheckin(ride: r, target: current, checkingIn: true, now: now) {
        case .done:                detailMessage = .success("已為「\(name)」點名")
        case .alreadyDone:         detailMessage = GroupRideScanOutcome.alreadyCheckedIn(nickname: current.nickname).banner
        case .notRegistered:       detailMessage = Self.notRegisteredAfterWrite
        case .notAllowed(let m):   detailMessage = .info(m)
        case .failed(let m):       detailMessage = .error(m)
        case .cancelled:           break
        }
    }

    /// 掃碼結果處理（團長掃個人 QR / 隊友掃團 QR）。回傳掃描畫面要顯示的回饋。
    /// 名單判定「未報名」時先重讀一次名單再決定（剛報名者可能尚未出現在 10 秒輪詢結果）。
    func handleScan(payload: String, ride: GroupRide, mode: GroupRideScanMode, now: Date = Date()) async -> GroupRideScanFeedback {
        var r = (detailRide?.id == ride.id ? detailRide : nil) ?? ride
        func decide() -> GroupRideScanOutcome {
            GroupRideScanDecision.decide(payload: payload, mode: mode, ride: r, isLeader: isLeader(r),
                                         myDeviceId: deviceId, signups: signups)
        }
        var outcome = decide()
        if outcome == .notRegistered || outcome == .needSignUp {
            await loadSignups(rideId: r.id)
            if let fresh = detailRide, fresh.id == r.id { r = fresh }
            outcome = decide()
        }
        switch outcome {
        case .checkIn(let target):
            let name = GroupRideScanDecision.displayName(target.nickname)
            switch await writeCheckin(ride: r, target: target, checkingIn: true, now: now) {
            case .done:
                let t = GroupRideCheckinFormat.timeText(now).map { " \($0)" } ?? ""
                return GroupRideScanFeedback(banner: .success("「\(name)」點名完成\(t)"))
            case .alreadyDone:
                return GroupRideScanFeedback(banner: GroupRideScanOutcome.alreadyCheckedIn(nickname: target.nickname).banner)
            case .notRegistered:
                return GroupRideScanFeedback(banner: GroupRideScanOutcome.notRegistered.banner)
            case .notAllowed(let m):
                return GroupRideScanFeedback(banner: .info(m))
            case .failed(let m):
                return GroupRideScanFeedback(banner: .error(m))
            case .cancelled:
                return Self.scanCancelledFeedback
            }
        case .selfCheckIn:
            return await selfCheckIn(r, now: now)
        case .alreadyCheckedIn(_) where mode == .selfCheckin:
            // 隊友自我點名：自己已點名即為完成狀態（掃描畫面顯示「完成」，後續掃描不再洗掉此卡）
            return GroupRideScanFeedback(banner: outcome.banner, finished: true)
        case .otherRide(let code):
            return GroupRideScanFeedback(banner: outcome.banner, otherRideCode: code)
        default:
            return GroupRideScanFeedback(banner: outcome.banner)
        }
    }

    /// 寫入被取消：不顯示錯誤，只提示未完成（掃描畫面仍可再掃）
    private static let scanCancelledFeedback = GroupRideScanFeedback(banner: .info("點名未完成，請再掃一次"))

    /// 隊友自我點名（checked_in_by = 自己）。只由 GroupRideScanDecision 回傳 .selfCheckIn 時觸發——
    /// 該決策已確認團狀態可點名、自己為 registered 且尚未點名，這裡只取出名單列寫入。
    private func selfCheckIn(_ ride: GroupRide, now: Date) async -> GroupRideScanFeedback {
        guard let me = GroupRideScanDecision.registeredSignup(deviceId: deviceId, in: signups) else {
            return GroupRideScanFeedback(banner: GroupRideScanOutcome.needSignUp.banner)
        }
        switch await writeCheckin(ride: ride, target: me, checkingIn: true, now: now) {
        case .done:
            if detailRide?.id == ride.id { detailMessage = .success("點名完成") }
            return GroupRideScanFeedback(banner: .success("點名完成！"), finished: true)
        case .alreadyDone:
            return GroupRideScanFeedback(banner: .info("你已點名（不重複寫入）"), finished: true)
        case .notRegistered:
            return GroupRideScanFeedback(banner: GroupRideScanOutcome.needSignUp.banner)
        case .notAllowed(let m):
            return GroupRideScanFeedback(banner: .info(m))
        case .failed(let m):
            return GroupRideScanFeedback(banner: .error(m))
        case .cancelled:
            return Self.scanCancelledFeedback
        }
    }

    /// 掃到別團 QR 後「前往該團」：走既有 deep link 消費流程（AppView 的 task 以 token 觸發查團 → push）
    func openOtherRide(code: String) {
        guard GroupRideCode.isValid(code) else { return }
        receiveDeepLink(.ride(code: code))
    }

    // MARK: - Depart（出發 → 建追蹤車隊 → 寫回團狀態）

    @Published private(set) var departState: GroupRideDepartState = .idle

    func pendingDepart(rideId: String) -> GroupRidePendingDepart? {
        guard let data = defaults.data(forKey: GroupRidePendingDepart.defaultsKey(rideId: rideId)) else { return nil }
        return try? JSONDecoder().decode(GroupRidePendingDepart.self, from: data)
    }

    private func savePendingDepart(_ p: GroupRidePendingDepart) {
        guard let data = try? JSONEncoder().encode(p) else { return }
        defaults.set(data, forKey: GroupRidePendingDepart.defaultsKey(rideId: p.rideId))
    }

    private func clearPendingDepart(rideId: String) {
        defaults.removeObject(forKey: GroupRidePendingDepart.defaultsKey(rideId: rideId))
    }

    func departPlan(for ride: GroupRide, now: Date = Date()) -> GroupRideDepartPlan {
        GroupRideDepartPlan.decide(ride: ride, isLeader: isLeader(ride), pending: pendingDepart(rideId: ride.id), now: now)
    }

    /// 團長出發。成功回傳追蹤車隊碼（呼叫端接著加入隊友追蹤）；失敗 / 不允許回 nil（departState / detailMessage 說明）。
    /// - 建隊：client.createTrackingTeam（約騎 client 的 base = 固定內建專案，與約騎同一伺服器），409 換碼重試上限 5 次。
    /// - 建隊成功即保存車隊碼（UserDefaults）；寫回失敗時保留，重試只做 PATCH，不重複建隊。
    /// - PATCH 帶 status=eq.open：已 departed 不會被重複出發；回傳空列時重讀團確認實際狀態。
    func depart(_ ride: GroupRide, now: Date = Date()) async -> String? {
        guard let client else { departState = .failed("尚未設定伺服器"); return nil }
        guard !isBusy, departState != .inProgress else { return nil }
        let current = (detailRide?.id == ride.id ? detailRide : nil) ?? ride
        let plan = departPlan(for: current, now: now)
        isBusy = true
        departState = .inProgress
        defer {
            isBusy = false
            if departState == .inProgress { departState = .idle }
        }

        let teamCode: String
        switch plan {
        case .notAllowed(let m):
            detailMessage = .warning(m)
            return nil
        case .alreadyDeparted:
            clearPendingDepart(rideId: current.id)
            detailMessage = .info("此團已出發，不可重複出發")
            return nil
        case .patchOnly(let code):
            teamCode = code
        case .createTeamThenPatch:
            guard let created = await createTrackingTeam(client: client, rideId: current.id, now: now) else { return nil }
            teamCode = created.code
            savePendingDepart(GroupRidePendingDepart(rideId: current.id, teamCode: created.code,
                                                     teamExpiresAt: created.expiresAt))
        }
        return await writeDeparture(client: client, ride: current, teamCode: teamCode, now: now)
    }

    private func createTrackingTeam(client: GroupRideSupabaseClient, rideId: String, now: Date) async -> (code: String, expiresAt: Date)? {
        try? await client.base.cleanupExpired()   // best-effort（同 TeamTrackingController.createTeam）
        let expires = GroupRideDepartRules.teamExpiresAt(now: now)
        var lastError: Error?
        for _ in 0..<GroupRideDepartRules.maxTeamCodeAttempts {
            if Task.isCancelled { return nil }
            do {
                let team = try await client.createTrackingTeam(code: TeamCode.generate(), expiresAt: expires)
                guard GroupRideDepartRules.isValidTrackingCode(team.code) else {
                    lastError = TeamSupabaseError.decode("車隊碼格式錯誤")
                    break
                }
                return (team.code, team.expiresAt ?? expires)
            } catch let e as TeamSupabaseError where e.isConflict {
                lastError = e
                continue   // 代碼撞號，換一組
            } catch is CancellationError {
                return nil
            } catch {
                lastError = error
                break
            }
        }
        let reason = lastError.flatMap { GroupRideErrorText.message(for: $0, action: "建立追蹤車隊") }
            ?? "建立追蹤車隊失敗：請再試一次"
        // 期間已切到別團：不把本團的失敗寫到別團畫面（departState 為單一值，屬於目前詳情團）
        if detailRide?.id == rideId { departState = .failed("\(reason)（尚未出發）") }
        return nil
    }

    /// PATCH 帶 departed_at = now（騎完摘要用）；欄位不存在時 client 降級只寫 status / 車隊碼，出發不因此失敗
    private func writeDeparture(client: GroupRideSupabaseClient, ride: GroupRide, teamCode: String, now: Date) async -> String? {
        defer { syncSummaryAvailability() }
        do {
            var fresh = try await client.updateRide(rideId: ride.id, patch: .depart(teamCode: teamCode, departedAt: now),
                                                    expectedStatus: .open)
            if fresh == nil {
                // 條件不成立（團已不是 open）：重讀確認——可能上次寫回其實成功、只是回應遺失
                fresh = try await client.fetchRide(code: ride.code)
                guard let f = fresh, f.status == .departed,
                      GroupRideDepartRules.isValidTrackingCode(f.trackingTeamCode) else {
                    clearPendingDepart(rideId: ride.id)
                    if let f = fresh { applyFreshRide(f) }
                    if detailRide?.id == ride.id {
                        departState = .failed("此團狀態已變更（\(fresh?.status.displayName ?? "查無此團")），未出發")
                    }
                    return nil
                }
            }
            guard var f = fresh else { return nil }
            if f.trackingTeamCode == nil { f.trackingTeamCode = teamCode }
            clearPendingDepart(rideId: ride.id)
            applyFreshRide(f)
            if detailRide?.id == ride.id { departState = .idle }   // 別團的 departState（例如重試出發）不清掉
            let code = f.trackingTeamCode ?? teamCode
            if detailRide?.id == ride.id { detailMessage = .success("已出發！追蹤車隊 \(code)") }
            return code
        } catch {
            var reason = GroupRideErrorText.message(for: error, action: "更新約騎狀態") ?? "更新約騎狀態被中斷"
            while reason.hasSuffix("。") { reason.removeLast() }
            // 期間已切到別團：不寫入（車隊碼已存 UserDefaults，回到原團時 openDetail 會還原「重試出發」）
            if detailRide?.id == ride.id {
                departState = .partialFailure(teamCode: teamCode,
                                              message: "追蹤車隊 \(teamCode) 已建立，但\(reason)。請按「重試出發」（不會重複建隊）")
            }
            return nil
        }
    }

    /// 不動 selectedRide：它綁 navigationDestination(item:)，換成新值會重建詳情頁；詳情頁以 detailRide 顯示最新狀態
    private func applyFreshRide(_ ride: GroupRide) {
        if detailRide?.id == ride.id {
            rideGeneration += 1   // 作廢寫入前已發出的團資訊輪詢
            detailRide = ride
        }
        insertOrReplaceIfPresent(ride)
    }

    /// 詳情頁「加入隊友追蹤」是否可用（團長出發後也可再按；其餘須已報名，不論是否已點名）
    func canJoinTracking(_ ride: GroupRide) -> Bool {
        if isLeader(ride), ride.status == .departed, GroupRideDepartRules.isValidTrackingCode(ride.trackingTeamCode) {
            return true
        }
        return GroupRidePolicy.canJoinTracking(ride: ride, mySignup: mySignup)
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
                // 已在此團詳情：不重 push。openDetail 同團不覆寫 detailRide，
                // 故先以剛查到的最新團資訊 applyFreshRide（同時作廢較舊的團資訊輪詢），
                // 再重新整理名單、處理點名（若有），避免以舊 detailRide（例如仍是 open）判斷
                openDetail(ride)
                applyFreshRide(ride)
                await refreshDetail(rideId: shown.id)
                await processPendingCheckin(for: detailRide ?? ride)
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
        // 先切到此團的詳情狀態再 push：詳情頁 onAppear 的 openDetail 為同一團，不會清掉點名確認 / 提示
        openDetail(ride)
        selectedRide = ride
        await processPendingCheckin(for: ride)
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

    // MARK: - 騎完摘要（結束約騎 / 完騎標記）
    //
    // 摘要頁以 sheet 疊在詳情頁上（詳情頁不 onDisappear，detailRide 與團資訊輪詢持續）。
    // 摘要名單（含已取消報名）另以 summarySignups 保存，由摘要頁 `.task` 呼叫 pollSummary 每 10 秒更新；
    // 完騎標記採樂觀更新：寫入期間輪詢回應以樂觀值覆蓋（GroupRideFinishOverlay），失敗回復原列，
    // 並以 summaryGeneration 丟棄寫入前已發出的名單回應（規則同點名）。

    /// 摘要欄位是否可用：任一資料表確認缺欄位 → false；尚未得知 → nil（畫面只在 false 時顯示提示）
    @Published private(set) var summaryFieldsAvailable: Bool? = nil
    @Published private(set) var summarySignups: [RideSignup] = []
    @Published private(set) var hasLoadedSummary = false
    @Published private(set) var summaryError: String? = nil
    /// 摘要頁操作提示（標記完騎結果）
    @Published var summaryMessage: GroupRideBanner? = nil
    @Published private(set) var isFinishingRide = false
    /// 進行中的完騎標記（key = GroupRideCheckinOverlay.key，value = 樂觀列）
    @Published private(set) var inFlightFinishMarks: [String: RideSignup] = [:]
    private var inFlightFinishSerials: [String: Int] = [:]
    private var finishMarkSerial = 0
    /// 摘要名單世代：切團 / 離開 / 本機完騎寫入時遞增；loadSummary 回應世代不符即丟棄
    private(set) var summaryGeneration = 0

    /// 由 client 的降級狀態同步（client 非 ObservableObject）
    func syncSummaryAvailability() {
        guard let client else { return }
        let rides = client.rideSummaryColumnsAvailable
        let signupsFlag = client.signupSummaryColumnsAvailable
        let value: Bool?
        if rides == false || signupsFlag == false {
            value = false
        } else if rides == true || signupsFlag == true {
            value = true
        } else {
            value = nil
        }
        if summaryFieldsAvailable != value { summaryFieldsAvailable = value }
    }

    private func resetSummaryState() {
        summaryGeneration += 1
        summarySignups = []
        hasLoadedSummary = false
        summaryError = nil
        summaryMessage = nil
    }

    /// 摘要名單尚未載入時以詳情名單（只含 registered）先行推算
    private var summaryRows: [RideSignup] { hasLoadedSummary ? summarySignups : signups }

    func summary(for ride: GroupRide, now: Date = Date()) -> GroupRideSummary {
        GroupRideSummary.make(ride: ride, signups: summaryRows, myDeviceId: deviceId, now: now)
    }

    func canFinishRide(_ ride: GroupRide) -> Bool {
        GroupRidePolicy.canFinishRide(status: ride.status, isLeader: isLeader(ride))
    }

    func canMarkFinished(_ ride: GroupRide, signup: RideSignup) -> Bool {
        GroupRidePolicy.canMarkFinished(status: ride.status, target: signup, actorDeviceId: deviceId,
                                        isLeader: isLeader(ride))
    }

    func isFinishMarkInFlight(rideId: String, deviceId: String) -> Bool {
        inFlightFinishMarks[GroupRideCheckinOverlay.key(rideId: rideId, deviceId: deviceId)] != nil
    }

    /// 讀摘要名單（含已取消）；失敗保留既有名單，只更新 summaryError
    func loadSummary(rideId: String) async {
        guard let client, detailRide?.id == rideId else { return }
        let gen = summaryGeneration
        do {
            let rows = try await client.fetchAllSignups(rideId: rideId)
            syncSummaryAvailability()
            guard gen == summaryGeneration, detailRide?.id == rideId else { return }
            summarySignups = GroupRideFinishOverlay.apply(rows, inFlight: inFlightFinishMarks, rideId: rideId)
            hasLoadedSummary = true
            summaryError = nil
        } catch {
            guard gen == summaryGeneration, detailRide?.id == rideId else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "讀取摘要名單") { summaryError = msg }
        }
    }

    /// 摘要頁輪詢（每 10 秒）：由摘要頁 `.task` 呼叫，sheet 關閉 / 進背景時 task 取消即結束
    func pollSummary(rideId: String) async {
        while !Task.isCancelled, detailRide?.id == rideId {
            await loadSummary(rideId: rideId)
            do {
                try await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    /// 團長結束約騎（確認對話框後呼叫）。PATCH 以 id + leader_device_id + status in (open, departed) 為條件；
    /// 回傳空列時重讀團確認實際狀態（可能已由另一台結束）。結果寫入 detailMessage。
    func finishRide(_ ride: GroupRide, now: Date = Date()) async {
        guard let client else { detailMessage = .error("尚未設定伺服器"); return }
        guard !isBusy else { return }
        let r = (detailRide?.id == ride.id ? detailRide : nil) ?? ride
        guard canFinishRide(r) else {
            detailMessage = isLeader(r) ? .warning("此團\(r.status.displayName)，無法結束約騎")
                                        : .warning("只有團長可以結束約騎")
            return
        }
        isBusy = true
        isFinishingRide = true
        defer {
            isBusy = false
            isFinishingRide = false
            syncSummaryAvailability()
        }
        do {
            if let f = try await client.finishRide(rideId: r.id, leaderDeviceId: r.leaderDeviceId, now: now) {
                clearPendingDepart(rideId: r.id)
                applyFreshRide(f)
                if detailRide?.id == r.id {
                    departState = .idle
                    detailMessage = .success("已結束約騎")
                }
                return
            }
            // 條件不成立：重讀確認（可能上次寫入已成功只是回應遺失，或已被取消）
            let fresh = try await client.fetchRide(code: r.code)
            if let f = fresh { applyFreshRide(f) }
            guard detailRide?.id == r.id else { return }
            if let f = fresh, f.status == .finished {
                clearPendingDepart(rideId: r.id)
                departState = .idle
                detailMessage = .info("此團已結束")
            } else {
                detailMessage = .warning("此團狀態已變更（\(fresh?.status.displayName ?? "查無此團")），未結束約騎")
            }
        } catch {
            guard detailRide?.id == r.id else { return }
            if let msg = GroupRideErrorText.message(for: error, action: "結束約騎") { detailMessage = .error(msg) }
        }
    }

    enum FinishMarkResult: Equatable {
        case done
        /// 對象已不在 registered 名單：未寫入
        case notRegistered
        /// 伺服器尚未建立摘要欄位：未寫入
        case fieldsUnavailable
        case notAllowed(String)
        case failed(String)
        /// 請求被取消：已回復樂觀值，不顯示錯誤
        case cancelled
    }

    /// 名單內套用單一列（摘要名單一律套用；詳情名單只在該裝置仍在名單時套用），並作廢寫入前發出的名單請求
    private func applyFinishRow(_ row: RideSignup, rideId: String) {
        guard detailRide?.id == rideId else { return }
        summaryGeneration += 1
        summarySignups = GroupRideRoster.replacing(row, in: summarySignups)
        if signups.contains(where: { $0.rideId == rideId && $0.deviceId.lowercased() == row.deviceId.lowercased() }) {
            signupsGeneration += 1
            signups = GroupRideRoster.replacing(row, in: signups)
        }
    }

    private func endFinishMark(key: String, serial: Int) {
        guard inFlightFinishSerials[key] == serial else { return }
        inFlightFinishSerials.removeValue(forKey: key)
        inFlightFinishMarks.removeValue(forKey: key)
    }

    /// 標記 / 取消完騎。隊友只能操作自己、團長可操作任何已報名者；團須為 departed / finished。
    /// 寫入前樂觀更新，失敗（含摘要欄位未啟用）回復原列，結果寫入 summaryMessage。
    @discardableResult
    func setFinished(_ ride: GroupRide, deviceId target: String, finished: Bool,
                     values: GroupRideFinishValues = GroupRideFinishValues(),
                     now: Date = Date()) async -> FinishMarkResult {
        let r = (detailRide?.id == ride.id ? detailRide : nil) ?? ride
        let found = GroupRideScanDecision.registeredSignup(deviceId: target,
                                                           in: summaryRows.filter { $0.rideId == r.id })
        guard let current = found, canMarkFinished(r, signup: current) else {
            let banner: GroupRideBanner
            if !GroupRidePolicy.statusAllowsFinishMark(r.status) {
                banner = .warning(r.status == .open ? "尚未出發，無法標記完騎" : "此團\(r.status.displayName)，無法標記完騎")
            } else if found == nil {
                banner = .warning("此人不在報名名單（未報名或已取消報名），無法標記完騎")
            } else {
                banner = .warning("只有團長可以為其他隊友標記完騎")
            }
            if detailRide?.id == ride.id { summaryMessage = banner }
            return .notAllowed(banner.text)
        }
        guard let client else { return .failed("尚未設定伺服器") }
        let key = GroupRideCheckinOverlay.key(rideId: r.id, deviceId: current.deviceId)
        guard inFlightFinishMarks[key] == nil else {
            let m = "完騎標記處理中，請稍候"
            if detailRide?.id == ride.id { summaryMessage = .info(m) }
            return .notAllowed(m)
        }
        let payload = finished ? RideFinishPayload.mark(by: deviceId, now: now, values: values)
                               : RideFinishPayload.undo(now: now)
        let optimistic = GroupRideFinishOverlay.optimistic(current, payload: payload)
        finishMarkSerial += 1
        let serial = finishMarkSerial
        inFlightFinishMarks[key] = optimistic
        inFlightFinishSerials[key] = serial
        applyFinishRow(optimistic, rideId: r.id)

        let action = finished ? "標記完騎" : "取消完騎"
        let name = GroupRideScanDecision.displayName(current.nickname)
        let row: RideSignup?
        do {
            // 以名單上的 device_id 原字串寫入（PostgREST eq 區分大小寫）
            row = try await client.setFinish(rideId: r.id, deviceId: current.deviceId, payload: payload)
        } catch is GroupRideSummaryFieldsUnavailableError {
            endFinishMark(key: key, serial: serial)
            applyFinishRow(current, rideId: r.id)   // 回復，不假裝成功
            syncSummaryAvailability()
            if detailRide?.id == r.id { summaryMessage = .warning(GroupRideSummaryMessages.fieldsUnavailable) }
            return .fieldsUnavailable
        } catch {
            endFinishMark(key: key, serial: serial)
            applyFinishRow(current, rideId: r.id)
            guard let msg = GroupRideErrorText.message(for: error, action: action) else { return .cancelled }
            if detailRide?.id == r.id { summaryMessage = .error(msg) }
            return .failed(msg)
        }
        endFinishMark(key: key, serial: serial)
        syncSummaryAvailability()
        if let row {
            applyFinishRow(row, rideId: r.id)
            if detailRide?.id == r.id {
                summaryMessage = .success(finished ? "已標記「\(name)」完騎" : "已取消「\(name)」的完騎標記")
            }
            return .done
        }

        // 空列：對象已非 registered，或伺服器規則拒絕（RLS 不回錯誤、只回空列）。先回復，再重讀判定原因。
        applyFinishRow(current, rideId: r.id)
        let gen = summaryGeneration
        let rows: [RideSignup]
        do {
            rows = try await client.fetchAllSignups(rideId: r.id)
        } catch {
            guard let msg = GroupRideErrorText.message(for: error, action: "確認\(action)結果") else { return .cancelled }
            if detailRide?.id == r.id { summaryMessage = .error(msg) }
            return .failed(msg)
        }
        // 重讀期間名單已被新寫入 / 輪詢 / 換團改動 → 不以這份較舊回應覆寫
        if gen == summaryGeneration, detailRide?.id == r.id {
            summaryGeneration += 1
            summarySignups = GroupRideFinishOverlay.apply(rows, inFlight: inFlightFinishMarks, rideId: r.id)
            hasLoadedSummary = true
            summaryError = nil
        }
        guard GroupRideScanDecision.registeredSignup(deviceId: current.deviceId, in: rows) != nil else {
            if detailRide?.id == r.id { summaryMessage = .warning("「\(name)」已不在報名名單，完騎標記未寫入") }
            return .notRegistered
        }
        let m = "\(action)未完成：伺服器未接受此變更（團狀態可能已變更），請重新整理後再試"
        if detailRide?.id == r.id { summaryMessage = .error(m) }
        return .failed(m)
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
