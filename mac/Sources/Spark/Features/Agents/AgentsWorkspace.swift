import SwiftUI

// MARK: - 和网页版 P1 对齐的功能（Mac 和 iPhone 共用）
//
// • 改动表单里的 git 区：暂存 / 丢弃 / 提交 / 推送，worktree 合并回去或删除（/agents/api/git）
// • 新对话可以开在自己的 worktree 里（POST /sessions 带 worktree）
// • 定时任务（/agents/api/schedules）：列表、新建 / 编辑、启用开关、立即运行
// • 搜索消息内容（/agents/api/search）：Claude / Codex 的对话记录
// • 助手产出的图片（工具结果、Codex 查看 / 生成、Antigravity）
// • /fast、/goal
// 状态放在单独的 AgentsWorkspace 里（不改 AgentsStore 的存储属性）。

@MainActor @Observable
final class AgentsWorkspace {
    static let shared = AgentsWorkspace()

    /// 下一个新对话开在独立的 worktree 里（发出后自动关掉）
    var worktree = false
    /// git 状态（按会话 id）
    var git: [String: Agents.GitStatus] = [:]
    var gitLoading: Set<String> = []
    var gitError: [String: String] = [:]
    /// 定时任务（当前机器）
    var schedules: [Agents.Schedule] = []
    var schedulesLoaded = false
    /// 消息内容搜索的结果（查询、机器、条目）
    var found: (q: String, target: String, items: [Agents.Found], loading: Bool, error: String?)?

    // MARK: git

    func loadGit(_ c: Agents.Conversation) async {
        let id = c.s.id
        gitLoading.insert(id)
        defer { gitLoading.remove(id) }
        do {
            let j = try await AgentsAPI.get("/agents/api/git?target=\(AgentsAPI.q(c.s.target))&cwd=\(AgentsAPI.q(Self.cwd(c)))")
            git[id] = Agents.GitStatus(j)
            gitError[id] = nil
        } catch {
            gitError[id] = error.localizedDescription
        }
    }

    static func cwd(_ c: Agents.Conversation) -> String { c.info.cwd ?? c.s.cwd }

    @discardableResult
    func gitOp(_ c: Agents.Conversation, _ op: String, _ extra: [String: Any] = [:]) async -> AgentsJSON? {
        var body: [String: Any] = ["target": c.s.target, "cwd": Self.cwd(c), "op": op]
        for (k, v) in extra { body[k] = v }
        do {
            let r = try await AgentsAPI.post("/agents/api/git", body)
            if r["repo"].bool == true { git[c.s.id] = Agents.GitStatus(r) } else { await loadGit(c) }
            return r
        } catch {
            Toasts.shared.error(error)
            return nil
        }
    }

    func gitDiff(_ c: Agents.Conversation, _ file: String) async -> String {
        let j = try? await AgentsAPI.get("/agents/api/git/diff?target=\(AgentsAPI.q(c.s.target))&cwd=\(AgentsAPI.q(Self.cwd(c)))&file=\(AgentsAPI.q(file))")
        return j?["diff"].str ?? ""
    }

    // MARK: 定时任务

    func loadSchedules(_ target: String) async {
        if let j = try? await AgentsAPI.get("/agents/api/schedules?target=\(AgentsAPI.q(target))") {
            schedules = j.array.map(Agents.Schedule.init)
        }
        schedulesLoaded = true
    }

    func saveSchedule(_ body: [String: Any], target: String) async -> Bool {
        do {
            try await AgentsAPI.post("/agents/api/schedules", body)
            await loadSchedules(target)
            return true
        } catch {
            Toasts.shared.error(error)
            return false
        }
    }

    func setEnabled(_ t: Agents.Schedule, _ on: Bool, target: String) async {
        _ = await saveSchedule(["id": t.id, "enabled": on], target: target)
    }

    func runNow(_ t: Agents.Schedule, target: String) async {
        do {
            try await AgentsAPI.post("/agents/api/schedules/\(t.id)/run")
            Toasts.shared.show(String(localized: "Started — the chat appears in the list in a moment"))
            try? await Task.sleep(for: .seconds(4))
            await AgentsStore.shared.loadSessions()
            await AgentsStore.shared.loadSidebar(refresh: true)
            await loadSchedules(target)
        } catch { Toasts.shared.error(error) }
    }

    func delete(_ t: Agents.Schedule, target: String) async {
        do {
            try await AgentsAPI.post("/agents/api/schedules/\(t.id)/delete")
            await loadSchedules(target)
        } catch { Toasts.shared.error(error) }
    }

    // MARK: 搜索消息内容

