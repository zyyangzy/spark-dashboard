import SwiftUI
import AppKit

// MARK: - Agents 页面布局（和网页 1:1）
//
//   ┌ 侧栏玻璃 ┐ ┌──────────── 对话玻璃 ────────────┐ ┌ 面板玻璃 ┐
//   │ 新对话   │ │ ☰ ▯ 标题      [引擎切换]       ▮ │ │ 计划 ✎ ⫶ ⚙ ✕│
//   │ 机器     │ │                                   │ │          │
//   │ 搜索     │ │            对话 / 新对话           │ │          │
//   │ 项目 …   │ │                                   │ │          │
//   └──────────┘ └───────────────────────────────────┘ └──────────┘
//
// 这一页不用窗口工具栏：顶栏在对话玻璃里面（和网页 .top 一样），红绿灯落在侧栏玻璃的左上角。
// 右侧面板（计划 / 改动 / 任务 / 会话信息）取代以前工具栏上的 Jobs、ⓘ 弹出框。

enum AgentsPanelTab: String, CaseIterable, Identifiable {
    case plan, changes, files, jobs, info
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .plan: "Plan"
        case .changes: "Changes"
        case .files: "Files"
        case .jobs: "Jobs"
        case .info: "Info"
        }
    }
    @ViewBuilder var icon: some View {
        switch self {
        case .plan: Image(systemName: "list.bullet")
        case .changes: Image(systemName: "pencil")
        case .files: Image(systemName: "folder")
        case .jobs: JobsGlyph().frame(width: 16, height: 16)
        case .info: Image(systemName: "cpu")
        }
    }
}

