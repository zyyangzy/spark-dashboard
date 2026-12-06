import SwiftUI

// MARK: - 一个块

struct AgentsBlockView: View {
    let block: Agents.Block
    let conv: Agents.Conversation
    var isFirstPending = false

    var body: some View {
        switch block.kind {
        case .user: AgentsUserMessage(block: block, conv: conv)
        case .text: AgentsBlockMarkdown(block: block)
        case .think: AgentsThinkView(block: block)
        case .tools: AgentsToolGroup(block: block, conv: conv)
        case .perm: AgentsPermView(block: block, conv: conv, isFirst: isFirstPending)
        case .err: AgentsErrorBox(text: block.text)
        case .sys:
            Text(block.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        case .end: AgentsTurnEnd(block: block)
        case .btw: AgentsBtwView(block: block)
        case .note: AgentsNoteView(block: block)
        case .imgs: AgentsOutputImages(images: block.outImages, conv: conv)
        }
    }
}

struct AgentsUserBubble: View {
    let text: String
    @State private var expanded = false

    /// 超长消息（粘贴的日志、整份文档）先折叠：一次排版几万字的 Text 会让 LazyVStack 测量失败、整个聊天空白
    private static let maxChars = 1500, maxLines = 24

    private var shown: (text: String, truncated: Bool) {
        let t = Agents.cleanCmdTags(text)
        guard !expanded else { return (t, false) }
        var end = t.startIndex, lines = 0, chars = 0
        while end < t.endIndex, chars < Self.maxChars, lines < Self.maxLines {
            if t[end] == "\n" { lines += 1 }
            chars += 1
            end = t.index(after: end)
        }
        return end == t.endIndex ? (t, false) : (String(t[..<end]).trimmingCharacters(in: .whitespacesAndNewlines) + "…", true)
    }

    var body: some View {
        let s = shown
        HStack {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 6) {
                Text(s.text)
                    .textSelection(.enabled)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                if s.truncated || expanded {
                    Button(expanded ? "Show Less" : "Show More") { expanded.toggle() }
                        .buttonStyle(.borderless)
                        .font(.callout.weight(.medium))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.fill.secondary, in: .rect(cornerRadius: Radius.pop, style: .continuous))
        }
        .padding(.top, 6)
    }
}

struct AgentsErrorBox: View {
    let text: String
    var body: some View {
        Label {
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.08), in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.red.opacity(0.25), lineWidth: 0.5))
    }
}

