import SwiftUI

/// 命名空间：Agents 页面自己的类型都放在这里，避免和其他功能撞名
enum Agents {}

// MARK: - 引擎 / 模式 / 推理强度（与网页版 MODES / I18N 一致）

extension Agents {
    enum Engine: String, CaseIterable, Identifiable, Sendable {
        case claude, codex, opencode, antigravity
        var id: String { rawValue }
        var title: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .opencode: "opencode"
            case .antigravity: "Antigravity"
            }
        }
        var shortTitle: String {
            switch self {
            case .claude: "Claude"
            case .codex: "Codex"
            case .opencode: "opencode"
            case .antigravity: "Antigravity"
            }
        }
        var symbol: String {
            switch self {
            case .claude: "asterisk"
            case .codex: "chevron.left.forwardslash.chevron.right"
            case .opencode: "terminal"
            case .antigravity: "atom"
            }
        }
        /// opencode 只在本机；其余三个在每台机器上都能用
        func available(on target: String) -> Bool { self != .opencode || target == "local" }
        /// opencode 没有账户（提供商在 opencode 里配置）
        var hasAccounts: Bool { self != .opencode }
        var defaultMode: String {
            switch self {
            case .claude: "default"
            case .codex: "auto"
            case .opencode: "default"
            case .antigravity: "default"
            }
        }
        /// 登录方式（账户行里显示）
        var signInMethod: String {
            switch self {
            case .claude: "Claude account"
            case .codex: "ChatGPT account"
            case .antigravity: "Google account"
            case .opencode: ""
            }
        }
        init(_ s: String?) { self = Engine(rawValue: s ?? "") ?? .claude }
    }

    struct Mode: Identifiable, Hashable {
        let id: String
        let title: String
        let detail: String
        let symbol: String
        var danger = false
    }

    static func modes(_ e: Engine) -> [Mode] {
        switch e {
        case .claude: [
            Mode(id: "default", title: "Ask Before Edits", detail: "Asks before changing files or running commands.", symbol: "checkmark.shield"),
            Mode(id: "acceptEdits", title: "Accept Edits", detail: "Edits files without asking; still asks before other commands.", symbol: "pencil"),
            Mode(id: "plan", title: "Plan Mode", detail: "Researches and proposes a plan. Doesn't change anything.", symbol: "list.bullet.clipboard"),
            Mode(id: "auto", title: "Auto", detail: "A classifier checks each action and only asks when something looks risky.", symbol: "bolt"),
            Mode(id: "bypassPermissions", title: "Bypass Permissions", detail: "Runs everything without asking. Use only in a sandbox.", symbol: "exclamationmark.shield", danger: true),
        ]
        case .codex: [
            Mode(id: "read-only", title: "Read Only", detail: "Reads files and answers. Can't change anything.", symbol: "eye"),
            Mode(id: "auto", title: "Agent", detail: "Edits files in the folder; asks before commands that need more access.", symbol: "pencil"),
            Mode(id: "auto-review", title: "Approve for Me", detail: "Like Agent, but Codex's reviewer decides on requests for more access instead of asking you.", symbol: "checkmark.seal"),
            Mode(id: "full-access", title: "Full Access", detail: "Edits and runs anything without asking, with network access.", symbol: "exclamationmark.shield", danger: true),
        ]
        case .opencode: [
            Mode(id: "default", title: "Ask Before Edits", detail: "Asks before changing files or running commands.", symbol: "checkmark.shield"),
            Mode(id: "auto", title: "Agent", detail: "Uses opencode's own rules: edits and runs most things, asks for anything outside the folder.", symbol: "pencil"),
            Mode(id: "plan", title: "Plan Mode", detail: "Researches and proposes a plan. Doesn't change anything.", symbol: "list.bullet.clipboard"),
            Mode(id: "full-access", title: "Full Access", detail: "Allows every tool and path without asking.", symbol: "exclamationmark.shield", danger: true),
        ]
        // Antigravity 的模式由 agy 在会话开始时提供（spark_acp_session.modes）；这里只是还没有会话时的后备
        case .antigravity: [
            Mode(id: "default", title: "Default", detail: "Asks before running commands and editing files.", symbol: "checkmark.shield"),
            Mode(id: "acceptEdits", title: "Accept Edits", detail: "Edits files without asking; still asks before commands.", symbol: "pencil"),
            Mode(id: "auto", title: "Auto", detail: "Decides on its own when to ask.", symbol: "bolt"),
            Mode(id: "plan", title: "Plan", detail: "Researches and proposes a plan. Doesn't change anything.", symbol: "list.bullet.clipboard"),
        ]
        }
    }

    static func mode(_ e: Engine, _ id: String?, in list: [Mode]? = nil) -> Mode {
        let all = (list?.isEmpty == false ? list! : modes(e))
        return all.first { $0.id == id } ?? all.first { $0.id == e.defaultMode } ?? all[0]
    }

    /// ACP（Antigravity）提供的模式 → 菜单里的模式
    static func acpMode(_ j: AgentsJSON) -> Mode {
        let id = j["id"].string ?? ""
        let l = id.lowercased()
        let sym = l.contains("plan") ? "list.bullet.clipboard" : l.contains("edit") ? "pencil" : (l.contains("auto") || l.contains("turbo")) ? "bolt"
            : (l.contains("bypass") || l.contains("yolo") || l.contains("full")) ? "exclamationmark.shield" : "checkmark.shield"
        return Mode(id: id, title: j["name"].str ?? id.capitalized, detail: j["description"].str ?? "", symbol: sym,
                    danger: l.contains("bypass") || l.contains("yolo"))
    }

    static func effortTitle(_ e: String?) -> String {
        switch e ?? "" {
        case "": "Default"
        case "minimal": "Minimal"
        case "none": "None"
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh": "Extra High"
        case "max": "Max"
        default: (e ?? "").capitalized
        }
    }

    static func effortDetail(_ e: String) -> String {
        switch e {
        case "": "Use the model's default reasoning effort."
        case "minimal": "Fastest, almost no reasoning."
        case "none": "No reasoning."
        case "low": "Quick answers, light reasoning."
        case "medium": "Balanced speed and depth."
        case "high": "Thinks longer on hard problems."
        case "xhigh": "Even deeper reasoning; slower and uses more quota."
        case "max": "Maximum reasoning; slowest, uses the most quota."
        case "ultra": "Max reasoning plus parallel subagents; for the hardest problems."
        default: ""
        }
    }

    static func targetName(_ t: String) -> String { t == "local" ? String(localized: "This Spark") : t }

    static func statusTitle(_ s: String) -> String {
        switch s {
        case "running": "Running"
        case "waiting": "Needs Approval"
        case "idle": "Ready"
        case "error": "Error"
        case "starting": "Starting"
        case "disconnected": "Disconnected"
        default: s.capitalized
        }
    }

    /// 状态点（统一规则）：运行中 = 绿色呼吸；等你确认 / 出错 = 红；其它（空闲）= 恒绿
    static func dotState(_ s: String) -> DotState {
        switch s {
        case "running": .busy
        case "waiting", "error": .bad
        default: .ok
        }
    }
    static func statusColor(_ s: String) -> Color? {
        switch s {
        case "running": .green
        case "waiting": .orange
        case "error": .red
        default: nil
        }
    }
}

// MARK: - 服务器返回的数据

extension Agents {
    /// 一个进行中的会话（/agents/api/sessions）
    struct Summary: Identifiable, Equatable, Sendable {
        var id: String
        var engine: Engine
        var target: String
        var cwd: String
        var model: String?
        var effort: String?
        var mode: String
        var title: String
        var created: Double
        var updated: Double
        var status: String
        var nativeID: String?
        var error: String?
        var pending: Int
        /// 会话用的账户（id）和它的配置目录（"" = 默认目录）
        var account: String?
        var acct: String?
        var ephemeral = false
        var fast = false

        init(_ j: AgentsJSON) {
            id = j["id"].string ?? ""
            engine = Engine(j["engine"].str)
            target = j["target"].str ?? "local"
            cwd = j["cwd"].str ?? "~"
            model = j["model"].str
            effort = j["effort"].str
            mode = j["mode"].str ?? engine.defaultMode
            title = j["title"].str ?? ""
            created = j["created"].double ?? 0
            updated = j["updated"].double ?? 0
            status = j["status"].str ?? "starting"
            nativeID = j["native_id"].str
            error = j["error"].str
            pending = j["pending"].int ?? 0
            account = j["account"].str
            acct = j["acct"].str
            ephemeral = j["ephemeral"].truthy
            fast = j["fast"].truthy
        }

        /// hello 事件里的字段覆盖到现有摘要
        mutating func merge(_ j: AgentsJSON) {
            let n = Summary(j)
            if !n.id.isEmpty { id = n.id }
            engine = n.engine; target = n.target; cwd = n.cwd; model = n.model; effort = n.effort
            mode = n.mode; title = n.title.isEmpty ? title : n.title; status = n.status
            nativeID = n.nativeID ?? nativeID; error = n.error; pending = n.pending
            created = n.created; updated = n.updated
            account = n.account ?? account; acct = n.acct ?? acct
        }

