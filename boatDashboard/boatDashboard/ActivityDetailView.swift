import SwiftUI
import SwiftData
import Charts
import MapKit
import UniformTypeIdentifiers

// MARK: - Moving Average (Task 5.3)

func movingAverage(_ data: [Double], window: Int = 5) -> [Double] {
    guard !data.isEmpty, window > 0 else { return data }
    return data.enumerated().map { i, _ in
        let lo = max(0, i - window / 2)
        let hi = min(data.count - 1, i + window / 2)
        let slice = data[lo...hi]
        return slice.reduce(0, +) / Double(slice.count)
    }
}

// MARK: - Scrub State (shared across charts)

class ScrubState: ObservableObject {
    @Published var time: Date? = nil
}

// MARK: - Activity Detail View (Task 5.1)

struct ActivityDetailView: View {
    let activity: DragonBoatActivity

    @StateObject private var scrub = ScrubState()

    // Sorted data points
    private var points: [ActivityDataPoint] {
        activity.dataPoints.sorted { $0.timestamp < $1.timestamp }
    }

    // GPS coordinates for map
    private var coordinates: [CLLocationCoordinate2D] {
        points.compactMap { p in
            guard p.latitude != 0 || p.longitude != 0 else { return nil }
            return CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
        }
    }

    // Scrub annotation coordinate
    private var scrubCoordinate: CLLocationCoordinate2D? {
        guard let t = scrub.time else { return nil }
        return points.min(by: { abs($0.timestamp.timeIntervalSince(t)) < abs($1.timestamp.timeIntervalSince(t)) })
            .flatMap { p in
                guard p.latitude != 0 || p.longitude != 0 else { return nil }
                return CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
            }
    }

    // Route shadow summary (running with GPX route only)
    private var routeShadowSummary: RouteShadowSummary? {
        RouteShadowSummary.decode(activity.routeShadowSummaryJSON)
    }

    // Workout execution summary (running / cycling executed from a workout plan only)
    private var workoutSummary: WorkoutExecutionSummary? {
        WorkoutExecutionSummary.decode(activity.workoutSummaryJSON)
    }

    // Exportable GPX document (nil when no valid GPS points)
    private var gpxExportDocument: GPXExportDocument? {
        let trackPoints = points.map {
            GPXTrackPoint(latitude: $0.latitude,
                          longitude: $0.longitude,
                          elevationMeters: $0.altitudeMeters,
                          time: $0.timestamp)
        }
        let exportable = GPXWriter.exportablePoints(trackPoints)
        guard !exportable.isEmpty else { return nil }
        return GPXExportDocument(name: activity.name,
                                 startTime: activity.startTime,
                                 points: exportable)
    }

