import SwiftUI
import MapKit
import Charts
import Photos

// MARK: - Main Summary View

struct ActivitySummaryView: View {
    @ObservedObject var locationManager: LocationManager
    @Environment(\.dismiss) private var dismiss

    @State private var saveStatus: String? = nil
    /// 呈現端注入的模式色
    @Environment(\.dsAccent) private var accent
    /// 存圖時沿用目前外觀，讓相簿圖片與畫面一致（不鎖定深色）
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DSSpacing.md) {

                    // 1. Static route map with polyline
                    RouteMapView(coordinates: locationManager.routeCoordinates, tint: accent.color)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
                            .strokeBorder(DSColor.hairline, lineWidth: 1))
                        .padding(.horizontal, DSSpacing.md)

                    // 2. Three ring gauges
                    HStack(spacing: DSSpacing.sm) {
                        RingGauge(
                            value: locationManager.averageSpeed,
                            maxValue: max(locationManager.maxSpeed, 1),
                            label: "均速",
                            unit: "km/h",
                            color: accent.color
                        )
                        RingGauge(
                            value: Double(locationManager.averageHeartRate),
                            maxValue: max(Double(locationManager.maxHeartRate), 1),
                            label: "平均心率",
                            unit: "bpm",
                            color: DSColor.heartRateZone(HRZone.zone(for: locationManager.averageHeartRate))
                        )
                        RingGauge(
                            value: Double(locationManager.maxHeartRate),
                            maxValue: 200,
                            label: "最高心率",
                            unit: "bpm",
                            color: DSColor.heartRateZone(HRZone.zone(for: locationManager.maxHeartRate))
                        )
                    }
                    .bonkCard(padding: DSSpacing.sm)
                    .padding(.horizontal, DSSpacing.md)

                    // 3. Speed history chart
                    SpeedChart(speedHistory: locationManager.speedHistory)
                        .frame(minHeight: 180)
                        .padding(.horizontal, DSSpacing.md)

                    // 4. Stat boxes
                    HStack(spacing: DSSpacing.sm) {
                        StatBox(
                            label: "總距離",
                            value: String(format: "%.2f", locationManager.totalDistance / 1000),
                            unit: "km",
                            color: accent.color
                        )
                        StatBox(
                            label: "最高時速",
                            value: String(format: "%.1f", locationManager.maxSpeed),
                            unit: "km/h",
                            color: DSColor.onSurface
                        )
                    }
                    .padding(.horizontal, DSSpacing.md)

                    // 5. Save to Photos
                    Button(action: saveSnapshot) {
                        Label("Save to Photo", systemImage: "photo.on.rectangle.angled")
                    }
                    .buttonStyle(PrimaryPillButtonStyle())
                    .padding(.horizontal, DSSpacing.md)

                    if let status = saveStatus {
                        Text(status)
                            .font(DSFont.caption)
                            .foregroundStyle(DSColor.secondaryText)
                    }

                    Spacer(minLength: 40)
                }
                .padding(.vertical, DSSpacing.md)
            }
            .background(DSColor.background.ignoresSafeArea())
            .navigationTitle("騎乘總結")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(accent.color)
                }
            }
        }
    }

    // MARK: - Save snapshot

    private func saveSnapshot() {
        let snapshot = SummarySnapshot(
            averageSpeed: locationManager.averageSpeed,
            maxSpeed: locationManager.maxSpeed,
            averageHeartRate: locationManager.averageHeartRate,
            maxHeartRate: locationManager.maxHeartRate,
            totalDistanceKm: locationManager.totalDistance / 1000,
            totalElevationGain: locationManager.totalElevationGain,
            speedHistory: locationManager.speedHistory
        )

        // ImageRenderer 不繼承畫面環境：補上目前外觀與模式色，語意 token 才會解析成與畫面一致的色值
        let renderer = ImageRenderer(content: snapshot
            .environment(\.colorScheme, colorScheme)
            .dsAccent(accent))
        renderer.scale = UIScreen.main.scale

        guard let uiImage = renderer.uiImage else {
            saveStatus = "圖片渲染失敗"
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.saveStatus = "相簿存取被拒絕" }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: uiImage)
            }) { success, error in
                DispatchQueue.main.async {
                    self.saveStatus = success ? "已儲存到相簿！" : "儲存失敗"
                }
            }
        }
    }
}

// MARK: - Static Route Map (UIViewRepresentable for reliable polyline + custom pins)

struct RouteMapView: UIViewRepresentable {
    let coordinates: [CLLocationCoordinate2D]
    /// 路線色：模式色（DS 動態色）
    var tint: Color = DSColor.dragonBoat

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.isScrollEnabled = false
        map.isZoomEnabled = false
        map.isUserInteractionEnabled = false
        map.delegate = context.coordinator
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.tint = UIColor(tint)
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)

        guard coordinates.count > 1 else {
            return
        }

        let polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
        map.addOverlay(polyline)
        map.setRegion(regionFor(coordinates), animated: false)

        // 起點 / 終點標記沿用功能色語意：起點 success、終點 danger
        let start = PinAnnotation(coordinate: coordinates.first!, color: UIColor(DSColor.success))
        let end   = PinAnnotation(coordinate: coordinates.last!,  color: UIColor(DSColor.danger))
        map.addAnnotations([start, end])
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, MKMapViewDelegate {
        /// 由 updateUIView 寫入（先於 addOverlay，渲染時取得最新模式色）
        var tint: UIColor = UIColor(DSColor.dragonBoat)

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let r = MKPolylineRenderer(polyline: polyline)
            r.strokeColor = tint
            r.lineWidth = 4
            return r
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? PinAnnotation else { return nil }
            let id = "pin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.markerTintColor = pin.pinColor
            view.annotation = annotation
            return view
        }
    }

    private func regionFor(_ coords: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
        let lats = coords.map(\.latitude)
        let lons = coords.map(\.longitude)
        let center = CLLocationCoordinate2D(
            latitude:  (lats.min()! + lats.max()!) / 2,
            longitude: (lons.min()! + lons.max()!) / 2
        )
        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(
                latitudeDelta:  max((lats.max()! - lats.min()!) * 1.4, 0.002),
                longitudeDelta: max((lons.max()! - lons.min()!) * 1.4, 0.002)
            )
        )
    }
}

class PinAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let pinColor: UIColor
    init(coordinate: CLLocationCoordinate2D, color: UIColor) {
        self.coordinate = coordinate
        self.pinColor = color
    }
}

// MARK: - Ring Gauge

struct RingGauge: View {
    let value: Double
    let maxValue: Double
    let label: String
    let unit: String
    let color: Color

    private var fraction: Double { min(maxValue > 0 ? value / maxValue : 0, 1.0) }

    var body: some View {
        VStack(spacing: DSSpacing.xs) {
            ZStack {
                Circle()
                    .stroke(DSColor.surfaceMuted, lineWidth: 8)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 1.0), value: fraction)
                // 保留固定字級：數值置於固定 84pt 圓環內，隨 Dynamic Type 放大會溢出圓環；以 minimumScaleFactor 防截斷
                VStack(spacing: 1) {
                    Text(String(format: "%.1f", value))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(DSColor.onSurface)
                        .monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(unit)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(1)
                }
                .padding(.horizontal, DSSpacing.sm)
            }
            .frame(width: 84, height: 84)

            Text(label)
                .font(DSFont.caption)
                .foregroundStyle(DSColor.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Speed Chart

struct SpeedChart: View {
    let speedHistory: [Double]
    /// 資料線色：環境模式色
    @Environment(\.dsAccent) private var accent

    private var data: [(index: Int, speed: Double)] {
        speedHistory.enumerated().map { (index: $0.offset, speed: $0.element) }
    }

    var body: some View {
        let lineColor = accent.color
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text("時速曲線")
                .font(DSFont.label)
                .foregroundStyle(DSColor.secondaryText)

            if data.isEmpty {
                RoundedRectangle(cornerRadius: DSRadius.sm - DSSpacing.xxs, style: .continuous)
                    .fill(DSColor.surfaceElevated)
                    .overlay(Text("無資料").font(DSFont.caption).foregroundStyle(DSColor.secondaryText))
                    .frame(minHeight: 100)
            } else {
                Chart(data, id: \.index) { item in
                    AreaMark(
                        x: .value("樣本", item.index),
                        y: .value("時速", item.speed)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [lineColor.opacity(0.45), lineColor.opacity(0.05)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    LineMark(
                        x: .value("樣本", item.index),
                        y: .value("時速", item.speed)
                    )
                    .foregroundStyle(lineColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [4]))
                            .foregroundStyle(DSColor.hairline)
                        AxisValueLabel()
                            .foregroundStyle(DSColor.secondaryText)
                    }
                }
                .chartPlotStyle { plot in
                    plot.background(DSColor.surfaceElevated)
                }
                .frame(minHeight: 100)
            }
        }
        .bonkCard()
    }
}

// MARK: - Stat Box

struct StatBox: View {
    let label: String
    let value: String
    let unit: String
    let color: Color

    var body: some View {
        MetricTile(label: label, value: value, unit: unit, accent: color,
                   size: .compact, alignment: .center)
    }
}

// MARK: - Summary Snapshot (plain let values — safe for ImageRenderer)

struct SummarySnapshot: View {
    let averageSpeed: Double
    let maxSpeed: Double
    let averageHeartRate: Int
    let maxHeartRate: Int
    let totalDistanceKm: Double
    let totalElevationGain: Double
    let speedHistory: [Double]

    /// 由 saveSnapshot 以 `.dsAccent` 注入（ImageRenderer 不繼承畫面環境）
    @Environment(\.dsAccent) private var accent

    var body: some View {
        VStack(spacing: DSSpacing.md) {
            Text("划槳總結")
                .font(DSFont.titleSmall)
                .foregroundStyle(DSColor.onSurface)

            HStack(spacing: DSSpacing.sm) {
                RingGauge(value: averageSpeed, maxValue: max(maxSpeed, 1),
                          label: "均速", unit: "km/h", color: accent.color)
                RingGauge(value: Double(averageHeartRate), maxValue: max(Double(maxHeartRate), 1),
                          label: "平均心率", unit: "bpm",
                          color: DSColor.heartRateZone(HRZone.zone(for: averageHeartRate)))
                RingGauge(value: Double(maxHeartRate), maxValue: 200,
                          label: "最高心率", unit: "bpm",
                          color: DSColor.heartRateZone(HRZone.zone(for: maxHeartRate)))
            }
            .bonkCard(padding: DSSpacing.sm)

            HStack(spacing: DSSpacing.sm) {
                StatBox(label: "總距離",   value: String(format: "%.2f", totalDistanceKm), unit: "km",   color: accent.color)
                StatBox(label: "最高時速", value: String(format: "%.1f", maxSpeed),        unit: "km/h", color: DSColor.onSurface)
            }

            // 只給下限不給固定高：SpeedChart 內含標題 + 間距 + 圖表 minHeight 100 + 卡片 padding 上下各 16，
            // 合計約 158pt，固定 140 會被擠壓溢位（出圖時標題與圖表重疊）。
            SpeedChart(speedHistory: speedHistory)
                .frame(minHeight: 160)
        }
        .padding(20)
        .background(DSColor.background)
        .frame(width: 390)
    }
}
