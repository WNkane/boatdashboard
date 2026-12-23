import Foundation

// MARK: - Race Kind

/// 產生器的賽事類型。rawValue 寫入偏好設定 JSON，不可更改既有 case 名稱。
enum FuelingRaceKind: String, Codable, CaseIterable, Identifiable {
    case half
    case full
    case custom

    static let halfMarathonMeters: Double = 21_097.5
    static let fullMarathonMeters: Double = 42_195

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .half:   return "半馬"
        case .full:   return "全馬"
        case .custom: return "自訂"
        }
    }
}

// MARK: - Input

/// 補給計畫產生器輸入（純值型別）。
struct FuelingGeneratorInput: Equatable {
    var raceKind: FuelingRaceKind = .half
    /// 僅 `.custom` 使用（公里）
    var customDistanceKm: Double = 10
    /// 目標完賽時間（秒）
    var targetSeconds: Double = 105 * 60
    var bodyWeightKg: Double = 70
    /// 比賽時段預估氣溫（°C）；nil 代表未填，以 `FuelingPlanGenerator.assumedTemperatureC` 估算
    var temperatureC: Double? = nil
    /// 水站里程（公里），以大會正式公告為準
    var aidStationKms: [Double] = []
    /// 每支能量膠碳水（公克）
    var gelCarbGrams: Double = FuelingPlanGenerator.defaultGelCarbGrams
    /// 每顆鹽錠鈉含量（毫克），請看包裝標示
    var saltSodiumMg: Double = FuelingPlanGenerator.defaultSaltSodiumMg

    var raceDistanceMeters: Double {
        switch raceKind {
        case .half:   return FuelingRaceKind.halfMarathonMeters
        case .full:   return FuelingRaceKind.fullMarathonMeters
        case .custom: return customDistanceKm * 1000
        }
    }
}

// MARK: - Validation Errors

/// 阻擋產生的輸入錯誤（繁中訊息）。
enum FuelingInputError: Equatable {
    case distanceOutOfRange
    case targetTimeOutOfRange
    case bodyWeightOutOfRange
    case temperatureOutOfRange
    case gelCarbOutOfRange
    case saltSodiumOutOfRange
    /// 第 index 個（0-based）水站里程 ≤ 0 或非有限值
    case invalidAidStation(index: Int)
    /// 目標配速快於 2:00/km（快於世界紀錄，視為輸入錯誤）
    case paceTooFast

    var message: String {
        switch self {
        case .distanceOutOfRange:    return "賽事距離需大於 0 且不超過 300 公里"
        case .targetTimeOutOfRange:  return "目標時間需介於 10 分鐘到 24 小時"
        case .bodyWeightOutOfRange:  return "體重需介於 20–250 公斤"
        case .temperatureOutOfRange: return "氣溫需介於 -10–45°C"
        case .gelCarbOutOfRange:     return "每支膠碳水需介於 10–60 公克"
        case .saltSodiumOutOfRange:  return "每顆鹽錠鈉含量需介於 50–1000 毫克"
        case .invalidAidStation(let index):
            return "第 \(index + 1) 個水站里程無效（需為大於 0 的數字）"
        case .paceTooFast:
            return "目標配速快於 2:00/公里，請確認目標時間與距離"
        }
    }
}

struct FuelingInputValidationFailure: Error, Equatable {
    let errors: [FuelingInputError]
}

// MARK: - Warnings

/// 不阻擋產生、但必須讓使用者看到的提醒。
enum FuelingGeneratorWarning: Equatable {
    /// 目標時間 < 1 小時：不需膠 / 鹽錠，只需喝水
    case shortRaceNoFuel
    /// 碳水目標 > 60 g/h：需腸胃訓練
    case gutTrainingRequired(gramsPerHour: Double)
    /// 目標配速慢於 15:00/km：仍產生，但等速推估誤差大
    case paceTooSlow(secPerKm: Double)
    /// 里程 ≥ 賽事距離的水站已排除（公里）
    case stationsExcluded(kms: [Double])
    /// 未填水站：補給點需自備水；附每 15 分鐘小口喝的量（ml）
    case noAidStations(sipMlPer15Min: Double)
    /// 每站建議水量 > 250 ml
    case highWaterPerStation(ml: Double)
    /// 未填氣溫，以 22°C 估算
    case temperatureAssumed

