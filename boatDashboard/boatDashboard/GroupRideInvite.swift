import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - 約騎邀請：分享文字 / 邀請 QR / Deep link 路由（純邏輯，可單元測試；不依賴 SwiftUI / UIKit）
//
// ── 分享 ─────────────────────────────────────────────────────────────────
// 分享內容為「單一字串」：文字摘要最後一行附落地頁 https 連結（GroupRideLink.landingURL）。
// 不採用 ShareLink(item: URL, message:) / UIActivityViewController([text, url])：多項目分享時
// 各 App 取捨不同（有的只收 URL 丟掉文字、有的只收文字丟掉 URL），LINE 等通訊 App 可能只留其一；
// 連結內嵌於文字中，任何接受文字的 App 都會同時拿到摘要與連結（LINE / Messages 會自動把網址轉為可點連結）。
//
// ── 邀請 QR ───────────────────────────────────────────────────────────────
// 內容 = 落地頁 https 連結（面對面掃碼：沒裝 App 的人用相機掃也能開網頁看團 / 報名）。
// 容錯等級 M（15%）：QR 顯示於螢幕、中央不疊 logo，不需要 Q / H 的額外冗餘；
// 約 70 字元的網址在 M 為 version 5（37×37 模組），比 Q 的 version 6（41×41）模組更大、遠距掃描更容易。
//
// ── Deep link ─────────────────────────────────────────────────────────────
// `bonkfree://ride/CODE`、`bonkfree://checkin/CODE/DEVICE`（及落地頁 https 連結，若系統交給 App）
// 一律先存入 GroupRideDeepLinkInbox（pending），再由 AppView 決定導頁；AppView 在 .groupRide route 期間的
// task 呼叫 GroupRideController.openPendingDeepLink 查團後設 selectedRide push 詳情。

// MARK: - 分享文字

enum GroupRideShareText {

    static let untitled = "未命名約騎"
    static let undecidedTime = "時間未定"

    /// 分享主旨（Mail 等支援 subject 的 App 使用）
    static func subject(for ride: GroupRide) -> String {
        "約騎邀請：\(title(ride))"
    }

    /// 分享文字摘要。欄位缺漏時整行省略（不出現空行、「nil」或多餘分隔符）。
    /// - Parameters:
    ///   - timeZone: 時間顯示所用時區（測試注入固定時區）
    ///   - now: 判斷是否需顯示年份（跨年才顯示）
    static func make(ride: GroupRide, timeZone: TimeZone = .current, now: Date = Date()) -> String {
        var lines: [String] = []
        lines.append("【約騎邀請】\(title(ride))")
        lines.append("時間：\(timeText(ride.startAt, timeZone: timeZone, now: now))")
        if let mp = singleLine(ride.meetingPoint) {
            lines.append("集合：\(mp)")
        }
        lines.append("強度：\(ride.intensity.displayName)")
        if let route = routeText(distanceMeters: ride.distanceMeters, ascentMeters: ride.ascentMeters) {
            lines.append("路線：\(route)")
        }
        // 團碼與連結同一正規化（小寫轉大寫）；不合法團碼整行省略（此時也不會有連結）
        if let code = GroupRideLink.linkCode(ride.code) {
            lines.append("團碼：\(code)")
        }
        if let url = GroupRideInvite.landingURL(for: ride) {
            lines.append("查看 / 報名：\(url.absoluteString)")
        }
        return lines.joined(separator: "\n")
    }

    static func title(_ ride: GroupRide) -> String {
        singleLine(ride.title) ?? untitled
    }

    /// 確定性時間格式（不依賴裝置語系 / DateFormatter 本地化資料）：
    /// 同年 `12月27日（週日）07:30`；跨年 `2027年1月2日（週六）07:30`；nil → 時間未定
    static func timeText(_ date: Date?, timeZone: TimeZone, now: Date) -> String {
        guard let date else { return undecidedTime }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: date)
        guard let year = c.year, let month = c.month, let day = c.day,
              let weekday = c.weekday, let hour = c.hour, let minute = c.minute else { return undecidedTime }
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let wd = names[((weekday - 1) % 7 + 7) % 7]
        let yearPrefix = year == cal.component(.year, from: now) ? "" : "\(year)年"
        return "\(yearPrefix)\(month)月\(day)日（週\(wd)）" + String(format: "%02d:%02d", hour, minute)
    }

    /// `62.3 km・爬升 850 m`；只有其一時只寫其一；兩者皆無回 nil（整行省略）
    static func routeText(distanceMeters: Double?, ascentMeters: Double?) -> String? {
        var parts: [String] = []
        if let d = distanceMeters, d.isFinite, d > 0 {
            parts.append(String(format: "%.1f km", d / 1000))
        }
        if let a = ascentMeters, a.isFinite, a >= 0 {
            // -0.0 通過 >= 0，但 %.0f 會輸出「-0」：正規化為 +0
            parts.append(String(format: "爬升 %.0f m", a == 0 ? 0 : a))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "・")
    }

    /// 單行化：換行 / 控制字元轉空白、連續空白合併、去頭尾；空字串回 nil
    static func singleLine(_ s: String?) -> String? {
        guard let s else { return nil }
        let breakers = CharacterSet.newlines.union(.controlCharacters)
        let scalars = s.unicodeScalars.map { (u: Unicode.Scalar) -> Unicode.Scalar in
            breakers.contains(u) ? " " : u
        }
        let mapped = String(String.UnicodeScalarView(scalars))
        let collapsed = mapped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}

