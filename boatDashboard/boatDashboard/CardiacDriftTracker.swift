import Foundation

// MARK: - Persisted State

/// 每分鐘有效樣本累計（前後半 Aerobic Decoupling 用）
struct CardiacDriftMinuteBucket: Codable, Equatable {
    var vSum: Double  = 0
    var hrSum: Double = 0
    var n: Int        = 0
}

/// checkpoint 持久化欄位：漂移基準累計狀態，以及中途重啟後仍需延續的輸出（最新 Drift%、decoupling 分鐘累計）。
/// 型別名稱沿用既有 checkpoint 欄位 `cardiacDriftBaseline`；新增欄位解碼時缺漏一律採預設值，舊 checkpoint 仍可讀。
struct CardiacDriftBaselineState: Codable, Equatable {
    /// 已處理的有效移動時間（秒），用於熱身期與基準視窗判斷
    var warmupElapsedSec: Double
    var validSampleCount: Int
    var baseSpeedSum: Double
    var baseHRSum: Double
    var efBase: Double?
    var isEstablished: Bool
    /// 最近一次滾動計算的 Drift%（重啟後摘要仍可取得）
    var latestDriftPercent: Double?
    /// 每分鐘有效樣本累計（key = 移動時間分鐘）
    var minuteBuckets: [Int: CardiacDriftMinuteBucket]

    init(warmupElapsedSec: Double = 0, validSampleCount: Int = 0,
         baseSpeedSum: Double = 0, baseHRSum: Double = 0,
         efBase: Double? = nil, isEstablished: Bool = false,
         latestDriftPercent: Double? = nil,
         minuteBuckets: [Int: CardiacDriftMinuteBucket] = [:]) {
        self.warmupElapsedSec   = warmupElapsedSec
        self.validSampleCount   = validSampleCount
        self.baseSpeedSum       = baseSpeedSum
        self.baseHRSum          = baseHRSum
        self.efBase             = efBase
        self.isEstablished      = isEstablished
        self.latestDriftPercent = latestDriftPercent
        self.minuteBuckets      = minuteBuckets
    }

    private enum CodingKeys: String, CodingKey {
        case warmupElapsedSec, validSampleCount, baseSpeedSum, baseHRSum, efBase, isEstablished
        case latestDriftPercent, minuteBuckets
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        warmupElapsedSec   = try c.decodeIfPresent(Double.self, forKey: .warmupElapsedSec) ?? 0
        validSampleCount   = try c.decodeIfPresent(Int.self, forKey: .validSampleCount) ?? 0
        baseSpeedSum       = try c.decodeIfPresent(Double.self, forKey: .baseSpeedSum) ?? 0
        baseHRSum          = try c.decodeIfPresent(Double.self, forKey: .baseHRSum) ?? 0
        efBase             = try c.decodeIfPresent(Double.self, forKey: .efBase)
        isEstablished      = try c.decodeIfPresent(Bool.self, forKey: .isEstablished) ?? false
        latestDriftPercent = try c.decodeIfPresent(Double.self, forKey: .latestDriftPercent)
        minuteBuckets      = try c.decodeIfPresent([Int: CardiacDriftMinuteBucket].self, forKey: .minuteBuckets) ?? [:]
    }
}

// MARK: - Sample / Record

struct CardiacDriftSample: Equatable {
    /// 有效移動時間（秒，不含暫停）
    var movingElapsedSec: Double
    /// 通過距離濾波後的瞬時速度（m/s）；追蹤器內部再做 30 秒滑動平均
    var speedMps: Double
    /// nil = 無有效心率（斷訊補值不得輸入）
    var heartRateBpm: Int?
    var gradePercent: Double?
    var cadenceLockSuspected: Bool
    /// 暫停 / 自動暫停中
    var isPaused: Bool

    init(movingElapsedSec: Double, speedMps: Double, heartRateBpm: Int?,
         gradePercent: Double? = nil, cadenceLockSuspected: Bool = false, isPaused: Bool = false) {
        self.movingElapsedSec     = movingElapsedSec
        self.speedMps             = speedMps
        self.heartRateBpm         = heartRateBpm
        self.gradePercent         = gradePercent
        self.cadenceLockSuspected = cadenceLockSuspected
        self.isPaused             = isPaused
    }
}

struct CardiacDriftRecord: Codable, Equatable {
    var movingElapsedSec: Double
    var driftPercent: Double
}