    // Exportable FIT document（三模式皆可，無 GPS 亦可）
    private var fitExportDocument: FITExportDocument {
        FITExportDocument(activity: FITExportActivity(activity: activity, points: points))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // ── Top map (Task 5.2) ─────────────────────────────
                // 室內測功儀無 GPS 路線：隱藏地圖，改顯示測功儀摘要卡
                if !activity.isIndoorErg {
                    ActivityRouteMap(coordinates: coordinates, scrubCoord: scrubCoordinate)
                        .frame(height: 220)
                }

                // ── Stats strip ───────────────────────────────────
                ActivityStatStrip(activity: activity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                if let erg = activity.ergSummary {
                    ErgSummaryCard(summary: erg)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if activity.sportMode == .roadCycling {
                    PowerSummaryStrip(activity: activity)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if let workout = workoutSummary {
                    WorkoutSummaryCard(summary: workout)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                if let shadow = routeShadowSummary {
                    RouteShadowSummaryCard(summary: shadow, sourceKind: activity.distanceSourceKind)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                } else if activity.sportMode == .running, let kind = activity.distanceSourceKind {
                    // 無路線投影統計（未附 GPX 路線）時只顯示距離來源；舊紀錄未標註不顯示
                    DistanceSourceRow(kind: kind)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }

                Divider().background(Color.gray.opacity(0.2))

                // ── Three charts (Tasks 6.1–6.4, 7.1–7.3) ────────
                VStack(spacing: 0) {
                    SpeedChartView(points: points, scrub: scrub)
                        .frame(height: 160)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                    Divider().background(Color.gray.opacity(0.15))

                    HeartRateChartView(points: points, scrub: scrub,
                                       avgBpm: activity.averageHeartRate,
                                       maxBpm: activity.maxHeartRate)
                        .frame(height: 160)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                    Divider().background(Color.gray.opacity(0.15))

                    if activity.sportMode == .roadCycling {
                        CadenceChartView(points: points, scrub: scrub,
                                         label: "踏頻", unit: "rpm", emptyText: "無踏頻數據")
                            .frame(height: 160)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)

                        Divider().background(Color.gray.opacity(0.15))

                        PowerChartView(points: points, scrub: scrub)
                            .frame(height: 160)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    } else {
                        CadenceChartView(points: points, scrub: scrub)
                            .frame(height: 160)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)

                        // 室內測功儀有 FTMS 功率時顯示功率曲線
                        if activity.isIndoorErg && activity.averagePowerWatts != nil {
                            Divider().background(Color.gray.opacity(0.15))

                            PowerChartView(points: points, scrub: scrub)
                                .frame(height: 160)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                        }
                    }
                }

                ExportInfoNote(hasGPX: gpxExportDocument != nil)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(activity.dateFormatted)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // GPX（有定位時）與 FIT 收在同一個匯出選單
                Menu {
                    let fitDoc = fitExportDocument
                    ShareLink(item: fitDoc,
                              preview: SharePreview(fitDoc.fileName, image: Image(systemName: "doc.badge.arrow.up"))) {
                        Label("匯出 FIT（Strava 等）", systemImage: "doc.badge.arrow.up")
                    }
                    if let gpxDoc = gpxExportDocument {
                        ShareLink(item: gpxDoc,
                                  preview: SharePreview(gpxDoc.fileName, image: Image(systemName: "map"))) {
                            Label("匯出 GPX（軌跡）", systemImage: "map")
                        }
                    }
                } label: {
                    Label("匯出", systemImage: "square.and.arrow.up")
                }
                .tint(.orange)
            }
        }
    }
}

// MARK: - Route Map (Task 5.2)

struct ActivityRouteMap: UIViewRepresentable {
    let coordinates: [CLLocationCoordinate2D]
    let scrubCoord: CLLocationCoordinate2D?

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.isScrollEnabled = false
        map.isZoomEnabled   = false
        map.isUserInteractionEnabled = false
        map.delegate = context.coordinator
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

        if coordinates.count > 1 {
            let polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
            map.addOverlay(polyline)
            map.setVisibleMapRect(
                polyline.boundingMapRect.insetBy(dx: -polyline.boundingMapRect.width * 0.15,
                                                 dy: -polyline.boundingMapRect.height * 0.15),
                animated: false
            )
        } else {
            // Default to 碧潭
            let bitan = CLLocationCoordinate2D(latitude: 24.9603, longitude: 121.5399)
            map.setRegion(MKCoordinateRegion(center: bitan,
                                             span: MKCoordinateSpan(latitudeDelta: 0.01,
                                                                    longitudeDelta: 0.01)),
                          animated: false)
        }

        if let c = scrubCoord {
            let pin = ScrubAnnotation(coordinate: c)
            map.addAnnotation(pin)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let pl = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let r = MKPolylineRenderer(polyline: pl)
            r.strokeColor = UIColor.orange
            r.lineWidth   = 4
            return r
        }

        func mapView(_ map: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation is ScrubAnnotation else { return nil }
            let v = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "scrub")
            v.markerTintColor = .systemOrange
            v.glyphImage = UIImage(systemName: "circle.fill")
            return v
        }
    }
}

class ScrubAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) { self.coordinate = coordinate }
}

// MARK: - Stat Strip

struct ActivityStatStrip: View {
    let activity: DragonBoatActivity

