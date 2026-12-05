import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 项目：新建项目、共享、移动对话（拖动 / Move To）、拆分合并任务的跟踪
//
// 和网页版一样：服务器负责分组、移动记录和文件、跑拆分合并；这里只负责界面。
// 状态放在单独的 AgentsProjects 里（不改 AgentsStore 的存储属性），表单统一挂在 AgentsProjectsSheets 上。

@MainActor @Observable
final class AgentsProjects {
    static let shared = AgentsProjects()

    /// New Project 表单
    var newProject = false
    /// Split & Merge / Split 表单（含进度）
    var merge: Agents.MergeRequest?
    /// 项目报告阅读视图
    var report: Agents.ReportRequest?
    /// Move To › Other Folder… 的文件夹选择器
    var moveOther: Agents.Chat?
    /// 正在拖动的对话（显示"未分类"放置区、判断能不能放）
    var dragging: Agents.Chat?
    /// 跟踪中的拆分合并任务（id -> 最新状态）：侧栏项目标题的进度圆圈和进度面板共用
    var jobs: [String: Agents.MergeJob] = [:]
    /// 进度面板正打开着的任务（结束时不再另外弹提示）
    @ObservationIgnored var visible: Set<String> = []
    @ObservationIgnored private var polling: Set<String> = []
    @ObservationIgnored private var watchedTargets: Set<String> = []
    @ObservationIgnored private var dragWatch: Task<Void, Never>?

    /// 这个项目正在跑的拆分合并
    func running(_ target: String, _ path: String) -> Agents.MergeJob? {
        jobs.values.first { $0.target == target && $0.path == path && $0.isLive }
    }

    /// 每个任务只轮询一次（1.5 秒）；面板关掉后后台继续，侧栏的圆圈还在跟
    func watch(_ j: Agents.MergeJob) {
        if let old = jobs[j.id], old.updated > j.updated {} else { jobs[j.id] = j }
        guard !polling.contains(j.id), j.isLive else { return }
        polling.insert(j.id)
        let id = j.id
        Task {
            while jobs[id]?.isLive == true {
                try? await Task.sleep(for: .seconds(1.5))
                if let x = try? await AgentsAPI.get("/agents/api/jobs/\(id)") { jobs[id] = Agents.MergeJob(x) }
            }
            polling.remove(id)
            if let j = jobs[id] { finished(j) }
        }
    }

    private func finished(_ j: Agents.MergeJob) {
        let shown = visible.contains(j.id)
        if j.state == "done" {
            let n = j.topics.count > 0 ? j.topics.count : j.parts.count
            let rp = j.reportName
            Toasts.shared.show(j.isSplit ? "Split into \(n) topic chat\(n == 1 ? "" : "s")"
                               : "\(j.name.isEmpty ? "Project" : j.name): \(rp.isEmpty ? "report" : rp) written · \(n) topic chat\(n == 1 ? "" : "s")",
                               seconds: 9)
            Task { await AgentsStore.shared.loadSidebar(refresh: true, j.target) }
        } else if ["error", "cancelled"].contains(j.state) && !shown {
            Toasts.shared.show("Split & Merge stopped: " + (j.error ?? j.state), error: true, seconds: 7)
        }
    }

    /// 打开页面 / 换机器时：接上正在跑的拆分合并（每台机器一次）
    func watchMerges(_ target: String) async {
        guard !watchedTargets.contains(target) else { return }
        watchedTargets.insert(target)
        guard let list = try? await AgentsAPI.get("/agents/api/jobs?target=\(AgentsAPI.q(target))") else { watchedTargets.remove(target); return }
        for x in list.array.map(Agents.MergeJob.init) where x.kind == "merge" && x.isLive { watch(x) }
    }

    // MARK: 拖动