    var message: String {
        switch self {
        case .shortRaceNoFuel:
            return "目標時間未滿 1 小時：不需能量膠與鹽錠，只需依建議量喝水。"
        case .gutTrainingRequired(let g):
            return String(format: "碳水目標約 %.1f g/h 超過 %.0f g/h：需在長距離訓練中練習腸胃耐受，比賽當天不要第一次嘗試。",
                          FuelingPlanGenerator.gutWarningDisplayGrams(g), FuelingPlanGenerator.gutTrainingThreshold)
        case .paceTooSlow(let p):
            return "目標配速 \(FuelingPlanGenerator.paceLabel(p))/km 慢於 15:00/km：等速推估的補給里程誤差可能較大，請確認目標時間。"
        case .stationsExcluded(let kms):
            let list = kms.map { RunFormat.kmLabel($0 * 1000) }.joined(separator: "、")
            return "已排除 \(list) km 水站：里程不小於賽事距離。"
        case .noAidStations(let sip):
            return "未填水站：補給點都需自備水；建議每 15 分鐘小口喝約 \(FuelingPlanGenerator.roundedMl(sip)) ml。"
        case .highWaterPerStation(let ml):
            return "每站建議喝約 \(FuelingPlanGenerator.roundedMl(ml)) ml，單站量偏多：建議自帶水壺，或每站多拿一杯分次喝。"
        case .temperatureAssumed:
            return "未填氣溫，以 22°C 估算鈉與飲水量。"
        }
    }
}

// MARK: - Carb Tier

enum FuelingCarbTier: Equatable {
    /// < 1 小時：不需膠
    case none
    /// 1–2.5 小時（含邊界）：30 → 60 g/h 線性內插
    case moderate
    /// 2.5–4 小時：60 → 90 g/h 線性內插
    case high
    /// ≥ 4 小時：封頂 90 g/h
    case capped

    var displayName: String {
        switch self {
        case .none:     return "未滿 1 小時（不需補碳水）"
        case .moderate: return "1–2.5 小時（30→60 g/h）"
        case .high:     return "2.5–4 小時（60→90 g/h）"
        case .capped:   return "4 小時以上（封頂 90 g/h）"
        }
    }
}

// MARK: - Dose Item（預覽用）

/// 單支膠 / 單顆鹽錠的理想時間點與對齊後位置。
struct FuelingDoseItem: Identifiable, Equatable {
    /// `.gel` 或 `.salt`
    let kind: FuelingAction
    /// 第幾支 / 第幾顆（1 起算）
    let ordinal: Int
    /// 理想服用時間（開跑後分鐘）
    let idealMinute: Double
    /// 理想里程（公尺，等速假設）
    let idealMeters: Double
    /// 實際提醒里程（公尺）：對齊水站則為水站里程，否則等於理想里程
    let actualMeters: Double
    /// 對齊的有效水站索引（`FuelingGeneratorResult.effectiveAidStationMeters`）；nil 代表獨立補給點
    let alignedStationIndex: Int?

    var id: String { "\(kind.rawValue)-\(ordinal)" }
    var isAlignedToWaterStation: Bool { alignedStationIndex != nil }

    var label: String {
        kind == .gel ? "第\(ordinal)支膠" : "第\(ordinal)顆鹽錠"
    }
}

// MARK: - Result

struct FuelingGeneratorResult: Equatable {
    let plan: FuelingPlan
    let raceDistanceMeters: Double
    let durationHours: Double
    /// 等速假設下的速度（公尺/分鐘）
    let metersPerMinute: Double

    // 碳水
    let carbTier: FuelingCarbTier
    let targetCarbsPerHour: Double
    /// 實際總碳水 = 膠數 × 每支碳水
    let totalCarbsGrams: Double
    let actualCarbsPerHour: Double
    let gelCount: Int

    // 鈉
    let targetSodiumPerHour: Double
    let saltCount: Int
    let totalSodiumMg: Double

    // 水
    let assumedTemperature: Bool
    let temperatureUsedC: Double
    let sweatRateMlPerHour: Double
    let drinkRateMlPerHour: Double
    let totalWaterMl: Double
    /// 有水站時：每站建議 ml（總水量 ÷ 有效水站數）
    let waterPerStationMl: Double?
    /// 無水站時：每 15 分鐘小口喝的量
    let sipMlPer15Min: Double?

    /// 有效水站（公尺，排序去重，已排除 ≥ 賽事距離者）
    let effectiveAidStationMeters: [Double]
    let gels: [FuelingDoseItem]
    let salts: [FuelingDoseItem]
    let warnings: [FuelingGeneratorWarning]
}

// MARK: - Generator

/// 補給計畫產生器（純邏輯，Foundation only）。
///
/// ## 假設（皆為一般耐力運動補給的保守經驗值，不是醫療建議）
/// 1. **等速假設**：以「賽事距離 ÷ 目標時間」換算時間點 ↔ 里程，不考慮坡度、配速策略。
/// 2. **碳水**：依目標時長分級（<1h 0；1–2.5h 30→60 g/h；2.5–4h 60→90 g/h；≥4h 封頂 90）。
///    膠數 = round(g/h × 時長 ÷ 每支碳水)。補給窗 [min(30, 時長×25%), 時長 − min(10, 時長×10%)] 分鐘均分。
/// 3. **鈉**：只算「賽中補充目標」，不是全量流失；賽前飲食與運動飲料另計。
///    第一個半小時靠賽前攝取，鹽錠數 = round(mg/h × max(0, 時長 − 0.5h) ÷ 每顆鈉)。
/// 4. **喝水**：出汗率 = 體重 × (5 + max(0, 氣溫 − 15) × 0.25) ml/h；建議飲水率 = 出汗率 × 70%，
///    封頂 800 ml/h（避免飲水過量導致低血鈉）。
/// 5. **水站對齊**：見 `placeDoses`。
enum FuelingPlanGenerator {
    // MARK: Defaults
    static let defaultGelCarbGrams: Double   = 25
    static let defaultSaltSodiumMg: Double   = 200

