import Foundation

// MARK: - Distance Fix (CoreLocation-free GPS sample)

/// GPS 定位樣本。刻意不依賴 CoreLocation，呼叫端由 `CLLocation` 轉換後輸入。
struct DistanceFix: Codable, Equatable {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    /// < 0 代表無效
    var horizontalAccuracy: Double
    /// m/s，< 0 代表無效
    var speedMps: Double

    init(timestamp: Date, latitude: Double, longitude: Double,
         horizontalAccuracy: Double, speedMps: Double = -1) {
        self.timestamp          = timestamp
        self.latitude           = latitude
        self.longitude          = longitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speedMps           = speedMps
    }

    /// 座標與時間戳為有限值，且緯度 ∈ [-90, 90]、經度 ∈ [-180, 180]
    var hasValidCoordinate: Bool {
        latitude.isFinite && longitude.isFinite
            && (-90.0...90.0).contains(latitude)
            && (-180.0...180.0).contains(longitude)
            && timestamp.timeIntervalSinceReferenceDate.isFinite
    }

    /// 裝置回報速度是否可用
    var hasValidSpeed: Bool { speedMps.isFinite && speedMps >= 0 }
}

/// 跑步定位新鮮度。CLLocationManager 啟動 / 恢復時可能先送出快取定位（時間戳為過去），
/// 若直接輸入距離管線會把舊位置當成起點或軌跡點。
enum RunFixFreshness {
    /// 定位時間戳與現在的最大容許差（秒）
    static let maxAgeSec: TimeInterval = 10

    /// - Parameter notBefore: 開跑 / 復原時間；早於此時間的定位一律拒收（nil = 不限制）
    static func isFresh(fixTimestamp: Date, now: Date, notBefore: Date?) -> Bool {
        let age = now.timeIntervalSince(fixTimestamp)
        guard age.isFinite, abs(age) <= maxAgeSec else { return false }
        if let notBefore, fixTimestamp < notBefore { return false }
        return true
    }
}

enum GeoMath {
    static let earthRadiusMeters = 6_371_008.8

    /// Haversine 大圓距離（公尺）
    static func distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let toRad = Double.pi / 180
        let dLat = (lat2 - lat1) * toRad
        let dLon = (lon2 - lon1) * toRad
        let a = sin(dLat / 2) * sin(dLat / 2)
              + cos(lat1 * toRad) * cos(lat2 * toRad) * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
        return earthRadiusMeters * c
    }

    static func distanceMeters(_ a: DistanceFix, _ b: DistanceFix) -> Double {
        distanceMeters(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }
}

// MARK: - Config

struct DistancePipelineConfig: Equatable {
    /// 精度濾波：一般上限
    var maxAccuracyMeters: Double        = 25
    /// 連續無高精度點超過 `relaxAfterSec` 時暫時放寬的上限
    var relaxedAccuracyMeters: Double    = 35
    var relaxAfterSec: Double            = 5
    /// 異常跳點：瞬時速度上限（依運動模式）
    var maxReasonableSpeedMps: Double
    /// 靜止漂移：速度門檻與最小位移
    var stationarySpeedMps: Double       = 0.5
    var stationaryMinDeltaMeters: Double = 3.0
    /// GPS 中斷：超過此秒數不插補距離
    var maxInterpolationGapSec: Double   = 15
    /// 短中斷判定：相鄰有效定位 Δt 超過此值（1Hz 下至少漏一點）即屬「短中斷」，
    /// 需前後點皆為高精度（≤ maxAccuracyMeters）才允許直線插補（距離管線規格「前後點精度良好」）
    var shortGapThresholdSec: Double     = 2
    /// 時鐘大幅回撥：新點時間早於最後有效定位超過此秒數時，視為系統時鐘重設而非亂序點，
    /// 重設參考點（不累加距離）；否則之後所有定位都會被判為時間戳倒序，直到時鐘追回原時間點
    var clockRollbackResetSec: Double    = 60

    init(sportMode: SportMode) {
        self.maxReasonableSpeedMps = sportMode.maxReasonableSpeedMps
    }
}

// MARK: - Outcome

