import Foundation
import CoreTransferable
import UniformTypeIdentifiers

// MARK: - 輸入模型（與 SwiftData 解耦）

/// FIT 匯出的逐秒資料點（值型別）。沿用 `ActivityDataPoint` 的缺值記法：
/// 經緯度皆 0 = 該秒無定位、心率 0 = 無心率、功率 nil = 無功率計（0 W 為真實值）。
struct FITExportPoint: Equatable {
    var timestamp: Date
    var latitude: Double = 0
    var longitude: Double = 0
    var altitudeMeters: Double = 0
    var speedKmh: Double = 0
    var heartRateBpm: Int = 0
    var cadence: Int = 0
    var powerWatts: Int? = nil

    /// 有限、在合法範圍且不是 (0, 0)
    var hasValidCoordinate: Bool {
        latitude.isFinite && longitude.isFinite
            && !(latitude == 0 && longitude == 0)
            && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

/// FIT 匯出的活動摘要與逐秒點（值型別）。只含本人紀錄欄位（不含隊友位置 / 名稱等）。
/// 摘要欄位 0 / nil 視為缺值（匯出為 FIT invalid，不以 0 冒充）。
struct FITExportActivity: Equatable {
    var sportMode: SportMode
    var startTime: Date
    var endTime: Date? = nil
    var movingDurationSec: Double? = nil
    var totalDistanceMeters: Double = 0
    var maxSpeedKmh: Double = 0
    var averageHeartRate: Int = 0
    var maxHeartRate: Int = 0
    var averageCadence: Double = 0
    var maxCadence: Int = 0
    var averagePowerWatts: Double? = nil
    var maxPowerWatts: Int? = nil
    var normalizedPowerWatts: Double? = nil
    var trainingStressScore: Double? = nil
    var intensityFactor: Double? = nil
    var points: [FITExportPoint] = []
}

// MARK: - FIT 協定常數

enum FITProtocol {
    static let headerSize: UInt8       = 14
    static let protocolVersion: UInt8  = 0x20
    static let profileVersion: UInt16  = 2132
    /// FIT epoch：1989-12-31 00:00:00 UTC（Unix 秒）
    static let fitEpochUnix: TimeInterval = 631_065_600
    static let productName = "BonkFree"
    /// development（不冒充 Garmin = 1）
    static let manufacturerDevelopment: UInt16 = 255

    static let invalidUInt8: UInt8   = 0xFF
    static let invalidUInt16: UInt16 = 0xFFFF
    static let invalidUInt32: UInt32 = 0xFFFF_FFFF
    static let invalidSInt32: Int32  = 0x7FFF_FFFF

    enum BaseType: UInt8 {
        case enumType = 0x00
        case uint8    = 0x02
        case string   = 0x07
        case uint16   = 0x84
        case sint32   = 0x85
        case uint32   = 0x86
    }

    enum MesgNum: UInt16 {
        case fileId   = 0
        case session  = 18
        case lap      = 19
        case record   = 20
        case event    = 21
        case activity = 34
    }

    /// 本檔使用的 local message type
    enum LocalType: UInt8 {
        case fileId = 0, event, record, lap, session, activity
    }

    /// FIT Profile `event` 型別。注意：lap = 9、session = 8（6 為 power_up、7 為 off_course）。
    enum Event: UInt8 {
        case timer    = 0
        case session  = 8
        case lap      = 9
        case activity = 26
    }

    enum EventType: UInt8 {
        case start   = 0
        case stop    = 1
        case stopAll = 4
    }

    /// 運動對應（sport, sub_sport）
    /// - 跑步：running(1) / generic(0)
    /// - 公路車：cycling(2) / road(7)
    /// - 龍舟：paddling(19) / generic(0)。Strava 對 paddling 的活動類型對應待真機上傳驗證。
    static func sport(for mode: SportMode) -> (sport: UInt8, subSport: UInt8) {
        switch mode {
        case .running:     return (1, 0)
        case .roadCycling: return (2, 7)
        case .dragonBoat:  return (19, 0)
        }
    }

    // MARK: CRC-16（FIT nibble table）

    static let crcTable: [UInt16] = [
        0x0000, 0xCC01, 0xD801, 0x1400, 0xF001, 0x3C00, 0x2800, 0xE401,
        0xA001, 0x6C00, 0x7800, 0xB401, 0x5000, 0x9C01, 0x8801, 0x4400,
    ]

    static func crc16<S: Sequence>(_ bytes: S, seed: UInt16 = 0) -> UInt16 where S.Element == UInt8 {
        var crc = seed
        for byte in bytes {
            // 低 nibble
            var tmp = crcTable[Int(crc & 0xF)]
            crc = (crc >> 4) & 0x0FFF
            crc = crc ^ tmp ^ crcTable[Int(byte & 0xF)]
            // 高 nibble
            tmp = crcTable[Int(crc & 0xF)]
            crc = (crc >> 4) & 0x0FFF
            crc = crc ^ tmp ^ crcTable[Int((byte >> 4) & 0xF)]
        }
        return crc
    }
}

// MARK: - 數值轉換（缺值 / 非有限 → nil = invalid；有限值一律 clamp 至合法範圍，不溢位）

enum FITValue {
    /// Date → FIT 時間戳（秒，自 FIT epoch 起，無條件捨去）。早於 epoch clamp 為 0；非有限值為 nil。
    static func timestamp(_ date: Date) -> UInt32? {
        let t = date.timeIntervalSince1970 - FITProtocol.fitEpochUnix
        guard t.isFinite else { return nil }
        return UInt32(min(max(t.rounded(.down), 0), Double(FITProtocol.invalidUInt32 - 1)))
    }

    /// 度 → semicircles（degrees × 2^31 / 180，四捨五入）。非有限或超出 ±90 / ±180 為 nil；
    /// clamp 至 Int32.min...Int32.max-1（+180° 恰為 2^31 會溢位，且 Int32.max 是 invalid 值）。
    static func semicircles(_ degrees: Double, isLatitude: Bool) -> Int32? {
        let limit: Double = isLatitude ? 90 : 180
        guard degrees.isFinite, abs(degrees) <= limit else { return nil }
        let raw = (degrees * 2_147_483_648.0 / 180.0).rounded()
        let clamped = min(max(raw, Double(Int32.min)), Double(Int32.max - 1))
        return Int32(clamped)
    }

    /// Double → Int（四捨五入）；非有限為 nil，極端值先 clamp 避免 Int 轉換溢位 crash
    static func roundedInt(_ v: Double?) -> Int? {
        guard let v, v.isFinite else { return nil }
        return Int(min(max(v.rounded(), -1e15), 1e15))
    }

    /// 整數平均（Double 累計，極端值不溢位；結果經 `roundedInt` clamp）。空陣列為 nil。
    static func mean(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sum = values.reduce(0.0) { $0 + Double($1) }
        return roundedInt(sum / Double(values.count))
    }

    static func uint8(_ v: Int?) -> UInt8? {
        guard let v else { return nil }
        return UInt8(min(max(v, 0), Int(FITProtocol.invalidUInt8) - 1))
    }

    static func uint16(_ v: Int?) -> UInt16? {
        guard let v else { return nil }
        return UInt16(min(max(v, 0), Int(FITProtocol.invalidUInt16) - 1))
    }

    /// (v + offset) × scale 四捨五入後 clamp 至 0...0xFFFE
    static func scaledUInt16(_ v: Double?, scale: Double, offset: Double = 0) -> UInt16? {
        guard let v, v.isFinite else { return nil }
        let x = ((v + offset) * scale).rounded()
        guard x.isFinite else { return nil }
        return UInt16(min(max(x, 0), Double(FITProtocol.invalidUInt16 - 1)))
    }

    /// (v + offset) × scale 四捨五入後 clamp 至 0...0xFFFFFFFE
    static func scaledUInt32(_ v: Double?, scale: Double, offset: Double = 0) -> UInt32? {
        guard let v, v.isFinite else { return nil }
        let x = ((v + offset) * scale).rounded()
        guard x.isFinite else { return nil }
        return UInt32(min(max(x, 0), Double(FITProtocol.invalidUInt32 - 1)))
    }
}

// MARK: - 欄位與訊息編碼

struct FITField {
    let number: UInt8
    let baseType: FITProtocol.BaseType
    let bytes: [UInt8]

    static func enumValue(_ number: UInt8, _ v: UInt8?) -> FITField {
        FITField(number: number, baseType: .enumType, bytes: [v ?? FITProtocol.invalidUInt8])
    }

    static func uint8(_ number: UInt8, _ v: UInt8?) -> FITField {
        FITField(number: number, baseType: .uint8, bytes: [v ?? FITProtocol.invalidUInt8])
    }

    static func uint16(_ number: UInt8, _ v: UInt16?) -> FITField {
        FITField(number: number, baseType: .uint16, bytes: FITBytes.le16(v ?? FITProtocol.invalidUInt16))
    }

    static func uint32(_ number: UInt8, _ v: UInt32?) -> FITField {
        FITField(number: number, baseType: .uint32, bytes: FITBytes.le32(v ?? FITProtocol.invalidUInt32))
    }

    static func sint32(_ number: UInt8, _ v: Int32?) -> FITField {
        FITField(number: number, baseType: .sint32,
                 bytes: FITBytes.le32(UInt32(bitPattern: v ?? FITProtocol.invalidSInt32)))
    }

    /// FIT 欄位 size 為 UInt8：字串內容最多 254 bytes + null terminator = 255
    static let maxStringContentBytes = 254

    /// UTF-8 + null terminator（size = bytes + 1）。超過 254 bytes 時以 Character 為單位截斷，
    /// 不切斷 UTF-8 多位元組字元，definition size 不會溢位。
    static func string(_ number: UInt8, _ s: String) -> FITField {
        var content: [UInt8] = []
        for ch in s {
            let chBytes = Array(String(ch).utf8)
            guard content.count + chBytes.count <= maxStringContentBytes else { break }
            content += chBytes
        }
        return FITField(number: number, baseType: .string, bytes: content + [0])
    }
}

enum FITBytes {
    static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
    }
}

/// 依 local type 寫入 definition（首次或欄位配置改變時）與 data message
struct FITRecordWriter {
    private struct Definition: Equatable {
        var globalNum: UInt16
        var fields: [[UInt8]]   // [number, size, baseType]
    }

