import Foundation

// MARK: - Advisory Kind

/// 賽中「建議型」提醒種類（相對於高心率 / 水站 / 超功率等安全或行程型 high 播報）。
/// 心率漂移與輸出甜蜜點共用同一套 medium 播報優先級與 300 秒同窗仲裁層。
enum InRaceAdvisoryKind: String, Codable, Equatable {
    case cardiacDrift
    case sweetSpot

    /// 建議型提醒一律為 medium：高於每公里報時 / 開始結束（low），低於水站 / 高心率 / 課表段落（high）
    var priority: AnnouncementPriority { .medium }
}

/// 賽中 medium 建議型提醒（心率漂移 / 輸出甜蜜點）的共用同窗仲裁器。
/// 任一方實際播報後 `defaultSuppressionWindowSec`（300 秒移動時間）內，抑制另一種建議型提醒，
/// 避免語意相近的降速 / 補水建議在短時間內連發；同類型提醒由各自引擎的冷卻負責。
struct AdvisoryArbiter: Codable, Equatable {
    static let defaultSuppressionWindowSec: Double = 300

    var lastAdvisoryMovingSec: Double?
    var lastAdvisoryKind: InRaceAdvisoryKind?

    init(lastAdvisoryMovingSec: Double? = nil, lastAdvisoryKind: InRaceAdvisoryKind? = nil) {
        self.lastAdvisoryMovingSec = lastAdvisoryMovingSec.flatMap { $0.isFinite ? $0 : nil }
        self.lastAdvisoryKind      = lastAdvisoryKind
    }

    mutating func recordAnnounced(_ kind: InRaceAdvisoryKind, atMovingSec t: Double) {
        guard t.isFinite, t >= 0 else { return }
        lastAdvisoryMovingSec = t
        lastAdvisoryKind      = kind
    }

    /// 檢查 `kind` 是否落於「其他」建議型提醒播報後的抑制窗內。
    func isSuppressed(_ kind: InRaceAdvisoryKind,
                      atMovingSec t: Double,
                      windowSec: Double = AdvisoryArbiter.defaultSuppressionWindowSec) -> Bool {
        guard let last = lastAdvisoryMovingSec, t.isFinite else { return false }
        if let lastKind = lastAdvisoryKind, lastKind == kind { return false }
        let since = t - last
        return since >= 0 && since < windowSec
    }
}

// MARK: - Config

struct CardiacDriftAlertConfig: Equatable {
    /// 功能開關（設定頁「心率漂移提醒」）
    var isEnabled: Bool
    /// 觸發門檻（配速校正後心率上升 bpm）
    var thresholdBpm: Int
    /// 連續幾次滾動評估皆 ≥ 門檻才觸發。評估每 60 秒一次、每次涵蓋最近 5 分鐘，
    /// 3 次 ≈ 持續約 3 分鐘的漂移（資料涵蓋約 7 分鐘）
    var requiredConsecutive: Int        = 3
    /// 播報後冷卻（移動時間，秒）
    var cooldownSec: Double             = 600
    /// 兩次評估的最大間隔（移動時間，秒）。正常為 60 秒；容許漏掉 1 次評估（約 120 秒），
    /// 超過 150 秒（連續漏 2 次以上：心率斷線、慢走、坡道等造成有效樣本不足）即重置連續計數
    var maxEvaluationGapSec: Double     = 150
    /// 滾動窗 v30 變異係數上限。穩定配速的 v30 CV 約 0.02–0.05；1 分快 / 1 分慢的間歇約 0.15 以上。
    /// 取 0.10 作為「配速不穩定」的分界
    var maxSpeedCV: Double              = 0.10
    /// 滾動窗前後半平均速度相對差上限。0.08 ≈ 5:00/km 附近前後半差約 24 秒/km。
    /// 心率對配速變化有 1–2 分鐘延遲，配速大幅變化時期望心率與實際心率不同步，漂移量不可信
    var maxHalfSpeedChangeRatio: Double = 0.08
    /// 高心率警報播報後的抑制窗（移動時間，秒），與高心率警報冷卻 3 分鐘同窗
    var highHeartRateSuppressionSec: Double = 180
    /// 最近 60 秒評估區間內有效樣本數下限。滾動窗只要求 5 分鐘內 ≥ 210 筆，心率斷線 / 停步 / 步頻鎖定
    /// 60–89 秒時仍可能僅靠舊樣本產生評估；要求本區間至少一半（30 筆）為新樣本，確保評估反映當下狀態
    var minRecentIntervalSamples: Int   = 30
    /// 最新有效樣本距評估時刻的秒數上限。容許 BLE / GPS 短暫丟包（≤ 15 秒），
    /// 擋下評估前長時間斷訊、停步或步頻鎖定（最近資料已過時）
    var maxLatestSampleAgeSec: Double   = 15