    /// 开始拖动：记下这个对话；松开鼠标（不管放没放下）后清掉
    func beginDrag(_ c: Agents.Chat) {
        dragging = c
        dragWatch?.cancel()
        dragWatch = Task {
            try? await Task.sleep(for: .milliseconds(400))
            while !Task.isCancelled && NSEvent.pressedMouseButtons & 1 == 1 { try? await Task.sleep(for: .milliseconds(150)) }
            try? await Task.sleep(for: .milliseconds(300))   // 先让 drop 处理完
            if !Task.isCancelled { dragging = nil }
        }
    }
}

// MARK: - 模型

extension Agents {
    static let unfiledKey = "@unfiled"

    /// 打开 Split & Merge（project）或 Split（split = 一个对话）。redo / include：从完成面板"仍然合并"进来时预先选好
    struct MergeRequest: Identifiable {
        let id = UUID()
        var target: String
        var path: String
        var name: String
        var split: Chat?
        var redo: Bool?
        var include: [String] = []
        /// 放弃中断 / 出错的那次，重新选择
        var fresh = false
        /// 直接显示这个任务的进度 / 结果
        var jobID: String?
    }

    struct ReportRequest: Identifiable {
        let id = UUID()
        var target: String
        var path: String
        var name: String
    }

    /// GET /agents/api/jobs/<id>（kind = merge）
    struct MergeJob: Identifiable, Equatable {
        var j: AgentsJSON
        init(_ j: AgentsJSON) { self.j = j }
        var id: String { j["id"].str ?? "" }
        var kind: String { j["kind"].str ?? "" }
        var target: String { j["target"].str ?? "local" }
        var state: String { j["state"].str ?? "" }
        var isLive: Bool { state == "running" || state == "cancelling" }
        var params: AgentsJSON { j["params"] }
        var path: String { params["path"].str ?? "" }
        var name: String { params["name"].str ?? "" }
        var mode: String { params["mode"].str ?? "merge" }
        var isSplit: Bool { mode == "split" }
        var instructions: String { params["instructions"].str ?? "" }
        var workerEngine: Engine? { params["worker"]["engine"].str.flatMap(Engine.init(rawValue:)) }
        var created: Double { j["created"].double ?? 0 }
        var updated: Double { j["updated"].double ?? 0 }
        var error: String? { j["error"].str }
        var steps: [AgentsJSON] { j["steps"].array }
        var chats: [AgentsJSON] { j["chats"].array }
        var topics: [AgentsJSON] { j["plan"]["topics"].array }
        var parts: [AgentsJSON] { j["plan"]["parts"].array }
        var checks: [AgentsJSON] { j["check"]["items"].array }
        var repaired: Bool { j["check"]["repaired"].bool ?? false }
        var report: String? { j["result"]["report"].str }
        var reportName: String { (report ?? "").split(separator: "/").last.map(String.init) ?? "" }
        var keptOpen: Bool { !j["kept_open"].array.isEmpty }

        /// 各步的权重（和网页 MG_W 一样）；压缩 / 写作 / 建立按已完成的个数
        private static let weights: [String: Double] = ["compact": 25, "split": 10, "filter": 4, "extract": 25, "cluster": 4, "check": 4, "write": 18,
                                                        "create": 6, "index": 2, "archive": 2, "group": 6, "report": 30]
        var percent: Int {
            if state == "done" { return 100 }
            var pct = 0.0
            for st in steps {
                let w = Self.weights[st["key"].str ?? ""] ?? 0
                switch st["status"].str {
                case "done", "partial": pct += w
                case "running":
                    if let (a, b) = Self.fraction(st["detail"].str), b > 0 { pct += w * (Double(a) + 0.5) / Double(b) } else { pct += w * 0.4 }
                default: break
                }
            }
            return min(100, Int(pct.rounded()))
        }

        static func fraction(_ s: String?) -> (Int, Int)? {
            guard let s else { return nil }
            let p = s.split(separator: "/")
            guard p.count == 2, let a = Int(p[0]), let b = Int(p[1]) else { return nil }
            return (a, b)
        }
    }

