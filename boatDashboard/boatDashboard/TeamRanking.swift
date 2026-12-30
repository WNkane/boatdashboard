import Foundation

// MARK: - 隊友即時排名：純邏輯層
//
// 本檔只放可單元測試的純邏輯（不 import CoreLocation / MapKit）：
// - TeamRankingParticipant / Row / Snapshot  排名輸入與輸出
// - TeamRankingRoute                          路線折線（累計里程 + 最近線段投影）
// - TeamRankingEngine                         三種排序基準（路線 / 行進方向 / 直線距離）
// - TeamSpeedEstimator                        隊友速度估算（15 秒平滑窗、異常跳點過濾）
// - TeamRankingHeading                        「我的行進方向」取值規則
// - TeamRankingFormat                         配速 / 速度 / 前後距離顯示文字
// - TeamRankingAnnounceInterval / Speech / EventAnnouncer / PeriodicScheduler / AnnouncementCoordinator
//                                             名次變化與定時播報的判定與文案
//
// 資料來源只有 Supabase positions 既有欄位（lat / lng / speed_kmh / heading / updated_at / hr_bpm / power_w），
// 不新增後端欄位、不改上傳 payload。

// MARK: - Inputs

/// 排名參與者（呼叫端已過濾無座標者）
struct TeamRankingParticipant: Equatable {
    var deviceId: String
    var nickname: String
    var coordinate: TeamCoordinate
    var updatedAt: Date?
    var hrBpm: Int?
    var powerW: Int?
    var isMe: Bool

    init(deviceId: String, nickname: String, coordinate: TeamCoordinate, updatedAt: Date? = nil,
         hrBpm: Int? = nil, powerW: Int? = nil, isMe: Bool = false) {
        self.deviceId = deviceId; self.nickname = nickname; self.coordinate = coordinate
        self.updatedAt = updatedAt; self.hrBpm = hrBpm; self.powerW = powerW; self.isMe = isMe
    }
}

/// 排序基準
enum TeamRankingBasis: String, Equatable {
    /// 沿 GPX 路線投影里程
    case route
    /// 無路線：依我的行進方向估算前後
    case heading
    /// 無路線且方向未知：只依直線距離（名次是距離序，不代表前後）
    case distanceOnly

    /// 表頭 / 表尾的基準說明
    var label: String {
        switch self {
        case .route:        return "依 GPX 路線里程排序"
        case .heading:      return "依我的行進方向估算前後（無路線）"
        case .distanceOnly: return "方向未知，依直線距離排序"
        }
    }
}

// MARK: - Local geometry

/// 近距離平面近似（等距圓柱投影）：dx = Δlng·cos(lat₀)·R、dy = Δlat·R（弧度）。
/// 隊友間距離通常 < 數公里，誤差遠小於 GPS 誤差；不適用於跨越極區或上百公里的距離。
enum TeamRankingGeometry {
    /// 以 origin 為原點的區域平面座標（公尺；x = 東、y = 北）
    static func localOffsetMeters(from origin: TeamCoordinate, to p: TeamCoordinate) -> (dx: Double, dy: Double) {
        let r = TeamDistance.earthRadiusMeters
        let lat0 = origin.lat * .pi / 180
        var dLng = p.lng - origin.lng
        // 跨換日線：取較短的一側
        if dLng > 180 { dLng -= 360 } else if dLng < -180 { dLng += 360 }
        let dx = dLng * .pi / 180 * cos(lat0) * r
        let dy = (p.lat - origin.lat) * .pi / 180 * r
        return (dx, dy)
    }

    /// 把 me → p 的相對向量投影到行進方向軸（heading：0 = 北、順時針，度）。正 = 前方、負 = 後方
    static func signedMetersAlongHeading(from me: TeamCoordinate, to p: TeamCoordinate, headingDegrees: Double) -> Double {
        let (dx, dy) = localOffsetMeters(from: me, to: p)
        let h = headingDegrees * .pi / 180
        return dx * sin(h) + dy * cos(h)
    }
}

// MARK: - Route

/// 排名用路線折線：預先算累計里程，對任一座標做「最近線段投影」。
///
/// 限制（stateless 最近投影）：每次只看幾何距離最近的線段，不記憶上一次投影位置。
/// 折返路線（去回同路）或自交路線（8 字、繞圈）上，去程 / 回程線段重疊或交會處，
/// 可能投影到另一側的線段，造成里程跳到回程（或反之）。這類路線的前後判斷僅供參考。
struct TeamRankingRoute: Equatable {
    /// 與 RouteProjectionConfig.maxCrossTrackMeters 對齊：超過即視為偏離路線
    static let maxCrossTrackMeters: Double = RouteProjectionConfig().maxCrossTrackMeters