    init(isEnabled: Bool = true, thresholdBpm: Int = RunningPreferences.defaultDriftAlertThresholdBpm) {
        self.isEnabled    = isEnabled
        self.thresholdBpm = thresholdBpm
    }

    init(preferences: RunningPreferences) {
        self.init(isEnabled: preferences.driftAlertEnabled, thresholdBpm: preferences.driftAlertThresholdBpm)
    }
}

// MARK: - Decision

/// 未播報原因（依判定順序，只回報第一個命中的原因）
enum CardiacDriftAlertSuppression: String, Equatable {
    /// 功能關閉
    case disabled
    /// 評估結果無效（非有限值 / 無樣本），或近期有效樣本不足 / 最新樣本過舊（斷訊、停步、步頻鎖定）
    case noData
    /// 滾動窗內配速變異過大（間歇跑、明顯加減速）
    case paceUnstable
    /// 漂移量未達門檻
    case belowThreshold
    /// 達門檻但連續次數不足
    case insufficientSustained
    /// 冷卻中
    case cooldown
    /// 高心率警報抑制窗內或持續高心率中（安全警報優先，重置連續計數、不消耗冷卻）
    case suppressedByHighHeartRate
    /// 其他 medium 建議型提醒（如輸出甜蜜點）播報後 300 秒內同窗抑制（重置連續計數、不消耗冷卻）
    case suppressedByAdvisory
}

struct CardiacDriftAlertDecision: Equatable {
    var kind: InRaceAdvisoryKind = .cardiacDrift
    var priority: AnnouncementPriority { kind.priority }
    var shouldAnnounce: Bool
    /// nil = 已播報
    var suppression: CardiacDriftAlertSuppression?
    /// 本次評估的配速校正後漂移量（輸入無效時為 nil）
    var driftBpm: Double?
    /// 判定後的連續達門檻次數
    var consecutiveCount: Int
    var movingElapsedSec: Double
}

/// checkpoint 持久化欄位：漂移提醒冷卻、高心率抑制窗、甜蜜點冷卻與共用建議仲裁（移動時間基準）。
/// 連續計數不持久化。新增欄位一律 Optional + `decodeIfPresent`，舊版 checkpoint 可無痛讀取。
struct CardiacDriftAlertPersistedState: Codable, Equatable {
    var lastAlertMovingSec: Double?
    var lastHighHeartRateAlertMovingSec: Double?
    var lastSweetSpotAlertMovingSec: Double?
    var lastAdvisoryMovingSec: Double?
    var lastAdvisoryKind: InRaceAdvisoryKind?

    init(lastAlertMovingSec: Double? = nil,
         lastHighHeartRateAlertMovingSec: Double? = nil,
         lastSweetSpotAlertMovingSec: Double? = nil,
         lastAdvisoryMovingSec: Double? = nil,
         lastAdvisoryKind: InRaceAdvisoryKind? = nil) {
        self.lastAlertMovingSec              = lastAlertMovingSec
        self.lastHighHeartRateAlertMovingSec = lastHighHeartRateAlertMovingSec
        self.lastSweetSpotAlertMovingSec     = lastSweetSpotAlertMovingSec
        self.lastAdvisoryMovingSec           = lastAdvisoryMovingSec
        self.lastAdvisoryKind                = lastAdvisoryKind
    }

