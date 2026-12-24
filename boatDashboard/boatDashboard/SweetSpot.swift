import Foundation

// MARK: - Input Point

/// 甜蜜點計算用的逐秒樣本值型別。`PendingDataPoint` 與 `ActivityDataPoint` 皆可轉入，
/// 讓純邏輯核心不依賴 SwiftData 或 UI。
struct SweetSpotDataPoint: Equatable {
    var timestamp: Date
    var speedKmh: Double
    var heartRateBpm: Int
    var powerWatts: Int?

    init(timestamp: Date, speedKmh: Double, heartRateBpm: Int, powerWatts: Int? = nil) {
        self.timestamp    = timestamp
        self.speedKmh     = speedKmh
        self.heartRateBpm = heartRateBpm
        self.powerWatts   = powerWatts
    }

    init(pending: PendingDataPoint) {
        self.init(timestamp: pending.timestamp,
                  speedKmh: pending.speedKmh,
                  heartRateBpm: pending.heartRateBpm,
                  powerWatts: pending.powerWatts)
    }

    init(activityPoint: ActivityDataPoint) {
        self.init(timestamp: activityPoint.timestamp,
                  speedKmh: activityPoint.speedKmh,
                  heartRateBpm: activityPoint.heartRateBpm,
                  powerWatts: activityPoint.powerWatts)
    }
}

// MARK: - Per-Session Sample

/// 單場訓練萃取出的輸出甜蜜點樣本（純邏輯結果，序列化存入 `DragonBoatActivity.sweetSpotSampleJSON`）。
///
/// ## 方法與假設
/// 1. **移動時間軸**：點位依時間戳排序；重複或倒退時間戳略過；相鄰點間隔 > 5 秒視為暫停，
///    不累加進移動時間（停紅燈 / 補水站不會稀釋時長或覆蓋率）。
/// 2. **最短時長與熱身排除**：總移動時間須 ≥ 20 分鐘；排除前 10 分鐘熱身（心率尚未穩定），
///    剩餘移動時間切為等長的前、後半。
/// 3. **有效點**：心率須在 40…220 bpm；跑步速度須在 1.0…8.0 m/s；公路車功率須在 20…1200 W
///    （無功率計的公路車場次不產生樣本）。
/// 4. **覆蓋與穩定度**：前後半各自有效點須 ≥ 240 筆且覆蓋率（有效點 / 該半秒數）≥ 0.6；
///    熱身後輸出的變異係數（CV）> 0.35 視為間歇 / 劇烈忽快忽慢課表，直接排除。
/// 5. **效率因子與解耦（Aerobic Decoupling）**：
///    `EF = 平均輸出 / 平均心率`（跑步輸出為速度 m/s；公路車為功率 W）。
///    `decoupling% = (EF前 − EF後) / EF前 × 100`。
///    正值代表「同樣輸出下，後半心率變高了（效率下降）」。超出 -20%…+40% 視為感測異常，排除。
/// 6. **摘要指標基準**：`avgHeartRate`、`avgPaceSecPerKm`、`avgPowerWatts` 皆以**熱身後有效點**計算，
///    確保心率 / 輸出水準與用來衡量 decoupling 的有氧主段一致，不被低強度熱身段拉低。
/// 7. **品質權重 `qualityWeight` (0…1)**：由覆蓋率、輸出穩定度、總時長三項相乘：
///    - 覆蓋分數 = `0.5 + 0.5 × clamp((coverageRatio − 0.6) / 0.4, 0, 1)`（0.6 → 0.5，1.0 → 1.0）
///    - 穩定分數 = `clamp(1.0 − max(0, CV − 0.05) / 0.30 × 0.70, 0.3, 1.0)`（CV ≤ 0.05 → 1.0，CV = 0.35 → 0.3）
///    - 時長分數 = `0.5 + 0.5 × clamp((durationMin − 20) / 40, 0, 1)`（20 分 → 0.5，≥ 60 分 → 1.0）
///    - `qualityWeight = clamp(覆蓋 × 穩定 × 時長, 0.05, 1.0)`
struct SweetSpotSample: Codable, Equatable {
    static let minMovingDurationSec: Double    = 20 * 60
    static let warmupDurationSec: Double       = 10 * 60
    static let pauseGapThresholdSec: Double    = 5.0
    static let minHalfValidSamples: Int        = 240
    static let minHalfCoverageRatio: Double    = 0.6
    static let validHeartRateRange             = 40...220
    static let validRunSpeedMpsRange           = 1.0...8.0
    static let validCyclingPowerWattsRange     = 20...1200
    static let validDecouplingPercentRange     = -20.0...40.0
    static let runawayDecouplingThreshold: Double = 5.0
    static let maxOutputCV: Double             = 0.35

    var mode: SportMode
    var startedAt: Date
    /// 總移動時間（分鐘，不含 > 5 秒暫停間隔）
    var durationMin: Double
    /// 熱身後有效點的平均心率（bpm）
    var avgHeartRate: Double
    /// 跑步熱身後平均配速（秒/公里）；公路車為 nil
    var avgPaceSecPerKm: Double?
    /// 公路車熱身後平均功率（W）；跑步為 nil
    var avgPowerWatts: Double?
    /// (EF前 − EF後) / EF前 × 100；正值代表同輸出下後半心率上升
    var decouplingPercent: Double
    /// decoupling > 5% 視為飄移失控（超過該時長可穩定負荷的甜蜜點）
    var isDriftRunaway: Bool
    var firstHalfAvgHR: Double
    var secondHalfAvgHR: Double
    /// 前半平均輸出（跑步 m/s、公路車 W）
    var firstHalfOutput: Double
    /// 後半平均輸出（跑步 m/s、公路車 W）
    var secondHalfOutput: Double
    /// 熱身後有效點總數（前半 + 後半）
    var validSampleCount: Int
    /// 熱身後有效點覆蓋率（0…1）
    var coverageRatio: Double
    /// 樣本可信度權重（0…1）
    var qualityWeight: Double

    /// 由 `PendingDataPoint` 陣列萃取（場次儲存時使用）
    static func extract(mode: SportMode,
                        startedAt: Date,
                        pendingPoints: [PendingDataPoint]) -> SweetSpotSample? {
        extract(mode: mode, startedAt: startedAt, points: pendingPoints.map(SweetSpotDataPoint.init(pending:)))
    }

    /// 由 SwiftData `ActivityDataPoint` 陣列萃取（舊紀錄 backfill 時使用）
    static func extract(mode: SportMode,
                        startedAt: Date,
                        activityPoints: [ActivityDataPoint]) -> SweetSpotSample? {
        extract(mode: mode, startedAt: startedAt, points: activityPoints.map(SweetSpotDataPoint.init(activityPoint:)))
    }

