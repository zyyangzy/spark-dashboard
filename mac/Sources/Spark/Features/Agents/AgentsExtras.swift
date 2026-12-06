import SwiftUI

// MARK: - Quick Question / Side Notes / Jobs 挂到 Agents 页面上的接口
//
// 共享文件（AgentsStore / AgentsRootView）里只各加一两行，逻辑都在这里和各自的文件里。

enum AgentsExtras {
    /// SSE 的 hello：记下从哪个序号开始算"实时"
    @MainActor static func hello(_ sid: String, _ n: Int) { AgentsJobs.shared.hello(sid, n) }

    /// 每个事件进对话之前：返回 true = 已处理（spark_btw 进旁问卡片，不进对话正文）
    @MainActor static func willApply(_ c: Agents.Conversation, _ e: AgentsJSON) -> Bool {
        let live = AgentsJobs.shared.isLive(c, e)
        if e["type"].str == "spark_btw" {
            AgentsSideNotes.shared.btw(c, e, live: live)
            return true
        }
        return false
    }

    /// 每个事件进对话之后：检测新结束的后台命令
    @MainActor static func didApply(_ c: Agents.Conversation) { AgentsJobs.shared.scan(c) }

    /// 本地命令的结果（/status /cost /help …）放进旁问卡片
    @MainActor static func note(_ c: Agents.Conversation, _ head: String, _ text: String) { AgentsSideNotes.shared.note(c, head, text) }

    /// Chat 菜单里的命令（工具栏 Jobs 按钮、项目菜单 Quick Question… 都有对应项）
    @MainActor static func commands(_ store: AgentsStore) -> [PageCommand] {
        let qq = AgentsQuickQuestion.shared
        let jobs = AgentsJobs.shared
        let p = qq.currentProject()
        return [
            .init("Quick Question…", key: "k", modifiers: [.command, .shift], disabled: p == nil) { if let p { qq.ask(p) } },
            .init("Show Jobs", key: "j", modifiers: [.command, .control]) { jobs.showPopover = true },
            .init("Track a Job…", key: "j", modifiers: [.command, .shift], disabled: store.conv == nil) { if let c = store.conv { jobs.askTrack(c) } },
        ]
    }

    @MainActor static func quickQuestion(_ p: Agents.Project, target: String) {
        AgentsQuickQuestion.shared.ask(.init(path: p.path, name: p.name, target: target))
    }
}

/// 输入框上方：旁问卡片、追踪询问、本对话的任务
struct AgentsAbove: View {
    let conv: Agents.Conversation
    /// 右侧面板开着时任务在面板的 Jobs 页里，这里不重复
    var showJobs = true
    var body: some View {
        VStack(spacing: 8) {
            AgentsAsideCard(conv: conv)
            AgentsTrackOffer(conv: conv)
            if showJobs { AgentsJobsBar(conv: conv) }
        }
        .animation(.smooth(duration: 0.25), value: AgentsSideNotes.shared.open)
    }
}

/// 根视图上：轮询任务、恢复临时提问、任务的表单和确认
struct AgentsExtrasHost: ViewModifier {
    @State private var jobs = AgentsJobs.shared

    func body(content: Content) -> some View {
        @Bindable var jobs = jobs
        content
            .task { await jobs.run() }
            .task { await AgentsQuickQuestion.shared.restore() }
            .task { await debug() }
            .sheet(item: $jobs.sheet) { s in AgentsJobSheet(sheet: s) }
            .confirmationDialog(jobs.removing.map { ["running", "stalled", "waiting"].contains($0.state) ? "Stop tracking “\($0.title)”?" : "Remove “\($0.title)”?" } ?? "",
                                isPresented: Binding(get: { jobs.removing != nil }, set: { if !$0 { jobs.removing = nil } }),
                                presenting: jobs.removing) { t in
                Button(["running", "stalled", "waiting"].contains(t.state) ? "Stop Tracking" : "Remove", role: .destructive) {
                    Task { await jobs.remove(t) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { t in
                Text(t.isLive ? "The job itself keeps running; Spark only stops watching its progress." : "The job's log and output files are not touched.")
            }
    }

    /// 调试（截图用）：-agentsJobs YES 打开任务弹出框；-agentsQQ <项目路径> 打开临时提问，-agentsQQMin YES 最小化；
    /// -agentsQQAsk <文字> 只在指向开发后端（-agentsURL）时自动发一句（不会在真实服务器上发起付费运行）
    private func debug() async {
        let d = UserDefaults.standard
        if d.bool(forKey: "agentsJobs") {
            try? await Task.sleep(for: .seconds(4))
            if d.bool(forKey: "agentsJobsDetails") { jobs.detailsOpen = Set(jobs.trackers.map(\.id)) }
            jobs.showPopover = true
        }
        guard let path = d.string(forKey: "agentsQQ") else { return }
        let st = AgentsStore.shared
        for _ in 0..<50 where st.sidebar == nil { try? await Task.sleep(for: .milliseconds(200)) }
        guard let p = st.sidebar?.projects.first(where: { $0.path == path }) else { return }
        let qq = AgentsQuickQuestion.shared
        qq.ask(.init(path: p.path, name: p.name, target: st.target))
        if let q = d.string(forKey: "agentsQQAsk"), !(d.string(forKey: "agentsURL") ?? "").isEmpty {
            try? await Task.sleep(for: .seconds(1))
            qq.input = q
            await qq.send()
        }
        if d.bool(forKey: "agentsQQMin") {
            try? await Task.sleep(for: .seconds(4))
            qq.setMinimized(true)
        }
    }
}