struct AgentsTurnEnd: View {
    let block: Agents.Block
    var body: some View {
        let bits = [block.dur.map { AgentsFmt.dur(ms: $0) }, block.cost.flatMap { $0 > 0 ? String(format: "$%.3f", $0) : nil }].compactMap { $0 }
        if !bits.isEmpty {
            Text(bits.joined(separator: " · "))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }
}

/// 闪烁的"思考中"文字
struct AgentsShimmerText: View {
    let text: String
    @State private var on = false
    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .opacity(on ? 0.45 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

struct AgentsThinkView: View {
    let block: Agents.Block

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { block.open.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(block.open ? 90 : 0))
                    if block.live {
                        AgentsShimmerText(text: String(localized: "Thinking…"))
                    } else {
                        Text(block.secs.flatMap { $0 >= 1 ? "Thought for \(Int($0.rounded()))s" : nil } ?? String(localized: "Thought"))
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if block.open {
                Text(block.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(.quaternary).frame(width: 2)
                    }
            }
        }
    }
}

// MARK: - 工具调用

extension Agents {
    /// 图标、动词、参数（网页版 TOOLMETA）
    @MainActor
    static func toolSummary(_ t: Tool) -> (symbol: String, verb: String, arg: String) {
        let i = t.input
        func s(_ k: String) -> String { i[k].str ?? "" }
        switch t.name {
        case "Read": return ("doc.text", "Read", s("file_path"))
        case "Write": return ("doc.badge.plus", "Write", s("file_path"))
        case "Edit", "MultiEdit": return ("pencil", "Edit", s("file_path"))
        case "NotebookEdit": return ("pencil", "Edit Notebook", s("notebook_path"))
        case "Bash": return ("terminal", "Run", s("command"))
        case "Grep": return ("magnifyingglass", "Search", s("pattern") + (i["path"].str.map { "  in " + $0 } ?? ""))
        case "Glob": return ("magnifyingglass", "Find Files", s("pattern"))
        case "LS": return ("folder", "List", s("file_path"))
        case "WebFetch": return ("globe", "Fetch", s("url"))
        case "WebSearch", "web": return ("globe", "Web Search", s("query"))
        case "Task", "Agent": return ("person.2", "Agent", s("description"))
        case "TodoWrite": return ("checklist", "Update Plan", "\(i["todos"].array.count) items")
        case "AskUserQuestion": return ("questionmark.bubble", "Question", i["questions"][0]["question"].str ?? "")
        case "ExitPlanMode": return ("list.bullet.clipboard", "Plan", "")
        case "cmd": return ("terminal", "Ran", s("command"))
        case "patch": return ("pencil", "Edited", i["changes"].array.map { AgentsFmt.base($0["path"].str) }.joined(separator: ", "))
        case "mcp": return ("wrench.and.screwdriver", "Tool", "\(s("server")).\(s("tool"))")
        case "imageView": return ("photo", String(localized: "View Image"), s("path"))
        case "imageGen": return ("photo.badge.plus", String(localized: "Generate Image"), s("prompt"))
        case "acp": return acpSummary(t)
        default:
            var nm = t.name
            if nm.hasPrefix("mcp__") { nm.removeFirst(5) }
            nm = nm.replacingOccurrences(of: "__", with: ".")
            let first = i.object.sorted { $0.key < $1.key }.first { $0.value.str != nil }?.value.str ?? ""
            return ("wrench.and.screwdriver", nm, first)
        }
    }
}

extension Agents {
    /// Antigravity（ACP）工具：按 kind 选图标和动词，参数用标题（命令 / 路径）
    @MainActor
    static func acpSummary(_ t: Tool) -> (symbol: String, verb: String, arg: String) {
        let i = t.input
        let title = t.title ?? ""
        let path = t.item["locations"][0]["path"].str
        let cmd = i["CommandLine"].str ?? i["command"].str ?? i["cmd"].str
        switch t.kind ?? "" {
        case "execute": return ("terminal", t.status == .run ? "Run" : "Ran", cmd ?? title)
        case "edit": return ("pencil", t.status == .run ? "Edit" : "Edited", path ?? title)
        case "read": return ("doc.text", "Read", path ?? title)
        case "search": return ("magnifyingglass", "Search", title)
        case "fetch": return ("globe", "Fetch", title)
        case "think": return ("brain", "Think", title)
        case "delete": return ("trash", "Delete", path ?? title)
        case "move": return ("arrow.right.doc.on.clipboard", "Move", title)
        default: return ("wrench.and.screwdriver", "Tool", title)
        }
    }
}

/// 很长的一组工具调用只显示最后 60 个，上面一个"显示更早的"按钮（和网页一致，长对话保持流畅）
struct AgentsToolGroup: View {
    let block: Agents.Block
    let conv: Agents.Conversation
    @State private var showAll = false
    private static let cap = 60

    var body: some View {
        let items = block.items
        let hidden = showAll ? 0 : max(0, items.count - Self.cap)
        VStack(alignment: .leading, spacing: 2) {
            if hidden > 0 {
                Button("Show \(hidden) Earlier Tool Calls") { showAll = true }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            ForEach(items[hidden...]) { t in AgentsToolRow(tool: t, conv: conv) }
        }
    }
}

struct AgentsToolRow: View {
    let tool: Agents.Tool
    let conv: Agents.Conversation
    @State private var open = false

