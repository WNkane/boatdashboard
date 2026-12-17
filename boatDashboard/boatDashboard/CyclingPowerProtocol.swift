import Foundation

// MARK: - BLE Cycling Power Service (0x1818) — 純解析邏輯（不依賴 CoreBluetooth，可單元測試）
//
// Characteristic:
//   0x2A63 Cycling Power Measurement   (notify)
//   0x2A65 Cycling Power Feature       (read, UINT32 bit field)
//   0x2A66 Cycling Power Control Point (write + indicate)
//
// 0x2A63 封包格式（Bluetooth SIG Cycling Power Service 1.1，小端序）：
//
//   Flags (UINT16)                            ← 必要
//   Instantaneous Power (SINT16, W)           ← 必要
//   [bit0]  Pedal Power Balance        UINT8, 1/2 %
//           bit1 = Pedal Power Balance Reference（1 = 左踏板，0 = 未知）
//   [bit2]  Accumulated Torque         UINT16, 1/32 Nm
//           bit3 = Accumulated Torque Source（0 = wheel, 1 = crank）
//   [bit4]  Wheel Revolution Data      UINT32 cumulative revs + UINT16 last event time（1/2048 s）
//   [bit5]  Crank Revolution Data      UINT16 cumulative revs + UINT16 last event time（1/1024 s）
//   [bit6]  Extreme Force Magnitudes   SINT16 max + SINT16 min（N）
//   [bit7]  Extreme Torque Magnitudes  SINT16 max + SINT16 min（1/32 Nm）
//   [bit8]  Extreme Angles             UINT12 max + UINT12 min（共 3 bytes）
//   [bit9]  Top Dead Spot Angle        UINT16
//   [bit10] Bottom Dead Spot Angle     UINT16
//   [bit11] Accumulated Energy         UINT16（kJ）
//   bit12   Offset Compensation Indicator（無資料欄位）
//
// 欄位 offset 依 flags 動態累加；任何宣告存在的欄位超出封包長度即整包拒收（不猜測、不部分採用）。

struct CyclingPowerMeasurement: Equatable {
    var flags: UInt16
    /// 原始瞬時功率（SINT16，可能為負值；顯示 / 計算前由呼叫端以 `clampedPowerWatts` 處理）
    var instantaneousPowerWatts: Int
    /// 踏板功率平衡（%）；nil = 未提供
    var pedalPowerBalancePercent: Double?
    /// true：平衡值為左腳佔比；false：參考側未知
    var pedalBalanceReferenceIsLeft: Bool
    /// 累積扭力（Nm）
    var accumulatedTorqueNm: Double?
    /// true：扭力來源為曲柄；false：輪組
    var accumulatedTorqueSourceIsCrank: Bool
    var cumulativeWheelRevolutions: UInt32?
    /// 1/2048 秒
    var lastWheelEventTime: UInt16?
    var cumulativeCrankRevolutions: UInt16?
    /// 1/1024 秒
    var lastCrankEventTime: UInt16?
    var accumulatedEnergyKJ: Int?
    var offsetCompensationIndicator: Bool

    var hasCrankData: Bool { cumulativeCrankRevolutions != nil && lastCrankEventTime != nil }
}

enum CyclingPowerParser {

    enum Flag {
        static let pedalPowerBalancePresent: UInt16      = 1 << 0
        static let pedalPowerBalanceReference: UInt16    = 1 << 1
        static let accumulatedTorquePresent: UInt16      = 1 << 2
        static let accumulatedTorqueSource: UInt16       = 1 << 3
        static let wheelRevolutionDataPresent: UInt16    = 1 << 4
        static let crankRevolutionDataPresent: UInt16    = 1 << 5
        static let extremeForceMagnitudesPresent: UInt16 = 1 << 6
        static let extremeTorqueMagnitudesPresent: UInt16 = 1 << 7
        static let extremeAnglesPresent: UInt16          = 1 << 8
        static let topDeadSpotAnglePresent: UInt16       = 1 << 9
        static let bottomDeadSpotAnglePresent: UInt16    = 1 << 10
        static let accumulatedEnergyPresent: UInt16      = 1 << 11
        static let offsetCompensationIndicator: UInt16   = 1 << 12
    }

