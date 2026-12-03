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
        SidebarCommands()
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

struct ContentView: View {
    @Environment(StatsStore.self) private var store
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: Binding(get: { app.page }, set: { if let p = $0 { app.page = p } })) {
                Section("This Spark") {
                    ForEach(Page.machine) { p in row(p) }
                }
                Section("Work") {
                    ForEach(Page.work) { p in row(p) }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
            .safeAreaInset(edge: .bottom) { ConnectionFooter() }
        } detail: {
            detail
        }
        .onAppear {
            // 自动化/调试：open Spark.app --args -startPage models
            if let s = UserDefaults.standard.string(forKey: "startPage"), let p = Page(rawValue: s) { app.page = p }
        }
    }

    private func row(_ p: Page) -> some View {
        Label(p.title, systemImage: p.symbol)
            .badge(alertBadge(p))
            .tag(p)
    }

    /// Ollama / Docker 服务异常时在侧边栏显示提示（和网页版一样）
    private func alertBadge(_ p: Page) -> Text? {
        guard let svc = store.stats?.services?.first(where: { $0.tab == p.rawValue }), svc.ok == false else { return nil }
        return Text("!").foregroundStyle(.red)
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
