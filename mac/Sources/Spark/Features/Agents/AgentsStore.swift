import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - HTTP

enum AgentsAPI {
    /// 新建 / 恢复会话、远程历史经 SSH，可能比较慢：超时放宽
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 180
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// /agents/... 可以指向另一个后端（开发用：UserDefaults agentsURL，或启动参数 -agentsURL http://localhost:11099）；
    /// 其余请求（/api/...：机器列表、上传、下载）始终走 sparkURL
    static func url(_ path: String) -> URL {
        if path.hasPrefix("/agents/"),
           let base = UserDefaults.standard.string(forKey: "agentsURL")?.trimmingCharacters(in: .whitespaces), !base.isEmpty,
           let u = URL(string: path, relativeTo: URL(string: base)) {
            return u.absoluteURL
        }
        return SparkAPI.url(path)
    }

    static func get(_ path: String) async throws -> AgentsJSON {
        let (data, resp) = try await session.data(from: url(path))
        return try check(resp, data)
    }

    @discardableResult
    static func post(_ path: String, _ body: [String: Any] = [:]) async throws -> AgentsJSON {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Spark")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        return try check(resp, data)
    }

    private static func check(_ resp: URLResponse, _ data: Data) throws -> AgentsJSON {
        let j = AgentsJSON.parse(data) ?? .null
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if !(200..<300).contains(code) || j["error"].str != nil {
            throw SparkError.http(code, j["error"].str ?? "")
        }
        return j
    }

    static func q(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#?"))) ?? s }
}

// MARK: - SSE（服务端先一次发完压缩过的历史，再实时推送；断线后按序号补发）

final class AgentsSSE: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Item: Sendable {
        case hello(AgentsJSON)
        case caught(Int)
        case ping(AgentsJSON)
        case message(Int?, AgentsJSON)
        case closed(String?)
    }

    private let url: URL
    private let onBatch: @MainActor @Sendable ([Item]) -> Void
    private var session: URLSession?
    private var buffer = Data()
    private var evID: Int?
    private var evName: String?
    private var evData: [String] = []
    private var batch: [Item] = []
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    init(url: URL, onBatch: @escaping @MainActor @Sendable ([Item]) -> Void) {
        self.url = url
        self.onBatch = onBatch
    }

    func start() {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60     // 服务器每 15 秒发 ping
        c.timeoutIntervalForResource = 7 * 86400
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: c, delegate: self, delegateQueue: queue)
        session = s
        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        s.dataTask(with: req).resume()
    }

    func stop() {
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        var start = buffer.startIndex
        while let nl = buffer[start...].firstIndex(of: 10) {
            line(buffer[start..<nl])
            start = nl + 1
        }
        buffer = start < buffer.endIndex ? Data(buffer[start...]) : Data()
        flush()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard self.session === session else { return }
        batch.append(.closed(error?.localizedDescription))
        flush()
    }

    private func line(_ raw: Data) {
        var l = String(decoding: raw, as: UTF8.self)
        if l.hasSuffix("\r") { l.removeLast() }
        if l.isEmpty { dispatch(); return }
        if l.hasPrefix("data:") {
            var v = l.dropFirst(5)
            if v.first == " " { v = v.dropFirst() }
            evData.append(String(v))
        } else if l.hasPrefix("id:") {
            evID = Int(l.dropFirst(3).trimmingCharacters(in: .whitespaces))
        } else if l.hasPrefix("event:") {
            evName = l.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
    }

    private func dispatch() {
        defer { evID = nil; evName = nil; evData = [] }
        guard !evData.isEmpty else { return }
        let j = AgentsJSON.parse(evData.joined(separator: "\n")) ?? .null
        switch evName {
        case "hello": batch.append(.hello(j))
        case "caught": batch.append(.caught(j["n"].int ?? 0))
        case "ping": batch.append(.ping(j))
        case nil, "message": batch.append(.message(evID, j))
        default: break
        }
    }

    private func flush() {
        guard !batch.isEmpty else { return }
        let items = batch
        batch = []
        let cb = onBatch
        DispatchQueue.main.async { MainActor.assumeIsolated { cb(items) } }
    }
}

// MARK: - 页面状态

extension Agents {
    /// 改名提示框（对话 / 项目共用）
    struct Renaming: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let value: String
        let placeholder: String
        let perform: (String) async -> Void
    }

    /// 归档里待确认的删除（all = 全部删除）
    struct ArchiveDeletion: Identifiable {
        let id = UUID()
        let items: [Chat]
        let all: Bool
    }

    /// 页面上的弹出表单
    enum Sheet: Identifiable, Equatable {
        case usage
        case accounts
        case signIn(SignInRequest)
        case review
        var id: String {
            switch self {
            case .usage: "usage"
            case .accounts: "accounts"
            case .signIn: "signIn"
            case .review: "review"
            }
        }
    }

    /// 打开登录表单时预先填好的内容
    struct SignInRequest: Equatable {
        var engine: Engine
        var target: String
        var account: String?      // 重新登录某个已有账户
        var dir: String?          // 现有文件夹（Add Existing Folder…）
        var label = ""
    }

    struct Draft: Codable {
        /// "" = 不选项目（未分类：服务器在 ~/.spark/chats 下新建一个目录）
        var cwd = ""
        var mode: [String: String] = [:]
        var model: [String: String] = [:]
        var effort: [String: String] = [:]
    }

    struct Attachment: Identifiable {
        let id = UUID()
        var name: String
        var size: Int64
        var target: String
        var path: String?
        var err: String?
        var thumb: NSImage?
    }

    struct LockPrompt: Identifiable {
        let id = UUID()
        let title: String
        let holders: [AgentsJSON]
        let onForce: () -> Void
    }

    struct DirListing: Sendable {
        var path: String
        var home: String
        var parent: String?
        var dirs: [(name: String, git: Bool)]
        var ok: Bool
        var error: String?
        init(_ j: AgentsJSON) {
            path = j["path"].str ?? "~"
            home = j["home"].str ?? ""
            parent = j["parent"].str
            dirs = j["dirs"].array.map { ($0[0].str ?? "", $0[1].bool ?? false) }
            ok = j["ok"].bool ?? false
            error = j["error"].str
        }
        init(error: String, path: String) {
            self.path = path; home = ""; parent = nil; dirs = []; ok = false; self.error = error
        }
    }

    enum CmdResult { case handled, replace(String), passthrough }

    struct OwnCommand {
        let name: String
        let aliases: [String]
        let arg: String
        let engines: [Engine]?
        let detail: String
    }

    static let codexInit = "Generate a file named AGENTS.md that serves as a contributor guide for this repository. Look at the repository structure, build/test commands, code style and conventions, and write concise, accurate instructions for future agents working here. If AGENTS.md already exists, improve it."

    /// Spark 自己实现的斜杠命令（与网页版 CMDS 一致）；其余 /xxx 交给 Claude Code 原生处理
    static let commands: [OwnCommand] = [
        .init(name: "help", aliases: ["?", "commands"], arg: "", engines: nil, detail: "Show all commands"),
        .init(name: "btw", aliases: [], arg: "<question>", engines: nil, detail: "Ask a side question without interrupting or adding to the conversation"),
        .init(name: "clear", aliases: ["new", "reset"], arg: "", engines: nil, detail: "Start a fresh chat with the same machine, folder and settings"),
        .init(name: "model", aliases: [], arg: "[name]", engines: nil, detail: "Switch model"),
        .init(name: "effort", aliases: ["reasoning"], arg: "[low|medium|high|xhigh|max|default]", engines: nil, detail: "Set reasoning effort"),
        .init(name: "mode", aliases: ["permissions", "approvals"], arg: "[mode]", engines: nil, detail: "Change the permission / approval mode"),
        .init(name: "stop", aliases: ["interrupt", "cancel"], arg: "", engines: nil, detail: "Stop the current turn"),
        .init(name: "compact", aliases: [], arg: "[instructions]", engines: nil, detail: "Summarize the conversation to free context"),
        .init(name: "review", aliases: [], arg: "[instructions]", engines: nil, detail: "Code review of uncommitted changes (or as instructed)"),
        .init(name: "init", aliases: [], arg: "", engines: [.codex, .opencode], detail: "Create / update AGENTS.md for this repo"),
        .init(name: "status", aliases: [], arg: "", engines: nil, detail: "Show session status"),
        .init(name: "cost", aliases: [], arg: "", engines: nil, detail: "Token usage (and cost) of this session"),
        .init(name: "context", aliases: [], arg: "", engines: [.codex], detail: "Context window usage"),
        .init(name: "rename", aliases: ["title"], arg: "<title>", engines: nil, detail: "Rename this chat"),
        .init(name: "export", aliases: ["save"], arg: "", engines: nil, detail: "Save this chat as Markdown"),
        .init(name: "copy", aliases: [], arg: "", engines: nil, detail: "Copy the last reply"),
        .init(name: "track", aliases: ["jobs", "progress"], arg: "[what to watch]", engines: nil, detail: "Track a background job's progress"),
        .init(name: "diff", aliases: ["changes", "files"], arg: "", engines: nil, detail: "Show changed files"),
        .init(name: "todos", aliases: ["plan", "tasks"], arg: "", engines: nil, detail: "Show the plan / to-do list"),
        .init(name: "info", aliases: [], arg: "", engines: nil, detail: "Open the session info panel"),
        .init(name: "resume", aliases: ["history"], arg: "", engines: nil, detail: "Find an earlier conversation"),
        .init(name: "attach", aliases: ["upload"], arg: "", engines: nil, detail: "Attach files"),
        .init(name: "exit", aliases: ["quit", "close"], arg: "", engines: nil, detail: "Close this chat"),
    ]
}

