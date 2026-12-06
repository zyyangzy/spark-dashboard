import SwiftUI

// MARK: - Spark for iPhone（优先适配 iPhone Duo）
//
// 设计规则（Apple HIG › Designing for iPhone Duo）：
// • 导航用系统 TabView、工具栏用系统 .toolbar —— 外屏和内屏横放时系统自动把标签栏 / 工具栏放到右侧竖排，
//   内屏竖放时回到底部 / 顶部。我们不手动摆放栏的位置。
// • 布局只看尺寸类别（horizontalSizeClass），不看机型：外屏 compact = 单栏精简版；内屏 regular = 多一层层级（列表 + 详情、两列卡片）。
// • 工具栏按钮都给 Label（标题 + 图标），系统在竖排、溢出菜单里自己选择显示方式。
// • 视觉和网页 / Mac 版一致：环境渐变背景 + 平面玻璃卡片 + 系统 Liquid Glass 的栏和按钮 + 三态状态点。

@main
struct SparkPhoneApp: App {
    @State private var stats = StatsStore.shared
    @State private var app = AppState.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environment(stats)
                .environment(app)
                .modifier(ToastOverlay())
                .task { stats.start() }
        }
        // 后台不轮询（省电、省流量）；回到前台立即刷新
        .onChange(of: phase) { _, p in
            switch p {
            case .active:
                stats.start()
                AgentsStore.shared.resumePolling()
            case .background:
                stats.stop()
                AgentsStore.shared.paused = true
            default: break
            }
        }
    }
}

enum PhoneTab: String, Hashable, CaseIterable {
    case overview, agents, models, docker, more
}

/// 当前标签（页面之间跳转用，比如概览里"运行中的容器"跳到 Docker）
@MainActor @Observable
final class PhoneNav {
    static let shared = PhoneNav()
    var tab: PhoneTab = PhoneTab(rawValue: UserDefaults.standard.string(forKey: "phoneTab") ?? "") ?? .overview {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "phoneTab") }
    }
}

struct PhoneRoot: View {
    @Environment(StatsStore.self) private var store
    @State private var nav = PhoneNav.shared
    @AppStorage("sparkURL") private var sparkURL = ""
    @State private var showSetup = false

    var body: some View {
        @Bindable var nav = nav
        TabView(selection: $nav.tab) {
            Tab("Overview", systemImage: "gauge.with.dots.needle.33percent", value: .overview) {
                NavigationStack { PhoneOverview() }
            }
            .badge(alertCount > 0 ? Text("\(alertCount)") : nil)
            Tab("Agents", systemImage: "bubble.left.and.text.bubble.right", value: .agents) {
                PhoneAgents()   // 自己管导航（外屏 NavigationStack / 内屏 NavigationSplitView），不能再套一层
            }
            Tab("Models", systemImage: "cube.transparent", value: .models) {
                PhoneModels()
            }
            Tab("Docker", systemImage: "shippingbox", value: .docker) {
                PhoneDocker()
            }
            // 不用 ⋯ 图标：那是工具栏溢出菜单的
            Tab("System", systemImage: "wrench.and.screwdriver", value: .more) {
                NavigationStack { PhoneMore() }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .onAppear {
            // 第一次打开（没填 Spark 地址）：直接弹出连接设置
            if sparkURL.isEmpty && UserDefaults.standard.string(forKey: "sparkURL") == nil { showSetup = true }
            if let t = UserDefaults.standard.string(forKey: "startTab"), let p = PhoneTab(rawValue: t) { nav.tab = p }   // 调试 / 截图
        }
        .sheet(isPresented: $showSetup) { NavigationStack { PhoneSettings(firstRun: true) } }
    }

    /// 服务异常（Ollama / Docker 等）的数量：标在 Overview 标签上
    private var alertCount: Int { store.stats?.services?.filter { $0.ok == false && $0.installed != false && $0.tab != nil }.count ?? 0 }
}

// MARK: - 页面背景：和 Mac / 网页同一套环境渐变

struct PageBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)   // 内容滚到导航栏 / 标签栏下面时模糊渐隐，不出现硬边（内屏默认是硬边）
            .background { AmbientBackground() }
    }
}

extension View {
    func pageBackground() -> some View { modifier(PageBackground()) }
}

/// 页面内容的水平边距和最大宽度：外屏贴合安全区，内屏横放时居中（不铺满超宽一行）
struct PageContent: ViewModifier {
    @Environment(\.horizontalSizeClass) private var size
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, size == .regular ? 20 : 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
    }
}

extension View {
    func pageContent() -> some View { modifier(PageContent()) }
}

/// 连接不上 Spark 时各页面共用的空状态
struct PhoneOffline: View {
    @Environment(StatsStore.self) private var store
    var body: some View {
        ContentUnavailableView {
            Label(store.error == nil ? "Connecting to Spark…" : "Can't Reach Spark", systemImage: "bolt.horizontal.circle")
        } description: {
            Text(store.error ?? SparkAPI.baseURL.host() ?? "")
        } actions: {
            NavigationLink("Connection Settings") { PhoneSettings() }
                .buttonStyle(.glass)
        }
        .frame(maxWidth: .infinity, minHeight: 420)
    }
}
