import SwiftUI

// MARK: - 导航（全局：菜单栏、菜单栏图标、快捷键都能切页面）

enum Page: String, CaseIterable, Identifiable {
    case overview, models, docker, network, agents, terminal, servers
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

    /// ⌘1…⌘7
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String((Page.allCases.firstIndex(of: self) ?? 0) + 1))) }

    static let machine: [Page] = [.overview, .models, .docker, .network]
    static let work: [Page] = [.agents, .terminal, .servers]
}

@MainActor @Observable
final class AppState {
    static let shared = AppState()
    var page: Page = .overview
    /// 每次 +1 表示"请开一个新对话"（菜单 File › New Chat、菜单栏图标）。Agents 页面观察它。
    var newChatRequest = 0
    /// 每次 +1 表示"刷新当前页面"（⌘R）。各页面观察它。
    var refreshRequest = 0
    /// 抽屉式导航是否打开（所有页面默认收起）
    var drawer = false

    func setDrawer(_ open: Bool) {
        guard drawer != open else { return }
        withAnimation(.smooth(duration: 0.45)) { drawer = open }
    }

    func newChat() {
        page = .agents
        newChatRequest += 1
    }
}

// MARK: - 页面向菜单栏注册自己的命令
//
// 用法（在页面根视图上）：
//   .focusedSceneValue(\.pageCommands, PageCommands(menu: "Docker", items: [
//       .init("Run Container…", key: "n", modifiers: [.command, .shift]) { showRun = true },
//       .init("Pull Image…") { ... },
//   ]))
// 菜单栏里会出现一个以 menu 为标题的 "Actions" 菜单，内容随当前页面变化。

struct PageCommand: Identifiable {
    let id = UUID()
    let title: String
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    var disabled = false
    var divider = false
    let action: () -> Void

    init(_ title: String, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.key = key
        self.modifiers = modifiers
        self.disabled = disabled
        self.action = action
    }

    static var divider: PageCommand {
        var c = PageCommand("", action: {})
        c.divider = true
        return c
    }
}

struct PageCommands {
    let menu: String
    let items: [PageCommand]
}

struct PageCommandsKey: FocusedValueKey {
    typealias Value = PageCommands
}

extension FocusedValues {
    var pageCommands: PageCommands? {
        get { self[PageCommandsKey.self] }
        set { self[PageCommandsKey.self] = newValue }
    }
}
