import Foundation

// MARK: - Garmin Config Code Error

/// 匯出 Garmin Connect IQ 設定碼時可能發生的錯誤
enum GarminConfigCodeError: Error, Equatable {
    case emptyStations
    case invalidStationDistance(stationName: String, distanceMeters: Double)
    case emptyActions(stationName: String)
    case exceedsMaxLength(actualBytes: Int, maxBytes: Int)

    var errorMessage: String {
        switch self {
        case .emptyStations:
            return "至少需設定一個水站才能產生 Garmin 設定碼。"
        case .invalidStationDistance(let name, _):
            return "水站「\(name)」的距離無效，需介於 1–500,000 公尺。"
        case .emptyActions(let name):
            return "水站「\(name)」未設定任何補給動作。"
        case .exceedsMaxLength(let actual, let max):
            return "設定碼長度 \(actual) bytes 超過 Garmin 上限 \(max) bytes，請精簡水站數量。"
        }
    }
}

// MARK: - Decoded Model

struct DecodedGarminStation: Equatable {
    let distanceMeters: Int
    let actions: [FuelingAction]
}

struct DecodedGarminConfig: Equatable {
    let preAlertMeters: Int
    let stations: [DecodedGarminStation]
}

// MARK: - Garmin Config Code (Pure Logic)

/// Garmin Connect IQ DataField 設定碼編解碼與 CRC-8（與 garmin/source/ConfigParser.mc 一致）。
///
/// 格式：`v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B`
/// - `v1`：協定版本
/// - `p<int>`：預告公尺（由 `FuelingPlan.normalizedPreAlertMeters` 正規化）
/// - `<distanceMeters>:<actions>`：依距離遞增排序；動作碼依 `FuelingAction.allCases` 順序去重輸出
///   - `G` = 能量膠（`.gel`）
///   - `W` = 補水（`.water`）
///   - `S` = 鹽錠（`.salt`）
///   - `B` = 能量棒（`.bar`，對應 `FuelingAction.bar` 延伸碼）
/// - `#XX`：CRC-8（多項式 0x07，init 0x00，MSB-first，不反轉，XOROut 0x00），對 `#` 前全部 UTF-8 位元組計算，兩位大寫十六進位
/// - 總長度上限：180 bytes
enum GarminConfigCode {
    static let version = "v1"
    static let maxByteLength = 180
    static let minPreAlertMeters = 10
    static let maxPreAlertMeters = 5_000
    static let maxStationMeters = 500_000

    /// 將 `FuelingAction` 對應到單字元動作碼（與 Garmin 端 `ConfigParser.mc` 一致）
    static func actionCode(for action: FuelingAction) -> Character {
        switch action {
        case .gel:   return "G"
        case .water: return "W"
        case .salt:  return "S"
        case .bar:   return "B"
        }
    }

    /// 將單字元動作碼還原為 `FuelingAction`
    static func action(for code: Character) -> FuelingAction? {
        switch code {
        case "G": return .gel
        case "W": return .water
        case "S": return .salt
        case "B": return .bar
        default:  return nil
        }
    }