    var body: some View {
        HStack(spacing: 0) {
            StatPill(label: "距離", value: String(format: "%.2f", activity.distanceKm), unit: "km", color: .cyan)
            StatPill(label: "時間", value: activity.durationFormatted, unit: "", color: .white)
            StatPill(label: "均速", value: String(format: "%.1f", activity.averageSpeedKmh), unit: "km/h", color: .orange)
            StatPill(label: "均心率", value: activity.averageHeartRate > 0 ? "\(activity.averageHeartRate)" : "--",
                     unit: "bpm", color: HRZone.zone(for: activity.averageHeartRate).color)
        }
    }
}

struct StatPill: View {
    let label: String; let value: String; let unit: String; let color: Color
    var body: some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.gray)
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(value).font(.system(size: 18, weight: .bold, design: .rounded)).foregroundStyle(color).monospacedDigit()
                if !unit.isEmpty { Text(unit).font(.system(size: 9)).foregroundStyle(.gray) }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Chart Helper: Scrub Gesture (Task 7.1)

struct ScrubGestureOverlay: View {
    let timestamps: [Date]
    @ObservedObject var scrub: ScrubState

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            guard !timestamps.isEmpty else { return }
                            let fraction = max(0, min(1, v.location.x / geo.size.width))
                            let idx = Int(fraction * Double(timestamps.count - 1))
                            scrub.time = timestamps[idx]
                        }
                        .onEnded { _ in scrub.time = nil }
                )
        }
    }
}

// MARK: - Speed Chart View (Task 6.1)

struct SpeedChartView: View {
    let points: [ActivityDataPoint]
    @ObservedObject var scrub: ScrubState

    private var smoothed: [(ts: Date, v: Double)] {
        let raw = points.map { $0.speedKmh }
        let avg = movingAverage(raw)
        return zip(points, avg).map { (ts: $0.timestamp, v: $1) }
    }

    private var scrubValue: Double? {
        guard let t = scrub.time else { return nil }
        return smoothed.min(by: { abs($0.ts.timeIntervalSince(t)) < abs($1.ts.timeIntervalSince(t)) })?.v
    }

    private let lineColor = Color(red: 0.4, green: 0.8, blue: 1.0)