    /// 共享项目里一行是一个话题：改名 / 归档 / 移动 / 删除作用于它在所有助手里的成员（成员缺的字段用这一行的）
    static func members(of c: Chat) -> [Chat] {
        guard c.members.count > 1 else { return [c] }
        return c.members.map { m in
            var x = c
            x.engine = m.engine; x.account = m.account; x.hid = m.hid; x.sid = m.sid; x.title = m.title.isEmpty ? c.title : m.title
            x.mtime = m.mtime; x.active = m.active; x.status = m.status; x.movable = m.movable; x.members = []; x.engines = [m.engine]
            return x
        }
    }

    /// 能不能移动（拖动 / Move To）：有原生 id，且每个成员都能移（Antigravity 不能）
    static func canMove(_ c: Chat) -> Bool {
        c.hid != nil && members(of: c).allSatisfy { $0.movable && $0.engine != .antigravity }
    }

    /// 行首的助手图标：同一话题的多个助手叠在一起（起点在前）
    static func engineList(_ c: Chat) -> [Engine] { c.engines.isEmpty ? [c.engine] : c.engines }
}

// MARK: - 操作

extension AgentsStore {
    /// 一个对话所在的分组（项目路径或 Unfiled）
    func groupKey(_ c: Agents.Chat) -> String {
        if c.unfiled { return Agents.unfiledKey }
        if let p = sidebar?.projects.first(where: { $0.chats.contains { $0.id == c.id } }) { return p.path }
        return c.cwd ?? ""
    }

    /// 侧栏里一个路径叫什么（项目名，Unfiled，或最后一段）
    func placeName(_ p: String?) -> String {
        guard let p, !p.isEmpty, !p.hasPrefix(home + "/.spark/chats/") else { return String(localized: "Unfiled") }
        return sidebar?.projects.first { $0.path == p || $0.aliases.contains(p) }?.name ?? AgentsFmt.base(p)
    }

    /// 移动对话到项目 / 文件夹（to = "" 表示 Unfiled）。服务器搬记录和文件；在 Spark 里开着的会话关掉后在新位置重新打开。
    /// 单个对话可以撤销（⌘Z）；共享话题的每个成员都移过去（不提供撤销，和网页一样）
    func moveChat(_ c: Agents.Chat, to: String, undo: UndoManager?) async {
        let ms = Agents.members(of: c)
        if to != "" && groupKey(c) == to { return }
        Toasts.shared.show(String(localized: "Moving…"), seconds: 60)
        do {
            if ms.count > 1 {
                var last: String?
                for m in ms {
                    let r = try await AgentsAPI.post("/agents/api/chats/move", m.ref(target).merging(["to": to]) { $1 })
                    await reopenMoved(r)
                    last = r["to"].str ?? last
                }
                await loadSessions()
                await loadSidebar(refresh: true)
                Toasts.shared.show("Moved to \(placeName(last ?? to))", seconds: 6)
                return
            }
            let r = try await AgentsAPI.post("/agents/api/chats/move", c.ref(target).merging(["to": to]) { $1 })
            if r["unchanged"].bool == true { Toasts.shared.show(String(localized: "It's already there")); return }
            await reopenMoved(r)
            await loadSidebar(refresh: true)
            var msg = "Moved to \(placeName(r["to"].str))"
            if let f = r["files"].str { msg += " · its files are now in \(AgentsFmt.tilde(f, home: home))" }
            if r["undo"].isObject, let undo, let body = r["undo"].any as? [String: Any] {
                undo.registerUndo(withTarget: self) { s in Task { @MainActor in await s.moveBack(body) } }
                undo.setActionName(String(localized: "Move Chat"))
                msg += " · ⌘Z to undo"
            }
            Toasts.shared.show(msg, seconds: 9)
        } catch {
            Toasts.shared.error(error)
            await loadSidebar(refresh: true)
        }
    }

    /// 撤销移动：服务器给的 undo 请求原样发回去
    func moveBack(_ body: [String: Any]) async {
        Toasts.shared.show(String(localized: "Moving back…"), seconds: 60)
        do {
            let r = try await AgentsAPI.post("/agents/api/chats/move", body)
            await reopenMoved(r)
            await loadSidebar(refresh: true)
            Toasts.shared.show(String(localized: "Moved back"))
        } catch {
            Toasts.shared.error(error)
            await loadSidebar(refresh: true)
        }
    }

