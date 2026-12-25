import Foundation

// MARK: - 室內測功儀：手錶動作感應計槳（純邏輯，Foundation only）
//
// 本檔同時編入手機 App、手錶 App 與單元測試 target，不得引用 UIKit / SwiftUI / CoreMotion。
// 手錶端把 CoreMotion `CMDeviceMotion.userAcceleration`（已去重力，單位 g）與 `rotationRate`（rad/s）
// 轉成 `ErgMotionSample` 逐筆餵入；偵測器只看數值，不讀時鐘（t 由呼叫端提供），可用合成波形測試。
//
// 演算法（防誤判優先）：
// 1. 每軸 EMA 低通（tau ≈ 0.06s）濾掉高頻震動。
// 2. 主成分投影：低通後向量的 3x3 共變異數 EMA（tau ≈ 2.5s）+ power iteration 求主軸，
//    訊號 s = (向量 − 均值) · 主軸。左右手鏡像時向量與主軸同步鏡像，投影只差正負號，
//    搭配下方「雙極」狀態機，計數與槳頻不受戴哪隻手影響。
// 3. 雙極遲滯狀態機：先越過一側門檻武裝、再越過另一側門檻觸發一槳；觸發後須回到對側才再武裝，
//    因此一個完整來回只計一槳，訊號整體正負翻轉也照計。
// 4. 門檻 thr = max(靈敏度底線, min(0.35 × 慢包絡, 0.6 × 快包絡))：
//    慢包絡（decay ≈ 4s）讓門檻隨划槳力道自動調整；快包絡（decay ≈ 1s）是上限保護，
//    幅度驟降後門檻不會卡在舊的高值導致永遠觸發不了。幅度低於靈敏度底線（靜止 / 小噪聲）永不觸發。
// 5. 陀螺儀輔助：有陀螺儀資料且角速度活動量極低、加速度也小 → 視為靜止（例如桌上震動），不武裝。
//    陀螺儀全為 0（沒有資料）時不啟用此判斷。
// 6. 最小槳間隔 0.5s（上限 120 SPM）；間隔 > 2.0s（低於 30 SPM）照計槳但不納入槳頻間隔。
//
// 門檻數值（靈敏度底線、0.35 / 0.6 係數、陀螺儀 0.15 rad/s）為合成波形推估值，待真機校準。

/// 單筆動作樣本
struct ErgMotionSample: Equatable {
    /// 時間戳（秒，單調遞增；手錶端用 `CMDeviceMotion.timestamp`）
    var t: Double
    /// 使用者加速度（g，已去重力）
    var ax: Double
    var ay: Double
    var az: Double
    /// 角速度（rad/s）；無陀螺儀資料時全為 0
    var gx: Double
    var gy: Double
    var gz: Double

    init(t: Double, ax: Double, ay: Double, az: Double,
         gx: Double = 0, gy: Double = 0, gz: Double = 0) {
        self.t  = t
        self.ax = ax
        self.ay = ay
        self.az = az
        self.gx = gx
        self.gy = gy
        self.gz = gz
    }

    var isFinite: Bool {
        t.isFinite && ax.isFinite && ay.isFinite && az.isFinite
            && gx.isFinite && gy.isFinite && gz.isFinite
    }
}

/// 動作偵測靈敏度
enum ErgSensitivity: String, Codable, CaseIterable, Identifiable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low:    return "低"
        case .medium: return "中"
        case .high:   return "高"
        }
    }

    /// 觸發門檻底線（g）。待真機校準：目前為合成波形推估值。
    var floorThresholdG: Double {
        switch self {
        case .low:    return 0.28
        case .medium: return 0.18
        case .high:   return 0.10
        }
    }
}

// MARK: - 配戴手腕 × 槳側校準