        var isBusy: Bool { status == "running" || status == "waiting" }
    }

    /// 侧栏 / 归档里的一个对话（服务器把 Spark 里打开的会话和各引擎的历史合并好了，这里只显示）。
    /// hid = 引擎自己的对话 id（还没有历史的新会话为 nil）；sid = 在 Spark 里打开着的会话 id。
    struct Chat: Identifiable, Hashable, Sendable {
        var hid: String?
        var sid: String?
        var engine: Engine
        var account: String?
        var title: String
        var cwd: String?
        var mtime: Double
        var active: Bool
        var status: String?
        var unfiled: Bool
        var archived: Bool
        // 项目 / 拆分合并（AgentsProjects.swift）：可移动、共享话题的成员（不同助手接力）、合并结果
        var movable: Bool
        var engines: [Engine]
        var members: [Chat]
        var mergedFrom: Bool
        var thread: String?
        var joined: Double?
        init(_ j: AgentsJSON) {
            hid = j["id"].str
            sid = j["sid"].str
            engine = Engine(j["engine"].str)
            account = j["account"].str
            title = j["title"].str ?? ""
            cwd = j["cwd"].str
            mtime = j["mtime"].double ?? 0
            active = j["active"].bool ?? false
            status = j["status"].str
            unfiled = j["unfiled"].bool ?? false
            archived = j["archived"].bool ?? false
            movable = j["movable"].bool ?? (j["engine"].str != "antigravity" && hid != nil)
            engines = j["engines"].array.compactMap { Engine(rawValue: $0.str ?? "") }
            members = j["members"].array.map(Chat.init)
            mergedFrom = j["merged_from"].truthy
            thread = j["thread"].str
            joined = j["joined"].double
        }
        /// 列表里的稳定标识：引擎 + 原生 id（还没有原生 id 的用 Spark 会话 id）
        var id: String { hid.map { engine.rawValue + ":" + $0 } ?? "sid:" + (sid ?? "") }
        static func key(_ s: Summary) -> String { s.nativeID.map { s.engine.rawValue + ":" + $0 } ?? "sid:" + s.id }
        var displayTitle: String { title.isEmpty ? String(localized: "New Chat") : title }
        /// POST 请求里指向这个对话的字段
        func ref(_ target: String) -> [String: Any] {
            var b: [String: Any] = ["target": target, "engine": engine.rawValue, "id": hid ?? ""]
            if let account { b["account"] = account }
            return b
        }
    }

    /// 侧栏的项目（一个文件夹；name = 自定名或短路径）
    struct Project: Identifiable, Hashable, Sendable {
        var path: String
        var name: String
        var named: Bool
        var added: Bool
        var chats: [Chat]
        /// 所有助手共享；有 Spark 写的项目报告；同一个项目的其他写法（软链接 / 共享的同名项目）
        var shared: Bool
        var report: Bool
        var aliases: [String]
        var id: String { path }
        init(_ j: AgentsJSON) {
            path = j["path"].str ?? ""
            name = j["name"].str ?? path
            named = j["named"].bool ?? false
            added = j["added"].bool ?? false
            chats = j["chats"].array.map(Chat.init)
            shared = j["shared"].bool ?? false
            report = j["report"].bool ?? false
            aliases = j["aliases"].array.compactMap(\.str)
        }
    }

    /// GET /agents/api/sidebar
    struct Sidebar: Sendable, Equatable {
        var home: String
        var projects: [Project]
        var unfiled: [Chat]
        var archived: Int
        init(_ j: AgentsJSON) {
            home = j["home"].str ?? ""
            projects = j["projects"].array.map(Project.init)
            unfiled = j["unfiled"].array.map(Chat.init)
            archived = j["archived"].int ?? 0
        }
        var allChats: [Chat] { projects.flatMap(\.chats) + unfiled }
        /// 欢迎页和文件夹选择器里的"最近项目"（和网页一样：有对话或手动添加的，最多 6 个）
        var recentProjects: [Project] { Array(projects.filter { !$0.chats.isEmpty || $0.added }.prefix(6)) }
    }

    /// GET /agents/api/archive（这台机器上所有助手和账户的归档对话）
    struct Archive: Sendable {
        var items: [Chat]
        var errors: [String]
        var error: String?
        init(_ j: AgentsJSON) {
            items = j["items"].array.map(Chat.init)
            errors = j["errors"].array.map { "Couldn't read \(Engine(rawValue: $0["engine"].str ?? "")?.title ?? ($0["engine"].str ?? "")): \($0["error"].str ?? "")" }
        }
        init(error: String) { items = []; errors = []; self.error = error }
    }

    struct ModelInfo: Identifiable, Hashable, Sendable {
        var id: String
        var name: String
        var detail: String?
        var resolved: String?
        var isDefault: Bool
        var efforts: [String]
        init(_ j: AgentsJSON) {
            id = j["id"].str ?? ""
            name = j["name"].str ?? id
            detail = j["description"].str
            resolved = j["resolved"].str
            isDefault = j["default"].bool ?? false
            efforts = j["efforts"].array.compactMap { $0.str ?? $0["id"].str }
        }
        init(id: String, name: String, detail: String? = nil, efforts: [String] = []) {
            self.id = id; self.name = name; self.detail = detail; resolved = nil; isDefault = false; self.efforts = efforts
        }
    }

    /// agy 的模型列表：服务器的旧解析器会把「id<Tab>名称 (强度)」拆错（id 变成强度、名称里带 Tab），这里纠正
    static func normalizeAcpModels(_ list: [ModelInfo]) -> [ModelInfo] {
        list.map { m in
            guard m.id.contains("\t") || m.name.contains("\t") else { return m }
            let raw = m.id.contains("\t") ? m.id : m.name
            let other = m.id.contains("\t") ? m.name : m.id
            let parts = raw.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            let id = parts.first ?? raw
            let name = (parts.dropFirst().first ?? id) + (other.isEmpty ? "" : " " + other)
            return ModelInfo(id: id, name: name, detail: m.detail)
        }
    }

    /// 机器（/api/agents）
    struct Target: Identifiable, Hashable, Sendable {
        var id: String
        var online: Bool?
        var claudeVersion: String?
        var codexVersion: String?
        var home: String?
        init(_ j: AgentsJSON) {
            id = j["target"].str ?? "local"
            online = j["online"].bool
            claudeVersion = j["claude"]["version"].str
            codexVersion = j["codex"]["version"].str
            home = j["home"].str
        }
        init(local: Void) { id = "local"; online = true }

        var detail: String {
            if online == false { return String(localized: "Offline") }
            let c = claudeVersion.map { "Claude " + ($0.components(separatedBy: " (").first ?? $0) } ?? "Claude: not installed"
            let x = codexVersion.map { $0.replacingOccurrences(of: "codex-cli", with: "Codex") } ?? "Codex: not installed"
            return c + " · " + x
        }
    }

    static func findModel(_ list: [ModelInfo], _ id: String?) -> ModelInfo? {
        let id = id ?? ""
        if id.isEmpty { return list.first { $0.id.isEmpty } ?? list.first { $0.isDefault } }
        return list.first { $0.id == id } ?? list.first { $0.resolved == id }
            ?? list.first { m in m.resolved.map { !$0.isEmpty && id.hasPrefix($0) } ?? false }
    }
}

// MARK: - 对话视图模型（由事件构建，与网页版的 blocks 一致）

extension Agents {
    enum ToolStatus: Equatable { case run, done, err }

    @MainActor @Observable
    final class Tool: Identifiable {
        let id: String
        var name: String
        var ocName: String?
        var codexType: String?
        var input: AgentsJSON = .obj([:])
        @ObservationIgnored var raw = ""
        var status: ToolStatus
        var output = ""
        var exit: Int?
        var ms: Double?
        var t0: Date?
        var background = false
        var item: AgentsJSON = .null
        /// Antigravity（ACP）：kind = execute / edit / read / search / fetch / think / delete / move / other
        var kind: String?
        var title: String?
        var diffs: [FileChange] = []
        @ObservationIgnored var tracked = false
        /// 子代理（Task / Agent）里一步步调用的工具，和它最近说的话
        var sub: [Tool] = []
        var subText = ""
        /// 工具产出的图片（Claude 读图、Codex 查看 / 生成的图）
        var images: [ImageRef] = []

        init(id: String, name: String, status: ToolStatus) {
            self.id = id
            self.name = name
            self.status = status
            if status == .run { t0 = Date() }
        }
    }

    struct Todo: Identifiable, Hashable {
        let id: Int
        let text: String
        let status: String  // pending / in_progress / completed（Codex: inProgress）
        var done: Bool { status == "completed" }
        var doing: Bool { status == "in_progress" || status == "inProgress" }
    }