    var body: some View {
        ChartContainer(label: "時速", unit: "km/h", color: lineColor, scrubValue: scrubValue.map { String(format: "%.1f", $0) }) {
            Chart(smoothed, id: \.ts) { item in
                AreaMark(x: .value("時間", item.ts), y: .value("km/h", item.v))
                    .foregroundStyle(LinearGradient(colors: [lineColor.opacity(0.4), lineColor.opacity(0.05)],
                                                   startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("時間", item.ts), y: .value("km/h", item.v))
                    .foregroundStyle(lineColor).lineStyle(StrokeStyle(lineWidth: 2))
                if let t = scrub.time {
                    RuleMark(x: .value("scrub", t))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks { AxisGridLine(stroke: StrokeStyle(dash: [4])).foregroundStyle(Color.gray.opacity(0.25)); AxisValueLabel().foregroundStyle(Color.gray) } }
            .chartPlotStyle { $0.background(Color(white: 0.08)) }
            .overlay { ScrubGestureOverlay(timestamps: smoothed.map(\.ts), scrub: scrub) }
        }
    }
}

// MARK: - Heart Rate Chart View (Task 6.2)

struct HeartRateChartView: View {
    let points: [ActivityDataPoint]
    @ObservedObject var scrub: ScrubState
    let avgBpm: Int
    let maxBpm: Int

    private var smoothed: [(ts: Date, v: Double)] {
        let filtered = points.filter { $0.heartRateBpm > 0 }
        let raw = filtered.map { Double($0.heartRateBpm) }
        let avg = movingAverage(raw)
        return zip(filtered, avg).map { (ts: $0.timestamp, v: $1) }
    }

    private var scrubValue: Double? {
        guard let t = scrub.time else { return nil }
        return smoothed.min(by: { abs($0.ts.timeIntervalSince(t)) < abs($1.ts.timeIntervalSince(t)) })?.v
    }

    private let lineColor = Color(red: 1.0, green: 0.2, blue: 0.3)

    var body: some View {
        ChartContainer(label: "心率", unit: "bpm", color: lineColor,
                       scrubValue: scrubValue.map { String(format: "%.0f", $0) }) {
            if smoothed.isEmpty {
                ZStack {
                    Color(white: 0.08)
                    Text("無心率數據").foregroundStyle(.gray).font(.caption)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Chart(smoothed, id: \.ts) { item in
                    AreaMark(x: .value("時間", item.ts), y: .value("bpm", item.v))
                        .foregroundStyle(LinearGradient(colors: [lineColor.opacity(0.4), lineColor.opacity(0.05)],
                                                       startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("時間", item.ts), y: .value("bpm", item.v))
                        .foregroundStyle(lineColor).lineStyle(StrokeStyle(lineWidth: 2))
                    if avgBpm > 0 {
                        RuleMark(y: .value("平均", Double(avgBpm)))
                            .foregroundStyle(lineColor.opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                            .annotation(position: .trailing) {
                                Text("均\(avgBpm)").font(.system(size: 9)).foregroundStyle(lineColor.opacity(0.8))
                            }
                    }
                    if maxBpm > 0 {
                        RuleMark(y: .value("最高", Double(maxBpm)))
                            .foregroundStyle(lineColor.opacity(0.4))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                            .annotation(position: .trailing) {
                                Text("最高\(maxBpm)").font(.system(size: 9)).foregroundStyle(lineColor.opacity(0.6))
                            }
                    }
                    if let t = scrub.time {
                        RuleMark(x: .value("scrub", t))
                            .foregroundStyle(Color.white.opacity(0.5))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks { AxisGridLine(stroke: StrokeStyle(dash: [4])).foregroundStyle(Color.gray.opacity(0.25)); AxisValueLabel().foregroundStyle(Color.gray) } }
                .chartPlotStyle { $0.background(Color(white: 0.08)) }
                .overlay { ScrubGestureOverlay(timestamps: smoothed.map(\.ts), scrub: scrub) }
            }
        }
    }
}

// MARK: - Cadence Chart View (Task 6.3)

struct CadenceChartView: View {
    let points: [ActivityDataPoint]
    @ObservedObject var scrub: ScrubState
    /// 預設維持既有龍舟文案；公路車傳入「踏頻 / rpm」
    var label: String = "槳頻"
    var unit: String = "spm"
    var emptyText: String = "無槳頻數據"

    private var data: [(ts: Date, v: Double)] {
        points.filter { $0.cadenceSpm > 0 }.map { (ts: $0.timestamp, v: Double($0.cadenceSpm)) }
    }

    private var scrubValue: Double? {
        guard let t = scrub.time else { return nil }
        return data.min(by: { abs($0.ts.timeIntervalSince(t)) < abs($1.ts.timeIntervalSince(t)) })?.v
    }

    var body: some View {
        ChartContainer(label: label, unit: unit, color: .orange,
                       scrubValue: scrubValue.map { String(format: "%.0f", $0) }) {
            if data.isEmpty {
                ZStack {
                    Color(white: 0.08)
                    Text(emptyText).foregroundStyle(.gray).font(.caption)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Chart(data, id: \.ts) { item in
                    AreaMark(x: .value("時間", item.ts), y: .value("spm", item.v))
                        .foregroundStyle(LinearGradient(colors: [Color.orange.opacity(0.4), Color.orange.opacity(0.05)],
                                                       startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("時間", item.ts), y: .value("spm", item.v))
                        .foregroundStyle(Color.orange).lineStyle(StrokeStyle(lineWidth: 2))
                    if let t = scrub.time {
                        RuleMark(x: .value("scrub", t))
                            .foregroundStyle(Color.white.opacity(0.5))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks { AxisGridLine(stroke: StrokeStyle(dash: [4])).foregroundStyle(Color.gray.opacity(0.25)); AxisValueLabel().foregroundStyle(Color.gray) } }
                .chartPlotStyle { $0.background(Color(white: 0.08)) }
                .overlay { ScrubGestureOverlay(timestamps: data.map(\.ts), scrub: scrub) }
            }
        }
    }
}

// MARK: - Power (公路車)

struct PowerSummaryStrip: View {
    let activity: DragonBoatActivity

    var body: some View {
        HStack(spacing: 0) {
            StatPill(label: "平均功率", value: CyclingFormat.watts(activity.averagePowerWatts), unit: "W", color: .green)
            StatPill(label: "NP", value: CyclingFormat.watts(activity.normalizedPowerWatts), unit: "W", color: .green)
            StatPill(label: "最大", value: CyclingFormat.watts(activity.maxPowerWatts.map { Double($0) }), unit: "W", color: .white)
            StatPill(label: "IF", value: CyclingFormat.intensity(activity.intensityFactor), unit: "", color: .white)
            StatPill(label: "TSS", value: CyclingFormat.tss(activity.trainingStressScore), unit: "", color: .white)
        }
    }
}

struct PowerChartView: View {
    let points: [ActivityDataPoint]
    @ObservedObject var scrub: ScrubState

    /// 只取有功率計資料的秒數（powerWatts == nil 代表該秒無功率計）
    private var smoothed: [(ts: Date, v: Double)] {
        let filtered = points.filter { $0.powerWatts != nil }
        let avg = movingAverage(filtered.map { Double($0.powerWatts ?? 0) })
        return zip(filtered, avg).map { (ts: $0.timestamp, v: $1) }
    }

    private var scrubValue: Double? {
        guard let t = scrub.time else { return nil }
        return smoothed.min(by: { abs($0.ts.timeIntervalSince(t)) < abs($1.ts.timeIntervalSince(t)) })?.v
    }

    var body: some View {
        ChartContainer(label: "功率", unit: "W", color: .green,
                       scrubValue: scrubValue.map { String(format: "%.0f", $0) }) {
            if smoothed.isEmpty {
                ZStack {
                    Color(white: 0.08)
                    Text("無功率數據").foregroundStyle(.gray).font(.caption)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Chart(smoothed, id: \.ts) { item in
                    AreaMark(x: .value("時間", item.ts), y: .value("W", item.v))
                        .foregroundStyle(LinearGradient(colors: [Color.green.opacity(0.4), Color.green.opacity(0.05)],
                                                       startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("時間", item.ts), y: .value("W", item.v))
                        .foregroundStyle(Color.green).lineStyle(StrokeStyle(lineWidth: 2))
                    if let t = scrub.time {
                        RuleMark(x: .value("scrub", t))
                            .foregroundStyle(Color.white.opacity(0.5))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4]))
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis { AxisMarks { AxisGridLine(stroke: StrokeStyle(dash: [4])).foregroundStyle(Color.gray.opacity(0.25)); AxisValueLabel().foregroundStyle(Color.gray) } }
                .chartPlotStyle { $0.background(Color(white: 0.08)) }
                .overlay { ScrubGestureOverlay(timestamps: smoothed.map(\.ts), scrub: scrub) }
            }
        }
    }
}

// MARK: - Route Shadow Summary & GPX Export

struct RouteShadowSummaryCard: View {
    let summary: RouteShadowSummary
    /// 主距離來源；nil = 舊紀錄未標註（維持原本 Shadow 卡片樣式）
    var sourceKind: DistanceSourceKind? = nil

    /// 路線校正實際用於主距離時不再標「Shadow」，避免誤導為只在背景記錄
    private var usedForMainDistance: Bool {
        sourceKind == .routeCorrection || sourceKind == .mixedFallback
    }

    private var titleText: String {
        usedForMainDistance ? "路線校正" : "路線投影（Shadow）"
    }

    private var avgDevText: String {
        summary.averageAbsDeviationMeters.map { String(format: "%.0f", $0) } ?? "--"
    }

    private var maxDevText: String {
        summary.sampleCount > 0 ? String(format: "%.0f", summary.maxAbsDeviationMeters) : "--"
    }

    private var lockedText: String {
        summary.lockedRatio.map { String(format: "%.0f", $0 * 100) } ?? "--"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(titleText, systemImage: "map")
                    .font(.caption.bold())
                    .foregroundStyle(usedForMainDistance ? Color.green : Color.orange)
                Spacer()
                Text(String(format: "比例 %.4f", summary.scaleFactor))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.gray)
            }

            HStack(spacing: 0) {
                StatPill(label: "投影距離", value: RunFormat.km(summary.finalRouteMatchedMeters), unit: "km", color: .cyan)
                StatPill(label: "平均偏差", value: avgDevText, unit: "m", color: .orange)
                StatPill(label: "最大偏差", value: maxDevText, unit: "m", color: .white)
                StatPill(label: "鎖定率", value: lockedText, unit: "%", color: .green)
            }

            HStack(spacing: 8) {
                if let name = summary.routeName, !name.isEmpty {
                    Text(name).lineLimit(1)
                    Text("·")
                }
                Text("路線 \(RunFormat.kmLabel(summary.routeLengthMeters)) km")
                Text("·")
                Text("終點差 \(RunFormat.signedMeters(summary.finalDeviationMeters))")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.gray)

            if let kind = sourceKind {
                Text("距離來源：\(kind.displayName)")
                    .font(.caption2)
                    .foregroundStyle(.gray)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }
}

/// 跑步紀錄的主距離來源（無路線投影統計時單獨顯示）
struct DistanceSourceRow: View {
    let kind: DistanceSourceKind

    var body: some View {
        HStack {
            Label("距離來源", systemImage: kind == .gps ? "location.fill" : "map")
                .font(.caption.bold())
                .foregroundStyle(.gray)
            Spacer()
            Text(kind.displayName)
                .font(.caption)
                .foregroundStyle(.white)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }
}

// MARK: - Indoor Erg Summary Card

/// 室內測功儀紀錄摘要（槳數 / 槳頻 / 距離來源 / 每槳距離 / 功率 / 解耦）
struct ErgSummaryCard: View {
    let summary: ErgSessionSummary

    private var avgSPMText: String {
        guard let v = summary.averageSPM, v.isFinite else { return "--" }
        return String(format: "%.0f", v)
    }

    private var avgPowerText: String {
        guard let v = summary.averagePowerWatts, v.isFinite else { return "--" }
        return String(format: "%.0f", v)
    }

    private var maxPowerText: String {
        guard let v = summary.maxPowerWatts else { return "--" }
        return "\(v)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("室內測功儀", systemImage: "figure.rower")
                    .font(.caption.bold())
                    .foregroundStyle(Color.teal)
                Spacer()
                Text("計槳：\(summary.strokeSource.displayName)")
                    .font(.caption2)
                    .foregroundStyle(.gray)
            }

            HStack(spacing: 0) {
                StatPill(label: "槳數", value: "\(summary.strokeCount)", unit: "", color: .white)
                StatPill(label: "均槳頻", value: avgSPMText, unit: "spm", color: .purple)
                StatPill(label: "最高槳頻", value: summary.maxSPM > 0 ? "\(summary.maxSPM)" : "--", unit: "spm", color: .purple)
            }

            if summary.averagePowerWatts != nil || summary.maxPowerWatts != nil {
                HStack(spacing: 0) {
                    StatPill(label: "平均功率", value: avgPowerText, unit: "W", color: .green)
                    StatPill(label: "最大功率", value: maxPowerText, unit: "W", color: .white)
                    if let d = summary.decouplingPercent, d.isFinite {
                        StatPill(label: "解耦", value: String(format: "%.1f", d), unit: "%", color: .orange)
                    }
                }
            }

            Divider().background(Color.gray.opacity(0.3))

            HStack {
                Text("距離來源")
                    .font(.caption.bold())
                    .foregroundStyle(.gray)
                Spacer()
                Text(summary.distanceSource.label)
                    .font(.caption)
                    .foregroundStyle(summary.isEstimatedDistance ? Color.yellow : Color.white)
            }
            if summary.isEstimatedDistance {
                Text(String(format: "距離為估算值（每槳 %.1f m × 槳數），僅供趨勢參考，與水上距離不可直接比較。",
                            summary.metersPerStroke))
                    .font(.caption2)
                    .foregroundStyle(.gray)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("靈敏度 \(summary.sensitivity.displayName)・配戴 \(summary.wrist.displayName)")
                .font(.caption2)
                .foregroundStyle(.gray)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }
}

/// 活動軌跡 GPX 匯出項目（供 SwiftUI `ShareLink` 使用；點擊分享時才產生暫存 `.gpx` 檔）
struct GPXExportDocument: Transferable {
    let name: String
    let startTime: Date?
    let points: [GPXTrackPoint]

    var fileName: String { GPXWriter.fileName(for: name) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: GPXFileType.exportType) { doc in
            let url = try GPXWriter.writeTemporaryFile(name: doc.name,
                                                       startTime: doc.startTime,
                                                       points: doc.points)
            return SentTransferredFile(url)
        }
    }
}

// MARK: - FIT Export mapping & note

extension FITExportActivity {
    /// SwiftData 紀錄 → FIT 匯出輸入（只取本人紀錄欄位）。
    /// 舊紀錄：sportModeRaw nil = 龍舟、movingDurationSec nil = 以點位暫停間隔推算、功率 nil = invalid。
    init(activity: DragonBoatActivity, points: [ActivityDataPoint]) {
        self.init(
            sportMode:            activity.sportMode,
            startTime:            activity.startTime,
            endTime:              activity.endTime,
            movingDurationSec:    activity.movingDurationSec,
            totalDistanceMeters:  activity.totalDistanceMeters,
            maxSpeedKmh:          activity.maxSpeedKmh,
            averageHeartRate:     activity.averageHeartRate,
            maxHeartRate:         activity.maxHeartRate,
            averageCadence:       activity.averageCadence,
            maxCadence:           activity.maxCadence,
            averagePowerWatts:    activity.averagePowerWatts,
            maxPowerWatts:        activity.maxPowerWatts,
            normalizedPowerWatts: activity.normalizedPowerWatts,
            trainingStressScore:  activity.trainingStressScore,
            intensityFactor:      activity.intensityFactor,
            points: points.map { p in
                FITExportPoint(timestamp:      p.timestamp,
                               latitude:       p.latitude,
                               longitude:      p.longitude,
                               altitudeMeters: p.altitudeMeters,
                               speedKmh:       p.speedKmh,
                               heartRateBpm:   p.heartRateBpm,
                               cadence:        p.cadenceSpm,
                               powerWatts:     p.powerWatts)
            }
        )
    }
}

/// 匯出說明：App 不直接上傳，FIT 需由使用者手動上傳至 Strava 網站
struct ExportInfoNote: View {
    let hasGPX: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("匯出", systemImage: "square.and.arrow.up")
                .font(.caption.bold()).foregroundStyle(.orange)
            Text("右上角「匯出」可產生 FIT 檔，存到「檔案」或傳送到其他 App；之後在 Strava 網站以「Upload activity」手動上傳。App 不會直接上傳到 Strava。")
                .font(.caption2).foregroundStyle(.gray)
                .fixedSize(horizontal: false, vertical: true)
            if !hasGPX {
                Text("此紀錄沒有定位資料，FIT 只含時間、心率、踏頻 / 功率等數據；不提供 GPX。")
                    .font(.caption2).foregroundStyle(.gray)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.08)))
    }
}

// MARK: - Chart Container (shared chrome)

struct ChartContainer<Content: View>: View {
    let label: String
    let unit: String
    let color: Color
    let scrubValue: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).font(.caption.bold()).foregroundStyle(color)
                if let val = scrubValue {
                    Text("▸ \(val) \(unit)")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Capsule().fill(color.opacity(0.25)))
                }
                Spacer()
                Text(unit).font(.caption2).foregroundStyle(.gray)
            }
            content()
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