    // MARK: Validation ranges
    static let maxDistanceMeters: Double     = 300_000
    static let targetSecondsRange: ClosedRange<Double> = 600...86_400        // 10 分鐘 – 24 小時
    static let bodyWeightRange: ClosedRange<Double>    = 20...250
    static let temperatureRange: ClosedRange<Double>   = -10...45
    static let gelCarbRange: ClosedRange<Double>       = 10...60
    static let saltSodiumRange: ClosedRange<Double>    = 50...1000
    /// 快於 2:00/km 視為輸入錯誤（快於任何人類紀錄）
    static let fastestPaceSecPerKm: Double   = 120
    /// 慢於 15:00/km 僅警告（健走、超馬仍可能合理）
    static let slowestPaceSecPerKm: Double   = 900

    // MARK: Carbs
    static let carbTierShortMaxHours: Double = 2.5
    static let carbTierLongMaxHours: Double  = 4.0
    static let carbAt1h: Double              = 30
    static let carbAt2_5h: Double            = 60
    static let carbAt4h: Double              = 90
    /// 超過此 g/h 需腸胃訓練
    static let gutTrainingThreshold: Double  = 60
    /// 膠補給窗：首支不晚於 30 分鐘（或時長 25%），末支距終點至少 10 分鐘（或時長 10%）
    static let gelFirstMaxMinutes: Double    = 30
    static let gelFirstFraction: Double      = 0.25
    static let gelLastMarginMinutes: Double  = 10
    static let gelLastMarginFraction: Double = 0.10

    // MARK: Sodium
    static let assumedTemperatureC: Double   = 22
    static let sodiumCoolMgPerHour: Double   = 200   // < 20°C
    static let sodiumMildMgPerHour: Double   = 300   // 20 – < 28°C
    static let sodiumHotMgPerHour: Double    = 450   // ≥ 28°C
    static let sodiumMildFromC: Double       = 20
    static let sodiumHotFromC: Double        = 28
    static let sodiumLongRaceBonus: Double   = 50    // 時長 > 2.5h
    /// 第一個半小時靠賽前攝取，不計入鹽錠
    static let sodiumPreloadedHours: Double  = 0.5
    static let saltFirstMaxMinutes: Double   = 45
    static let saltFirstFraction: Double     = 0.40
    static let saltLastMarginMinutes: Double = 15
    static let saltLastMarginFraction: Double = 0.15

    // MARK: Water
    static let sweatBaseMlPerKg: Double      = 5
    static let sweatBaseTempC: Double        = 15
    static let sweatPerDegreeMlPerKg: Double = 0.25
    static let drinkFractionOfSweat: Double  = 0.7
    static let maxDrinkMlPerHour: Double     = 800
    static let highWaterPerStationMl: Double = 250

    // MARK: Alignment
    /// 對齊水站容差：距離差 ≤ 2500 m 且時間差 ≤ 15 分鐘
    static let maxAlignMeters: Double        = 2_500
    static let maxAlignMinutes: Double       = 15
    /// 對齊後與前一支已定位置、後一支理想位置至少保留「原間距 × 50%」，避免順序顛倒或兩支擠在一起
    static let minSpacingFraction: Double    = 0.5
    /// 水站去重、獨立補給點合併容差
    static let mergeToleranceMeters: Double  = 100

    // MARK: - Validation

    static func validate(_ input: FuelingGeneratorInput) -> [FuelingInputError] {
        var errors: [FuelingInputError] = []
        let distance = input.raceDistanceMeters
        let distanceOK = distance.isFinite && distance > 0 && distance <= maxDistanceMeters
        if !distanceOK { errors.append(.distanceOutOfRange) }

        let timeOK = input.targetSeconds.isFinite && targetSecondsRange.contains(input.targetSeconds)
        if !timeOK { errors.append(.targetTimeOutOfRange) }

        if !(input.bodyWeightKg.isFinite && bodyWeightRange.contains(input.bodyWeightKg)) {
            errors.append(.bodyWeightOutOfRange)
        }
        if let t = input.temperatureC, !(t.isFinite && temperatureRange.contains(t)) {
            errors.append(.temperatureOutOfRange)
        }
        if !(input.gelCarbGrams.isFinite && gelCarbRange.contains(input.gelCarbGrams)) {
            errors.append(.gelCarbOutOfRange)
        }
        if !(input.saltSodiumMg.isFinite && saltSodiumRange.contains(input.saltSodiumMg)) {
            errors.append(.saltSodiumOutOfRange)
        }
        for (i, km) in input.aidStationKms.enumerated() where !(km.isFinite && km > 0) {
            errors.append(.invalidAidStation(index: i))
        }
        if distanceOK && timeOK, paceSecPerKm(input) < fastestPaceSecPerKm {
            errors.append(.paceTooFast)
        }
        return errors
    }