    /// 核心純邏輯萃取入口。龍舟模式、時長不足、覆蓋不足、無功率計、間歇課表（CV 過高）或感測異常皆回 nil。
    static func extract(mode: SportMode,
                        startedAt: Date,
                        points: [SweetSpotDataPoint]) -> SweetSpotSample? {
        guard mode == .running || mode == .roadCycling else { return nil }
        guard !points.isEmpty else { return nil }

        // 1. 依時間戳排序，建立移動時間軸（略過重複 / 非有限時間戳，> 5 秒間隔視為暫停不累加）
        let sorted = points.sorted { $0.timestamp < $1.timestamp }
        var timeline: [(movingSec: Double, point: SweetSpotDataPoint)] = []
        timeline.reserveCapacity(sorted.count)

        var movingSec: Double = 0
        var prevTimestamp: Date? = nil
        for p in sorted {
            if let prev = prevTimestamp {
                let dt = p.timestamp.timeIntervalSince(prev)
                guard dt.isFinite, dt > 0 else { continue }   // 重複或倒退時間戳略過
                if dt <= pauseGapThresholdSec {
                    movingSec += dt
                }
                // dt > 5 秒：視為暫停，移動時間不前進，更新參考時間戳
                prevTimestamp = p.timestamp
            } else {
                prevTimestamp = p.timestamp
            }
            timeline.append((movingSec: movingSec, point: p))
        }

        guard let totalMovingSec = timeline.last?.movingSec,
              totalMovingSec.isFinite,
              totalMovingSec >= minMovingDurationSec else {
            return nil
        }

        // 2. 排除前 10 分鐘熱身，剩餘移動時間切前後半
        let postWarmupSec = totalMovingSec - warmupDurationSec
        let halfSec = postWarmupSec / 2.0
        guard postWarmupSec > 0, halfSec > 0 else { return nil }
        let midMovingSec = warmupDurationSec + halfSec

        var firstHR: [Double]  = []
        var firstOut: [Double] = []
        var secondHR: [Double]  = []
        var secondOut: [Double] = []

        for item in timeline where item.movingSec >= warmupDurationSec {
            guard let (hr, output) = validMetric(for: item.point, mode: mode) else { continue }
            if item.movingSec < midMovingSec {
                firstHR.append(hr)
                firstOut.append(output)
            } else {
                secondHR.append(hr)
                secondOut.append(output)
            }
        }

        // 3. 檢查前後半有效點數與覆蓋率
        guard firstHR.count >= minHalfValidSamples,
              secondHR.count >= minHalfValidSamples else { return nil }

        let firstCoverage  = Double(firstHR.count) / halfSec
        let secondCoverage = Double(secondHR.count) / halfSec
        guard firstCoverage >= minHalfCoverageRatio,
              secondCoverage >= minHalfCoverageRatio else { return nil }

        // 4. 計算前後半平均與效率因子 EF
        let firstAvgHR   = mean(firstHR)
        let secondAvgHR  = mean(secondHR)
        let firstAvgOut  = mean(firstOut)
        let secondAvgOut = mean(secondOut)
        guard firstAvgHR > 0, secondAvgHR > 0,
              firstAvgOut > 0, secondAvgOut > 0 else { return nil }

        let ef1 = firstAvgOut / firstAvgHR
        let ef2 = secondAvgOut / secondAvgHR
        guard ef1.isFinite, ef2.isFinite, ef1 > 0 else { return nil }

        let decoupling = (ef1 - ef2) / ef1 * 100.0
        guard decoupling.isFinite,
              validDecouplingPercentRange.contains(decoupling) else { return nil }

        // 5. 熱身後全程統計與輸出穩定度（CV）
        let allOut = firstOut + secondOut
        let allHR  = firstHR + secondHR
        let meanOut = mean(allOut)
        let meanHR  = mean(allHR)
        guard meanOut > 0, meanHR > 0 else { return nil }

        let variance = allOut.reduce(0.0) { $0 + ($1 - meanOut) * ($1 - meanOut) } / Double(allOut.count)
        let cv = variance.squareRoot() / meanOut
        guard cv.isFinite, cv <= maxOutputCV else { return nil }

        // 6. 品質權重（0…1）
        let durationMin   = totalMovingSec / 60.0
        let coverageRatio = min(1.0, Double(allHR.count) / postWarmupSec)
        let quality       = computeQualityWeight(coverageRatio: coverageRatio,
                                                 outputCV: cv,
                                                 durationMin: durationMin)

        let avgPaceSecPerKm: Double? = mode == .running ? (1000.0 / meanOut) : nil
        let avgPowerWatts: Double?   = mode == .roadCycling ? meanOut : nil

        return SweetSpotSample(
            mode:              mode,
            startedAt:         startedAt,
            durationMin:       durationMin,
            avgHeartRate:      meanHR,
            avgPaceSecPerKm:   avgPaceSecPerKm,
            avgPowerWatts:     avgPowerWatts,
            decouplingPercent: decoupling,
            isDriftRunaway:    decoupling > runawayDecouplingThreshold,
            firstHalfAvgHR:    firstAvgHR,
            secondHalfAvgHR:   secondAvgHR,
            firstHalfOutput:   firstAvgOut,
            secondHalfOutput:  secondAvgOut,
            validSampleCount:  allHR.count,
            coverageRatio:     coverageRatio,
            qualityWeight:     quality
        )
    }

    // MARK: Private

    private static func validMetric(for p: SweetSpotDataPoint, mode: SportMode) -> (hr: Double, output: Double)? {
        guard validHeartRateRange.contains(p.heartRateBpm) else { return nil }
        switch mode {
        case .running:
            guard p.speedKmh.isFinite else { return nil }
            let mps = p.speedKmh / 3.6
            guard validRunSpeedMpsRange.contains(mps) else { return nil }
            return (Double(p.heartRateBpm), mps)
        case .roadCycling:
            guard let watts = p.powerWatts,
                  validCyclingPowerWattsRange.contains(watts) else { return nil }
            return (Double(p.heartRateBpm), Double(watts))
        case .dragonBoat:
            return nil
        }
    }