    private enum CodingKeys: String, CodingKey {
        case lastAlertMovingSec, lastHighHeartRateAlertMovingSec
        case lastSweetSpotAlertMovingSec, lastAdvisoryMovingSec, lastAdvisoryKind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastAlertMovingSec              = try c.decodeIfPresent(Double.self, forKey: .lastAlertMovingSec)
        lastHighHeartRateAlertMovingSec = try c.decodeIfPresent(Double.self, forKey: .lastHighHeartRateAlertMovingSec)
        lastSweetSpotAlertMovingSec     = try? c.decodeIfPresent(Double.self, forKey: .lastSweetSpotAlertMovingSec)
        lastAdvisoryMovingSec           = try? c.decodeIfPresent(Double.self, forKey: .lastAdvisoryMovingSec)
        lastAdvisoryKind                = try? c.decodeIfPresent(InRaceAdvisoryKind.self, forKey: .lastAdvisoryKind)
    }
}

// MARK: - Cardiac Drift Alert Engine

/// 心率漂移提醒（純邏輯；輸入為 `CardiacDriftTracker` 每 60 秒的滾動評估）。
///
/// 判定順序：
/// 1. 功能關閉 → `disabled`（重置連續計數）
/// 2. 評估時間非有限或 < 0、漂移值非有限、無樣本 → `noData`（重置）
/// 3. 最近 60 秒有效樣本 < 30 筆或最新有效樣本距今 > 15 秒（斷訊 / 停步 / 步頻鎖定）→ `noData`（重置）
/// 4. 與上次評估間隔 > 150 秒或 ≤ 0（時間倒退 / 重複時間戳）→ 先重置連續計數，再繼續判定本次
/// 5. 配速變異過大（CV > 0.10 或前後半速度差 > 8%）→ `paceUnstable`（重置）
/// 6. driftBpm < 門檻 → `belowThreshold`（重置）
/// 7. 持續高心率中或高心率播報後 3 分鐘內 → `suppressedByHighHeartRate`
///    （重置連續計數、不消耗冷卻：抑制解除後需重新累積 3 次非高心率的達標評估，
///    避免以抑制期間的過期滾動窗於解除瞬間誤報）
/// 8. 連續計數 +1；未達 3 次 → `insufficientSustained`
/// 9. 冷卻 10 分鐘內 → `cooldown`（計數持續累積：冷卻結束時若最近 3 次評估仍皆達門檻即再提醒）
/// 10. 播報，記錄冷卻起點
///
/// 暫停 / 繼續時呼叫端需呼叫 `resetConsecutive()`。時間一律為移動時間（秒）。
struct CardiacDriftAlertEngine {
    let config: CardiacDriftAlertConfig

    private(set) var consecutiveCount: Int = 0
    private(set) var lastAlertMovingSec: Double?
    private(set) var lastHighHeartRateAlertMovingSec: Double?
    private var lastEvaluationMovingSec: Double?

    init(config: CardiacDriftAlertConfig, restored: CardiacDriftAlertPersistedState? = nil) {
        self.config = config
        lastAlertMovingSec              = restored?.lastAlertMovingSec.flatMap { $0.isFinite ? $0 : nil }
        lastHighHeartRateAlertMovingSec = restored?.lastHighHeartRateAlertMovingSec.flatMap { $0.isFinite ? $0 : nil }
    }

    var persistedState: CardiacDriftAlertPersistedState {
        CardiacDriftAlertPersistedState(lastAlertMovingSec: lastAlertMovingSec,
                                        lastHighHeartRateAlertMovingSec: lastHighHeartRateAlertMovingSec)
    }

    /// 暫停 / 繼續：連續計數與評估間隔不跨暫停
    mutating func resetConsecutive() {
        consecutiveCount        = 0
        lastEvaluationMovingSec = nil
    }

    /// 高心率警報實際播報時呼叫，開啟抑制窗
    mutating func noteHighHeartRateAlert(atMovingSec t: Double) {
        guard t.isFinite, t >= 0 else { return }
        lastHighHeartRateAlertMovingSec = t
    }

