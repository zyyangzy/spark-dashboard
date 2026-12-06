import SwiftUI
import AppKit

// MARK: - 调试：-agentsClickTest YES 时，在本窗口里按顺序合成点击（只发给本应用自己的事件队列，不动全局鼠标），
// 每次点击后记录状态到 /tmp/agents-clicktest.txt。用来复现"顶栏按钮点几次就没反应"。

@MainActor
enum AgentsClickTest {
    static var frames: [String: CGRect] = [:]
    static var shownTab = "-"
    static var actions: [String] = []

    static var ran = false
    static func run() {
        guard UserDefaults.standard.bool(forKey: "agentsClickTest"), !ran else { return }
        ran = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 600 }) else { return }
            w.makeKeyAndOrderFront(nil)
            var log = ""
            let store = AgentsStore.shared, app = AppState.shared
            @MainActor func state() -> String { "drawer=\(app.drawer) list=\(store.showList) archive=\(store.showArchive) panel=\(UserDefaults.standard.bool(forKey: "agents.panelOpen")) tab=\(UserDefaults.standard.string(forKey: "agents.panelTab") ?? "-")/shown=\(shownTab) engine=\(store.engine.rawValue)" }
            @MainActor func click(_ name: String) async {
                let r: CGRect
                if let f = frames[name] { r = f } else if name == "scrim" { r = CGRect(x: w.frame.width - 200, y: 500, width: 1, height: 1) } else if name == "scrim2" { r = CGRect(x: 700, y: 600, width: 1, height: 1) } else if name == "scrim3" { r = CGRect(x: 700, y: 30, width: 1, height: 1) } else { log += "no frame \(name)\n"; return }
                let p = NSPoint(x: r.midX, y: (w.contentView?.bounds.height ?? w.frame.height) - r.midY)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        NSApp.postEvent(e, atStart: false)
                    }
                    try? await Task.sleep(for: .milliseconds(60))
                }
                try? await Task.sleep(for: .milliseconds(900))
                let hit = w.contentView?.superview?.hitTest(p).map { String(describing: type(of: $0)).prefix(40) } ?? "nil"
                log += "click \(name) @\(Int(r.midX)),\(Int(r.midY)) hit=\(hit) -> \(state())\n"
                try? log.write(toFile: "/tmp/agents-clicktest.part", atomically: true, encoding: .utf8)
            }
            log += "start \(state())\n"
            func walk(_ v: NSView) {
                let n = String(describing: type(of: v))
                if n.contains("ToolbarItemViewer") || n.contains("TitlebarContainer") || n.contains("ToolbarView") {
                    let r = v.convert(v.bounds, to: nil)
                    log += "\(n) x=\(Int(r.minX))..\(Int(r.maxX)) yFromTop=\(Int((w.contentView?.bounds.height ?? 0) - r.maxY))..\(Int((w.contentView?.bounds.height ?? 0) - r.minY))\n"
                }
                v.subviews.forEach(walk)
            }
            if let root = w.contentView?.superview { walk(root) }
            for n in ["tab-plan", "tab-info", "tab-changes", "panelx", "panel", "tab-plan", "nav", "scrim3", "nav", "side", "nav", "scrim", "nav", "scrim2", "nav", "scrim3", "nav", "scrim", "side", "nav", "scrim", "nav", "scrim2", "side", "side", "nav", "nav", "panel", "panel"] { await click(n) }
            store.openArchive()
            try? await Task.sleep(for: .seconds(1.5))
            log += "archive \(state())\n"
            for n in ["side", "side", "nav", "scrim", "panel", "panel", "side", "nav", "scrim"] { await click(n) }
            // 面板标签、关闭、助手切换、新对话、归档
            for n in ["tab-plan", "tab-changes", "tab-jobs", "tab-info", "tab-plan", "panelx", "panel",
                      "sw-Codex", "sw-Claude Code", "sw-Antigravity", "sw-opencode", "sw-Claude Code",
                      "archive", "newchat", "archive", "side", "side", "newchat", "nav", "scrim", "tab-jobs", "sw-Codex"] { await click(n) }
            // 离开再回来
            app.page = .overview
            try? await Task.sleep(for: .seconds(1.5))
            var hiddenViewers = 0
            func count(_ v: NSView) { if String(describing: type(of: v)).contains("ToolbarItemViewer") && v.isHidden { hiddenViewers += 1 }; v.subviews.forEach(count) }
            if let root = w.contentView?.superview { count(root) }
            log += "overview hiddenViewers=\(hiddenViewers)\n"
            app.page = .agents
            try? await Task.sleep(for: .seconds(1.5))
            for n in ["side", "nav", "scrim", "side", "nav", "scrim"] { await click(n) }
            try? log.write(toFile: "/tmp/agents-clicktest.txt", atomically: true, encoding: .utf8)
        }
    }
}

extension View {
    /// 记录这个控件在窗口里的位置（调试点击测试用）
    func clickTestFrame(_ name: String) -> some View {
        background(GeometryReader { g in
            Color.clear
                .onAppear { AgentsClickTest.frames[name] = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { AgentsClickTest.frames[name] = g.frame(in: .global) }
        })
    }
}