    private static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    /// 覆蓋率 × 輸出穩定度 × 時長合成品質權重（公式詳見型別註解）
    static func computeQualityWeight(coverageRatio: Double, outputCV: Double, durationMin: Double) -> Double {
        let covNorm   = clamp((coverageRatio - minHalfCoverageRatio) / (1.0 - minHalfCoverageRatio), 0, 1)
        let covScore  = 0.5 + 0.5 * covNorm
        let stabScore = clamp(1.0 - max(0.0, outputCV - 0.05) / (maxOutputCV - 0.05) * 0.70, 0.3, 1.0)
        let durNorm   = clamp((durationMin - 20.0) / 40.0, 0, 1)
        let durScore  = 0.5 + 0.5 * durNorm
        return clamp(covScore * stabScore * durScore, 0.05, 1.0)
    }
}

// MARK: - Persistence Envelope

/// 寫入 `DragonBoatActivity.sweetSpotSampleJSON` 的封裝。
/// `sample == nil` 代表「此活動已以目前版本計算過、但不合格」，避免舊紀錄每次重算；
/// 當 `version < currentVersion`（演算法升級）時 backfill 會自動重算。
struct SweetSpotSampleEnvelope: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var sample: SweetSpotSample?

    init(version: Int = SweetSpotSampleEnvelope.currentVersion, sample: SweetSpotSample?) {
        self.version = version
        self.sample  = sample
    }

    var isCurrentVersion: Bool { version == Self.currentVersion }

    func encodedJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try? encoder.encode(self)
    }

    static func decode(_ data: Data) -> SweetSpotSampleEnvelope? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(SweetSpotSampleEnvelope.self, from: data)
    }
}

// MARK: - Cross-Session Estimate Models

enum SweetSpotConfidence: String, Codable, Equatable {
    case low
    case medium
    case high
}

enum SweetSpotTrendDirection: String, Codable, Equatable {
    case up
    case down
    case flat
}

struct SweetSpotTrend: Equatable {
    /// 近期（≤ 60 天）與更早（> 60 天）在 60 分鐘推估值的差（正值代表上升 / 進步）
    var delta: Double
    var direction: SweetSpotTrendDirection
    var recentCount: Int
    var earlierCount: Int
}

struct SweetSpotCapQuery: Equatable {
    var bpm: Double
    var lower: Double
    var upper: Double
    /// 實際套用的半寬（已含外推加寬，未受生理上下界裁切）
    var halfWidth: Double
}

struct SweetSpotPowerCapQuery: Equatable {
    var watts: Double
    var lower: Double
    var upper: Double
    var halfWidth: Double
}

/// 公路車功率版甜蜜點曲線（≥ 6 場有功率計樣本才建立）。
///
/// ## 假設與公式
/// - 每場隱含可持續功率：`y_p = avgPower × (1 + clamp(0.01 × (5 − decoupling), -0.08, +0.08))`
///   （decoupling = 5% → 剛好等於該場平均功率；0% 很穩 → +5%；10% 失控 → -5%）。
/// - 曲線：`cap_P(D) = a_P − b_P × log2(D / 60)`，斜率向先驗（每加倍時長約降 8% 功率）做 ridge 收縮。
/// - 60 分鐘可持續功率近似 FTP，但由日常訓練推估而來，並非實測 FTP。
struct SweetSpotPowerCurve: Equatable {
    var intercept60W: Double
    var slopePerDoublingW: Double
    var halfWidthW: Double
    var sampleCount: Int
    var durationRangeMin: ClosedRange<Double>
    var trend: SweetSpotTrend?

    func cap(forDurationMin durationMin: Double) -> SweetSpotPowerCapQuery {
        let d = clamp(durationMin.isFinite ? durationMin : 60, 10, 600)
        let x = log2(d / 60.0)
        let center = clamp(intercept60W - slopePerDoublingW * x, 20, 1000)
        let extrap = extrapolationDoublings(durationMin: d, observedRange: durationRangeMin)
        let extraW = min(20.0, extrap * max(6.0, intercept60W * 0.04))
        let hw = min(50.0, halfWidthW + extraW)
        return SweetSpotPowerCapQuery(
            watts:     center,
            lower:     max(20.0, center - hw),
            upper:     min(1200.0, center + hw),
            halfWidth: hw
        )
    }
}

struct SweetSpotEstimate: Equatable {
    var mode: SportMode
    /// 60 分鐘推估心率上限（曲線截距 `a`）
    var intercept60Bpm: Double
    /// 時長每加倍的心率上限下降量（曲線斜率 `b`，bpm / doubling）
    var slopePerDoublingBpm: Double
    /// 觀測時長範圍內的不確定半寬（bpm，3…15）
    var halfWidthBpm: Double
    var confidence: SweetSpotConfidence
    var sampleCount: Int
    var latestSampleDate: Date
    var durationRangeMin: ClosedRange<Double>
    var trend: SweetSpotTrend?
    /// 公路車功率曲線（僅 `.roadCycling` 且 ≥ 6 場功率樣本時有值；跑步恆為 nil）
    var powerCurve: SweetSpotPowerCurve?

    /// 查詢指定時長（分鐘）的推估心率上限與信賴區間。查詢超出歷史時長範圍時自動加寬區間。
    func cap(forDurationMin durationMin: Double) -> SweetSpotCapQuery {
        let d = clamp(durationMin.isFinite ? durationMin : 60, 10, 600)
        let x = log2(d / 60.0)
        let center = clamp(intercept60Bpm - slopePerDoublingBpm * x, 80, 220)
        let extrap = extrapolationDoublings(durationMin: d, observedRange: durationRangeMin)
        let extra  = min(6.0, extrap * 4.0)
        let hw     = min(18.0, halfWidthBpm + extra)
        return SweetSpotCapQuery(
            bpm:       center,
            lower:     max(40.0, center - hw),
            upper:     min(220.0, center + hw),
            halfWidth: hw
        )
    }
}

enum SweetSpotEstimateResult: Equatable {
    case insufficient(neededCount: Int, currentCount: Int)
    case available(SweetSpotEstimate)

    var estimate: SweetSpotEstimate? {
        if case let .available(e) = self { return e }
        return nil
    }
}

// MARK: - Cross-Session Estimator