/// 每次滾動評估（每 60 秒、最近 5 分鐘有效樣本）的完整結果，供漂移提醒引擎判定。
///
/// 漂移量以「配速校正後 bpm」表示：
/// expectedHR = rollingMeanSpeed / EF_base（以基準 EF 換算目前速度應有的心率），
/// driftBpm = rollingMeanHR − expectedHR。同配速時即為原始心率差；配速變慢時期望心率同步下修。
struct CardiacDriftEvaluation: Equatable {
    var movingElapsedSec: Double
    var driftPercent: Double
    var driftBpm: Double
    var efBase: Double
    /// 基準期平均（基準累計樣本數為 0 時為 nil，例如舊 checkpoint 欄位缺漏）
    var baselineMeanHeartRate: Double?
    var baselineMeanSpeedMps: Double?
    var rollingMeanHeartRate: Double
    var rollingMeanSpeedMps: Double
    var expectedHeartRate: Double
    var sampleCount: Int
    /// 滾動窗內 v30 的變異係數（標準差 / 平均）
    var speedCoefficientOfVariation: Double
    /// 滾動窗前後半（依時間切分）平均速度的相對差 |b − a| / min(a, b)；任一半無樣本時為 nil
    var halfSpeedChangeRatio: Double?
    /// 最近一個評估區間（最近 60 秒）內的有效樣本數：樣本時間 t 滿足 movingElapsedSec − 60 < t ≤ movingElapsedSec
    var recentIntervalSampleCount: Int
    /// 最新一筆有效樣本距本次評估時刻的秒數（movingElapsedSec − 最新有效樣本時間）。
    /// 窗內無任何有效樣本時為 `.infinity`（追蹤器因需 ≥ 210 筆才評估，實務上不會出現）
    var latestSampleAgeSec: Double
}

// MARK: - Cardiac Drift Tracker (Shadow Mode)

/// 心率漂移（EF 衰減）追蹤器：只計算、記錄；本身不播報。
/// 每次滾動評估由 `ingest` 回傳 `CardiacDriftEvaluation`，播報與否由 `CardiacDriftAlertEngine` 決定。
///
/// - 排除：前 12 分鐘熱身、暫停、v30 < 1.8 m/s 或低於目標速度 75%、|grade| > 2.5%、
///   無效心率、cadence lock 疑似點、非有限值輸入
/// - 基準：自第 12 分鐘起累計有效樣本；到第 22 分鐘時若 ≥ 420 筆即建立
///   EF_base = mean(v) / mean(HR)；未滿則順延累計直到滿 420 筆
/// - 滾動：基準建立後每 60 秒取最近 5 分鐘有效樣本（需 ≥ 210 筆）計算
///   Drift% = (EF_base − EF_curr) / EF_base × 100。滾動視窗在基準建立前即同步維護，
///   基準一建立就能以最近 5 分鐘資料計算，不需再等 5 分鐘。
/// - 暫停：暫停樣本或 `resumeAfterPause()` 會清空 30 秒速度 buffer，v30 不跨暫停平均；
///   暫停樣本一律回傳 nil，不建立基準、不做滾動評估、不新增紀錄。
/// - 無效樣本（心率斷線、停步、cadence lock 等）仍會在滾動邊界評估（窗內舊樣本 ≥ 210 筆即產生紀錄，
///   既有 Drift% 紀錄行為不變）；評估附帶 `recentIntervalSampleCount` / `latestSampleAgeSec`，
///   由提醒引擎判斷資料是否新鮮。
struct CardiacDriftTracker {
    static let warmupSec: Double            = 12 * 60
    static let baselineWindowEndSec: Double = 22 * 60
    static let baselineMinSamples           = 420
    static let rollingWindowSec: Double     = 5 * 60
    static let rollingMinSamples            = 210
    static let rollingIntervalSec: Double   = 60
    static let speedSmoothingSec: Double    = 30
    static let minSpeedMps: Double          = 1.8
    static let targetSpeedRatio: Double     = 0.75
    static let maxAbsGradePercent: Double   = 2.5
    /// 合理心率上限（超過視為感測異常）
    static let maxValidHeartRateBpm         = 250

    /// 目標速度（m/s），由目標配速換算；nil = 不套用 75% 規則
    let targetSpeedMps: Double?

    /// checkpoint 持久化狀態（基準累計、最新 Drift%、decoupling 分鐘累計）
    private(set) var baseline: CardiacDriftBaselineState
    private(set) var records: [CardiacDriftRecord] = []

    private var speedBuffer: [(t: Double, v: Double)] = []
    private var rollingValid: [(t: Double, v: Double, hr: Double)] = []
    private var lastRollingAt: Double?
    private var lastElapsed: Double?

    init(targetPaceSecPerKm: Int? = nil, restored: CardiacDriftBaselineState? = nil) {
        if let pace = targetPaceSecPerKm, pace > 0 {
            targetSpeedMps = 1000.0 / Double(pace)
        } else {
            targetSpeedMps = nil
        }
        baseline = restored ?? CardiacDriftBaselineState()
    }