    static func paceSecPerKm(_ input: FuelingGeneratorInput) -> Double {
        input.targetSeconds / (input.raceDistanceMeters / 1000)
    }

    // MARK: - Formulas

    /// 碳水目標（g/h）與分級
    static func carbTarget(hours: Double) -> (tier: FuelingCarbTier, gramsPerHour: Double) {
        if hours < 1 { return (.none, 0) }
        if hours <= carbTierShortMaxHours {
            let f = (hours - 1) / (carbTierShortMaxHours - 1)
            return (.moderate, carbAt1h + f * (carbAt2_5h - carbAt1h))
        }
        if hours < carbTierLongMaxHours {
            let f = (hours - carbTierShortMaxHours) / (carbTierLongMaxHours - carbTierShortMaxHours)
            return (.high, carbAt2_5h + f * (carbAt4h - carbAt2_5h))
        }
        return (.capped, carbAt4h)
    }

    static func gelCount(hours: Double, gelCarbGrams: Double) -> Int {
        guard hours.isFinite, gelCarbGrams.isFinite, hours >= 1, gelCarbGrams > 0 else { return 0 }
        let total = carbTarget(hours: hours).gramsPerHour * hours
        return safeCount(total / gelCarbGrams)
    }

    /// 靜態公式防禦上限：合法輸入（≤ 24 小時）遠小於此值，僅避免非預期輸入讓 `Int()` trap
    static let maxDoseCount = 10_000

    /// 四捨五入轉 Int；非有限值回 0，並夾在 [0, maxDoseCount]
    static func safeCount(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let r = value.rounded()
        if r <= 0 { return 0 }
        if r >= Double(maxDoseCount) { return maxDoseCount }
        return Int(r)
    }

    /// 賽中鈉補充目標（mg/h）
    static func sodiumTarget(hours: Double, temperatureC: Double?) -> Double {
        guard hours >= 1 else { return 0 }
        let t = temperatureC ?? assumedTemperatureC
        var mg: Double
        if t < sodiumMildFromC { mg = sodiumCoolMgPerHour }
        else if t < sodiumHotFromC { mg = sodiumMildMgPerHour }
        else { mg = sodiumHotMgPerHour }
        if hours > carbTierShortMaxHours { mg += sodiumLongRaceBonus }
        return mg
    }

    static func saltCount(hours: Double, temperatureC: Double?, saltSodiumMg: Double) -> Int {
        guard hours.isFinite, saltSodiumMg.isFinite, hours >= 1, saltSodiumMg > 0 else { return 0 }
        let mg = sodiumTarget(hours: hours, temperatureC: temperatureC) * max(0, hours - sodiumPreloadedHours)
        return safeCount(mg / saltSodiumMg)
    }

    static func sweatRateMlPerHour(bodyWeightKg: Double, temperatureC: Double?) -> Double {
        let t = temperatureC ?? assumedTemperatureC
        return bodyWeightKg * (sweatBaseMlPerKg + max(0, t - sweatBaseTempC) * sweatPerDegreeMlPerKg)
    }

    static func drinkRateMlPerHour(bodyWeightKg: Double, temperatureC: Double?) -> Double {
        min(sweatRateMlPerHour(bodyWeightKg: bodyWeightKg, temperatureC: temperatureC) * drinkFractionOfSweat,
            maxDrinkMlPerHour)
    }

    /// 在 [start, end] 均勻分布 count 個時間點；1 個取中點
    static func evenlySpacedMinutes(count: Int, start: Double, end: Double) -> [Double] {
        guard count > 0 else { return [] }
        if count == 1 { return [(start + end) / 2] }
        let step = (end - start) / Double(count - 1)
        return (0..<count).map { start + Double($0) * step }
    }

    static func gelMinutes(count: Int, totalMinutes: Double) -> [Double] {
        let first = min(gelFirstMaxMinutes, totalMinutes * gelFirstFraction)
        let last  = totalMinutes - min(gelLastMarginMinutes, totalMinutes * gelLastMarginFraction)
        return evenlySpacedMinutes(count: count, start: first, end: last)
    }

