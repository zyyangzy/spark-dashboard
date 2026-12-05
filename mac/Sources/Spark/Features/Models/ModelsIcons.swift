import SwiftUI

// MARK: - 引擎图标（和 Agents 的助手图标同一套做法：24×24 坐标的矢量字形 + 品牌色的圆角底）
//
// • Ollama：官方的线描羊驼头（两只竖耳朵、眼睛、口鼻），单色 —— 和官方黑白标志一样
// • vLLM：官方标志的两笔"V"——左边黄（#FDB515）、右边蓝（#30A2FF）
// • TensorFold：没有官方标志，画一个"折起来的张量块"（立方体 + 折线），青色

struct ModelsEngineIcon: View {
    let engine: ModelsEngine
    var size: CGFloat = 24
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let bg: Color = switch engine {
        case .ollama: Color.primary.opacity(dark ? 0.14 : 0.08)
        case .vllm: Color(hex: 0x30A2FF).opacity(dark ? 0.16 : 0.12)
        case .tensorfold: Color(hex: 0x14B8A6).opacity(dark ? 0.18 : 0.13)
        }
        ModelsEngineGlyph(engine: engine)
            .frame(width: size * 0.7, height: size * 0.7)
            .frame(width: size, height: size)
            .background(bg, in: .rect(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityLabel(engine.title)
    }
}

struct ModelsEngineGlyph: View {
    let engine: ModelsEngine
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { ctx, sz in
            let k = min(sz.width, sz.height) / 24
            let t = CGAffineTransform(scaleX: k, y: k)
            func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            switch engine {
            case .ollama:
                var p = Path()
                // 耳朵
                p.addRoundedRect(in: CGRect(x: 6.2, y: 1.8, width: 3.4, height: 7.2), cornerSize: CGSize(width: 1.7, height: 1.7))
                p.addRoundedRect(in: CGRect(x: 14.4, y: 1.8, width: 3.4, height: 7.2), cornerSize: CGSize(width: 1.7, height: 1.7))
                // 头和脖子
                p.move(to: P(4.6, 22.2)); p.addLine(to: P(4.6, 14))
                p.addCurve(to: P(12, 7.6), control1: P(4.6, 10.2), control2: P(7.8, 7.6))
                p.addCurve(to: P(19.4, 14), control1: P(16.2, 7.6), control2: P(19.4, 10.2))
                p.addLine(to: P(19.4, 22.2))
                // 口鼻
                p.addEllipse(in: CGRect(x: 8.4, y: 14.2, width: 7.2, height: 5.2))
                p.move(to: P(11.1, 16.3)); p.addLine(to: P(12, 17.1)); p.addLine(to: P(12.9, 16.3))
                ctx.stroke(p.applying(t), with: .foreground, style: StrokeStyle(lineWidth: 1.6 * k, lineCap: .round, lineJoin: .round))
                var eyes = Path()
                eyes.addEllipse(in: CGRect(x: 7.6, y: 11.2, width: 2, height: 2))
                eyes.addEllipse(in: CGRect(x: 14.4, y: 11.2, width: 2, height: 2))
                ctx.fill(eyes.applying(t), with: .foreground)
            case .vllm:
                var l = Path()
                l.move(to: P(2.5, 4)); l.addLine(to: P(7.6, 4)); l.addLine(to: P(13, 18.6)); l.addLine(to: P(10.6, 21)); l.closeSubpath()
                var r = Path()
                r.move(to: P(11.6, 21)); r.addLine(to: P(16.6, 4)); r.addLine(to: P(21.5, 4)); r.closeSubpath()
                ctx.fill(l.applying(t), with: .color(Color(hex: 0xFDB515)))
                ctx.fill(r.applying(t), with: .color(Color(hex: 0x30A2FF)))
            case .tensorfold:
                let c = Color(hex: scheme == .dark ? 0x2DD4BF : 0x0F9488)
                var p = Path()
                // 立方体外轮廓（六边形）+ 三条棱
                p.move(to: P(12, 2.8)); p.addLine(to: P(20.2, 7.4)); p.addLine(to: P(20.2, 16.6))
                p.addLine(to: P(12, 21.2)); p.addLine(to: P(3.8, 16.6)); p.addLine(to: P(3.8, 7.4)); p.closeSubpath()
                p.move(to: P(3.8, 7.4)); p.addLine(to: P(12, 12)); p.addLine(to: P(20.2, 7.4))
                p.move(to: P(12, 12)); p.addLine(to: P(12, 21.2))
                ctx.stroke(p.applying(t), with: .color(c), style: StrokeStyle(lineWidth: 1.7 * k, lineCap: .round, lineJoin: .round))
                // 折痕：右面上一道斜线，左面填一半（"折起来"）
                var f = Path()
                f.move(to: P(12, 12)); f.addLine(to: P(3.8, 7.4)); f.addLine(to: P(3.8, 16.6)); f.addLine(to: P(12, 21.2)); f.closeSubpath()
                ctx.fill(f.applying(t), with: .color(c.opacity(0.35)))
                var crease = Path()
                crease.move(to: P(16.1, 9.7)); crease.addLine(to: P(16.1, 18.9))
                ctx.stroke(crease.applying(t), with: .color(c), style: StrokeStyle(lineWidth: 1.2 * k, lineCap: .round, dash: [1.6 * k, 1.6 * k]))
            }
        }
        .accessibilityHidden(true)
    }
}

struct ModelsEngineSwitcher: View {
    @Binding var engine: ModelsEngine
    var body: some View {
        GlassSwitcher(items: ModelsEngine.allCases.map { e in
            GlassSwitchItem(id: e, title: e.title, icon: AnyView(ModelsEngineIcon(engine: e)))
        }, selected: engine) { engine = $0 }
    }
}