/// 手錶配戴手腕與槳側的組合校準。
///
/// 龍舟划槳：槳側手是下手（握槳身，掃幅大、加速度幅度大）；對側手是上手（握槳柄頂端，
/// 掃幅小、腕部轉動多）。因此：
/// - 手錶在槳側（下手）：門檻底線倍率 > 1，避免大幅掃動的回槳段被誤計；
/// - 手錶在對側（上手）：幅度小，門檻底線倍率 < 1 才抓得到；同時轉動量大，
///   靜止判定陀螺儀門檻放寬，避免把上手轉動誤判為「沒在划」。
/// - `signalSign`：左右鏡像時投影訊號正負相反，以組合正規化，讓「拉槳相位」方向一致
///   （雙極狀態機本身計數不變，正規化供相位判讀與除錯一致）。
/// 倍率為合成推估值，待真機校準（與靈敏度底線同級）。
struct ErgStrokeCalibration: Equatable {
    var wrist: ErgWristSide
    var paddleSide: ErgPaddleSide

    init(wrist: ErgWristSide = .left, paddleSide: ErgPaddleSide = .left) {
        self.wrist = wrist
        self.paddleSide = paddleSide
    }

    /// 手錶是否戴在槳側（下手）
    var watchOnPaddleSide: Bool { wrist.rawValue == paddleSide.rawValue }

    /// 觸發門檻底線倍率：下手 1.15、上手 0.8（待真機校準）
    var floorMultiplier: Double { watchOnPaddleSide ? 1.15 : 0.8 }

    /// 靜止判定陀螺儀門檻倍率：上手轉動多，放寬為 1.25（待真機校準）
    var stillGyroMultiplier: Double { watchOnPaddleSide ? 1.0 : 1.25 }

    /// 投影訊號方向正規化：左槳為基準，右槳鏡像翻號；配戴手與槳側不同側再翻一次。
    var signalSign: Double {
        var sign = paddleSide == .left ? 1.0 : -1.0
        if !watchOnPaddleSide { sign = -sign }
        return sign
    }

    /// 介面顯示用組合說明，例：「左槳 · 手錶左手（下手）」
    var displayText: String {
        "\(paddleSide.displayName) · 手錶\(wrist.displayName)（\(watchOnPaddleSide ? "下手" : "上手")）"
    }
}

// MARK: - 槳間隔 → 槳頻（偵測器與手動點按共用）

/// 由逐槳時間推算槳頻：合法間隔 0.5…2.0 秒，取最近至多 4 個間隔的中位數。
struct ErgStrokeIntervalTracker: Equatable {
    /// 最小槳間隔（秒）：120 SPM 上限
    static let minIntervalSec: Double = 0.5
    /// 最大納入槳頻的間隔（秒）：低於 30 SPM 不計入槳頻
    static let maxIntervalSec: Double = 2.0
    /// 中位數取樣數
    static let windowCount = 4
    /// 回報範圍（SPM）
    static let reportableSPMRange: ClosedRange<Double> = 30...120

    private(set) var count: Int = 0
    private(set) var lastStrokeTime: Double?
    private(set) var intervals: [Double] = []

    /// 登記一槳。距上一槳 < 0.5 秒時忽略（回傳 false，不更新最後一槳時間）。
    @discardableResult
    mutating func register(at t: Double) -> Bool {
        guard t.isFinite else { return false }
        if let last = lastStrokeTime {
            let interval = t - last
            guard interval >= Self.minIntervalSec else { return false }
            if interval <= Self.maxIntervalSec {
                intervals.append(interval)
                if intervals.count > Self.windowCount {
                    intervals.removeFirst(intervals.count - Self.windowCount)
                }
            } else {
                // 停頓後重新起算：舊間隔不再代表目前節奏
                intervals.removeAll()
            }
        }
        lastStrokeTime = t
        count += 1
        return true
    }