    let points: [TeamCoordinate]
    /// cumulative[i] = 起點到 points[i] 的 haversine 累計里程（公尺）
    let cumulative: [Double]
    var totalMeters: Double { cumulative.last ?? 0 }

    /// 預算的線段向量（區域平面公尺）：投影每秒被呼叫，避免逐段重算三角函數
    struct Segment: Equatable {
        var originLat: Double
        var originLng: Double
        var cosOriginLat: Double
        var dx: Double
        var dy: Double
        var len2: Double
        var lengthMeters: Double
    }
    let segments: [Segment]

    struct Projection: Equatable {
        /// 沿路線里程（公尺）
        var alongMeters: Double
        /// 到最近線段的垂直距離（公尺）
        var crossTrackMeters: Double
        var isOffRoute: Bool { crossTrackMeters > TeamRankingRoute.maxCrossTrackMeters }
    }

    /// 非法座標點略過；有效點 < 2 或總長 0 → nil（呼叫端退回 heading / distanceOnly）
    init?(points raw: [TeamCoordinate]) {
        let pts = raw.filter(\.isValid)
        guard pts.count >= 2 else { return nil }
        var cum: [Double] = [0]
        cum.reserveCapacity(pts.count)
        for i in 1..<pts.count {
            cum.append(cum[i - 1] + TeamDistance.haversineMeters(pts[i - 1], pts[i]))
        }
        guard let total = cum.last, total.isFinite, total > 0 else { return nil }
        points = pts
        cumulative = cum
        segments = (0..<(pts.count - 1)).map { i in
            let ab = TeamRankingGeometry.localOffsetMeters(from: pts[i], to: pts[i + 1])
            return Segment(originLat: pts[i].lat, originLng: pts[i].lng,
                           cosOriginLat: cos(pts[i].lat * .pi / 180),
                           dx: ab.dx, dy: ab.dy, len2: ab.dx * ab.dx + ab.dy * ab.dy,
                           lengthMeters: cum[i + 1] - cum[i])
        }
    }

    /// 由補給計畫的 GPX 路線建立（不可用時 nil）
    init?(gpxRoute: GPXRoute) {
        guard gpxRoute.isUsable else { return nil }
        let pts = zip(gpxRoute.latitudes, gpxRoute.longitudes).map { TeamCoordinate(lat: $0, lng: $1) }
        self.init(points: pts)
    }

    /// 最近線段投影；crossTrack 相同時取較前面的線段（結果穩定）
    func project(_ c: TeamCoordinate) -> Projection {
        var best = Projection(alongMeters: 0, crossTrackMeters: .infinity)
        let r = TeamDistance.earthRadiusMeters
        for (i, seg) in segments.enumerated() {
            var dLng = c.lng - seg.originLng
            if dLng > 180 { dLng -= 360 } else if dLng < -180 { dLng += 360 }
            let apx = dLng * .pi / 180 * seg.cosOriginLat * r
            let apy = (c.lat - seg.originLat) * .pi / 180 * r
            var t = 0.0
            if seg.len2 > 0 {
                t = min(max((apx * seg.dx + apy * seg.dy) / seg.len2, 0), 1)
            }
            let ex = apx - t * seg.dx, ey = apy - t * seg.dy
            let cross = (ex * ex + ey * ey).squareRoot()
            if cross < best.crossTrackMeters {
                best = Projection(alongMeters: cumulative[i] + t * seg.lengthMeters, crossTrackMeters: cross)
            }
        }
        return best
    }
}

// MARK: - Output

struct TeamRankingRow: Equatable, Identifiable {
    /// 序位名次（1 起，不跳號）
    var rank: Int
    var participant: TeamRankingParticipant
    /// 相對我的距離差：正 = 前方、負 = 後方；route = 對方里程 − 我的里程；heading = 行進方向投影；distanceOnly = nil
    var signedGapMeters: Double?
    /// 與我的直線距離（公尺）
    var straightDistanceMeters: Double
    /// updated_at 距今 > 30 秒（TeamMetricsFreshness）；自己列恆為 false
    var isStale: Bool
    /// 15 秒平滑速度；樣本不足為 nil
    var speedMps: Double?
    /// route 基準下 crossTrack > 80 m
    var offRoute: Bool

