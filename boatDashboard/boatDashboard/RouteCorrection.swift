import Foundation

// MARK: - Distance Source Kind

/// 本場主距離的來源標註（寫入紀錄 `DragonBoatActivity.distanceSourceRaw`）
enum DistanceSourceKind: String, Codable, Equatable {
    /// 全程以 GPS 距離管線計算（路線校正關閉、計畫無路線，或開啟但始終未鎖定路線）
    case gps
    /// 鎖定路線後以 GPX 投影距離為主，且未曾失鎖退回 GPS
    case routeCorrection
    /// 曾鎖定路線，期間至少一次偏離路線退回 GPS（或復原時無法還原路線狀態）
    case mixedFallback

    var displayName: String {
        switch self {
        case .gps:             return "GPS"
        case .routeCorrection: return "路線校正"
        case .mixedFallback:   return "混合（曾退回 GPS）"
        }
    }
}

// MARK: - Status (UI)

/// 路線校正對外狀態（供儀表板顯示）
enum RouteCorrectionStatus: Equatable {
    /// 本場未開啟路線校正（或未進行中）
    case off
    /// 已開啟，但選用的計畫沒有可用 GPX 路線：本場主距離走 GPS（行為同關閉）
    case unavailableNoRoute
    /// 尚未首次鎖定路線，主距離暫以 GPS 計算
    case searching
    /// 已鎖定路線，主距離跟投影走
    case locked
    /// 曾鎖定後偏離路線（確認失鎖），主距離退回 GPS，回到路線附近會自動重鎖
    case fallback
}

/// 仲裁器確認的切換事件（controller 用於播報與立即寫入 checkpoint）
enum RouteCorrectionEvent: Equatable {
    /// 首次鎖定路線（不播報：開跑時播報已多，畫面提示即可）
    case firstLocked
    /// 確認失鎖，主距離改用 GPS
    case unlocked
    /// 失鎖後重新鎖定路線
    case relocked
}

// MARK: - Config

/// 仲裁門檻（集中於此，避免散落在 controller）
struct RouteCorrectionConfig: Equatable {
    /// 失鎖 crossTrack 門檻：與投影引擎 `maxCrossTrackMeters`（80 m）一致，
    /// 引擎在此距離外才會進入 offRoute，仲裁器另外要求持續時間才確認
    var unlockCrossTrackMeters: Double = 80
    /// crossTrack > 80 m 持續 10 秒才確認失鎖：單筆 GPS 漂移（高樓、橋下）常在數秒內回來，
    /// 不應每次都讓主距離來源切換並播報
    var unlockSustainSec: Double = 10
    /// 大幅偏離（> 200 m）代表確實走在別條路上（繞路、跑錯路），3 秒即退回 GPS，減少投影凍結期
    var fastUnlockCrossTrackMeters: Double = 200
    var fastUnlockSustainSec: Double = 3
    /// 引擎 locked（引擎本身已要求 crossTrack ≤ 40 m）持續 5 秒才確認鎖定 / 重鎖：
    /// 避免路過交叉路口或起跑區擦邊時短暫命中就切換來源
    var lockSustainSec: Double = 5
    /// 持久化狀態的合理上限（公尺）；超過視為損毀
    var maxPlausibleMeters: Double = 1_000_000
}

// MARK: - Arbiter Input / Persisted State

struct RouteArbiterInput: Equatable {
    /// 定位時間（仲裁計時一律以定位時間為準，不用系統時間）
    var timestamp: Date
    /// 投影引擎本筆輸出模式；nil = 無投影來源（引擎無法建立）
    var engineMode: RouteMatchMode?
    /// 視窗內最佳候選 crossTrack；nil = 視窗內無候選
    var crossTrackMeters: Double?
    /// 投影距離 = lastMatchedAlongMeters × scaleFactor（已匹配最遠路線位置，單調）；nil = 無投影來源。
    /// 刻意不用 `engine.distanceMeters`：它在 offRoute 期間累加 GPS 增量並與投影取 max，
    /// 重鎖時投影落後會停滯，且與仲裁器自己的 GPS 暫計重複
    var projectedDistanceMeters: Double?
    /// 距離管線 rawDistanceMeters（GPS 主來源，單調）
    var gpsRawDistanceMeters: Double
}

/// 寫入 checkpoint 的仲裁器狀態（pending 計時不持久化，復原後重新防抖）
struct RouteArbiterPersistedState: Codable, Equatable {
    enum State: String, Codable, Equatable {
        case searching
        case locked
        case fallback
    }

