import Foundation

// MARK: - GPX Track Point

/// GPX 軌跡點（解析與匯出共用）。ele / time 為選填。
struct GPXTrackPoint: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var elevationMeters: Double?
    var time: Date?

    init(latitude: Double, longitude: Double, elevationMeters: Double? = nil, time: Date? = nil) {
        self.latitude        = latitude
        self.longitude       = longitude
        self.elevationMeters = elevationMeters
        self.time            = time
    }

    /// 經緯度為有限值且在合法範圍內
    var hasValidCoordinate: Bool {
        latitude.isFinite && longitude.isFinite
            && (-90.0...90.0).contains(latitude)
            && (-180.0...180.0).contains(longitude)
    }
}

// MARK: - Parse Error / Result

enum GPXParseError: Error, Equatable {
    /// 空檔案
    case empty
    /// 超過檔案大小上限
    case fileTooLarge(bytes: Int)
    /// XML 格式錯誤、內容截斷或根元素不是 `<gpx>`
    case malformed
    /// 有效軌跡點不足
    case tooFewPoints(valid: Int)

    /// 繁體中文錯誤訊息（供 UI 顯示）
    var message: String {
        switch self {
        case .empty:
            return "檔案是空的"
        case .fileTooLarge(let bytes):
            let mb = Double(bytes) / 1_048_576
            return String(format: "檔案過大（%.1f MB），上限為 5 MB", mb)
        case .malformed:
            return "無法讀取 GPX：格式錯誤或內容不完整"
        case .tooFewPoints(let valid):
            return "有效軌跡點不足（\(valid) 點），至少需要 \(GPXParser.minValidPoints) 點"
        }
    }
}

struct GPXParseResult: Equatable {
    /// `<trk><name>` 或 `<metadata><name>`（先出現者）
    var name: String?
    /// 依檔案順序的有效 `trkpt`
    var points: [GPXTrackPoint]
    /// 經緯度缺漏 / 非數值 / 超出範圍而略過的 `trkpt` 數
    var skippedPointCount: Int
    /// 有效點依序 haversine 累計長度（公尺）
    var totalDistanceMeters: Double
}

// MARK: - GPX Parser

/// GPX 解析（原生 `XMLParser`，不解析外部實體）。只讀取 `trkpt` 的 lat / lon 屬性與選填 `ele` / `time`。
enum GPXParser {
    static let maxFileBytes   = 5 * 1024 * 1024
    static let minValidPoints = 10

    static func parse(data: Data) -> Result<GPXParseResult, GPXParseError> {
        guard !data.isEmpty else { return .failure(.empty) }
        guard data.count <= maxFileBytes else { return .failure(.fileTooLarge(bytes: data.count)) }

        let delegate = GPXParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        // 截斷 / 格式錯誤時 parse() 回傳 false：整份拒收，不採用解析到一半的點
        guard parser.parse(), delegate.rootName == "gpx" else { return .failure(.malformed) }

        let points = delegate.points
        guard points.count >= minValidPoints else { return .failure(.tooFewPoints(valid: points.count)) }
        return .success(GPXParseResult(name: delegate.name,
                                       points: points,
                                       skippedPointCount: delegate.skippedCount,
                                       totalDistanceMeters: totalDistance(points)))
    }

    /// 依序 haversine 累計長度（公尺）
    static func totalDistance(_ points: [GPXTrackPoint]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<points.count {
            total += GeoMath.distanceMeters(lat1: points[i - 1].latitude, lon1: points[i - 1].longitude,
                                            lat2: points[i].latitude,     lon2: points[i].longitude)
        }
        return total
    }

    /// ISO 8601（含 / 不含小數秒）
    static func parseDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: text) { return d }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return frac.date(from: text)
    }
}

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    private(set) var rootName: String?
    private(set) var points: [GPXTrackPoint] = []
    private(set) var skippedCount = 0
    private(set) var name: String?

    private var stack: [String] = []
    private var text = ""
    private var inTrackPoint = false
    private var pendingLat: Double?
    private var pendingLon: Double?
    private var pendingEle: Double?
    private var pendingTime: Date?
    /// 單次 parse 內重用 formatter（每次 parse 建立獨立 delegate，維持執行緒安全並避免大檔重複配置）
    private let plainDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private let fractionalDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private func parseTime(_ text: String) -> Date? {
        plainDateFormatter.date(from: text) ?? fractionalDateFormatter.date(from: text)
    }

    /// 去除命名空間前綴（`gpx:trkpt` → `trkpt`）
    private static func localName(_ qName: String) -> String {
        qName.split(separator: ":").last.map(String.init) ?? qName
    }

    private static func number(_ s: String?) -> Double? {
        guard let s, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite else { return nil }
        return v
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = Self.localName(elementName)
        if rootName == nil { rootName = local }
        stack.append(local)
        text = ""
        if local == "trkpt" {
            inTrackPoint = true
            pendingLat   = Self.number(attributeDict["lat"])
            pendingLon   = Self.number(attributeDict["lon"])
            pendingEle   = nil
            pendingTime  = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let local = Self.localName(elementName)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = stack.count >= 2 ? stack[stack.count - 2] : nil

        switch local {
        case "ele" where inTrackPoint && parent == "trkpt":
            pendingEle = Self.number(value)
        case "time" where inTrackPoint && parent == "trkpt":
            pendingTime = parseTime(value)
        case "name" where name == nil && (parent == "trk" || parent == "metadata"):
            if !value.isEmpty { name = value }
        case "trkpt":
            if let lat = pendingLat, let lon = pendingLon {
                let p = GPXTrackPoint(latitude: lat, longitude: lon, elevationMeters: pendingEle, time: pendingTime)
                if p.hasValidCoordinate { points.append(p) } else { skippedCount += 1 }
            } else {
                skippedCount += 1
            }
            inTrackPoint = false
        default:
            break
        }
        if !stack.isEmpty { stack.removeLast() }
        text = ""
    }
}