    var body: some View {
        let sum = Agents.toolSummary(tool)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 10)
                    Image(systemName: sum.symbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text(sum.verb).fontWeight(.medium)
                    Text(String(sum.arg.prefix { $0 != "\n" }.prefix(220)))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    trailing
                }
                .font(.callout)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .background(open ? AnyShapeStyle(.fill.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
            if open {
                AgentsToolBody(tool: tool)
                    .padding(.leading, 23)
                    .padding(.bottom, 6)
            }
            // 工具产出的图片：不用展开也显示
            if !tool.images.isEmpty {
                AgentsOutputImages(images: Array(tool.images.prefix(6)), conv: conv)
                    .padding(.leading, 23)
                    .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 6) {
            if !tool.sub.isEmpty {
                Text(tool.sub.count == 1 ? String(localized: "1 step") : String(localized: "\(tool.sub.count) steps"))
                    .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.fill.tertiary, in: .capsule)
            }
            if tool.background && tool.status == .run {
                Text("Background").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.fill.tertiary, in: .capsule)
            }
            if tool.status == .run, let t0 = tool.t0 {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(AgentsFmt.dur(ms: max(0, ctx.date.timeIntervalSince(t0)) * 1000))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            } else if let ms = tool.ms {
                Text(AgentsFmt.dur(ms: ms)).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            }
            switch tool.status {
            case .run: ProgressView().controlSize(.mini)
            case .done: Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(.green)
            case .err: Image(systemName: "xmark").font(.caption.weight(.semibold)).foregroundStyle(.red)
            }
        }
    }
}

struct AgentsToolBody: View {
    let tool: Agents.Tool