    var id: String { participant.deviceId }
    var isMe: Bool { participant.isMe }
}

struct TeamRankingSnapshot: Equatable {
    var basis: TeamRankingBasis
    var rows: [TeamRankingRow]
    var myRank: Int
    /// 前方最近（gap > 0 中最小者）；只考慮未過時、未偏離路線的隊友；distanceOnly 為 nil
    var nearestAhead: TeamRankingRow?
    /// 後方最近（gap < 0 中絕對值最小者）；條件同上
    var nearestBehind: TeamRankingRow?

    /// 只有自己
    var isSolo: Bool { rows.count <= 1 }
    var myRow: TeamRankingRow? { rows.first(where: \.isMe) }
    var deviceIds: Set<String> { Set(rows.map(\.id)) }
}

// MARK: - Engine

enum TeamRankingEngine {
    /// gap 差 < 0.5 m 視同並列位置，改用暱稱 → deviceId 排序（避免 GPS 抖動造成順序閃動）
    static let tieToleranceMeters: Double = 0.5

    /// 建立排名快照。
    /// - participants：已過濾無座標者；同 deviceId 只取第一筆；非法座標略過。
    /// - route：可用路線（nil → 退回 heading / distanceOnly）。
    /// - headingDegrees：我的行進方向（nil 或非有限值 → distanceOnly）。
    /// - speeds：deviceId → 速度（m/s），由 TeamSpeedEstimator 算好傳入。
    /// 我不在名單或我無合法座標 → nil。
    static func snapshot(participants: [TeamRankingParticipant],
                         route: TeamRankingRoute?,
                         headingDegrees: Double?,
                         now: Date,
                         speeds: [String: Double] = [:]) -> TeamRankingSnapshot? {
        var seen = Set<String>()
        let list = participants.filter { p in
            guard p.coordinate.isValid, !seen.contains(p.deviceId) else { return false }
            seen.insert(p.deviceId)
            return true
        }
        guard let me = list.first(where: \.isMe) else { return nil }

        let heading = headingDegrees.flatMap { $0.isFinite ? $0 : nil }
        let basis: TeamRankingBasis = route != nil ? .route : (heading != nil ? .heading : .distanceOnly)

        struct Item {
            var p: TeamRankingParticipant
            var gap: Double?
            var straight: Double
            var offRoute: Bool
        }

        var items: [Item] = []
        switch basis {
        case .route:
            let r = route!   // basis == .route 保證非 nil
            let mine = r.project(me.coordinate)
            for p in list {
                let proj = p.isMe ? mine : r.project(p.coordinate)
                items.append(Item(p: p, gap: p.isMe ? 0 : proj.alongMeters - mine.alongMeters,
                                  straight: p.isMe ? 0 : TeamDistance.haversineMeters(me.coordinate, p.coordinate),
                                  offRoute: proj.isOffRoute))
            }
        case .heading:
            for p in list {
                items.append(Item(p: p,
                                  gap: p.isMe ? 0 : TeamRankingGeometry.signedMetersAlongHeading(
                                      from: me.coordinate, to: p.coordinate, headingDegrees: heading!),
                                  straight: p.isMe ? 0 : TeamDistance.haversineMeters(me.coordinate, p.coordinate),
                                  offRoute: false))
            }
        case .distanceOnly:
            for p in list {
                items.append(Item(p: p, gap: nil,
                                  straight: p.isMe ? 0 : TeamDistance.haversineMeters(me.coordinate, p.coordinate),
                                  offRoute: false))
            }
        }

        let gapKey: (Item) -> Double = { $0.gap ?? 0 }
        let distanceKey: (Item) -> Double = { $0.straight }
        let nameOf: (Item) -> String = { $0.p.nickname }
        let idOf: (Item) -> String = { $0.p.deviceId }
        let ordered: [Item]
        switch basis {
        case .route:
            // 未偏離者在前、偏離者在後；各組內依里程差降冪
            let onRoute: [Item] = sortedWithTies(items.filter { !$0.offRoute }, key: gapKey, descending: true,
                                                 nickname: nameOf, id: idOf)
            let off: [Item] = sortedWithTies(items.filter { $0.offRoute }, key: gapKey, descending: true,
                                             nickname: nameOf, id: idOf)
            ordered = onRoute + off
        case .heading:
            ordered = sortedWithTies(items, key: gapKey, descending: true, nickname: nameOf, id: idOf)
        case .distanceOnly:
            // 自己第一列，其餘依直線距離升冪
            let mine: [Item] = items.filter { $0.p.isMe }
            let others: [Item] = sortedWithTies(items.filter { !$0.p.isMe }, key: distanceKey, descending: false,
                                                nickname: nameOf, id: idOf)
            ordered = mine + others
        }

        let rows: [TeamRankingRow] = ordered.enumerated().map { idx, it in
            TeamRankingRow(rank: idx + 1, participant: it.p, signedGapMeters: it.gap,
                           straightDistanceMeters: it.straight,
                           isStale: it.p.isMe ? false : TeamMetricsFreshness.isStale(updatedAt: it.p.updatedAt, now: now),
                           speedMps: speeds[it.p.deviceId], offRoute: it.offRoute)
        }
        let myRank = rows.first(where: \.isMe)?.rank ?? 1

        var ahead: TeamRankingRow?
        var behind: TeamRankingRow?
        // 自己偏離路線時投影里程不可靠，前後最近一律 nil（避免「第 1 名在後方」之類矛盾）
        if basis != .distanceOnly, rows.first(where: \.isMe)?.offRoute != true {
            // 前後最近只看「未過時、未偏離路線」的隊友：過時位置不能代表現在誰在旁邊；
            // 偏離者的投影里程不可靠（且排名已被排到最後，避免播報與表格矛盾）。
            // gap == 0（並肩 / 同被夾在路線起終點）依名次歸側，避免落空顯示「前方無人 / 後方無人」。
            let candidates = rows.filter { !$0.isMe && !$0.isStale && !$0.offRoute }
            // 同 gap 時取名次最接近我者
            ahead = candidates.filter { ($0.signedGapMeters ?? 0) > 0 || (($0.signedGapMeters ?? 0) == 0 && $0.rank < myRank) }
                .sorted { a, b in
                    let ga = a.signedGapMeters ?? 0, gb = b.signedGapMeters ?? 0
                    return ga != gb ? ga < gb : a.rank > b.rank
                }.first
            behind = candidates.filter { ($0.signedGapMeters ?? 0) < 0 || (($0.signedGapMeters ?? 0) == 0 && $0.rank > myRank) }
                .sorted { a, b in
                    let ga = a.signedGapMeters ?? 0, gb = b.signedGapMeters ?? 0
                    return ga != gb ? ga > gb : a.rank < b.rank
                }.first
        }
        return TeamRankingSnapshot(basis: basis, rows: rows, myRank: myRank,
                                   nearestAhead: ahead, nearestBehind: behind)
    }