    func search(_ q: String, target: String) async {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        found = (q, target, [], true, nil)
        do {
            let j = try await AgentsAPI.get("/agents/api/search?target=\(AgentsAPI.q(target))&q=\(AgentsAPI.q(q))")
            guard found?.q == q else { return }
            found = (q, target, j["items"].array.map(Agents.Found.init), false, nil)
        } catch {
            if found?.q == q { found = (q, target, [], false, error.localizedDescription) }
        }
    }

    /// 打开搜到的对话：切到那个助手；侧栏里有就照常打开，没有（比如已归档）就直接从历史恢复
    func open(_ f: Agents.Found) async {
        let store = AgentsStore.shared
        if f.engine != store.engine { store.setEngine(f.engine) }
        await store.loadSidebar(refresh: true, store.target, f.engine)
        let key = f.engine.rawValue + ":" + f.id
        let all = store.side[store.sideKey(store.target, f.engine)]?.allChats ?? []
        if let c = all.first(where: { $0.id == key }) ?? all.flatMap(\.members).first(where: { $0.id == key }) {
            if let sid = c.sid, let x = store.sessions.first(where: { $0.id == sid }) { store.open(x) } else { await store.resume(c) }
        } else {
            await store.resume(Agents.Chat(.obj(["id": .str(f.id), "engine": .str(f.engine.rawValue), "cwd": .str(f.cwd ?? "~"), "title": .str(f.title)])))
        }
    }
}

// MARK: - 模型

extension Agents {
    struct GitFile: Identifiable, Hashable {
        var id: String { path }
        let path: String
        let x: String
        let y: String
        let add: Int
        let del: Int
        let staged: Bool
        let unstaged: Bool
        let untracked: Bool
        let conflict: Bool
        init(_ j: AgentsJSON) {
            path = j["path"].str ?? ""
            x = j["x"].str ?? "."
            y = j["y"].str ?? "."
            add = j["add"].int ?? 0
            del = j["del"].int ?? 0
            staged = j["staged"].truthy
            unstaged = j["unstaged"].truthy
            untracked = j["untracked"].truthy
            conflict = j["conflict"].truthy
        }
        /// 状态字母和说明（和网页一致：未跟踪显示 U，冲突显示 !）
        var badge: (letter: String, title: String, color: Color) {
            let k = untracked ? "?" : conflict ? "U" : x != "." ? x : y
            switch k {
            case "M": return ("M", String(localized: "Modified"), .orange)
            case "A": return ("A", String(localized: "Added"), .green)
            case "D": return ("D", String(localized: "Deleted"), .red)
            case "R": return ("R", String(localized: "Renamed"), .blue)
            case "C": return ("C", String(localized: "Copied"), .blue)
            case "?": return ("U", String(localized: "Untracked"), .green)
            case "U": return ("!", String(localized: "Conflict"), .red)
            default: return (k, k, .secondary)
            }
        }
    }

    struct GitStatus {
        let repo: Bool
        let root: String
        let branch: String
        let ahead: Int
        let behind: Int
        let files: [GitFile]
        let worktree: Bool
        let main: String
        let mainBranch: String
        let remotes: [String]
        let last: String
        init(_ j: AgentsJSON) {
            repo = j["repo"].truthy
            root = j["root"].str ?? ""
            branch = j["branch"].str ?? "HEAD"
            ahead = j["ahead"].int ?? 0
            behind = j["behind"].int ?? 0
            files = j["files"].array.map(GitFile.init)
            worktree = j["worktree"].truthy
            main = j["main"].str ?? ""
            mainBranch = j["main_branch"].str ?? ""
            remotes = j["remotes"].array.compactMap(\.str)
            last = j["last"].str ?? ""
        }
    }

    struct Schedule: Identifiable, Hashable {
        let id: String
        var engine: Engine
        var title: String
        var prompt: String
        var cwd: String
        var mode: String?
        var kind: String        // interval / daily / once
        var minutes: Int
        var time: String        // HH:MM
        var days: [Int]         // 0 = 周一
        var at: Double
        var chat: String        // new / same
        var enabled: Bool
        var next: Double?
        var lastRun: (time: Double, ok: Bool, error: String?)?
        var nativeID: String?

        static func == (a: Schedule, b: Schedule) -> Bool { a.id == b.id && a.title == b.title && a.enabled == b.enabled && a.next == b.next && a.lastRun?.time == b.lastRun?.time }
        func hash(into h: inout Hasher) { h.combine(id) }