    private(set) var bytes: [UInt8] = []
    private var definitions: [UInt8: Definition] = [:]

    mutating func write(_ local: FITProtocol.LocalType, _ global: FITProtocol.MesgNum, _ fields: [FITField]) {
        let localType = local.rawValue & 0x0F
        let def = Definition(globalNum: global.rawValue,
                             fields: fields.map { [$0.number, UInt8($0.bytes.count), $0.baseType.rawValue] })
        if definitions[localType] != def {
            bytes.append(0x40 | localType)
            bytes.append(0)                       // reserved
            bytes.append(0)                       // architecture: little endian
            bytes += FITBytes.le16(global.rawValue)
            bytes.append(UInt8(fields.count))
            for f in def.fields { bytes += f }
            definitions[localType] = def
        }
        bytes.append(localType)
        for f in fields { bytes += f.bytes }
    }
}

// MARK: - 推導值（排序、距離、計時、爬升、摘要）

struct FITDerivedActivity {
    /// 暫停判定：相鄰點間隔超過此秒數
    static let pauseGapSec: Double = 10
    /// 隱含速度超過模式上限 × 此倍數的段不累計距離
    static let implausibleSpeedFactor: Double = 2
    /// 距離縮放比（摘要 / 推導）合理範圍；超出不縮放
    static let distanceScaleRange: ClosedRange<Double> = 0.2...5
    /// 爬升死區（公尺）
    static let altitudeDeadbandMeters: Double = 2