    static func saltMinutes(count: Int, totalMinutes: Double) -> [Double] {
        let first = min(saltFirstMaxMinutes, totalMinutes * saltFirstFraction)
        let last  = totalMinutes - min(saltLastMarginMinutes, totalMinutes * saltLastMarginFraction)
        return evenlySpacedMinutes(count: count, start: first, end: last)
    }

    /// 有效水站：轉公尺、排除 ≤0 / 非有限 / ≥ 賽事距離、排序、100m 內去重（保留較小里程）
    static func sanitizeStations(_ kms: [Double], raceDistanceMeters: Double)
        -> (valid: [Double], excludedKms: [Double]) {
        var excluded: [Double] = []
        var meters: [Double] = []
        for km in kms where km.isFinite && km > 0 {
            let m = km * 1000
            if m >= raceDistanceMeters { excluded.append(km) } else { meters.append(m) }
        }
        meters.sort()
        var valid: [Double] = []
        for m in meters {
            if let last = valid.last, m - last <= mergeToleranceMeters + 1e-6 { continue }
            valid.append(m)
        }
        return (valid, excluded.sorted())
    }

    // MARK: - Alignment

    /// 將同一種補給（膠或鹽錠）依序對齊水站。
    ///
    /// 規則（依序處理第 1、2、… 支）：
    /// - 候選水站：與理想里程距離差 ≤ 2500 m 且時間差 ≤ 15 分鐘（等速換算），取最近者（同距取較小里程）。
    /// - 每站同種補給最多 1 支 / 1 顆（已佔用的站不再對齊，第 2 支起保留理想里程點）。
    /// - 順序保護：候選站需 ≥ 前一支實際位置 + 最小間距，且 ≤ 下一支理想位置 − 最小間距
    ///   （最小間距 = 理想間距 × 50%），避免對齊後兩支擠在一起或順序顛倒。
    /// - 找不到候選站：保留理想里程，成為獨立補給點。
    static func placeDoses(kind: FuelingAction,
                           minutes: [Double],
                           metersPerMinute: Double,
                           stations: [Double]) -> [FuelingDoseItem] {
        let ideals = minutes.map { $0 * metersPerMinute }
        let minSep = ideals.count >= 2 ? (ideals[1] - ideals[0]) * minSpacingFraction : 0
        var used = Set<Int>()
        var prevActual: Double?
        var items: [FuelingDoseItem] = []
        let eps = 1e-6

        for (i, ideal) in ideals.enumerated() {
            let lower = prevActual.map { $0 + minSep } ?? -Double.infinity
            let upper = i + 1 < ideals.count ? ideals[i + 1] - minSep : Double.infinity
            var best: Int?
            var bestDiff = Double.infinity
            for (si, s) in stations.enumerated() where !used.contains(si) {
                guard s >= lower - eps, s <= upper + eps else { continue }
                let diff = abs(s - ideal)
                guard diff <= maxAlignMeters + eps,
                      metersPerMinute > 0,
                      diff / metersPerMinute <= maxAlignMinutes + eps else { continue }
                if diff < bestDiff {
                    best = si
                    bestDiff = diff
                }
            }
            let actual = best.map { stations[$0] } ?? ideal
            if let b = best { used.insert(b) }
            prevActual = actual
            items.append(FuelingDoseItem(kind: kind,
                                         ordinal: i + 1,
                                         idealMinute: minutes[i],
                                         idealMeters: ideal,
                                         actualMeters: actual,
                                         alignedStationIndex: best))
        }
        return items
    }