    /// - Parameters:
    ///   - evaluation: `CardiacDriftTracker.ingest` 回傳的滾動評估
    ///   - isHighHeartRateSustained: 本秒高心率警報判定是否處於持續超標
    ///   - isSuppressedByOtherAdvisory: 另一種 medium 建議型提醒（例如輸出甜蜜點）是否處於 300 秒同窗抑制
    mutating func evaluate(_ evaluation: CardiacDriftEvaluation,
                           isHighHeartRateSustained: Bool,
                           isSuppressedByOtherAdvisory: Bool = false) -> CardiacDriftAlertDecision {
        let t = evaluation.movingElapsedSec

        guard config.isEnabled else {
            consecutiveCount        = 0
            lastEvaluationMovingSec = nil
            return makeDecision(t, drift: nil, suppression: .disabled)
        }
        guard t.isFinite, t >= 0, evaluation.driftBpm.isFinite, evaluation.sampleCount > 0 else {
            consecutiveCount = 0
            return makeDecision(t, drift: nil, suppression: .noData)
        }
        // 資料新鮮度：滾動窗可能僅靠斷訊 / 停步前的舊樣本湊滿，不得據以累積連續次數
        guard evaluation.recentIntervalSampleCount >= config.minRecentIntervalSamples,
              evaluation.latestSampleAgeSec.isFinite,
              evaluation.latestSampleAgeSec >= 0,
              evaluation.latestSampleAgeSec <= config.maxLatestSampleAgeSec else {
            consecutiveCount = 0
            return makeDecision(t, drift: nil, suppression: .noData)
        }
        let drift = evaluation.driftBpm

        // 評估缺口、時間倒退或重複時間戳：先前的連續計數不再代表「持續」（重複評估不得重複累計）
        if let last = lastEvaluationMovingSec {
            let gap = t - last
            if gap <= 0 || gap > config.maxEvaluationGapSec { consecutiveCount = 0 }
        }
        lastEvaluationMovingSec = t

        if isPaceUnstable(evaluation) {
            consecutiveCount = 0
            return makeDecision(t, drift: drift, suppression: .paceUnstable)
        }
        guard drift >= Double(config.thresholdBpm) else {
            consecutiveCount = 0
            return makeDecision(t, drift: drift, suppression: .belowThreshold)
        }

        // 高心率（安全警報）優先：重置連續計數、不消耗冷卻。抑制期間的滾動窗含高心率樣本，
        // 解除後須以新的 3 次非高心率評估重新確認，不可沿用抑制前 / 抑制中的累計
        if isHighHeartRateSustained || isWithinHighHeartRateWindow(t) {
            consecutiveCount = 0
            return makeDecision(t, drift: drift, suppression: .suppressedByHighHeartRate)
        }

        // 同窗建議型仲裁（如甜蜜點剛播報 300 秒內）：重置連續計數、不消耗冷卻，解除後重新累積
        if isSuppressedByOtherAdvisory {
            consecutiveCount = 0
            return makeDecision(t, drift: drift, suppression: .suppressedByAdvisory)
        }

        consecutiveCount += 1
        guard consecutiveCount >= config.requiredConsecutive else {
            return makeDecision(t, drift: drift, suppression: .insufficientSustained)
        }

        if let last = lastAlertMovingSec {
            let since = t - last
            // since < 0：復原資料落在未來，視為無有效冷卻（比照高心率警報）
            if since >= 0 && since < config.cooldownSec {
                return makeDecision(t, drift: drift, suppression: .cooldown)
            }
        }

        lastAlertMovingSec = t
        return makeDecision(t, drift: drift, suppression: nil)
    }

    // MARK: Private

    /// suppression == nil 代表播報
    private func makeDecision(_ t: Double, drift: Double?,
                              suppression: CardiacDriftAlertSuppression?) -> CardiacDriftAlertDecision {
        CardiacDriftAlertDecision(shouldAnnounce: suppression == nil,
                                  suppression: suppression,
                                  driftBpm: drift,
                                  consecutiveCount: consecutiveCount,
                                  movingElapsedSec: t)
    }

    private func isPaceUnstable(_ e: CardiacDriftEvaluation) -> Bool {
        if !e.speedCoefficientOfVariation.isFinite || e.speedCoefficientOfVariation > config.maxSpeedCV { return true }
        if let r = e.halfSpeedChangeRatio, !r.isFinite || r > config.maxHalfSpeedChangeRatio { return true }
        return false
    }

    private func isWithinHighHeartRateWindow(_ t: Double) -> Bool {
        guard let hr = lastHighHeartRateAlertMovingSec else { return false }
        let since = t - hr
        return since >= 0 && since < config.highHeartRateSuppressionSec
    }
}
