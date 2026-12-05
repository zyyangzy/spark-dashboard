import SwiftUI
import AppKit

// MARK: - 抽屉式导航（和网页版一样，仿 ChatGPT）
//
// 所有页面默认不显示导航，内容占满整个窗口。打开方式：
//   • 工具栏最左边的小按钮（View › Show Navigation，⌃⌘S，和系统"显示边栏"同一个快捷键）
//   • 触控板：在窗口左边缘附近用两指向右扫
// 抽屉没有边框、分割线和投影：左边是磨砂，往右按缓动曲线渐变成完全透明，融进后面的内容；
// 选项没有底框，当前页用加粗 + 更亮表示。点外面、Esc、两指向左扫、选了页面都会收回。

struct NavDrawer: View {
    @Environment(AppState.self) private var app
    @Environment(StatsStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focused: Page?
    static let width: CGFloat = 400

    var body: some View {
        ZStack(alignment: .leading) {
            // 背后的内容轻微压暗；点这里收起
            Color.black.opacity(scheme == .dark ? 0.28 : 0.06)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { app.setDrawer(false) }
                .accessibilityHidden(true)

            ZStack(alignment: .topLeading) {
                material
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Page.allCases) { p in row(p) }
                    Spacer(minLength: 20)
                    footer
                }
                .padding(.leading, 28)
                .padding(.top, 64)       // 让出标题栏（红绿灯和工具栏）
                .padding(.bottom, 22)
            }
            .frame(width: Self.width)
            .frame(maxHeight: .infinity)
            .ignoresSafeArea()
            .transition(.move(edge: .leading))
        }
        .onExitCommand { app.setDrawer(false) }
        .onAppear { focused = app.page }
    }

    /// 着色和模糊都按 smoothstep 曲线往右淡出，过渡处看不出"一条边"
    private var material: some View {
        let tint = scheme == .dark ? Color(white: 0.05).opacity(0.86) : Color(white: 0.97).opacity(0.9)
        let fade = Gradient(stops: [
            .init(color: .black, location: 0), .init(color: .black, location: 0.34),
            .init(color: .black.opacity(0.97), location: 0.40), .init(color: .black.opacity(0.90), location: 0.46),
            .init(color: .black.opacity(0.79), location: 0.52), .init(color: .black.opacity(0.65), location: 0.58),
            .init(color: .black.opacity(0.50), location: 0.64), .init(color: .black.opacity(0.35), location: 0.70),
            .init(color: .black.opacity(0.21), location: 0.76), .init(color: .black.opacity(0.10), location: 0.82),
            .init(color: .black.opacity(0.03), location: 0.89), .init(color: .clear, location: 0.96),
        ])
        return ZStack {
            if !reduceTransparency {
                Rectangle().fill(.regularMaterial)
                    .mask(LinearGradient(gradient: Gradient(stops: [
                        .init(color: .black, location: 0), .init(color: .black, location: 0.42),
                        .init(color: .black.opacity(0.6), location: 0.6), .init(color: .black.opacity(0.2), location: 0.75),
                        .init(color: .clear, location: 0.88),
                    ]), startPoint: .leading, endPoint: .trailing))
            }
            Rectangle().fill(reduceTransparency ? Color(nsColor: .windowBackgroundColor) : tint)
                .mask(LinearGradient(gradient: fade, startPoint: .leading, endPoint: .trailing))
        }
        .allowsHitTesting(false)
    }

    private func row(_ p: Page) -> some View {
        let on = app.page == p
        return Button {
            app.page = p
            app.setDrawer(false)
        } label: {
            HStack(spacing: 16) {
                Image(systemName: p.symbol)
                    .font(.system(size: 20, weight: on ? .semibold : .regular))
                    .frame(width: 26)
                Text(p.title)
                    .font(.system(size: 17, weight: on ? .semibold : .regular))
                if alert(p) { StatusDot(state: .bad).padding(.leading, 2) }
            }
            .frame(width: 220, height: 46, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(DrawerRowStyle(on: on))
        .focused($focused, equals: p)
        .accessibilityAddTraits(on ? .isSelected : [])
        .help(Text("Go to \(Text(p.title))"))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            StatusDot(state: store.error == nil && store.stats != nil ? .ok : store.stats == nil && store.error == nil ? .busy : .bad)
            VStack(alignment: .leading, spacing: 0) {
                Text(store.stats?.hostname ?? "Spark").font(.callout.weight(.medium))
                Text(store.error ?? (store.stats != nil ? String(localized: "Connected") : String(localized: "Connecting…")))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Ollama / Docker 服务异常时，对应页面后面一个红点（和网页版一样）
    private func alert(_ p: Page) -> Bool {
        store.stats?.services?.contains(where: { $0.tab == p.rawValue && $0.ok == false }) ?? false
    }
}

/// 抽屉里的行：没有底框；未选中的淡一点，悬停 / 选中时全亮，按下轻微缩小
private struct DrawerRowStyle: ButtonStyle {
    let on: Bool
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(on || hover ? 1 : 0.62)
            .scaleEffect(configuration.isPressed ? 0.97 : 1, anchor: .leading)
            .animation(.smooth(duration: 0.2), value: hover)
            .animation(.smooth(duration: 0.2), value: configuration.isPressed)
            .onHover { hover = $0 }
    }
}

// MARK: - 触控板：左边缘两指向右扫打开，打开时两指向左扫收回

@MainActor
final class DrawerSwipe {
    static let shared = DrawerSwipe()
    private var monitor: Any?
    private var tracking = false
    private var dx: CGFloat = 0, dy: CGFloat = 0

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            self?.handle(e)
            return e
        }
    }

    private func handle(_ e: NSEvent) {
        guard e.hasPreciseScrollingDeltas, let w = e.window, w.identifier?.rawValue.contains("main") ?? true else { return }
        let app = AppState.shared
        switch e.phase {
        case .began:
            // 只在左边缘附近开始的手势才算"拉出抽屉"（不和表格、代码块的横向滚动抢）；抽屉打开时任何位置都能收回
            tracking = app.drawer || e.locationInWindow.x < 140
            dx = 0; dy = 0
        case .changed:
            guard tracking else { return }
            // 自然滚动：手指向右 → scrollingDeltaX 为正
            let s: CGFloat = e.isDirectionInvertedFromDevice ? 1 : -1
            dx += e.scrollingDeltaX * s; dy += e.scrollingDeltaY
            if abs(dx) > 70 && abs(dx) > abs(dy) * 1.5 {
                tracking = false
                if dx > 0 && !app.drawer { app.setDrawer(true) } else if dx < 0 && app.drawer { app.setDrawer(false) }
            }
        default:
            tracking = false
        }
    }
}

/// 导航按钮的图标：两道横线（上长下短），和网页版一样（Shape 描边，跟随 foregroundStyle）
struct NavGlyph: View {
    private struct Lines: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path()
            let w = r.width, y1 = r.height * 0.36, y2 = r.height * 0.64
            p.move(to: CGPoint(x: w * 0.16, y: y1)); p.addLine(to: CGPoint(x: w * 0.84, y: y1))
            p.move(to: CGPoint(x: w * 0.16, y: y2)); p.addLine(to: CGPoint(x: w * 0.56, y: y2))
            return p
        }
    }
    var body: some View {
        Lines().stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }
}
