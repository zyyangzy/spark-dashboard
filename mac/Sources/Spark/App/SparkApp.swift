import SwiftUI

@main
struct SparkApp: App {
    @State private var store = StatsStore.shared
    @State private var app = AppState.shared

    var body: some Scene {
        Window("Spark", id: "main") {
            ContentView()
                .environment(store)
                .environment(app)
                .frame(minWidth: 960, minHeight: 620)
                .toastOverlay()
                .task { store.start() }
        }
        .defaultSize(width: 1320, height: 860)
        .commands { SparkCommands(app: app) }

        MenuBarExtra {
            MenuBarPanel()
                .environment(store)
                .environment(app)
                .task { store.start() }
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(store)
        }
    }
}

// MARK: - 菜单栏命令（工具栏里的操作都要在这里有对应项）

struct SparkCommands: Commands {
    let app: AppState
    @FocusedValue(\.pageCommands) private var pageCommands
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button(app.drawer ? "Hide Navigation" : "Show Navigation") { app.setDrawer(!app.drawer) }
                .keyboardShortcut("s", modifiers: [.control, .command])
        }
        InspectorCommands()
        ToolbarCommands()

        CommandGroup(replacing: .newItem) {
            Button("New Chat") {
                openWindow(id: "main")
                app.newChat()
            }
            .keyboardShortcut("n")
        }

        CommandGroup(before: .sidebar) {
            Button("Refresh") { app.refreshRequest += 1; Task { await StatsStore.shared.refresh() } }
                .keyboardShortcut("r")
            Divider()
        }

        CommandMenu("Go") {
            ForEach(Page.allCases) { p in
                Button(p.title) {
                    openWindow(id: "main")
                    app.page = p
                    app.setDrawer(false)
                }
                .keyboardShortcut(p.shortcut)
            }
        }

        CommandMenu(pageCommands?.menu ?? "Actions") {
            if let items = pageCommands?.items, !items.isEmpty {
                ForEach(items) { c in
                    if c.divider {
                        Divider()
                    } else if let k = c.key {
                        Button(c.title, action: c.action).keyboardShortcut(k, modifiers: c.modifiers).disabled(c.disabled)
                    } else {
                        Button(c.title, action: c.action).disabled(c.disabled)
                    }
                }
            } else {
                Button("No Actions") {}.disabled(true)
            }
        }
    }
}

// MARK: - 主窗口
//
// 没有常驻的侧边栏：内容占满窗口（居中），导航是一个默认收起的抽屉（App/Drawer.swift）。
// 背景是整窗的环境渐变（MeshGradient），内容卡片是放在上面的平面玻璃。

struct ContentView: View {
    @Environment(StatsStore.self) private var store
    @Environment(AppState.self) private var app

    var body: some View {
        NavigationStack {
            detail
                .toolbar {
                    // Agents 页的导航按钮在它自己的顶栏里（和网页一样），窗口工具栏留空
                    if app.page == .agents {
                        // 占位：让窗口保留 52pt 高的标题栏，红绿灯垂直居中、落进侧栏玻璃的左上角
                        ToolbarItem(placement: .navigation) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
                            .sharedBackgroundVisibility(.hidden)
                    } else {
                    ToolbarItem(placement: .navigation) {
                        Button { app.setDrawer(!app.drawer) } label: {
                            Label { Text("Navigation") } icon: { NavGlyph() }
                        }
                        .help("Show Navigation (⌃⌘S)")
                        .accessibilityLabel(Text(app.drawer ? "Hide Navigation" : "Show Navigation"))
                    }
                    }
                }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)   // 标题栏透明：背景一直延伸到顶部，没有一条硬边
        .background { AmbientBackground() }
        .buttonBorderShape(.capsule)                // 所有带边框的按钮都是胶囊（统一圆角规则）
        .overlay {
            // 整个抽屉（含压暗层）铺满到标题栏：否则顶部 52pt 里的点击会穿过压暗层、点到下面的顶栏按钮
            if app.drawer { NavDrawer().ignoresSafeArea().zIndex(10) }
        }
        .onAppear {
            DrawerSwipe.shared.install()
            // 自动化/调试：open Spark.app --args -startPage models
            if let s = UserDefaults.standard.string(forKey: "startPage"), let p = Page(rawValue: s) { app.page = p }
            if UserDefaults.standard.bool(forKey: "openDrawer") { app.setDrawer(true) }
        }
    }

    @ViewBuilder private var detail: some View {
        switch app.page {
        case .overview: OverviewView()
        case .agents: AgentsRootView()
        case .models: ModelsRootView()
        case .docker: DockerRootView()
        case .network, .terminal, .servers:
            WebPage(path: "/#" + app.page.rawValue, key: "dashboard", tab: app.page.rawValue)
                .navigationTitle(app.page.title)
        }
    }
}

/// 侧边栏底部：连接状态
struct ConnectionFooter: View {
    @Environment(StatsStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(store.error == nil && store.stats != nil ? Color.green : Color.red)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(store.stats?.hostname ?? "Spark").font(.callout.weight(.medium))
                Text(store.error ?? (store.stats != nil ? String(localized: "Connected") : String(localized: "Connecting…")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}