        init(_ j: AgentsJSON) {
            id = j["id"].str ?? ""
            engine = Engine(j["engine"].str)
            title = j["title"].str ?? ""
            prompt = j["prompt"].str ?? ""
            cwd = j["cwd"].str ?? ""
            mode = j["mode"].str
            let ev = j["every"]
            kind = ev["kind"].str ?? "daily"
            minutes = ev["minutes"].int ?? 60
            time = ev["time"].str ?? "09:00"
            days = ev["days"].isNull ? Array(0..<7) : ev["days"].array.compactMap(\.int)
            at = ev["at"].double ?? 0
            chat = j["chat"].str ?? "new"
            enabled = j["enabled"].bool != false
            next = j["next_run"].double
            if let r = j["runs"].array.last { lastRun = (r["time"].double ?? 0, r["ok"].truthy, r["error"].str) }
            nativeID = j["native_id"].str
        }

        static let dayNames = [String(localized: "Mon"), String(localized: "Tue"), String(localized: "Wed"), String(localized: "Thu"),
                               String(localized: "Fri"), String(localized: "Sat"), String(localized: "Sun")]

        var when: String {
            switch kind {
            case "interval": return minutes % 60 == 0 ? String(localized: "Every \(minutes / 60) h") : String(localized: "Every \(minutes) min")
            case "once": return String(localized: "Once, \(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened))")
            default:
                let ds = days.count < 7 ? " · " + days.sorted().map { Self.dayNames[min(max($0, 0), 6)] }.joined(separator: ", ") : ""
                return String(localized: "Daily at \(time)") + ds
            }
        }
    }

    struct Found: Identifiable, Hashable {
        var id: String
        var engine: Engine
        var title: String
        var snippet: String
        var cwd: String?
        var mtime: Double
        init(_ j: AgentsJSON) {
            id = j["id"].str ?? ""
            engine = Engine(j["engine"].str)
            title = j["title"].str ?? ""
            snippet = j["snippet"].str ?? ""
            cwd = j["cwd"].str
            mtime = j["mtime"].double ?? 0
        }
    }
}

// MARK: - 斜杠命令 /fast、/goal

extension AgentsStore {
    /// 快速模式（Claude：apply_flag_settings；Codex：服务等级 fast）
    func setFast(_ c: Agents.Conversation, _ on: Bool) async {
        do {
            try await control(c, ["action": "fast", "on": on])
            c.s.fast = on
            c.version += 1
            Toasts.shared.show(on ? String(localized: "Fast mode on") : String(localized: "Fast mode off"))
        } catch { Toasts.shared.error(error) }
    }

    /// /fast [on|off]、/goal <目标|clear>：返回 nil = 已处理；返回字符串 = 原样交给助手
    func workspaceCommand(_ name: String, _ arg: String, raw: String) async -> Agents.CmdResult? {
        guard let c = conv else { Toasts.shared.show(String(localized: "Open a chat first")); return .handled }
        switch name {
        case "fast":
            guard [.claude, .codex].contains(c.s.engine) else { Toasts.shared.show(String(localized: "Fast mode is for Claude Code and Codex"), error: true); return .handled }
            let a = arg.lowercased()
            let on = a.isEmpty ? !c.s.fast : ["on", "1", "yes", "true"].contains(a)
            await setFast(c, on)
            return .handled
        case "goal":
            if c.s.engine != .codex { return .passthrough }  // Claude Code / Antigravity 自带 /goal
            if arg.isEmpty { Toasts.shared.show(String(localized: "Usage: /goal <objective> — or /goal clear")); return .handled }
            let clear = ["clear", "off", "stop"].contains(arg.lowercased())
            do {
                try await control(c, ["action": "goal", "objective": clear ? "" : arg])
                c.goal = clear ? nil : arg
                Toasts.shared.show(clear ? String(localized: "Goal cleared") : String(localized: "Goal set — Codex keeps going until it's done"))
            } catch { Toasts.shared.error(error) }
            return .handled
        default: return nil
        }
    }

    /// worktree 名：取消息开头几个词（和网页一致）
    static func worktreeName(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).prefix(4).joined(separator: "-").lowercased()
        return String(words.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }.prefix(40))
    }
}

// MARK: - 图片输出

struct AgentsOutputImages: View {
    let images: [Agents.ImageRef]
    let conv: Agents.Conversation
    @State private var zoom: ZoomItem?

    struct ZoomItem: Identifiable {
        let id = UUID()
        let image: PlatformImage
    }

    var body: some View {
        FlowRow(spacing: 8) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, ref in
                AgentsOutputImage(ref: ref, conv: conv) { img in zoom = ZoomItem(image: img) }
            }
        }
        .sheet(item: $zoom) { z in
            AgentsImageZoom(image: z.image)
        }
    }
}