    /// 獨立補給點合併：依里程排序，與群組第一個相距 ≤ 100 m 者併為同一點（取群組第一個里程）
    static func mergeStandalone(_ items: [FuelingDoseItem]) -> [[FuelingDoseItem]] {
        let sorted = items.sorted {
            $0.actualMeters != $1.actualMeters ? $0.actualMeters < $1.actualMeters
                                               : ($0.kind == .gel && $1.kind != .gel)
        }
        var groups: [[FuelingDoseItem]] = []
        for item in sorted {
            if let head = groups.last?.first,
               item.actualMeters - head.actualMeters <= mergeToleranceMeters + 1e-6 {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
    }

    // MARK: - Generate

    static func generate(_ input: FuelingGeneratorInput,
                         planID: UUID = UUID()) -> Result<FuelingGeneratorResult, FuelingInputValidationFailure> {
        let errors = validate(input)
        guard errors.isEmpty else { return .failure(FuelingInputValidationFailure(errors: errors)) }

        let distance     = input.raceDistanceMeters
        let totalMinutes = input.targetSeconds / 60
        let hours        = totalMinutes / 60
        let mpm          = distance / totalMinutes
        var warnings: [FuelingGeneratorWarning] = []

        // 碳水
        let carb      = carbTarget(hours: hours)
        let gels      = gelCount(hours: hours, gelCarbGrams: input.gelCarbGrams)
        let totalCarb = Double(gels) * input.gelCarbGrams

        // 鈉
        let sodiumPerHour = sodiumTarget(hours: hours, temperatureC: input.temperatureC)
        let salts         = saltCount(hours: hours, temperatureC: input.temperatureC,
                                      saltSodiumMg: input.saltSodiumMg)

        // 水
        let sweat      = sweatRateMlPerHour(bodyWeightKg: input.bodyWeightKg, temperatureC: input.temperatureC)
        let drink      = drinkRateMlPerHour(bodyWeightKg: input.bodyWeightKg, temperatureC: input.temperatureC)
        let totalWater = drink * hours

        let (stations, excludedKms) = sanitizeStations(input.aidStationKms, raceDistanceMeters: distance)
        let perStation: Double? = stations.isEmpty ? nil : totalWater / Double(stations.count)
        let sip: Double? = stations.isEmpty ? drink / 4 : nil

        // 對齊
        let gelItems  = placeDoses(kind: .gel,
                                   minutes: gelMinutes(count: gels, totalMinutes: totalMinutes),
                                   metersPerMinute: mpm, stations: stations)
        let saltItems = placeDoses(kind: .salt,
                                   minutes: saltMinutes(count: salts, totalMinutes: totalMinutes),
                                   metersPerMinute: mpm, stations: stations)
        let allDoses  = gelItems + saltItems

        // 水站
        var planStations: [AidStation] = []
        for (si, m) in stations.enumerated() {
            let doses = allDoses.filter { $0.alignedStationIndex == si }
            var set: Set<FuelingAction> = [.water]
            for dose in doses { set.insert(dose.kind) }
            let waterText = perStation.map { "\(roundedMl($0))ml" } ?? ""
            let note: String
            if doses.isEmpty {
                note = "每站建議喝約\(waterText)"
            } else {
                note = doses.map { "\($0.label)（原定約\(oneDecimalKm($0.idealMeters))km）" }
                    .joined(separator: "、") + "對齊水站；配水約\(waterText)"
            }
            planStations.append(AidStation(name: "\(RunFormat.kmLabel(m))公里水站",
                                           distanceMeters: m,
                                           actions: FuelingAction.allCases.filter { set.contains($0) },
                                           note: note))
        }

        // 獨立補給點（非水站，需自備水）
        for group in mergeStandalone(allDoses.filter { !$0.isAlignedToWaterStation }) {
            guard let head = group.first else { continue }
            var set: Set<FuelingAction> = [.water]
            for dose in group { set.insert(dose.kind) }
            let note = group.map(\.label).joined(separator: "、") + "；\(standaloneNoteMarker)，請自備水配服"
            planStations.append(AidStation(name: "\(oneDecimalKm(head.actualMeters))公里補給點",
                                           distanceMeters: head.actualMeters,
                                           actions: FuelingAction.allCases.filter { set.contains($0) },
                                           note: note))
        }
        planStations.sort { $0.distanceMeters < $1.distanceMeters }

        // 警告
        if hours < 1 { warnings.append(.shortRaceNoFuel) }
        if carb.gramsPerHour > gutTrainingThreshold {
            warnings.append(.gutTrainingRequired(gramsPerHour: carb.gramsPerHour))
        }
        let pace = paceSecPerKm(input)
        if pace > slowestPaceSecPerKm { warnings.append(.paceTooSlow(secPerKm: pace)) }
        if !excludedKms.isEmpty { warnings.append(.stationsExcluded(kms: excludedKms)) }
        if let sip { warnings.append(.noAidStations(sipMlPer15Min: sip)) }
        if let perStation, perStation > highWaterPerStationMl {
            warnings.append(.highWaterPerStation(ml: perStation))
        }
        if input.temperatureC == nil { warnings.append(.temperatureAssumed) }

        let plan = FuelingPlan(id: planID,
                               name: planName(input),
                               sportMode: .running,
                               officialDistanceMeters: distance,
                               preAlertMeters: FuelingPlan.defaultPreAlertMeters,
                               stations: planStations)

        return .success(FuelingGeneratorResult(
            plan: plan,
            raceDistanceMeters: distance,
            durationHours: hours,
            metersPerMinute: mpm,
            carbTier: carb.tier,
            targetCarbsPerHour: carb.gramsPerHour,
            totalCarbsGrams: totalCarb,
            actualCarbsPerHour: totalCarb / hours,
            gelCount: gels,
            targetSodiumPerHour: sodiumPerHour,
            saltCount: salts,
            totalSodiumMg: Double(salts) * input.saltSodiumMg,
            assumedTemperature: input.temperatureC == nil,
            temperatureUsedC: input.temperatureC ?? assumedTemperatureC,
            sweatRateMlPerHour: sweat,
            drinkRateMlPerHour: drink,
            totalWaterMl: totalWater,
            waterPerStationMl: perStation,
            sipMlPer15Min: sip,
            effectiveAidStationMeters: stations,
            gels: gelItems,
            salts: saltItems,
            warnings: warnings
        ))
    }

    // MARK: - Formatting helpers

    /// 「半馬 1:45 補給計畫」/「30 km 2:30 補給計畫」
    static func planName(_ input: FuelingGeneratorInput) -> String {
        let prefix: String
        switch input.raceKind {
        case .half, .full: prefix = input.raceKind.displayName
        case .custom:      prefix = "\(RunFormat.kmLabel(input.raceDistanceMeters)) km"
        }
        return "\(prefix) \(hoursMinutes(input.targetSeconds)) 補給計畫"
    }

    /// 秒 → "H:MM"（四捨五入到分鐘）
    static func hoursMinutes(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 360_000 else { return "-:--" }
        let total = Int((seconds / 60).rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 四捨五入到 10 ml（非有限值回 0；極大值夾在 ±1e9 ml，避免 `Int()` trap）
    static func roundedMl(_ ml: Double) -> Int {
        guard ml.isFinite else { return 0 }
        let tens = min(max((ml / 10).rounded(), -1e8), 1e8)
        return Int(tens) * 10
    }

    /// 配速上限顯示值（9999:59/km）；超過則以 ">9999:59" 表示
    static let maxPaceLabelSeconds: Double = 9_999 * 60 + 59

    /// 產生器專用配速格式化（秒/公里 → "m:ss"）。
    /// 與 `RunFormat.pace` 不同：≥ 30:00/km 的合法慢配速（如半馬 12 小時 ≈ 34:08）仍正常顯示；
    /// 非有限 / 負值回 "--:--"；極大值顯示 ">9999:59"，不會 `Int()` 溢位。
    static func paceLabel(_ secPerKm: Double) -> String {
        guard secPerKm.isFinite, secPerKm >= 0 else { return "--:--" }
        let rounded = secPerKm.rounded()
        guard rounded <= maxPaceLabelSeconds else { return ">9999:59" }
        let s = Int(rounded)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 腸胃訓練警告顯示值（一位小數）：若四捨五入後 ≤ 門檻（如 60.04 → 60.0），改無條件進位，
    /// 避免出現「60.0 g/h 超過 60 g/h」的矛盾文案。
    static func gutWarningDisplayGrams(_ g: Double) -> Double {
        guard g.isFinite else { return g }
        let r = (g * 10).rounded() / 10
        if g > gutTrainingThreshold, r <= gutTrainingThreshold {
            return (g * 10).rounded(.up) / 10
        }
        return r
    }

    /// 獨立補給點 note 標記；沿用既有計畫水站時據此排除非水站的補給點
    static let standaloneNoteMarker = "非水站"

    /// 從既有補給計畫取出「真正水站」里程（公里，依里程排序）：排除 note 含「非水站」的補給點。
    /// 回傳空陣列代表沒有可沿用的水站。
    static func reusableAidStationKms(from plan: FuelingPlan) -> [Double] {
        plan.sortedStations
            .filter { !($0.note ?? "").contains(standaloneNoteMarker) }
            .map { $0.distanceMeters / 1000 }
            .filter { $0.isFinite && $0 > 0 }
    }

    static func oneDecimalKm(_ meters: Double) -> String {
        String(format: "%.1f", meters / 1000)
    }
}

// MARK: - Aid Station Text Parser

/// 水站里程文字解析（貼上大會公告用）。
enum AidStationTextParser {
    struct Output: Equatable {
        /// 排序、去重後的里程（公里）
        var kms: [Double]
        /// 無法解析的 token（原文）
        var invalidTokens: [String]
        /// 因 100 m 內重複而移除的數量
        var duplicatesRemoved: Int
    }

    /// 100 m 內視為同一站，保留較小里程
    static let duplicateToleranceKm: Double = 0.1
    /// 單獨出現時忽略的單位 token（例如「5 km」被空白切開）
    static let unitTokens: Set<String> = ["km", "k", "公里"]
    static let suffixes = ["公里", "km", "k"]

    /// 分隔符：逗號、頓號、分號、斜線、直線、空白、換行（全形先轉半形）。
    /// 注意：逗號一律視為分隔符，不支援「17,5」歐式小數點。
    static let separators: CharacterSet = CharacterSet(charactersIn: ",;、､，；/|")
        .union(.whitespacesAndNewlines)

    static func parse(_ text: String) -> Output {
        let halfwidth = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let tokens = halfwidth.components(separatedBy: separators).filter { !$0.isEmpty }
        var values: [Double] = []
        var invalid: [String] = []
        for token in tokens {
            let lower = token.lowercased()
            if unitTokens.contains(lower) { continue }
            var numeric = lower
            for suffix in suffixes where numeric.hasSuffix(suffix) {
                numeric.removeLast(suffix.count)
                break
            }
            if let v = parseNumber(numeric) {
                values.append(v)
            } else {
                invalid.append(token)
            }
        }
        values.sort()
        var kept: [Double] = []
        var dupes = 0
        for v in values {
            if let last = kept.last, v - last <= duplicateToleranceKm + 1e-9 {
                dupes += 1
            } else {
                kept.append(v)
            }
        }
        return Output(kms: kept, invalidTokens: invalid, duplicatesRemoved: dupes)
    }

    /// 僅接受「可選負號 + 數字 + 至多一個小數點」，拒絕 nan / inf / 科學記號 / 十六進位
    private static func parseNumber(_ s: String) -> Double? {
        var body = Substring(s)
        if body.hasPrefix("-") { body = body.dropFirst() }
        guard !body.isEmpty,
              body.allSatisfy({ ($0.isASCII && $0.isWholeNumber) || $0 == "." }),
              body.filter({ $0 == "." }).count <= 1,
              body.contains(where: { $0.isASCII && $0.isWholeNumber }),
              let v = Double(s), v.isFinite
        else { return nil }
        return v
    }

    /// 里程陣列 → 「5, 10, 15, 17.5」
    static func format(kms: [Double]) -> String {
        kms.map { RunFormat.kmLabel($0 * 1000) }.joined(separator: ", ")
    }
}

// MARK: - Preferences (UserDefaults)

/// 產生器輸入偏好。獨立 key（帶版本），所有欄位 decodeIfPresent，欄位缺漏或損毀時退回預設值，
/// 不影響補給計畫等既有 key。
struct FuelingGeneratorPreferences: Codable, Equatable {
    static let storageKey = "fuelingGeneratorInput_v1"

    var raceKind: FuelingRaceKind = .half
    var customDistanceKm: Double = 10
    /// 目標時間（秒）
    var targetSeconds: Int = 105 * 60
    var bodyWeightKg: Double = 70
    var temperatureEnabled: Bool = false
    var temperatureC: Double = FuelingPlanGenerator.assumedTemperatureC
    var aidStationText: String = ""
    var gelCarbGrams: Double = FuelingPlanGenerator.defaultGelCarbGrams
    var saltSodiumMg: Double = FuelingPlanGenerator.defaultSaltSodiumMg

    init() {}

    private enum CodingKeys: String, CodingKey {
        case raceKind, customDistanceKm, targetSeconds, bodyWeightKg, temperatureEnabled,
             temperatureC, aidStationText, gelCarbGrams, saltSodiumMg
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FuelingGeneratorPreferences()
        raceKind           = (try? c.decodeIfPresent(FuelingRaceKind.self, forKey: .raceKind)) ?? d.raceKind
        customDistanceKm   = (try? c.decodeIfPresent(Double.self, forKey: .customDistanceKm)) ?? d.customDistanceKm
        targetSeconds      = (try? c.decodeIfPresent(Int.self, forKey: .targetSeconds)) ?? d.targetSeconds
        bodyWeightKg       = (try? c.decodeIfPresent(Double.self, forKey: .bodyWeightKg)) ?? d.bodyWeightKg
        temperatureEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .temperatureEnabled)) ?? d.temperatureEnabled
        temperatureC       = (try? c.decodeIfPresent(Double.self, forKey: .temperatureC)) ?? d.temperatureC
        aidStationText     = (try? c.decodeIfPresent(String.self, forKey: .aidStationText)) ?? d.aidStationText
        gelCarbGrams       = (try? c.decodeIfPresent(Double.self, forKey: .gelCarbGrams)) ?? d.gelCarbGrams
        saltSodiumMg       = (try? c.decodeIfPresent(Double.self, forKey: .saltSodiumMg)) ?? d.saltSodiumMg
    }

    /// 轉為產生器輸入（附水站文字解析結果，供 UI 顯示無法辨識的 token）
    func makeInput() -> (input: FuelingGeneratorInput, stationParse: AidStationTextParser.Output) {
        let parsed = AidStationTextParser.parse(aidStationText)
        let input = FuelingGeneratorInput(raceKind: raceKind,
                                          customDistanceKm: customDistanceKm,
                                          targetSeconds: Double(targetSeconds),
                                          bodyWeightKg: bodyWeightKg,
                                          temperatureC: temperatureEnabled ? temperatureC : nil,
                                          aidStationKms: parsed.kms,
                                          gelCarbGrams: gelCarbGrams,
                                          saltSodiumMg: saltSodiumMg)
        return (input, parsed)
    }

    static func load(from defaults: UserDefaults = .standard,
                     key: String = FuelingGeneratorPreferences.storageKey) -> FuelingGeneratorPreferences {
        guard let data = defaults.data(forKey: key),
              let prefs = try? JSONDecoder().decode(FuelingGeneratorPreferences.self, from: data)
        else { return FuelingGeneratorPreferences() }
        return prefs
    }

    func save(to defaults: UserDefaults = .standard,
              key: String = FuelingGeneratorPreferences.storageKey) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }
}