/// 跨場輸出甜蜜點推估器（透明統計方法，非黑箱 ML）。
///
/// ## 數學模型與假設
/// 1. **單場隱含上限**：
///    `y_i = avgHR_i + clamp(0.8 × (5 − decoupling_i), -8, +8)` bpm。
///    當 `decoupling == 5%` 時，隱含上限即該場平均心率；若很穩（0%）推估上限高約 4 bpm；
///    若後半明顯失控（10%）推估上限低約 4 bpm。
/// 2. **時長—上限曲線**：
///    `cap(D) = a − b × log2(D / 60)`（`D` 為分鐘）。時間每加倍，能穩穩維持的心率上限會下降約 `b` bpm。
/// 3. **加權最小平方 + 斜率 Ridge 收縮**：
///    - 權重 `w_i = qualityWeight × durationFactor × recencyFactor`
///      - `durationFactor = clamp(sqrt(D / 60), 0.5, 1.5)`（長距離樣本訊號更強）
///      - `recencyFactor = 0.5^(ageDays / 90)`（90 天半衰期，反映近期體能）
///    - 對斜率 `b` 加入向先驗 `b0 = 6.0` bpm/倍的 ridge 懲罰（`lambda = 2.0`）：
///      樣本少或時長集中在單一長度時，斜率貼近先驗不會亂翹；樣本多且長短分散時由實測資料主導。
///    - 限制 `b ∈ [0, 15]`、`a ∈ [100, 200]`。
/// 4. **區間寬度**：
///    由加權殘差標準差 `sd` 與樣本數 `n` 計算：`halfWidth = clamp((1.25 × sd + 10) / sqrt(n / 2), 3, 15)`。
///    樣本越多、殘差越小，區間越窄；查詢時長超出歷史觀測範圍時每外推 1 倍加寬 4 bpm（上限 +6）。
/// 5. **信心度分級**：
///    - `low`：3–5 場
///    - `high`：≥ 12 場，且時長分散（最大 − 最小 ≥ 25 分鐘 或 比值 ≥ 1.5），且最近 30 天內有樣本
///    - `medium`：6–11 場，或 ≥ 12 場但缺乏時長分散 / 近期樣本
/// 6. **趨勢**：
///    近期（≤ 60 天）與更早（> 60 天）各有 ≥ 3 場時，分別推估 60 分鐘上限並取差值；
///    心率 `|delta| < 1.5 bpm` 判為持平（功率 `|delta| < 5 W` 判為持平）；任一組不足 3 場輸出 nil。
enum SweetSpotEstimator {
    static let minSampleCount: Int             = 3
    static let minPowerSampleCount: Int        = 6
    static let priorSlopeBpm: Double           = 6.0
    static let ridgeLambda: Double             = 2.0
    static let slopeBpmRange                   = 0.0...15.0
    static let interceptBpmRange               = 100.0...200.0
    static let halfWidthBpmRange               = 3.0...15.0
    static let recencyHalfLifeDays: Double     = 90.0
    static let trendRecentWindowDays: Double   = 60.0
    static let trendMinGroupCount: Int         = 3
    static let hrTrendFlatThresholdBpm: Double = 1.5
    static let powerTrendFlatThresholdW: Double = 5.0
    static let highConfidenceMinSamples: Int   = 12
    static let highConfidenceRecentDays: Double = 30.0
    static let highConfidenceMinSpreadMin: Double = 25.0
    static let highConfidenceMinSpreadRatio: Double = 1.5

    static func estimate(samples: [SweetSpotSample],
                         mode: SportMode,
                         now: Date = Date()) -> SweetSpotEstimateResult {
        guard mode == .running || mode == .roadCycling else {
            return .insufficient(neededCount: minSampleCount, currentCount: 0)
        }

        let valid = filterValid(samples: samples, mode: mode, now: now)
        guard valid.count >= minSampleCount else {
            return .insufficient(neededCount: minSampleCount - valid.count, currentCount: valid.count)
        }

        // 心率曲線擬合
        let hrPoints = valid.compactMap { sample -> WeightedPoint? in
            let w = sampleWeight(sample, now: now)
            guard w.isFinite, w > 0 else { return nil }
            let y = impliedHeartRateCap(sample)
            guard y.isFinite else { return nil }
            let x = log2(sample.durationMin / 60.0)
            return WeightedPoint(x: x, y: y, w: w)
        }
        guard hrPoints.count >= minSampleCount else {
            return .insufficient(neededCount: minSampleCount - hrPoints.count, currentCount: hrPoints.count)
        }

        let hrFit = fitRidgeLine(points: hrPoints,
                                 priorSlope: priorSlopeBpm,
                                 lambda: ridgeLambda,
                                 slopeRange: slopeBpmRange,
                                 interceptRange: interceptBpmRange)
        let halfWidth = clamp((1.25 * hrFit.weightedResidualSD + 10.0) / sqrt(Double(hrPoints.count) / 2.0),
                              halfWidthBpmRange.lowerBound,
                              halfWidthBpmRange.upperBound)

        let durations = valid.map(\.durationMin)
        let minDur = durations.min() ?? 20
        let maxDur = durations.max() ?? 20
        let latestDate = valid.map(\.startedAt).max() ?? now

        let confidence = classifyConfidence(sampleCount: valid.count,
                                            minDurationMin: minDur,
                                            maxDurationMin: maxDur,
                                            latestSampleDate: latestDate,
                                            now: now)

        let hrTrend = computeHeartRateTrend(samples: valid, now: now)
        let powerCurve: SweetSpotPowerCurve? = mode == .roadCycling
            ? fitPowerCurve(samples: valid, now: now)
            : nil

        return .available(SweetSpotEstimate(
            mode:                mode,
            intercept60Bpm:      hrFit.intercept,
            slopePerDoublingBpm: hrFit.slope,
            halfWidthBpm:        halfWidth,
            confidence:          confidence,
            sampleCount:         valid.count,
            latestSampleDate:    latestDate,
            durationRangeMin:    minDur...maxDur,
            trend:               hrTrend,
            powerCurve:          powerCurve
        ))
    }

    // MARK: Core formulas (exposed internally for direct testing)

    /// 單場隱含心率上限（bpm）
    static func impliedHeartRateCap(_ sample: SweetSpotSample) -> Double {
        let adj = clamp(0.8 * (5.0 - sample.decouplingPercent), -8.0, 8.0)
        return sample.avgHeartRate + adj
    }

    /// 單場隱含可持續功率（W）
    static func impliedPowerCap(avgPowerWatts: Double, decouplingPercent: Double) -> Double {
        let factor = 1.0 + clamp(0.01 * (5.0 - decouplingPercent), -0.08, 0.08)
        return avgPowerWatts * factor
    }

    /// 樣本權重 = qualityWeight × 時長因子 × 近期因子（半衰期 90 天）
    static func sampleWeight(_ sample: SweetSpotSample, now: Date) -> Double {
        let durationFactor = clamp(sqrt(sample.durationMin / 60.0), 0.5, 1.5)
        let ageDays = max(0.0, now.timeIntervalSince(sample.startedAt) / 86_400.0)
        let recencyFactor = pow(0.5, ageDays / recencyHalfLifeDays)
        return sample.qualityWeight * durationFactor * recencyFactor
    }