    /// 依 key 排序後，把相鄰差 < tieToleranceMeters 的連續項目視為同一並列群組（鏈式：A≈B、B≈C 即同組），
    /// 群組內改依暱稱字串序 → deviceId。直接在比較函式內用容差會違反嚴格弱序，排序結果不穩定。
    static func sortedWithTies<T>(_ items: [T], key: (T) -> Double, descending: Bool,
                                  nickname: (T) -> String, id: (T) -> String) -> [T] {
        let byTiebreak: (T, T) -> Bool = { a, b in
            let na = nickname(a), nb = nickname(b)
            if na != nb { return na < nb }
            return id(a) < id(b)
        }
        let base = items.sorted { a, b in
            let ka = key(a), kb = key(b)
            if ka != kb { return descending ? ka > kb : ka < kb }
            return byTiebreak(a, b)
        }
        var result: [T] = []
        result.reserveCapacity(base.count)
        var group: [T] = []
        for item in base {
            if let last = group.last, abs(key(last) - key(item)) >= tieToleranceMeters {
                result += group.sorted(by: byTiebreak)
                group = []
            }
            group.append(item)
        }
        result += group.sorted(by: byTiebreak)
        return result
    }
}

// MARK: - Speed estimator

/// 隊友速度估算（per-device 樣本歷史）。樣本來源：positions 的座標 + updated_at。
///
/// 異常跳點：與上一個基準樣本的瞬時速度 > 上限（SportMode.maxReasonableSpeedMps，跑步 7.5 / 公路車 28 m/s）
/// → 丟棄該樣本且不更新基準。若直接拿後續正常點與舊基準比較，GPS 真的「跳過去」（例如重新定位）後會永遠被判異常，
/// 所以另存「候選新基準」：連續 2 個彼此一致（兩者之間速度 ≤ 上限、時間遞增）的新位置 → 清掉舊歷史、改以它們為新基準。
struct TeamSpeedEstimator {
    static let windowSeconds: TimeInterval = 15
    static let minSpanSeconds: TimeInterval = 4
    /// 窗內樣本不足時的後備跨度上限：位置上傳約每 50 m 一筆（跑步 5'30"/km ≈ 16.5 秒、慢跑更久）
    /// 或 30 秒心跳，相鄰樣本常 > 15 秒；不後備的話配速會長期顯示「--」
    static let maxFallbackSpanSeconds: TimeInterval = 40
    /// 最新樣本距今超過此秒數 → 速度未知（與 TeamMetricsFreshness 同為 30 秒）
    static let staleAfterSeconds: TimeInterval = 30
    static let maxSamplesPerDevice = 40
    static let retentionSeconds: TimeInterval = 60
    /// 跳點後確認新基準所需的連續一致樣本數
    static let jumpConfirmCount = 2

