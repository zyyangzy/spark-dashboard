import SwiftUI

// MARK: - 发件箱：按下发送就在对话里显示这条消息和它的状态，不等服务器（和网页版 deliver / renderOutbox 一样）
//
// 发送中 → 已送达（服务器收下、事件流里出现后由正式的消息块接替）；失败留在原处，可以重试 / 编辑 / 删除。
// 每条带一个 cid，服务器按它去重：断线后重试不会发两遍。
// 新建 / 恢复对话也先显示一个"壳"对话（shell），会话建好后原地换成真的，期间输入的消息按顺序发出。

extension Agents {
    @MainActor @Observable
    final class Outgoing: Identifiable {
        enum State { case sending, sent, failed }
        nonisolated let id = UUID().uuidString
        let text: String
        let typed: String
        let images: [String]
        let atts: [Attachment]
        let queue: Bool
        var worktree = false
        var state = State.sending
        var err: String?
        var t0 = Date()
        /// 服务器收下时的事件数；事件流追过这里，正式的消息块就已经在对话里了
        @ObservationIgnored var n: Int?
        /// 事件流里已经出现了这条消息
        var seen = false
        /// 结果放旁注的命令：旁注条目的 id（不在对话里显示气泡）
        var note: String?

        init(text: String, typed: String, images: [String], atts: [Attachment], queue: Bool) {
            self.text = text; self.typed = typed; self.images = images; self.atts = atts; self.queue = queue
        }
    }

    /// Claude Code 在本地处理、和对话内容无关的命令：结果放旁注。不在表里的，只要 CLI 没有调用模型（<synthetic>），也会移过去
    static let asideCommands: Set<String> = [
        "usage-credits", "extra-usage", "recap", "list-agents", "peers", "skill-doctor", "output-style", "color", "focus", "autocompact",
        "advisor", "mcp", "reload-plugins", "reload-skills", "heapdump", "import", "design-consent", "design-revoke", "agents", "plugin",
        "release-notes", "privacy-settings", "upgrade"]

    static func slashName(_ text: String) -> String {
        guard text.hasPrefix("/") else { return "" }
        let n = text.dropFirst().prefix { !$0.isWhitespace }
        return n.allSatisfy { $0.isLetter || $0.isNumber || "_:.-".contains($0) } ? String(n) : ""
    }

    /// 正在跑的本地命令（Conversation.local）
    struct LocalCommand {
        let event: AgentsJSON
        var text: String { event["text"].str ?? "" }
        var note: String?
        var started = false   // 收到这一轮的 system init
        var output = false
    }

    static func sameText(_ a: String, _ b: String) -> Bool {
        a == b || a.split(whereSeparator: \.isWhitespace) == b.split(whereSeparator: \.isWhitespace)
    }
}

extension Agents.Conversation {
    var visibleOutbox: [Agents.Outgoing] { outbox.filter { !$0.seen && $0.note == nil } }

    /// 事件流里出现了一条用户消息：去掉"发送中"的那一份
    func outboxSeen(_ text: String) {
        guard let o = outbox.first(where: { !$0.seen && Agents.sameText($0.text, text) }) else { return }
        o.seen = true
        if o.state != .sending { outbox.removeAll { $0 === o } }
    }

    /// 服务器已收下、事件流也追过了那个位置：不再单独显示（Codex 的用户消息稍后才到，等它出现或这一轮结束）
    func outboxSweep() {
        guard !outbox.isEmpty else { return }
        let keep = outbox.filter { o in
            !(o.state == .sent && events >= (o.n ?? 0) && (s.engine != .codex || (s.status == "idle" && Date().timeIntervalSince(o.t0) > 5)))
        }
        if keep.count != outbox.count { outbox = keep }
    }