    let sportMode: SportMode
    /// 依時間排序（同秒保留、原順序為次序），已排除非有限時間戳
    let points: [FITExportPoint]
    /// 每點累計距離（公尺）；無任何距離資訊時全為 nil
    let cumulativeDistances: [Double?]
    let startDate: Date
    let endDate: Date
    let totalElapsedSec: Double
    let totalTimerSec: Double
    let totalDistanceMeters: Double?
    let avgSpeedMps: Double?
    let maxSpeedMps: Double?
    let ascentMeters: Double?
    let descentMeters: Double?
    let hasCadenceSensor: Bool
    let avgHeartRate: Int?
    let maxHeartRate: Int?
    let avgCadence: Int?
    let maxCadence: Int?
    let avgPowerWatts: Int?
    let maxPowerWatts: Int?
    let normalizedPowerWatts: Int?
    let trainingStressScore: Double?
    let intensityFactor: Double?
    let firstPosition: FITExportPoint?
    let lastPosition: FITExportPoint?

    init(_ a: FITExportActivity) {
        sportMode = a.sportMode
        let sorted = a.points.enumerated()
            .filter { $0.element.timestamp.timeIntervalSince1970.isFinite }
            .sorted { l, r in
                l.element.timestamp != r.element.timestamp
                    ? l.element.timestamp < r.element.timestamp
                    : l.offset < r.offset
            }
            .map { $0.element }
        points = sorted

        // 起訖：涵蓋所有點（點早於開始 / 晚於結束時擴張），確保 event 包住 record
        let rawStart = a.startTime.timeIntervalSince1970.isFinite
            ? a.startTime
            : (sorted.first?.timestamp ?? Date(timeIntervalSince1970: FITProtocol.fitEpochUnix))
        let start = min(rawStart, sorted.first?.timestamp ?? rawStart)
        var end = a.endTime.flatMap { $0.timeIntervalSince1970.isFinite ? $0 : nil }
            ?? sorted.last?.timestamp ?? start
        if let last = sorted.last?.timestamp, last > end { end = last }
        if end < start { end = start }
        startDate = start
        endDate   = end
        let elapsed = max(0, end.timeIntervalSince(start))
        totalElapsedSec = elapsed

        // 計時：移動時間優先；否則經過時間扣除 > 10 秒的點間隔
        var gapSum = 0.0
        for i in sorted.indices.dropFirst() {
            let dt = sorted[i].timestamp.timeIntervalSince(sorted[i - 1].timestamp)
            if dt > Self.pauseGapSec { gapSum += dt }
        }
        let rawTimer: Double
        if let m = a.movingDurationSec, m.isFinite, m >= 0 {
            rawTimer = m
        } else {
            rawTimer = elapsed - gapSum
        }
        let timer = min(max(rawTimer, 0), elapsed)
        totalTimerSec = timer

        // 距離：session 用摘要值；摘要缺時用推導值；皆無為 nil（invalid）
        let distances = Self.cumulativeDistances(sorted, sportMode: a.sportMode,
                                                 summaryMeters: a.totalDistanceMeters)
        cumulativeDistances = distances
        let derivedTotal: Double? = distances.last.flatMap { $0 }
        let total: Double?
        if a.totalDistanceMeters.isFinite, a.totalDistanceMeters > 0 {
            total = a.totalDistanceMeters
        } else if let d = derivedTotal, d > 0 {
            total = d
        } else {
            total = nil
        }
        totalDistanceMeters = total

        if let d = total, timer > 0 {
            avgSpeedMps = d / timer
        } else {
            avgSpeedMps = nil
        }

        if a.maxSpeedKmh.isFinite, a.maxSpeedKmh > 0 {
            maxSpeedMps = a.maxSpeedKmh / 3.6
        } else {
            maxSpeedMps = sorted.compactMap(Self.recordSpeedMps).max()
        }

        let elevation = Self.ascentDescent(sorted)
        ascentMeters  = elevation?.ascent
        descentMeters = elevation?.descent

        // 心率：摘要優先，摘要缺時由點位推導
        let hrValues = sorted.map(\.heartRateBpm).filter { $0 > 0 }
        if a.averageHeartRate > 0 {
            avgHeartRate = a.averageHeartRate
        } else if hrValues.isEmpty {
            avgHeartRate = nil
        } else {
            avgHeartRate = FITValue.mean(hrValues)
        }
        maxHeartRate = a.maxHeartRate > 0 ? Optional(a.maxHeartRate) : hrValues.max()

        // 踏頻：全程皆 0 視為無感測器
        let cadenceSensor = sorted.contains { $0.cadence > 0 }
        hasCadenceSensor = cadenceSensor
        let cadValues = sorted.map(\.cadence).filter { $0 > 0 }
        if a.averageCadence.isFinite, a.averageCadence > 0 {
            avgCadence = FITValue.roundedInt(a.averageCadence)
        } else if cadValues.isEmpty {
            avgCadence = nil
        } else {
            avgCadence = FITValue.mean(cadValues)
        }
        maxCadence = a.maxCadence > 0 ? Optional(a.maxCadence) : cadValues.max()

        // 功率：摘要優先；摘要缺時由點位推導（含 0 W）
        let powerValues = sorted.compactMap(\.powerWatts).map { max(0, $0) }
        if let avg = a.averagePowerWatts, avg.isFinite {
            avgPowerWatts = FITValue.roundedInt(avg)
        } else if powerValues.isEmpty {
            avgPowerWatts = nil
        } else {
            avgPowerWatts = FITValue.mean(powerValues)
        }
        maxPowerWatts = a.maxPowerWatts ?? powerValues.max()
        normalizedPowerWatts = FITValue.roundedInt(a.normalizedPowerWatts)
        trainingStressScore  = a.trainingStressScore.flatMap { $0.isFinite ? $0 : nil }
        intensityFactor      = a.intensityFactor.flatMap { $0.isFinite ? $0 : nil }

        firstPosition = sorted.first(where: { $0.hasValidCoordinate })
        lastPosition  = sorted.last(where: { $0.hasValidCoordinate })
    }

