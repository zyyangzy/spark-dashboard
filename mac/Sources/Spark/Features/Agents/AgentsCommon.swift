import SwiftUI

// MARK: - Agents 页面在 Mac 和 iPhone 上共用的小视图
//
// 助手图标、对话行、斜杠命令列表、菜单行。Mac 的布局（AgentsRootView / AgentsComposer）和
// iPhone 的布局（ios/Spark/Agents）都用这些，保证两边看起来一样。

/// 助手图标：和网页一样的淡色方块 + 彩色字形（Claude 橙、Codex 靛蓝、opencode 中性、Antigravity 蓝）
struct AgentsEngineIcon: View {
    let engine: Agents.Engine
    var size: CGFloat = 22
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let (fg, bg) = colors
        AgentsEngineGlyph(engine: engine)
            .foregroundStyle(fg)
            .frame(width: size * 0.64, height: size * 0.64)
            .frame(width: size, height: size)
            .background(bg, in: .rect(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityLabel(engine.title)
    }

    private var colors: (Color, Color) {
        let dark = scheme == .dark
        switch engine {
        case .claude: return (dark ? Color(hex: 0xE8916F) : Color(hex: 0xB5532F), Color(hex: dark ? 0xE8916F : 0xD97757).opacity(dark ? 0.16 : 0.14))
        case .codex: return (dark ? Color(hex: 0x9D9BFF) : Color(hex: 0x4A5AE0), Color(hex: dark ? 0x9D9BFF : 0x5E5CE6).opacity(dark ? 0.16 : 0.12))
        case .opencode: return (.primary, Color.primary.opacity(dark ? 0.14 : 0.08))
        case .antigravity: return (Color(hex: 0x4285F4), Color.primary.opacity(dark ? 0.14 : 0.08))   // 四色标志放在中性底上
        }
    }
}

/// 字形（与网页 #g-claude / #g-codex / #g-opencode / #g-antigravity 同一组路径，24×24 坐标）
struct AgentsEngineGlyph: View {
    let engine: Agents.Engine
    var body: some View {
        Canvas { ctx, sz in
            let k = min(sz.width, sz.height) / 24
            let t = CGAffineTransform(scaleX: k, y: k)
            let w = 2.2 * k
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            switch engine {
            case .claude:
                let pts: [(CGFloat, CGFloat)] = [(12, 2.5), (13.6, 8.7), (19.1, 5.4), (15.8, 10.9), (22, 12.5), (15.8, 14.1), (19.1, 19.6), (13.6, 16.3),
                                                 (12, 22.5), (10.4, 16.3), (4.9, 19.6), (8.2, 14.1), (2, 12.5), (8.2, 10.9), (4.9, 5.4), (10.4, 8.7)]
                var p = Path(); p.move(to: pt(pts[0].0, pts[0].1)); pts.dropFirst().forEach { p.addLine(to: pt($0.0, $0.1)) }; p.closeSubpath()
                ctx.fill(p.applying(t), with: .foreground)
            case .codex:
                var p = Path(CGRect(x: 4, y: 5, width: 16, height: 14))
                p.move(to: pt(8, 10)); p.addLine(to: pt(11, 12.2)); p.addLine(to: pt(8, 14.4))
                p.move(to: pt(13, 15)); p.addLine(to: pt(17, 15))
                ctx.stroke(p.applying(t), with: .foreground, style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
            case .opencode:
                var p = Path(roundedRect: CGRect(x: 4.5, y: 3.5, width: 15, height: 17), cornerRadius: 2.5)
                p.move(to: pt(9, 3.5)); p.addLine(to: pt(9, 20.5))
                ctx.stroke(p.applying(t), with: .foreground, style: StrokeStyle(lineWidth: w))
            case .antigravity:
                AgentsEngineGlyph.drawAntigravity(&ctx, size: sz)
            }
        }
        .accessibilityHidden(true)
    }
}

extension AgentsEngineGlyph {
    /// 官方 Antigravity 标志（antigravity.google/favicon.svg）重画：拱形轮廓 + 裁在里面的谷歌四色模糊色块
    /// （上黄、右红、左绿、下蓝），坐标就是官方 SVG 的坐标，取景框 (11.9, 13.2, 88×88)
    static func drawAntigravity(_ ctx: inout GraphicsContext, size sz: CGSize) {
        let k = min(sz.width, sz.height) / 88
        let base = CGAffineTransform(translationX: -11.9, y: -13.2).concatenating(CGAffineTransform(scaleX: k, y: k))
        func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        var arch = Path()
        arch.move(to: P(89.6992, 93.695))
        arch.addCurve(to: P(94.9492, 88.445), control1: P(94.3659, 97.195), control2: P(101.366, 94.8617))
        arch.addCurve(to: P(55.8659, 18.445), control1: P(75.6992, 69.7783), control2: P(79.7825, 18.445))
        arch.addCurve(to: P(16.7825, 88.445), control1: P(31.9492, 18.445), control2: P(36.0325, 69.7783))
        arch.addCurve(to: P(22.0325, 93.695), control1: P(9.78251, 95.445), control2: P(17.3658, 97.195))
        arch.addCurve(to: P(55.8659, 59.8617), control1: P(40.1159, 81.445), control2: P(38.9492, 59.8617))
        arch.addCurve(to: P(89.6992, 93.695), control1: P(72.7825, 59.8617), control2: P(71.6159, 81.445))
        arch.closeSubpath()
        let shape = arch.applying(base)
        // (中心 x, y, 半径 rx, ry, 旋转角, 模糊, 颜色)，按官方的叠放顺序
        let blobs: [(CGFloat, CGFloat, CGFloat, CGFloat, Double, CGFloat, UInt32)] = [
            (37, 4, 22.8, 26.8, 96.5, 3.9, 0xFFE432),
            (96.5, 35.1, 29.5, 30.1, 76.9, 18.8, 0xFC413D),
            (9.0, 41.7, 30.8, 39.9, 74.1, 16, 0x00B95C),
            (11.2, 42.9, 30.2, 33.3, 45.6, 16, 0x00B95C),
            (75.8, 104.8, 29.0, 27.9, 76.9, 15.2, 0x3186FF),
            (55.2, 1.0, 33.6, 35.4, 114.2, 13.8, 0xFBBC04),
            (52, 100, 48, 38, -20, 12.3, 0x3186FF),
            (94.2, 58.9, 21, 11.5, 40.6, 11, 0x749BFF),
            (92.6, 23.8, 44.2, 27.5, 34.1, 9.3, 0xFC413D),
            (23.5, 29.6, 23.7, 13.8, 112.5, 11.5, 0xFFEE48),
        ]
        ctx.drawLayer { layer in
            layer.clip(to: shape)
            layer.fill(shape, with: .color(Color(hex: 0x3186FF)))
            for b in blobs {
                layer.drawLayer { l in
                    l.addFilter(.blur(radius: b.5 * k))
                    let e = Path(ellipseIn: CGRect(x: -b.2, y: -b.3, width: b.2 * 2, height: b.3 * 2))
                        .applying(CGAffineTransform(rotationAngle: b.4 * .pi / 180))
                        .applying(CGAffineTransform(translationX: b.0, y: b.1))
                        .applying(base)
                    l.fill(e, with: .color(Color(hex: b.6)))
                }
            }
        }
    }
}

/// 工具栏里的助手切换（和网页一样）：四个助手名字长，只有选中的那一项展开名字；滑块和名字的展开都有动画。
/// 本机才有的助手（opencode）在远程机器上变灰。⌥⌘1–⌥⌘4 和菜单命令不变。
struct AgentsEngineSwitcher: View {
    let current: Agents.Engine
    let target: String
    let select: (Agents.Engine) -> Void