@MainActor @Observable
final class AgentsStore {
    static let shared = AgentsStore()

    var targets: [Agents.Target] = [Agents.Target(local: ())]
    var target: String { didSet { UserDefaults.standard.set(target, forKey: "agents.target") } }
    var engine: Agents.Engine { didSet { UserDefaults.standard.set(engine.rawValue, forKey: "agents.engine") } }
    var sessions: [Agents.Summary] = []
    var sessionsLoaded = false
    /// "机器|引擎" -> /sidebar 的结果；sideFailed：加载失败（且没有旧数据）
    var side: [String: Agents.Sidebar] = [:]
    var sideFailed: Set<String> = []
    /// 机器 -> /archive 的结果；showArchive：右边显示归档
    var archive: [String: Agents.Archive] = [:]
    var showArchive = false
    var archiveSelection: Set<String> = []
    var archiveDeleting: Agents.ArchiveDeletion?
    /// 折叠的项目（按机器记住）和展开了"Show N More"的项目
    var collapsed: [String: [String]] { didSet { UserDefaults.standard.set(collapsed, forKey: "agents.collapsed") } }
    var showAll: Set<String> = []
    var models: [String: [Agents.ModelInfo]] = [:]
    var convs: [String: Agents.Conversation] = [:]
    var current: String?
    var draft: Agents.Draft { didSet { saveDraft() } }
    var search = ""
    var inputs: [String: String] = [:]
    var attachments: [Agents.Attachment] = []
    var claudeCmds: [String: [Agents.SlashCommand]] = [:]
    var lockPrompt: Agents.LockPrompt?
    var focusToken = 0
    var showList = true
    var showInfo = false
    var planOpen = true
    var sheet: Agents.Sheet?
    var accounts: [String: Agents.AccountsInfo] = [:]
    var accountsLoading: Set<String> = []
    var accountsError: [String: String] = [:]
    /// 退出登录 / 移除账户（确认对话框）
    var signingOut: Agents.Account?
    var removing: Agents.Account?
    /// Antigravity 的模式 / 模型 / 推理强度：来自最近一个会话（按机器），新对话的菜单用
    var acpOptions: [String: (modes: [Agents.Mode], models: [Agents.ModelInfo], efforts: [(id: String, name: String)])] = [:]
    var showFileImporter = false
    var importImages = false
    var pickingFolder = false
    var renaming: Agents.Renaming?
    var deleting: Agents.Chat?

    @ObservationIgnored private var streams: [String: AgentsSSE] = [:]
    @ObservationIgnored private var lastSeen: [String: Date] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private var dirCache: [String: Agents.DirListing] = [:]

    private init() {
        let d = UserDefaults.standard
        target = d.string(forKey: "agents.target") ?? "local"
        engine = Agents.Engine(d.string(forKey: "agents.engine"))
        if let data = d.data(forKey: "agents.draft"), let dr = try? JSONDecoder().decode(Agents.Draft.self, from: data) {
            draft = dr
        } else {
            draft = Agents.Draft()
        }
        collapsed = d.dictionary(forKey: "agents.collapsed") as? [String: [String]] ?? [:]
        if draft.cwd == "~" { draft.cwd = "" }  // 旧版默认的家目录 -> 不选项目（未分类）
        // 调试（截图用）：-agentsEngine codex 启动时切到某个 agent
        if let e = d.string(forKey: "agentsEngine"), let eng = Agents.Engine(rawValue: e) { engine = eng }
    }

    private func saveDraft() {
        if let data = try? JSONEncoder().encode(draft) { UserDefaults.standard.set(data, forKey: "agents.draft") }
    }

    // MARK: 当前

    var conv: Agents.Conversation? { current.flatMap { convs[$0] } }
    var curEngine: Agents.Engine { conv?.s.engine ?? engine }
    var curTarget: String { conv?.s.target ?? target }
    var inputKey: String { current ?? "new" }
    var input: String {
        get { inputs[inputKey] ?? "" }
        set { inputs[inputKey] = newValue }
    }

    func draftMode(_ e: Agents.Engine) -> String { draft.mode[e.rawValue] ?? e.defaultMode }
    func draftModel(_ e: Agents.Engine) -> String { draft.model[e.rawValue] ?? "" }
    func draftEffort(_ e: Agents.Engine) -> String { draft.effort[e.rawValue] ?? "" }