    struct Sample: Equatable {
        var coordinate: TeamCoordinate
        var at: Date
    }

    enum IngestResult: Equatable {
        case accepted
        /// 跳點後連續一致樣本達標，改用新基準（舊歷史清除）
        case acceptedNewBaseline
        case rejectedInvalidCoordinate
        /// 與上一樣本時間差 ≤ 0（重複 / 亂序）
        case rejectedNonIncreasingTime
        case rejectedJump
    }

    private(set) var samples: [String: [Sample]] = [:]
    /// 跳點候選（尚未被確認為新基準）
    private(set) var pendingJumps: [String: [Sample]] = [:]

    @discardableResult
    mutating func ingest(deviceId: String, coordinate: TeamCoordinate, at: Date, maxSpeedMps: Double) -> IngestResult {
        guard coordinate.isValid else { return .rejectedInvalidCoordinate }
        let s = Sample(coordinate: coordinate, at: at)
        guard let last = samples[deviceId]?.last else {
            samples[deviceId] = [s]
            pendingJumps[deviceId] = nil
            return .accepted
        }
        guard at.timeIntervalSince(last.at) > 0 else { return .rejectedNonIncreasingTime }
        if let p = pendingJumps[deviceId]?.last, at.timeIntervalSince(p.at) <= 0 {
            return .rejectedNonIncreasingTime
        }

        if Self.speed(from: last, to: s) <= maxSpeedMps {
            samples[deviceId, default: []].append(s)
            pendingJumps[deviceId] = nil
            prune(deviceId)
            return .accepted
        }

        // 異常跳點：不更新基準，記為候選
        if let p = pendingJumps[deviceId]?.last, Self.speed(from: p, to: s) <= maxSpeedMps {
            var candidates = pendingJumps[deviceId] ?? []
            candidates.append(s)
            if candidates.count >= Self.jumpConfirmCount {
                samples[deviceId] = candidates
                pendingJumps[deviceId] = nil
                prune(deviceId)
                return .acceptedNewBaseline
            }
            pendingJumps[deviceId] = candidates
        } else {
            pendingJumps[deviceId] = [s]
        }
        return .rejectedJump
    }

    /// 15 秒平滑速度（m/s）：以最新樣本為窗尾，取窗內最早樣本到最新樣本的 haversine 距離 / 時間差。
    /// 窗內跨度不足（上傳稀疏，見 maxFallbackSpanSeconds）時退回前一筆樣本，跨度上限 40 秒。
    /// 樣本 < 2、可用跨度 < 4 秒、或最新樣本距今 > 30 秒 → nil（UI 顯示「--」，不假造）。
    func speedMps(deviceId: String, now: Date) -> Double? {
        guard let list = samples[deviceId], list.count >= 2, let latest = list.last else { return nil }
        guard now.timeIntervalSince(latest.at) <= Self.staleAfterSeconds else { return nil }
        let windowStart = latest.at.addingTimeInterval(-Self.windowSeconds)
        var earliest = list.first(where: { $0.at >= windowStart }) ?? latest
        if latest.at.timeIntervalSince(earliest.at) < Self.minSpanSeconds {
            let prev = list[list.count - 2]
            guard latest.at.timeIntervalSince(prev.at) <= Self.maxFallbackSpanSeconds else { return nil }
            earliest = prev
        }
        let span = latest.at.timeIntervalSince(earliest.at)
        guard span >= Self.minSpanSeconds else { return nil }
        let v = TeamDistance.haversineMeters(earliest.coordinate, latest.coordinate) / span
        return v.isFinite ? v : nil
    }

