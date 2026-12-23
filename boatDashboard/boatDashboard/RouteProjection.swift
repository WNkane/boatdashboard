import Foundation

// MARK: - Geo helpers

extension GeoMath {
    /// 初始方位角（度，0 = 正北，順時針，0..<360）
    static func bearingDegrees(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let toRad = Double.pi / 180
        let phi1 = lat1 * toRad, phi2 = lat2 * toRad
        let dLon = (lon2 - lon1) * toRad
        let y = sin(dLon) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLon)
        let deg = atan2(y, x) / toRad
        return normalizedDegrees(deg)
    }

    static func normalizedDegrees(_ d: Double) -> Double {
        let r = d.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    /// 兩方位角夾角（0...180）
    static func angularDifference(_ a: Double, _ b: Double) -> Double {
        let d = abs(normalizedDegrees(a) - normalizedDegrees(b))
        return d > 180 ? 360 - d : d
    }
}

// MARK: - Inputs / Config

/// 裝置回報航向（CLLocation.course / courseAccuracy）；任一 < 0 代表無效
struct RouteCourse: Equatable {
    var degrees: Double
    var accuracyDegrees: Double
}

struct RouteMatchInput: Equatable {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var course: RouteCourse?
    /// 本定位在距離管線中實際累加的 GPS 增量（公尺）；參考點重設 / 中斷為 0
    var gpsDeltaMeters: Double
}

enum RouteMatchMode: String, Codable, Equatable {
    /// 尚未首次鎖定（起跑前 / 起點不在路線上）
    case searching
    /// 已鎖定路線，距離 = 投影位置 × scaleFactor
    case locked
    /// 偏離路線（crossTrack > 80m），距離改以 GPS 增量累加
    case offRoute
}

enum RouteHeadingSource: Equatable {
    case course
    case displacement
    case none
}

struct RouteProjectionConfig: Equatable {
    /// 單調視窗：[lastMatched − back, lastMatched + forward]（路線公尺，未乘 scale）
    var backWindowMeters: Double         = 50
    var forwardWindowMeters: Double      = 250
    /// 偏離 / 搜尋中重鎖視窗半徑：以預期位置（lastMatched + offRouteGpsMeters / scaleFactor）為中心 ±250 m
    var relockWindowRadiusMeters: Double = 250
    /// 鎖定中最佳候選 crossTrack 超過此值 → 偏離，退回 GPS 增量
    var maxCrossTrackMeters: Double      = 80
    /// 偏離 / 搜尋中回到此距離內 → 重新鎖定
    var relockCrossTrackMeters: Double   = 40
    /// 航向與路段方位夾角上限（超過視為反向路段，排除候選）
    var maxHeadingDiffDegrees: Double    = 90
    /// 裝置航向精度上限（度）；超過則改用位移方位
    var maxCourseAccuracyDegrees: Double = 45
    /// 位移方位：取最近位移落在此範圍的歷史點
    var bearingMinDisplacementMeters: Double = 15
    var bearingMaxDisplacementMeters: Double = 25
    /// 小幅回退容許量：候選位置落後 lastMatched 超過此值時加權懲罰（不會使輸出距離回退）
    var monotonicToleranceMeters: Double = 10
    /// 前向偏離容許量與權重：候選超前預期位置超過容許量時加權懲罰，避免自交路線跳段
    var forwardDeviationToleranceMeters: Double = 10
    var forwardDeviationPenaltyWeight: Double   = 0.25
    /// 位移方位歷史筆數上限
    var headingHistoryLimit: Int         = 40
}

/// 寫入 checkpoint 的投影狀態（崩潰復原後延續）
struct RouteProjectionPersistedState: Codable, Equatable {
    var mode: RouteMatchMode
    var lastMatchedAlongMeters: Double
    var distanceMeters: Double
    var offRouteGpsMeters: Double
    var lastMatchedAt: Date?
}

struct RouteMatchStep: Equatable {
    var mode: RouteMatchMode
    /// 輸出距離（公尺，已乘 scaleFactor，單調不回退）
    var distanceMeters: Double
    /// 視窗內最佳候選的 crossTrack；視窗內無候選為 nil
    var crossTrackMeters: Double?
    var headingSource: RouteHeadingSource
}

// MARK: - Route Projection Engine