// MARK: - 邀請連結 / QR

enum GroupRideInvite {
    /// 落地頁連結（分享與 QR 共用）。伺服器團碼若為小寫先轉大寫；不合法回 nil（畫面不顯示分享 / QR）。
    static func landingURL(for ride: GroupRide) -> URL? {
        guard let code = GroupRideLink.linkCode(ride.code) else { return nil }
        return GroupRideLink.landingURL(code: code)
    }

    /// QR 內容字串（= 落地頁連結）
    static func qrPayload(for ride: GroupRide) -> String? {
        landingURL(for: ride)?.absoluteString
    }
}

enum GroupRideQRCode {
    /// CIQRCodeGenerator inputCorrectionLevel（理由見檔頭）
    static let correctionLevel = "M"
    /// 容錯 M、byte mode、version 40 的容量上限；超過直接回 nil，不交給 CoreImage
    static let maxPayloadBytes = 2331
    static let maxScale = 64

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// 產生 QR CGImage（黑碼白底，含 CoreImage 預設的留白邊）。
    /// 以 nearest 取樣整數倍放大，模組邊緣不模糊；畫面顯示時再搭配 `.interpolation(.none)`。
    /// 空字串 / 超過容量 / scale 非 1…64 / CoreImage 失敗皆回 nil（不 crash）。
    static func makeCGImage(from payload: String, scale: Int = 10) -> CGImage? {
        let data = Data(payload.utf8)
        guard !data.isEmpty, data.count <= maxPayloadBytes, (1...maxScale).contains(scale) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = correctionLevel
        guard let output = filter.outputImage else { return nil }
        let s = CGFloat(scale)
        let scaled = output.samplingNearest().transformed(by: CGAffineTransform(scaleX: s, y: s))
        let extent = scaled.extent.integral
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        return context.createCGImage(scaled, from: extent)
    }

    static func makeCGImage(for ride: GroupRide, scale: Int = 10) -> CGImage? {
        guard let payload = GroupRideInvite.qrPayload(for: ride) else { return nil }
        return makeCGImage(from: payload, scale: scale)
    }
}

// MARK: - Deep link：路由決策

extension GroupRideLink {
    /// 連結指向的團碼（ride / checkin 皆有）
    var rideCode: String {
        switch self {
        case .ride(let code):        return code
        case .checkin(let code, _):  return code
        }
    }
}

/// AppView 收到 / 重新評估 pending deep link 時應採取的動作
enum GroupRideDeepLinkAction: Equatable {
    /// 非約騎連結或格式非法：忽略
    case ignore
    /// 暫不導頁、保留 pending（運動進行中 / 停在運動儀表板 / 啟動復原提示尚未處理）
    case wait
    /// 導到約騎頁；`switchToRoadCycling` = 需先把運動模式切到公路車
    case openGroupRide(switchToRoadCycling: Bool)
}

enum GroupRideDeepLinkRouter {
    /// 模式處理：約騎僅公路車模式提供（SportMode.supportsGroupRide），非公路車時先切模式再進約騎頁，
    /// 維持「.groupRide 只存在於公路車模式」的既有不變式（側選單 / resolvedAfterModeChange 皆以此為前提）。
    /// `isBusy`：運動進行中、停在任一運動儀表板（含待機 / 結算畫面）、或崩潰復原提示未處理 → `.wait`，
    /// 不切模式也不導頁（尊重運動中鎖定模式切換，且不打斷儀表板 / 結算 sheet）。
    static func action(for link: GroupRideLink?, currentMode: SportMode, isBusy: Bool) -> GroupRideDeepLinkAction {
        guard link != nil else { return .ignore }
        if isBusy { return .wait }
        return .openGroupRide(switchToRoadCycling: !currentMode.supportsGroupRide)
    }

    /// URL 版本（onOpenURL 入口）：以 GroupRideLink.parse 解析，非法 URL → `.ignore`
    static func action(for url: URL, currentMode: SportMode, isBusy: Bool) -> GroupRideDeepLinkAction {
        action(for: GroupRideLink.parse(url: url), currentMode: currentMode, isBusy: isBusy)
    }
}

/// AppView deep link 消費 task 的 `.task(id:)` key。
/// - token：收到新連結時遞增（消費不改 token，不會自我取消）
/// - isOnGroupRide：currentRoute == .groupRide；只在約騎 route 消費，切離 route 即取消（走 abandoned 收尾）
/// route 內 push / pop 詳情、切團都不改變 key，task 持續存活。
struct GroupRideDeepLinkConsumeKey: Hashable {
    let token: Int
    let isOnGroupRide: Bool
}

// MARK: - Deep link：開啟中斷 / 失敗後的處理決策