    struct DiffRow: Hashable {
        let kind: Character  // "+" "-" " " "@"
        let text: String
    }

    struct FileChange: Identifiable {
        var id: String { path }
        let path: String
        var add = 0
        var del = 0
        var rows: [DiffRow] = []
    }

    enum BlockKind: Equatable { case user, text, think, tools, perm, err, sys, end, btw, note, imgs }

    /// 助手产出的一张图：内嵌数据（base64 解出来的）或会话所在机器上的路径（经 /api/agents/file 读）
    enum ImageRef: Hashable {
        case data(Data)
        case path(String)
        case url(String)

        /// Claude / ACP 的 base64 图片块
        static func base64(_ s: String?) -> ImageRef? {
            guard let s, let d = Data(base64Encoded: s, options: .ignoreUnknownCharacters) else { return nil }
            return .data(d)
        }

        /// 带图片的 JSON（Claude 的 source / ACP 的 content）：历史里的图片只有地址（spark_img），显示时再取
        static func inline(_ j: AgentsJSON) -> ImageRef? {
            if let u = j["spark_img"].str { return .url(u) }
            guard let s = j["data"].str, !s.isEmpty else { return nil }
            return base64(s)
        }
    }

    /// 权限请求 / 提问
    struct Perm {
        var rid: AgentsJSON
        var engine: Engine
        var tool: String?          // Claude
        var input: AgentsJSON = .null
        var desc: String?
        var suggestions: AgentsJSON = .null
        var toolId: String?
        var method: String?        // Codex
        var params: AgentsJSON = .null
        var item: AgentsJSON = .null
        var action: String?        // opencode
        var resources: [String] = []
        var message: String?
        var options: [AgentsJSON] = []    // Antigravity：每个选项一个按钮
        var toolCall: AgentsJSON = .null

        var ridKey: String { rid.string ?? "" }
        var isQuestion: Bool { tool == "AskUserQuestion" || method == "item/tool/requestUserInput" }
        var isPlan: Bool { engine == .claude && tool == "ExitPlanMode" }
    }

    @MainActor @Observable
    final class Block: Identifiable {
        let id: Int
        let kind: BlockKind
        var key: String?
        var text = ""
        var live = false
        @ObservationIgnored var t0: Date?
        var secs: Double?
        var items: [Tool] = []
        var perm: Perm?
        var resolved: String?
        var sel: [String: String] = [:]
        /// 问答卡片：每题选中的选项（单选最多一个）和自己填的答案（存在块上，重画、滚出视图都不会丢）
        var picks: [String: [String]] = [:]
        var other: [String: String] = [:]
        var dur: Double?
        var cost: Double?
        var question = ""
        var status = ""
        var head = ""
        var open = false
        /// 用户消息带的图片（会话所在机器上的路径）和只知道张数的图片（历史里内嵌的）
        var images: [String] = []
        var nImages = 0
        /// 正在编辑后分叉重发
        var editing = false
        /// .imgs：助手直接发来的图片（Antigravity）
        var outImages: [ImageRef] = []

        init(id: Int, kind: BlockKind) {
            self.id = id
            self.kind = kind
        }

        /// Markdown 解析缓存（不参与观察）
        @ObservationIgnored var mdCacheText: String?
        @ObservationIgnored var mdCache: [Agents.MD.Node] = []
    }

    struct Info {
        var session: String?
        var cwd: String?
        var mode: String?
        var version: String?
    }

    struct Usage {
        var cost: Double?
        var input: Double?
        var output: Double?
        var cacheRead: Double?
        var cacheWrite: Double?
        var ctx: AgentsJSON = .null
    }

    struct QueuedMessage: Identifiable, Hashable {
        let id: String
        let text: String
    }

    struct SlashCommand: Identifiable, Hashable {
        var id: String { name }
        let name: String
        var aliases: [String] = []
        var arg = ""
        let detail: String
        let tag: String
        /// tag == "chat"：/resume 列表里的一个对话
        var chat: Chat?
    }
}

// MARK: - 一个对话的状态

extension Agents {
    @MainActor @Observable
    final class Conversation {
        /// 每处理一批事件 +1：列表、检查器等观察它（大的容器不逐项触发观察，减少历史重放时的开销）
        var version = 0
        var s: Summary
        var reviving = false
        var catchTo = 0
        /// 第一次收齐历史：页面据此停到最新一条
        var loadedOnce = false
        @ObservationIgnored var loadTo = 0

        @ObservationIgnored var events = 0
        @ObservationIgnored var blocks: [Block] = []
        @ObservationIgnored var blockByKey: [String: Block] = [:]
        @ObservationIgnored var toolByKey: [String: Tool] = [:]
        @ObservationIgnored var tools: [String: Tool] = [:]
        @ObservationIgnored var todos: [Todo]?
        @ObservationIgnored var codexPlan: (steps: [Todo], note: String?)?
        @ObservationIgnored var fileOrder: [String] = []
        @ObservationIgnored var files: [String: FileChange] = [:]
        @ObservationIgnored var turnDiff: String?
        @ObservationIgnored var usage = Usage()
        @ObservationIgnored var lastUsage: AgentsJSON = .null
        @ObservationIgnored var rate: AgentsJSON = .null
        @ObservationIgnored var streamed = Set<String>()
        @ObservationIgnored var pendingOrder: [String] = []
        @ObservationIgnored var pending: [String: Block] = [:]
        @ObservationIgnored var cmds: [SlashCommand] = []
        @ObservationIgnored var model: String?
        @ObservationIgnored var effort: String?
        @ObservationIgnored var info = Info()
        @ObservationIgnored var sysStatus: String?
        @ObservationIgnored var curMsg: String?
        @ObservationIgnored var tokenUsage: AgentsJSON = .null
        @ObservationIgnored var ocT0: Double?
        /// Claude 的 total_cost_usd 是本进程的累计值：按进程累加（重连后从 0 重新计）
        @ObservationIgnored var costBase: Double = 0
        @ObservationIgnored var costLast: Double = 0
        @ObservationIgnored var ocCost: Double = 0
        @ObservationIgnored var ocTokens: AgentsJSON = .null
        @ObservationIgnored var ocErr: AgentsJSON = .null
        // Antigravity（ACP）
        @ObservationIgnored var acpModes: [Mode] = []
        @ObservationIgnored var acpModels: [ModelInfo] = []
        @ObservationIgnored var acpEfforts: [(id: String, name: String)] = []
        @ObservationIgnored var acpAgent: String?
        @ObservationIgnored var acpCtx: (used: Double, size: Double)?
        @ObservationIgnored var acpUsage: AgentsJSON = .null
        @ObservationIgnored private var acpCur: Block?
        @ObservationIgnored private var acpIgnoreUser = false
        /// 会话的模式 / 模型列表（按机器缓存，新对话也能用）
        @ObservationIgnored var onAcpOptions: ((Conversation) -> Void)?
        @ObservationIgnored private var nextID = 0
        /// Claude 原生命令列表（按机器缓存，新对话也能用）
        @ObservationIgnored var onClaudeCommands: (([SlashCommand]) -> Void)?
        /// 排队的消息（服务器 spark_queue）：这一轮结束后按顺序发出
        var queue: [QueuedMessage] = []
        // 发件箱（AgentsOutbox.swift）
        var outbox: [Outgoing] = []
        @ObservationIgnored var sendTask: Task<Void, Never>?
        /// 会话还在建 / 打开的壳对话；fresh = 新对话；resuming = 正在恢复哪个历史对话
        var shell = false
        var fresh = false
        @ObservationIgnored var resuming: String?
        /// /resume 选中的：输入框里显示"接着聊"
        var resumedChip = false
        /// 最近一条用户消息的时间
        @ObservationIgnored var sentAt: Date?
        @ObservationIgnored private var evTime: Double?
        @ObservationIgnored private var inHistory = false
        /// 本地命令（/context 等）的输出放旁注；导出用的临时对话不放
        @ObservationIgnored var routesNotes = false
        @ObservationIgnored var local: LocalCommand?
        @ObservationIgnored var goal: String?

        init(_ s: Summary) {
            self.s = s
            self.model = s.model
        }

        func reset() {
            events = 0; blocks = []; blockByKey = [:]; toolByKey = [:]; tools = [:]; todos = nil; codexPlan = nil
            fileOrder = []; files = [:]; turnDiff = nil; usage = Usage(); lastUsage = .null; rate = .null; streamed = []
            pendingOrder = []; pending = [:]; model = s.model; info = Info(); sysStatus = nil; curMsg = nil
            tokenUsage = .null; costBase = 0; costLast = 0; ocT0 = nil; ocCost = 0; ocTokens = .null; ocErr = .null
            acpCtx = nil; acpUsage = .null; acpCur = nil; acpIgnoreUser = false; queue = []; local = nil; sentAt = nil
        }

        var pendingBlocks: [Block] { pendingOrder.compactMap { pending[$0] } }
        var firstPending: Block? { pendingOrder.first.flatMap { pending[$0] } }

