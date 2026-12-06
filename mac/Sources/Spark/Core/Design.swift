import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Spark 设计系统（所有页面共用，保证一致）
//
// 规则（Apple HIG，见 docs/macos-design.md）：
// • 玻璃分两种（见 Core/Glass.swift）：功能层（工具栏、浮动面板、输入框、提示条）用系统 Liquid Glass（.glassEffect）；
//   内容卡片是"平面玻璃"（.glassPane：系统材质 + 淡着色 + 细边缘高光），放在整窗的环境渐变上。
// • 视图切换放在工具栏里的系统分段控件（Picker + .segmented），不要自己画圆角矩形的"选项卡"。
// • 多列数据用 SwiftUI Table（可排序、可调列宽）；单列用 List；设置/表单用 Form(.grouped)。
// • 每个视图最多一个着色主操作（.borderedProminent / .glassProminent，放在工具栏尾部）。其余按钮单色。
// • 工具栏里的每个操作也要出现在菜单栏（Commands）里，并尽量配快捷键。
// • 颜色：蓝 = 可操作（系统强调色）；绿 = 运行中/在线；红 = 破坏性/错误；橙 = 警告。一种颜色一种含义。
// • 文案：按钮、菜单项、列标题用 Title Case（"Run Container"）；说明文字用句子格式。
// • 破坏性操作要确认（.confirmationDialog），反馈放在界面里（Toast），不要用 alert 报成功。
// • 圆角只有三档（Radius）：控件一律胶囊；容器（卡片、面板、输入区）28；容器里的块 16。图标 tile 用 size*0.225。
// • 状态点只有三种（StatusDot）：恒绿 = 正常；绿色呼吸 = 进行中；红 = 需要处理（灰 = 未知）。

enum Spark {
    static let cardRadius: CGFloat = Radius.outer
    /// 页面内容最大宽度（宽窗口里居中，左右留白相等）
    static let maxContentWidth: CGFloat = 1440
    static let gridSpacing: CGFloat = 16
    static let pagePadding: CGFloat = 20
}

/// 内容层卡片：普通背景 + 发丝边 + 很淡的阴影（深色模式下只有描边）
struct Card<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(.tint)
                    .font(.body.weight(.medium))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title).font(.headline)
                Spacer(minLength: 8)
                accessory
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)   // 在等高网格里撑满整行高度
        .cardBackground()
    }
}

extension Card where Accessory == EmptyView {
    init(title: LocalizedStringKey, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.accessory = EmptyView()
        self.content = content()
    }
}

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View { content.glassPane() }
}

extension View {
    func cardBackground() -> some View { modifier(CardBackground()) }
}

/// 小胶囊标签（温度、百分比等次要信息）
struct Badge: View {
    let text: String
    var tint: Color? = nil
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((tint ?? .secondary).opacity(0.12), in: .capsule)
    }
}

/// 状态点 + 文字（运行中 / 在线 / 已停止）。warn 和 busy 都是"进行中"（绿色呼吸），见 StatusDot 的规则。
struct StatusLabel: View {
    enum State { case ok, off, bad, warn, busy }
    let text: String
    let state: State
    var dot: DotState {
        switch state {
        case .ok: .ok
        case .off: .off
        case .bad: .bad
        case .warn, .busy: .busy
        }
    }
    var body: some View {
        HStack(spacing: 6) {
            StatusDot(state: dot)
            Text(text).foregroundStyle(state == .off ? AnyShapeStyle(.secondary) : state == .bad ? AnyShapeStyle(.red) : AnyShapeStyle(.green))
        }
        .font(.callout)
    }
}

struct StatusDotStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            StatusDot(state: color == .red ? .bad : color == .green ? .ok : .off)
            configuration.title.font(.caption.weight(.medium)).foregroundStyle(color)
        }
    }
}

/// 大号数字（SF Pro Rounded，像"健身"和"健康"）
struct BigNumber: View {
    let value: String
    let unit: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value).font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText())
            Text(unit).font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// 两列键值表
struct KV: View {
    let rows: [(LocalizedStringKey, String)]
    var body: some View {
        Grid(alignment: .leading, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                GridRow {
                    Text(r.0).foregroundStyle(.secondary)
                    Text(r.1).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .font(.callout)
            }
        }
    }
}

/// 应用图标风格的方块（iOS/macOS 图标的圆角比例 ≈ 0.225），白色符号 + 渐变底色
/// 应用 / 操作图标：和 Agents 助手图标、Models 引擎图标同一种语言 —— 品牌色的淡底 + 品牌色的细线字形
/// （不再是实心彩色方块 + 白色图标，那种 iOS 设置风格和这里的平面玻璃不搭）
struct AppTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 44
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .regular))
            .softTile(color, size: size)
    }
}

extension View {
    /// 淡底图标块：size×size、圆角 0.28·size，品牌色 13%（深色 18%）的底 + 0.5pt 同色描边，字形用品牌色
    func softTile(_ color: Color, size: CGFloat) -> some View {
        modifier(SoftTile(color: color, size: size))
    }
}