    /// 寫入 checkpoint 用
    var persistedState: CardiacDriftBaselineState { baseline }

    /// 整場結束仍未建立基準 → driftUnavailable
    var isDriftUnavailable: Bool { !baseline.isEstablished }

    var latestDriftPercent: Double? { baseline.latestDriftPercent }

    /// 寫入 activity 摘要用：最後一筆 Drift%（未建立基準為 nil）
    var summaryDriftPercent: Double? { baseline.isEstablished ? latestDriftPercent : nil }

    /// Resume（手動 / 自動恢復）時呼叫：切斷暫停前的速度樣本，避免 v30 跨暫停平均
    mutating func resumeAfterPause() {
        speedBuffer.removeAll()
    }

    /// - Returns: 本秒完成一次滾動評估時回傳評估結果；其餘秒（含樣本不足而未產生紀錄）回傳 nil
    @discardableResult
    mutating func ingest(_ s: CardiacDriftSample) -> CardiacDriftEvaluation? {
        // 時間軸必須有限且不倒退（暫停期間移動時間不前進，允許相等）
        guard s.movingElapsedSec.isFinite, s.movingElapsedSec >= 0 else { return nil }
        if let last = lastElapsed, s.movingElapsedSec < last { return nil }
        lastElapsed = s.movingElapsedSec

        baseline.warmupElapsedSec = max(baseline.warmupElapsedSec, s.movingElapsedSec)

        // 暫停：清空速度 buffer（切斷跨暫停樣本），本樣本不計。
        // 暫停中不做任何評估、不產生 Drift% 紀錄（即使跨過 60 秒滾動邊界亦同）；
        // 若基準已達建立條件，延至恢復後下一個非暫停樣本再建立。
        if s.isPaused {
            speedBuffer.removeAll()
            return nil
        }

        // 30 秒滑動平均速度（非有限或負值速度不入 buffer）
        let speedValid = s.speedMps.isFinite && s.speedMps >= 0
        if speedValid {
            speedBuffer.append((t: s.movingElapsedSec, v: s.speedMps))
        }
        speedBuffer.removeAll { s.movingElapsedSec - $0.t >= Self.speedSmoothingSec }
        let v30 = speedBuffer.isEmpty ? 0 : speedBuffer.map { $0.v }.reduce(0, +) / Double(speedBuffer.count)

        guard speedValid,
              let hrInt = s.heartRateBpm, hrInt > 0, hrInt <= Self.maxValidHeartRateBpm,
              isValid(s, v30: v30) else {
            evaluateBaselineIfNeeded(at: s.movingElapsedSec)
            return evaluateRollingIfNeeded(at: s.movingElapsedSec)
        }
        let hr = Double(hrInt)

        // 前後半 decoupling bucket（持久化）
        let minute = Int(s.movingElapsedSec / 60)
        var b = baseline.minuteBuckets[minute] ?? CardiacDriftMinuteBucket()
        b.vSum += v30; b.hrSum += hr; b.n += 1
        baseline.minuteBuckets[minute] = b

        if !baseline.isEstablished {
            baseline.validSampleCount += 1
            baseline.baseSpeedSum     += v30
            baseline.baseHRSum        += hr
        }
        // 滾動視窗在基準建立前後都同步維護
        rollingValid.append((t: s.movingElapsedSec, v: v30, hr: hr))
        rollingValid.removeAll { s.movingElapsedSec - $0.t >= Self.rollingWindowSec }

        evaluateBaselineIfNeeded(at: s.movingElapsedSec)
        return evaluateRollingIfNeeded(at: s.movingElapsedSec)
    }

    /// 全程前後半 Aerobic Decoupling %（有效樣本依移動時間中點切分）
    func aerobicDecouplingPercent() -> Double? {
        let buckets = baseline.minuteBuckets
        let minutes = buckets.keys.sorted()
        guard let first = minutes.first, let last = minutes.last, last > first else { return nil }
        let mid = Double(first + last + 1) / 2
        var a = (v: 0.0, hr: 0.0, n: 0), c = (v: 0.0, hr: 0.0, n: 0)
        for m in minutes {
            guard let b = buckets[m] else { continue }
            if Double(m) + 0.5 < mid {
                a.v += b.vSum; a.hr += b.hrSum; a.n += b.n
            } else {
                c.v += b.vSum; c.hr += b.hrSum; c.n += b.n
            }
        }
        guard a.n > 0, c.n > 0, a.hr > 0, c.hr > 0 else { return nil }
        let ef1 = (a.v / Double(a.n)) / (a.hr / Double(a.n))
        let ef2 = (c.v / Double(c.n)) / (c.hr / Double(c.n))
        guard ef1 > 0, ef1.isFinite, ef2.isFinite else { return nil }
        return (ef1 - ef2) / ef1 * 100
    }