    /// 目前槳頻；尚無合法間隔、停划過久（> max(2.5, 1.8 × 最近間隔) 秒）或超出 30…120 時回 nil
    func currentSPM(at t: Double) -> Double? {
        guard t.isFinite, let last = lastStrokeTime, let lastInterval = intervals.last else { return nil }
        let staleAfter = max(2.5, 1.8 * lastInterval)
        guard t - last <= staleAfter else { return nil }
        let sorted = intervals.sorted()
        let median: Double
        if sorted.count % 2 == 1 {
            median = sorted[sorted.count / 2]
        } else {
            median = (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }
        guard median > 0 else { return nil }
        let spm = 60.0 / median
        guard spm.isFinite, Self.reportableSPMRange.contains(spm) else { return nil }
        return spm
    }

    mutating func reset() {
        count = 0
        lastStrokeTime = nil
        intervals = []
    }
}

// MARK: - Stroke Detector

struct ErgStrokeDetector {

    // 時間常數（秒）
    static let lowPassTau: Double          = 0.06
    static let covarianceTau: Double       = 2.5
    static let envelopeAttackTau: Double   = 0.05
    static let slowEnvelopeDecayTau: Double = 4.0
    static let fastEnvelopeDecayTau: Double = 1.0
    static let gyroActivityTau: Double     = 0.5
    /// 感測中斷判定：相鄰樣本間隔超過此值即重置濾波與武裝狀態（保留計數）
    static let maxSampleGapSec: Double     = 0.5

    // 門檻係數（待真機校準）
    static let adaptiveThresholdRatio: Double = 0.35
    static let thresholdCapRatio: Double      = 0.6
    /// 陀螺儀活動量低於此值（rad/s）視為手腕幾乎沒轉動
    static let stillGyroActivity: Double      = 0.15
    /// 「加速度也小」：包絡 max(|s|, fastEnvelope) 低於底線的此倍數
    static let stillSignalFloorMultiple: Double = 2.5
    /// power iteration 每樣本迭代次數
    static let powerIterations = 3

    private enum ArmState: Equatable {
        /// 尚未越過任何門檻
        case idle
        /// 已越過正 / 負側門檻，等待越過另一側觸發
        case armedPositive
        case armedNegative
        /// 剛在負 / 正側觸發，須先越過對側門檻才重新武裝
        case firedNegative
        case firedPositive
    }

    private(set) var sensitivity: ErgSensitivity
    private(set) var calibration: ErgStrokeCalibration
    private var cadence = ErgStrokeIntervalTracker()

    // 濾波狀態
    private var lastT: Double?
    private var lp: [Double] = [0, 0, 0]
    private var hasLowPass = false
    private var mean: [Double] = [0, 0, 0]
    /// 共變異數（對稱，row-major 3x3）
    private var cov: [Double] = Array(repeating: 0, count: 9)
    private var hasStatistics = false
    private(set) var axis: [Double]?
    private var armState: ArmState = .idle

    // 包絡與陀螺儀
    /// 投影訊號 |s| 的慢包絡（g）
    private(set) var amplitudeEstimate: Double = 0
    private var fastEnvelope: Double = 0
    private var gyroActivity: Double = 0
    private var gyroSeen = false

    /// 最近一次計算的投影訊號（g；除錯 / 測試用）
    private(set) var lastSignal: Double = 0

    init(sensitivity: ErgSensitivity = .medium,
         calibration: ErgStrokeCalibration = ErgStrokeCalibration()) {
        self.sensitivity = sensitivity
        self.calibration = calibration
    }

    // MARK: Accessors

    var strokeCount: Int { cadence.count }
    var lastStrokeTime: Double? { cadence.lastStrokeTime }

    func currentSPM(at t: Double) -> Double? {
        cadence.currentSPM(at: t)
    }

    /// 目前觸發門檻（g；底線已乘配戴手腕 × 槳側校準倍率）
    var currentThreshold: Double {
        let floor = sensitivity.floorThresholdG * calibration.floorMultiplier
        let adaptive = min(Self.adaptiveThresholdRatio * amplitudeEstimate,
                           Self.thresholdCapRatio * fastEnvelope)
        return max(floor, adaptive)
    }