    static func classifyConfidence(sampleCount: Int,
                                   minDurationMin: Double,
                                   maxDurationMin: Double,
                                   latestSampleDate: Date,
                                   now: Date) -> SweetSpotConfidence {
        guard sampleCount >= 6 else { return .low }
        let spreadMin   = maxDurationMin - minDurationMin
        let spreadRatio = minDurationMin > 0 ? maxDurationMin / minDurationMin : 1.0
        let hasSpread   = spreadMin >= highConfidenceMinSpreadMin || spreadRatio >= highConfidenceMinSpreadRatio
        let latestAgeDays = max(0.0, now.timeIntervalSince(latestSampleDate) / 86_400.0)
        let hasRecent   = latestAgeDays <= highConfidenceRecentDays
        if sampleCount >= highConfidenceMinSamples && hasSpread && hasRecent {
            return .high
        }
        return .medium
    }

    // MARK: Private

    private struct WeightedPoint {
        var x: Double
        var y: Double
        var w: Double
    }

    private struct LineFit {
        var intercept: Double
        var slope: Double
        var weightedResidualSD: Double
    }

    private static func filterValid(samples: [SweetSpotSample],
                                    mode: SportMode,
                                    now: Date) -> [SweetSpotSample] {
        samples.filter { s in
            s.mode == mode &&
            s.durationMin.isFinite && s.durationMin >= 20 && s.durationMin <= 1_440 &&
            s.avgHeartRate.isFinite && s.avgHeartRate >= 40 && s.avgHeartRate <= 220 &&
            s.decouplingPercent.isFinite && SweetSpotSample.validDecouplingPercentRange.contains(s.decouplingPercent) &&
            s.qualityWeight.isFinite && s.qualityWeight > 0 && s.qualityWeight <= 1 &&
            s.startedAt <= now
        }
    }

    /// 擬合 `y ≈ a − b × x`，對斜率 `b` 向 `priorSlope` 做 ridge 收縮。
    private static func fitRidgeLine(points: [WeightedPoint],
                                     priorSlope: Double,
                                     lambda: Double,
                                     slopeRange: ClosedRange<Double>,
                                     interceptRange: ClosedRange<Double>) -> LineFit {
        let totalW = points.reduce(0.0) { $0 + $1.w }
        guard totalW > 0, totalW.isFinite else {
            return LineFit(intercept: clamp(150, interceptRange.lowerBound, interceptRange.upperBound),
                           slope: clamp(priorSlope, slopeRange.lowerBound, slopeRange.upperBound),
                           weightedResidualSD: 0)
        }
        let xBar = points.reduce(0.0) { $0 + $1.w * $1.x } / totalW
        let yBar = points.reduce(0.0) { $0 + $1.w * $1.y } / totalW

        var sxx = 0.0
        var sxy = 0.0
        for p in points {
            let dx = p.x - xBar
            let dy = p.y - yBar
            sxx += p.w * dx * dx
            sxy += p.w * dx * dy
        }

        let denom = sxx + lambda
        let rawSlope = denom > 0 ? (-sxy + lambda * priorSlope) / denom : priorSlope
        let slope = clamp(rawSlope.isFinite ? rawSlope : priorSlope, slopeRange.lowerBound, slopeRange.upperBound)
        let rawIntercept = yBar + slope * xBar
        let intercept = clamp(rawIntercept.isFinite ? rawIntercept : yBar,
                              interceptRange.lowerBound, interceptRange.upperBound)

        let rss = points.reduce(0.0) { acc, p in
            let pred = intercept - slope * p.x
            let r = p.y - pred
            return acc + p.w * r * r
        }
        let sd = sqrt(max(0.0, rss / totalW))
        return LineFit(intercept: intercept, slope: slope, weightedResidualSD: sd.isFinite ? sd : 0)
    }

    private static func computeHeartRateTrend(samples: [SweetSpotSample], now: Date) -> SweetSpotTrend? {
        let cutoff = now.addingTimeInterval(-trendRecentWindowDays * 86_400.0)
        let recent  = samples.filter { $0.startedAt >= cutoff }
        let earlier = samples.filter { $0.startedAt < cutoff }
        guard recent.count >= trendMinGroupCount, earlier.count >= trendMinGroupCount else { return nil }

        let recentPts = recent.compactMap { s -> WeightedPoint? in
            let w = sampleWeight(s, now: now)
            guard w > 0 else { return nil }
            return WeightedPoint(x: log2(s.durationMin / 60.0), y: impliedHeartRateCap(s), w: w)
        }
        let earlierPts = earlier.compactMap { s -> WeightedPoint? in
            let w = sampleWeight(s, now: now)
            guard w > 0 else { return nil }
            return WeightedPoint(x: log2(s.durationMin / 60.0), y: impliedHeartRateCap(s), w: w)
        }
        guard recentPts.count >= trendMinGroupCount, earlierPts.count >= trendMinGroupCount else { return nil }

        let recentFit  = fitRidgeLine(points: recentPts, priorSlope: priorSlopeBpm, lambda: ridgeLambda,
                                      slopeRange: slopeBpmRange, interceptRange: interceptBpmRange)
        let earlierFit = fitRidgeLine(points: earlierPts, priorSlope: priorSlopeBpm, lambda: ridgeLambda,
                                      slopeRange: slopeBpmRange, interceptRange: interceptBpmRange)
        let delta = recentFit.intercept - earlierFit.intercept
        guard delta.isFinite else { return nil }
        return SweetSpotTrend(delta: delta,
                              direction: classifyTrend(delta: delta, flatThreshold: hrTrendFlatThresholdBpm),
                              recentCount: recent.count,
                              earlierCount: earlier.count)
    }