/// 顶栏的圆形图标按钮（网页 .top .ibtn：30pt 圆、各自一颗玻璃、细线图标）
struct AgentsRoundButton<Icon: View>: View {
    let help: LocalizedStringKey
    var on = false
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Button(action: action) {
            icon()
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(on ? .primary : .secondary)
                .frame(width: 34, height: 34)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

// MARK: 顶栏

struct AgentsHeader: View {
    @Environment(AppState.self) private var app
    @State private var store = AgentsStore.shared
    @State private var jobs = AgentsJobs.shared
    @Binding var panelOpen: Bool
    /// 侧栏收起时让出红绿灯的位置
    let leadingInset: CGFloat
    let title: String

    var body: some View {
        // 左右两组各占一半剩余宽度（等宽），切换器永远在正中；标题太长就在左半边里截断，不会压到切换器上
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                AgentsRoundButton(help: app.drawer ? "Hide Navigation" : "Show Navigation") { app.setDrawer(!app.drawer) } icon: { NavGlyph() }
                    .clickTestFrame("nav")
                AgentsRoundButton(help: store.showList ? "Hide Sidebar" : "Show Sidebar") {
                    withAnimation(.smooth(duration: 0.25)) { store.showList.toggle() }
                } icon: { Image(systemName: "sidebar.left") }
                    .clickTestFrame("side")
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.leading, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            AgentsEngineSwitcher(current: store.conv?.s.engine ?? store.engine, target: store.conv?.s.target ?? store.target) { store.setEngine($0) }
                .layoutPriority(1)
            HStack(spacing: 10) {
                if let c = store.conv, c.s.isBusy {
                    StatusLabel(text: Agents.statusTitle(c.s.status), state: .busy)
                        .font(.callout)
                }
                AgentsRoundButton(help: panelOpen ? "Hide Panel" : "Show Panel", on: panelOpen) {
                    withAnimation(.smooth(duration: 0.25)) { panelOpen.toggle() }
                } icon: { Image(systemName: "sidebar.right") }
                    .clickTestFrame("panel")
                    .overlay(alignment: .topTrailing) {
                        // 有正在跑的任务、面板又关着：右上角一个小点（网页 #panel-btn.has-dot）
                        if !panelOpen && jobs.liveCount(store.conv) > 0 {
                            Circle().fill(Color.accentColor).frame(width: 7, height: 7).offset(x: -3, y: 3)
                        }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.leading, 12 + leadingInset)
        .padding(.trailing, 12)
        .frame(height: 58)
        .background { Color.clear.contentShape(.rect).gesture(WindowDragGesture()) }
    }
}

// MARK: 右侧面板

struct AgentsSidePanel: View {
    @Binding var tab: AgentsPanelTab
    let close: () -> Void
    @State private var store = AgentsStore.shared
    @State private var jobs = AgentsJobs.shared
    @Namespace private var ns

    var body: some View {
        let _ = store.conv?.version
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(AgentsPanelTab.allCases) { t in tabButton(t) }
                Spacer(minLength: 4)
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .regular)).foregroundStyle(.secondary)
                        .frame(width: 30, height: 30).contentShape(.circle)
                }
                .buttonStyle(.plain)
                .clickTestFrame("panelx")
                .help("Hide Panel")
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)       // 标签中线和对话区顶栏按钮的中线对齐（离窗口顶都是 37pt）
            .padding(.bottom, 10)
            Divider().opacity(0.5)
            if tab == .files {
                AgentsFilesView()
            } else {
                ScrollView {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }
                .scrollIndicators(.automatic)
            }
        }
        .task { await jobs.load() }
        .onAppear { AgentsClickTest.shownTab = tab.rawValue }
        .onChange(of: tab) { AgentsClickTest.shownTab = tab.rawValue }
    }

    private func tabButton(_ t: AgentsPanelTab) -> some View {
        let on = tab == t
        return Button {
            withAnimation(.smooth(duration: 0.2)) { tab = t }
        } label: {
            HStack(spacing: 6) {
                t.icon
                if on { Text(t.title).fontWeight(.semibold) }
                if let n = count(t), n > 0 {
                    Text("\(n)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).background(.fill.tertiary, in: .capsule)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(on ? .primary : .secondary)
            .padding(.horizontal, on ? 12 : 9)
            .frame(height: 30)
            .background {
                if on { Capsule().fill(.background.opacity(0.9)).shadow(color: .black.opacity(0.08), radius: 2, y: 1).matchedGeometryEffect(id: "tab", in: ns) }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .clickTestFrame("tab-" + t.rawValue)
        .help(t.title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func count(_ t: AgentsPanelTab) -> Int? {
        guard let c = store.conv else { return nil }
        switch t {
        case .changes: return Agents.changedFiles(c).count
        case .jobs: return jobs.liveCount(c)
        default: return nil
        }
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .plan:
            if let c = store.conv, let plan = Agents.planSteps(c) {
                let done = plan.steps.filter(\.done).count
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("\(done) of \(plan.steps.count) done").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        AgentsRing(fraction: Double(done) / Double(max(plan.steps.count, 1)), tint: done == plan.steps.count ? .green : .accentColor, size: 14, line: 2)
                    }
                    if let n = plan.note, !n.isEmpty { Text(n).font(.callout).foregroundStyle(.secondary) }
                    AgentsTodoList(todos: plan.steps)
                }
            } else {
                note("No plan yet. When the agent breaks work into steps, they show up here.")
            }
        case .changes:
            let files = store.conv.map(Agents.changedFiles) ?? []
            if files.isEmpty {
                note("No file changes in this session yet.")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(files.count == 1 ? "1 file changed" : "\(files.count) files changed").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Review") { store.sheet = .review }.controlSize(.small)
                    }
                    ForEach(Array(files.enumerated()), id: \.offset) { _, f in
                        AgentsFileDisclosure(path: f.path, rows: f.rows, initiallyOpen: false)
                    }
                }
            }
        case .files: EmptyView()   // 自己滚动，见上面
        case .jobs:
            AgentsJobsPopover(embedded: true).padding(.horizontal, -16).padding(.top, -14)
        case .info:
            if let c = store.conv {
                AgentsInfoPopover(conv: c, embedded: true).padding(-16)
            } else {
                note("Open a chat to see its session details.")
            }
        }
    }

    private func note(_ s: LocalizedStringKey) -> some View {
        Text(s).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: 窗口：这一页收起工具栏，只留红绿灯

/// SwiftUI 的 .toolbar(.hidden) 会连红绿灯一起藏掉；这里只把标题栏设成透明、不显示标题，工具栏里只有一个看不见的占位
/// （见 ContentView），红绿灯落在侧栏玻璃左上角，内容一直铺到窗口顶。顶栏按钮虽然在标题栏高度内，点击仍然落到内容上。
struct AgentsWindowChrome: NSViewRepresentable {
    /// 窗口标题一变 SwiftUI 会把标题重新显示出来，所以把标题传进来：每次变都再藏一次
    let title: String
    func makeNSView(context: Context) -> NSView { ChromeView() }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { (v as? ChromeView)?.reapply() }
    }

    final class ChromeView: NSView {
        private weak var win: NSWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let w = window {
                win = w
                apply(w, agents: true)
                // SwiftUI 之后可能再改一次工具栏，下一轮再设一遍
                DispatchQueue.main.async { [weak self] in if let w = self?.window { self?.apply(w, agents: true) } }
            } else if let w = win {
                apply(w, agents: false)
                // 别的页面的工具栏按钮可能复用同一个 viewer：离开时（以及下一轮）都恢复显示
                DispatchQueue.main.async { [weak self] in self?.apply(w, agents: false) }
            }
        }
        func reapply() { if let w = window { apply(w, agents: true) } }
        private func apply(_ w: NSWindow, agents: Bool) {
            w.styleMask.insert(.fullSizeContentView)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = agents ? .hidden : .visible
            // 工具栏留着（空的、透明的）：红绿灯垂直居中在 52pt 高的标题栏里，正好落进侧栏玻璃的左上角
            w.toolbar?.isVisible = true
            // 占位工具栏项本身不可见，但它的 NSToolbarItemViewer 会吞掉落在它上面的点击（侧栏收起时导航按钮正好在那）——藏掉它，
            // 标题栏高度不变（工具栏里仍有这一项）
            if let tb = w.contentView?.superview { setItemViewersHidden(tb, agents) }
        }
        private func setItemViewersHidden(_ v: NSView, _ hidden: Bool) {
            if String(describing: type(of: v)).contains("ToolbarItemViewer") { v.isHidden = hidden; return }
            v.subviews.forEach { setItemViewersHidden($0, hidden) }
        }
    }
}