/// GPX 路線投影（純邏輯，CoreLocation-free）。
///
/// - 單調視窗：只在 `[lastMatched − 50, lastMatched + 250]`（路線公尺）內找點到線段的最近投影，
///   避免跳到折返路線的另一側或遠處的交叉點。
/// - 航向檢查：裝置航向有效（≥ 0）且精度 ≤ 45° 時使用；否則取最近 15–25 m 位移方位；
///   仍無效則跳過夾角檢查。夾角 > 90° 的路段（反向）不列為候選。
/// - 鎖定中 crossTrack > 80 m → `offRoute`，距離改以 GPS 增量累加；
///   偏離 / 搜尋中回到 40 m 內 → 重新鎖定（遲滯，避免在 40–80 m 間反覆切換）。
/// - 輸出距離 = 投影位置 × scaleFactor，與 GPS 增量取 max，永不回退。
struct RouteProjectionEngine {
    let config: RouteProjectionConfig
    let scaleFactor: Double
    let routeLengthMeters: Double

    private let lats: [Double]
    private let lons: [Double]
    /// cum[i] = 第 0 點到第 i 點的累計長度
    private let cum: [Double]

    private(set) var mode: RouteMatchMode = .searching
    /// 已匹配的最遠路線位置（公尺，未乘 scale）
    private(set) var lastMatchedAlongMeters: Double = 0
    /// 輸出距離（公尺，已乘 scale，單調）
    private(set) var distanceMeters: Double = 0
    /// 搜尋 / 偏離期間累計的 GPS 增量
    private var offRouteGpsMeters: Double = 0
    private var lastMatchedAt: Date?
    private var history: [(lat: Double, lon: Double)] = []

    init?(route: GPXRoute,
          scaleFactor: Double,
          config: RouteProjectionConfig = RouteProjectionConfig(),
          restored: RouteProjectionPersistedState? = nil) {
        guard route.isUsable else { return nil }
        var cumulative = [0.0]
        cumulative.reserveCapacity(route.latitudes.count)
        for i in 1..<route.latitudes.count {
            let d = GeoMath.distanceMeters(lat1: route.latitudes[i - 1], lon1: route.longitudes[i - 1],
                                           lat2: route.latitudes[i],     lon2: route.longitudes[i])
            guard d.isFinite else { return nil }
            cumulative.append(cumulative[i - 1] + d)
        }
        guard let total = cumulative.last, total > 0 else { return nil }
        self.config            = config
        self.scaleFactor       = (scaleFactor.isFinite && scaleFactor > 0) ? scaleFactor : 1
        self.lats              = route.latitudes
        self.lons              = route.longitudes
        self.cum               = cumulative
        self.routeLengthMeters = total

        if let s = restored {
            mode                   = s.mode
            lastMatchedAlongMeters = s.lastMatchedAlongMeters.isFinite ? min(max(0, s.lastMatchedAlongMeters), total) : 0
            distanceMeters         = s.distanceMeters.isFinite ? max(0, s.distanceMeters) : 0
            offRouteGpsMeters      = s.offRouteGpsMeters.isFinite ? max(0, s.offRouteGpsMeters) : 0
            lastMatchedAt          = s.lastMatchedAt
        }
    }

    /// 純投影距離 = 已匹配最遠路線位置 × scaleFactor（單調，不含 offRoute 期間的 GPS 增量）。
    /// 路線校正仲裁器用此值作為投影來源；`distanceMeters` 含 GPS fallback 累計並取 max，重鎖時會停滯
    var projectedDistanceMeters: Double { lastMatchedAlongMeters * scaleFactor }

    var persistedState: RouteProjectionPersistedState {
        RouteProjectionPersistedState(mode: mode,
                                      lastMatchedAlongMeters: lastMatchedAlongMeters,
                                      distanceMeters: distanceMeters,
                                      offRouteGpsMeters: offRouteGpsMeters,
                                      lastMatchedAt: lastMatchedAt)
    }

    /// 暫停恢復時清除位移方位歷史（暫停期間的位移不代表行進方向）
    mutating func resetMotionHistory() {
        history.removeAll()
    }

