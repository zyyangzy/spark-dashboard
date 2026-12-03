import SwiftUI

@main
struct SparkApp: App {
    @State private var store = StatsStore.shared

    var body: some Scene {
        Window("Spark", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 900, minHeight: 600)
                .task { store.start() }
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            SidebarCommands()
            CommandGroup(after: .toolbar) {
                Button("Refresh") { Task { await store.refresh(); NotificationCenter.default.post(name: .sparkReload, object: nil) } }
                    .keyboardShortcut("r")
            }
        }

        MenuBarExtra {
            MenuBarPanel()
                .environment(store)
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

extension Notification.Name {
    static let sparkReload = Notification.Name("sparkReload")
}

// MARK: - 导航

enum Page: String, CaseIterable, Identifiable {
    case overview, models, docker, agents, terminal, network, servers
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .overview: "Overview"
        case .models: "Models"
        case .docker: "Docker"
        case .agents: "Agents"
        case .terminal: "Terminal"
        case .network: "Network"
        case .servers: "Servers"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .models: "cube.transparent"
        case .docker: "shippingbox"
        case .agents: "bubble.left.and.text.bubble.right"
        case .terminal: "apple.terminal"
        case .network: "network"
        case .servers: "server.rack"
        }
    }

    static let machine: [Page] = [.overview, .models, .docker, .network]
    static let work: [Page] = [.agents, .terminal, .servers]
}

struct ContentView: View {
    @Environment(StatsStore.self) private var store
    @SceneStorage("page") private var page: Page = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { page }, set: { if let p = $0 { page = p } })) {
                Section("This Spark") {
                    ForEach(Page.machine) { p in Label(p.title, systemImage: p.symbol).tag(p) }
                }
                Section("Work") {
                    ForEach(Page.work) { p in Label(p.title, systemImage: p.symbol).tag(p) }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
            .safeAreaInset(edge: .bottom) { ConnectionFooter() }
        } detail: {
            detail
        }
        .onAppear {
            // 调试/自动化：open Spark.app --args -startPage models
            if let s = UserDefaults.standard.string(forKey: "startPage"), let p = Page(rawValue: s) { page = p }
        }
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .overview:
            OverviewView(open: { page = $0 })
        case .agents:
            WebPage(path: "/agents", key: "agents")
                .navigationTitle("Agents")
        default:
            WebPage(path: "/#" + page.rawValue, key: "dashboard", tab: page.rawValue)
                .navigationTitle(page.title)
        }
    }
}

/// 侧边栏底部：连接状态（绿点 = 已连接）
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