    /// CRC-8（poly = 0x07, init = 0x00, refin = false, refout = false, xorout = 0x00）
    static func crc8(_ bytes: [UInt8]) -> UInt8 {
        var crc: UInt8 = 0x00
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 {
                if (crc & 0x80) != 0 {
                    crc = (crc &<< 1) ^ 0x07
                } else {
                    crc = crc &<< 1
                }
            }
        }
        return crc
    }

    static func crc8(_ payload: String) -> UInt8 {
        crc8(Array(payload.utf8))
    }

    static func hexByte(_ value: UInt8) -> String {
        String(format: "%02X", value)
    }

    /// 將 `FuelingPlan` 編碼為 Garmin DataField 設定碼字串
    static func encode(_ plan: FuelingPlan) -> Result<String, GarminConfigCodeError> {
        let sorted = plan.sortedStations
        guard !sorted.isEmpty else {
            return .failure(.emptyStations)
        }

        let preAlert = FuelingPlan.normalizedPreAlertMeters(plan.preAlertMeters)
        var tokens: [String] = [version, "p\(preAlert)"]
        tokens.reserveCapacity(sorted.count + 2)

        for station in sorted {
            guard station.distanceMeters.isFinite else {
                return .failure(.invalidStationDistance(stationName: station.name, distanceMeters: station.distanceMeters))
            }
            let rounded = station.distanceMeters.rounded()
            guard rounded >= 1, rounded <= Double(maxStationMeters) else {
                return .failure(.invalidStationDistance(stationName: station.name, distanceMeters: station.distanceMeters))
            }
            let distInt = Int(rounded)

            // 依 FuelingAction.allCases 固定順序去重（G -> W -> S -> B）
            let actionSet = Set(station.actions)
            let canonicalActions = FuelingAction.allCases.filter { actionSet.contains($0) }
            guard !canonicalActions.isEmpty else {
                return .failure(.emptyActions(stationName: station.name))
            }
            let actionChars = String(canonicalActions.map { actionCode(for: $0) })
            tokens.append("\(distInt):\(actionChars)")
        }

        let payload = tokens.joined(separator: "|")
        let checksum = hexByte(crc8(payload))
        let result = "\(payload)#\(checksum)"

        let byteCount = result.utf8.count
        guard byteCount <= maxByteLength else {
            return .failure(.exceedsMaxLength(actualBytes: byteCount, maxBytes: maxByteLength))
        }
        return .success(result)
    }

    /// 嚴格解碼設定碼（與 Garmin `ConfigParser.parse` 驗證規則一致）；失敗回傳 nil
    static func decode(_ raw: String) -> DecodedGarminConfig? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 12, bytes.count <= maxByteLength else { return nil }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }

        // 必須恰好有一個 '#' 且位於倒數第 3 位
        let hashPositions = bytes.indices.filter { bytes[$0] == UInt8(ascii: "#") }
        guard hashPositions.count == 1, let hashIdx = hashPositions.first, hashIdx == bytes.count - 3 else {
            return nil
        }

        guard let hi = parseUpperHexNibble(bytes[hashIdx + 1]),
              let lo = parseUpperHexNibble(bytes[hashIdx + 2]) else {
            return nil
        }
        let expectedCrc = (hi << 4) | lo
        let payloadBytes = Array(bytes[0..<hashIdx])
        guard crc8(payloadBytes) == expectedCrc else { return nil }

        guard let payload = String(bytes: payloadBytes, encoding: .ascii) else { return nil }
        let segments = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard segments.count >= 3, segments[0] == Substring(version) else { return nil }

        let pSeg = segments[1]
        guard pSeg.first == "p", pSeg.count >= 2 else { return nil }
        let pDigits = pSeg.dropFirst()
        guard pDigits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let preAlert = Int(pDigits),
              preAlert >= minPreAlertMeters,
              preAlert <= maxPreAlertMeters else {
            return nil
        }

        var stations: [DecodedGarminStation] = []
        stations.reserveCapacity(segments.count - 2)

        for seg in segments.dropFirst(2) {
            let parts = seg.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }

            let distPart = parts[0]
            let actPart = parts[1]
            guard !distPart.isEmpty,
                  distPart.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let dist = Int(distPart),
                  dist > 0, dist <= maxStationMeters else {
                return nil
            }
            guard !actPart.isEmpty else { return nil }

            var actionSet = Set<FuelingAction>()
            for ch in actPart {
                guard let act = action(for: ch) else { return nil }
                actionSet.insert(act)
            }
            let canonical = FuelingAction.allCases.filter { actionSet.contains($0) }
            guard !canonical.isEmpty else { return nil }
            stations.append(DecodedGarminStation(distanceMeters: dist, actions: canonical))
        }

        stations.sort { $0.distanceMeters < $1.distanceMeters }
        return DecodedGarminConfig(preAlertMeters: preAlert, stations: stations)
    }

    private static func parseUpperHexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return byte - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }
}