    @discardableResult
    mutating func ingest(_ input: RouteMatchInput) -> RouteMatchStep {
        guard input.latitude.isFinite, input.longitude.isFinite,
              (-90.0...90.0).contains(input.latitude), (-180.0...180.0).contains(input.longitude) else {
            return RouteMatchStep(mode: mode, distanceMeters: distanceMeters, crossTrackMeters: nil, headingSource: .none)
        }
        let delta = (input.gpsDeltaMeters.isFinite && input.gpsDeltaMeters > 0) ? input.gpsDeltaMeters : 0
        let heading = resolveHeading(input)

        switch mode {
        case .locked:
            let expectedAlong = lastMatchedAlongMeters + delta / scaleFactor
            let best = bestCandidate(lat: input.latitude, lon: input.longitude,
                                     lo: lastMatchedAlongMeters - config.backWindowMeters,
                                     hi: lastMatchedAlongMeters + config.forwardWindowMeters,
                                     expectedAlong: expectedAlong,
                                     heading: heading?.degrees)
            if let best, best.crossTrack <= config.maxCrossTrackMeters {
                applyMatch(along: best.along, at: input.timestamp)
                return step(best.crossTrack, heading)
            }
            mode = .offRoute
            offRouteGpsMeters = 0
            applyFallback(delta)
            return step(best?.crossTrack, heading)

        case .offRoute, .searching:
            applyFallback(delta)
            // 候選嚴格限制在預期位置（lastMatched + offRouteGpsMeters / scaleFactor）± relockWindowRadiusMeters 內，
            // 且下限不低於 lastMatched - backWindowMeters，避免全路線掃描與自交路線跳段。
            let expectedAlong = lastMatchedAlongMeters + offRouteGpsMeters / scaleFactor
            let lo = max(lastMatchedAlongMeters - config.backWindowMeters,
                         expectedAlong - config.relockWindowRadiusMeters)
            let hi = expectedAlong + config.relockWindowRadiusMeters
            let best = bestCandidate(lat: input.latitude, lon: input.longitude,
                                     lo: lo,
                                     hi: hi,
                                     expectedAlong: expectedAlong,
                                     heading: heading?.degrees)
            if let best, best.crossTrack <= config.relockCrossTrackMeters {
                mode = .locked
                offRouteGpsMeters = 0
                applyMatch(along: best.along, at: input.timestamp)
            }
            return step(best?.crossTrack, heading)
        }
    }

    // MARK: Private

    private func step(_ cross: Double?, _ heading: (degrees: Double, source: RouteHeadingSource)?) -> RouteMatchStep {
        RouteMatchStep(mode: mode, distanceMeters: distanceMeters,
                       crossTrackMeters: cross, headingSource: heading?.source ?? .none)
    }

    private mutating func applyMatch(along: Double, at time: Date) {
        if along > lastMatchedAlongMeters { lastMatchedAlongMeters = along }
        lastMatchedAt  = time
        distanceMeters = max(distanceMeters, lastMatchedAlongMeters * scaleFactor)
    }

    private mutating func applyFallback(_ delta: Double) {
        guard delta > 0 else { return }
        distanceMeters    += delta
        offRouteGpsMeters += delta
    }

    /// 航向：裝置航向（有效且精度 ≤ 上限）→ 最近 15–25 m 位移方位 → nil（跳過夾角檢查）
    private mutating func resolveHeading(_ input: RouteMatchInput) -> (degrees: Double, source: RouteHeadingSource)? {
        defer {
            history.append((input.latitude, input.longitude))
            if history.count > config.headingHistoryLimit {
                history.removeFirst(history.count - config.headingHistoryLimit)
            }
        }
        if let c = input.course,
           c.degrees.isFinite, c.degrees >= 0,
           c.accuracyDegrees.isFinite, c.accuracyDegrees >= 0,
           c.accuracyDegrees <= config.maxCourseAccuracyDegrees {
            return (GeoMath.normalizedDegrees(c.degrees), .course)
        }
        for past in history.reversed() {
            let d = GeoMath.distanceMeters(lat1: past.lat, lon1: past.lon,
                                           lat2: input.latitude, lon2: input.longitude)
            guard d >= config.bearingMinDisplacementMeters else { continue }
            guard d <= config.bearingMaxDisplacementMeters else { return nil }
            return (GeoMath.bearingDegrees(lat1: past.lat, lon1: past.lon,
                                           lat2: input.latitude, lon2: input.longitude), .displacement)
        }
        return nil
    }