    // MARK: Mutation

    mutating func setSensitivity(_ s: ErgSensitivity) {
        sensitivity = s
    }

    /// 更新配戴手腕 × 槳側校準（門檻倍率與訊號方向即時生效，不重置計數）
    mutating func setCalibration(_ c: ErgStrokeCalibration) {
        calibration = c
    }

    /// 全部歸零（新場次）
    mutating func reset() {
        cadence.reset()
        resetFilters()
        cov = Array(repeating: 0, count: 9)
        mean = [0, 0, 0]
        hasStatistics = false
        axis = nil
        amplitudeEstimate = 0
        fastEnvelope = 0
        gyroSeen = false
    }

    /// 只重置濾波與武裝狀態（暫停後恢復 / 感測中斷），保留計數、最後一槳與主軸
    mutating func rearm() {
        resetFilters()
    }

    private mutating func resetFilters() {
        lastT = nil
        hasLowPass = false
        lp = [0, 0, 0]
        armState = .idle
        gyroActivity = 0
        lastSignal = 0
    }

    /// 餵入一筆樣本；回傳本樣本是否觸發（並計入）一槳。
    /// 非有限值、時間倒退或重複的樣本直接忽略。
    @discardableResult
    mutating func ingest(_ sample: ErgMotionSample) -> Bool {
        guard sample.isFinite else { return false }

        // 時間檢查
        if let prev = lastT {
            let dt = sample.t - prev
            guard dt > 0 else { return false }
            if dt > Self.maxSampleGapSec {
                // 感測中斷：濾波 / 武裝狀態不可跨越空窗，以本樣本重新起始
                resetFilters()
            }
        }

        let raw = [sample.ax, sample.ay, sample.az]
        let gyroMag = (sample.gx * sample.gx + sample.gy * sample.gy + sample.gz * sample.gz).squareRoot()
        if gyroMag > 1e-9 { gyroSeen = true }

        guard let prev = lastT, hasLowPass else {
            // 第一筆（或中斷後第一筆）：只初始化濾波器
            lp = raw
            hasLowPass = true
            lastT = sample.t
            gyroActivity = gyroMag
            if !hasStatistics {
                mean = raw
            }
            return false
        }
        let dt = sample.t - prev
        lastT = sample.t

        // 1. 低通
        let aLP = dt / (Self.lowPassTau + dt)
        for i in 0..<3 {
            lp[i] += aLP * (raw[i] - lp[i])
        }

        // 陀螺儀活動量
        let aG = dt / (Self.gyroActivityTau + dt)
        gyroActivity += aG * (gyroMag - gyroActivity)

        // 2. 均值與共變異數 EMA
        let aC = dt / (Self.covarianceTau + dt)
        if !hasStatistics {
            mean = lp
            hasStatistics = true
        } else {
            for i in 0..<3 {
                mean[i] += aC * (lp[i] - mean[i])
            }
        }
        let d = [lp[0] - mean[0], lp[1] - mean[1], lp[2] - mean[2]]
        for r in 0..<3 {
            for c in 0..<3 {
                let idx = r * 3 + c
                cov[idx] += aC * (d[r] * d[c] - cov[idx])
            }
        }
        updateAxis()

        guard let axis else {
            lastSignal = 0
            return false
        }
        // 依配戴手腕 × 槳側正規化方向，讓拉槳相位在左右槳 / 左右手組合下一致
        let s = calibration.signalSign * (d[0] * axis[0] + d[1] * axis[1] + d[2] * axis[2])
        lastSignal = s
        let mag = abs(s)

        // 3. 包絡（先用舊包絡算門檻，避免本樣本峰值把自己的門檻抬高）
        let thr = currentThreshold
        updateEnvelopes(magnitude: mag, dt: dt)

        // 4. 靜止判斷（有陀螺儀資料時才啟用；以包絡判斷，避免大幅度划槳過零瞬間解除武裝）
        let floor = sensitivity.floorThresholdG * calibration.floorMultiplier
        let looksStill = gyroSeen
            && gyroActivity < Self.stillGyroActivity * calibration.stillGyroMultiplier
            && max(mag, fastEnvelope) < Self.stillSignalFloorMultiple * floor
        if looksStill {
            // 靜止：不武裝也不觸發；已武裝狀態一併解除，避免靜止中的小震動湊成一槳
            if armState == .armedPositive || armState == .armedNegative {
                armState = .idle
            }
            return false
        }

        // 5. 雙極遲滯狀態機
        var triggered = false
        if s > thr {
            switch armState {
            case .idle, .firedNegative:
                armState = .armedPositive
            case .armedNegative:
                triggered = true
                armState = .firedPositive
            case .armedPositive, .firedPositive:
                break
            }
        } else if s < -thr {
            switch armState {
            case .idle, .firedPositive:
                armState = .armedNegative
            case .armedPositive:
                triggered = true
                armState = .firedNegative
            case .armedNegative, .firedNegative:
                break
            }
        }

        guard triggered else { return false }
        // 6. 最小間隔：間隔內觸發不計且不更新最後一槳（狀態機已轉為 fired，會正常重新武裝）
        return cadence.register(at: sample.t)
    }