    /// 所有已知裝置的速度（nil 者不列入）
    func speeds(now: Date) -> [String: Double] {
        var out: [String: Double] = [:]
        for id in samples.keys {
            if let v = speedMps(deviceId: id, now: now) { out[id] = v }
        }
        return out
    }

    /// 某裝置目前保留的樣本（舊 → 新）
    func history(for deviceId: String) -> [Sample] { samples[deviceId] ?? [] }

    mutating func forget(_ deviceId: String) {
        samples[deviceId] = nil
        pendingJumps[deviceId] = nil
    }

    mutating func reset() {
        samples.removeAll()
        pendingJumps.removeAll()
    }

    /// 只留最新樣本 60 秒內、最多 40 筆
    private mutating func prune(_ deviceId: String) {
        guard var list = samples[deviceId], let latest = list.last else { return }
        let cutoff = latest.at.addingTimeInterval(-Self.retentionSeconds)
        list.removeAll { $0.at < cutoff }
        if list.count > Self.maxSamplesPerDevice {
            list.removeFirst(list.count - Self.maxSamplesPerDevice)
        }
        samples[deviceId] = list
    }

    private static func speed(from a: Sample, to b: Sample) -> Double {
        let dt = b.at.timeIntervalSince(a.at)
        guard dt > 0 else { return .infinity }
        return TeamDistance.haversineMeters(a.coordinate, b.coordinate) / dt
    }
}

// MARK: - My heading

/// 「我的行進方向」取值（純函式）：
/// 1. 自己最近樣本的位移方位：從最新樣本往回找第一個與最新樣本相距 ≥ 15 m 的樣本，取其指向最新樣本的方位。
/// 2. 否則採用上傳時的 heading（CLLocation.course），且 speed_kmh ≥ 3 才採信（低速時 course 不可靠）。
/// 3. 皆無 → nil（排名退回 distanceOnly）。
enum TeamRankingHeading {
    static let minDisplacementMeters: Double = 15
    static let minReportedSpeedKmh: Double = 3

    static func resolve(recentSamples: [TeamSpeedEstimator.Sample],
                        reportedHeading: Double?, reportedSpeedKmh: Double?) -> Double? {
        if let latest = recentSamples.last {
            for s in recentSamples.dropLast().reversed()
            where TeamDistance.haversineMeters(s.coordinate, latest.coordinate) >= minDisplacementMeters {
                return TeamDistance.bearingDegrees(from: s.coordinate, to: latest.coordinate)
            }
        }
        if let h = reportedHeading, h.isFinite, h >= 0, h < 360,
           let v = reportedSpeedKmh, v.isFinite, v >= minReportedSpeedKmh {
            return h
        }
        return nil
    }
}

// MARK: - Format

enum TeamRankingFormat {
    /// 低於此速度不顯示配速（避免「99'59"」之類的天文數字）
    static let minPaceSpeedMps: Double = 0.5
    /// |gap| < 5 m 顯示「就在旁邊」
    static let besideThresholdMeters: Double = 5

    /// 跑步配速：「5'30" /km」；nil / 非有限 / < 0.5 m/s → "--"
    static func paceText(speedMps: Double?) -> String {
        guard let v = speedMps, v.isFinite, v >= minPaceSpeedMps else { return "--" }
        let secPerKm = Int((1000 / v).rounded())
        return "\(secPerKm / 60)'\(String(format: "%02d", secPerKm % 60))\" /km"
    }

    /// 公路車速度：「28.5 km/h」（一位小數）；nil / 非有限 / 負值 → "--"
    static func speedText(speedMps: Double?) -> String {
        guard let v = speedMps, v.isFinite, v >= 0 else { return "--" }
        return String(format: "%.1f km/h", v * 3.6)
    }

    /// 「前方 120 m」「後方 80 m」「就在旁邊」；≥ 1000 m 用 km 一位小數（TeamDistance.formatDistance）；nil → "--"
    static func gapText(signedMeters: Double?) -> String {
        guard let g = signedMeters, g.isFinite else { return "--" }
        if abs(g) < besideThresholdMeters { return "就在旁邊" }
        return (g > 0 ? "前方 " : "後方 ") + TeamDistance.formatDistance(abs(g))
    }
}

// MARK: - Announce settings

/// 定時播報間隔。rawValue = 分鐘數（0 = 關閉），持久化用
enum TeamRankingAnnounceInterval: Int, CaseIterable, Identifiable {
    case off = 0
    case one = 1
    case three = 3
    case five = 5
    case ten = 10