    /// 瞬時功率合理上限（W）。超過視為異常封包（整包拒收）。
    static let maxPlausiblePowerWatts = 3000

    /// 解析 0x2A63。長度不足、宣告欄位被截斷或功率超出合理上限時回傳 nil。
    static func parse(_ data: Data) -> CyclingPowerMeasurement? {
        var reader = ByteReader(data)
        guard let flags = reader.uint16(), let rawPower = reader.int16() else { return nil }
        let power = Int(rawPower)
        guard power <= maxPlausiblePowerWatts else { return nil }

        var m = CyclingPowerMeasurement(flags: flags,
                                        instantaneousPowerWatts: power,
                                        pedalPowerBalancePercent: nil,
                                        pedalBalanceReferenceIsLeft: flags & Flag.pedalPowerBalanceReference != 0,
                                        accumulatedTorqueNm: nil,
                                        accumulatedTorqueSourceIsCrank: flags & Flag.accumulatedTorqueSource != 0,
                                        cumulativeWheelRevolutions: nil,
                                        lastWheelEventTime: nil,
                                        cumulativeCrankRevolutions: nil,
                                        lastCrankEventTime: nil,
                                        accumulatedEnergyKJ: nil,
                                        offsetCompensationIndicator: flags & Flag.offsetCompensationIndicator != 0)

        if flags & Flag.pedalPowerBalancePresent != 0 {
            guard let raw = reader.uint8() else { return nil }
            m.pedalPowerBalancePercent = Double(raw) / 2.0
        }
        if flags & Flag.accumulatedTorquePresent != 0 {
            guard let raw = reader.uint16() else { return nil }
            m.accumulatedTorqueNm = Double(raw) / 32.0
        }
        if flags & Flag.wheelRevolutionDataPresent != 0 {
            guard let revs = reader.uint32(), let time = reader.uint16() else { return nil }
            m.cumulativeWheelRevolutions = revs
            m.lastWheelEventTime = time
        }
        if flags & Flag.crankRevolutionDataPresent != 0 {
            guard let revs = reader.uint16(), let time = reader.uint16() else { return nil }
            m.cumulativeCrankRevolutions = revs
            m.lastCrankEventTime = time
        }
        // 以下欄位本 App 不使用，但仍須依宣告跳過並檢查長度，後續欄位 offset 才正確
        if flags & Flag.extremeForceMagnitudesPresent != 0 {
            guard reader.skip(4) else { return nil }
        }
        if flags & Flag.extremeTorqueMagnitudesPresent != 0 {
            guard reader.skip(4) else { return nil }
        }
        if flags & Flag.extremeAnglesPresent != 0 {
            guard reader.skip(3) else { return nil }
        }
        if flags & Flag.topDeadSpotAnglePresent != 0 {
            guard reader.skip(2) else { return nil }
        }
        if flags & Flag.bottomDeadSpotAnglePresent != 0 {
            guard reader.skip(2) else { return nil }
        }
        if flags & Flag.accumulatedEnergyPresent != 0 {
            guard let kj = reader.uint16() else { return nil }
            m.accumulatedEnergyKJ = Int(kj)
        }
        return m
    }

    /// 負功率（部分功率計倒踩時回報）以 0 計
    static func clampedPowerWatts(_ raw: Int) -> Int { max(0, raw) }
}

// MARK: - Cycling Power Feature (0x2A65)

struct CyclingPowerFeature: Equatable {
    let rawValue: UInt32

    /// bit 9：Offset Compensation Supported（控制點 opcode 0x0C 可用）
    var offsetCompensationSupported: Bool { rawValue & (1 << 9) != 0 }
    var crankRevolutionDataSupported: Bool { rawValue & (1 << 3) != 0 }
    var pedalPowerBalanceSupported: Bool { rawValue & (1 << 0) != 0 }

