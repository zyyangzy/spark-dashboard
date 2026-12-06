import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Spark 玻璃设计（和网页版同一套：环境背景 + 平面玻璃 + 统一圆角 + 三态状态点）
//
// 全部用系统自带的 GPU 渲染：
// • 环境背景是 MeshGradient（Core Animation / Metal 上插值，不占主线程）；
// • 内容卡片是"平面玻璃，有厚度"：系统材质（窗口内的实时模糊）+ 很淡的着色 + 1pt 边缘高光（左上 / 右下两个对角更亮）
//   + 往里 3pt 一条极淡的底面边线 + 很软的投影。没有凸透镜式的斜面，也没有大面积的光泽。
//   玻璃是卡片自己的背景层，滚动时和内容在同一层里移动，不会错位；
// • 浮在内容上的功能层（Agents 侧栏、输入框、提示条、工具栏）用系统的 Liquid Glass（.glassEffect）。

enum Radius {
    /// 容器：卡片、面板、输入区、对话框
    static let outer: CGFloat = 28
    /// 容器里的块：列表组、代码块、行
    static let inner: CGFloat = 16
    /// 弹出菜单 / 浮层
    static let pop: CGFloat = 22
    /// 贴着窗口边缘的大面板（Agents 的侧栏 / 对话 / 面板）：离窗口边 8pt、圆角 18pt ——
    /// 和窗口圆角同心，红绿灯第一颗（中心距面板角 18pt）也正好和面板圆角同心，不会"挤在弯角里"
    static let window: CGFloat = 18
    static let windowInset: CGFloat = 8
}

// MARK: 环境背景

struct AmbientBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        // 和网页的 GPU 背景同一套颜色：降低饱和度的中性色，不是糖果色
        let base = dark ? Color(hex: 0x09090B) : Color(hex: 0xECEEF2)
        let c0 = dark ? Color(hex: 0x1A2A4A) : Color(hex: 0xC3D3EC)   // 左上：蓝
        let c1 = dark ? Color(hex: 0x123230) : Color(hex: 0xCFE2DC)   // 右下：青
        let c2 = dark ? Color(hex: 0x2A1F40) : Color(hex: 0xDCD3EA)   // 右上：紫
        let c3 = dark ? Color(hex: 0x33261A) : Color(hex: 0xEEDFCF)   // 左下：暖
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.55, 0], [1, 0],
            [0, 0.5], [0.45, 0.55], [1, 0.45],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: [
            c0, base.mix(c2, 0.45), c2,
            base.mix(c0, 0.5), base, base.mix(c1, 0.45),
            c3, base.mix(c3, 0.4), c1,
        ], smoothsColors: true)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

// MARK: 平面玻璃卡片

struct GlassPane: ViewModifier {
    var radius: CGFloat = Radius.outer
    /// 着色量：内容卡片 0.34（字要清楚），大面板更实一点
    var tint: Double = 0.34
    var shadow = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return content.background {
            ZStack {
                if reduceTransparency || contrast == .increased {
                    shape.fill(Color.platformSolidBackground(dark: dark))
                } else {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(dark ? Color(white: 0.07).opacity(min(0.8, tint + 0.2)) : Color.white.opacity(tint))
                }
                // 顶面边缘：1pt 亮线，左上和右下两个对角更亮
                shape.strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(dark ? 0.22 : 0.85), location: 0),
                    .init(color: .white.opacity(dark ? 0.06 : 0.35), location: 0.3),
                    .init(color: .white.opacity(dark ? 0.04 : 0.25), location: 0.7),
                    .init(color: .white.opacity(dark ? 0.14 : 0.6), location: 1),
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                // 底面的边：往里 3pt 一条极淡的线 —— 读出"有厚度"
                shape.inset(by: 3).strokeBorder(dark ? Color.white.opacity(0.035) : Color.black.opacity(0.035), lineWidth: 0.5)
                if contrast == .increased { shape.strokeBorder(Color.primary.opacity(0.5), lineWidth: 1) }
            }
            .compositingGroup()
            // 深色下阴影本来就不明显，太重只会让卡片发脏：比浅色稍深一点即可
            .shadow(color: .black.opacity(shadow ? (dark ? 0.22 : 0.1) : 0), radius: 14, y: 6)
            .shadow(color: .black.opacity(shadow ? (dark ? 0.25 : 0.05) : 0), radius: 0.5, y: 0)
        }
    }
}

extension View {
    func glassPane(radius: CGFloat = Radius.outer, tint: Double = 0.34, shadow: Bool = true) -> some View {
        modifier(GlassPane(radius: radius, tint: tint, shadow: shadow))
    }
    /// 容器里的块（列表组、提示行）：16pt 圆角的淡填充
    func innerBlock(_ fill: some ShapeStyle = .fill.quaternary) -> some View {
        background(fill, in: .rect(cornerRadius: Radius.inner, style: .continuous))
    }
}

// MARK: 状态点（两端统一的规则）
//
//   恒绿        = 正常 / 在线 / 就绪 / 空闲
//   绿色缓慢呼吸 = 正在进行（运行中、加载中、部署中）——2.4 秒一次，只降亮度；减弱动态效果时停住
//   红          = 需要你处理：出错、离线、退出、卡住、等你确认
//   灰          = 未知 / 未连接

enum DotState { case ok, busy, bad, off }

struct StatusDot: View {
    let state: DotState
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var color: Color {
        switch state {
        case .ok, .busy: .green
        case .bad: .red
        case .off: Color.platformTertiaryLabel
        }
    }