enum DistanceFixOutcome: Equatable {
    /// 第一個有效點（或 resume / 中斷後重設參考點），不累加距離
    case referenceSet
    case accepted(deltaMeters: Double, lowConfidence: Bool)
    /// 座標 / 時間戳非有限值，或經緯度超出合法範圍
    case rejectedInvalidCoordinate
    case rejectedAccuracy
    /// 時間戳未前進（重複或倒序）
    case rejectedTimestamp
    case rejectedOutlier(speedMps: Double)
    case rejectedStationary
    /// 長訊號中斷：Δt 計入 gpsGapTotalSec，不補距離，參考點重設為本點
    case gpsGap(gapSec: Double)
    /// 短中斷但前或後點為低精度（放寬帶）：不直線插補，Δt 計入 gpsGapTotalSec，參考點重設為本點；
    /// 不觸發「建議校正」提示（提示僅針對 > 15 秒長中斷）
    case shortGapNotInterpolated(gapSec: Double)
}

// MARK: - Distance Pipeline

/// GPS 距離過濾管線（純邏輯）。每個定位點依序通過：
/// 0. 座標 / 時間戳有效性 1. 精度濾波 2. 異常跳點 3. 靜止漂移 4. GPS 中斷處理，才累加到 `rawDistanceMeters`。
///
/// 兩個參考點分開維護：
/// - `anchorFix`（距離錨點）：Δd 的起點。只在實際累加距離或重設參考時移動；
///   靜止濾除時**不移動**，因此慢走（每秒 < 3m）的位移會在錨點上累積，達 3m 即計入，不會被吃掉。
/// - `lastFix`（最後有效定位）：Δt 的起點，含靜止點。用於中斷判斷與跳點速度；
///   靜止期間持續更新，因此長時間原地停留不會被誤判為 GPS 中斷。
///
/// 實作順序說明：Δt > 15 秒的中斷判斷先於跳點判斷執行——中斷後第一點一律只重設參考點、
/// 不累加距離，因此不需再做速度檢查；若反過來，長中斷後的合法點可能被判為跳點而使參考點卡住。
/// 短中斷（2 < Δt ≤ 15 秒）的精度條件在跳點判斷之後執行，避免以離群點重設錨點。
///
/// 規格中的短中斷插補上限 `min(Δd, maxReasonableSpeed × Δt)`：跳點濾波已保證
/// `Δd / Δt ≤ maxReasonableSpeed`（Δt 取自 `lastFix`，錨點時間更早只會使上限更寬），
/// 故上限恆等於 Δd，由跳點濾波負責強制，不另外重複計算。
struct DistancePipeline {
    static let gpsGapNoticeText = "GPS 曾中斷，建議下一里程牌校正"

    let config: DistancePipelineConfig

    private(set) var rawDistanceMeters: Double
    private(set) var gpsGapTotalSec: Double
    /// 距離錨點（Δd 起點）；靜止濾除時不移動
    private(set) var anchorFix: DistanceFix?
    /// 最後一個通過時間 / 跳點驗證的定位（Δt 起點，含靜止點）
    private(set) var lastFix: DistanceFix?
    /// 復訊後需提示使用者校正
    private(set) var gpsGapNoticePending: Bool = false

    /// 寫入 checkpoint 的 lastValidLocation：最後有效定位（重啟後只用其時間戳計算中斷時長）
    var lastValidFix: DistanceFix? { lastFix }

    /// 精度放寬計時起點：最近一個通過驗證的高精度點，或尚無高精度點時的第一個樣本時間
    private var lastHighAccuracyAt: Date?
    private var firstSampleAt: Date?
    /// 由 checkpoint 復原後，下一個有效點強制視為中斷（禁止直線補距）
    private var forceGapOnNextFix: Bool = false

    init(config: DistancePipelineConfig,
         rawDistanceMeters: Double = 0,
         gpsGapTotalSec: Double = 0) {
        self.config            = config
        self.rawDistanceMeters = rawDistanceMeters.isFinite ? max(0, rawDistanceMeters) : 0
        self.gpsGapTotalSec    = gpsGapTotalSec.isFinite ? max(0, gpsGapTotalSec) : 0
    }

    /// 由 checkpoint 復原：保留累計距離與中斷秒數；下一個有效點與 `lastValidFix` 之間的 Δt
    /// 會計入 gpsGapTotalSec，不做直線補距。
    static func restored(config: DistancePipelineConfig,
                         rawDistanceMeters: Double,
                         gpsGapTotalSec: Double,
                         lastValidFix: DistanceFix?) -> DistancePipeline {
        var p = DistancePipeline(config: config,
                                 rawDistanceMeters: rawDistanceMeters,
                                 gpsGapTotalSec: gpsGapTotalSec)
        let valid = lastValidFix.flatMap { $0.hasValidCoordinate ? $0 : nil }
        p.anchorFix         = valid
        p.lastFix           = valid
        p.forceGapOnNextFix = valid != nil
        return p
    }