/// 简单的换行排列（图片多时自动折行）
private struct FlowRow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, w: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { y += rowH + spacing; x = 0; rowH = 0 }
            x += s.width + spacing; rowH = max(rowH, s.height); w = max(w, x - spacing)
        }
        return CGSize(width: min(w, maxW), height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX && x + s.width > bounds.maxX { y += rowH + spacing; x = bounds.minX; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
    }
}

struct AgentsOutputImage: View {
    let ref: Agents.ImageRef
    let conv: Agents.Conversation
    let onZoom: (PlatformImage) -> Void
    @State private var image: PlatformImage?
    @State private var failed = false

    @MainActor private static var cache: [String: PlatformImage] = [:]

    var body: some View {
        Group {
            if let image {
                let sz = Self.fit(image.size)
                Image(platformImage: image).resizable().scaledToFit()
                    .frame(width: sz.width, height: sz.height)
                    .clipShape(.rect(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 0.5))
                    .contentShape(.rect)
                    .onTapGesture { onZoom(image) }
                    .help("Click to enlarge")
                    .accessibilityAddTraits(.isButton)
            } else if failed {
                Label("Image unavailable", systemImage: "photo").font(.caption).foregroundStyle(.tertiary)
            } else {
                ProgressView().controlSize(.small).frame(width: 120, height: 80)
            }
        }
        .accessibilityLabel("Image")
        .task(id: ref) { await load() }
    }

    /// 最大 420×320（手机上随宽度缩小），保持比例
    private static func fit(_ s: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return CGSize(width: 120, height: 80) }
        #if os(iOS)
        let maxW: CGFloat = 300
        #else
        let maxW: CGFloat = 420
        #endif
        let k = min(1, maxW / s.width, 320 / s.height)
        return CGSize(width: s.width * k, height: s.height * k)
    }

    private func load() async {
        switch ref {
        case .data(let d):
            if let img = PlatformImage(data: d) { image = img } else { failed = true }
        case .path(let p):
            let key = conv.s.target + "|" + p
            if let hit = Self.cache[key] { image = hit; return }
            let q = "target=\(AgentsAPI.q(conv.s.target))&cwd=\(AgentsAPI.q(conv.info.cwd ?? conv.s.cwd))&path=\(AgentsAPI.q(p))&inline=1"
            await fetch(SparkAPI.url("/api/agents/file?" + q), key: key)
        case .url(let u):
            guard let url = u.hasPrefix("/agents/") ? AgentsAPI.url(u) : URL(string: u) else { failed = true; return }
            if let hit = Self.cache[u] { image = hit; return }
            await fetch(url, key: u)
        }
    }

    private func fetch(_ url: URL, key: String) async {
        do {
            let (data, resp) = try await AgentsAPI.session.data(from: url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let img = PlatformImage(data: data) else { failed = true; return }
            Self.cache[key] = img
            image = img
        } catch { failed = true }
    }
}

struct AgentsImageZoom: View {
    let image: PlatformImage
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                Image(platformImage: image).resizable().scaledToFit()
                    .frame(maxWidth: max(image.size.width, 200), maxHeight: max(image.size.height, 200))
                    .padding()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .navigationTitle("Image")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .macFrame(minWidth: 480, idealWidth: min(max(image.size.width + 40, 480), 1100), minHeight: 360, idealHeight: min(max(image.size.height + 100, 360), 800))
    }
}

// MARK: - git 区（改动表单顶部）

struct AgentsGitSection: View {
    let conv: Agents.Conversation
    @State private var ws = AgentsWorkspace.shared
    @State private var message = ""
    @State private var openFile: String?
    @State private var diff: (path: String, rows: [Agents.DiffRow])?
    @State private var busy = false
    @State private var confirmRevert: Agents.GitFile?
    @State private var confirmMerge = false
    @State private var confirmRemove = false

