import Foundation

// MARK: - Finish Time Estimator
// 跑步「預估完賽時間＋目標差值」（純邏輯，Foundation only，可單元測試）。
//
// - 時間基準：移動時間（暫停不計），與儀表板「移動時間」一致。
// - 距離基準：校正後有效距離（= rawDistance + 里程牌校正 offset），與儀表板主距離一致。
// - 近期配速：最近 `windowSec` 秒的樣本（移動時間, 校正後距離）首尾差，由呼叫端每秒餵入；
//   再與全程平均配速以固定權重混合（理由見 `windowPaceWeight`）。
// - 差值定義：`deltaSec = 預估完賽 − 目標時間`；**正 = 落後目標、負 = 領先目標**（UI 文案同此定義）。
// - 任何條件不足一律回傳 `.unavailable(原因)`，UI 顯示「計算中」，不報假數字。
// - 校正 / Undo 造成的有效距離跳變：呼叫端以 `shiftDistances(by:)` 將視窗內既有樣本整體平移同一量，
//   使視窗首尾差只反映實際跑動距離。

/// 預估不可用的原因（UI 一律顯示「計算中」；原因供測試與除錯）
enum FinishTimeUnavailableReason: Equatable {
    /// 場次未進行
    case notActive
    /// 暫停中
    case paused
    /// 目標距離或目標時間不合法（≤ 0、NaN、inf）
    case invalidTarget
    /// 輸入距離 / 移動時間不合法（NaN、inf、負值）
    case invalidInput
    /// 校正後距離未達 `minDistanceMeters`
    case distanceTooShort
    /// 視窗時間跨度或距離增量不足
    case insufficientSamples
    /// 視窗前後半配速差異過大（例如停下、走路、GPS 異常）
    case unstablePace
    /// 配速超出合理範圍
    case paceOutOfRange
}

/// 可用的預估結果
struct FinishTimePrediction: Equatable {
    /// 預估完賽時間（秒，移動時間基準）
    var predictedFinishSec: Double
    /// 預估完賽 − 目標時間（秒）。正 = 落後目標、負 = 領先目標
    var deltaSec: Double
    /// 已達 / 超過目標距離：預估 = 目前移動時間，不再外推
    var hasReachedTarget: Bool
    /// 視窗配速（秒/公里）；已達目標距離時為 nil
    var windowPaceSecPerKm: Double?
    /// 混合後用於外推的配速（秒/公里）；已達目標距離時為 nil
    var blendedPaceSecPerKm: Double?
}

enum FinishTimeEstimate: Equatable {
    case available(FinishTimePrediction)
    case unavailable(FinishTimeUnavailableReason)

    var prediction: FinishTimePrediction? {
        if case let .available(p) = self { return p }
        return nil
    }

    var unavailableReason: FinishTimeUnavailableReason? {
        if case let .unavailable(r) = self { return r }
        return nil
    }
}

// MARK: - Target

/// 本場次的完賽目標（時間 + 距離 + 距離來源）
struct FinishTimeTarget: Equatable {
    enum DistanceSource: Equatable {
        /// 補給計畫公告距離（`FuelingPlan.officialDistanceMeters`）
        case fuelingPlan
        /// 跑步設定的目標距離
        case preferences
    }

    var timeSec: Double
    var distanceMeters: Double
    var distanceSource: DistanceSource

    /// 目標距離優先序：補給計畫公告距離合法（有限且 > 0）時採用，否則用偏好設定的目標距離。
    /// 目標時間一律取偏好設定。
    static func resolve(planOfficialDistanceMeters: Double?, preferences: RunningPreferences) -> FinishTimeTarget {
        if let official = planOfficialDistanceMeters, official.isFinite, official > 0 {
            return FinishTimeTarget(timeSec: Double(preferences.targetFinishTimeSec),
                                    distanceMeters: official,
                                    distanceSource: .fuelingPlan)
        }
        return FinishTimeTarget(timeSec: Double(preferences.targetFinishTimeSec),
                                distanceMeters: preferences.targetDistanceMeters,
                                distanceSource: .preferences)
    }
}

// MARK: - Estimator

struct FinishTimeEstimator: Equatable {