    /// 移动了一个开着的会话：旧会话已在服务器上关掉，换成新位置的那个
    private func reopenMoved(_ r: AgentsJSON) async {
        guard r["session"].isObject, let old = r["old_sid"].str else { return }
        drop(old)
        convs[old] = nil
        await loadSessions()
        if current == old {
            current = nil
            open(Agents.Summary(r["session"]))
        }
    }

    /// 所有助手共享 / 取消共享（同名项目自动并进来）；其他助手的侧栏缓存作废
    func toggleShared(_ p: Agents.Project) async {
        do {
            try await AgentsAPI.post("/agents/api/projects/share", ["target": target, "path": p.path, "shared": !p.shared])
            Toasts.shared.show(String(localized: p.shared ? "No longer shared: each agent shows its own chats again" : "Shared across agents"))
            let keep = sideKey()
            side = side.filter { $0.key == keep || !$0.key.hasPrefix(target + "|") }
            if p.shared, let c = conv, c.s.engine != engine, (c.info.cwd ?? c.s.cwd) == p.path { engine = c.s.engine }  // 取消共享：回到这个对话自己的助手
        } catch { Toasts.shared.error(error) }
        await loadSidebar(refresh: true)
    }

    /// 报告 / 拆分合并面板里的对话链接：切到那个助手并打开
    func openChatRef(_ e: Agents.Engine, _ id: String) async {
        let key = e.rawValue + ":" + id
        showArchive = false
        if e != engine { setEngine(e) }
        await loadSidebar(refresh: true, target, e)
        let all = side[sideKey(target, e)]?.allChats ?? []
        if let c = all.first(where: { $0.id == key || Agents.members(of: $0).contains { $0.id == key } }) {
            openChat(Agents.members(of: c).first { $0.id == key } ?? c)
        } else {
            Toasts.shared.show(String(localized: "That chat isn't in the list anymore"), error: true)
        }
    }

    /// 共享话题：每个成员都改名 / 归档 / 删除
    func renameAll(_ c: Agents.Chat) {
        let ms = Agents.members(of: c)
        guard ms.count > 1 else { renameChat(c); return }
        renaming = Agents.Renaming(title: String(localized: "Rename Chat"), message: "Renames it in all \(ms.count) agents.", value: c.title,
                                   placeholder: String(localized: "Title")) { [weak self] t in
            for m in ms { await self?.renameChat(m, t) }
        }
    }