    /// Claude 的本地命令：把它和它的输出放进旁注。返回 true = 这个事件已处理，不进对话
    func localCommand(_ e: AgentsJSON) -> Bool {
        guard routesNotes else { return false }
        let ty = e["type"].str ?? "", notes = AgentsSideNotes.shared, sid = s.id
        if ty == "spark_user" {
            local = nil
            let text = e["text"].str ?? "", name = Agents.slashName(text)
            if name.isEmpty || ["running", "waiting"].contains(s.status) { return false }   // 插进正在跑的一轮：按普通消息处理
            var lc = Agents.LocalCommand(event: e)
            guard Agents.asideCommands.contains(name) else { local = lc; return false }
            lc.note = outbox.first { $0.note != nil && !$0.seen && $0.text == text }?.note ?? notes.run(sid, text, open: AgentsJobs.shared.isLive(self, e))
            local = lc
            outboxSeen(text)
            return true
        }
        guard var lc = local, e["parent_tool_use_id"].str == nil else { return false }
        let synthetic = e["message"]["model"].str == "<synthetic>"
        if lc.started, ty == "stream_event" || (ty == "assistant" && !synthetic) {   // 其实是一轮真正的对话：把消息放回对话
            if let n = lc.note, !lc.output { notes.remove(sid, n); addUser(lc.event) }
            local = nil
            return false
        }
        switch ty {
        case "system" where e["subtype"].str == "init":
            lc.started = true
            local = lc
            return false
        case "assistant" where synthetic && !e["spark_history"].truthy && !e["error"].truthy && !e["isApiErrorMessage"].truthy:
            if lc.note == nil, let last = blocks.last, last.kind == .user, last.text == lc.text {
                blocks.removeLast()
                lc.note = notes.run(sid, lc.text, open: AgentsJobs.shared.isLive(self, e))
            }
            guard let n = lc.note else { return false }
            lc.output = true
            local = lc
            notes.finish(sid, n, Agents.cleanCmdTags(Agents.textOf(e["message"]["content"])))
            return true
        case "result":
            local = nil
            guard let n = lc.note else { return false }
            if !lc.output { notes.finish(sid, n, e["result"].str ?? String(localized: "Done."), error: e["is_error"].bool == true) }
            return true
        default: return false
        }
    }
}

// MARK: - 发送

extension AgentsStore {
    /// 一条消息的发送：对话里按顺序发；壳对话先留着，会话建好后由 adopt 发出
    func deliver(_ c: Agents.Conversation, _ o: Agents.Outgoing) {
        if !c.outbox.contains(where: { $0 === o }) { c.outbox.append(o) }
        o.state = .sending; o.err = nil; o.seen = false; o.t0 = Date()
        if o.note == nil, c.s.engine == .claude, Agents.asideCommands.contains(Agents.slashName(o.text)), !["running", "waiting"].contains(c.s.status) {
            o.note = AgentsSideNotes.shared.run(c.s.id, o.text, open: true)
        }
        if c.shell { return }
        let prev = c.sendTask
        c.sendTask = Task { [weak self] in
            await prev?.value
            await self?.post(c, o)
        }
    }