// MARK: - GPX Route（計畫層保存）

/// 補給計畫附帶的 GPX 路線。只保存投影所需的經緯度（四捨五入至 1e-6 度），
/// 並以最小間距抽稀，避免整份原始 GPX（上限 5 MB）寫入 UserDefaults / checkpoint 快照。
struct GPXRoute: Codable, Equatable {
    /// 抽稀最小間距（公尺）
    static let minStoredSpacingMeters = 5.0
    /// 保存點數上限（避免極長或高密度折返路線撐爆 UserDefaults / checkpoint 快照）
    static let maxStoredPoints = 10_000
    /// 路線名稱長度上限（字元數）
    static let maxNameLength = 200

    var name: String?
    var latitudes: [Double]
    var longitudes: [Double]
    /// 保存點依序 haversine 累計長度（公尺）；投影與 scaleFactor 皆以此為基準
    var totalDistanceMeters: Double
    /// 原始檔有效點數
    var sourcePointCount: Int
    var importedAt: Date

    var pointCount: Int { min(latitudes.count, longitudes.count) }

    /// 資料完整可用於投影
    var isUsable: Bool {
        latitudes.count == longitudes.count && latitudes.count >= 2
            && totalDistanceMeters.isFinite && totalDistanceMeters > 0
    }

    /// 由解析結果建立：座標四捨五入、自適應抽稀至 ≤ maxPoints（保留首尾點）、名稱截斷至 maxNameLength 字元
    static func make(from result: GPXParseResult,
                     importedAt: Date,
                     minSpacingMeters: Double = GPXRoute.minStoredSpacingMeters,
                     maxPoints: Int = GPXRoute.maxStoredPoints) -> GPXRoute? {
        let rounded = result.points.map {
            GPXTrackPoint(latitude: round6($0.latitude), longitude: round6($0.longitude))
        }
        guard !rounded.isEmpty else { return nil }
        let pointLimit = max(2, maxPoints)
        let baseSpacing = (minSpacingMeters.isFinite && minSpacingMeters >= 0)
            ? minSpacingMeters
            : minStoredSpacingMeters

        var spacing = baseSpacing
        let initial = thin(rounded, minSpacingMeters: spacing, maxCapacity: pointLimit)
        var kept = initial
        var iterations = 0
        while kept.count > pointLimit && iterations < 24 {
            iterations += 1
            let ratio = Double(kept.count) / Double(pointLimit)
            let growth = max(1.5, min(ratio, 4.0))
            spacing = max(spacing * growth, minStoredSpacingMeters)
            let candidate = thin(initial, minSpacingMeters: spacing, maxCapacity: pointLimit)
            // 若加大間距後整條路線坍縮至不足 2 點（例如所有點集中在小範圍來回震盪），
            // 改由下方均勻步進抽樣至上限，保留有效軌跡形狀
            if candidate.count < 2 { break }
            kept = candidate
        }
        if kept.count > pointLimit {
            kept = strideDownsample(kept, maxCount: pointLimit)
        }

        let route = GPXRoute(name: sanitizedName(result.name),
                             latitudes: kept.map(\.latitude),
                             longitudes: kept.map(\.longitude),
                             totalDistanceMeters: GPXParser.totalDistance(kept),
                             sourcePointCount: result.points.count,
                             importedAt: importedAt)
        return route.isUsable ? route : nil
    }

    private static func thin(_ points: [GPXTrackPoint], minSpacingMeters: Double, maxCapacity: Int) -> [GPXTrackPoint] {
        guard let first = points.first else { return [] }
        var kept: [GPXTrackPoint] = [first]
        kept.reserveCapacity(min(points.count, maxCapacity))
        for p in points.dropFirst() {
            let last = kept[kept.count - 1]
            let d = GeoMath.distanceMeters(lat1: last.latitude, lon1: last.longitude,
                                           lat2: p.latitude, lon2: p.longitude)
            if d >= minSpacingMeters { kept.append(p) }
        }
        // 終點一律保留：最後一點若因間距不足被略過則補上（最後一段可能短於最小間距）
        if let end = points.last, kept[kept.count - 1] != end {
            kept.append(end)
        }
        return kept
    }