    func archiveAll(_ c: Agents.Chat) async {
        let ms = Agents.members(of: c)
        guard ms.count > 1 else { await setArchived(c, true); return }
        do {
            for m in ms { try await AgentsAPI.post("/agents/api/archive/set", m.ref(target).merging(["archived": true]) { $1 }) }
            Toasts.shared.show(String(localized: "Moved to the archive"))
        } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    func deleteAll(_ c: Agents.Chat) async {
        let ms = Agents.members(of: c)
        guard ms.count > 1 else { await deleteChat(c); return }
        do {
            for m in ms {
                if let sid = m.sid { await close(sid) }
                try await AgentsAPI.post("/agents/api/history/delete", m.ref(target))
            }
            Toasts.shared.show(String(localized: "Conversation deleted"))
        } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    /// 新建项目：create = 顺便建文件夹（已存在不报错）；name 为空 = 用文件夹名
    func createProject(path: String, name: String, create: Bool) async throws {
        try await AgentsAPI.post("/agents/api/projects/add", ["target": target, "path": path, "name": name, "create": create])
        Toasts.shared.show(String(localized: "Project created"))
        await loadSidebar()
    }

    /// 打开 Split & Merge（项目）/ Split（一个对话）
    func openMerge(_ p: Agents.Project, redo: Bool? = nil, include: [String] = [], fresh: Bool = false) {
        AgentsProjects.shared.merge = Agents.MergeRequest(target: target, path: p.path, name: p.name, redo: redo, include: include, fresh: fresh)
    }

    func openSplit(_ c: Agents.Chat) {
        let cwd = c.cwd ?? ""
        let p = sidebar?.projects.first { $0.path == cwd || $0.aliases.contains(cwd) }
        AgentsProjects.shared.merge = Agents.MergeRequest(target: target, path: cwd, name: p?.name ?? AgentsFmt.base(AgentsFmt.tilde(cwd, home: home)), split: c)
    }
}

// MARK: - 侧栏用的小视图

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

/// 项目标题上的进度圆圈：拆分合并在跑（点一下看进度）
struct AgentsMergeRing: View {
    let target: String
    let project: Agents.Project
    @State private var projects = AgentsProjects.shared

    var body: some View {
        if let j = projects.running(target, project.path) {
            let pct = j.percent
            let tip = j.isSplit ? "Splitting… \(pct)% — Show Progress" : "Split & Merge… \(pct)% — Show Progress"
            Button { AgentsStore.shared.openMerge(project) } label: {
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 2)
                    if pct > 0 {
                        Circle().trim(from: 0, to: Double(pct) / 100)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.smooth, value: pct)
                    } else {
                        TimelineView(.animation) { t in
                            Circle().trim(from: 0, to: 0.25)
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2 * 360))
                        }
                    }
                }
                .frame(width: 13, height: 13)
                .padding(3)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(tip)
            .accessibilityLabel(tip)
            .accessibilityValue("\(pct)%")
        }
    }
}

/// 项目菜单（⋯ / 右键）里新增的项：Split & Merge…、Open Report、Share Across Agents
struct AgentsProjectMenuItems: View {
    let project: Agents.Project
    var body: some View {
        let store = AgentsStore.shared
        Divider()
        Button("Split & Merge…") { store.openMerge(project) }
        if project.report {
            Button("Open Report") { AgentsProjects.shared.report = Agents.ReportRequest(target: store.target, path: project.path, name: project.name) }
        }
        Toggle("Share Across Agents", isOn: Binding(get: { project.shared }, set: { _ in Task { await store.toggleShared(project) } }))
    }
}

/// 对话菜单里新增的项：打开共享话题里某个助手的那份、Move To、Split…
struct AgentsChatMenuItems: View {
    let chat: Agents.Chat
    @Environment(\.undoManager) private var undo

    var body: some View {
        let store = AgentsStore.shared
        let ms = Agents.members(of: chat)
        if ms.count > 1 {
            ForEach(ms.filter { $0.engine.available(on: store.target) }) { m in
                Button("Open \(m.engine.title)’s Copy") { store.openChat(m) }
            }
            Divider()
        }
        if Agents.canMove(chat) {
            Menu("Move To") {
                let cur = store.groupKey(chat)
                ForEach(store.sidebar?.projects.filter { $0.path != cur } ?? []) { p in
                    Button(p.name) { Task { await store.moveChat(chat, to: p.path, undo: undo) } }
                }
                if cur != Agents.unfiledKey {
                    Button("Unfiled") { Task { await store.moveChat(chat, to: "", undo: undo) } }
                }
                Divider()
                Button("Other Folder…") { AgentsProjects.shared.moveOther = chat }
            }
        }
        if chat.hid != nil {
            Button("Split…") { store.openSplit(chat) }
        }
    }
}

/// 可移动的对话行可以拖到别的项目 / 未分类的标题上
struct AgentsChatDrag: ViewModifier {
    let chat: Agents.Chat
    func body(content: Content) -> some View {
        if Agents.canMove(chat) {
            content.onDrag {
                AgentsProjects.shared.beginDrag(chat)
                return NSItemProvider(object: chat.id as NSString)
            } preview: {
                Label(chat.displayTitle, systemImage: "bubble.left")
                    .lineLimit(1)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
            }
        } else {
            content
        }
    }
}