    private func post(_ c: Agents.Conversation, _ o: Agents.Outgoing) async {
        var body: [String: Any] = ["text": o.text, "cid": o.id]
        if !o.images.isEmpty { body["images"] = o.images }
        if o.queue { body["queue"] = true }
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/send", body)
            o.n = r["n"].int
            o.state = .sent
            let queued = r["queued"].string != nil
            if o.seen || queued { c.outbox.removeAll { $0 === o } }
            if queued { Toasts.shared.show(String(localized: "Queued — it's sent when this turn ends")) }
            if convs[c.s.id] === c { ensureStream(c.s.id) }
            c.outboxSweep()
        } catch {
            if o.seen && Self.connectionLost(error) {   // 回执丢了，但事件流里已经有这条消息：其实送到了
                c.outbox.removeAll { $0 === o }
                return
            }
            o.state = .failed
            o.seen = false
            o.err = error is URLError ? String(localized: "can't reach Spark") : error.localizedDescription
            if let n = o.note {
                AgentsSideNotes.shared.finish(c.s.id, n, o.err ?? "", error: true)
                c.outbox.removeAll { $0 === o }
            }
            if current != c.s.id {
                Toasts.shared.show(String(localized: "Not sent in “\(c.s.title.isEmpty ? "chat" : c.s.title)”: \(o.err ?? "")"), error: true, seconds: 6)
            }
        }
    }

    private static func connectionLost(_ e: Error) -> Bool {
        if case SparkError.http(let code, _) = e { return (502...504).contains(code) }
        return e is URLError
    }

    func discard(_ c: Agents.Conversation, _ o: Agents.Outgoing) { c.outbox.removeAll { $0 === o } }

    func edit(_ c: Agents.Conversation, _ o: Agents.Outgoing) {
        discard(c, o)
        restoreDraft(c.s.id, text: o.typed, attachments: o.atts)
    }

    // MARK: 壳对话

    func openShell(_ e: Agents.Engine, target t: String, cwd: String, title: String, resuming: String? = nil) -> Agents.Conversation {
        let now = Date().timeIntervalSince1970
        var j: [String: AgentsJSON] = ["id": .str("new-" + UUID().uuidString), "engine": .str(e.rawValue), "target": .str(t), "cwd": .str(cwd.isEmpty ? "~" : cwd),
                                       "title": .str(title), "status": .str("starting"), "mode": .str(draftMode(e)), "created": .num(now), "updated": .num(now)]
        if !draftModel(e).isEmpty { j["model"] = .str(draftModel(e)) }
        if !draftEffort(e).isEmpty { j["effort"] = .str(draftEffort(e)) }
        let c = Agents.Conversation(Agents.Summary(.obj(j)))
        c.shell = true
        c.resuming = resuming
        c.fresh = resuming == nil
        convs[c.s.id] = c
        current = c.s.id
        showArchive = false
        focusToken += 1
        return c
    }

    /// 会话建好了：壳原地换成真的（同一个对象，输入框和正在打的字不受影响），留着的消息按顺序发出
    func adopt(_ c: Agents.Conversation, _ s0: Agents.Summary) {
        let old = c.s.id, here = current == old
        guard convs[old] === c else {   // 打开途中被关掉了
            if c.fresh { Task { _ = try? await AgentsAPI.post("/agents/api/sessions/\(s0.id)/close") } }
            return
        }
        convs[old] = nil
        if let t = inputs.removeValue(forKey: old), !t.isEmpty { inputs[s0.id] = [t, inputs[s0.id] ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n") }
        if let a = attachmentsByKey.removeValue(forKey: old) { attachmentsByKey[s0.id] = a + (attachmentsByKey[s0.id] ?? []) }
        AgentsSideNotes.shared.move(old, s0.id)
        let waiting = c.outbox
        if let ex = convs[s0.id] {   // 这个对话已经在别处打开
            c.outbox = []
            ex.resumedChip = c.resumedChip
            if here { open(ex.s) }
            waiting.forEach { deliver(ex, $0) }
            return
        }
        var s = s0
        if s.title.isEmpty { s.title = c.s.title }
        c.s = s
        c.model = s.model
        c.shell = false
        c.resuming = nil
        waiting.forEach { $0.worktree = false }
        register(c)
        if here { current = s.id }
        ensureStream(s.id)
        waiting.forEach { deliver(c, $0) }
        Task { await loadModels(s.target, s.engine) }
    }

    /// 没打开成的历史对话：写给它的文字留在它自己名下，下次打开时放回输入框（不会混进别的对话）
    static func chatDraftKey(_ c: Agents.Chat) -> String { "chat:" + c.id }

    func claimDraft(_ c: Agents.Chat, into id: String) {
        let k = Self.chatDraftKey(c)
        let t = inputs.removeValue(forKey: k) ?? "", a = attachmentsByKey.removeValue(forKey: k) ?? []
        if !t.isEmpty || !a.isEmpty { restoreDraft(id, text: t, attachments: a) }
    }

    /// 没建成：关掉壳，回到 key 那个对话；还没发的文字和附件放进 draft 的草稿（新对话：放回新对话页）
    func abandon(_ c: Agents.Conversation, to key: String?, draft: String = "new") {
        let old = c.s.id, here = current == old
        guard convs[old] === c else { return }
        convs[old] = nil
        let back = key.flatMap { convs[$0] == nil ? nil : $0 }
        let text = (c.outbox.map(\.typed) + [inputs.removeValue(forKey: old) ?? ""]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let atts = c.outbox.flatMap(\.atts) + (attachmentsByKey.removeValue(forKey: old) ?? [])
        AgentsSideNotes.shared.clear(old)
        if here { current = back }
        if !text.isEmpty || !atts.isEmpty { restoreDraft(draft, text: text, attachments: atts) }
    }

    // MARK: /resume：在输入框上方列出对话，边输入边筛选

    private static let resumePattern = #"^/(?:resume|history|continue)\s"#

    /// 输入框里是 "/resume …"：返回筛选文字
    var resumeQuery: String? {
        let v = input
        guard v.hasPrefix("/"), let r = v.range(of: Self.resumePattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(v[r.upperBound...])
    }

    func resumeItems(_ q: String) -> [Agents.SlashCommand] {
        let words = q.lowercased().split(whereSeparator: \.isWhitespace)
        let cur = conv?.s
        var seen = Set<String>(), out: [Agents.SlashCommand] = []
        for e in Agents.Engine.allCases {
            guard let d = side[sideKey(target, e)] else { continue }
            let all = d.projects.flatMap { p in p.chats.map { ($0, p.name) } } + d.unfiled.map { ($0, "") }
            for (c, proj) in all where !seen.contains(c.id) {
                seen.insert(c.id)
                if let cur, c.sid == cur.id || (c.hid != nil && c.hid == cur.nativeID) { continue }
                let hay = "\(c.title) \(proj) \(c.engine.title)".lowercased()
                guard words.allSatisfy({ hay.contains($0) }) else { continue }
                out.append(Agents.SlashCommand(name: c.id, arg: proj, detail: c.displayTitle, tag: "chat", chat: c))
            }
        }
        if out.isEmpty { return [Agents.SlashCommand(name: "", detail: String(localized: "No matching chats"), tag: "none")] }
        return Array(out.sorted { ($0.chat?.mtime ?? 0) > ($1.chat?.mtime ?? 0) }.prefix(50))
    }

    func openResume(_ q: String = "") {
        input = "/resume " + q
        focusToken += 1
        let t = target
        for e in Agents.Engine.allCases where e.available(on: t) { Task { await loadSidebar(t, e) } }
    }

    func pickResume(_ c: Agents.Chat) {
        input = ""
        if c.engine != engine {
            engine = c.engine
            Task { await loadSidebar() }
            Task { await loadModels(target, engine) }
        }
        openChat(c, chip: true)
    }

    /// 输入框上方的列表：/ 命令、/resume 的对话、@ 文件（Mac 和 iPhone 共用）
    func popupItems(dismissed: String?) -> [Agents.SlashCommand] {
        let v = input
        guard v != dismissed else { return [] }
        if let q = resumeQuery { return resumeItems(q) }
        if mentionToken() != nil { return mentionItems() }
        guard v.hasPrefix("/"), v.range(of: #"^/[\w:.-]*$"#, options: .regularExpression) != nil else { return [] }
        return commandList(String(v.dropFirst()))
    }

    // MARK: /usage：和对话无关，另起一个进程查，结果放旁注

    func usageNote() {
        let sid = inputKey, e = curEngine, t = curTarget, acct = conv?.s.account
        let notes = AgentsSideNotes.shared
        let id = notes.run(sid, "/usage", open: true)
        Task {
            do {
                if e == .claude {
                    var body: [String: Any] = ["cmd": "usage", "target": t]
                    if let acct { body["account"] = acct }
                    notes.finish(sid, id, try await AgentsAPI.post("/agents/api/localcmd", body)["text"].str ?? "")
                } else {
                    await loadAccounts(t, refresh: true)
                    let list = (accounts[t]?.accounts ?? []).filter { $0.engine == e }
                    let a = list.first { $0.id == acct } ?? activeAccount(e, t) ?? list.first
                    let rows = (a?.windows ?? []).compactMap { w in w.percent.map { "- **\(w.title)**: \(Int($0.rounded()))%" } }
                    notes.finish(sid, id, rows.isEmpty ? String(localized: "\(e.title) doesn't report plan usage here.") : rows.joined(separator: "\n"))
                }
            } catch {
                notes.finish(sid, id, error.localizedDescription, error: true)
            }
        }
    }
}

// MARK: - 视图

/// 还没进事件流的消息：气泡 + 状态
struct AgentsOutboxView: View {
    let conv: Agents.Conversation
    var body: some View {
        ForEach(conv.visibleOutbox) { o in
            VStack(alignment: .trailing, spacing: 5) {
                if !o.typed.isEmpty { AgentsUserBubble(text: o.typed) }
                if !o.atts.isEmpty {
                    Label(o.atts.map(\.name).joined(separator: ", "), systemImage: "paperclip")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                status(o)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder private func status(_ o: Agents.Outgoing) -> some View {
        switch o.state {
        case .failed:
            HStack(spacing: 8) {
                Label("Not sent: \(o.err ?? "")", systemImage: "exclamationmark.circle").foregroundStyle(.red).lineLimit(3)
                Button("Retry") { AgentsStore.shared.deliver(conv, o) }
                Button("Edit") { AgentsStore.shared.edit(conv, o) }
                Button("Delete") { AgentsStore.shared.discard(conv, o) }
            }
            .font(.caption)
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .sent:
            Label("Delivered", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
        case .sending:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(sending(o))
                AgentsElapsed(since: o.t0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func sending(_ o: Agents.Outgoing) -> String {
        if o.worktree { return String(localized: "Creating the worktree…") }
        if conv.shell && !conv.fresh { return String(localized: "Will send as soon as this chat is open…") }
        if conv.s.status == "starting" && conv.fresh { return String(localized: "Starting \(conv.s.engine.title)…") }
        if ["disconnected", "starting", "error"].contains(conv.s.status) { return String(localized: "Reconnecting, then sending…") }
        return String(localized: "Sending…")
    }
}

/// 已经过了几秒（满 2 秒才显示）
struct AgentsElapsed: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { t in
            let n = Int(t.date.timeIntervalSince(since))
            if n >= 2 { Text(verbatim: n < 60 ? "\(n)s" : "\(n / 60)m \(n % 60)s").monospacedDigit() }
        }
    }
}

/// 对话末尾的状态行：正在打开 / 已断开 / 已送达、等回复 / 正在工作（Mac 和 iPhone 共用）
struct AgentsStatusRow: View {
    let conv: Agents.Conversation
    var body: some View {
        let _ = conv.version   // blocks 不单独触发观察
        let s = conv.s
        let sending = conv.visibleOutbox.contains { $0.state == .sending }   // 气泡下面已经写着状态，不重复
        if conv.reviving || s.status == "starting" {
            if !sending {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    AgentsShimmerText(text: conv.reviving ? String(localized: "Reconnecting…") : conv.shell && !conv.fresh ? String(localized: "Opening conversation… you can already type") : String(localized: "Starting…"))
                }
            }
        } else if s.status == "disconnected" {
            if !sending {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.horizontal.circle").foregroundStyle(.secondary)
                    Text("Disconnected from the agent" + (s.error.map { " — " + $0 } ?? ""))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer()
                    Button("Reconnect") { Task { await AgentsStore.shared.revive(conv) } }
                }
                .font(.callout)
                .padding(12)
                .background(.fill.quinary, in: .rect(cornerRadius: Radius.inner))
            }
        } else if conv.isBusy && !conv.hasLive {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if conv.blocks.last?.kind == .user, let t = conv.sentAt {
                    Label("Delivered", systemImage: "checkmark").foregroundStyle(.secondary)
                    AgentsShimmerText(text: String(localized: "waiting for \(s.engine.title)…"))
                    AgentsElapsed(since: t).foregroundStyle(.secondary)
                } else {
                    AgentsShimmerText(text: conv.sysStatus == "compacting" ? String(localized: "Compacting context…") : String(localized: "Working…"))
                }
            }
        }
    }
}

/// 输入框里：正在接着聊的对话（/resume 选中的）
struct AgentsResumedChip: View {
    let conv: Agents.Conversation
    var body: some View {
        if conv.resumedChip {
            HStack(spacing: 6) {
                AgentsEngineIcon(engine: conv.s.engine, size: 14)
                Text("Continuing: \(conv.s.title.isEmpty ? String(localized: "New Chat") : conv.s.title)").lineLimit(1)
                Button { conv.resumedChip = false } label: { Image(systemName: "xmark").font(.caption2.weight(.semibold)) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.fill.tertiary, in: .capsule)
        }
    }
}