    /// record 的 speed：非有限 / 負值 → nil；座標缺且速度 0 → nil（無定位時的 0 不冒充靜止）
    static func recordSpeedMps(_ p: FITExportPoint) -> Double? {
        guard p.speedKmh.isFinite, p.speedKmh >= 0 else { return nil }
        if !p.hasValidCoordinate && p.speedKmh == 0 { return nil }
        return p.speedKmh / 3.6
    }

    /// 逐點累計距離（單調不減）。
    /// - 有 ≥ 2 個有效座標：相鄰有效座標 haversine 累計；段間隔 > 10 秒、≤ 0 或隱含速度 > 模式上限 × 2 的段不累計。
    ///   無座標的點沿用前值。
    /// - 否則有正速度：相鄰點梯形速度積分（dt ≤ 10 秒才積，速度 clamp 至模式上限 × 2）。
    /// - 皆無：全為 nil。
    /// 推導總和 > 0 且摘要距離 > 0 時，以摘要 / 推導比例縮放（比例在 0.2...5 才縮放），使終點對齊摘要。
    static func cumulativeDistances(_ points: [FITExportPoint], sportMode: SportMode,
                                    summaryMeters: Double) -> [Double?] {
        let n = points.count
        guard n > 0 else { return [] }
        let maxSpeed = sportMode.maxReasonableSpeedMps * implausibleSpeedFactor
        var raw = [Double](repeating: 0, count: n)

        let validCount = points.filter(\.hasValidCoordinate).count
        if validCount >= 2 {
            var total = 0.0
            var lastValid: Int?
            for i in 0..<n {
                let p = points[i]
                if p.hasValidCoordinate {
                    if let j = lastValid {
                        let q = points[j]
                        let dt = p.timestamp.timeIntervalSince(q.timestamp)
                        let d = GeoMath.distanceMeters(lat1: q.latitude, lon1: q.longitude,
                                                       lat2: p.latitude, lon2: p.longitude)
                        if dt > 0, dt <= pauseGapSec, d.isFinite, d >= 0, d / dt <= maxSpeed {
                            total += d
                        }
                    }
                    lastValid = i
                }
                raw[i] = total
            }
        } else if points.contains(where: { $0.speedKmh.isFinite && $0.speedKmh > 0 }) {
            func v(_ p: FITExportPoint) -> Double {
                guard p.speedKmh.isFinite, p.speedKmh > 0 else { return 0 }
                return min(p.speedKmh / 3.6, maxSpeed)
            }
            var total = 0.0
            for i in 0..<n {
                if i > 0 {
                    let dt = points[i].timestamp.timeIntervalSince(points[i - 1].timestamp)
                    if dt > 0, dt <= pauseGapSec {
                        total += (v(points[i - 1]) + v(points[i])) / 2 * dt
                    }
                }
                raw[i] = total
            }
        } else {
            return [Double?](repeating: nil, count: n)
        }

        if let final = raw.last, final > 0, summaryMeters.isFinite, summaryMeters > 0 {
            let ratio = summaryMeters / final
            if distanceScaleRange.contains(ratio) {
                raw = raw.map { $0 * ratio }
            }
        }
        return raw.map { Optional($0) }
    }