/// 项目 / 未分类标题：放下拖来的对话就移过去（和网页一样：不同的分组才接）
struct AgentsChatDrop: ViewModifier {
    /// 项目路径，或 Agents.unfiledKey
    let key: String
    @State private var targeted = false
    @State private var projects = AgentsProjects.shared
    @Environment(\.undoManager) private var undo

    private var accepts: Bool {
        guard let c = projects.dragging else { return false }
        return AgentsStore.shared.groupKey(c) != key
    }

    func body(content: Content) -> some View {
        content
            .background {
                if targeted && accepts {
                    RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1))
                        .padding(.horizontal, -8).padding(.vertical, -3)
                }
            }
            .onDrop(of: [.text], isTargeted: $targeted) { _ in
                guard accepts, let c = projects.dragging else { return false }
                projects.dragging = nil
                Task { await AgentsStore.shared.moveChat(c, to: key == Agents.unfiledKey ? "" : key, undo: undo) }
                return true
            }
    }
}

extension View {
    func agentsChatDrag(_ c: Agents.Chat) -> some View { modifier(AgentsChatDrag(chat: c)) }
    func agentsChatDrop(_ key: String) -> some View { modifier(AgentsChatDrop(key: key)) }
}

/// 拖动时才出现的"未分类"放置区（没有未分类的对话时）
struct AgentsUnfiledDropZone: View {
    @State private var projects = AgentsProjects.shared
    var body: some View {
        if let c = projects.dragging, !c.unfiled {
            HStack(spacing: 6) {
                Image(systemName: "tray").foregroundStyle(.secondary)
                Text("Unfiled").font(.callout.weight(.semibold))
                Spacer()
                Text("Drop to Move Here").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .agentsChatDrop(Agents.unfiledKey)
            .transition(.opacity)
        }
    }
}

// MARK: - 表单挂在页面根视图上

struct AgentsProjectsSheets: ViewModifier {
    @State private var projects = AgentsProjects.shared
    @State private var store = AgentsStore.shared
    @Environment(\.undoManager) private var undo

    func body(content: Content) -> some View {
        @Bindable var projects = projects
        content
            .sheet(isPresented: $projects.newProject) { AgentsNewProjectSheet() }
            .sheet(item: $projects.merge) { r in AgentsMergeSheet(request: r) }
            .sheet(item: $projects.report) { r in AgentsReportSheet(request: r) }
            .sheet(item: $projects.moveOther) { c in
                AgentsFolderPicker(target: store.target, adding: true, chooseTitle: String(localized: "Move to")) { p in
                    projects.moveOther = nil
                    Task { await store.moveChat(c, to: p, undo: undo) }
                } onCancel: { projects.moveOther = nil }
            }
            .task(id: store.target) { await projects.watchMerges(store.target) }
            .task {  // 调试（截图用）：-agentsProjects new|merge|split|report[:路径] 启动时打开表单
                guard let v = UserDefaults.standard.string(forKey: "agentsProjects") else { return }
                for _ in 0..<60 where store.sidebar == nil { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(1))
                let parts = v.split(separator: ":", maxSplits: 1).map(String.init)
                let ps = store.sidebar?.projects ?? []
                let p = parts.count > 1 && parts[0] != "move" ? ps.first { $0.path == parts[1] } : ps.first { !$0.chats.isEmpty }
                switch parts[0] {
                case "new": projects.newProject = true
                case "merge": if let p { store.openMerge(p) }
                case "split": if let c = p?.chats.first { store.openSplit(c) }
                case "job":  // job:<id>
                    if let x = try? await AgentsAPI.get("/agents/api/jobs/\(parts.count > 1 ? parts[1] : "")") {
                        let j = Agents.MergeJob(x)
                        var r = Agents.MergeRequest(target: j.target, path: j.path, name: j.name)
                        r.jobID = j.id
                        projects.merge = r
                    }
                case "move":  // move:<目标路径>：把第一个项目的第一个对话移过去（测试服务器上用）
                    if let c = p?.chats.first { await store.moveChat(c, to: parts.count > 1 ? parts[1] : "", undo: undo) }
                case "report": if let p { projects.report = Agents.ReportRequest(target: store.target, path: p.path, name: p.name) }
                default: break
                }
            }
    }
}

// MARK: - New Project

/// 新建项目：新建文件夹（默认）或选已有文件夹；项目名可填，留空 = 文件夹名
struct AgentsNewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = AgentsStore.shared
    @State private var mode = Mode.new
    @State private var parent = ""
    @State private var folder = ""
    @State private var existing = ""
    @State private var name = ""
    @State private var pickingParent = false
    @State private var pickingExisting = false
    @State private var busy = false
    @FocusState private var focus: Field?