        // MARK: 块

        @discardableResult
        func addBlock(_ kind: BlockKind, key: String? = nil, text: String = "", live: Bool = false, configure: ((Block) -> Void)? = nil) -> Block {
            nextID += 1
            let b = Block(id: nextID, kind: kind)
            b.key = key
            b.text = text
            b.live = live
            configure?(b)
            blocks.append(b)
            if let key { blockByKey[key] = b }
            if kind == .user && !inHistory {
                let now = Date(), t = evTime.map(Date.init(timeIntervalSince1970:)) ?? now
                sentAt = abs(now.timeIntervalSince(t)) < 60 ? now : t   // 刚发的用本机时间（两边时钟可能差几秒）
                outboxSeen(text)
            }
            return b
        }

        /// spark_user：用户消息（images = 直接交给模型看的图片路径）
        func addUser(_ e: AgentsJSON) {
            addBlock(.user, text: e["text"].str ?? "") { b in b.images = e["images"].array.compactMap { $0.str } }
        }

        /// 第几条用户消息（分叉时告诉服务器从哪条之前开始）
        func userIndex(_ b: Block) -> Int { blocks.filter { $0.kind == .user }.firstIndex { $0 === b } ?? 0 }

        func toolGroup() -> Block {
            if let last = blocks.last, last.kind == .tools { return last }
            return addBlock(.tools, key: "tg\(blocks.count)")
        }

        @discardableResult
        func addTool(_ tool: Tool) -> Tool {
            let g = toolGroup()
            g.items.append(tool)
            tools[tool.id] = tool
            return tool
        }

        func finishRunningTools(_ to: ToolStatus = .done) {
            for t in tools.values where t.status == .run { t.status = to }
        }

        func endLive() { for b in blocks where b.live { b.live = false } }

        func addPending(_ b: Block, _ rid: String) {
            if pending[rid] == nil { pendingOrder.append(rid) }
            pending[rid] = b
        }

        func resolvePending(_ rid: String, _ decision: String?) {
            if let b = blockByKey["p" + rid] { b.resolved = decision ?? "deny" }
            pending[rid] = nil
            pendingOrder.removeAll { $0 == rid }
        }

        func addFileRows(_ path: String, _ rows: [DiffRow]) {
            if files[path] == nil { files[path] = FileChange(path: path); fileOrder.append(path) }
            files[path]!.add += rows.filter { $0.kind == "+" }.count
            files[path]!.del += rows.filter { $0.kind == "-" }.count
            files[path]!.rows.append(contentsOf: rows)
        }

        var lastReply: String {
            blocks.last { $0.kind == .text && !$0.text.isEmpty }?.text ?? ""
        }

        /// 上下文占用（Codex: tokenUsage；Claude: 最后一次 usage；Antigravity: usage_update）
        var contextUse: (used: Double, max: Double)? {
            if s.engine == .antigravity, let c = acpCtx, c.size > 0 { return (c.used, c.size) }
            if s.engine == .codex, let max = tokenUsage["modelContextWindow"].double, max > 0 {
                let l = tokenUsage["last"].isNull ? tokenUsage["total"] : tokenUsage["last"]
                return ((l["inputTokens"].double ?? 0) + (l["outputTokens"].double ?? 0), max)
            }
            let u = usage.ctx.isNull ? lastUsage : usage.ctx
            if s.engine == .claude, !u.isNull {
                let used = (u["input_tokens"].double ?? 0) + (u["cache_read_input_tokens"].double ?? 0)
                    + (u["cache_creation_input_tokens"].double ?? 0) + (u["output_tokens"].double ?? 0)
                let m = (model ?? "").lowercased()
                return (used, m.contains("1m") || used > 200_000 ? 1_000_000 : 200_000)
            }
            return nil
        }

        var isBusy: Bool { s.status == "running" && pending.isEmpty }
        var hasLive: Bool {
            blocks.suffix(40).contains { $0.live || ($0.kind == .tools && $0.items.contains { $0.status == .run }) }
        }

        // MARK: 事件入口（onEvent）

        func apply(_ e: AgentsJSON) {
            let ty = e["type"].str
            inHistory = e["spark_history"].truthy
            evTime = e["time"].double
            switch ty {
            case "spark_reset":
                let n = events
                reset()
                events = n
                return
            case "spark_status":
                s.status = e["status"].str ?? s.status
                if let err = e["error"].str { s.error = err }
                if s.status == "error", let err = e["error"].str, !err.isEmpty { addBlock(.err, text: err) }
                return
            case "spark_mode": s.mode = e["mode"].str ?? s.mode; return
            case "spark_btw":
                let id = e["id"].string ?? ""
                let b = blockByKey["btw" + id] ?? addBlock(.btw, key: "btw" + id) { b in
                    b.question = e["q"].str ?? ""; b.status = "run"
                }
                if let st = e["status"].str, st != "run" {
                    b.status = st
                    b.text = e["answer"].str ?? e["error"].str ?? ""
                }
                return
            case "spark_title": s.title = e["title"].str ?? s.title; return
            case "spark_model": s.model = e["model"].str; model = e["model"].str ?? model; return
            case "spark_effort": s.effort = e["effort"].str; return
            case "spark_queue":
                queue = e["items"].array.map { QueuedMessage(id: $0["id"].string ?? "", text: $0["text"].str ?? "") }
                return
            case "spark_fast": s.fast = e["on"].truthy; return
            case "spark_goal": goal = e["objective"].str; return
            default: break
            }
            switch s.engine {
            case .claude: claudeEvent(e)
            case .codex: codexEvent(e)
            case .opencode: opencodeEvent(e)
            case .antigravity: acpEvent(e)
            }
        }

        // MARK: Claude