    var body: some View {
        GlassSwitcher(items: Agents.Engine.allCases.map { e in
            let ok = e.available(on: target)
            return GlassSwitchItem(id: e, title: e.title, enabled: ok,
                                   help: ok ? e.title : "\(e.title) — \(String(localized: "this Spark only"))",
                                   icon: AnyView(AgentsEngineIcon(engine: e, size: 24)))
        }, selected: current, allTitles: false, select: select)
    }
}

/// 一行一个对话：标题 · 时间（在 Spark 里活着时加状态点）
struct AgentsChatRow: View {
    static let dotSlot: CGFloat = 8
    let chat: Agents.Chat
    /// 行首显示助手图标（共享项目 / 有合并结果的项目；同一话题的几个助手叠在一起）
    var icons = false
    @State private var store = AgentsStore.shared

    var body: some View {
        let status = chat.sid.flatMap { store.convs[$0]?.s.status } ?? chat.status ?? ""
        let title = chat.sid.flatMap { store.convs[$0]?.s.title.nonEmpty } ?? chat.displayTitle
        HStack(spacing: 6) {
            if icons { AgentsEngineStack(engines: Agents.engineList(chat), size: 15) }
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Text(AgentsFmt.agoShort(chat.mtime)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            // 状态点永远占一格（没有点也留位置），所有时间、项目的数字都对齐在同一条右边线上
            ZStack {
                if chat.active {
                    StatusDot(state: Agents.dotState(status))
                        .accessibilityLabel(Agents.statusTitle(status))
                }
            }
            .frame(width: Self.dotSlot)
        }
        .contentShape(.rect)
        .help([title, [AgentsFmt.tilde(chat.cwd, home: store.home), AgentsFmt.ago(chat.mtime), chat.active ? Agents.statusTitle(status) : ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")].joined(separator: "\n"))
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

extension View {
    /// 输入栏底部的小菜单按钮（无边框，像 Xcode 编码助手的选项）
    func agentsBarMenu() -> some View {
        self
            // 和网页一样：图标 + 文字 + 小箭头，没有底框；字号 14（网页这一排是 15px）
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.visible)
            .controlSize(.large)
            .font(.system(size: 14))
            .padding(.horizontal, 6)
            .fixedSize()
    }
}

struct AgentsCommandPopup: View {
    let items: [Agents.SlashCommand]
    let selected: Int
    let onPick: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if items.first?.chat != nil || items.first?.tag == "none" {
                        Text("Continue a chat — type to search").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, x in
                        Button { onPick(i) } label: {
                            HStack(spacing: 8) {
                                if x.tag == "none" {
                                    Text(x.detail).font(.callout).foregroundStyle(.secondary)
                                    Spacer(minLength: 8)
                                } else if let c = x.chat {
                                    // /resume：助手图标 + 标题 + 项目 + 时间
                                    AgentsEngineIcon(engine: c.engine, size: 16)
                                    Text(x.detail).font(.callout.weight(.medium)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    #if os(macOS)
                                    Text(x.arg).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 220, alignment: .trailing)
                                    #endif
                                    Text(AgentsFmt.agoShort(c.mtime)).font(.caption2.weight(.medium)).foregroundStyle(.tertiary).monospacedDigit()
                                } else if x.tag == "@" {
                                    // @ 引用文件：图标 + 文件名 + 相对路径
                                    Image(systemName: x.name.isEmpty ? "hourglass" : x.name.hasSuffix("/") ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 16)
                                    Text(x.detail).font(.callout.weight(.medium)).lineLimit(1)
                                    Text(x.name).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                                    Spacer(minLength: 8)
                                } else {
                                    Text("/" + x.name).font(.callout.weight(.medium).monospaced())
                                    if !x.arg.isEmpty { Text(x.arg).font(.caption.monospaced()).foregroundStyle(.secondary) }
                                    Text(x.detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(x.tag).font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(i == selected ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selected) { proxy.scrollTo(selected, anchor: nil) }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.pop))
    }
}

/// 菜单项：标题 + 说明（macOS 菜单把第二段文字显示为副标题）
struct AgentsMenuRow: View {
    let title: String
    var subtitle = ""
    var symbol: String?
    var body: some View {
        if let symbol {
            Label {
                Text(title)
                if !subtitle.isEmpty { Text(subtitle) }
            } icon: { Image(systemName: symbol) }
        } else {
            Text(title)
            if !subtitle.isEmpty { Text(subtitle) }
        }
    }
}

/// 叠在一起的助手图标（共享话题里接力的几个助手，起点在前、后加入的叠在上面）
struct AgentsEngineStack: View {
    let engines: [Agents.Engine]
    var size: CGFloat = 16
    var body: some View {
        HStack(spacing: -size * 0.4) {
            ForEach(Array(engines.enumerated()), id: \.offset) { i, e in
                AgentsEngineIcon(engine: e, size: size)
                    .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).strokeBorder(.background, lineWidth: engines.count > 1 ? 1 : 0))
                    .zIndex(Double(i))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(engines.map(\.title).joined(separator: " + "))
        .help(engines.map(\.title).joined(separator: " + "))
    }
}

extension Agents {
    /// 行首的助手图标：同一话题的多个助手叠在一起（起点在前）
    static func engineList(_ c: Chat) -> [Engine] { c.engines.isEmpty ? [c.engine] : c.engines }
}