    enum Mode: String { case new, existing }
    enum Field { case folder, name }

    private var parentKey: String { "agents.newProjParent." + store.target }
    private var path: String {
        mode == .new ? (folder.agTrimmed.isEmpty ? "" : parent.trimmingSlashes + "/" + folder.agTrimmed) : existing
    }
    private var folderOK: Bool { folder.agTrimmed.range(of: #"^[\w.+@ -]+$"#, options: .regularExpression) != nil }
    private var ok: Bool { !path.isEmpty && (mode == .existing || folderOK) && !busy }

    var body: some View {
        VStack(spacing: 0) {
            Text("New Project").font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.top, 20)
            Form {
                Section {
                    Picker("Folder", selection: $mode) {
                        Text("New Folder").tag(Mode.new)
                        Text("Existing Folder").tag(Mode.existing)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if mode == .new {
                        LabeledContent("Location") {
                            folderButton(parent, picking: $pickingParent)
                                .popover(isPresented: $pickingParent, arrowEdge: .trailing) {
                                    AgentsFolderPicker(target: store.target, adding: true, startPath: parent, chooseTitle: String(localized: "Choose")) { p in
                                        parent = AgentsFmt.tilde(p, home: store.home)
                                        UserDefaults.standard.set(parent, forKey: parentKey)
                                        pickingParent = false
                                    } onCancel: { pickingParent = false }
                                }
                        }
                        TextField("Folder Name", text: $folder, prompt: Text("my-project"))
                            .focused($focus, equals: .folder)
                    } else {
                        LabeledContent("Folder") {
                            folderButton(existing.isEmpty ? String(localized: "Choose a Folder…") : existing, picking: $pickingExisting)
                                .popover(isPresented: $pickingExisting, arrowEdge: .trailing) {
                                    AgentsFolderPicker(target: store.target, adding: true, chooseTitle: String(localized: "Choose")) { p in
                                        existing = AgentsFmt.tilde(p, home: store.home)
                                        pickingExisting = false
                                    } onCancel: { pickingExisting = false }
                                }
                        }
                    }
                    TextField("Project Name", text: $name, prompt: Text(path.isEmpty ? "Project name" : AgentsFmt.base(path)))
                        .focused($focus, equals: .name)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Leave the name empty to use the folder name.")
                        if mode == .new && !path.isEmpty {
                            Text(path).monospaced().textSelection(.enabled)
                            if !folderOK { Text("Use letters, digits, spaces and . _ + @ - only.").foregroundStyle(.red) }
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    create()
                } label: {
                    if busy { ProgressView().controlSize(.small) } else { Text("Create Project") }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!ok)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
        .navigationTitle("New Project")
        .onAppear {
            parent = UserDefaults.standard.string(forKey: parentKey) ?? "~/Projects"
            focus = .folder
        }
        .onChange(of: mode) { focus = mode == .new ? .folder : .name }
    }

    private func folderButton(_ title: String, picking: Binding<Bool>) -> some View {
        Button { picking.wrappedValue = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder").foregroundStyle(.tint)
                Text(title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }

    private func create() {
        guard ok else { return }
        busy = true
        Task {
            do {
                try await store.createProject(path: path, name: name.agTrimmed, create: mode == .new)
                dismiss()
            } catch {
                busy = false
                Toasts.shared.error(error)
            }
        }
    }
}

extension String {
    var agTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    fileprivate var trimmingSlashes: String {
        var s = self
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