/// 消費 deep link（GroupRideController.openPendingDeepLink）後，查團未成功（失敗或 task 被取消）時應如何收尾。
/// 純邏輯：由控制器帶入狀態，確保錯誤至少在使用者「目前看得到」的那一頁呈現，並決定待點名去留。
enum GroupRideDeepLinkFailurePlan: Equatable {
    /// 已被新連結取代（token 已變）：不動待點名（可能屬於新連結）、不動畫面，交給新 task
    case superseded
    /// 同一連結但 task 被取消（離開約騎頁）：丟棄此團碼的待點名，避免殘留到下次誤觸
    case abandoned
    /// 查團失敗、停在約騎首頁：錯誤留在首頁 statusMessage
    case showOnHome
    /// 查團失敗、正在看別團詳情：先退回首頁，讓首頁錯誤 banner 呈現
    case popToHome
    /// 查團失敗、正在看的就是同一團（例如離線時掃同團點名 QR）：不踢出頁面，錯誤搬到詳情頁 detailMessage
    case showOnDetail

    /// - Parameters:
    ///   - cancelled: task 是否已取消
    ///   - tokenChanged: 開始處理後是否又收到新連結（deepLinkToken 改變）
    ///   - failedCode: 本次開啟失敗的團碼
    ///   - shownRideCode: 目前 push 中的詳情頁團碼（停在首頁為 nil）
    static func decide(cancelled: Bool, tokenChanged: Bool, failedCode: String, shownRideCode: String?) -> Self {
        // token 已變：即使 task 尚未被標記取消（取消在下一次畫面更新才發生），也視為被取代
        if tokenChanged { return .superseded }
        if cancelled { return .abandoned }
        guard let shown = shownRideCode else { return .showOnHome }
        return shown.uppercased() == failedCode.uppercased() ? .showOnDetail : .popToHome
    }

    /// 是否丟棄此團碼的待點名（被新連結取代時保留）
    var discardsCheckin: Bool { self != .superseded }
}

// MARK: - Deep link：pending 保存與消費（值型別，控制器包一層 @Published）

/// 點名 QR 掃描結果（階段 3 由詳情頁取出後執行點名）
struct GroupRidePendingCheckin: Equatable {
    var code: String
    var deviceId: String
}

struct GroupRideDeepLinkInbox: Equatable {
    /// 每收到一個連結遞增（即使內容相同）；消費不改變 token，供畫面 `.task(id:)` 觸發而不自我取消
    private(set) var token = 0
    /// 待開啟的連結（只保留最新一個）
    private(set) var pendingLink: GroupRideLink? = nil
    /// 待處理的點名（只保留最新一個；收到新的 ride 連結時清除）
    private(set) var pendingCheckin: GroupRidePendingCheckin? = nil

    mutating func receive(_ link: GroupRideLink) {
        token += 1
        pendingLink = link
        switch link {
        case .ride:
            pendingCheckin = nil
        case .checkin(let code, let deviceId):
            pendingCheckin = GroupRidePendingCheckin(code: code, deviceId: deviceId)
        }
    }

    /// 取出並清除待開啟連結（只會回傳一次）
    mutating func takeLink() -> GroupRideLink? {
        defer { pendingLink = nil }
        return pendingLink
    }

    mutating func discardLink() {
        pendingLink = nil
    }

    /// 取出並清除「屬於此團」的待點名；團碼不符回 nil 且不清除
    mutating func takeCheckin(rideCode: String) -> GroupRidePendingCheckin? {
        guard let p = pendingCheckin, p.code == rideCode.uppercased() else { return nil }
        pendingCheckin = nil
        return p
    }

    /// 查團失敗等情況：丟棄此團碼的待點名
    mutating func discardCheckin(code: String) {
        if pendingCheckin?.code == code.uppercased() { pendingCheckin = nil }
    }

    /// 使用者主動離開約騎 route：放棄待開啟連結與待點名（語意同查團取消 abandoned）。
    /// 不動 token：不觸發消費 task 重啟；之後收到的新連結照常遞增 token 並保存。
    /// 只由主動離開路徑呼叫；等待中 task 因取消而結束時不清除（取消可能來自新連結，新 pending 不可被舊 task 清掉）。
    mutating func clearPending() {
        pendingLink = nil
        pendingCheckin = nil
    }
}

// MARK: - 點名 QR（階段 2 只提示，不執行點名）

enum GroupRideCheckinNotice {
    /// 掃到點名 QR 後的詳情頁提示。本階段**不會**寫入點名，文字不可暗示已完成。
    static func banner(scanned: GroupRidePendingCheckin, isLeader: Bool, myDeviceId: String) -> GroupRideBanner {
        if !myDeviceId.isEmpty, scanned.deviceId.lowercased() == myDeviceId.lowercased() {
            return .info("這是你自己的點名 QR，需由團長掃描。點名功能即將開放，目前尚未點名。")
        }
        if isLeader {
            return .info("已掃描隊員的點名 QR。點名功能即將開放，本次尚未完成點名。")
        }
        return .warning("點名 QR 需由團長掃描。點名功能即將開放，目前尚未點名。")
    }
}