    struct Sample: Equatable {
        /// 移動時間（秒）
        var movingSec: Double
        /// 校正後有效距離（公尺）
        var distanceMeters: Double
    }

    struct Input: Equatable {
        var effectiveDistanceMeters: Double
        var movingSec: Double
        var targetDistanceMeters: Double
        var targetTimeSec: Double
        var isActive: Bool
        var isPaused: Bool
    }

    // MARK: Constants

    /// 近期配速視窗（秒）。180 秒在 1Hz 下約 180 個樣本：足以平滑 GPS 抖動、補給站減速與短坡，
    /// 又能在 3 分鐘內反映體力下滑或加速。
    static let windowSec: Double = 180
    /// 視窗最小時間跨度（秒）：resume / 復原後至少累積 1 分鐘才開始預估
    static let minWindowSpanSec: Double = 60
    /// 視窗最小距離增量（公尺）：60 秒內 100m ≈ 10:00/km，低於此視為幾乎沒前進
    static let minWindowDistanceMeters: Double = 100
    /// 開始預估的最小校正後距離（公尺）：起跑擁擠與 GPS 收斂期的配速不具代表性
    static let minDistanceMeters: Double = 1000
    /// 視窗前後半配速比（慢 / 快）上限。1.8 可容納常見間歇（例如 4:00 快跑 / 6:30 慢跑，比值 ≈ 1.63，
    /// 且 90 秒半窗通常混合兩種強度，實際比值更低）；超過代表停下、走路或 GPS 跳點，預估不可信。
    static let maxHalfPaceRatio: Double = 1.8
    /// 合理配速範圍（秒/公里）：2:00–20:00/km。快於 2:00 必為 GPS 異常；慢於 20:00 等同步行停留
    static let paceRangeSecPerKm: ClosedRange<Double> = 120...1200
    /// 混合權重：外推配速 = 0.7 × 視窗配速 + 0.3 × 全程平均配速。
    /// 視窗配速反映「現在」的實力（後段掉速 / 加速），是剩餘距離的主要依據；
    /// 全程平均以 30% 權重壓低 3 分鐘視窗內坡道、補給站減速、GPS 漂移造成的預估跳動。
    static let windowPaceWeight: Double = 0.7
    /// 未經平移的距離倒退超過此值（公尺）視為異常（例如漏呼叫平移），清空樣本重新累積
    static let distanceRegressionToleranceMeters: Double = 0.5

    // MARK: State

    private(set) var samples: [Sample] = []

    init() {}

    // MARK: Mutations

    /// 餵入一個樣本（僅跑步中，由呼叫端每秒呼叫）。非有限 / 負值樣本忽略；
    /// 時間倒退或距離無故倒退時清空舊樣本再記錄；同一時間點以新值覆寫。超出視窗的舊樣本滑出。
    mutating func record(movingSec: Double, distanceMeters: Double) {
        guard movingSec.isFinite, distanceMeters.isFinite, movingSec >= 0, distanceMeters >= 0 else { return }
        if let last = samples.last {
            if movingSec < last.movingSec
                || distanceMeters < last.distanceMeters - Self.distanceRegressionToleranceMeters {
                samples.removeAll()
            } else if movingSec == last.movingSec {
                samples.removeLast()
            }
        }
        samples.append(Sample(movingSec: movingSec, distanceMeters: distanceMeters))
        let latest = movingSec
        samples.removeAll { latest - $0.movingSec > Self.windowSec }
    }

    /// 校正 / Undo 成功時呼叫：把視窗內所有樣本距離平移 `delta`（= 校正後 offset − 校正前 offset），
    /// 使距離跳變不進入視窗首尾差。非有限值忽略。
    mutating func shiftDistances(by delta: Double) {
        guard delta.isFinite, delta != 0 else { return }
        for i in samples.indices {
            samples[i].distanceMeters += delta
        }
    }

    /// 清空樣本（start / restore / resume / finish / discard）
    mutating func reset() {
        samples.removeAll()
    }

    // MARK: Estimate

    func estimate(_ input: Input) -> FinishTimeEstimate {
        Self.estimate(input, samples: samples)
    }