        private func claudeEvent(_ e: AgentsJSON) {
            let ty = e["type"].str ?? ""
            let sub = e["subtype"].str
            if localCommand(e) { return }
            if ty == "spark_user" { addUser(e); return }
            if let pid = e["parent_tool_use_id"].str, ["assistant", "user", "stream_event"].contains(ty) { claudeSub(pid, e); return }
            if ty == "system" && sub == "init" {

                model = e["model"].str ?? model
                info.session = e["session_id"].str; info.cwd = e["cwd"].str
                info.mode = e["permissionMode"].str; info.version = e["claude_code_version"].str
                return
            }
            if ty == "control_response" {
                let cmds = e["response"]["response"]["commands"].array
                if !cmds.isEmpty {
                    self.cmds = cmds.map { x in
                        let d = x["description"].str ?? ""
                        let end = x["descriptionEnding"].str ?? ""
                        return SlashCommand(name: x["name"].str ?? "", arg: x["argumentHint"].str ?? "",
                                            detail: end.isEmpty ? d : d.replacingOccurrences(of: end, with: ""), tag: "Claude")
                    }
                    onClaudeCommands?(self.cmds)
                }
                return
            }
            if ty == "rate_limit_event" { rate = e["rate_limit_info"]; return }
            if ty == "tool_progress" {
                var tid = e["tool_use_id"].string ?? ""
                if let r = tid.range(of: #"-heartbeat-\d+$"#, options: .regularExpression) { tid.removeSubrange(r) }
                if let tl = tools[e["parent_tool_use_id"].string ?? ""] ?? tools[tid], tl.status == .run {
                    tl.t0 = Date().addingTimeInterval(-(e["elapsed_time_seconds"].double ?? 0))
                }
                return
            }
            if ty == "system" && sub == "task_started" {
                if let tl = tools[e["tool_use_id"].string ?? ""] { tl.background = e["is_backgrounded"].bool != false }
                return
            }
            if ty == "system" && sub == "status" { sysStatus = e["status"].str; return }
            if ty == "system" && sub == "compact_boundary" { addBlock(.sys, text: String(localized: "Context compacted")); return }
            if ty == "stream_event" {
                let ev = e["event"]
                let et = ev["type"].str
                if et == "message_start" {
                    curMsg = ev["message"]["id"].str
                    if let m = curMsg { streamed.insert(m) }
                    return
                }
                let key = "\(curMsg ?? ""):\(ev["index"].int ?? 0)"
                if et == "content_block_start" {
                    let cb = ev["content_block"]
                    switch cb["type"].str {
                    case "text": addBlock(.text, key: key, live: true)
                    case "thinking": addBlock(.think, key: key, live: true) { $0.t0 = Date() }
                    case "tool_use", "server_tool_use":
                        let tl = addTool(Tool(id: cb["id"].str ?? key, name: cb["name"].str ?? "tool", status: .run))
                        toolByKey[key] = tl
                    default: break
                    }
                    return
                }
                if et == "content_block_delta" {
                    let d = ev["delta"]
                    switch d["type"].str {
                    case "text_delta": blockByKey[key]?.text += d["text"].str ?? ""
                    case "thinking_delta": blockByKey[key]?.text += d["thinking"].str ?? ""
                    case "input_json_delta":
                        if let tl = toolByKey[key] {
                            tl.raw += d["partial_json"].str ?? ""
                            if let j = AgentsJSON.parse(tl.raw) { tl.input = j }
                        }
                    default: break
                    }
                } else if et == "content_block_stop", let b = blockByKey[key], b.kind == .text || b.kind == .think {
                    b.live = false
                    if let t0 = b.t0 { b.secs = Date().timeIntervalSince(t0) }
                }
                return
            }
            if ty == "assistant" {
                let msg = e["message"]
                let hist = e["spark_history"].truthy
                let wasStreamed = msg["id"].str.map { streamed.contains($0) } == true && !hist
                for cb in msg["content"].array {
                    switch cb["type"].str {
                    case "text" where !wasStreamed: addBlock(.text, text: cb["text"].str ?? "")
                    case "thinking" where !wasStreamed:
                        if let t = cb["thinking"].str, !t.isEmpty { addBlock(.think, text: t) }
                    case "tool_use", "server_tool_use":
                        let id = cb["id"].str ?? UUID().uuidString
                        let tl = tools[id] ?? addTool(Tool(id: id, name: cb["name"].str ?? "tool", status: hist ? .done : .run))
                        tl.input = cb["input"].isNull ? .obj([:]) : cb["input"]
                        if cb["name"].str == "TodoWrite" { setTodos(cb["input"]["todos"]) }
                    default: break
                    }
                }
                if !msg["usage"].isNull, msg["model"].str != "<synthetic>" { lastUsage = msg["usage"] }
                return
            }
            if ty == "user" {
                let content = e["message"]["content"]
                if let s = content.str { addBlock(.user, text: s); return }
                let parts = content.array
                if e["spark_history"].truthy, !parts.contains(where: { $0["type"].str == "tool_result" }),
                   parts.contains(where: { $0["type"].str == "text" && !($0["text"].str ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    addBlock(.user, text: parts.filter { $0["type"].str == "text" }.compactMap { $0["text"].str }.joined(separator: "\n")) { b in
                        b.nImages = parts.filter { ["image", "document"].contains($0["type"].str ?? "") }.count
                    }
                    return
                }
                for x in content.array {
                    if x["type"].str == "tool_result" {
                        if let tl = tools[x["tool_use_id"].str ?? ""] {
                            let isErr = x["is_error"].bool == true
                            tl.status = isErr ? .err : .done
                            tl.output = Agents.textOf(x["content"])
                            let imgs = x["content"].array.filter { $0["type"].str == "image" }.compactMap { ImageRef.inline($0["source"]) }
                            if !imgs.isEmpty { tl.images = imgs }
                            if !isErr, ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(tl.name) { trackClaudeFile(tl) }
                        }
                    } else if x["type"].str == "text", e["spark_history"].truthy, let t = x["text"].str,
                              !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        addBlock(.user, text: t)
                    }
                }
                return
            }
            if ty == "control_request" && e["request"]["subtype"].str == "can_use_tool" {
                let r = e["request"]
                let rid = e["request_id"]
                let b = addBlock(.perm, key: "p" + (rid.string ?? "")) { b in
                    var p = Perm(rid: rid, engine: .claude)
                    p.tool = r["tool_name"].str; p.input = r["input"]
                    p.desc = r["description"].str ?? r["decision_reason"].str
                    p.suggestions = r["permission_suggestions"]; p.toolId = r["tool_use_id"].str
                    b.perm = p
                }
                addPending(b, rid.string ?? "")
                return
            }
            if ty == "spark_permission_resolved" { resolvePending(e["request_id"].string ?? "", e["decision"].str); return }
            if ty == "result" {
                finishRunningTools()
                let u = e["usage"]
                let total = e["total_cost_usd"].double ?? 0
                if total < costLast { costBase += costLast }
                costLast = total
                usage = Usage(cost: costBase + costLast, input: u["input_tokens"].double,
                              output: u["output_tokens"].double, cacheRead: u["cache_read_input_tokens"].double,
                              cacheWrite: u["cache_creation_input_tokens"].double, ctx: lastUsage)
                if let st = e["subtype"].str, st != "success" { addBlock(.err, text: e["result"].str ?? st) }
                else if e["is_error"].bool == true, let r = e["result"].str, !r.isEmpty { addBlock(.err, text: r) }
                addBlock(.end) { b in b.dur = e["duration_ms"].double }
                return
            }
        }

        /// 子代理里的消息：不铺在主对话里，收进那一行 Task / Agent 工具（展开能看到它一步步做了什么）
        private func claudeSub(_ pid: String, _ e: AgentsJSON) {
            guard e["type"].str != "stream_event", let p = tools[pid] else { return }
            let hist = e["spark_history"].truthy
            if e["type"].str == "assistant" {
                for cb in e["message"]["content"].array {
                    switch cb["type"].str {
                    case "tool_use", "server_tool_use":
                        let id = cb["id"].str ?? UUID().uuidString
                        let input = cb["input"].isNull ? AgentsJSON.obj([:]) : cb["input"]
                        if let x = p.sub.first(where: { $0.id == id }) { x.input = input } else {
                            let t = Tool(id: id, name: cb["name"].str ?? "tool", status: hist ? .done : .run)
                            t.input = input
                            p.sub.append(t)
                        }
                    case "text":
                        if let t = cb["text"].str, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p.subText = t }
                    default: break
                    }
                }
            } else {
                for x in e["message"]["content"].array where x["type"].str == "tool_result" {
                    if let st = p.sub.first(where: { $0.id == x["tool_use_id"].str }) {
                        st.status = x["is_error"].bool == true ? .err : .done
                        st.output = Agents.textOf(x["content"])
                    }
                }
            }
        }

        private func setTodos(_ j: AgentsJSON) {
            let arr = j.array
            guard !arr.isEmpty || j.isArray else { return }
            todos = arr.enumerated().map { i, x in
                let st = x["status"].str ?? "pending"
                let text = st == "in_progress" ? (x["activeForm"].str ?? x["content"].str ?? "") : (x["content"].str ?? "")
                return Todo(id: i, text: text, status: st)
            }
        }

        private func trackClaudeFile(_ tl: Tool) {
            guard let p = tl.input["file_path"].str ?? tl.input["notebook_path"].str else { return }
            var rows: [DiffRow] = []
            switch tl.name {
            case "Write": rows = (tl.input["content"].str ?? "").components(separatedBy: "\n").map { DiffRow(kind: "+", text: $0) }
            case "Edit": rows = Agents.lineDiff(tl.input["old_string"].str ?? "", tl.input["new_string"].str ?? "")
            case "MultiEdit":
                for ed in tl.input["edits"].array {
                    rows += Agents.lineDiff(ed["old_string"].str ?? "", ed["new_string"].str ?? "") + [DiffRow(kind: "@", text: "…")]
                }
            default: break
            }
            addFileRows(p, rows + [DiffRow(kind: "@", text: "…")])
        }

        // MARK: Codex

        private func codexItem(_ it: AgentsJSON, done: Bool) {
            let id = it["id"].string ?? ""
            let type = it["type"].str ?? ""
            switch type {
            case "userMessage":
                if blockByKey["u" + id] == nil {
                    let parts = it["content"].array
                    let text = parts.filter { $0["type"].str == "text" }.compactMap { $0["text"].str }.joined(separator: "\n")
                    addBlock(.user, key: "u" + id, text: text) { b in
                        b.images = parts.filter { $0["type"].str == "localImage" }.compactMap { $0["path"].str }
                        b.nImages = parts.filter { $0["type"].str == "image" }.count
                    }
                }
                return
            case "agentMessage":
                let b = blockByKey["m" + id] ?? addBlock(.text, key: "m" + id)
                if done || it["text"].str != nil { b.text = it["text"].str ?? b.text }
                b.live = !done
                return
            case "reasoning":
                let txt = (it["summary"].array + it["content"].array).compactMap(\.str).joined(separator: "\n\n")
                var b = blockByKey["r" + id]
                if b == nil {
                    if txt.isEmpty && done { return }
                    b = addBlock(.think, key: "r" + id) { $0.t0 = Date() }
                }
                if !txt.isEmpty { b!.text = txt }
                b!.live = !done
                if done, let t0 = b!.t0 { b!.secs = Date().timeIntervalSince(t0) }
                return
            case "plan":
                addBlock(.text, text: it["text"].str ?? "")
                return
            default: break
            }
            let tl = tools[id] ?? addTool(Tool(id: id, name: type, status: .run))
            tl.codexType = type
            tl.item = it
            let st = it["status"].str
            switch type {
            case "commandExecution":
                tl.name = "cmd"
                tl.input = .obj(["command": it["command"], "cwd": it["cwd"]])
                if let o = it["aggregatedOutput"].str { tl.output = o }
                tl.exit = it["exitCode"].int
                tl.ms = it["durationMs"].double
                if st == "inProgress" { tl.status = .run }
                else if st == "completed" { tl.status = (tl.exit ?? 0) == 0 ? .done : .err }
                else if st == "declined" { tl.status = .err }
                else { tl.status = done ? .done : .run }
            case "fileChange":
                tl.name = "patch"
                tl.input = .obj(["changes": it["changes"]])
                tl.status = st == "completed" ? .done : (st == "failed" || st == "declined") ? .err : done ? .done : .run
                if st == "completed" {
                    for ch in it["changes"].array {
                        addFileRows(ch["path"].str ?? "file", Agents.unifiedRows(ch["diff"].str ?? ""))
                    }
                }
            case "mcpToolCall":
                tl.name = "mcp"
                tl.input = .obj(["server": it["server"], "tool": it["tool"], "arguments": it["arguments"]])
                if !it["error"].isNull { tl.output = it["error"]["message"].str ?? it["error"].serialized() }
                else if !it["result"].isNull {
                    let t = Agents.textOf(it["result"]["content"])
                    tl.output = t.isEmpty ? it["result"].serialized() : t
                }
                tl.status = st == "inProgress" ? .run : !it["error"].isNull ? .err : .done
            case "imageView":
                tl.name = "imageView"
                tl.input = .obj(["path": it["path"]])
                tl.images = it["path"].str.map { [.path($0)] } ?? []
                tl.status = done ? .done : .run
            case "imageGeneration":
                tl.name = "imageGen"
                tl.input = .obj(["prompt": it["revisedPrompt"]])
                tl.images = it["savedPath"].str.map { [.path($0)] } ?? []
                if !it["failure"].isNull { tl.status = .err; tl.output = it["failure"].str ?? it["failure"].serialized() }
                else { tl.status = st == "completed" || done ? .done : .run }
            case "webSearch":
                tl.name = "web"
                tl.input = .obj(["query": it["query"].or(it["action"]["query"])])
                tl.status = done ? .done : .run
            default:
                tl.name = type
                tl.input = it
                tl.status = done ? .done : .run
            }
        }

        private func codexEvent(_ e: AgentsJSON) {
            let ty = e["type"].str
            if ty == "spark_codex_thread" {
                model = e["model"].str ?? model
                info.session = e["thread"]["id"].str
                effort = e["reasoningEffort"].str
                return
            }
            if ty == "spark_codex_request" {
                let p = e["params"]
                let rid = e["id"]
                let b = addBlock(.perm, key: "p" + (rid.string ?? "")) { b in
                    var pm = Perm(rid: rid, engine: .codex)
                    pm.method = e["method"].str; pm.params = p
                    pm.item = self.tools[p["itemId"].string ?? ""]?.item ?? .null
                    b.perm = pm
                }
                addPending(b, rid.string ?? "")
                return
            }
            if ty == "spark_permission_resolved" { resolvePending(e["request_id"].string ?? "", e["decision"].str); return }
            if ty == "spark_error" { addBlock(.err, text: e["message"].str ?? "Error"); return }
            if ty == "spark_user" { addUser(e); return }
            guard let m = e["method"].str else { return }
            let p = e["params"]
            switch m {
            case "item/started": codexItem(p["item"], done: false)
            case "item/completed": codexItem(p["item"], done: true)
            case "item/agentMessage/delta": blockByKey["m" + (p["itemId"].string ?? "")]?.text += p["delta"].str ?? ""
            case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
                let k = "r" + (p["itemId"].string ?? "")
                let b = blockByKey[k] ?? addBlock(.think, key: k, live: true) { $0.t0 = Date() }
                b.text += p["delta"].str ?? ""
            case "item/reasoning/summaryPartAdded":
                if let b = blockByKey["r" + (p["itemId"].string ?? "")], !b.text.isEmpty { b.text += "\n\n" }
            case "item/commandExecution/outputDelta":
                if let tl = tools[p["itemId"].string ?? ""] { tl.output += p["delta"].str ?? "" }
            case "turn/plan/updated":
                let steps = p["plan"].array.enumerated().map { i, x in Todo(id: i, text: x["step"].str ?? "", status: x["status"].str ?? "pending") }
                codexPlan = (steps, p["explanation"].str)
            case "turn/diff/updated": turnDiff = p["diff"].str
            case "thread/tokenUsage/updated": tokenUsage = p["tokenUsage"]
            case "account/rateLimits/updated": rate = p["rateLimits"]
            case "turn/completed":
                let turn = p["turn"]
                finishRunningTools()
                endLive()
                if turn["status"].str == "failed", !turn["error"].isNull {
                    addBlock(.err, text: turn["error"]["message"].str ?? turn["error"].serialized())
                }
                if turn["status"].str == "interrupted" { addBlock(.sys, text: String(localized: "Interrupted")) }
                addBlock(.end) { $0.dur = turn["durationMs"].double }
            case "error":
                addBlock(.err, text: p["error"]["message"].str ?? p["message"].str ?? p.serialized())
            default: break
            }
        }

        // MARK: opencode（工具名 / 参数换成 Claude 的写法，复用同一套渲染）

        static let ocTools = ["shell": "Bash", "bash": "Bash", "read": "Read", "write": "Write", "edit": "Edit", "multiedit": "MultiEdit",
                              "glob": "Glob", "grep": "Grep", "webfetch": "WebFetch", "websearch": "WebSearch", "todowrite": "TodoWrite",
                              "todoread": "TodoRead", "task": "Task", "list": "LS", "patch": "Edit"]

        private func ocInput(_ i: AgentsJSON) -> AgentsJSON {
            var o = i.object
            if let p = o["path"], o["file_path"] == nil { o["file_path"] = p }
            if let p = o["filePath"] { o["file_path"] = p }
            if let s = o["oldString"] { o["old_string"] = s }
            if let s = o["newString"] { o["new_string"] = s }
            return .obj(o)
        }

        private func ocOut(_ content: AgentsJSON) -> String {
            if content.isArray {
                return content.array.map { x in
                    x["type"].str == "text" ? (x["text"].str ?? "") : (x["type"].str == "image" || x["type"].str == "media") ? "[image]" : ""
                }.joined(separator: "\n")
            }
            return Agents.textOf(content)
        }

        @discardableResult
        private func ocTool(_ id: String, _ name: String?, _ input: AgentsJSON?, _ status: ToolStatus = .run) -> Tool {
            let tl: Tool
            if let t = tools[id] { tl = t } else {
                let n = name ?? "tool"
                tl = addTool(Tool(id: id, name: Self.ocTools[n] ?? n, status: status))
                tl.ocName = n
            }
            if let input, !input.isNull {
                tl.input = ocInput(input)
                if tl.name == "TodoWrite" { setTodos(input["todos"]) }
            }
            return tl
        }

        private func ocToolDone(_ tl: Tool, ok: Bool, _ out: String) {
            tl.status = ok ? .done : .err
            tl.output = out
            if ok, ["Edit", "Write", "MultiEdit"].contains(tl.name) { trackClaudeFile(tl) }
        }

        private func ocEnd(_ outcome: String, _ err: AgentsJSON, _ tEnd: Double?) {
            finishRunningTools(outcome == "succeeded" ? .done : .err)
            endLive()
            if !err.isNull { addBlock(.err, text: err["message"].str ?? err.serialized()) }
            if outcome == "interrupted" { addBlock(.sys, text: String(localized: "Interrupted")) }
            let dur = ocT0.map { (tEnd ?? Date().timeIntervalSince1970 * 1000) - $0 }
            let cost = ocCost > 0 ? ocCost : nil
            addBlock(.end) { $0.dur = dur; $0.cost = cost }
            ocT0 = nil; ocCost = 0
        }

        private func opencodeEvent(_ e: AgentsJSON) {
            let ty = e["type"].str ?? ""
            let d = e["data"]
            switch ty {
            case "spark_user": addUser(e); return
            case "spark_oc_session":
                model = e["model"].str ?? model
                info.session = e["id"].str; info.cwd = e["cwd"].str
                return
            case "spark_oc_permission":
                let rid = e["id"]
                let b = addBlock(.perm, key: "p" + (rid.string ?? "")) { b in
                    var p = Perm(rid: rid, engine: .opencode)
                    p.action = e["action"].str; p.resources = e["resources"].array.compactMap(\.str)
                    p.message = e["message"].str; p.toolId = e["source"]["id"].str
                    b.perm = p
                }
                addPending(b, rid.string ?? "")
                return
            case "spark_permission_resolved": resolvePending(e["request_id"].string ?? "", e["decision"].str); return
            case "spark_oc_msg":
                let m = e["msg"]
                switch m["type"].str {
                case "user": addBlock(.user, text: m["text"].str ?? "")
                case "synthetic": if let t = m["text"].str, !t.isEmpty { addBlock(.sys, text: String(t.prefix(300))) }
                case "assistant":
                    for x in m["content"].array {
                        switch x["type"].str {
                        case "text": if let t = x["text"].str, !t.isEmpty { addBlock(.text, text: t) }
                        case "reasoning":
                            if let t = x["text"].str, !t.isEmpty {
                                let c = x["time"]["completed"].double, s0 = x["time"]["created"].double
                                addBlock(.think, text: t) { b in if let c, let s0 { b.secs = (c - s0) / 1000 } }
                            }
                        case "tool":
                            let st = x["state"]
                            let tl = ocTool(x["id"].string ?? UUID().uuidString, x["name"].str, st["input"])
                            if st["status"].str == "completed" { ocToolDone(tl, ok: true, ocOut(st["content"])) }
                            else if st["status"].str == "error" || st["status"].str == "failed" {
                                ocToolDone(tl, ok: false, st["error"]["message"].str ?? ocOut(st["content"]))
                            }
                        default: break
                        }
                    }
                    if !m["error"].isNull, m["finish"].str == "error" { addBlock(.err, text: m["error"]["message"].str ?? m["error"].serialized()) }
                    if !m["tokens"].isNull { ocTokens = m["tokens"] }
                case "idle":
                    finishRunningTools()
                    if m["outcome"].str == "interrupted" { addBlock(.sys, text: String(localized: "Interrupted")) }
                    addBlock(.end)
                case "model-switched":
                    if let p = m["model"]["providerID"].str, let i = m["model"]["id"].str { model = p + "/" + i }
                default: break
                }
                return
            default: break
            }
            let mk = { (k: String) in "oc:\(k):\(d["assistantMessageID"].string ?? ""):\(d["ordinal"].string ?? "")" }
            switch ty {
            case "session.execution.started": ocT0 = e["t"].double ?? Date().timeIntervalSince1970 * 1000; ocCost = 0
            case "session.text.started": if blockByKey[mk("t")] == nil { addBlock(.text, key: mk("t"), live: true) }
            case "session.text.delta": (blockByKey[mk("t")] ?? addBlock(.text, key: mk("t"), live: true)).text += d["delta"].str ?? ""
            case "session.text.ended":
                let b = blockByKey[mk("t")] ?? addBlock(.text, key: mk("t"))
                b.text = d["text"].str ?? b.text; b.live = false
            case "session.reasoning.started": if blockByKey[mk("r")] == nil { addBlock(.think, key: mk("r"), live: true) { $0.t0 = Date() } }
            case "session.reasoning.delta":
                (blockByKey[mk("r")] ?? addBlock(.think, key: mk("r"), live: true) { $0.t0 = Date() }).text += d["delta"].str ?? ""
            case "session.reasoning.ended":
                let b = blockByKey[mk("r")] ?? addBlock(.think, key: mk("r"))
                b.text = d["text"].str ?? b.text; b.live = false
                if let t0 = b.t0 { b.secs = Date().timeIntervalSince(t0) }
            case "session.tool.input.started": ocTool(d["id"].string ?? "", d["name"].str, nil)
            case "session.tool.input.delta":
                if let tl = tools[d["id"].string ?? ""] {
                    tl.raw += d["delta"].str ?? ""
                    if let j = AgentsJSON.parse(tl.raw) { tl.input = ocInput(j) }
                }
            case "session.tool.input.ended":
                if let tl = tools[d["id"].string ?? ""], let t = d["text"].str, let j = AgentsJSON.parse(t) { tl.input = ocInput(j) }
            case "session.tool.called":
                let id = d["id"].string ?? ""
                ocTool(id, tools[id]?.ocName ?? d["name"].str, d["input"])
            case "session.tool.success": if let tl = tools[d["id"].string ?? ""] { ocToolDone(tl, ok: true, ocOut(d["content"])) }
            case "session.tool.failed":
                if let tl = tools[d["id"].string ?? ""] {
                    let o = d["error"]["message"].str ?? ocOut(d["content"])
                    ocToolDone(tl, ok: false, o.isEmpty ? d["error"].serialized() : o)
                }
            case "session.step.ended": ocCost += d["cost"].double ?? 0
            case "session.usage.updated": ocTokens = d["tokens"]
            case "session.step.failed": if !d["error"].isNull { ocErr = d["error"] }
            case "session.retry.scheduled": addBlock(.sys, text: String(localized: "Retrying…"))
            case "session.compaction.started": addBlock(.sys, text: String(localized: "Context compacted"))
            case "session.model.selected":
                if let p = d["model"]["providerID"].str, let i = d["model"]["id"].str { model = p + "/" + i }
            case "session.execution.succeeded": ocEnd("succeeded", .null, e["t"].double); ocErr = .null
            case "session.execution.failed": ocEnd("failed", d["error"].isNull ? ocErr : d["error"], e["t"].double); ocErr = .null
            case "session.execution.interrupted": ocEnd("interrupted", .null, e["t"].double)
            default: break
            }
        }

        // MARK: Antigravity（ACP：session/update 通知原样转发，连续的文本块拼成一条消息）

        private func acpEvent(_ e: AgentsJSON) {
            switch e["type"].str ?? "" {
            case "spark_user":
                closeChunk()
                addUser(e)
                acpIgnoreUser = true
            case "spark_acp_session":
                info.session = e["sessionId"].str
                info.cwd = e["cwd"].str ?? info.cwd
                info.version = e["agent"]["version"].str
                acpAgent = e["agent"]["name"].str
                if !e["modes"].array.isEmpty { acpModes = e["modes"].array.map(Agents.acpMode) }
                if !e["models"].array.isEmpty { acpModels = Agents.normalizeAcpModels(e["models"].array.map(ModelInfo.init)) }
                if !e["efforts"].array.isEmpty { acpEfforts = e["efforts"].array.map { ($0["id"].string ?? "", $0["name"].str ?? ($0["id"].string ?? "")) } }
                if let m = e["model"].str { model = m; s.model = m }
                if let x = e["effort"].str { s.effort = x }
                if let m = e["mode"].str { s.mode = m }
                onAcpOptions?(self)
            case "spark_acp_permission":
                closeChunk()
                let rid = e["request_id"]
                let b = addBlock(.perm, key: "p" + (rid.string ?? "")) { b in
                    var p = Perm(rid: rid, engine: .antigravity)
                    p.toolCall = e["toolCall"]
                    p.options = e["options"].array
                    p.toolId = e["toolCall"]["toolCallId"].str
                    b.perm = p
                }
                addPending(b, rid.string ?? "")
            case "spark_permission_resolved":
                resolvePending(e["request_id"].string ?? "", e["decision"].str)
            case "spark_acp_done":
                closeChunk()
                finishRunningTools()
                endLive()
                if !e["usage"].isNull { acpUsage = e["usage"] }
                let why = e["stopReason"].str ?? ""
                if let err = e["error"].str, !err.isEmpty { addBlock(.err, text: err) }
                else if why == "refusal" { addBlock(.err, text: String(localized: "The model declined to continue.")) }
                else if why == "max_tokens" || why == "max_turn_requests" { addBlock(.sys, text: String(localized: "Stopped: reached the limit for this turn")) }
                if why == "cancelled" { addBlock(.sys, text: String(localized: "Interrupted")) }
                addBlock(.end)
            case "spark_error":
                addBlock(.err, text: e["message"].str ?? "Error")
            case "acp":
                acpUpdate(e["update"], hist: e["spark_history"].truthy)
            default: break
            }
        }

        private func closeChunk() {
            guard let b = acpCur else { return }
            b.live = false
            if b.kind == .think, let t0 = b.t0, b.secs == nil { b.secs = Date().timeIntervalSince(t0) }
            acpCur = nil
        }

        private func appendChunk(_ kind: BlockKind, _ text: String, hist: Bool) {
            if let b = acpCur, b.kind == kind { b.text += text; return }
            closeChunk()
            acpCur = addBlock(kind, text: text, live: !hist && kind != .user) { b in if kind == .think && !hist { b.t0 = Date() } }
        }

        private func acpUpdate(_ u: AgentsJSON, hist: Bool) {
            let k = u["sessionUpdate"].str ?? ""
            let text = u["content"]["text"].str ?? Agents.textOf(u["content"])
            switch k {
            case "user_message_chunk":
                if acpIgnoreUser && !hist { return }
                appendChunk(.user, text, hist: hist)
            case "agent_message_chunk":
                acpIgnoreUser = false
                if u["content"]["type"].str == "image", let img = ImageRef.inline(u["content"]) {
                    closeChunk()
                    addBlock(.imgs) { $0.outImages = [img] }
                    return
                }
                appendChunk(.text, text, hist: hist)
            case "agent_thought_chunk":
                acpIgnoreUser = false
                appendChunk(.think, text, hist: hist)
            case "tool_call", "tool_call_update":
                acpIgnoreUser = false
                closeChunk()
                acpTool(u, hist: hist)
            case "plan":
                todos = u["entries"].array.enumerated().map { i, x in Todo(id: i, text: x["content"].str ?? "", status: x["status"].str ?? "pending") }
            case "available_commands_update":
                cmds = u["availableCommands"].array.map { x in
                    SlashCommand(name: x["name"].str ?? "", arg: x["input"]["hint"].str ?? "", detail: x["description"].str ?? "", tag: "Antigravity")
                }
            case "current_mode_update":
                if let m = u["currentModeId"].str ?? u["modeId"].str { s.mode = m }
            case "config_option_update":
                for o in u["configOptions"].array {
                    let cat = o["category"].str ?? o["id"].str ?? ""
                    let vals = o["options"].array.flatMap { x in x["options"].isArray ? x["options"].array : [x] }
                    switch cat {
                    case "model":
                        if let v = o["currentValue"].str { model = v; s.model = v }
                        if !vals.isEmpty { acpModels = vals.map { ModelInfo(id: $0["value"].string ?? "", name: $0["name"].str ?? ($0["value"].string ?? ""), detail: $0["description"].str) } }
                    case "thought_level", "effort", "reasoning_effort":
                        if let v = o["currentValue"].str { s.effort = v }
                        if !vals.isEmpty { acpEfforts = vals.map { ($0["value"].string ?? "", $0["name"].str ?? ($0["value"].string ?? "")) } }
                    case "mode":
                        if let v = o["currentValue"].str { s.mode = v }
                        if !vals.isEmpty { acpModes = vals.map { Agents.acpMode(.obj(["id": $0["value"], "name": $0["name"], "description": $0["description"]])) } }
                    default: break
                    }
                }
                onAcpOptions?(self)
            case "usage_update":
                if let used = u["used"].double, let size = u["size"].double { acpCtx = (used, size) }
            case "session_info_update":
                if !hist, let t = u["title"].str, !t.isEmpty { s.title = t }
            default: break
            }
        }

        private func acpTool(_ u: AgentsJSON, hist: Bool) {
            let id = u["toolCallId"].string ?? UUID().uuidString
            let tl = tools[id] ?? addTool(Tool(id: id, name: "acp", status: .run))
            if let k = u["kind"].str { tl.kind = k }
            if let t = u["title"].str, !t.isEmpty { tl.title = t }
            if let n = u["name"].str, tl.title == nil { tl.title = n }
            if !u["rawInput"].isNull { tl.input = u["rawInput"] } else if !u["args"].isNull, tl.input.object.isEmpty { tl.input = u["args"] }
            if !u["locations"].isNull { tl.item = tl.item.merging(["locations": u["locations"]]) }
            var out: [String] = []
            for c in u["content"].array {
                switch c["type"].str {
                case "diff":
                    let path = c["path"].str ?? "file"
                    let rows = Agents.lineDiff(c["oldText"].str ?? "", c["newText"].str ?? "")
                    if let i = tl.diffs.firstIndex(where: { $0.path == path }) { tl.diffs[i].rows = rows } else { tl.diffs.append(FileChange(path: path, rows: rows)) }
                case "content":
                    let t = Agents.textOf(.arr([c["content"]]))
                    if !t.isEmpty { out.append(t) }
                default: break
                }
            }
            if !out.isEmpty { tl.output = out.joined(separator: "\n") }
            let ro = u["rawOutput"]
            if !ro.isNull {
                let t = ro["output"].str ?? ro["stdout"].str ?? ro.str ?? (ro.isObject ? ro.serialized(pretty: true) : "")
                if !t.isEmpty { tl.output = t }
                if let x = ro["exitCode"].int ?? ro["exit_code"].int { tl.exit = x }
            }
            switch u["status"].str {
            case "completed": tl.status = .done
            case "failed": tl.status = .err
            case "pending", "in_progress": tl.status = .run
            default: if hist && tl.status == .run && u["sessionUpdate"].str == "tool_call_update" { tl.status = .done }
            }
            if tl.status == .done, !tl.tracked, !tl.diffs.isEmpty {
                tl.tracked = true
                for d in tl.diffs { addFileRows(d.path, d.rows + [DiffRow(kind: "@", text: "…")]) }
            }
        }
    }

