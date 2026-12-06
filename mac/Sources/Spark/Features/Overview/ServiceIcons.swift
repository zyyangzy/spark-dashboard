import SwiftUI

// MARK: - 服务图标：在官方标志的基础上重画（保留基本图案），颜色和线宽贴合 Spark 的界面
//
// • Open WebUI：官方的 "OI"（一个圈 + 一竖），中性灰
// • Jupyter：官方的上下两道橙色弧 + 三颗灰色"卫星"
// • VS Code：官方的折带形状（右边一条竖板，左边两道斜带交叉），蓝色
// 和网页 #i-owui / #i-jupyter / #i-vscode 同一组路径（24×24 坐标）

struct ServiceIcon: View {
    let key: String
    var size: CGFloat = 48

    var color: Color {
        switch key {
        case "jupyter": Color(hex: 0xF37726)
        case "code": Color(hex: 0x0A84FF)
        default: Color(hex: 0x8E8E93)
        }
    }

    var body: some View {
        Canvas { ctx, sz in
            let k = min(sz.width, sz.height) / 24
            let t = CGAffineTransform(scaleX: k, y: k)
            func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            let line = StrokeStyle(lineWidth: 1.7 * k, lineCap: .round, lineJoin: .round)
            switch key {
            case "jupyter":
                var p = Path()
                p.move(to: P(4.5, 9.2)); p.addCurve(to: P(19.5, 9.2), control1: P(6, 5.6), control2: P(18, 5.6))
                p.move(to: P(4.5, 14.8)); p.addCurve(to: P(19.5, 14.8), control1: P(6, 18.4), control2: P(18, 18.4))
                ctx.stroke(p.applying(t), with: .foreground, style: line)
                var m = Path()
                m.addEllipse(in: CGRect(x: 17.2, y: 2.2, width: 2.8, height: 2.8))
                m.addEllipse(in: CGRect(x: 2.8, y: 18.4, width: 3.2, height: 3.2))
                m.addEllipse(in: CGRect(x: 4.5, y: 3.5, width: 1.8, height: 1.8))
                ctx.opacity = 0.5
                ctx.fill(m.applying(t), with: .foreground)
            case "code":
                var p = Path()
                p.move(to: P(16.8, 2.8)); p.addLine(to: P(20.6, 4.6)); p.addLine(to: P(20.6, 19.4)); p.addLine(to: P(16.8, 21.2)); p.closeSubpath()
                p.move(to: P(16.8, 2.8)); p.addLine(to: P(7.4, 11.4)); p.addLine(to: P(3.6, 8.6)); p.addLine(to: P(2.4, 9.6))
                p.addLine(to: P(2.4, 14.4)); p.addLine(to: P(3.6, 15.4)); p.addLine(to: P(7.4, 12.6)); p.addLine(to: P(16.8, 21.2))
                p.move(to: P(7.4, 11.4)); p.addLine(to: P(7.4, 12.6))
                ctx.stroke(p.applying(t), with: .foreground, style: line)
            default:
                var p = Path()
                p.addEllipse(in: CGRect(x: 3.8, y: 6.8, width: 10.4, height: 10.4))
                p.move(to: P(18, 6.8)); p.addLine(to: P(18, 17.2))
                ctx.stroke(p.applying(t), with: .foreground, style: line)
            }
        }
        .frame(width: size * 0.54, height: size * 0.54)
        .softTile(color, size: size)
    }
}