struct SoftTile: ViewModifier {
    let color: Color
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        content
            .foregroundStyle(dark ? color.mix(.white, 0.2) : color.mix(.black, 0.12))
            .frame(width: size, height: size)
            .background(color.opacity(dark ? 0.18 : 0.13), in: shape)
            .overlay(shape.strokeBorder(color.opacity(0.22), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// 空状态（页面内）
struct EmptyNote: View {
    let text: LocalizedStringKey
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 14)
    }
}

// MARK: - 界面内反馈（Toast）：操作结果放在界面里，不弹 alert

@MainActor @Observable
final class Toasts {
    static let shared = Toasts()
    struct Item: Identifiable, Equatable { let id = UUID(); let text: String; let isError: Bool }
    var current: Item?

    func show(_ text: String, error: Bool = false, seconds: Double = 3) {
        let item = Item(text: text, isError: error)
        current = item
        Task { try? await Task.sleep(for: .seconds(seconds)); if current == item { current = nil } }
    }
    func error(_ e: Error) { show(e.localizedDescription, error: true, seconds: 6) }
}

struct ToastOverlay: ViewModifier {
    @State private var toasts = Toasts.shared
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let t = toasts.current {
                Label(t.text, systemImage: t.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.callout)
                    .symbolRenderingMode(.multicolor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)   // 浮在内容上的功能层：允许玻璃
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .id(t.id)
            }
        }
        .animation(.smooth(duration: 0.3), value: toasts.current)
    }
}

extension View {
    func toastOverlay() -> some View { modifier(ToastOverlay()) }
}

/// 执行一个写操作：成功提示 / 失败报错
@MainActor
func perform(_ success: String?, _ work: @escaping () async throws -> Void) {
    Task {
        do {
            try await work()
            if let success { Toasts.shared.show(success) }
        } catch {
            Toasts.shared.error(error)
        }
    }
}

// MARK: - 表格：去掉行之间的分割线（SwiftUI 的 Table 没有这个选项，直接设底层 NSTableView）

// MARK: - 跨平台小工具（Mac 和 iPhone 共用这个文件）

#if os(macOS)
typealias PlatformImage = NSImage
extension Image { init(platformImage: NSImage) { self.init(nsImage: platformImage) } }
#else
typealias PlatformImage = UIImage
extension Image { init(platformImage: UIImage) { self.init(uiImage: platformImage) } }
#endif

// MARK: - 表单尺寸：Mac 上是固定大小的窗口；iPhone 上表单铺满屏幕宽度，由系统决定大小（写死的宽度会被裁掉）

extension View {
    @ViewBuilder func macFrame(width: CGFloat? = nil, height: CGFloat? = nil) -> some View {
        #if os(macOS)
        frame(width: width, height: height)
        #else
        self
        #endif
    }

    @ViewBuilder func macFrame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, minHeight: CGFloat? = nil, idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil) -> some View {
        #if os(macOS)
        frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: idealHeight, maxHeight: maxHeight)
        #else
        self
        #endif
    }

    /// Mac：表单高度贴合内容；iPhone 上 Form 自己滚动，贴合内容会让它塌成 0 高度
    @ViewBuilder func macFitHeight() -> some View {
        #if os(macOS)
        fixedSize(horizontal: false, vertical: true)
        #else
        self
        #endif
    }
}

extension String {
    /// 去掉终端颜色 / 光标控制码（vLLM 等容器的日志里有 \e[0;36m 这类转义，直接显示是乱码）
    var strippingANSI: String {
        guard contains("\u{1B}") else { return self }
        return replacingOccurrences(of: #"\x{1B}(\[[0-9;?]*[ -/]*[@-~]|\][^\x{07}\x{1B}]*(\x{07}|\x{1B}\\)|[@-Z\\-_])"#, with: "", options: .regularExpression)
    }
}

enum Clipboard {
    @MainActor static func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }
}

#if os(iOS)
/// iPhone 没有 Mac 的 .link 按钮样式和复选框：用等价的样式代替，共享的视图代码不用改
struct PlainLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(Color.accentColor).opacity(configuration.isPressed ? 0.5 : 1)
    }
}
extension ButtonStyle where Self == PlainLinkButtonStyle {
    static var link: PlainLinkButtonStyle { PlainLinkButtonStyle() }
}
extension ToggleStyle where Self == SwitchToggleStyle {
    static var checkbox: SwitchToggleStyle { .switch }
}
extension View {
    /// Mac 的 Esc（onExitCommand）：iPhone 上没有对应的按键，什么都不做
    func onExitCommand(perform action: (() -> Void)?) -> some View { self }
}
#endif

#if os(macOS)
struct NoTableGrid: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ v: NSView, context: Context) { (v as? Finder)?.apply() }

    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.apply() }
        }
        func apply() {
            guard let root = window?.contentView else { return }
            func walk(_ v: NSView) {
                if let t = v as? NSTableView {
                    t.gridStyleMask = []
                    t.intercellSpacing = NSSize(width: t.intercellSpacing.width, height: 2)
                }
                v.subviews.forEach(walk)
            }
            walk(root)
        }
    }
}

extension View {
    /// 页面里所有表格都不画行分割线（和网页的表格一样，只靠留白分行）
    func noTableGrid() -> some View { background(NoTableGrid().frame(width: 0, height: 0)) }
}
#endif