    private static func fitPowerCurve(samples: [SweetSpotSample], now: Date) -> SweetSpotPowerCurve? {
        let powerSamples = samples.filter { s in
            guard let p = s.avgPowerWatts, p.isFinite else { return false }
            return p >= Double(SweetSpotSample.validCyclingPowerWattsRange.lowerBound)
                && p <= Double(SweetSpotSample.validCyclingPowerWattsRange.upperBound)
        }
        guard powerSamples.count >= minPowerSampleCount else { return nil }

        let pts = powerSamples.compactMap { s -> WeightedPoint? in
            guard let p = s.avgPowerWatts else { return nil }
            let w = sampleWeight(s, now: now)
            guard w > 0 else { return nil }
            let y = impliedPowerCap(avgPowerWatts: p, decouplingPercent: s.decouplingPercent)
            return WeightedPoint(x: log2(s.durationMin / 60.0), y: y, w: w)
        }
        guard pts.count >= minPowerSampleCount else { return nil }

        let meanY = pts.reduce(0.0) { $0 + $1.y } / Double(pts.count)
        let priorSlopeW = 0.08 * meanY
        let maxSlopeW   = max(10.0, 0.25 * meanY)
        let fit = fitRidgeLine(points: pts,
                               priorSlope: priorSlopeW,
                               lambda: ridgeLambda,
                               slopeRange: 0.0...maxSlopeW,
                               interceptRange: 30.0...800.0)

        let halfWidthW = clamp((1.25 * fit.weightedResidualSD + 0.06 * fit.intercept) / sqrt(Double(pts.count) / 2.0),
                               5.0, 40.0)
        let durs = powerSamples.map(\.durationMin)
        let minD = durs.min() ?? 20
        let maxD = durs.max() ?? 20

        let powerTrend = computePowerTrend(samples: powerSamples, now: now)
        return SweetSpotPowerCurve(
            intercept60W:      fit.intercept,
            slopePerDoublingW: fit.slope,
            halfWidthW:        halfWidthW,
            sampleCount:       powerSamples.count,
            durationRangeMin:  minD...maxD,
            trend:             powerTrend
        )
    }

    private static func computePowerTrend(samples: [SweetSpotSample], now: Date) -> SweetSpotTrend? {
        let cutoff = now.addingTimeInterval(-trendRecentWindowDays * 86_400.0)
        let recent  = samples.filter { $0.startedAt >= cutoff }
        let earlier = samples.filter { $0.startedAt < cutoff }
        guard recent.count >= trendMinGroupCount, earlier.count >= trendMinGroupCount else { return nil }

        func fitGroup(_ group: [SweetSpotSample]) -> Double? {
            let pts = group.compactMap { s -> WeightedPoint? in
                guard let p = s.avgPowerWatts else { return nil }
                let w = sampleWeight(s, now: now)
                guard w > 0 else { return nil }
                return WeightedPoint(x: log2(s.durationMin / 60.0),
                                     y: impliedPowerCap(avgPowerWatts: p, decouplingPercent: s.decouplingPercent),
                                     w: w)
            }
            guard pts.count >= trendMinGroupCount else { return nil }
            let meanY = pts.reduce(0.0) { $0 + $1.y } / Double(pts.count)
            let fit = fitRidgeLine(points: pts,
                                   priorSlope: 0.08 * meanY,
                                   lambda: ridgeLambda,
                                   slopeRange: 0.0...max(10.0, 0.25 * meanY),
                                   interceptRange: 30.0...800.0)
            return fit.intercept
        }

        guard let r = fitGroup(recent), let e = fitGroup(earlier) else { return nil }
        let delta = r - e
        guard delta.isFinite else { return nil }
        return SweetSpotTrend(delta: delta,
                              direction: classifyTrend(delta: delta, flatThreshold: powerTrendFlatThresholdW),
                              recentCount: recent.count,
                              earlierCount: earlier.count)
    }

    private static func classifyTrend(delta: Double, flatThreshold: Double) -> SweetSpotTrendDirection {
        if abs(delta) < flatThreshold { return .flat }
        return delta > 0 ? .up : .down
    }
}

// MARK: - In-Race Sweet Spot Alert Engine

struct SweetSpotAlertConfig: Equatable {
    var isEnabled: Bool                   = true
    /// 開賽後前 10 分鐘不觸發（熱身期）
    var minMovingSec: Double              = 600
    /// 有賽事計畫總時長時，最後 10 分鐘（0 < 剩餘 ≤ 600 秒）不打擾衝刺；超過計畫總時長後視為無計畫恢復提醒
    var endCutoffRemainingSec: Double     = 600
    /// 心率滾動平均視窗（秒）
    var rollingWindowSec: Double          = 60
    /// 60 秒內至少需 45 筆有效心率
    var minRollingSamples: Int            = 45
    /// 最新一筆有效心率距今上限（秒）；超過視為斷線
    var maxLatestSampleAgeSec: Double     = 15
    /// 評估週期（秒）
    var evaluationIntervalSec: Double     = 30
    /// 連續達標次數（30 秒 × 2 次 ≈ 持續 1 分鐘超標）
    var requiredConsecutive: Int          = 2
    /// 播報後冷卻（移動時間，秒）
    var cooldownSec: Double               = 600
    /// 高心率警報（跑步）或超功率警戒（公路車）播報後的安全抑制窗（秒）
    var safetySuppressionSec: Double      = 180
    /// 區間半寬套用到觸發餘量的上限（bpm）：margin = min(halfWidth, 5)
    var maxMarginBpm: Double              = 5.0
    /// 無計畫總時長時，預設假設還需維持 45 分鐘
    var defaultRemainingMin: Double       = 45.0
    /// horizon 合法範圍（分鐘）
    var horizonRangeMin: ClosedRange<Double> = 30.0...240.0

    init(isEnabled: Bool = true) {
        self.isEnabled = isEnabled
    }
}

enum SweetSpotAlertSuppression: String, Equatable {
    case disabled
    case noEstimate
    case warmup
    case finalStretch
    case notDue
    case noData
    case withinCap
    case suppressedBySafetyAlert
    case suppressedByAdvisory
    case insufficientSustained
    case cooldown
}

struct SweetSpotAlertDecision: Equatable {
    var kind: InRaceAdvisoryKind = .sweetSpot
    var priority: AnnouncementPriority { kind.priority }
    var shouldAnnounce: Bool
    var suppression: SweetSpotAlertSuppression?
    var rollingAvgHR: Double?
    var capBpm: Double?
    var horizonMin: Double?
    var consecutiveCount: Int
    var movingElapsedSec: Double
}

/// checkpoint 持久化欄位（公路車獨立存放；跑步欄位併入 `CardiacDriftAlertPersistedState`）。
/// 連續計數與滾動視窗不持久化，復原後重新累積。
struct SweetSpotAlertPersistedState: Codable, Equatable {
    var lastAlertMovingSec: Double?
    var lastSafetyAlertMovingSec: Double?
    var lastAdvisoryMovingSec: Double?
    var lastAdvisoryKind: InRaceAdvisoryKind?

    init(lastAlertMovingSec: Double? = nil,
         lastSafetyAlertMovingSec: Double? = nil,
         lastAdvisoryMovingSec: Double? = nil,
         lastAdvisoryKind: InRaceAdvisoryKind? = nil) {
        self.lastAlertMovingSec       = lastAlertMovingSec
        self.lastSafetyAlertMovingSec = lastSafetyAlertMovingSec
        self.lastAdvisoryMovingSec    = lastAdvisoryMovingSec
        self.lastAdvisoryKind         = lastAdvisoryKind
    }