    // MARK: Private

    private func isValid(_ s: CardiacDriftSample, v30: Double) -> Bool {
        if s.cadenceLockSuspected { return false }
        if s.movingElapsedSec < Self.warmupSec { return false }
        if !v30.isFinite || v30 < Self.minSpeedMps { return false }
        if let target = targetSpeedMps, v30 < target * Self.targetSpeedRatio { return false }
        if let g = s.gradePercent {
            // 非有限坡度視為異常樣本排除（nil 才代表「坡度不可用、不套用規則」）
            guard g.isFinite, abs(g) <= Self.maxAbsGradePercent else { return false }
        }
        return true
    }

    private mutating func evaluateBaselineIfNeeded(at elapsed: Double) {
        guard !baseline.isEstablished,
              elapsed >= Self.baselineWindowEndSec,
              baseline.validSampleCount >= Self.baselineMinSamples,
              baseline.baseHRSum > 0 else { return }
        let n = Double(baseline.validSampleCount)
        let ef = (baseline.baseSpeedSum / n) / (baseline.baseHRSum / n)
        guard ef.isFinite, ef > 0 else { return }
        baseline.efBase        = ef
        baseline.isEstablished = true
        lastRollingAt          = elapsed
    }

    private mutating func evaluateRollingIfNeeded(at elapsed: Double) -> CardiacDriftEvaluation? {
        guard baseline.isEstablished, let efBase = baseline.efBase, efBase > 0, efBase.isFinite else { return nil }
        if lastRollingAt == nil { lastRollingAt = elapsed }   // 由 checkpoint 復原後的第一個樣本
        guard let lastAt = lastRollingAt, elapsed - lastAt >= Self.rollingIntervalSec else { return nil }
        lastRollingAt = elapsed

        let recent = rollingValid.filter { elapsed - $0.t < Self.rollingWindowSec }
        guard recent.count >= Self.rollingMinSamples else { return nil }
        let n      = Double(recent.count)
        let vMean  = recent.map { $0.v }.reduce(0, +) / n
        let hrMean = recent.map { $0.hr }.reduce(0, +) / n
        guard hrMean > 0 else { return nil }
        let efCurr = vMean / hrMean
        let drift  = (efBase - efCurr) / efBase * 100
        guard drift.isFinite else { return nil }
        records.append(CardiacDriftRecord(movingElapsedSec: elapsed, driftPercent: drift))
        baseline.latestDriftPercent = drift

        // 以下為提醒判定用的附加量，不影響上方既有 Drift% 紀錄行為
        let expectedHR = vMean / efBase
        let driftBpm   = hrMean - expectedHR
        let variance   = recent.map { ($0.v - vMean) * ($0.v - vMean) }.reduce(0, +) / n
        let cv         = vMean > 0 ? variance.squareRoot() / vMean : .infinity
        let mid        = elapsed - Self.rollingWindowSec / 2
        let firstHalf  = recent.filter { $0.t < mid }.map { $0.v }
        let secondHalf = recent.filter { $0.t >= mid }.map { $0.v }
        var halfRatio: Double?
        if !firstHalf.isEmpty, !secondHalf.isEmpty {
            let a = firstHalf.reduce(0, +) / Double(firstHalf.count)
            let b = secondHalf.reduce(0, +) / Double(secondHalf.count)
            if min(a, b) > 0 { halfRatio = abs(b - a) / min(a, b) }
        }
        let recentIntervalCount = recent.filter { elapsed - $0.t < Self.rollingIntervalSec }.count
        let latestAge = recent.map { $0.t }.max().map { elapsed - $0 } ?? .infinity
        let baseN = Double(baseline.validSampleCount)
        return CardiacDriftEvaluation(
            movingElapsedSec:            elapsed,
            driftPercent:                drift,
            driftBpm:                    driftBpm,
            efBase:                      efBase,
            baselineMeanHeartRate:       baseN > 0 ? baseline.baseHRSum / baseN : nil,
            baselineMeanSpeedMps:        baseN > 0 ? baseline.baseSpeedSum / baseN : nil,
            rollingMeanHeartRate:        hrMean,
            rollingMeanSpeedMps:         vMean,
            expectedHeartRate:           expectedHR,
            sampleCount:                 recent.count,
            speedCoefficientOfVariation: cv,
            halfSpeedChangeRatio:        halfRatio,
            recentIntervalSampleCount:   recentIntervalCount,
            latestSampleAgeSec:          latestAge)
    }
}