    var body: some View {
        Circle().fill(color)
            .frame(width: size, height: size)
            .opacity(state == .busy && dim ? 0.4 : 1)
            .animation(state == .busy && !reduceMotion ? .easeInOut(duration: 1.2).repeatForever(autoreverses: true) : .default, value: dim)
            .onAppear { if state == .busy && !reduceMotion { dim = true } }
            .onChange(of: state) { dim = state == .busy && !reduceMotion }
            .accessibilityHidden(true)
    }
}

// MARK: 颜色工具

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
    func mix(_ other: Color, _ t: Double) -> Color { self.mix(with: other, by: t) }
}

// MARK: 玻璃分段切换（Agents 的助手、Models 的引擎、Docker 的视图共用）
//
// 和网页一样的"凹槽 + 玻璃块"：底板是一条往下凹的槽（半透明灰 + 顶部内阴影 + 底边一道亮线，读出"低一层"），
// 选中项是一块系统 Liquid Glass（.glassEffect，可交互：按下会有弹性和高光）在槽里滑动，同时显示图标 + 名字；
// 其他项默认也显示名字（次要色）；项目多、名字长的（Agents 的四个助手）传 allTitles: false，只显示图标（悬停有提示）。
// iPhone 上整条高 44pt（触控目标的推荐尺寸），Mac 上 36pt。
// 滑块和名字的展开用 matchedGeometryEffect 动画；减弱动态效果时直接切换。

struct GlassSwitchItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    var enabled = true
    var help: String? = nil
    let icon: AnyView
}

struct GlassSwitcher<ID: Hashable>: View {
    let items: [GlassSwitchItem<ID>]
    let selected: ID
    var height: CGFloat? = nil
    var allTitles = true
    let select: (ID) -> Void
    @Namespace private var ns
    @State private var hover: ID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 先试全部显示名字；放不下（窄屏）就退回"图标 + 选中项名字"，不让整条被裁掉
        ViewThatFits(in: .horizontal) {
            if allTitles { row(titles: true) }
            row(titles: false)
        }
    }

    private func row(titles allTitles: Bool) -> some View {
        #if os(iOS)
        let inner = (height ?? 44) - 6
        #else
        let inner = (height ?? 36) - 6
        #endif
        return HStack(spacing: 2) {
            ForEach(items) { it in
                let on = it.id == selected
                Button { if it.enabled && !on { select(it.id) } } label: {
                    HStack(spacing: 7) {
                        it.icon
                        if on || allTitles {
                            Text(it.title)
                                .font(.system(size: 14, weight: on ? .semibold : .medium))
                                .foregroundStyle(on ? .primary : .secondary)
                                .lineLimit(1)
                                .fixedSize()
                                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
                        }
                    }
                    .padding(.leading, on || allTitles ? 6 : 0)
                    .padding(.trailing, on || allTitles ? 12 : 0)
                    .frame(minWidth: inner, minHeight: inner, maxHeight: inner)
                    .background {
                        if on {
                            // 槽里的玻璃块：系统 Liquid Glass，浅色下略带白色让它从槽里"浮"起来
                            Color.clear
                                .glassEffect(.regular.tint(scheme == .dark ? .white.opacity(0.06) : .white.opacity(0.28)).interactive(), in: .capsule)
                                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 3, y: 1.5)
                                .matchedGeometryEffect(id: "thumb", in: ns)
                        } else if hover == it.id && it.enabled {
                            Capsule().fill(Color.primary.opacity(0.06))
                        }
                    }
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .clickTestFrame("sw-\(it.title)")
                .disabled(!it.enabled)
                .opacity(it.enabled ? 1 : 0.4)
                .onHover { hover = $0 ? it.id : (hover == it.id ? nil : hover) }
                .help(it.help ?? it.title)
                .accessibilityLabel(it.title)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background { groove }
        .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: selected)
        .fixedSize()
    }

    /// 凹槽：网页 --fill-2（118,118,128 半透明）+ 内阴影（上沿暗）+ 底边亮线
    private var groove: some View {
        let dark = scheme == .dark
        return Capsule()
            .fill(Color(red: 118 / 255, green: 118 / 255, blue: 128 / 255).opacity(dark ? 0.26 : 0.16)
                .shadow(.inner(color: .black.opacity(dark ? 0.5 : 0.2), radius: 2.5, y: 1.4)))
            .overlay {
                Capsule().strokeBorder(LinearGradient(colors: [.clear, .white.opacity(dark ? 0.08 : 0.7)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
            }
    }
}

// MARK: 顶部渐隐模糊（Mac 和 iPhone 共用）
// SwiftUI 的滚动视图用系统的 .scrollEdgeEffectStyle(.soft)；嵌入的网页（WKWebView）不受它管，
// 就在顶部叠一层材质，用渐变遮罩让它从上往下渐隐，效果和系统的柔和边缘一致，没有硬分割线。

struct SoftTopEdge: View {
    var height: CGFloat
    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: 平台颜色（Mac 和 iPhone 共用这个文件）

extension Color {
    static func platformSolidBackground(dark: Bool) -> Color {
        #if os(macOS)
        Color(nsColor: dark ? .underPageBackgroundColor : .textBackgroundColor)
        #else
        Color(uiColor: dark ? .secondarySystemBackground : .systemBackground)
        #endif
    }
    static var platformTertiaryLabel: Color {
        #if os(macOS)
        Color(nsColor: .tertiaryLabelColor)
        #else
        Color(uiColor: .tertiaryLabel)
        #endif
    }
}