    var id: Int { rawValue }
    var minutes: Int { rawValue }
    var seconds: TimeInterval? { self == .off ? nil : TimeInterval(rawValue * 60) }

    var label: String {
        self == .off ? "關閉" : "每 \(rawValue) 分鐘"
    }

    /// 持久化值還原；未知值 → 關閉
    static func fromStored(_ raw: Int) -> TeamRankingAnnounceInterval {
        TeamRankingAnnounceInterval(rawValue: raw) ?? .off
    }
}

// MARK: - Speech text

enum TeamRankingSpeech {
    /// 名次變化（被超越 / 名次上升）：medium——不打斷補給 / 間歇 / 高心率（high），可插在每公里報時（low）之前
    static let eventPriority: AnnouncementPriority = .medium
    /// 定時播報：low——同每公里報時，不打斷任何較高優先播報
    static let periodicPriority: AnnouncementPriority = .low

    /// 播報距離：取整公尺（最少 1）；取整後 ≥ 1000 → 「1.2 公里」
    static func spokenDistance(_ meters: Double) -> String {
        guard meters.isFinite else { return "" }
        let rounded = max(1, abs(meters).rounded())
        if rounded >= 1000 { return String(format: "%.1f 公里", rounded / 1000) }
        return "\(Int(rounded)) 公尺"
    }

    static func spokenName(_ nickname: String) -> String {
        let t = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "隊友" : t
    }

    /// 「前方 120 公尺阿明」
    static func aheadPhrase(_ row: TeamRankingRow) -> String {
        "前方 \(spokenDistance(row.signedGapMeters ?? 0))\(spokenName(row.participant.nickname))"
    }

    /// 「後方 80 公尺小華」
    static func behindPhrase(_ row: TeamRankingRow) -> String {
        "後方 \(spokenDistance(row.signedGapMeters ?? 0))\(spokenName(row.participant.nickname))"
    }

    /// 定時內容：「目前第 3 名，前方 120 公尺阿明，後方 80 公尺小華」；無前方 / 後方省略該段。
    /// - 只有自己 → nil（不播：沒有比較對象，定時播報只會吵）。
    /// - distanceOnly → nil（名次是直線距離序而非前後序，唸出「第 X 名」會誤導）。
    static func periodicText(snapshot: TeamRankingSnapshot?) -> String? {
        guard let s = snapshot, !s.isSolo, s.basis != .distanceOnly else { return nil }
        var parts = ["目前第 \(s.myRank) 名"]
        if let a = s.nearestAhead { parts.append(aheadPhrase(a)) }
        if let b = s.nearestBehind { parts.append(behindPhrase(b)) }
        return parts.joined(separator: "，")
    }

    /// 「被超越了，目前第 4 名，前方 30 公尺阿明」
    static func overtakenText(snapshot: TeamRankingSnapshot) -> String {
        var s = "被超越了，目前第 \(snapshot.myRank) 名"
        if let a = snapshot.nearestAhead { s += "，" + aheadPhrase(a) }
        return s
    }

    /// 「名次上升，目前第 2 名，後方 20 公尺小華」
    static func rankUpText(snapshot: TeamRankingSnapshot) -> String {
        var s = "名次上升，目前第 \(snapshot.myRank) 名"
        if let b = snapshot.nearestBehind { s += "，" + behindPhrase(b) }
        return s
    }
}

// MARK: - Event announcer

/// 名次變化播報狀態機（每次 tick 餵 snapshot）。規則：
/// 1. 首次觀察（或 snapshot 曾為 nil 之後）只建立基準，不播。
/// 2. 參與者集合改變（加入 / 離開 / 掉線回來）、排序基準改變、或偏離路線者集合改變：只重置基準，不播（名次跳動不是超越）。
/// 3. distanceOnly 基準：名次不是前後序，只更新基準、不觸發。
/// 4. 名次變差 → 「被超越了…」；名次變好 → 「名次上升…」。
/// 5. 冷卻 60 秒：冷卻內的變化不播且更新基準（不延後補播）。
/// 6. enabled = false：不播但照常更新基準（重新開啟時不會拿舊名次比較而誤播）。
struct TeamRankingEventAnnouncer {
    static let cooldownSeconds: TimeInterval = 60

    private(set) var baselineRank: Int?
    private(set) var baselineMembers: Set<String>?
    private(set) var baselineBasis: TeamRankingBasis?
    /// 偏離路線者集合：有人跨過 80 m 門檻時名次會瞬間跳動，比照成員變動只重置基準
    private(set) var baselineOffRouteIds: Set<String>?
    private(set) var lastAnnouncedAt: Date?