    /// Resume（手動 / 自動恢復）時呼叫：清除前點參考，避免把暫停期間的位移一次灌入里程。
    mutating func resetReference() {
        anchorFix          = nil
        lastFix            = nil
        lastHighAccuracyAt = nil
        firstSampleAt      = nil
        forceGapOnNextFix  = false
    }

    mutating func acknowledgeGapNotice() {
        gpsGapNoticePending = false
    }

    mutating func process(_ fix: DistanceFix) -> DistanceFixOutcome {
        // 0. 座標 / 時間戳有效性
        guard fix.hasValidCoordinate else { return .rejectedInvalidCoordinate }
        // 僅高精度定位可觸發回撥重設：單筆過舊的低精度快取點不可洗掉有效參考點
        if let last = lastFix,
           fix.horizontalAccuracy.isFinite,
           fix.horizontalAccuracy >= 0,
           fix.horizontalAccuracy <= config.maxAccuracyMeters,
           fix.timestamp.timeIntervalSince(last.timestamp) < -config.clockRollbackResetSec {
            resetReference()
        }
        if let last = lastFix, fix.timestamp <= last.timestamp { return .rejectedTimestamp }
        if firstSampleAt == nil { firstSampleAt = fix.timestamp }

        // 1. 精度濾波（此階段只判斷，lastHighAccuracyAt 待後續驗證通過才更新）
        guard fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0 else { return .rejectedAccuracy }
        let isHighAccuracy = fix.horizontalAccuracy <= config.maxAccuracyMeters
        var lowConfidence = false
        if !isHighAccuracy {
            guard fix.horizontalAccuracy <= config.relaxedAccuracyMeters else { return .rejectedAccuracy }
            let since = lastHighAccuracyAt ?? firstSampleAt ?? fix.timestamp
            guard fix.timestamp.timeIntervalSince(since) > config.relaxAfterSec else {
                return .rejectedAccuracy
            }
            lowConfidence = true
        }

        guard let anchor = anchorFix, let last = lastFix else {
            setReference(fix)
            return .referenceSet
        }

        let dt = fix.timestamp.timeIntervalSince(last.timestamp)   // > 0（上方已驗證）

        // 4a. 長中斷 / checkpoint 復原後第一點（先判斷，見型別說明）
        if dt > config.maxInterpolationGapSec || forceGapOnNextFix {
            gpsGapTotalSec     += dt
            gpsGapNoticePending = true
            forceGapOnNextFix   = false
            setReference(fix)
            return .gpsGap(gapSec: dt)
        }

        let dd = GeoMath.distanceMeters(anchor, fix)

        // 2. 異常跳點（Δt 取自最後有效定位，避免錨點滯留時以過長 Δt 稀釋跳點速度）
        let impliedSpeed = dd / dt
        guard impliedSpeed.isFinite, impliedSpeed <= config.maxReasonableSpeedMps else {
            return .rejectedOutlier(speedMps: impliedSpeed)
        }

        // 4b. 短中斷：前後點皆需高精度才允許直線插補
        if dt > config.shortGapThresholdSec {
            let prevHighAccuracy = last.horizontalAccuracy <= config.maxAccuracyMeters
            if !(prevHighAccuracy && isHighAccuracy) {
                gpsGapTotalSec += dt
                setReference(fix)
                return .shortGapNotInterpolated(gapSec: dt)
            }
        }

        // 3. 靜止漂移（裝置速度無效時，以錨點起算的平均速度推算）
        let anchorDt = fix.timestamp.timeIntervalSince(anchor.timestamp)
        let speed = fix.hasValidSpeed ? fix.speedMps : dd / max(anchorDt, dt)
        if speed < config.stationarySpeedMps && dd < config.stationaryMinDeltaMeters {
            lastFix = fix                      // 只前進時間參考，錨點不動
            markHighAccuracyIfNeeded(fix)
            return .rejectedStationary
        }

        rawDistanceMeters += dd
        setReference(fix)
        return .accepted(deltaMeters: dd, lowConfidence: lowConfidence)
    }

    // MARK: Private

    /// 錨點與時間參考同時重設為本點
    private mutating func setReference(_ fix: DistanceFix) {
        anchorFix = fix
        lastFix   = fix
        markHighAccuracyIfNeeded(fix)
    }

    /// 只有通過時間 / 跳點驗證的高精度點才能重置精度放寬計時
    private mutating func markHighAccuracyIfNeeded(_ fix: DistanceFix) {
        if fix.horizontalAccuracy <= config.maxAccuracyMeters {
            lastHighAccuracyAt = fix.timestamp
        }
    }
}