    static func parse(_ data: Data) -> CyclingPowerFeature? {
        var reader = ByteReader(data)
        guard let v = reader.uint32() else { return nil }
        return CyclingPowerFeature(rawValue: v)
    }
}

// MARK: - Cycling Power Control Point (0x2A66)

enum CyclingPowerControlPoint {
    static let startOffsetCompensationOpCode: UInt8 = 0x0C
    static let responseCodeOpCode: UInt8            = 0x20

    /// 零點校準（Start Offset Compensation）請求封包
    static var startOffsetCompensationRequest: Data { Data([startOffsetCompensationOpCode]) }

    enum ResultCode: UInt8, Equatable {
        case success              = 0x01
        case opCodeNotSupported   = 0x02
        case invalidParameter     = 0x03
        case operationFailed      = 0x04
    }

    struct Response: Equatable {
        var requestOpCode: UInt8
        /// nil = 未定義的結果碼（原值保留於 rawResult）
        var result: ResultCode?
        var rawResult: UInt8
        /// 成功時的 offset 參數（SINT16；單位依功率計的 Sensor Measurement Context：力 N 或扭力 1/32 Nm）
        var offsetParameter: Int16?
    }

    /// 解析控制點 indication。非 Response Code（0x20）或長度不足時回傳 nil。
    static func parseResponse(_ data: Data) -> Response? {
        var reader = ByteReader(data)
        guard let op = reader.uint8(), op == responseCodeOpCode,
              let req = reader.uint8(), let raw = reader.uint8() else { return nil }
        var r = Response(requestOpCode: req, result: ResultCode(rawValue: raw), rawResult: raw, offsetParameter: nil)
        if r.result == .success, req == startOffsetCompensationOpCode {
            r.offsetParameter = reader.int16()   // 參數缺漏時為 nil，仍視為成功
        }
        return r
    }
}

/// 零點校準的 UI 狀態
enum PowerCalibrationState: Equatable {
    case idle
    case inProgress
    /// rawOffset：功率計回傳的原始 offset（單位依裝置，僅供參考顯示）
    case succeeded(rawOffset: Int16?)
    /// 功率計不支援 App 端校準（Feature bit 9 = 0、無控制點或回應 Op Code Not Supported）
    case unsupported
    case failed(reason: String)
}

// MARK: - Crank Cadence Calculator

/// 由累計曲柄圈數（UINT16）與最後事件時間（UINT16，1/1024 s）推算踏頻（rpm）。
/// - 兩個欄位皆以 `&-` 處理 16-bit wrap（圈數 65535→0、時間約每 64 秒回繞一次）。
/// - 新封包沒有新的曲柄事件（圈數未變）且距上次曲柄事件 ≥ `staleAfterSec` → 踏頻歸零（滑行）。
/// - 兩封包到達間隔 > `maxPacketGapSec`（事件時間已可能回繞多次）或推算值不合理 → 只更新基準，不採用。
/// - 長滑行（封包持續到達但圈數不變）後恢復踩踏：若距上一次曲柄事件的牆鐘時間 > `maxPacketGapSec`，
///   兩次事件時間差可能已跨越 16-bit 回繞（約 64 秒），推算值不可信 → 只重建基準、踏頻維持 0。
/// - 推算值超過 `maxPlausibleRpm` 時不採用，且不刷新「最後有效事件」時間，讓歸零計時照常推進。
/// 由獨立 CSC 與功率計內建曲柄資料各自持有一份，兩者不共用狀態（禁止混寫）。
struct CrankCadenceCalculator: Equatable {
    static let staleAfterSec: TimeInterval  = 3
    static let maxPacketGapSec: TimeInterval = 60
    static let maxPlausibleRpm               = 250