    static func textOf(_ content: AgentsJSON) -> String {
        if let s = content.str { return s }
        if content.isArray {
            return content.array.map { x in
                if let s = x.str { return s }
                if x["type"].str == "text" { return x["text"].str ?? "" }
                if x["type"].str == "image" { return "[image]" }
                return ""
            }.joined(separator: "\n")
        }
        return ""
    }

    /// Claude 命令输出 / 历史里的命令记录带着 XML 标签：去掉标签只留内容
    private static let cmdStdRE = try? NSRegularExpression(pattern: #"<local-command-(?:stdout|stderr)>([\s\S]*?)</local-command-(?:stdout|stderr)>"#)
    private static let cmdNameRE = try? NSRegularExpression(pattern: #"<command-name>([\s\S]*?)</command-name>\s*(?:<command-message>[\s\S]*?</command-message>)?\s*(?:<command-args>([\s\S]*?)</command-args>)?"#)

    static func cleanCmdTags(_ s: String) -> String {
        guard s.contains("<local-command-") || s.contains("<command-name>") else { return s }
        var out = s
        if let re = cmdStdRE {
            out = re.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "$1")
        }
        if let re = cmdNameRE {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let args = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
                result += args.isEmpty ? name : name + " " + args
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out
    }
}

// MARK: - Diff

extension Agents {
    /// 逐行 LCS diff，只保留改动附近 3 行上下文（与网页版 lineDiff 一致）
    /// 视图每次重绘都会调用 lineDiff：按 (a, b) 缓存结果，避免 O(n·m) 的 LCS 反复计算
    private final class DiffBox { let rows: [DiffRow]; init(_ r: [DiffRow]) { rows = r } }
    private static let diffCache: NSCache<NSString, DiffBox> = { let c = NSCache<NSString, DiffBox>(); c.countLimit = 200; return c }()

    static func lineDiff(_ a: String, _ b: String) -> [DiffRow] {
        let key = "\(a.count):\(a)\u{0}\(b)" as NSString
        if let hit = diffCache.object(forKey: key) { return hit.rows }
        let rows = computeLineDiff(a, b)
        diffCache.setObject(DiffBox(rows), forKey: key)
        return rows
    }

    private static func computeLineDiff(_ a: String, _ b: String) -> [DiffRow] {
        let A = a.components(separatedBy: "\n"), B = b.components(separatedBy: "\n")
        if A.count * B.count > 250_000 { return A.map { DiffRow(kind: "-", text: $0) } + B.map { DiffRow(kind: "+", text: $0) } }
        let n = A.count, m = B.count
        var dp = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dp[i][j] = A[i] == B[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var out: [DiffRow] = []
        var i = 0, j = 0
        while i < n && j < m {
            if A[i] == B[j] { out.append(DiffRow(kind: " ", text: A[i])); i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { out.append(DiffRow(kind: "-", text: A[i])); i += 1 }
            else { out.append(DiffRow(kind: "+", text: B[j])); j += 1 }
        }
        while i < n { out.append(DiffRow(kind: "-", text: A[i])); i += 1 }
        while j < m { out.append(DiffRow(kind: "+", text: B[j])); j += 1 }
        var keep = [Bool](repeating: false, count: out.count)
        for (idx, r) in out.enumerated() where r.kind != " " {
            for d in -3...3 where idx + d >= 0 && idx + d < out.count { keep[idx + d] = true }
        }
        var res: [DiffRow] = []
        var gap = false
        for (idx, r) in out.enumerated() {
            if keep[idx] { res.append(r); gap = false } else if !gap { res.append(DiffRow(kind: "@", text: "…")); gap = true }
        }
        return res
    }

    static func unifiedRows(_ diff: String) -> [DiffRow] {
        diff.components(separatedBy: "\n").compactMap { l in
            if l.hasPrefix("diff --git") || l.hasPrefix("index ") || l.hasPrefix("--- ") || l.hasPrefix("+++ ") { return nil }
            if l.hasPrefix("@@") { return DiffRow(kind: "@", text: l) }
            if l.hasPrefix("+") { return DiffRow(kind: "+", text: String(l.dropFirst())) }
            if l.hasPrefix("-") { return DiffRow(kind: "-", text: String(l.dropFirst())) }
            return DiffRow(kind: " ", text: String(l.dropFirst()))
        }
    }

    /// Codex 的整轮 diff 按文件拆开
    static func splitTurnDiff(_ diff: String) -> [(path: String, rows: [DiffRow])] {
        var parts: [String] = []
        var cur: [String] = []
        for l in diff.components(separatedBy: "\n") {
            if l.hasPrefix("diff --git "), !cur.isEmpty { parts.append(cur.joined(separator: "\n")); cur = [] }
            cur.append(l)
        }
        if !cur.isEmpty { parts.append(cur.joined(separator: "\n")) }
        return parts.compactMap { p in
            guard p.hasPrefix("diff --git ") else { return nil }
            let first = p.prefix { $0 != "\n" }
            let path = first.split(separator: " ").dropFirst(2).first.map { String($0.dropFirst(2)) } ?? "file"
            return (path, unifiedRows(p))
        }
    }
}