    private static func strideDownsample(_ points: [GPXTrackPoint], maxCount: Int) -> [GPXTrackPoint] {
        guard maxCount >= 2, points.count > maxCount else { return points }
        var result: [GPXTrackPoint] = []
        result.reserveCapacity(maxCount)
        let lastIndex = points.count - 1
        let denom = Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = Int((Double(i) * Double(lastIndex) / denom).rounded())
            result.append(points[min(idx, lastIndex)])
        }
        return result
    }

    private static func sanitizedName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.count <= maxNameLength ? trimmed : String(trimmed.prefix(maxNameLength))
    }

    private static func round6(_ v: Double) -> Double { (v * 1_000_000).rounded() / 1_000_000 }
}

// MARK: - Scale Factor

/// GPX 總長與大會公告距離的比例。`scaleFactor = official / gpxTotal`；無公告距離時為 1。
enum GPXRouteScale {
    /// 差異超過此比例時需使用者確認
    static let warnRatio = 0.05

    static func factor(officialMeters: Double?, routeMeters: Double) -> Double {
        guard let o = officialMeters, o.isFinite, o > 0,
              routeMeters.isFinite, routeMeters > 0 else { return 1 }
        return o / routeMeters
    }

    /// (gpxTotal − official) / official；無公告距離時為 nil
    static func deviationRatio(officialMeters: Double?, routeMeters: Double) -> Double? {
        guard let o = officialMeters, o.isFinite, o > 0, routeMeters.isFinite, routeMeters > 0 else { return nil }
        return (routeMeters - o) / o
    }

    static func requiresConfirmation(officialMeters: Double?, routeMeters: Double) -> Bool {
        guard let r = deviationRatio(officialMeters: officialMeters, routeMeters: routeMeters) else { return false }
        return abs(r) > warnRatio
    }
}

// MARK: - GPX Writer（活動軌跡匯出）

/// 產生標準 GPX 1.1（單一 trk / trkseg）。座標 7 位小數、高度 1 位小數、時間為 UTC ISO 8601。
enum GPXWriter {
    static let creator = "boatDashboard"

    /// 排除無定位的資料點（經緯度皆為 0 為「該秒無定位」的既有記法）與非法座標
    static func exportablePoints(_ points: [GPXTrackPoint]) -> [GPXTrackPoint] {
        points.filter { $0.hasValidCoordinate && !($0.latitude == 0 && $0.longitude == 0) }
    }

    static func makeGPX(name: String, startTime: Date?, points: [GPXTrackPoint]) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(identifier: "UTC")
        let safeName = escape(name)

        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<gpx version=\"1.1\" creator=\"\(creator)\" xmlns=\"http://www.topografix.com/GPX/1/1\" "
        out += "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" "
        out += "xsi:schemaLocation=\"http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd\">\n"
        out += "  <metadata>\n    <name>\(safeName)</name>\n"
        if let t = startTime { out += "    <time>\(iso.string(from: t))</time>\n" }
        out += "  </metadata>\n"
        out += "  <trk>\n    <name>\(safeName)</name>\n    <trkseg>\n"
        for p in exportablePoints(points) {
            out += "      <trkpt lat=\"\(String(format: "%.7f", p.latitude))\" lon=\"\(String(format: "%.7f", p.longitude))\">"
            if let ele = p.elevationMeters, ele.isFinite { out += "<ele>\(String(format: "%.1f", ele))</ele>" }
            if let t = p.time { out += "<time>\(iso.string(from: t))</time>" }
            out += "</trkpt>\n"
        }
        out += "    </trkseg>\n  </trk>\n</gpx>\n"
        return out
    }

    static func escape(_ s: String) -> String {
        var r = ""
        r.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&":  r += "&amp;"
            case "<":  r += "&lt;"
            case ">":  r += "&gt;"
            case "\"": r += "&quot;"
            case "'":  r += "&apos;"
            default:   r.append(ch)
            }
        }
        return r
    }

    /// 寫入暫存 `.gpx` 檔（供 `ShareLink` 的 `FileRepresentation` 與測試使用）。
    /// 每次匯出建立獨立暫存子目錄以維持乾淨檔名且避免同名覆寫衝突。
    static func writeTemporaryFile(name: String,
                                   startTime: Date?,
                                   points: [GPXTrackPoint],
                                   directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let exportDir = directory.appendingPathComponent("gpx-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let fileURL = exportDir.appendingPathComponent(fileName(for: name))
        let content = makeGPX(name: name, startTime: startTime, points: points)
        try Data(content.utf8).write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// 檔名：移除路徑 / 保留字元，空白以底線取代
    static func fileName(for name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        let cleaned = name.components(separatedBy: invalid).joined()
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "_")
        return (cleaned.isEmpty ? "activity" : cleaned) + ".gpx"
    }
}