    /// 高度死區法：只計有效座標且高度有限的點；相鄰間隔 > 10 秒重設參考點。無任何可用高度 → nil。
    static func ascentDescent(_ points: [FITExportPoint]) -> (ascent: Double, descent: Double)? {
        var ref: Double?
        var lastTime: Date?
        var ascent = 0.0, descent = 0.0
        var any = false
        for p in points where p.hasValidCoordinate && p.altitudeMeters.isFinite {
            any = true
            if let r = ref, let lt = lastTime {
                let dt = p.timestamp.timeIntervalSince(lt)
                if dt >= 0 && dt <= pauseGapSec {
                    let diff = p.altitudeMeters - r
                    if diff >= altitudeDeadbandMeters {
                        ascent += diff
                        ref = p.altitudeMeters
                    } else if diff <= -altitudeDeadbandMeters {
                        descent += -diff
                        ref = p.altitudeMeters
                    }
                } else {
                    ref = p.altitudeMeters
                }
            } else {
                ref = p.altitudeMeters
            }
            lastTime = p.timestamp
        }
        return any ? (ascent, descent) : nil
    }
}

// MARK: - Encoder

enum FITEncoder {

    /// 產生完整 FIT activity 檔：file_id → event(start) → record（暫停間隔插入 event stop / start）
    /// → event(stop_all) → lap → session → activity。空紀錄亦產生結構完整檔案（record 0 筆）。
    /// - Parameter timeZone: activity.local_timestamp 的時區（測試注入固定時區）
    static func encode(_ activity: FITExportActivity, timeZone: TimeZone = .current) -> Data {
        let d = FITDerivedActivity(activity)
        var w = FITRecordWriter()
        let startTs = FITValue.timestamp(d.startDate)
        let endTs   = FITValue.timestamp(d.endDate)
        let sport   = FITProtocol.sport(for: d.sportMode)

        // file_id
        w.write(.fileId, .fileId, [
            .enumValue(0, 4),                                         // type: activity
            .uint16(1, FITProtocol.manufacturerDevelopment),          // manufacturer
            .uint16(2, 0),                                            // product
            .uint32(4, startTs),                                      // time_created
            .string(8, FITProtocol.productName),                      // product_name
        ])

        writeEvent(&w, timestamp: startTs, type: .start)

        var lastRecordTs: UInt32 = startTs ?? 0
        var previous: FITExportPoint?
        for (i, p) in d.points.enumerated() {
            if let prev = previous,
               p.timestamp.timeIntervalSince(prev.timestamp) > FITDerivedActivity.pauseGapSec {
                writeEvent(&w, timestamp: monotonic(FITValue.timestamp(prev.timestamp), after: lastRecordTs),
                           type: .stop)
                writeEvent(&w, timestamp: monotonic(FITValue.timestamp(p.timestamp), after: lastRecordTs),
                           type: .start)
            }
            let ts = monotonic(FITValue.timestamp(p.timestamp), after: lastRecordTs)
            lastRecordTs = ts
            writeRecord(&w, point: p, timestamp: ts, distance: d.cumulativeDistances[i],
                        hasCadenceSensor: d.hasCadenceSensor)
            previous = p
        }

        let finalTs = endTs.map { max($0, lastRecordTs) }
        writeEvent(&w, timestamp: finalTs, type: .stopAll)

        let elapsed  = FITValue.scaledUInt32(d.totalElapsedSec, scale: 1000)
        let timer    = FITValue.scaledUInt32(d.totalTimerSec, scale: 1000)
        let distance = FITValue.scaledUInt32(d.totalDistanceMeters, scale: 100)
        let avgSpd16 = FITValue.scaledUInt16(d.avgSpeedMps, scale: 1000)
        let maxSpd16 = FITValue.scaledUInt16(d.maxSpeedMps, scale: 1000)
        let startLat = d.firstPosition.flatMap { FITValue.semicircles($0.latitude, isLatitude: true) }
        let startLon = d.firstPosition.flatMap { FITValue.semicircles($0.longitude, isLatitude: false) }
        let endLat   = d.lastPosition.flatMap { FITValue.semicircles($0.latitude, isLatitude: true) }
        let endLon   = d.lastPosition.flatMap { FITValue.semicircles($0.longitude, isLatitude: false) }
        let avgHR    = FITValue.uint8(d.avgHeartRate)
        let maxHR    = FITValue.uint8(d.maxHeartRate)
        let avgCad   = FITValue.uint8(d.avgCadence)
        let maxCad   = FITValue.uint8(d.maxCadence)
        let avgPower = FITValue.uint16(d.avgPowerWatts)
        let maxPower = FITValue.uint16(d.maxPowerWatts)
        let ascent   = FITValue.uint16(FITValue.roundedInt(d.ascentMeters))
        let descent  = FITValue.uint16(FITValue.roundedInt(d.descentMeters))

        // lap（單圈）
        w.write(.lap, .lap, [
            .uint16(254, 0),                                          // message_index
            .uint32(253, finalTs),                                    // timestamp
            .enumValue(0, FITProtocol.Event.lap.rawValue),            // event
            .enumValue(1, FITProtocol.EventType.stop.rawValue),       // event_type
            .uint32(2, startTs),                                      // start_time
            .sint32(3, startLat), .sint32(4, startLon),               // start_position
            .sint32(5, endLat), .sint32(6, endLon),                   // end_position
            .uint32(7, elapsed),                                      // total_elapsed_time
            .uint32(8, timer),                                        // total_timer_time
            .uint32(9, distance),                                     // total_distance
            .uint16(13, avgSpd16),                                    // avg_speed
            .uint16(14, maxSpd16),                                    // max_speed
            .uint8(15, avgHR), .uint8(16, maxHR),                     // avg / max heart_rate
            .uint8(17, avgCad), .uint8(18, maxCad),                   // avg / max cadence
            .uint16(19, avgPower), .uint16(20, maxPower),             // avg / max power
            .uint16(21, ascent), .uint16(22, descent),                // total_ascent / descent
            .enumValue(25, sport.sport),                              // sport
        ])

        // session
        w.write(.session, .session, [
            .uint16(254, 0),                                          // message_index
            .uint32(253, finalTs),                                    // timestamp
            .enumValue(0, FITProtocol.Event.session.rawValue),        // event
            .enumValue(1, FITProtocol.EventType.stop.rawValue),       // event_type
            .uint32(2, startTs),                                      // start_time
            .sint32(3, startLat), .sint32(4, startLon),               // start_position
            .enumValue(5, sport.sport),                               // sport
            .enumValue(6, sport.subSport),                            // sub_sport
            .uint32(7, elapsed),                                      // total_elapsed_time
            .uint32(8, timer),                                        // total_timer_time
            .uint32(9, distance),                                     // total_distance
            .uint16(14, avgSpd16),                                    // avg_speed（session 為 14）
            .uint16(15, maxSpd16),                                    // max_speed
            .uint8(16, avgHR), .uint8(17, maxHR),                     // avg / max heart_rate
            .uint8(18, avgCad), .uint8(19, maxCad),                   // avg / max cadence
            .uint16(20, avgPower), .uint16(21, maxPower),             // avg / max power
            .uint16(22, ascent), .uint16(23, descent),                // total_ascent / descent
            .uint16(25, 0),                                           // first_lap_index
            .uint16(26, 1),                                           // num_laps
            .uint16(34, FITValue.uint16(d.normalizedPowerWatts)),     // normalized_power
            .uint16(35, FITValue.scaledUInt16(d.trainingStressScore, scale: 10)),   // training_stress_score
            .uint16(36, FITValue.scaledUInt16(d.intensityFactor, scale: 1000)),     // intensity_factor
            .uint32(124, FITValue.scaledUInt32(d.avgSpeedMps, scale: 1000)),        // enhanced_avg_speed
            .uint32(125, FITValue.scaledUInt32(d.maxSpeedMps, scale: 1000)),        // enhanced_max_speed
        ])

        // activity
        w.write(.activity, .activity, [
            .uint32(253, finalTs),                                    // timestamp
            .uint32(0, timer),                                        // total_timer_time
            .uint16(1, 1),                                            // num_sessions
            .enumValue(2, 0),                                         // type: manual
            .enumValue(3, FITProtocol.Event.activity.rawValue),       // event
            .enumValue(4, FITProtocol.EventType.stop.rawValue),       // event_type
            .uint32(5, localTimestamp(finalTs, at: d.endDate, timeZone: timeZone)), // local_timestamp
        ])

        return assemble(records: w.bytes)
    }