    static func estimate(_ input: Input, samples: [Sample]) -> FinishTimeEstimate {
        let target = input.targetDistanceMeters
        let targetTime = input.targetTimeSec
        guard target.isFinite, target > 0, targetTime.isFinite, targetTime > 0 else {
            return .unavailable(.invalidTarget)
        }
        let distance = input.effectiveDistanceMeters
        let moving = input.movingSec
        guard distance.isFinite, moving.isFinite, distance >= 0, moving >= 0 else {
            return .unavailable(.invalidInput)
        }
        guard input.isActive else { return .unavailable(.notActive) }
        guard !input.isPaused else { return .unavailable(.paused) }

        // 已達 / 超過目標距離：完賽時間即目前移動時間，不外推
        if distance >= target {
            return .available(FinishTimePrediction(predictedFinishSec: moving,
                                                   deltaSec: moving - targetTime,
                                                   hasReachedTarget: true,
                                                   windowPaceSecPerKm: nil,
                                                   blendedPaceSecPerKm: nil))
        }
        guard distance >= minDistanceMeters else { return .unavailable(.distanceTooShort) }

        // 視窗樣本
        guard let first = samples.first, let last = samples.last, samples.count >= 3 else {
            return .unavailable(.insufficientSamples)
        }
        let span = last.movingSec - first.movingSec
        let gained = last.distanceMeters - first.distanceMeters
        guard span.isFinite, gained.isFinite,
              span >= minWindowSpanSec, gained >= minWindowDistanceMeters else {
            return .unavailable(.insufficientSamples)
        }

        // 穩定度：以最接近時間中點的樣本切成前後半
        let midTime = (first.movingSec + last.movingSec) / 2
        guard let mid = samples.min(by: { abs($0.movingSec - midTime) < abs($1.movingSec - midTime) }),
              mid.movingSec > first.movingSec, last.movingSec > mid.movingSec else {
            return .unavailable(.insufficientSamples)
        }
        let d1 = mid.distanceMeters - first.distanceMeters
        let d2 = last.distanceMeters - mid.distanceMeters
        guard d1 > 0, d2 > 0 else { return .unavailable(.unstablePace) }
        let p1 = (mid.movingSec - first.movingSec) / d1 * 1000
        let p2 = (last.movingSec - mid.movingSec) / d2 * 1000
        guard p1.isFinite, p2.isFinite, max(p1, p2) / min(p1, p2) <= maxHalfPaceRatio else {
            return .unavailable(.unstablePace)
        }

        // 配速
        let windowPace  = span / gained * 1000
        let overallPace = moving / distance * 1000
        guard windowPace.isFinite, overallPace.isFinite,
              paceRangeSecPerKm.contains(windowPace), paceRangeSecPerKm.contains(overallPace) else {
            return .unavailable(.paceOutOfRange)
        }
        let blended = windowPaceWeight * windowPace + (1 - windowPaceWeight) * overallPace

        let remainingKm = (target - distance) / 1000
        let predicted = moving + remainingKm * blended
        guard predicted.isFinite, predicted >= 0 else { return .unavailable(.invalidInput) }
        return .available(FinishTimePrediction(predictedFinishSec: predicted,
                                               deltaSec: predicted - targetTime,
                                               hasReachedTarget: false,
                                               windowPaceSecPerKm: windowPace,
                                               blendedPaceSecPerKm: blended))
    }

    // MARK: Text

    /// 差值文案（`deltaSec` 正 = 落後、負 = 領先）。四捨五入到整秒為 0 時顯示「與目標相同」。
    /// 未滿 1 分鐘顯示「X 秒」，否則「M 分 SS 秒」。
    static func deltaDescription(_ deltaSec: Double) -> String {
        // 上限防極大有限值轉 Int 溢位（正常差值遠小於一天）
        guard deltaSec.isFinite, abs(deltaSec) < 86_400 else { return "--" }
        let seconds = Int(abs(deltaSec).rounded())
        guard seconds > 0 else { return "與目標相同" }
        let amount = seconds < 60
            ? "\(seconds) 秒"
            : "\(seconds / 60) 分 \(String(format: "%02d", seconds % 60)) 秒"
        return deltaSec > 0 ? "落後目標 \(amount)" : "領先目標 \(amount)"
    }
}