    var state: State
    var anchorMainMeters: Double
    var anchorSourceMeters: Double
    var lastMainMeters: Double
    var everLocked: Bool
    var everUnlocked: Bool
}

// MARK: - Route Distance Arbiter

/// 距離來源仲裁器（純邏輯，CoreLocation-free）：決定主距離吃 GPS 還是 GPX 投影。
///
/// 主距離以「錨點 + 目前來源增量」計算：`main = anchorMain + (來源目前值 − anchorSource)`。
/// - searching / fallback：來源 = GPS raw；locked：來源 = 投影距離。
/// - 確認切換（首次鎖定 / 失鎖 / 重鎖）當下重新錨定（anchorMain = 切換前 main、anchorSource = 新來源目前值），
///   只吃新來源的後續增量 → 距離連續不跳、不倒退、不停滯。
///   取捨：主距離不會「吸附」到投影的絕對路線里程。絕對對齊靠起跑附近就鎖定
///   （誤差僅為搜尋期的 GPS 誤差），或由使用者手動公里校正覆寫（offset 疊加在本值之上）。
/// - locked 但引擎短暫非 locked（防抖期，尚未確認失鎖）：投影凍結，
///   暫計 provisional = max(投影公式值, 疑似起點 main + 期間 GPS 增量)，避免距離遺失或停滯；
///   引擎在確認前重鎖 → 以 provisional 重新錨定投影（避免投影追趕增量與 GPS 暫計重複）；
///   確認失鎖 → 以 provisional 錨定 GPS。
/// - 單調保護：main = max(上次 main, 公式值)。非有限輸入整筆忽略（不更新、不切換）。
struct RouteDistanceArbiter {
    typealias State = RouteArbiterPersistedState.State

    let config: RouteCorrectionConfig

    private(set) var state: State = .searching
    private var anchorMainMeters: Double = 0
    private var anchorSourceMeters: Double = 0
    /// 主距離（單調下限，也是對外輸出）
    private(set) var lastMainMeters: Double = 0
    private(set) var everLocked = false
    private(set) var everUnlocked = false

    // ── 防抖計時（不持久化）──
    /// searching / fallback 中引擎連續 locked 的起點
    private var lockCandidateSince: Date?
    /// locked 中「引擎非 locked 且 crossTrack > 80 m（或無候選）」連續成立的起點
    private var unlockCandidateSince: Date?
    /// locked 中「引擎非 locked 且 crossTrack > 200 m」連續成立的起點
    private var fastUnlockCandidateSince: Date?
    /// locked 中引擎非 locked（投影凍結）期間的 GPS 暫計起點
    private var suspect: (startMain: Double, startGps: Double)?
    /// 上一筆有效輸入的 GPS raw（疑似期起點用：本筆的 GPS 增量也要算進暫計）
    private var lastGpsRaw: Double?
    /// 暫停恢復 / 崩潰復原後：下一筆只重新錨定，不計入跳變
    private var needsReanchor = false

    init(config: RouteCorrectionConfig = RouteCorrectionConfig()) {
        self.config = config
    }

    /// 由 checkpoint 還原。非有限 / 負值 / 超過合理上限的欄位歸零；
    /// 還原後下一筆輸入只重新錨定（等同 `noteResumeOrRestore()`）。
    /// 持久化距離欄位是否合理（有限、非負、未超過 `maxPlausibleMeters`）。
    /// 還原消毒與 controller 復原路徑（判斷 lastMain 是否會被歸零）共用同一判斷，避免門檻重複
    static func isPlausiblePersistedMeters(_ v: Double, config: RouteCorrectionConfig = RouteCorrectionConfig()) -> Bool {
        v.isFinite && v >= 0 && v <= config.maxPlausibleMeters
    }

    init(restored s: RouteArbiterPersistedState, config: RouteCorrectionConfig = RouteCorrectionConfig()) {
        self.config = config
        func sanitized(_ v: Double) -> Double {
            Self.isPlausiblePersistedMeters(v, config: config) ? v : 0
        }
        state              = s.state
        anchorMainMeters   = sanitized(s.anchorMainMeters)
        anchorSourceMeters = sanitized(s.anchorSourceMeters)
        lastMainMeters     = sanitized(s.lastMainMeters)
        everLocked         = s.everLocked
        // 失鎖必然發生在鎖定之後；資料矛盾時以「曾鎖定」補齊，標註走保守的 mixedFallback
        everUnlocked       = s.everUnlocked
        // fallback 只會由確認失鎖 / 降級進入，必然曾失鎖：補齊避免標註誤回 routeCorrection
        // （需在下方 everLocked 補齊之前，讓「曾失鎖 → 曾鎖定」一併成立）
        if state == .fallback { everUnlocked = true }
        if everUnlocked { everLocked = true }
        // locked / fallback 一定曾鎖定過
        if state != .searching { everLocked = true }
        needsReanchor      = true
    }