    private(set) var currentRpm: Int = 0
    private var prevRevs: UInt16?
    private var prevEventTime: UInt16?
    private var prevPacketAt: Date?
    /// 最後一次「採用」的曲柄事件牆鐘時間（驅動 3 秒歸零）
    private var lastNewEventAt: Date?
    /// 最後一次觀察到圈數變化（含不採用的異常值）或重建基準的牆鐘時間（判斷事件時間是否可能已回繞）
    private var lastEventObservedAt: Date?

    /// 已收到至少一包曲柄資料（代表此來源確實提供踏頻）
    var hasReceivedData: Bool { prevPacketAt != nil }

    mutating func reset() {
        self = CrankCadenceCalculator()
    }

    /// - Returns: 目前踏頻（rpm）
    @discardableResult
    mutating func ingest(revolutions: UInt16, eventTime: UInt16, receivedAt: Date) -> Int {
        defer {
            prevRevs      = revolutions
            prevEventTime = eventTime
            prevPacketAt  = receivedAt
        }
        guard let pRevs = prevRevs, let pTime = prevEventTime, let pAt = prevPacketAt else {
            // 第一包只建立基準
            lastNewEventAt = receivedAt
            lastEventObservedAt = receivedAt
            return currentRpm
        }
        let packetGap = receivedAt.timeIntervalSince(pAt)
        guard packetGap.isFinite, packetGap >= 0, packetGap <= Self.maxPacketGapSec else {
            // 斷訊過久或時鐘回撥：事件時間可能已回繞多次，重新建立基準
            currentRpm = 0
            lastNewEventAt = receivedAt
            lastEventObservedAt = receivedAt
            return currentRpm
        }

        let deltaRevs = Int(revolutions &- pRevs)
        let deltaTime = Int(eventTime &- pTime)

        if deltaRevs == 0 {
            // 無新的曲柄事件：超過 staleAfterSec 視為停止踩踏
            if let last = lastNewEventAt, receivedAt.timeIntervalSince(last) >= Self.staleAfterSec {
                currentRpm = 0
            }
            return currentRpm
        }

        // 有新的曲柄事件：先確認上一次事件距今未超過回繞安全範圍（長滑行後恢復踩踏）
        let sinceLastEvent = lastEventObservedAt.map { receivedAt.timeIntervalSince($0) } ?? .infinity
        lastEventObservedAt = receivedAt
        guard sinceLastEvent.isFinite, sinceLastEvent >= 0, sinceLastEvent <= Self.maxPacketGapSec else {
            // 事件時間差可能已跨越 16-bit 回繞：不推算，只重建基準；下一個事件起恢復計算
            currentRpm = 0
            return currentRpm
        }
        let rpm = deltaTime > 0
            ? Int((Double(deltaRevs) * 60.0 * 1024.0 / Double(deltaTime)).rounded())
            : Int.max                                     // 有圈數卻無時間差：異常
        guard rpm <= Self.maxPlausibleRpm else {
            // 異常值不採用，也不刷新 lastNewEventAt：若持續無有效事件，3 秒後照常歸零
            if let last = lastNewEventAt, receivedAt.timeIntervalSince(last) >= Self.staleAfterSec {
                currentRpm = 0
            }
            return currentRpm
        }
        lastNewEventAt = receivedAt
        currentRpm = rpm
        return currentRpm
    }

    /// 以「目前時間」檢查是否已過久沒有新的曲柄事件（封包完全停止時由 tick 呼叫）
    func rpm(now: Date) -> Int {
        guard let last = lastNewEventAt else { return 0 }
        let age = now.timeIntervalSince(last)
        guard age.isFinite, age >= -1, age < Self.staleAfterSec else { return 0 }
        return currentRpm
    }
}

// MARK: - Byte Reader

/// 小端序、邊界檢查的位元組讀取器。任何越界讀取回傳 nil 且不前進。
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init(_ data: Data) { self.bytes = [UInt8](data) }

    var remaining: Int { bytes.count - offset }

    mutating func uint8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    mutating func int16() -> Int16? {
        uint16().map { Int16(bitPattern: $0) }
    }

    mutating func uint32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        defer { offset += 4 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, remaining >= n else { return false }
        offset += n
        return true
    }
}
