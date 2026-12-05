import SwiftUI

// MARK: - Docker 视图图标（和 Agents / Models 同一套做法）
//
// 用 Docker 的品牌蓝（#1D63ED，深色下 #4C8DFF）：
// • 容器：Docker 标志里鲸鱼背上那一摞集装箱方块
// • 镜像：一层层叠起来的镜像层
// • 卷：数据卷的圆柱

struct DockerTabIcon: View {
    let tab: DockerTab
    var size: CGFloat = 24
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = Color(hex: scheme == .dark ? 0x4C8DFF : 0x1D63ED)
        Canvas { ctx, sz in
            let k = min(sz.width, sz.height) / 24
            let t = CGAffineTransform(scaleX: k, y: k)
            func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            switch tab {
            case .containers:
                var p = Path()
                let s: CGFloat = 4.6, g: CGFloat = 1.1
                // 底下一排 4 个、中间 3 个、顶上 1 个（和标志一样往右上收）
                for i in 0..<4 { p.addRoundedRect(in: CGRect(x: 1.6 + CGFloat(i) * (s + g), y: 15.2, width: s, height: s), cornerSize: CGSize(width: 0.8, height: 0.8)) }
                for i in 1..<4 { p.addRoundedRect(in: CGRect(x: 1.6 + CGFloat(i) * (s + g), y: 15.2 - s - g, width: s, height: s), cornerSize: CGSize(width: 0.8, height: 0.8)) }
                p.addRoundedRect(in: CGRect(x: 1.6 + 3 * (s + g), y: 15.2 - 2 * (s + g), width: s, height: s), cornerSize: CGSize(width: 0.8, height: 0.8))
                ctx.fill(p.applying(t), with: .color(c))
            case .images:
                func layer(_ y: CGFloat) -> Path {
                    var p = Path()
                    p.move(to: P(12, y)); p.addLine(to: P(21, y + 4.2)); p.addLine(to: P(12, y + 8.4)); p.addLine(to: P(3, y + 4.2)); p.closeSubpath()
                    return p
                }
                ctx.fill(layer(10.6).applying(t), with: .color(c.opacity(0.35)))
                ctx.fill(layer(7.3).applying(t), with: .color(c.opacity(0.6)))
                ctx.fill(layer(4).applying(t), with: .color(c))
            case .volumes:
                var p = Path()
                p.addEllipse(in: CGRect(x: 4.5, y: 3.2, width: 15, height: 5))
                p.move(to: P(4.5, 5.7)); p.addLine(to: P(4.5, 18.3))
                p.addCurve(to: P(19.5, 18.3), control1: P(4.5, 21.6), control2: P(19.5, 21.6))
                p.addLine(to: P(19.5, 5.7))
                p.move(to: P(4.5, 12)); p.addCurve(to: P(19.5, 12), control1: P(4.5, 15.3), control2: P(19.5, 15.3))
                ctx.stroke(p.applying(t), with: .color(c), style: StrokeStyle(lineWidth: 1.8 * k, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: size * 0.72, height: size * 0.72)
        .frame(width: size, height: size)
        .background(c.opacity(scheme == .dark ? 0.16 : 0.11), in: .rect(cornerRadius: size * 0.3, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct DockerTabSwitcher: View {
    let tab: DockerTab
    let select: (DockerTab) -> Void
    var body: some View {
        GlassSwitcher(items: DockerTab.allCases.map { t in
            GlassSwitchItem(id: t, title: t.plainTitle, icon: AnyView(DockerTabIcon(tab: t)))
        }, selected: tab, select: select)
    }
}

extension DockerTab {
    var plainTitle: String {
        switch self {
        case .containers: String(localized: "Containers")
        case .images: String(localized: "Images")
        case .volumes: String(localized: "Volumes")
        }
    }
}