    var body: some View {
        let g = ws.git[conv.s.id]
        Group {
            if let g, g.repo {
                content(g)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.fill.quaternary, in: .rect(cornerRadius: Radius.inner))
            } else if g == nil && ws.gitError[conv.s.id] == nil {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Reading git status…").foregroundStyle(.secondary) }
                    .font(.callout)
            }
        }
        .task(id: conv.s.id) { await ws.loadGit(conv) }
        .confirmationDialog(confirmRevert?.untracked == true ? "Delete New File?" : "Discard Changes?", isPresented: Binding(get: { confirmRevert != nil }, set: { if !$0 { confirmRevert = nil } }), presenting: confirmRevert) { f in
            Button(f.untracked ? "Delete" : "Discard", role: .destructive) { Task { await ws.gitOp(conv, "revert", ["files": [f.path]]) } }
        } message: { f in
            Text(f.untracked ? "“\(f.path)” isn't tracked by git; it will be deleted." : "“\(f.path)” goes back to the last commit. This can't be undone.")
        }
        .confirmationDialog("Merge Worktree?", isPresented: $confirmMerge) {
            Button("Merge") {
                Task {
                    if let r = await ws.gitOp(conv, "merge") { Toasts.shared.show(String(localized: "Merged into \(r["into"].str ?? "main")"), seconds: 5) }
                }
            }
        } message: {
            Text("Merges \(g?.branch ?? "") into \(g?.mainBranch.isEmpty == false ? g!.mainBranch : "the main branch") in \(AgentsFmt.tilde(g?.main ?? "", home: AgentsStore.shared.home)). Commit the work here first.")
        }
        .confirmationDialog("Remove Worktree?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) {
                Task {
                    if await ws.gitOp(conv, "worktree_remove", ["force": true, "delete_branch": true]) != nil {
                        Toasts.shared.show(String(localized: "Worktree removed"))
                    }
                }
            }
        } message: {
            Text("Deletes the folder \(AgentsFmt.tilde(g?.root ?? "", home: AgentsStore.shared.home)) and its branch \(g?.branch ?? ""). Uncommitted work there is lost. Merge first if you want to keep it.")
        }
    }

    private func content(_ g: Agents.GitStatus) -> some View {
        let staged = g.files.filter(\.staged).count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                Text(g.branch).font(.system(.callout, design: .monospaced).weight(.semibold))
                if g.ahead > 0 { Text("↑\(g.ahead)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                if g.behind > 0 { Text("↓\(g.behind)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                Text(g.last).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 6)
                Button { Task { await ws.loadGit(conv) } } label: {
                    if ws.gitLoading.contains(conv.s.id) { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.borderless)
                .help("Refresh")
                .accessibilityLabel("Refresh")
            }
            if g.worktree {
                HStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up").foregroundStyle(.secondary)
                    Text("Worktree · from \(AgentsFmt.tilde(g.main, home: AgentsStore.shared.home))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("Merge into \(g.mainBranch.isEmpty ? "main" : g.mainBranch)…") { confirmMerge = true }
                    Button("Remove…", role: .destructive) { confirmRemove = true }
                }
                .controlSize(.small)
                .padding(8)
                .background(.fill.quaternary, in: .rect(cornerRadius: 8))
            }
            if g.files.isEmpty {
                HStack {
                    Text("Working tree clean").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if !g.remotes.isEmpty && g.ahead > 0 {
                        Button(g.ahead == 1 ? "Push 1 Commit" : "Push \(g.ahead) Commits") { push() }.disabled(busy)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(g.files) { f in fileRow(f) }
                }
                TextField("Commit message", text: $message, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.plain)
                    .padding(8)
                    .background(.fill.quaternary, in: .rect(cornerRadius: 8))
                HStack(spacing: 8) {
                    Button("Stage All") { Task { await ws.gitOp(conv, "stage", ["files": [String]()]) } }
                    Spacer()
                    if !g.remotes.isEmpty { Button("Push") { push() }.disabled(busy) }
                    Button(staged > 0 ? "Commit \(staged)" : "Commit All") { commit(staged: staged) }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .controlSize(.small)
            }
        }
    }

    private func fileRow(_ f: Agents.GitFile) -> some View {
        let b = f.badge
        let open = openFile == f.path
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    toggle(f.path)
                } label: {
                    HStack(spacing: 8) {
                        Text(b.letter)
                            .font(.caption2.weight(.bold).monospaced())
                            .foregroundStyle(b.color)
                            .frame(width: 18, height: 18)
                            .background(b.color.opacity(0.12), in: .rect(cornerRadius: 4))
                            .help(b.title)
                            .accessibilityLabel(b.title)
                        Text(f.path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        if f.add > 0 { Text("+\(f.add)").font(.caption.monospacedDigit()).foregroundStyle(.green) }
                        if f.del > 0 { Text("−\(f.del)").font(.caption.monospacedDigit()).foregroundStyle(.red) }
                        Spacer(minLength: 4)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                if f.staged && !f.unstaged {
                    Button { Task { await ws.gitOp(conv, "unstage", ["files": [f.path]]) } } label: { Image(systemName: "minus.circle") }
                        .help("Unstage").accessibilityLabel("Unstage \(f.path)")
                } else {
                    Button { Task { await ws.gitOp(conv, "stage", ["files": [f.path]]) } } label: { Image(systemName: "plus.circle") }
                        .help("Stage").accessibilityLabel("Stage \(f.path)")
                }
                Button { confirmRevert = f } label: { Image(systemName: "arrow.uturn.backward.circle") }
                    .help(f.untracked ? "Delete this new file" : "Discard changes")
                    .accessibilityLabel(f.untracked ? "Delete \(f.path)" : "Discard changes to \(f.path)")
            }
            .buttonStyle(.borderless)
            .padding(.vertical, 4)
            if open {
                if let d = diff, d.path == f.path {
                    if d.rows.isEmpty { Text("No text changes").font(.caption).foregroundStyle(.secondary) }
                    else { AgentsDiffView(path: f.path, rows: d.rows) }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    private func toggle(_ path: String) {
        if openFile == path { openFile = nil; return }
        openFile = path
        diff = nil
        Task {
            let d = await ws.gitDiff(conv, path)
            if openFile == path { diff = (path, Agents.unifiedRows(d)) }
        }
    }

    private func commit(staged: Int) {
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return }
        busy = true
        Task {
            if await ws.gitOp(conv, "commit", ["message": msg, "all": staged == 0]) != nil {
                message = ""
                Toasts.shared.show(String(localized: "Committed"))
            }
            busy = false
        }
    }

    private func push() {
        busy = true
        Toasts.shared.show(String(localized: "Pushing…"))
        Task {
            if await ws.gitOp(conv, "push") != nil { Toasts.shared.show(String(localized: "Pushed")) }
            busy = false
        }
    }
}

// MARK: - 定时任务

struct AgentsSchedulesSheet: View {
    @State private var ws = AgentsWorkspace.shared
    @State private var store = AgentsStore.shared
    @State private var editing: EditItem?
    @State private var deleting: Agents.Schedule?
    @Environment(\.dismiss) private var dismiss

    struct EditItem: Identifiable {
        let id = UUID()
        let task: Agents.Schedule?
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if ws.schedules.isEmpty && ws.schedulesLoaded {
                        Text("No scheduled tasks. A task can, for example, summarize new commits every morning or check a build every hour.")
                            .foregroundStyle(.secondary)
                    } else if !ws.schedulesLoaded {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
                    }
                    ForEach(ws.schedules) { t in row(t) }
                } footer: {
                    Text("Runs a prompt on \(Agents.targetName(store.target)) on a schedule, even when this app is closed.")
                }
            }
            #if os(macOS)
            .listStyle(.inset(alternatesRowBackgrounds: false))
            #else
            .listStyle(.insetGrouped)
            #endif
            .navigationTitle("Scheduled Tasks")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("New Task", systemImage: "plus") { editing = EditItem(task: nil) }
                }
            }
            .sheet(item: $editing) { e in AgentsScheduleForm(task: e.task) }
            .confirmationDialog("Delete Scheduled Task?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { t in
                Button("Delete", role: .destructive) { Task { await ws.delete(t, target: store.target) } }
            } message: { t in
                Text("Delete “\(t.title)”? Chats it already made stay.")
            }
        }
        .task {
            await ws.loadSchedules(store.target)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await ws.loadSchedules(store.target)
            }
        }
        .macFrame(width: 620, height: 520)
    }

    private func row(_ t: Agents.Schedule) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AgentsEngineIcon(engine: t.engine, size: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.title).font(.body.weight(.medium)).lineLimit(1)
                Text(t.when).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Text(t.cwd.isEmpty ? String(localized: "No folder") : t.cwd)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let n = t.next, t.enabled {
                    Text("Next \(Date(timeIntervalSince1970: n).formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                }
                if let r = t.lastRun {
                    let when = Date(timeIntervalSince1970: r.time).formatted(date: .abbreviated, time: .shortened)
                    Text(r.ok ? String(localized: "Last run \(when)") : String(localized: "Failed \(when): \(r.error ?? "")"))
                        .font(.caption).foregroundStyle(r.ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        .lineLimit(3)
                } else {
                    Text("Not run yet").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .opacity(t.enabled ? 1 : 0.55)
            Spacer(minLength: 8)
            Toggle("Enabled", isOn: Binding(get: { t.enabled }, set: { on in Task { await ws.setEnabled(t, on, target: store.target) } }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            Menu {
                Button("Run Now", systemImage: "play") { Task { await ws.runNow(t, target: store.target) } }
                Button("Edit…", systemImage: "pencil") { editing = EditItem(task: t) }
                if let id = t.nativeID {
                    Button("Open Last Chat", systemImage: "bubble.left") {
                        dismiss()
                        Task { await ws.open(Agents.Found(.obj(["id": .str(id), "engine": .str(t.engine.rawValue), "cwd": .str(t.cwd), "title": .str(t.title)]))) }
                    }
                }
                Divider()
                Button("Delete…", systemImage: "trash", role: .destructive) { deleting = t }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Task Actions")
        }
        .padding(.vertical, 3)
    }
}

struct AgentsScheduleForm: View {
    let task: Agents.Schedule?
    @State private var store = AgentsStore.shared
    @State private var ws = AgentsWorkspace.shared
    @Environment(\.dismiss) private var dismiss
    @State private var engine: Agents.Engine = .claude
    @State private var mode = ""
    @State private var cwd = ""
    @State private var prompt = ""
    @State private var kind = "daily"
    @State private var time = Date()
    @State private var days: Set<Int> = Set(0..<7)
    @State private var minutes = 60
    @State private var at = Date().addingTimeInterval(3600)
    @State private var chat = "new"
    @State private var saving = false
    @State private var picking = false

    /// 无人值守：默认用不需要逐条审批的模式
    private static let safe: [Agents.Engine: String] = [.claude: "acceptEdits", .codex: "auto", .opencode: "auto", .antigravity: "acceptEdits"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Agent", selection: $engine) {
                        ForEach(Agents.Engine.allCases.filter { $0.available(on: store.target) }) { e in Text(e.title).tag(e) }
                    }
                    Picker("Permissions", selection: $mode) {
                        ForEach(Agents.modes(engine)) { m in Text(m.title).tag(m.id) }
                    }
                    HStack {
                        TextField("Folder", text: $cwd, prompt: Text("~/Projects/app"))
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        Button("Choose…") { picking = true }
                            .popover(isPresented: $picking) {
                                AgentsFolderPicker(target: store.target, chooseTitle: String(localized: "Choose")) { p in
                                    cwd = p; picking = false
                                } onCancel: { picking = false }
                                .frame(minWidth: 360, minHeight: 420)
                            }
                    }
                }
                Section("Prompt") {
                    TextField("e.g. Summarize yesterday's commits and list anything risky", text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                }
                Section {
                    Picker("Repeat", selection: $kind) {
                        Text("Daily").tag("daily")
                        Text("Every…").tag("interval")
                        Text("Once").tag("once")
                    }
                    switch kind {
                    case "interval":
                        Stepper(value: $minutes, in: 5...10080, step: minutes < 60 ? 5 : 15) {
                            Text(minutes % 60 == 0 ? String(localized: "Every \(minutes / 60) h") : String(localized: "Every \(minutes) min"))
                        }
                    case "once":
                        DatePicker("At", selection: $at, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    default:
                        DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                        HStack(spacing: 6) {
                            ForEach(0..<7, id: \.self) { d in
                                let on = days.contains(d)
                                Button(Agents.Schedule.dayNames[d]) { if on { days.remove(d) } else { days.insert(d) } }
                                    .buttonStyle(.bordered)
                                    .tint(on ? .accentColor : .secondary)
                                    .controlSize(.small)
                                    .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                    }
                    Picker("Each Run", selection: $chat) {
                        Text("Starts a new chat").tag("new")
                        Text("Continues the same chat").tag("same")
                    }
                } footer: {
                    if kind == "daily" { Text("Daily times use the Spark's clock and time zone.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(task == nil ? "New Scheduled Task" : "Edit Scheduled Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(task == nil ? "Create Task" : "Save") { save() }
                        .disabled(saving || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (kind == "daily" && days.isEmpty))
                }
            }
            .onChange(of: engine) { if !Agents.modes(engine).contains(where: { $0.id == mode }) { mode = Self.safe[engine] ?? engine.defaultMode } }
        }
        .onAppear(perform: fill)
        .macFrame(width: 520, height: 560)
    }

    private func fill() {
        if let t = task {
            engine = t.engine; mode = t.mode ?? Self.safe[t.engine] ?? t.engine.defaultMode; cwd = t.cwd; prompt = t.prompt
            kind = t.kind; minutes = t.minutes; days = Set(t.days); chat = t.chat
            if t.at > 0 { at = Date(timeIntervalSince1970: t.at) }
            let p = t.time.split(separator: ":").compactMap { Int($0) }
            if p.count == 2, let d = Calendar.current.date(bySettingHour: p[0], minute: p[1], second: 0, of: Date()) { time = d }
        } else {
            engine = store.engine
            mode = Self.safe[engine] ?? engine.defaultMode
            cwd = store.draft.cwd
            time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
        }
    }

    private func save() {
        var every: [String: Any] = ["kind": kind]
        switch kind {
        case "interval": every["minutes"] = max(5, minutes)
        case "once":
            guard at > Date() else { Toasts.shared.show(String(localized: "Pick a time in the future"), error: true); return }
            every["at"] = at.timeIntervalSince1970
        default:
            let c = Calendar.current.dateComponents([.hour, .minute], from: time)
            every["time"] = String(format: "%02d:%02d", c.hour ?? 9, c.minute ?? 0)
            every["days"] = days.sorted()
        }
        var body: [String: Any] = ["target": store.target, "engine": engine.rawValue, "mode": mode, "cwd": cwd.trimmingCharacters(in: .whitespaces),
                                   "prompt": prompt.trimmingCharacters(in: .whitespacesAndNewlines), "every": every, "chat": chat]
        if let t = task { body["id"] = t.id } else {
            body["model"] = store.draftModel(engine)
            body["effort"] = store.draftEffort(engine)
        }
        saving = true
        Task {
            if await ws.saveSchedule(body, target: store.target) { dismiss() }
            saving = false
        }
    }
}

// MARK: - 搜索消息内容（对话列表的搜索下面）

struct AgentsMessageSearch: View {
    let query: String
    @State private var ws = AgentsWorkspace.shared
    @State private var store = AgentsStore.shared
    var onOpen: () -> Void = {}
    /// 打开完成（成功或失败）之后
    var onFinished: () -> Void = {}

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.count >= 2 {
            if let f = ws.found, f.q == q, f.target == store.target {
                VStack(alignment: .leading, spacing: 2) {
                    Text("In Messages").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 6)
                    if f.loading {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Searching…").foregroundStyle(.secondary) }
                            .font(.callout).padding(8)
                    } else if let e = f.error {
                        Text(e).font(.callout).foregroundStyle(.secondary).padding(8)
                    } else if f.items.isEmpty {
                        Text("No messages match.").font(.callout).foregroundStyle(.secondary).padding(8)
                    } else {
                        ForEach(f.items) { x in
                            Button {
                                onOpen()
                                Task { await ws.open(x); onFinished() }
                            } label: {
                                AgentsFoundRow(item: x)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Button {
                    Task { await ws.search(q, target: store.target) }
                } label: {
                    Label("Search Message Contents for “\(q)”", systemImage: "text.magnifyingglass")
                        .font(.callout)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

struct AgentsFoundRow: View {
    let item: Agents.Found
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                AgentsEngineIcon(engine: item.engine, size: 16)
                Text(item.title.isEmpty ? String(localized: "Untitled") : item.title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text(Date(timeIntervalSince1970: item.mtime), format: .relative(presentation: .named)).font(.caption2).foregroundStyle(.tertiary)
            }
            Text(item.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .contentShape(.rect)
    }
}

// MARK: - 输入框旁的小开关：worktree（新对话）、快速模式（已开启时显示，点一下关掉）

struct AgentsWorktreePill: View {
    var compact = false
    @State private var ws = AgentsWorkspace.shared
    @State private var store = AgentsStore.shared
    var body: some View {
        if store.conv == nil && !store.draft.cwd.isEmpty {
            Toggle(isOn: $ws.worktree) {
                Label("Worktree", systemImage: "arrow.triangle.branch")
                    .labelStyle(PillLabelStyle(compact: compact))
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Work in a separate git worktree (its own folder and branch spark/…), so parallel chats don't touch each other's files")
        }
    }
}

struct AgentsFastPill: View {
    let conv: Agents.Conversation
    var compact = false
    @State private var store = AgentsStore.shared
    var body: some View {
        if conv.s.fast {
            Button {
                Task { await store.setFast(conv, false) }
            } label: {
                Label("Fast", systemImage: "bolt.fill")
                    .labelStyle(PillLabelStyle(compact: compact))
            }
            .buttonStyle(.bordered)
            .tint(.orange)
            .controlSize(.small)
            .help("Fast mode is on — click to turn off")
        }
    }
}

private struct PillLabelStyle: LabelStyle {
    let compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact { Label(configuration).labelStyle(.iconOnly) } else { Label(configuration).labelStyle(.titleAndIcon) }
    }
}

/// 工具栏图标的统一样式（常规字重、次要颜色）
struct AgentsTopIcon: ViewModifier {
    func body(content: Content) -> some View {
        content.fontWeight(.regular).foregroundStyle(.secondary)
    }
}