    mutating func observe(_ snapshot: TeamRankingSnapshot?, now: Date, enabled: Bool) -> String? {
        guard let snap = snapshot else {
            baselineRank = nil; baselineMembers = nil; baselineBasis = nil; baselineOffRouteIds = nil
            return nil
        }
        let members = snap.deviceIds
        let offRouteIds = Set(snap.rows.filter(\.offRoute).map(\.id))
        defer {
            baselineRank = snap.myRank
            baselineMembers = members
            baselineBasis = snap.basis
            baselineOffRouteIds = offRouteIds
        }
        guard let prev = baselineRank, baselineMembers == members, baselineBasis == snap.basis,
              baselineOffRouteIds == offRouteIds else { return nil }
        guard snap.basis != .distanceOnly, snap.myRank != prev else { return nil }
        guard enabled else { return nil }
        if let last = lastAnnouncedAt, now.timeIntervalSince(last) < Self.cooldownSeconds, now >= last {
            return nil
        }
        lastAnnouncedAt = now
        return snap.myRank > prev
            ? TeamRankingSpeech.overtakenText(snapshot: snap)
            : TeamRankingSpeech.rankUpText(snapshot: snap)
    }

    mutating func reset() {
        baselineRank = nil
        baselineMembers = nil
        baselineBasis = nil
        baselineOffRouteIds = nil
        lastAnnouncedAt = nil
    }
}

// MARK: - Periodic scheduler

/// 定時播報排程：
/// - configure(interval:now:)：首次到期 = now + interval（設定當下不立即播）；改間隔即重新起算。
/// - poll(now:)：到期回 true，並把下次到期推進到「> now 的下一個倍數」（錯過的不補播、不連發）。
/// - interval = off：永不到期。
/// 內容為 nil（單人 / distanceOnly / 無 snapshot）時由呼叫端略過不播，排程照常推進（不延後重試）。
struct TeamRankingPeriodicScheduler {
    private(set) var interval: TeamRankingAnnounceInterval = .off
    private(set) var nextDueAt: Date?

    mutating func configure(interval: TeamRankingAnnounceInterval, now: Date) {
        self.interval = interval
        nextDueAt = interval.seconds.map { now.addingTimeInterval($0) }
    }

    mutating func poll(now: Date) -> Bool {
        guard let step = interval.seconds, let due = nextDueAt else { return false }
        // 系統時鐘大幅回撥：重新起算，避免卡到追回原到期時間
        if due.timeIntervalSince(now) > step {
            nextDueAt = now.addingTimeInterval(step)
            return false
        }
        guard now >= due else { return false }
        let missed = (now.timeIntervalSince(due) / step).rounded(.down) + 1
        nextDueAt = due.addingTimeInterval(missed * step)
        return true
    }
}

// MARK: - Coordinator

/// 一則待播的排名播報
struct TeamRankingAnnouncement: Equatable {
    var text: String
    var priority: AnnouncementPriority
}

/// 組合事件播報與定時播報（兩個開關互不影響）。控制器每次 tick 呼叫一次。
struct TeamRankingAnnouncementCoordinator {
    private(set) var events = TeamRankingEventAnnouncer()
    private(set) var periodic = TeamRankingPeriodicScheduler()

    mutating func configure(interval: TeamRankingAnnounceInterval, now: Date) {
        periodic.configure(interval: interval, now: now)
    }

    /// 回傳本次要播的內容（事件 medium 在前、定時 low 在後）
    mutating func tick(snapshot: TeamRankingSnapshot?, now: Date, eventEnabled: Bool) -> [TeamRankingAnnouncement] {
        var out: [TeamRankingAnnouncement] = []
        if let text = events.observe(snapshot, now: now, enabled: eventEnabled) {
            out.append(TeamRankingAnnouncement(text: text, priority: TeamRankingSpeech.eventPriority))
        }
        if periodic.poll(now: now), let text = TeamRankingSpeech.periodicText(snapshot: snapshot) {
            out.append(TeamRankingAnnouncement(text: text, priority: TeamRankingSpeech.periodicPriority))
        }
        return out
    }

    /// 離隊 / 換隊：清除名次基準與冷卻，定時排程以目前間隔重新起算
    mutating func reset(now: Date) {
        events.reset()
        periodic.configure(interval: periodic.interval, now: now)
    }
}