    private enum CodingKeys: String, CodingKey {
        case lastAlertMovingSec, lastSafetyAlertMovingSec
        case lastAdvisoryMovingSec, lastAdvisoryKind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastAlertMovingSec       = try? c.decodeIfPresent(Double.self, forKey: .lastAlertMovingSec)
        lastSafetyAlertMovingSec = try? c.decodeIfPresent(Double.self, forKey: .lastSafetyAlertMovingSec)
        lastAdvisoryMovingSec    = try? c.decodeIfPresent(Double.self, forKey: .lastAdvisoryMovingSec)
        lastAdvisoryKind         = try? c.decodeIfPresent(InRaceAdvisoryKind.self, forKey: .lastAdvisoryKind)
    }
}

/// 賽中輸出甜蜜點超限提醒引擎（純邏輯，1Hz 輸入）。
///
/// - 對應時長（horizon）= `clamp(max(剩餘分鐘, min(已跑分鐘, 60)), 30, 240)`；無計畫（或已超過計畫總時長）時剩餘視為 45 分鐘。
///   說明：看還要撐多久，但至少以已跑時長（最多 60 分鐘）作保底，避免快跑完時上限被短時長灌高而放任飆心率。
/// - 觸發條件：移動時間 ≥ 10 分鐘、（有計畫且尚未超過總時長時）剩餘 > 10 分鐘、近 60 秒有效心率（≥ 45 筆且最新 ≤ 15 秒前）
///   的滾動平均 > `cap(horizon) + min(halfWidth, 5)`（信心越低越保守）。
/// - 節流：每 30 秒評估一次，連續 2 次達標才播；播報後冷卻 10 分鐘（冷卻中計數持續累積，比照漂移引擎）。
/// - 抑制：高心率（跑步）或超功率（公路車）持續中或播報後 180 秒內抑制；另一 medium advisory（如心率漂移）
///   播報後 300 秒內抑制。抑制一律不消耗自身冷卻並重置連續計數，解除後重新累積避免過期誤報。
struct SweetSpotAlertEngine {
    let config: SweetSpotAlertConfig
    let estimate: SweetSpotEstimate?

    private(set) var consecutiveCount: Int = 0
    private(set) var lastAlertMovingSec: Double?
    private(set) var lastSafetyAlertMovingSec: Double?
    private var lastEvaluationMovingSec: Double?
    private var lastIngestedMovingSec: Double?
    private var hrSamples: [(t: Double, hr: Double)] = []

    init(config: SweetSpotAlertConfig = SweetSpotAlertConfig(),
         estimate: SweetSpotEstimate?,
         restored: SweetSpotAlertPersistedState? = nil) {
        self.config   = config
        self.estimate = estimate
        self.lastAlertMovingSec       = restored?.lastAlertMovingSec.flatMap { $0.isFinite ? $0 : nil }
        self.lastSafetyAlertMovingSec = restored?.lastSafetyAlertMovingSec.flatMap { $0.isFinite ? $0 : nil }
    }

    /// 暫停 / 繼續時呼叫：清空滾動視窗與連續計數（冷卻與安全抑制時間戳保留）
    mutating func resetForPause() {
        hrSamples.removeAll()
        consecutiveCount        = 0
        lastEvaluationMovingSec = nil
        lastIngestedMovingSec   = nil
    }

    /// 跑步高心率警報或公路車超功率警戒實際播報時呼叫，開啟 180 秒安全抑制窗
    mutating func noteSafetyAlert(atMovingSec t: Double) {
        guard t.isFinite, t >= 0 else { return }
        lastSafetyAlertMovingSec = t
    }

    /// 計算對應時長（分鐘）。`plannedTotalSec` 存在但 `movingSec >= total`（已超過計畫總時長）時視為無計畫。
    static func horizonMinutes(movingSec: Double,
                               plannedTotalSec: Double?,
                               defaultRemainingMin: Double = 45.0,
                               range: ClosedRange<Double> = 30.0...240.0) -> Double {
        let elapsedMin = max(0.0, movingSec / 60.0)
        let remainMin: Double
        if let total = plannedTotalSec, total.isFinite, total > 0, movingSec < total {
            remainMin = (total - movingSec) / 60.0
        } else {
            remainMin = defaultRemainingMin
        }
        let raw = max(remainMin, min(elapsedMin, 60.0))
        return clamp(raw, range.lowerBound, range.upperBound)
    }