    /// 視窗內點到線段投影的最佳候選。
    /// 排序鍵：crossTrack + 落後懲罰（落後 lastMatched 超過容許量的部分 × 0.5）
    ///       + 前向偏離懲罰（超前 expectedAlong 超過容許量的部分 × forwardDeviationPenaltyWeight），
    /// 同分取最接近 expectedAlong 者。
    private func bestCandidate(lat: Double, lon: Double, lo rawLo: Double, hi rawHi: Double,
                               expectedAlong: Double,
                               heading: Double?) -> (along: Double, crossTrack: Double)? {
        guard rawLo.isFinite, rawHi.isFinite, expectedAlong.isFinite else { return nil }
        let lo = max(0, rawLo)
        let hi = min(routeLengthMeters, rawHi)
        guard hi >= lo, cum.count >= 2 else { return nil }

        let k = GeoMath.earthRadiusMeters * Double.pi / 180
        let cosLat = cos(lat * Double.pi / 180)
        let behindLimit = lastMatchedAlongMeters - config.monotonicToleranceMeters
        let aheadLimit  = expectedAlong + config.forwardDeviationToleranceMeters

        var best: (along: Double, crossTrack: Double, score: Double)?
        var i = max(0, firstSegmentIndex(endingAtOrAfter: lo))
        while i < cum.count - 1, cum[i] <= hi {
            defer { i += 1 }
            let segLen = cum[i + 1] - cum[i]
            // 將線段裁切至單調視窗 [lo, hi] 交集，避免長直路段在視窗邊界無頂點時誤被略過
            let tMin = segLen > 1e-9 ? min(1, max(0, (lo - cum[i]) / segLen)) : 0
            let tMax = segLen > 1e-9 ? min(1, max(0, (hi - cum[i]) / segLen)) : 1
            guard tMax >= tMin else { continue }
            // 本地平面（以定位點為原點，公尺）
            let ax = (lons[i] - lon) * cosLat * k,     ay = (lats[i] - lat) * k
            let bx = (lons[i + 1] - lon) * cosLat * k, by = (lats[i + 1] - lat) * k
            let dx = bx - ax, dy = by - ay
            let len2 = dx * dx + dy * dy
            var t = tMin
            if len2 > 1e-9 { t = min(tMax, max(tMin, -(ax * dx + ay * dy) / len2)) }
            let px = ax + t * dx, py = ay + t * dy
            let cross = (px * px + py * py).squareRoot()
            let along = cum[i] + t * segLen
            guard cross.isFinite, along >= lo - 1e-6, along <= hi + 1e-6 else { continue }

            if let h = heading, segLen > 0.5 {
                let segBearing = GeoMath.bearingDegrees(lat1: lats[i], lon1: lons[i], lat2: lats[i + 1], lon2: lons[i + 1])
                if GeoMath.angularDifference(h, segBearing) > config.maxHeadingDiffDegrees { continue }
            }

            let behindPenalty  = along < behindLimit ? (behindLimit - along) * 0.5 : 0
            let forwardPenalty = along > aheadLimit  ? (along - aheadLimit) * config.forwardDeviationPenaltyWeight : 0
            let score = cross + behindPenalty + forwardPenalty
            if let b = best {
                let closer = abs(along - expectedAlong) < abs(b.along - expectedAlong)
                if score < b.score - 1e-6 || (abs(score - b.score) <= 1e-6 && closer) {
                    best = (along, cross, score)
                }
            } else {
                best = (along, cross, score)
            }
        }
        return best.map { ($0.along, $0.crossTrack) }
    }

    /// 第一個終點累計長度 ≥ value 的路段索引（二分搜尋）
    private func firstSegmentIndex(endingAtOrAfter value: Double) -> Int {
        var lo = 1, hi = cum.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if cum[mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }
}

// MARK: - Shadow Summary

/// 路線投影 Shadow 統計（只記錄，不影響水站 / 校正 / UI 主距離）。
/// 偏差 = routeMatchedDistance − effectiveDistance（公尺），每個移動中的 tick 記錄一次。
struct RouteShadowSummary: Codable, Equatable {
    var routeName: String?
    var routeLengthMeters: Double
    var scaleFactor: Double
    var sampleCount: Int = 0
    var lockedSampleCount: Int = 0
    var absDeviationSumMeters: Double = 0
    var maxAbsDeviationMeters: Double = 0
    var finalRouteMatchedMeters: Double = 0
    var finalEffectiveMeters: Double = 0

    init(routeName: String?, routeLengthMeters: Double, scaleFactor: Double) {
        self.routeName         = routeName
        self.routeLengthMeters = routeLengthMeters
        self.scaleFactor       = scaleFactor
    }

    var averageAbsDeviationMeters: Double? {
        sampleCount > 0 ? absDeviationSumMeters / Double(sampleCount) : nil
    }

    var lockedRatio: Double? {
        sampleCount > 0 ? Double(lockedSampleCount) / Double(sampleCount) : nil
    }

    /// 結束時的偏差（route − effective）
    var finalDeviationMeters: Double { finalRouteMatchedMeters - finalEffectiveMeters }

    mutating func record(routeMatchedMeters: Double, effectiveMeters: Double, mode: RouteMatchMode) {
        guard routeMatchedMeters.isFinite, effectiveMeters.isFinite else { return }
        let dev = abs(routeMatchedMeters - effectiveMeters)
        sampleCount           += 1
        if mode == .locked { lockedSampleCount += 1 }
        absDeviationSumMeters += dev
        maxAbsDeviationMeters  = max(maxAbsDeviationMeters, dev)
        finalRouteMatchedMeters = routeMatchedMeters
        finalEffectiveMeters    = effectiveMeters
    }

    func encodedJSON() -> Data? { try? JSONEncoder().encode(self) }

    static func decode(_ data: Data?) -> RouteShadowSummary? {
        data.flatMap { try? JSONDecoder().decode(RouteShadowSummary.self, from: $0) }
    }
}

/// 寫入 checkpoint 的 shadow 狀態
struct RouteShadowCheckpointState: Codable, Equatable {
    var engine: RouteProjectionPersistedState
    var summary: RouteShadowSummary
}