    /// Header（14 bytes，含 header CRC）＋ records ＋ file CRC。
    /// file CRC 依 FIT SDK（Encode.Close / fitparse 驗證方式）涵蓋 header 與 records 全部位元組。
    static func assemble(records: [UInt8]) -> Data {
        var header: [UInt8] = [FITProtocol.headerSize, FITProtocol.protocolVersion]
        header += FITBytes.le16(FITProtocol.profileVersion)
        header += FITBytes.le32(UInt32(clamping: records.count))
        header += Array(".FIT".utf8)
        header += FITBytes.le16(FITProtocol.crc16(header))
        var file = header + records
        file += FITBytes.le16(FITProtocol.crc16(file))
        return Data(file)
    }

    // MARK: Private

    private static func monotonic(_ ts: UInt32?, after last: UInt32) -> UInt32 {
        max(ts ?? last, last)
    }

    private static func writeEvent(_ w: inout FITRecordWriter, timestamp: UInt32?, type: FITProtocol.EventType) {
        w.write(.event, .event, [
            .uint32(253, timestamp),                                  // timestamp
            .enumValue(0, FITProtocol.Event.timer.rawValue),          // event: timer
            .enumValue(1, type.rawValue),                             // event_type
            .uint8(4, 0),                                             // event_group
        ])
    }