    // MARK: Private

    private mutating func updateEnvelopes(magnitude m: Double, dt: Double) {
        let attack = dt / (Self.envelopeAttackTau + dt)
        if m > amplitudeEstimate {
            amplitudeEstimate += attack * (m - amplitudeEstimate)
        } else {
            amplitudeEstimate += dt / (Self.slowEnvelopeDecayTau + dt) * (m - amplitudeEstimate)
        }
        if m > fastEnvelope {
            fastEnvelope += attack * (m - fastEnvelope)
        } else {
            fastEnvelope += dt / (Self.fastEnvelopeDecayTau + dt) * (m - fastEnvelope)
        }
    }

    /// power iteration：以前一主軸為種子；退化時改用共變異數最大的欄向量；保持符號連續（dot ≥ 0）
    private mutating func updateAxis() {
        let trace = cov[0] + cov[4] + cov[8]
        guard trace.isFinite, trace > 1e-12 else { return }

        var v: [Double]
        if let a = axis {
            v = a
        } else {
            v = Self.largestColumn(cov)
        }
        for _ in 0..<Self.powerIterations {
            var w = Self.multiply(cov, v)
            var n = Self.norm(w)
            if n < 1e-9 * trace {
                // 種子幾乎與主軸正交：改用最大欄向量重新起始
                w = Self.largestColumn(cov)
                n = Self.norm(w)
            }
            guard n > 0, n.isFinite else { return }
            v = [w[0] / n, w[1] / n, w[2] / n]
        }
        if let a = axis {
            let dot = a[0] * v[0] + a[1] * v[1] + a[2] * v[2]
            if dot < 0 { v = [-v[0], -v[1], -v[2]] }
        }
        axis = v
    }

    private static func multiply(_ m: [Double], _ v: [Double]) -> [Double] {
        [m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
         m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
         m[6] * v[0] + m[7] * v[1] + m[8] * v[2]]
    }

    private static func norm(_ v: [Double]) -> Double {
        (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot()
    }

    /// 共變異數矩陣中範數最大的欄向量（正規化）；全零時回 x 軸
    private static func largestColumn(_ m: [Double]) -> [Double] {
        var best: [Double] = [1, 0, 0]
        var bestNorm: Double = 0
        for c in 0..<3 {
            let col = [m[c], m[3 + c], m[6 + c]]
            let n = norm(col)
            if n > bestNorm {
                bestNorm = n
                best = col
            }
        }
        guard bestNorm > 0 else { return [1, 0, 0] }
        return [best[0] / bestNorm, best[1] / bestNorm, best[2] / bestNorm]
    }
}