    var body: some View {
        let i = tool.input
        VStack(alignment: .leading, spacing: 6) {
            switch tool.name {
            case "Edit":
                AgentsDiffView(path: i["file_path"].str ?? "", rows: Agents.lineDiff(i["old_string"].str ?? "", i["new_string"].str ?? ""))
            case "MultiEdit":
                ForEach(Array(i["edits"].array.enumerated()), id: \.offset) { _, ed in
                    AgentsDiffView(path: i["file_path"].str ?? "", rows: Agents.lineDiff(ed["old_string"].str ?? "", ed["new_string"].str ?? ""))
                }
            case "Write":
                AgentsDiffView(path: i["file_path"].str ?? "", rows: (i["content"].str ?? "").components(separatedBy: "\n").prefix(400).map { Agents.DiffRow(kind: "+", text: $0) })
            case "patch":
                ForEach(Array(i["changes"].array.enumerated()), id: \.offset) { _, ch in
                    AgentsDiffView(path: ch["path"].str ?? "", rows: Agents.unifiedRows(ch["diff"].str ?? ""))
                }
            case "Bash", "cmd":
                AgentsOutputBox(text: "$ " + (i["command"].str ?? ""))
            case "TodoWrite":
                AgentsTodoList(todos: i["todos"].array.enumerated().map { k, x in
                    Agents.Todo(id: k, text: x["content"].str ?? "", status: x["status"].str ?? "")
                })
            case "Read", "imageView":
                EmptyView()
            case "Task", "Agent" where !tool.sub.isEmpty || !tool.subText.isEmpty:
                if let p = i["prompt"].str, !p.isEmpty {
                    Text("Input").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    AgentsOutputBox(text: p, maxChars: 1500)
                }
                AgentsSubSteps(parent: tool)
            case "acp":
                if !tool.diffs.isEmpty {
                    ForEach(tool.diffs) { d in AgentsDiffView(path: d.path, rows: d.rows) }
                } else if tool.kind == "execute", let c = i["CommandLine"].str ?? i["command"].str {
                    AgentsOutputBox(text: "$ " + c)
                } else if !i.object.isEmpty {
                    AgentsOutputBox(text: i.serialized(pretty: true), maxChars: 3000)
                }
            default:
                Text("Input").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                AgentsOutputBox(text: i.serialized(pretty: true), maxChars: 3000)
            }
            if !tool.output.isEmpty && tool.name != "TodoWrite" && !(tool.status == .done && ["Edit", "Write", "MultiEdit"].contains(tool.name)) {
                AgentsOutputBox(text: tool.output, isError: tool.status == .err)
            }
            if let e = tool.exit, e != 0 {
                Text("Exit code \(e)").font(.caption.weight(.medium)).foregroundStyle(.red)
            }
        }
    }
}

/// 子代理的步骤：每一步一行（图标、动词、参数、状态），左边一条竖线表示嵌套
struct AgentsSubSteps: View {
    let parent: Agents.Tool
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Subagent Steps").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(parent.sub) { x in
                    let sum = Agents.toolSummary(x)
                    let running = x.status == .run && parent.status == .run
                    HStack(spacing: 6) {
                        Image(systemName: sum.symbol).font(.caption).foregroundStyle(.secondary).frame(width: 14)
                        Text(sum.verb).font(.callout.weight(.medium))
                        Text(String(sum.arg.prefix { $0 != "\n" }.prefix(160)))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        if running { ProgressView().controlSize(.mini) }
                        else if x.status == .err { Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.red) }
                        else { Image(systemName: "checkmark").font(.caption2.weight(.semibold)).foregroundStyle(.green) }
                    }
                }
            }
            .padding(.leading, 8)
            .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 2) }
            if parent.status == .run && !parent.subText.isEmpty {
                Text(String(parent.subText.suffix(600))).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AgentsTodoList: View {
    let todos: [Agents.Todo]
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(todos) { t in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: t.done ? "checkmark.circle.fill" : t.doing ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(t.done ? AnyShapeStyle(.green) : t.doing ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        .symbolEffect(.pulse, isActive: t.doing)
                    Text(t.text)
                        .strikethrough(t.done, color: .secondary)
                        .foregroundStyle(t.done ? .secondary : .primary)
                        .fontWeight(t.doing ? .medium : .regular)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
        }
    }
}

// MARK: - 权限确认 / 提问

struct AgentsPermView: View {
    let block: Agents.Block
    let conv: Agents.Conversation
    var isFirst: Bool
    @State private var store = AgentsStore.shared
    /// 拒绝 / 继续规划时附的话（服务器作为插话发给助手）
    @State private var note = ""
    @State private var noteOpen = false

    private var noteExtra: [String: Any] {
        let t = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? [:] : ["message": t]
    }

    private func noteField(_ prompt: LocalizedStringKey) -> some View {
        TextField(prompt, text: $note, axis: .vertical)
            .lineLimit(1...4)
            .textFieldStyle(.plain)
            .font(.callout)
            .padding(8)
            .background(.fill.quaternary, in: .rect(cornerRadius: 8))
    }

    var body: some View {
        if let p = block.perm {
            if let r = block.resolved {
                resolvedRow(p, r)
            } else if p.engine == .antigravity {
                acpCard(p)
            } else if p.isQuestion {
                AgentsAskView(block: block, perm: p)
            } else if p.isPlan {
                card(symbol: "list.bullet.clipboard", title: "Plan ready for review") {
                    AgentsMarkdownView(nodes: Agents.MD.parse(p.input["plan"].str ?? ""))
                    noteField("What should change in the plan? (optional — sent with Keep Planning)")
                } actions: {
                    Button("Keep Planning") { store.resolvePerm(block, "deny", extra: noteExtra) }
                    Button("Approve Plan") { store.resolvePerm(block, "allow") }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                let (what, why) = describe(p)
                card(symbol: "checkmark.shield", title: "\(p.engine.title) wants to \(what)", subtitle: why) {
                    permBody(p)
                    if noteOpen { noteField("Tell it what to do instead (sent with Deny)") }
                } actions: {
                    if !noteOpen {
                        Button("Deny with Note…") { withAnimation(.smooth(duration: 0.2)) { noteOpen = true } }
                            .help("Deny and tell the agent what to do instead")
                    }
                    Button("Deny", role: .destructive) { store.resolvePerm(block, "deny", extra: noteExtra) }
                    if p.engine != .claude || !p.suggestions.array.isEmpty {
                        Button("Allow for This Session") { store.resolvePerm(block, "allow_session") }
                    }
                    Button("Allow") { store.resolvePerm(block, "allow") }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func describe(_ p: Agents.Perm) -> (String, String) {
        switch p.engine {
        case .claude:
            let t = p.tool ?? "a tool"
            let what = t == "Bash" ? "run a command" : ["Edit", "MultiEdit", "NotebookEdit"].contains(t) ? "edit a file" : t == "Write" ? "create a file" : "use \(t)"
            return (what, p.input["description"].str ?? p.desc ?? "")
        case .opencode:
            let a = p.action ?? "tool"
            return (a == "shell" ? "run a command" : (a == "edit" || a == "write") ? "edit a file" : "use \(a)", p.message ?? "")
        case .antigravity:
            let k = p.toolCall["kind"].str ?? ""
            let what = k == "execute" ? "run a command" : k == "edit" ? "edit a file" : k == "delete" ? "delete a file" : k == "fetch" ? "fetch a web page" : "use a tool"
            return (what, "")
        case .codex:
            let m = p.method ?? ""
            let what = m.contains("fileChange") || m.contains("applyPatch") ? "change files" : m == "item/permissions/requestApproval" ? "get extra permissions" : "run a command"
            return (what, p.params["reason"].str ?? "")
        }
    }

    /// Antigravity：服务器给出的每个选项一个按钮（allow_once 为主操作）
    private func acpCard(_ p: Agents.Perm) -> some View {
        let tc = p.toolCall
        let tl = p.toolId.flatMap { conv.tools[$0] }
        let i = tc["rawInput"].isNull ? (tl?.input ?? .null) : tc["rawInput"]
        let cmd = i["CommandLine"].str ?? i["command"].str
        let opts = p.options.sorted { rank($0) < rank($1) }
        return card(symbol: "checkmark.shield", title: "Antigravity wants to \(describe(p).0)", subtitle: tc["title"].str ?? tl?.title ?? "") {
            if let tl, !tl.diffs.isEmpty {
                ForEach(tl.diffs) { d in AgentsDiffView(path: d.path, rows: d.rows) }
            } else if let cmd {
                AgentsOutputBox(text: "$ " + cmd)
            } else if !i.object.isEmpty {
                AgentsOutputBox(text: i.serialized(pretty: true), maxChars: 2500)
            }
            if noteOpen { noteField("Tell it what to do instead (sent with the reject option)") }
        } actions: {
            if !noteOpen && opts.contains(where: { ($0["kind"].str ?? "").hasPrefix("reject") }) {
                Button("Deny with Note…") { withAnimation(.smooth(duration: 0.2)) { noteOpen = true } }
            }
            ForEach(Array(opts.enumerated()), id: \.offset) { _, o in
                let kind = o["kind"].str ?? ""
                let name = o["name"].str ?? o["optionId"].string ?? ""
                let decision = kind == "allow_once" ? "allow" : kind == "allow_always" ? "allow_session" : "deny"
                let action = { store.resolvePerm(block, decision, extra: ["option": o["optionId"].any].merging(decision == "deny" ? noteExtra : [:]) { a, _ in a }) }
                if kind == "allow_once" {
                    Button(name, action: action).buttonStyle(.borderedProminent)
                } else if kind == "reject_once" {
                    Button(name, role: .destructive, action: action)
                } else {
                    Button(name, action: action)
                }
            }
        }
    }

    private func rank(_ o: AgentsJSON) -> Int {
        ["reject_always": 0, "reject_once": 1, "allow_always": 2, "allow_once": 3][o["kind"].str ?? ""] ?? 1
    }

    @ViewBuilder private func permBody(_ p: Agents.Perm) -> some View {
        switch p.engine {
        case .antigravity:
            EmptyView()
        case .claude:
            let i = p.input
            switch p.tool {
            case "Bash": AgentsOutputBox(text: "$ " + (i["command"].str ?? ""))
            case "Edit": AgentsDiffView(path: i["file_path"].str ?? "", rows: Agents.lineDiff(i["old_string"].str ?? "", i["new_string"].str ?? ""))
            case "MultiEdit":
                ForEach(Array(i["edits"].array.enumerated()), id: \.offset) { _, ed in
                    AgentsDiffView(path: i["file_path"].str ?? "", rows: Agents.lineDiff(ed["old_string"].str ?? "", ed["new_string"].str ?? ""))
                }
            case "Write": AgentsDiffView(path: i["file_path"].str ?? "", rows: (i["content"].str ?? "").components(separatedBy: "\n").prefix(300).map { Agents.DiffRow(kind: "+", text: $0) })
            default: AgentsOutputBox(text: i.serialized(pretty: true), maxChars: 2500)
            }
        case .opencode:
            let tl = p.toolId.flatMap { conv.tools[$0] }
            let i = tl?.input ?? .null
            if tl?.name == "Edit", i["old_string"].str != nil {
                AgentsDiffView(path: i["file_path"].str ?? "", rows: Agents.lineDiff(i["old_string"].str ?? "", i["new_string"].str ?? ""))
            } else if tl?.name == "Write", let c = i["content"].str {
                AgentsDiffView(path: i["file_path"].str ?? "", rows: c.components(separatedBy: "\n").prefix(300).map { Agents.DiffRow(kind: "+", text: $0) })
            } else {
                AgentsOutputBox(text: (p.action == "shell" ? "$ " : "") + p.resources.joined(separator: "\n"), maxChars: 2500)
            }
        case .codex:
            let m = p.method ?? ""
            if m.contains("fileChange") || m.contains("applyPatch") {
                let changes = p.item["changes"].array
                if !changes.isEmpty {
                    ForEach(Array(changes.enumerated()), id: \.offset) { _, ch in
                        AgentsDiffView(path: ch["path"].str ?? "", rows: Agents.unifiedRows(ch["diff"].str ?? ""))
                    }
                } else if !p.params["fileChanges"].isNull {
                    AgentsOutputBox(text: p.params["fileChanges"].object.keys.sorted().joined(separator: "\n"))
                }
            } else if m == "item/permissions/requestApproval" {
                AgentsOutputBox(text: p.params["permissions"].serialized(pretty: true), maxChars: 2000)
            } else {
                let cmd = p.params["command"].isArray ? p.params["command"].array.compactMap(\.str).joined(separator: " ")
                    : (p.params["command"].str ?? p.item["command"].str ?? "")
                AgentsOutputBox(text: "$ " + cmd)
            }
        }
    }

    private func resolvedRow(_ p: Agents.Perm, _ r: String) -> some View {
        let label = ["allow": "Allowed", "allow_session": "Allowed for this session", "deny": "Denied", "cancel": "Cancelled", "answer": "Answered"][r] ?? r.capitalized
        let ok = r.hasPrefix("allow") || r == "answer"
        let what = p.isQuestion ? "Question" : p.isPlan ? "Plan" : describe(p).0
        return Label {
            Text("\(label) · \(what)").foregroundStyle(.secondary)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(ok ? .green : .red)
        }
        .font(.callout)
    }

    private func card<B: View, A: View>(symbol: String, title: String, subtitle: String = "", @ViewBuilder body: () -> B, @ViewBuilder actions: () -> A) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .foregroundStyle(.primary)
            if !subtitle.isEmpty {
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            body()
            HStack(spacing: 8) {
                // 没有键盘快捷键批准（回车不会落到"允许"上）；Esc 在输入框里拒绝，见 AgentsStore.escapeInComposer
                #if os(macOS)
                if isFirst {
                    Text("Esc to deny").font(.caption).foregroundStyle(.tertiary)
                }
                #endif
                Spacer()
                actions()
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Spark.cardRadius).strokeBorder(.orange.opacity(0.45), lineWidth: 1))
    }
}

struct AgentsAskView: View {
    let block: Agents.Block
    let perm: Agents.Perm
    @State private var store = AgentsStore.shared

    var body: some View {
        let qs = perm.engine == .claude ? perm.input["questions"].array : perm.params["questions"].array
        VStack(alignment: .leading, spacing: 14) {
            Label("\(perm.engine.title) has a question", systemImage: "questionmark.bubble")
                .font(.headline)
            ForEach(Array(qs.enumerated()), id: \.offset) { _, q in
                question(q)
            }
            HStack {
                Spacer()
                Button("Skip") { store.resolvePerm(block, perm.engine == .codex ? "cancel" : "deny") }
                Button("Submit") {
                    block.sel = block.composedAnswers()
                    store.sendAnswers(block)
                }
                .buttonStyle(.borderedProminent)
                .disabled(block.composedAnswers().isEmpty)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
        .overlay(RoundedRectangle(cornerRadius: Spark.cardRadius).strokeBorder(Color.accentColor.opacity(0.4), lineWidth: 1))
    }

    /// 单选：再点一次取消；多选：逐个切换。自己填的答案一直保留，提交时排在选项后面（和网页一致）
    @ViewBuilder private func question(_ q: AgentsJSON) -> some View {
        let key = perm.engine == .claude ? (q["question"].str ?? "") : (q["id"].string ?? "")
        let opts = q["options"].array
        let multi = q["multiSelect"].bool == true
        VStack(alignment: .leading, spacing: 8) {
            if let h = q["header"].str, !h.isEmpty {
                Text(h.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(q["question"].str ?? "").fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                if multi { Text("Choose any").font(.caption).foregroundStyle(.secondary) }
            }
            ForEach(Array(opts.enumerated()), id: \.offset) { _, o in
                let label = o["label"].str ?? ""
                let on = (block.picks[key] ?? []).contains(label)
                Button {
                    var cur = block.picks[key] ?? []
                    if multi {
                        if on { cur.removeAll { $0 == label } } else { cur.append(label) }
                    } else {
                        cur = on ? [] : [label]
                    }
                    block.picks[key] = cur.isEmpty ? nil : cur
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(label).foregroundStyle(.primary)
                            if let d = o["description"].str, !d.isEmpty {
                                Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(on ? AnyShapeStyle(Color.accentColor.opacity(0.10)) : AnyShapeStyle(.fill.quaternary), in: .rect(cornerRadius: Radius.inner))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            // Claude Code 的提问总能"其他"回答（它的协议没有 isOther 字段）；Codex 只在 isOther 时允许
            if opts.isEmpty || perm.engine == .claude || q["isOther"].bool == true {
                let binding = Binding(get: { block.other[key] ?? "" }, set: { block.other[key] = $0 })
                if q["isSecret"].bool == true {
                    SecureField("Your answer…", text: binding).textFieldStyle(.roundedBorder)
                } else {
                    TextField("Your answer…", text: binding).textFieldStyle(.roundedBorder)
                }
            }
        }
    }
}

// MARK: - /btw 与本地说明

struct AgentsBtwView: View {
    let block: Agents.Block
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("/btw").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Text(block.question).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if block.status == "run" {
                HStack(spacing: 6) { ProgressView().controlSize(.small); AgentsShimmerText(text: String(localized: "Thinking…")) }
            } else if block.status == "error" {
                AgentsErrorBox(text: block.text)
            } else {
                AgentsBlockMarkdown(block: block)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quinary, in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }
}

struct AgentsNoteView: View {
    let block: Agents.Block
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(block.head).font(.caption.weight(.semibold).monospaced()).foregroundStyle(.secondary)
            AgentsBlockMarkdown(block: block)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quinary, in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }
}
