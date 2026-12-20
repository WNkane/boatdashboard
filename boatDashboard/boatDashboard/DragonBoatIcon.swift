import SwiftUI

// MARK: - App Logo（耐力羅盤，三棲）
// Scalable SwiftUI vector logo — works from 20pt to 1024pt
// Design: deep navy bg · three-segment ring（青=龍舟 / 橘=跑步 / 萊姆綠=公路車）
//         · white checkpoint dots · central aero delta arrow
// 與 AppIcon（三棲耐力羅盤）同一視覺系統；舊龍頭圖已退役。

struct DragonBoatIcon: View {
    var size: CGFloat = 100
    var showLabel: Bool = true

    private let navy   = Color(red: 0.043, green: 0.071, blue: 0.125) // #0B1220
    private let cyan   = Color(red: 0.000, green: 0.831, blue: 0.910) // #00D4E8 龍舟
    private let orange = Color(red: 1.000, green: 0.420, blue: 0.169) // #FF6B2B 跑步
    private let lime   = Color(red: 0.639, green: 0.941, blue: 0.000) // #A3F000 公路車

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(navy)

            Canvas { ctx, sz in
                let w = sz.width
                let cx = w * 0.50
                let cy = sz.height * (showLabel ? 0.44 : 0.50)
                let ringR = w * (showLabel ? 0.31 : 0.345)
                let lineW = w * 0.095
                let center = CGPoint(x: cx, y: cy)

                // ── 三段環（每段 84°，缺口 36°，缺口置於 12 / 4 / 8 點）──
                // Canvas 角度：0° = 3 點方向，順時針為正
                let segments: [(start: Double, color: Color)] = [
                    (start: -192, color: orange), // 左上：跑步
                    (start: -72,  color: lime),   // 右上：公路車
                    (start: 48,   color: cyan),   // 底部：龍舟
                ]
                for seg in segments {
                    var arc = Path()
                    arc.addArc(center: center, radius: ringR,
                               startAngle: .degrees(seg.start),
                               endAngle: .degrees(seg.start + 84),
                               clockwise: false)
                    ctx.stroke(arc, with: .color(seg.color),
                               style: StrokeStyle(lineWidth: lineW, lineCap: .round))
                }

                // ── 缺口白點（補給站 / 隊友節點）：12 / 4 / 8 點 ──
                for deg in [-90.0, 30.0, 150.0] {
                    let rad = deg * Double.pi / 180
                    let p = CGPoint(x: cx + ringR * cos(rad), y: cy + ringR * sin(rad))
                    let dotR = lineW * 0.30
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - dotR, y: p.y - dotR,
                                                    width: dotR * 2, height: dotR * 2)),
                             with: .color(.white))
                }

                // ── 中央破風箭頭（船首 / GPS 游標 / 領騎）──
                let aw = w * 0.20   // 半寬
                let top = cy - w * 0.215
                let bot = cy + w * 0.195
                let notch = cy + w * 0.075
                var left = Path()
                left.move(to: CGPoint(x: cx, y: top))
                left.addLine(to: CGPoint(x: cx - aw, y: bot))
                left.addLine(to: CGPoint(x: cx, y: notch))
                left.closeSubpath()
                ctx.fill(left, with: .color(.white))

                var right = Path()
                right.move(to: CGPoint(x: cx, y: top))
                right.addLine(to: CGPoint(x: cx + aw, y: bot))
                right.addLine(to: CGPoint(x: cx, y: notch))
                right.closeSubpath()
                ctx.fill(right, with: .color(Color(red: 0.839, green: 0.886, blue: 0.941))) // #D6E2F0
            }

            if showLabel {
                VStack {
                    Spacer()
                    Text("Endurance Compass")
                        .font(.system(size: size * 0.082, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .padding(.bottom, size * 0.048)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - App Icon Export (1024 × 1024, no label for store submission)

struct AppIconExportView: View {
    var body: some View {
        DragonBoatIcon(size: 1024, showLabel: false)
            .ignoresSafeArea()
    }
}

// MARK: - Previews

#Preview("Logo — Large") {
    DragonBoatIcon(size: 300)
        .padding()
        .background(Color.gray.opacity(0.15))
}

#Preview("Logo — Small") {
    HStack(spacing: 16) {
        DragonBoatIcon(size: 80)
        DragonBoatIcon(size: 60, showLabel: false)
        DragonBoatIcon(size: 40, showLabel: false)
    }
    .padding()
    .background(Color.black)
}