    private static func writeRecord(_ w: inout FITRecordWriter, point p: FITExportPoint, timestamp: UInt32,
                                    distance: Double?, hasCadenceSensor: Bool) {
        let hasPosition = p.hasValidCoordinate
        let lat = hasPosition ? FITValue.semicircles(p.latitude, isLatitude: true) : nil
        let lon = hasPosition ? FITValue.semicircles(p.longitude, isLatitude: false) : nil
        let altitude: Double? = hasPosition && p.altitudeMeters.isFinite ? p.altitudeMeters : nil
        let speed = FITDerivedActivity.recordSpeedMps(p)
        let hr: UInt8? = p.heartRateBpm > 0 ? FITValue.uint8(p.heartRateBpm) : nil
        // 踏頻單位約定：既有儲存值為 CSC 曲柄 rpm（BluetoothCadenceManager.parseCSCMeasurement 以
        // 曲柄轉數 / 時間算 rpm）。龍舟槳頻、公路車踏頻、跑步單腳 strides/min 皆同此單位，
        // 因此直接寫入 FIT record.cadence（rpm）即正確；Strava 等平台對跑步會 ×2 顯示為 spm。
        // 前提：若未來跑步改存雙腳 spm，此處需改為 ÷2 並以 fractional_cadence 保留半步。
        let cadence: UInt8? = hasCadenceSensor ? FITValue.uint8(p.cadence) : nil
        w.write(.record, .record, [
            .uint32(253, timestamp),                                          // timestamp
            .sint32(0, lat),                                                  // position_lat
            .sint32(1, lon),                                                  // position_long
            .uint16(2, FITValue.scaledUInt16(altitude, scale: 5, offset: 500)),   // altitude
            .uint8(3, hr),                                                    // heart_rate
            .uint8(4, cadence),                                               // cadence
            .uint32(5, FITValue.scaledUInt32(distance, scale: 100)),          // distance
            .uint16(6, FITValue.scaledUInt16(speed, scale: 1000)),            // speed
            .uint16(7, FITValue.uint16(p.powerWatts)),                        // power
            .uint32(73, FITValue.scaledUInt32(speed, scale: 1000)),           // enhanced_speed
            .uint32(78, FITValue.scaledUInt32(altitude, scale: 5, offset: 500)),  // enhanced_altitude
        ])
    }