    var curMode: String { conv?.s.mode ?? draftMode(engine) }
    var curModel: String { conv.map { $0.s.model ?? "" } ?? draftModel(engine) }
    var curEffort: String { conv.map { $0.s.effort ?? "" } ?? draftEffort(engine) }
    var curModels: [Agents.ModelInfo] {
        if curEngine == .antigravity {
            if let c = conv, !c.acpModels.isEmpty { return c.acpModels }
            if let o = acpOptions[curTarget], !o.models.isEmpty { return o.models }
        }
        return models["\(curTarget)|\(curEngine.rawValue)"] ?? []
    }
    var curModelInfo: Agents.ModelInfo? { Agents.findModel(curModels, curModel) }
    var curEfforts: [String] {
        if curEngine == .antigravity { return acpEffortList.map(\.id) }
        return (curModelInfo ?? curModels.first { $0.id.isEmpty || $0.isDefault })?.efforts ?? []
    }
    /// Antigravity 的推理强度（id + 名称）
    var acpEffortList: [(id: String, name: String)] {
        if let c = conv, !c.acpEfforts.isEmpty { return c.acpEfforts }
        return acpOptions[curTarget]?.efforts ?? []
    }
    func effortTitle(_ e: String?) -> String {
        if curEngine == .antigravity, let x = acpEffortList.first(where: { $0.id == e }) { return x.name }
        return Agents.effortTitle(e)
    }
    /// 当前 agent 的权限模式（Antigravity 用会话提供的列表）
    var curModes: [Agents.Mode] {
        if curEngine == .antigravity {
            if let c = conv, !c.acpModes.isEmpty { return c.acpModes }
            if let o = acpOptions[curTarget], !o.modes.isEmpty { return o.modes }
        }
        return Agents.modes(curEngine)
    }
    var curModeInfo: Agents.Mode { Agents.mode(curEngine, curMode, in: curModes) }
    /// 当前对话（或新对话）用的账户
    var curAccount: Agents.Account? {
        if let c = conv, let id = c.s.account, let a = accounts[c.s.target]?.accounts.first(where: { $0.id == id }) { return a }
        return activeAccount(curEngine, curTarget)
    }
    var isRunning: Bool { conv?.s.isBusy ?? false }

    func sideKey(_ t: String? = nil, _ e: Agents.Engine? = nil) -> String { "\(t ?? target)|\((e ?? engine).rawValue)" }
    /// 当前机器 + 当前助手的侧栏（nil = 还在加载）
    var sidebar: Agents.Sidebar? { side[sideKey()] }
    var home: String { sidebar?.home ?? targets.first { $0.id == target }?.home ?? "" }

    func chat(_ key: String) -> Agents.Chat? { sidebar?.allChats.first { $0.id == key } }

    /// 当前对话在侧栏里的那一行（改名、归档等用）
    var convChat: Agents.Chat? { conv.flatMap { c in sidebar?.allChats.first { $0.id == Agents.Chat.key(c.s) || $0.sid == c.s.id } } }

    /// 项目的绝对路径 -> 草稿里用的 ~ 路径
    func draftPath(_ p: String) -> String { AgentsFmt.tilde(p, home: home) }

    /// 文件夹在侧栏里的名字（项目的自定名，否则最后一段）
    func folderName(_ cwd: String) -> String {
        if cwd.isEmpty { return String(localized: "No Project") }
        let abs = cwd == "~" || cwd.hasPrefix("~/") ? home + cwd.dropFirst() : cwd
        return sidebar?.projects.first { $0.path == abs }?.name ?? AgentsFmt.base(cwd)
    }

    // MARK: 启动 / 轮询