    var persistedState: RouteArbiterPersistedState {
        RouteArbiterPersistedState(state: state,
                                   anchorMainMeters: anchorMainMeters,
                                   anchorSourceMeters: anchorSourceMeters,
                                   lastMainMeters: lastMainMeters,
                                   everLocked: everLocked,
                                   everUnlocked: everUnlocked)
    }

    /// 主距離（公尺，未含手動校正 offset）
    var mainDistanceMeters: Double { lastMainMeters }

    var status: RouteCorrectionStatus {
        switch state {
        case .searching: return .searching
        case .locked:    return .locked
        case .fallback:  return .fallback
        }
    }

    /// 紀錄標註。搜尋期（鎖定前）的 GPS 段不影響標註：起跑附近本來就需要數秒才能鎖定，
    /// 只要之後全程鎖定未失鎖即標為路線校正。
    var distanceSourceKind: DistanceSourceKind {
        if everUnlocked { return .mixedFallback }
        if everLocked { return .routeCorrection }
        return .gps
    }

    /// 暫停恢復 / 崩潰復原：清除防抖計時，下一筆只重新錨定（比照距離管線 resume 的 resetReference），
    /// 暫停 / 停機期間的位移（GPS 或投影）不灌入主距離
    mutating func noteResumeOrRestore() {
        clearPending()
        needsReanchor = true
    }

    /// 無投影來源（復原時路線 / 引擎無法建立）：之後只走 GPS 增量。
    /// 曾鎖定過 → fallback 並標為曾退回 GPS（本場後段確實改用 GPS）；從未鎖定 → searching。
    mutating func degradeToGpsOnly() {
        if everLocked || state != .searching {
            everLocked   = true
            everUnlocked = true
            state        = .fallback
        } else {
            state = .searching
        }
        clearPending()
        needsReanchor = true
    }

    // MARK: Ingest

    /// 每筆已餵給投影引擎的定位呼叫一次。回傳本筆確認的切換事件（最多一個）。
    @discardableResult
    mutating func ingest(_ input: RouteArbiterInput) -> RouteCorrectionEvent? {
        let gps = input.gpsRawDistanceMeters
        guard gps.isFinite, gps >= 0 else { return nil }
        if let p = input.projectedDistanceMeters, !(p.isFinite && p >= 0) { return nil }
        if let c = input.crossTrackMeters, !c.isFinite { return nil }

        // 投影來源完整（模式與距離皆有）才可用於鎖定 / 投影公式
        let projected: Double? = input.engineMode != nil ? input.projectedDistanceMeters : nil
        let engineMode: RouteMatchMode? = projected != nil ? input.engineMode : nil
        defer { lastGpsRaw = gps }

        // 鎖定中卻失去投影來源（防禦：正常流程由 degradeToGpsOnly 處理）→ 靜默退回 GPS
        if state == .locked, projected == nil {
            degradeToGpsOnly()
        }

        if needsReanchor {
            needsReanchor = false
            clearPending()
            anchorMainMeters   = lastMainMeters
            anchorSourceMeters = (state == .locked ? projected : nil) ?? gps
            return nil
        }

        switch state {
        case .searching, .fallback:
            commitMain(anchorMainMeters + (gps - anchorSourceMeters))
            guard engineMode == .locked, let proj = projected else {
                lockCandidateSince = nil
                return nil
            }
            let since = Self.candidateStart(&lockCandidateSince, at: input.timestamp)
            guard input.timestamp.timeIntervalSince(since) >= config.lockSustainSec else { return nil }
            // 確認鎖定：以目前 main 錨定投影
            let first = !everLocked
            state       = .locked
            everLocked  = true
            reanchor(source: proj)
            return first ? .firstLocked : .relocked

        case .locked:
            guard let proj = projected, let mode = engineMode else { return nil }
            let projFormula = anchorMainMeters + (proj - anchorSourceMeters)

            if mode == .locked {
                if let s = suspect {
                    // 確認前引擎重鎖：投影追趕增量與 GPS 暫計取 max（不相加），並以此重新錨定投影
                    let provisional = max(projFormula, s.startMain + (gps - s.startGps))
                    commitMain(provisional)
                    reanchor(source: proj)
                } else {
                    commitMain(projFormula)
                }
                unlockCandidateSince     = nil
                fastUnlockCandidateSince = nil
                return nil
            }

            // 引擎非 locked（offRoute；投影凍結）：啟動 / 延續 GPS 暫計
            if suspect == nil {
                suspect = (startMain: lastMainMeters, startGps: lastGpsRaw ?? gps)
            }
            let s = suspect ?? (startMain: lastMainMeters, startGps: gps)
            commitMain(max(projFormula, s.startMain + (gps - s.startGps)))

            // 失鎖計時與暫計條件分開：引擎因遲滯停在 offRoute、但人已回到 80 m 內（40–80 m 帶）時
            // 不累計失鎖（只差未達重鎖門檻），暫計則照常進行避免距離停滯
            let cross = input.crossTrackMeters
            let beyond = cross.map { $0 > config.unlockCrossTrackMeters } ?? true   // 視窗內無候選視為已遠離
            let farBeyond = cross.map { $0 > config.fastUnlockCrossTrackMeters } ?? false
            if beyond { _ = Self.candidateStart(&unlockCandidateSince, at: input.timestamp) } else { unlockCandidateSince = nil }
            if farBeyond { _ = Self.candidateStart(&fastUnlockCandidateSince, at: input.timestamp) } else { fastUnlockCandidateSince = nil }

            let slowConfirmed = unlockCandidateSince.map {
                input.timestamp.timeIntervalSince($0) >= config.unlockSustainSec
            } ?? false
            let fastConfirmed = fastUnlockCandidateSince.map {
                input.timestamp.timeIntervalSince($0) >= config.fastUnlockSustainSec
            } ?? false
            guard slowConfirmed || fastConfirmed else { return nil }

            // 確認失鎖：以 provisional main 錨定 GPS
            state        = .fallback
            everUnlocked = true
            reanchor(source: gps)
            return .unlocked
        }
    }