    /// 1Hz 移動中樣本輸入（暫停中由呼叫端不餵並呼叫 `resetForPause()`）
    mutating func ingest(movingSec: Double,
                         heartRateBpm: Int?,
                         plannedTotalSec: Double? = nil,
                         isSafetyAlertSustained: Bool = false,
                         isSuppressedByOtherAdvisory: Bool = false) -> SweetSpotAlertDecision {
        guard movingSec.isFinite, movingSec >= 0 else {
            consecutiveCount = 0
            return makeDecision(0, rollingHR: nil, cap: nil, horizon: nil, suppression: .noData)
        }

        // 時間倒退：重設滾動視窗與連續計數
        if let lastIn = lastIngestedMovingSec, movingSec < lastIn {
            resetForPause()
        }
        lastIngestedMovingSec = movingSec

        // 維護最近 60 秒有效心率樣本（即使熱身期也先累積，滿 10 分鐘時立即有完整 60 秒視窗）
        if let hr = heartRateBpm, SweetSpotSample.validHeartRateRange.contains(hr) {
            hrSamples.append((t: movingSec, hr: Double(hr)))
        }
        // 先複製到 local：closure 若讀 self.config 會與 removeAll 修改 self.hrSamples 重疊存取（struct exclusivity）
        let rollingWindowSec = config.rollingWindowSec
        hrSamples.removeAll { movingSec - $0.t >= rollingWindowSec }

        guard config.isEnabled else {
            consecutiveCount        = 0
            lastEvaluationMovingSec = nil
            return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .disabled)
        }
        guard let estimate else {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .noEstimate)
        }
        guard movingSec >= config.minMovingSec else {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .warmup)
        }
        if let total = plannedTotalSec, total.isFinite, total > 0 {
            let remainingSec = total - movingSec
            // 僅 0 < 剩餘 <= endCutoff 進入最後衝刺靜音；已超過計畫總時長（movingSec >= total）視為無計畫恢復提醒
            if remainingSec > 0 && remainingSec <= config.endCutoffRemainingSec {
                consecutiveCount = 0
                return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .finalStretch)
            }
        }

        // 每 30 秒評估一次
        if let lastEval = lastEvaluationMovingSec {
            let gap = movingSec - lastEval
            if gap < config.evaluationIntervalSec {
                return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .notDue)
            }
            // 漏評過久（> 75 秒）：先重置連續計數
            if gap > config.evaluationIntervalSec * 2.5 {
                consecutiveCount = 0
            }
        }
        lastEvaluationMovingSec = movingSec

        // 檢查近 60 秒有效心率數量與新鮮度（斷線不觸發）
        guard hrSamples.count >= config.minRollingSamples,
              let latestT = hrSamples.last?.t else {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .noData)
        }
        let latestAge = movingSec - latestT
        guard latestAge.isFinite, latestAge >= 0, latestAge <= config.maxLatestSampleAgeSec else {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: nil, cap: nil, horizon: nil, suppression: .noData)
        }

        let rollingHR = hrSamples.reduce(0.0) { $0 + $1.hr } / Double(hrSamples.count)
        let horizon   = Self.horizonMinutes(movingSec: movingSec,
                                            plannedTotalSec: plannedTotalSec,
                                            defaultRemainingMin: config.defaultRemainingMin,
                                            range: config.horizonRangeMin)
        let capQuery  = estimate.cap(forDurationMin: horizon)
        let margin    = min(capQuery.halfWidth, config.maxMarginBpm)
        let threshold = capQuery.bpm + margin

        guard rollingHR > threshold else {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon, suppression: .withinCap)
        }

        // 安全警報（高心率 / 超功率）優先：重置計數、不消耗冷卻
        if isSafetyAlertSustained || isWithinSafetyWindow(movingSec) {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon,
                                suppression: .suppressedBySafetyAlert)
        }

        // 同窗建議型仲裁（如心率漂移播報後 300 秒內）：重置計數、不消耗冷卻
        if isSuppressedByOtherAdvisory {
            consecutiveCount = 0
            return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon,
                                suppression: .suppressedByAdvisory)
        }

        consecutiveCount += 1
        guard consecutiveCount >= config.requiredConsecutive else {
            return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon,
                                suppression: .insufficientSustained)
        }

        if let last = lastAlertMovingSec {
            let since = movingSec - last
            if since >= 0 && since < config.cooldownSec {
                return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon,
                                    suppression: .cooldown)
            }
        }

        lastAlertMovingSec = movingSec
        return makeDecision(movingSec, rollingHR: rollingHR, cap: capQuery.bpm, horizon: horizon, suppression: nil)
    }

    // MARK: Private

    private func isWithinSafetyWindow(_ t: Double) -> Bool {
        guard let safetyAt = lastSafetyAlertMovingSec else { return false }
        let since = t - safetyAt
        return since >= 0 && since < config.safetySuppressionSec
    }

    private func makeDecision(_ t: Double,
                              rollingHR: Double?,
                              cap: Double?,
                              horizon: Double?,
                              suppression: SweetSpotAlertSuppression?) -> SweetSpotAlertDecision {
        SweetSpotAlertDecision(
            shouldAnnounce:   suppression == nil,
            suppression:      suppression,
            rollingAvgHR:     rollingHR,
            capBpm:           cap,
            horizonMin:       horizon,
            consecutiveCount: consecutiveCount,
            movingElapsedSec: t
        )
    }
}

// MARK: - Copy / Text Helpers（純函式，可單元測試）

enum SweetSpotCopy {

    /// 樣本不足時的白話引導文案（不顯示任何假數字）
    static func insufficientMessage(mode: SportMode, neededCount: Int) -> String {
        let n = max(1, neededCount)
        switch mode {
        case .running:
            return "再跑 \(n) 場（20 分鐘以上）就能開始推估"
        case .roadCycling:
            return "再騎 \(n) 場（20 分鐘以上，需連接功率計）就能開始推估"
        case .dragonBoat:
            return "此模式目前不提供輸出甜蜜點推估"
        }
    }

    static func confidenceLabel(_ confidence: SweetSpotConfidence) -> String {
        switch confidence {
        case .low:    return "低"
        case .medium: return "中"
        case .high:   return "高"
        }
    }

    static func confidenceSummary(_ confidence: SweetSpotConfidence) -> String {
        switch confidence {
        case .low:
            return "樣本還少，建議先照區間下緣配速較保險"
        case .medium:
            return "已有一定參考性，累積長短距離後會更準"
        case .high:
            return "樣本充足且長短分布完整，參考度高"
        }
    }

    /// 心率上限趨勢文案；nil 時顯示資料不足提示，不製造假趨勢
    static func hrTrendDescription(_ trend: SweetSpotTrend?) -> String {
        guard let trend else {
            return "資料不足（近期與更早各滿 3 場後顯示）"
        }
        let rounded = Int(abs(trend.delta).rounded())
        switch trend.direction {
        case .up:
            return "近期上升約 +\(rounded) bpm（60 分鐘上限提升）"
        case .down:
            return "近期下降約 -\(rounded) bpm（留意疲勞或天氣影響）"
        case .flat:
            return "近期持平（60 分鐘上限穩定）"
        }
    }

    /// 公路車可持續功率趨勢文案；nil 時顯示資料不足提示
    static func powerTrendDescription(_ trend: SweetSpotTrend?) -> String {
        guard let trend else {
            return "資料不足（近期與更早各滿 3 場後顯示）"
        }
        let rounded = Int(abs(trend.delta).rounded())
        switch trend.direction {
        case .up:
            return "近期上升約 +\(rounded) W"
        case .down:
            return "近期下降約 -\(rounded) W"
        case .flat:
            return "近期持平"
        }
    }

    static let powerCurveTitle = "推估 60 分鐘可持續功率（近似 FTP，非實測）"

    /// 整數四捨五入顯示（非有限值回 "--"）
    static func roundedInt(_ value: Double) -> String {
        guard value.isFinite else { return "--" }
        return "\(Int(value.rounded()))"
    }
}

// MARK: - Math Helpers

private func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
    min(max(value, lower), upper)
}

private func extrapolationDoublings(durationMin: Double, observedRange: ClosedRange<Double>) -> Double {
    guard durationMin.isFinite, durationMin > 0,
          observedRange.lowerBound > 0, observedRange.upperBound > 0 else { return 0 }
    if durationMin < observedRange.lowerBound {
        return log2(observedRange.lowerBound / durationMin)
    }
    if durationMin > observedRange.upperBound {
        return log2(durationMin / observedRange.upperBound)
    }
    return 0
}