    func start() async {
        if !started {
            started = true
            Task { await loadAccounts(target) }
            await loadSessions()
            if let id = UserDefaults.standard.string(forKey: "agentsOpen"), let s = sessions.first(where: { $0.id == id }) {
                open(s)
            }
            Task { await loadTargets() }
            Task {
                await loadSidebar()
                // 调试（截图用）：-agentsResume <对话 id> 启动时像单击侧栏那一行一样打开它
                if let k = UserDefaults.standard.string(forKey: "agentsResume"), let c = chat(k) { openChat(c) }
            }
            Task { await loadModels(target, engine) }
            Task { await poll() }
            // 调试（截图用）：-agentsSheet usage|accounts|login 启动时打开表单
            if let sh = UserDefaults.standard.string(forKey: "agentsSheet") {
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    switch sh {
                    case "usage": sheet = .usage
                    case "accounts": sheet = .accounts
                    case "login": sheet = .signIn(Agents.SignInRequest(engine: engine.hasAccounts ? engine : .claude, target: target))
                    case "review": sheet = .review
                    case "info": showInfo = true
                    case "archive", "archive-select", "archive-confirm":  // 归档；-select 选中前两个，-confirm 再打开删除确认
                        openArchive()
                        guard sh != "archive" else { break }
                        try? await Task.sleep(for: .seconds(1.5))
                        let items = archive[target]?.items ?? []
                        archiveSelection = Set(items.prefix(2).map(\.id))
                        if sh == "archive-confirm" { archiveDeleting = Agents.ArchiveDeletion(items: Array(items.prefix(2)), all: false) }
                    default: break
                    }
                }
            }
        } else {
            await loadSessions()
        }
    }

    private func poll() async {
        var tick = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            tick += 1
            await loadSessions()
            await loadSidebar()
            if tick % 6 == 0 { await loadTargets() }
            // 看门狗：服务器每 15 秒发 ping；40 秒没收到任何东西就认为连接已悄悄断开，重连
            for (id, t) in lastSeen where Date().timeIntervalSince(t) > 40 {
                drop(id)
                if current == id { connect(id) }
            }
        }
    }

    func refreshAll() {
        Task {
            await loadSessions()
            await loadTargets()
            await loadSidebar(refresh: true)
            if showArchive { await loadArchive() }
            await loadAccounts(target, refresh: true)
        }
    }

    func loadTargets() async {
        guard let j = try? await AgentsAPI.get("/api/agents") else { return }
        let list = j.array.map(Agents.Target.init)
        if !list.isEmpty { targets = list }
        if !targets.contains(where: { $0.id == target }) { target = "local" }
    }

    func loadSessions() async {
        guard let j = try? await AgentsAPI.get("/agents/api/sessions") else { return }
        var list = j.array.map(Agents.Summary.init)
        for i in list.indices {
            if let c = convs[list[i].id] {
                if !list[i].title.isEmpty && list[i].title != c.s.title { c.s.title = list[i].title }
                list[i].status = c.s.status
                if list[i].title.isEmpty { list[i].title = c.s.title }
            }
        }
        // 新建后服务器还没列出来的会话：留着
        for s in sessions where !list.contains(where: { $0.id == s.id }) && convs[s.id] != nil && Date().timeIntervalSince1970 - s.created < 10 {
            list.insert(s, at: 0)
        }
        if list != sessions { sessions = list }
        sessionsLoaded = true
    }

    /// 侧栏：服务器把会话和历史合并、按项目分好组，这里只存下来显示
    func loadSidebar(refresh: Bool = false, _ t: String? = nil, _ e: Agents.Engine? = nil) async {
        let t = t ?? target, e = e ?? engine
        let k = sideKey(t, e)
        do {
            let j = try await AgentsAPI.get("/agents/api/sidebar?target=\(AgentsAPI.q(t))&engine=\(e.rawValue)\(acctQuery(e, t))\(refresh ? "&refresh=1" : "")")
            let d = Agents.Sidebar(j)
            side[k] = d
            sideFailed.remove(k)
        } catch {
            if side[k] == nil { sideFailed.insert(k) }
        }
    }

    func loadModels(_ t: String, _ e: Agents.Engine, force: Bool = false) async {
        let key = "\(t)|\(e.rawValue)"
        if models[key] != nil && !force { return }
        if let j = try? await AgentsAPI.get("/agents/api/models?target=\(AgentsAPI.q(t))&engine=\(e.rawValue)\(acctQuery(e, t))") {
            let list = j.array.map(Agents.ModelInfo.init)
            models[key] = e == .antigravity ? Agents.normalizeAcpModels(list) : list
        } else {
            models[key] = []
        }
    }

    func dirs(_ t: String, _ path: String) async -> Agents.DirListing {
        let k = t + "|" + path
        if let d = dirCache[k] { return d }
        do {
            let j = try await AgentsAPI.get("/agents/api/dirs?target=\(AgentsAPI.q(t))&path=\(AgentsAPI.q(path))")
            let d = Agents.DirListing(j)
            dirCache[k] = d
            return d
        } catch {
            return Agents.DirListing(error: error.localizedDescription, path: path)
        }
    }

    // MARK: 选择 / 打开

    /// 打开侧栏里的一个对话：已在 Spark 里打开的直接切过去，否则从历史恢复（用它自己的账户）
    func openChat(_ c: Agents.Chat) {
        if let sid = c.sid, let s = sessions.first(where: { $0.id == sid }) { open(s); return }
        if c.hid != nil { Task { await resume(c) } }
    }

    func setTarget(_ t: String) {
        guard t != target else { return }
        target = t
        if !engine.available(on: t) { engine = .claude }
        archiveSelection = []
        Task { await loadSidebar() }
        if showArchive { Task { await loadArchive() } }
        Task { await loadModels(target, engine) }
        Task { await loadAccounts(t) }
    }

    /// 切换 agent（工具栏分段控件）：显示这个 agent 的新对话和它在当前机器上的对话列表
    func setEngine(_ e: Agents.Engine) {
        guard e != engine else { return }
        engine = e
        if !e.available(on: target) { target = "local" }
        if let c = conv, c.s.engine != e { current = nil }
        showInfo = false
        focusToken += 1
        Task { await loadSidebar() }
        Task { await loadModels(target, engine) }
        if accounts[target] == nil { Task { await loadAccounts(target) } }
    }

    /// 新对话：默认不选项目（未分类）；keepFolder = 保留已选的目录（"New Chat Here"、/clear）
    func newChat(keepFolder: Bool = false) {
        if !keepFolder { draft.cwd = "" }
        current = nil
        showArchive = false
        focusToken += 1
    }

    func open(_ s: Agents.Summary) {
        // 打开的对话属于别的 agent / 机器：列表跟过去
        if s.engine != engine || s.target != target {
            engine = s.engine
            target = s.target
            Task { await loadSidebar() }
            if accounts[s.target] == nil { Task { await loadAccounts(s.target) } }
        }
        current = s.id
        showArchive = false
        if convs[s.id] == nil {
            let c = Agents.Conversation(s)
            c.onClaudeCommands = { [weak self] cmds in self?.claudeCmds[s.target] = cmds }
            c.onAcpOptions = { [weak self] c in
                guard !c.acpModes.isEmpty || !c.acpModels.isEmpty else { return }
                self?.acpOptions[c.s.target] = (c.acpModes, c.acpModels, c.acpEfforts)
            }
            convs[s.id] = c
        }
        if !sessions.contains(where: { $0.id == s.id }) { sessions.insert(s, at: 0) }
        connect(s.id)
        Task { await loadModels(s.target, s.engine) }
        focusToken += 1
    }

    // MARK: 事件流

    private func connect(_ id: String) {
        guard streams[id] == nil, let c = convs[id] else { return }
        let url = AgentsAPI.url("/agents/api/sessions/\(id)/events?since=\(c.events)")
        let sse = AgentsSSE(url: url) { [weak self] items in self?.handle(id, items) }
        streams[id] = sse
        lastSeen[id] = Date()
        sse.start()
    }

    private func drop(_ id: String) {
        streams[id]?.stop()
        streams[id] = nil
        lastSeen[id] = nil
    }

    private func handle(_ id: String, _ items: [AgentsSSE.Item]) {
        guard let c = convs[id], streams[id] != nil else { return }
        lastSeen[id] = Date()
        var changed = false
        for it in items {
            switch it {
            case .hello(let d):
                let n = d["n"].int ?? 0
                c.s.merge(d)
                AgentsExtras.hello(id, n)
                if n > c.events + 200 { c.catchTo = n }
                maybeRevive(c)
                changed = true
            case .caught(let n):
                if n > c.events { c.events = n }
                if c.catchTo > 0 && c.events >= c.catchTo { c.catchTo = 0 }
                changed = true
            case .ping(let d):
                if let n = d["n"].int, n > c.events {  // 漏收了事件：重新拉
                    drop(id); connect(id); return
                }
                if let st = d["status"].str, st != c.s.status { c.s.status = st; changed = true }
            case .message(let n, let e):
                if let n, n <= c.events { continue }
                c.events = n ?? c.events + 1
                if !AgentsExtras.willApply(c, e) { c.apply(e) }
                AgentsExtras.didApply(c)
                if c.catchTo > 0 && c.events >= c.catchTo { c.catchTo = 0 }
                changed = true
            case .closed:
                drop(id)
                c.catchTo = 0
                c.version += 1
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    if convs[id] != nil, current == id, sessions.contains(where: { $0.id == id }) { connect(id) }
                }
                return
            }
        }
        if changed {
            c.version += 1
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                if sessions[i].status != c.s.status { sessions[i].status = c.s.status }
                if !c.s.title.isEmpty && sessions[i].title != c.s.title { sessions[i].title = c.s.title }
            }
        }
    }

    /// 打开已断开的会话时自动重连（服务端从对话记录重建）。只对停留在当前的会话做，避免方向键扫过列表时把每个都拉起来。
    private func maybeRevive(_ c: Agents.Conversation) {
        guard ["disconnected", "error"].contains(c.s.status), c.s.nativeID != nil, !c.reviving else { return }
        let id = c.s.id
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard current == id, !c.reviving, ["disconnected", "error"].contains(c.s.status) else { return }
            await revive(c)
        }
    }

    func revive(_ c: Agents.Conversation, force: Bool = false) async {
        c.reviving = true
        if force { Toasts.shared.show(String(localized: "Taking over…"), seconds: 8) }
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/revive", force ? ["force": true] : [:])
            if r["locked"].bool == true {
                if force { Toasts.shared.show(r["message"].str ?? "Locked", error: true, seconds: 6) }
                else {
                    lockPrompt = Agents.LockPrompt(title: c.s.title.isEmpty ? (c.s.nativeID ?? "") : c.s.title, holders: r["holders"].array) { [weak self] in
                        Task { await self?.revive(c, force: true) }
                    }
                }
            }
        } catch {
            Toasts.shared.show(String(localized: "Could not reconnect: ") + error.localizedDescription, error: true, seconds: 6)
        }
        c.reviving = false
    }

    // MARK: 发送

    func send() async {
        var typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.hasPrefix("/") && attachments.isEmpty {
            switch await runCommand(typed) {
            case .handled: input = ""; return
            case .replace(let s): typed = s
            case .passthrough: break
            }
        }
        let atts = attachments.filter { $0.err == nil }
        if atts.contains(where: { $0.path == nil }) { Toasts.shared.show(String(localized: "Wait for uploads to finish")); return }
        if let wrong = atts.first(where: { $0.target != curTarget }) {
            Toasts.shared.show("\(wrong.name) was uploaded to another machine; remove it and upload again", error: true, seconds: 5)
            return
        }
        if typed.isEmpty && atts.isEmpty {
            if isRunning { await interrupt() }
            return
        }
        let text = atts.isEmpty ? typed
            : "\(typed.isEmpty ? "Please look at the attached files." : typed)\n\nAttached files (temporary uploads, deleted after 24 h):\n" + atts.compactMap { $0.path.map { "- " + $0 } }.joined(separator: "\n")
        let keptAtts = attachments, keptKey = inputKey
        attachments = []
        input = ""
        do {
            if let c = conv {
                try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/send", ["text": text])
            } else {
                let e = engine
                var body: [String: Any] = ["engine": e.rawValue, "target": target, "cwd": draft.cwd, "mode": draftMode(e)]
                body["model"] = draftModel(e)
                body["effort"] = draftEffort(e)
                if let a = activeAccount(e, target) { body["account"] = a.id }
                let s = Agents.Summary(try await AgentsAPI.post("/agents/api/sessions", body))
                open(s)
                Task { await loadSidebar() }
                try await waitReady(s.id)
                try await AgentsAPI.post("/agents/api/sessions/\(s.id)/send", ["text": text])
                if convs[s.id]?.s.title.isEmpty == true { convs[s.id]?.s.title = String(text.prefix(120)) }
            }
        } catch {
            Toasts.shared.error(error)
            inputs[keptKey] = typed
            attachments = keptAtts
        }
    }

    private func waitReady(_ id: String) async throws {
        for _ in 0..<300 {
            if let c = convs[id], c.s.status != "starting" {
                if c.s.status == "error" { throw SparkError.http(0, c.s.error ?? "failed to start") }
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    func interrupt() async {
        guard let c = conv else { return }
        do { try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/control", ["action": "interrupt"]) } catch { Toasts.shared.error(error) }
    }

    func control(_ c: Agents.Conversation, _ body: [String: Any]) async throws {
        try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/control", body)
    }

    func resolvePerm(_ b: Agents.Block, _ decision: String, extra: [String: Any] = [:]) {
        guard let p = b.perm, let c = [conv, AgentsQuickQuestion.shared.conv].compactMap({ $0 }).first(where: { $0.blockByKey["p" + p.ridKey] === b }) else { return }
        Task {
            var body: [String: Any] = ["action": "permission", "request_id": p.rid.any, "decision": decision]
            for (k, v) in extra { body[k] = v }
            do { try await control(c, body) } catch { Toasts.shared.error(error) }
        }
    }

    func sendAnswers(_ b: Agents.Block) {
        guard let p = b.perm else { return }
        if p.engine == .claude {
            var input = p.input.object.mapValues(\.any)
            input["answers"] = b.sel
            resolvePerm(b, "allow", extra: ["input": input])
        } else {
            resolvePerm(b, "answer", extra: ["answers": b.sel])
        }
    }

    // MARK: 设置（模式 / 模型 / 推理）

    func setMode(_ m: String) {
        if let c = conv {
            Task {
                do { try await control(c, ["action": "mode", "mode": m]); c.s.mode = m; c.version += 1 } catch { Toasts.shared.error(error) }
            }
        } else {
            draft.mode[engine.rawValue] = m
        }
    }

    func setModel(_ m: String) {
        if let c = conv {
            Task {
                do {
                    try await control(c, ["action": "model", "model": m])
                    c.s.model = m.isEmpty ? nil : m
                    if !m.isEmpty { c.model = m }
                    c.version += 1
                } catch { Toasts.shared.error(error) }
            }
        } else {
            draft.model[engine.rawValue] = m
        }
    }

    func setEffort(_ e: String) {
        if let c = conv {
            Task {
                do { try await control(c, ["action": "effort", "effort": e]); c.s.effort = e.isEmpty ? nil : e; c.version += 1 } catch { Toasts.shared.error(error) }
            }
        } else {
            draft.effort[engine.rawValue] = e
        }
    }

    // MARK: 恢复 / 关闭 / 删除 / 重命名

    func resume(_ c: Agents.Chat, force: Bool = false) async {
        guard let hid = c.hid else { return }
        Toasts.shared.show(String(localized: force ? "Taking over…" : "Opening conversation…"), seconds: force ? 8 : 2.6)
        let e = c.engine
        var body: [String: Any] = ["engine": e.rawValue, "target": target, "cwd": c.cwd ?? "~", "resume": hid, "title": c.title,
                                   "force": force, "mode": draftMode(e)]
        body["model"] = draftModel(e)
        body["effort"] = draftEffort(e)
        if e.hasAccounts, let a = c.account ?? activeAccount(e, target)?.id { body["account"] = a }
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions", body)
            if r["locked"].bool == true {
                lockPrompt = Agents.LockPrompt(title: c.displayTitle, holders: r["holders"].array) { [weak self] in
                    Task { await self?.resume(c, force: true) }
                }
                return
            }
            if let sid = r["session"].str, let ex = sessions.first(where: { $0.id == sid }) { open(ex); return }
            open(Agents.Summary(r))
            await loadSidebar()
        } catch {
            Toasts.shared.error(error)
        }
    }

    func close(_ id: String) async {
        _ = try? await AgentsAPI.post("/agents/api/sessions/\(id)/close")
        drop(id)
        convs[id] = nil
        sessions.removeAll { $0.id == id }
        if current == id { current = nil }
        await loadSessions()
        await loadSidebar(refresh: true)
    }

    // MARK: 侧栏操作（数据都在服务器上，改完重新拉 /sidebar）

    /// 删除对话记录（只对没在 Spark 里打开的对话；文件夹和文件保留）
    func deleteChat(_ c: Agents.Chat) async {
        do {
            try await AgentsAPI.post("/agents/api/history/delete", c.ref(target))
            Toasts.shared.show(String(localized: "Conversation deleted"))
        } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    func renameChat(_ c: Agents.Chat) {
        renaming = Agents.Renaming(title: String(localized: "Rename Chat"), message: "", value: c.title, placeholder: String(localized: "Title")) { [weak self] t in
            await self?.renameChat(c, t)
        }
    }

    func renameChat(_ c: Agents.Chat, _ title: String) async {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await AgentsAPI.post("/agents/api/chats/rename", c.ref(target).merging(["title": t]) { $1 })
            if let sid = c.sid, let cv = convs[sid], !t.isEmpty { cv.s.title = t; cv.version += 1 }
            if let sid = c.sid, let i = sessions.firstIndex(where: { $0.id == sid }), !t.isEmpty { sessions[i].title = t }
        } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    /// 当前对话改名：有原生 id 的走 /chats/rename（所有客户端一致），刚开始的会话直接告诉 agent
    func renameCurrent() {
        guard let c = conv else { return }
        if let ch = convChat, ch.hid != nil { renameChat(ch); return }
        renaming = Agents.Renaming(title: String(localized: "Rename Chat"), message: "", value: c.s.title, placeholder: String(localized: "Title")) { [weak self] t in
            await self?.rename(c.s, t)
        }
    }

    func setArchived(_ c: Agents.Chat, _ on: Bool) async {
        do {
            try await AgentsAPI.post("/agents/api/archive/set", c.ref(target).merging(["archived": on]) { $1 })
            Toasts.shared.show(String(localized: on ? "Moved to the archive" : "Restored"))
        } catch { Toasts.shared.error(error); return }
        if !on, var a = archive[target] { a.items.removeAll { $0.id == c.id }; archive[target] = a; archiveSelection.remove(c.id) }
        await loadSidebar()
    }

    func renameProject(_ p: Agents.Project) {
        let t = target
        renaming = Agents.Renaming(title: String(localized: "Rename Project"), message: AgentsFmt.tilde(p.path, home: home),
                                   value: p.named ? p.name : "", placeholder: AgentsFmt.tilde(p.path, home: home)) { [weak self] name in
            do { try await AgentsAPI.post("/agents/api/projects/rename", ["target": t, "path": p.path, "name": name]) } catch { Toasts.shared.error(error) }
            await self?.loadSidebar()
        }
    }

    func addProject(_ path: String) async {
        do {
            try await AgentsAPI.post("/agents/api/projects/add", ["target": target, "path": path])
            Toasts.shared.show(String(localized: "Project added"))
        } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    func removeProject(_ p: Agents.Project) async {
        do { try await AgentsAPI.post("/agents/api/projects/remove", ["target": target, "path": p.path]) } catch { Toasts.shared.error(error) }
        await loadSidebar()
    }

    func newChat(in p: Agents.Project) {
        draft.cwd = draftPath(p.path)
        newChat(keepFolder: true)
    }

    func isCollapsed(_ key: String) -> Bool { (collapsed[target] ?? []).contains(key) }

    func setCollapsed(_ key: String, _ on: Bool) {
        var l = collapsed[target] ?? []
        l.removeAll { $0 == key }
        if on { l.append(key) }
        collapsed[target] = l.isEmpty ? nil : l
    }

    // MARK: 归档（右边）：这台机器上所有助手的归档对话；可恢复、删除所选或全部

    func openArchive() {
        showArchive = true
        current = nil
        archiveSelection = []
        showInfo = false
        Task { await loadArchive() }
    }

    func loadArchive() async {
        let t = target
        do { archive[t] = Agents.Archive(try await AgentsAPI.get("/agents/api/archive?target=\(AgentsAPI.q(t))")) }
        catch { archive[t] = Agents.Archive(error: error.localizedDescription) }
        if let a = archive[t] { archiveSelection.formIntersection(a.items.map(\.id)) }
    }

    func deleteArchived(_ d: Agents.ArchiveDeletion) async {
        let t = target
        var body: [String: Any] = ["target": t]
        if d.all { body["all"] = true } else {
            body["items"] = d.items.map { c -> [String: Any] in
                var x: [String: Any] = ["engine": c.engine.rawValue, "id": c.hid ?? ""]
                if let a = c.account { x["account"] = a }
                return x
            }
        }
        do {
            let r = try await AgentsAPI.post("/agents/api/archive/delete", body)
            let skipped = r["skipped"].array
            var msg = "Deleted \(r["deleted"].array.count)"
            if let first = skipped.first { msg += " · \(skipped.count) skipped: " + (first["reason"].str ?? "") }
            Toasts.shared.show(msg, seconds: skipped.isEmpty ? 2.6 : 6)
        } catch { Toasts.shared.error(error) }
        archiveSelection = []
        await loadArchive()
        await loadSidebar()
    }

    func rename(_ s: Agents.Summary, _ title: String) async {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let c = convs[s.id] ?? openConvForControl(s) else { return }
        do {
            try await control(c, ["action": "rename", "title": t])
            c.s.title = t
            if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i].title = t }
            Toasts.shared.show(String(localized: "Renamed"))
        } catch {
            Toasts.shared.error(error)
        }
        await loadSidebar()
    }

    private func openConvForControl(_ s: Agents.Summary) -> Agents.Conversation? {
        let c = Agents.Conversation(s)
        convs[s.id] = c
        return c
    }

    // MARK: 斜杠命令

    func commandList(_ q: String) -> [Agents.SlashCommand] {
        let eng = curEngine
        let own = Agents.commands.filter { $0.engines == nil || $0.engines!.contains(eng) }
            .map { Agents.SlashCommand(name: $0.name, aliases: $0.aliases, arg: $0.arg, detail: $0.detail, tag: "Spark") }
        let nat: [Agents.SlashCommand] = eng == .claude
            ? ((conv?.cmds.isEmpty == false ? conv!.cmds : claudeCmds[curTarget]) ?? []).filter { n in !own.contains { $0.name == n.name } }
            : eng == .antigravity ? (conv?.cmds ?? []).filter { n in !own.contains { $0.name == n.name } } : []
        let q = q.lowercased()
        func score(_ x: Agents.SlashCommand) -> Int {
            if x.name.hasPrefix(q) { return 0 }
            if x.aliases.contains(where: { $0.hasPrefix(q) }) { return 1 }
            if x.name.contains(q) { return 2 }
            if x.detail.lowercased().contains(q) { return 3 }
            return 9
        }
        var hit = (own + nat).map { (score($0), $0) }.filter { $0.0 < 9 }
        if hit.contains(where: { $0.0 < 3 }) { hit = hit.filter { $0.0 < 3 } }
        return hit.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }.map(\.element.1).prefix(40).map { $0 }
    }

    private func needConv() -> Agents.Conversation? {
        if let c = conv { return c }
        Toasts.shared.show(String(localized: "Start the conversation first (send a message)"))
        return nil
    }

    private func note(_ c: Agents.Conversation, _ head: String, _ text: String) {
        AgentsExtras.note(c, head, text)   // 旁问卡片（Side Notes），不进对话正文
    }

    func runCommand(_ text: String) async -> Agents.CmdResult {
        guard let m = text.range(of: #"^/([\w:.-]+)(?:\s+([\s\S]*))?$"#, options: .regularExpression) else { return .passthrough }
        let body = String(text[m].dropFirst())
        let name = String(body.prefix { !$0.isWhitespace }).lowercased()
        let arg = body.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let eng = curEngine
        guard let cmd = Agents.commands.first(where: { $0.name == name || $0.aliases.contains(name) }),
              cmd.engines == nil || cmd.engines!.contains(eng) else {
            if eng == .claude || (eng == .antigravity && conv?.cmds.contains(where: { $0.name == name }) == true) { return .passthrough }
            Toasts.shared.show("Unknown command /\(name) — type / to see the list", error: true, seconds: 4)
            return .handled
        }
        do {
            switch cmd.name {
            case "help":
                guard let c = needConv() else { return .handled }
                let rows = Agents.commands.filter { $0.engines == nil || $0.engines!.contains(eng) }
                    .map { "| `/\($0.name)\($0.arg.isEmpty ? "" : " " + $0.arg)` | \($0.detail) |" }
                var txt = "| Command | What it does |\n|---|---|\n" + rows.joined(separator: "\n")
                if eng == .claude {
                    let nat = (c.cmds.isEmpty ? claudeCmds[c.s.target] ?? [] : c.cmds).filter { n in !Agents.commands.contains { $0.name == n.name } }
                    if !nat.isEmpty { txt += "\n\n**Claude Code commands & skills (passed through)**\n\n" + nat.map { "`/\($0.name)`" }.joined(separator: " ") }
                }
                note(c, "/help", txt)
            case "btw":
                guard let c = needConv() else { return .handled }
                if arg.isEmpty { Toasts.shared.show("Usage: /btw <question>"); return .handled }
                try await control(c, ["action": "btw", "q": arg])
            case "clear":
                if let c = conv {
                    let e = c.s.engine
                    target = c.s.target
                    engine = e
                    draft.cwd = convChat?.unfiled == true ? "" : (c.info.cwd ?? c.s.cwd)
                    draft.model[e.rawValue] = c.s.model ?? ""
                    draft.mode[e.rawValue] = c.s.mode
                    draft.effort[e.rawValue] = c.s.effort ?? ""
                }
                newChat(keepFolder: conv != nil)
            case "model":
                await loadModels(curTarget, eng)
                if arg.isEmpty { listChoices("/model", curModels.map { "`\($0.id.isEmpty ? "default" : $0.id)` — \($0.name)" }); return .handled }
                let a = arg.lowercased()
                let ms = curModels
                let hit = ms.first { [$0.id, $0.name, $0.resolved ?? ""].contains { $0.lowercased() == a } }
                    ?? ms.first { [$0.id, $0.name, $0.resolved ?? ""].contains { $0.lowercased().contains(a) } }
                let v = hit?.id ?? arg
                setModel(v)
                Toasts.shared.show("Model: \(hit?.name ?? v)")
            case "mode":
                let modes = curModes
                if arg.isEmpty { listChoices("/mode", modes.map { "`\($0.id)` — \($0.title)" }); return .handled }
                let a = arg.lowercased()
                guard let md = modes.first(where: { $0.id.lowercased() == a || $0.title.lowercased() == a })
                        ?? modes.first(where: { $0.id.lowercased().contains(a) || $0.title.lowercased().contains(a) }) else {
                    Toasts.shared.show("No match for “\(arg)”", error: true); return .handled
                }
                setMode(md.id)
                Toasts.shared.show(md.title)
            case "effort":
                if arg.isEmpty { listChoices("/effort", ["default"] + curEfforts.map { "`\($0)` — \(effortTitle($0))" }); return .handled }
                var v = ["default", "auto"].contains(arg.lowercased()) ? "" : arg.lowercased()
                if let hit = curEfforts.first(where: { $0.lowercased() == v || effortTitle($0).lowercased() == v }) { v = hit }
                setEffort(v)
                Toasts.shared.show(v.isEmpty ? "Default effort" : effortTitle(v))
            case "stop": await interrupt()
            case "compact":
                if eng == .claude || eng == .antigravity { return .passthrough }
                guard let c = needConv() else { return .handled }
                try await control(c, ["action": "compact"])
                Toasts.shared.show("Compacting…")
            case "review":
                if eng == .claude { return .replace("/code-review" + (arg.isEmpty ? "" : " " + arg)) }
                if eng == .opencode || eng == .antigravity { return .replace(arg.isEmpty ? "Review the uncommitted changes in this repository (git diff). Report bugs, risks and suggested fixes; don't change files." : arg) }
                guard let c = needConv() else { return .handled }
                try await control(c, ["action": "review", "instructions": arg])
            case "init": return .replace(Agents.codexInit)
            case "status":
                guard let c = needConv() else { return .handled }
                let s = c.s
                var kv: [(String, String)] = [("Agent", s.engine.title + (c.info.version.map { " " + $0 } ?? "")), ("Machine", Agents.targetName(s.target)),
                                              ("Folder", c.info.cwd ?? s.cwd), ("Model", c.model ?? s.model ?? "Default model"),
                                              ("Effort", effortTitle(s.effort)), ("Mode", curModeInfo.title),
                                              ("Status", Agents.statusTitle(s.status)), ("Session", c.info.session ?? s.nativeID ?? "–")]
                if let x = c.contextUse { kv.append(("Context", "\(AgentsFmt.n(x.used)) / \(AgentsFmt.n(x.max)) (\(String(format: "%.1f", x.used / x.max * 100))%)")) }
                note(c, "/status", kv.map { "- **\($0.0)**: \($0.1.replacingOccurrences(of: "*", with: "\\*").replacingOccurrences(of: "_", with: "\\_"))" }.joined(separator: "\n"))
            case "cost":
                guard let c = needConv() else { return .handled }
                let tu = c.tokenUsage["total"]
                let rows: [(String, String)] = c.s.engine == .codex && !tu.isNull
                    ? [("Input", AgentsFmt.n(tu["inputTokens"].double)), ("Cached input", AgentsFmt.n(tu["cachedInputTokens"].double)),
                       ("Output", AgentsFmt.n(tu["outputTokens"].double)), ("Reasoning", AgentsFmt.n(tu["reasoningOutputTokens"].double))]
                    : [("Cost", c.usage.cost.map { String(format: "$%.3f", $0) } ?? "–"), ("Last turn input", AgentsFmt.n(c.usage.input)),
                       ("Last turn output", AgentsFmt.n(c.usage.output)), ("Cache read", AgentsFmt.n(c.usage.cacheRead)), ("Cache write", AgentsFmt.n(c.usage.cacheWrite))]
                note(c, "/cost", rows.map { "- **\($0.0)**: \($0.1)" }.joined(separator: "\n"))
            case "context":
                guard let c = needConv() else { return .handled }
                if let x = c.contextUse { note(c, "/context", "**\(AgentsFmt.n(x.used)) / \(AgentsFmt.n(x.max))** (\(String(format: "%.1f", x.used / x.max * 100))%)") }
                else { note(c, "/context", "No usage reported yet.") }
            case "rename":
                guard let c = needConv() else { return .handled }
                if arg.isEmpty { renameCurrent(); return .handled }
                await rename(c.s, arg)
            case "export":
                guard let c = needConv() else { return .handled }
                exportMarkdown(c)
            case "copy":
                guard let c = needConv() else { return .handled }
                let r = c.lastReply
                if r.isEmpty { Toasts.shared.show("No reply to copy yet"); return .handled }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(Agents.cleanCmdTags(r), forType: .string)
                Toasts.shared.show("Copied the last reply")
            case "track":
                guard let c = needConv() else { return .handled }
                await AgentsJobs.shared.slash(c, arg)
            case "diff": sheet = .review
            case "todos": planOpen = true; if needConv()?.todos == nil && conv?.codexPlan == nil { Toasts.shared.show("No plan yet") }
            case "info": showInfo = true
            case "resume": showList = true
            case "attach": showFileImporter = true
            case "exit":
                guard let c = needConv() else { return .handled }
                await close(c.s.id)
            default: return .passthrough
            }
        } catch {
            Toasts.shared.error(error)
        }
        return .handled
    }

    private func listChoices(_ head: String, _ items: [String]) {
        if let c = conv { note(c, head, items.map { "- " + $0 }.joined(separator: "\n")) }
        else { Toasts.shared.show("Use the menus below the message box") }
    }

    func exportMarkdown(_ c: Agents.Conversation) {
        var lines = ["# \(c.s.title.isEmpty ? "Spark Agents chat" : c.s.title)", "",
                     "- \(c.s.engine.title) · \(Agents.targetName(c.s.target)) · \(c.info.cwd ?? c.s.cwd)",
                     "- \(Date().formatted(date: .abbreviated, time: .shortened))", ""]
        for b in c.blocks {
            switch b.kind {
            case .user: lines += ["## User", "", Agents.cleanCmdTags(b.text), ""]
            case .text: lines += ["## Assistant", "", Agents.cleanCmdTags(b.text), ""]
            case .btw: lines += ["> **/btw** \(b.question)", ">"] + b.text.components(separatedBy: "\n").map { "> " + $0 } + [""]
            case .tools:
                for x in b.items { lines += ["```", "[\(x.name)] \(String(x.input.serialized().prefix(400)))", "```", ""] }
            default: break
            }
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        let base = (c.s.title.isEmpty ? "chat" : c.s.title).replacingOccurrences(of: #"[\\/:*?"<>|\s]+"#, with: "_", options: .regularExpression)
        panel.nameFieldStringValue = String(base.prefix(60)) + ".md"
        if panel.runModal() == .OK, let url = panel.url {
            do { try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8); Toasts.shared.show("Saved \(url.lastPathComponent)") }
            catch { Toasts.shared.error(error) }
        }
    }

    // MARK: 附件：上传到会话所在机器的临时目录（24 小时后删除），发送时把路径附在消息后

    func addFiles(_ urls: [URL]) {
        let t = curTarget
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            var a = Agents.Attachment(name: url.lastPathComponent, size: size, target: t)
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), size < 20_000_000 {
                a.thumb = NSImage(contentsOf: url)
            }
            attachments.append(a)
            let id = a.id
            Task {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var req = URLRequest(url: SparkAPI.url("/api/agents/upload?target=\(AgentsAPI.q(t))&name=\(AgentsAPI.q(a.name))"))
                req.httpMethod = "POST"
                req.setValue("1", forHTTPHeaderField: "X-Spark")
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                req.timeoutInterval = 600
                do {
                    let (data, resp) = try await AgentsAPI.session.upload(for: req, fromFile: url)
                    let j = AgentsJSON.parse(data) ?? .null
                    guard (resp as? HTTPURLResponse)?.statusCode == 200, let p = j["path"].str else {
                        throw SparkError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, j["error"].str ?? "")
                    }
                    if let i = attachments.firstIndex(where: { $0.id == id }) {
                        attachments[i].path = p
                        attachments[i].name = j["name"].str ?? attachments[i].name
                    }
                } catch {
                    if let i = attachments.firstIndex(where: { $0.id == id }) { attachments[i].err = error.localizedDescription }
                    Toasts.shared.show("Upload failed: \(error.localizedDescription)", error: true, seconds: 5)
                }
            }
        }
        focusToken += 1
    }

    /// 粘贴的图片：先写到临时文件再上传
    func addImageData(_ data: Data, ext: String) {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "-")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spark-agents-paste", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pasted-\(stamp).\(ext)")
        do { try data.write(to: url); addFiles([url]) } catch { Toasts.shared.error(error) }
    }

    func unattach(_ id: UUID) { attachments.removeAll { $0.id == id } }

    // MARK: 文件链接：经 /api/agents/file 下载会话所在机器上的文件

    func download(_ path: String) {
        let t = curTarget
        let cwd = conv.map { $0.info.cwd ?? $0.s.cwd } ?? "~"
        let p = Agents.MD.cleanPath(path)
        let qs = "target=\(AgentsAPI.q(t))&cwd=\(AgentsAPI.q(cwd))&path=\(AgentsAPI.q(p))"
        Task {
            do {
                let info = try await AgentsAPI.get("/api/agents/file?\(qs)&check=1")
                let name = info["name"].str ?? AgentsFmt.base(p)
                Toasts.shared.show("Downloading \(name)…")
                let (tmp, resp) = try await AgentsAPI.session.download(from: SparkAPI.url("/api/agents/file?\(qs)"))
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw SparkError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, "") }
                let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                var dest = dl.appendingPathComponent(resp.suggestedFilename ?? name)
                var k = 1
                let stem = dest.deletingPathExtension().lastPathComponent, ext = dest.pathExtension
                while FileManager.default.fileExists(atPath: dest.path) {
                    k += 1
                    dest = dl.appendingPathComponent("\(stem) \(k)" + (ext.isEmpty ? "" : ".\(ext)"))
                }
                try FileManager.default.moveItem(at: tmp, to: dest)
                Toasts.shared.show("Saved \(dest.lastPathComponent) to Downloads")
            } catch {
                Toasts.shared.show("Cannot download: \(error.localizedDescription)", error: true, seconds: 5)
            }
        }
    }
}