    /// local_timestamp = UTC FIT 時間 + 時區 offset（秒），clamp 至合法範圍
    static func localTimestamp(_ utc: UInt32?, at date: Date, timeZone: TimeZone) -> UInt32? {
        guard let utc else { return nil }
        let offset = Int64(timeZone.secondsFromGMT(for: date))
        let local = Int64(utc) + offset
        return UInt32(min(max(local, 0), Int64(FITProtocol.invalidUInt32) - 1))
    }
}

// MARK: - 檔名 / 暫存檔 / Transferable

enum FITFileNaming {
    /// `yyyyMMdd-HHmm-<模式>.fit`（startTime 依指定時區的本地時間；模式用中文顯示名稱）
    static func fileName(sportMode: SportMode, startTime: Date, timeZone: TimeZone = .current) -> String {
        let stamp: String
        if startTime.timeIntervalSince1970.isFinite {
            let f = DateFormatter()
            f.calendar   = Calendar(identifier: .gregorian)
            f.locale     = Locale(identifier: "en_US_POSIX")
            f.timeZone   = timeZone
            f.dateFormat = "yyyyMMdd-HHmm"
            stamp = f.string(from: startTime)
        } else {
            stamp = "activity"
        }
        return "\(stamp)-\(sanitized(sportMode.displayName)).fit"
    }

    /// 移除路徑 / 保留字元，空白以底線取代
    static func sanitized(_ s: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = s.components(separatedBy: invalid).joined()
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "_")
        return cleaned.isEmpty ? "activity" : cleaned
    }
}

enum FITWriter {
    /// 寫入暫存 `.fit` 檔（每次建立獨立暫存子目錄，比照 `GPXWriter.writeTemporaryFile`）
    static func writeTemporaryFile(activity: FITExportActivity,
                                   timeZone: TimeZone = .current,
                                   directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let exportDir = directory.appendingPathComponent("fit-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let name = FITFileNaming.fileName(sportMode: activity.sportMode, startTime: activity.startTime,
                                          timeZone: timeZone)
        let fileURL = exportDir.appendingPathComponent(name)
        try FITEncoder.encode(activity, timeZone: timeZone).write(to: fileURL, options: .atomic)
        return fileURL
    }
}

enum FITFileType {
    /// `.fit` 無系統內建 UTType：以副檔名動態型別（比照 `GPXFileType.exportType`）
    static var exportType: UTType {
        UTType(filenameExtension: "fit", conformingTo: .data) ?? .data
    }
}

/// FIT 匯出項目（供 SwiftUI `ShareLink`；點擊分享時才編碼並寫入暫存檔）
struct FITExportDocument: Transferable {
    let activity: FITExportActivity
    var timeZone: TimeZone = .current

    var fileName: String {
        FITFileNaming.fileName(sportMode: activity.sportMode, startTime: activity.startTime, timeZone: timeZone)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: FITFileType.exportType) { doc in
            let url = try FITWriter.writeTemporaryFile(activity: doc.activity, timeZone: doc.timeZone)
            return SentTransferredFile(url)
        }
    }
}