    // MARK: Private

    private mutating func commitMain(_ value: Double) {
        guard value.isFinite else { return }
        lastMainMeters = max(lastMainMeters, value)
    }

    /// 以目前 main 為基準重新錨定到新來源，並清除所有 pending
    private mutating func reanchor(source: Double) {
        anchorMainMeters   = lastMainMeters
        anchorSourceMeters = source
        clearPending()
    }

    private mutating func clearPending() {
        lockCandidateSince       = nil
        unlockCandidateSince     = nil
        fastUnlockCandidateSince = nil
        suspect                  = nil
    }

    /// 取得（必要時建立）候選計時起點；時間倒退時以本筆重新起算
    private static func candidateStart(_ since: inout Date?, at t: Date) -> Date {
        if let s = since, s <= t { return s }
        since = t
        return t
    }
}

// MARK: - Plan helper

extension FuelingPlan {
    /// 計畫是否附有可供路線校正的 GPX 路線（設定頁 / 待機提示用；與 controller 建立引擎的條件一致）。
    ///
    /// 不直接建 `RouteProjectionEngine` 驗證：引擎 init 會對全路線（最多上萬點）逐段 haversine 累計，
    /// 而本屬性在 SwiftUI body 內每秒重算，於主執行緒反覆執行成本過高。改以等價的輕量檢查：
    /// 引擎 init 失敗條件為 ①`!isUsable` ②任一相鄰距離非有限 ③總長 ≤ 0（scaleFactor 不影響成敗）。
    /// - 經緯度皆有限且緯度在 ±90°、經度在 ±180° 內時，haversine 必為有限非負值 → ② 不會發生，
    ///   ③ 等價於「至少一對相鄰點距離 > 0」，找到即 early return（正常路線第一對就成立）
    /// - 任一座標非有限 → 該段距離為 NaN → ② 成立，回 false
    /// - 經緯度超出合法範圍（損毀資料，匯入時已濾除，理論上不會出現）：haversine 可能為 NaN
    ///   （如經度差溢位為 inf），罕見路徑直接建引擎驗證以維持完全等價
    var hasUsableGPXRoute: Bool {
        guard let route = gpxRoute, route.isUsable else { return false }
        let lats = route.latitudes
        let lons = route.longitudes
        var inRange = true
        for i in lats.indices {
            guard lats[i].isFinite, lons[i].isFinite else { return false }
            if !(-90.0...90.0).contains(lats[i]) || !(-180.0...180.0).contains(lons[i]) { inRange = false }
        }
        guard inRange else {
            return RouteProjectionEngine(route: route, scaleFactor: 1) != nil
        }
        for i in 1..<lats.count {
            let d = GeoMath.distanceMeters(lat1: lats[i - 1], lon1: lons[i - 1],
                                           lat2: lats[i],     lon2: lons[i])
            if d > 0 { return true }
        }
        return false
    }
}
