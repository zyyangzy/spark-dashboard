import SwiftUI
import UniformTypeIdentifiers

/// 原生 Agents 页面：工具栏中间是 agent 分段控件（Claude Code / Codex / opencode / Antigravity，和 Models 页一样），
/// 中间一栏是这个 agent 在当前机器上的对话（底部是账户条），右边是对话。计划和改动在输入框上方，会话信息在工具栏 ⓘ。
struct AgentsRootView: View {
    @Environment(AppState.self) private var app
    @State private var store = AgentsStore.shared
    @State private var dropping = false
    @State private var renameText = ""
    @AppStorage("agents.listWidth") private var listWidth: Double = 290

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 0) {
            if store.showList {
                AgentsListColumn()
                    .frame(width: listWidth)
                AgentsColumnDivider(width: $listWidth)
            }
            detail
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .searchable(text: $store.search, placement: .toolbar, prompt: "Search Conversations")
        .toolbar { toolbar }
        .focusedSceneValue(\.pageCommands, commands)
        .task { await store.start() }
        .onChange(of: app.newChatRequest) { store.newChat() }
        .onChange(of: app.refreshRequest) { store.refreshAll() }
        .onChange(of: store.selection) { _, new in store.select(new) }
        .onChange(of: store.search) { if !store.search.isEmpty { store.showList = true } }
        .fileImporter(isPresented: $store.showFileImporter, allowedContentTypes: store.importImages ? [.image] : [.item], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { store.addFiles(urls) }
        }
        .sheet(item: $store.sheet) { sheet in
            switch sheet {
            case .usage: AgentsUsageSheet()
            case .accounts: AgentsAccountsSheet()
            case .signIn(let r): AgentsSignInSheet(request: r)
            case .review: AgentsReviewSheet()
            }
        }
        .modifier(AgentsAccountDialogs(signingOut: $store.signingOut, removing: $store.removing))
        .environment(\.openURL, OpenURLAction { url in
            if let p = Agents.MD.filePath(url) { store.download(p); return .handled }
            return .systemAction
        })
        .alert("Rename Conversation", isPresented: Binding(get: { store.renaming != nil }, set: { if !$0 { store.renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") { if let s = store.renaming { Task { await store.rename(s, renameText) } } }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.renaming) { renameText = store.renaming?.title ?? "" }
        .confirmationDialog("Delete this conversation permanently?",
                            isPresented: Binding(get: { store.deleting != nil }, set: { if !$0 { store.deleting = nil } }),
                            presenting: store.deleting) { id in
            Button("Delete", role: .destructive) { Task { await store.delete(id) } }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text(deleteMessage(id))
        }
        .alert("Conversation is open somewhere else", isPresented: Binding(get: { store.lockPrompt != nil }, set: { if !$0 { store.lockPrompt = nil } }),
               presenting: store.lockPrompt) { lp in
            Button("Force Take Over", role: .destructive) { lp.onForce() }
            Button("Cancel", role: .cancel) {}
        } message: { lp in
            Text(lockMessage(lp))
        }
        .modifier(AgentsDebugAppearance())
    }

    // MARK: 右侧

    @ViewBuilder private var detail: some View {
        ZStack {
            if let c = store.conv {
                AgentsChatView(conv: c).id(c.s.id)
            } else if let h = store.historyItem {
                AgentsHistoryPreview(item: h)
            } else {
                AgentsNewChatView()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { AgentsStore.shared.addFiles([url]) } }
                }
            }
            return true
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: 16))
                    .overlay {
                        Label("Drop files to upload to \(Agents.targetName(store.curTarget))", systemImage: "arrow.down.doc")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.tint)
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }

    private var title: String {
        if let c = store.conv { return c.s.title.isEmpty ? String(localized: "New Chat") : c.s.title }
        if let h = store.historyItem { return h.title }
        return store.engine.title
    }

    private var subtitle: String {
        if let c = store.conv {
            return [Agents.targetName(c.s.target), c.info.cwd ?? c.s.cwd].joined(separator: " · ")
        }
        if let h = store.historyItem { return [Agents.targetName(store.target), h.cwd ?? ""].filter { !$0.isEmpty }.joined(separator: " · ") }
        return Agents.targetName(store.target)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { withAnimation { store.showList.toggle() } } label: {
                Label("Conversations", systemImage: "sidebar.squares.left")
            }
            .help(store.showList ? "Hide Conversation List" : "Show Conversation List")
        }
        ToolbarItem(placement: .principal) {
            Picker("Agent", selection: Binding(get: { store.engine }, set: { store.setEngine($0) })) {
                ForEach(Agents.Engine.allCases) { e in Text(e.title).tag(e) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Agent")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.showInfo.toggle() } label: { Label("Session Info", systemImage: "info.circle") }
                .help("Session Info")
                .disabled(store.conv == nil)
                .popover(isPresented: Binding(get: { store.showInfo && store.conv != nil }, set: { store.showInfo = $0 }), arrowEdge: .bottom) {
                    if let c = store.conv { AgentsInfoPopover(conv: c) }
                }
            Button { store.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                .help("New Chat (⌘N)")
        }
    }

    private var commands: PageCommands {
        let c = store.conv
        let selected: Agents.ListID? = store.selection
        let e = store.engine
        var items: [PageCommand] = [
            .init("New Chat", key: "o", modifiers: [.command, .shift]) { store.newChat() },
            .init("Stop", key: ".", disabled: !(c?.s.isBusy ?? false)) { Task { await store.interrupt() } },
        ]
        if let c, ["disconnected", "error"].contains(c.s.status) {
            items.append(.init("Reconnect") { Task { await store.revive(c) } })
        }
        if case .history(let hid) = selected, let h = store.historyList()?.first(where: { $0.id == hid }) {
            items.append(.init("Resume Conversation") { Task { await store.resume(h) } })
        }
        items += [
            .divider,
            .init("Rename…", disabled: c == nil) { if let c { store.renaming = c.s } },
            .init("Close Conversation", disabled: c == nil) { if let c { Task { await store.close(c.s.id) } } },
            .init("Delete…", key: .delete, modifiers: .command, disabled: selected == nil) { store.deleting = selected },
            .divider,
            .init("Attach Files…", key: "a", modifiers: [.command, .shift]) { store.importImages = false; store.showFileImporter = true },
            .init("Copy Last Reply", key: "c", modifiers: [.command, .shift], disabled: c == nil) { Task { _ = await store.runCommand("/copy") } },
            .init("Export as Markdown…", key: "e", modifiers: [.command, .shift], disabled: c == nil) { if let c { store.exportMarkdown(c) } },
            .divider,
            .init("Session Info", key: "i", modifiers: [.command, .control], disabled: c == nil) { store.showInfo = true },
            .init(store.planOpen ? "Collapse Plan" : "Expand Plan", disabled: c.flatMap(Agents.planSteps) == nil) { store.planOpen.toggle() },
            .init("Review Changes…", key: "d", modifiers: [.command, .shift], disabled: c.map { Agents.changedFiles($0).isEmpty } ?? true) { store.sheet = .review },
            .init(store.showList ? "Hide Conversation List" : "Show Conversation List", key: "l", modifiers: [.command, .control]) { withAnimation { store.showList.toggle() } },
            .divider,
        ]
        for (i, x) in Agents.Engine.allCases.enumerated() {
            items.append(.init("Show \(x.title)", key: KeyEquivalent(Character(String(i + 1))), modifiers: [.command, .option]) { store.setEngine(x) })
        }
        items += [
            .divider,
            .init("Show Usage…", disabled: !e.hasAccounts) { store.sheet = .usage },
            .init("Manage Accounts…") { store.sheet = .accounts },
            .init("Add Account…") { store.startSignIn() },
        ]
        if let a = store.activeAccount(e, store.target), a.loggedIn, e.hasAccounts {
            items.append(.init("Sign Out of \(a.displayName)…") { store.signingOut = a })
        }
        return PageCommands(menu: "Chat", items: items)
    }

    private func deleteMessage(_ id: Agents.ListID) -> String {
        switch id {
        case .history(let h): return store.historyList()?.first { $0.id == h }?.title ?? h
        case .session(let s):
            let t = store.sessions.first { $0.id == s }?.title ?? s
            return t + "\n\n" + String(localized: "The running agent is stopped and its saved conversation is deleted.")
        }
    }

    private func lockMessage(_ lp: Agents.LockPrompt) -> String {
        var lines = ["“\(lp.title)” is open in another Codex window, and Codex only lets one window write to a conversation.", ""]
        for h in lp.holders {
            let cmd = h["cmd"].str ?? ""
            let kind = h["spark"].bool == true ? "Spark Agents (left open earlier)"
                : cmd.contains("app-server") ? (cmd.contains("vscode") ? "VS Code Codex extension" : "Codex app server")
                : cmd.range(of: #"\bexec\b"#, options: .regularExpression) != nil ? "codex exec (batch job)" : "Codex in a terminal"
            lines.append("• \(kind) — PID \(h["pid"].string ?? "?")")
        }
        if lp.holders.isEmpty { lines.append("• Another Codex process (not visible)") }
        lines += ["", "Force Take Over ends that process (your own process only). Unsaved work in that window stops; the conversation history is kept."]
        return lines.joined(separator: "\n")
    }
}

/// 调试：-agentsDark YES 只让本页面用深色（截图检查用，不改系统设置）
private struct AgentsDebugAppearance: ViewModifier {
    func body(content: Content) -> some View {
        if UserDefaults.standard.bool(forKey: "agentsDark") {
            content.preferredColorScheme(.dark)
        } else {
            content
        }
    }
}

// MARK: - 对话列表（中间一栏）

struct AgentsListColumn: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        @Bindable var store = store
        let e = store.engine, t = store.target
        VStack(spacing: 0) {
            header
            List(selection: $store.selection) {
                let mine = store.sessions.filter { $0.engine == e && match($0) }
                let here = mine.filter { $0.target == t }
                let elsewhere = mine.filter { $0.target != t }
                if !here.isEmpty {
                    Section("Active") {
                        ForEach(here) { s in AgentsSessionRow(s: s, showMachine: false).tag(Agents.ListID.session(s.id)) }
                    }
                }
                if !elsewhere.isEmpty {
                    Section("On Other Machines") {
                        ForEach(elsewhere) { s in AgentsSessionRow(s: s, showMachine: true).tag(Agents.ListID.session(s.id)) }
                    }
                }
                if let hist = store.historyList() {
                    let activeNative = Set(store.sessions.compactMap(\.nativeID))
                    let items = hist.filter { !activeNative.contains($0.id) && match($0) }
                    if items.isEmpty {
                        Section {
                            Text(store.search.isEmpty ? "No conversations yet." : "No matches.")
                                .foregroundStyle(.secondary).font(.callout)
                                .selectionDisabled()
                        }
                    }
                    if e.groupsByFolder {
                        ForEach(folders(items), id: \.path) { g in
                            Section {
                                ForEach(g.items) { h in AgentsHistoryRow(h: h, showFolder: false).tag(Agents.ListID.history(h.id)) }
                            } header: {
                                Label(AgentsFmt.base(g.path), systemImage: "folder").help(g.path)
                            }
                        }
                    } else {
                        ForEach(buckets(items), id: \.title) { b in
                            Section(b.title) {
                                ForEach(b.items) { h in AgentsHistoryRow(h: h, showFolder: true).tag(Agents.ListID.history(h.id)) }
                            }
                        }
                    }
                } else {
                    Section {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
                            .selectionDisabled()
                    }
                }
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: Agents.ListID.self) { ids in
                if let id = ids.first { menu(id) }
            } primaryAction: { ids in
                if let id = ids.first { primary(id) }
            }
            .onDeleteCommand { if let s = store.selection { store.deleting = s } }
            .refreshable { await store.loadHistory(refresh: true) }
            Divider()
            AgentsAccountChip()
        }
        .background(.background)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(store.targets) { t in
                    Button {
                        store.setTarget(t.id)
                    } label: {
                        Label {
                            Text(Agents.targetName(t.id))
                            Text(t.detail)
                        } icon: {
                            Image(systemName: t.id == store.target ? "checkmark" : (t.id == "local" ? "laptopcomputer" : "server.rack"))
                        }
                    }
                    .disabled(!store.engine.available(on: t.id))
                }
                Divider()
                Button("Refresh Machines") { Task { await store.loadTargets() } }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 7, height: 7)
                    Text(Agents.targetName(store.target)).fontWeight(.medium)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.accessoryBar)
            .fixedSize()
            .help("Machine")
            Spacer()
            Button { Task { await store.loadHistory(refresh: true) } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.accessoryBar)
                .help("Refresh History")
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 6)
    }
    private var dotColor: Color {
        let t = store.targets.first { $0.id == store.target }
        return t?.online == false ? .red : t?.online == true ? .green : .secondary
    }

    private func match(_ s: Agents.Summary) -> Bool {
        let q = store.search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty || s.title.lowercased().contains(q) || s.cwd.lowercased().contains(q)
    }

    private func match(_ h: Agents.HistoryItem) -> Bool {
        let q = store.search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty || h.title.lowercased().contains(q) || (h.cwd ?? "").lowercased().contains(q)
    }

    private func buckets(_ items: [Agents.HistoryItem]) -> [(title: String, items: [Agents.HistoryItem])] {
        let cal = Calendar.current
        let d0 = cal.startOfDay(for: Date()).timeIntervalSince1970
        var out: [(String, [Agents.HistoryItem])] = []
        for x in items.prefix(150) {
            let t = x.mtime
            let b = t >= d0 ? "Today" : t >= d0 - 86400 ? "Yesterday" : t >= d0 - 7 * 86400 ? "Previous 7 Days" : "Older"
            if out.last?.0 == b { out[out.count - 1].1.append(x) } else { out.append((b, [x])) }
        }
        return out
    }

    /// 按项目文件夹分组（像 Codex / Antigravity 的应用），文件夹按最近使用排序
    private func folders(_ items: [Agents.HistoryItem]) -> [(path: String, items: [Agents.HistoryItem])] {
        var order: [String] = []
        var groups: [String: [Agents.HistoryItem]] = [:]
        for x in items.prefix(200) {
            let k = x.cwd?.isEmpty == false ? x.cwd! : "~"
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(x)
        }
        return order.map { ($0, groups[$0]!) }
    }

    @ViewBuilder private func menu(_ id: Agents.ListID) -> some View {
        switch id {
        case .session(let sid):
            if let s = store.sessions.first(where: { $0.id == sid }) {
                Button("Open") { store.open(s) }
                Button("Rename…") { store.renaming = s }
                Divider()
                Button("Copy Session ID") { copy(s.nativeID ?? s.id) }
                Divider()
                Button("Close Conversation") { Task { await store.close(sid) } }
                Button("Delete…", role: .destructive) { store.deleting = id }
            }
        case .history(let hid):
            if let h = store.historyList()?.first(where: { $0.id == hid }) {
                Button("Resume Conversation") { Task { await store.resume(h) } }
                Button("Copy Session ID") { copy(h.id) }
                if let cwd = h.cwd {
                    Button("New Chat in This Folder") { store.draft.cwd = cwd; store.newChat() }
                }
                Divider()
                Button("Delete…", role: .destructive) { store.deleting = id }
            }
        }
    }

    private func primary(_ id: Agents.ListID) {
        switch id {
        case .session(let sid): if let s = store.sessions.first(where: { $0.id == sid }) { store.open(s) }
        case .history(let hid): if let h = store.historyList()?.first(where: { $0.id == hid }) { Task { await store.resume(h) } }
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

struct AgentsEngineIcon: View {
    let engine: Agents.Engine
    var size: CGFloat = 22
    var body: some View {
        Image(systemName: engine.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.accentColor.gradient, in: .rect(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityLabel(engine.title)
    }
}

struct AgentsSessionRow: View {
    let s: Agents.Summary
    var showMachine = false
    @State private var store = AgentsStore.shared

    var body: some View {
        let status = store.convs[s.id]?.s.status ?? s.status
        let title = store.convs[s.id]?.s.title.nonEmpty ?? s.title.nonEmpty ?? String(localized: "New Chat")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(Agents.statusColor(status) ?? Color.secondary.opacity(0.35))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).fontWeight(.semibold).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(AgentsFmt.ago(s.updated)).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 5) {
                    if let col = Agents.statusColor(status) {
                        Circle().fill(col).frame(width: 6, height: 6)
                        Text(Agents.statusTitle(status)).foregroundStyle(col)
                        Text("·").foregroundStyle(.tertiary)
                    } else if status == "disconnected" || status == "starting" {
                        Text(Agents.statusTitle(status))
                        Text("·").foregroundStyle(.tertiary)
                    }
                    Text(showMachine ? "\(Agents.targetName(s.target)) · \(AgentsFmt.base(s.cwd))" : AgentsFmt.base(s.cwd)).lineLimit(1).truncationMode(.middle)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .help(s.title)
    }
}

struct AgentsHistoryRow: View {
    let h: Agents.HistoryItem
    var showFolder = true
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(h.title).lineLimit(2)
                Spacer(minLength: 4)
                Text(AgentsFmt.ago(h.mtime)).font(.caption).foregroundStyle(.secondary)
            }
            if showFolder, let c = h.cwd, !c.isEmpty {
                Text(c).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
        }
        .padding(.vertical, 3)
        .help(h.title)
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 历史对话（还没打开）：确认后再恢复（避免方向键扫过列表就把每个都拉起来）

struct AgentsHistoryPreview: View {
    let item: Agents.HistoryItem
    @State private var store = AgentsStore.shared
    @State private var busy = false

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(item.title).lineLimit(3).multilineTextAlignment(.center)
            } icon: {
                AgentsEngineIcon(engine: store.engine, size: 44)
            }
        } description: {
            Text("\(store.engine.title) on \(Agents.targetName(store.target)) · \(item.cwd ?? "~")\nLast active \(Date(timeIntervalSince1970: item.mtime).formatted(date: .abbreviated, time: .shortened))")
        } actions: {
            Button {
                busy = true
                Task { await store.resume(item); busy = false }
            } label: {
                if busy { ProgressView().controlSize(.small) } else { Text("Resume Conversation") }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(busy)
        }
        .frame(maxWidth: 560)
    }
}

// MARK: - 新对话（空状态：居中的标题 + 大输入框 + 机器 / 文件夹 / 最近文件夹）

struct AgentsNewChatView: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        @Bindable var store = store
        let e = store.engine
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            VStack(spacing: 26) {
                VStack(spacing: 10) {
                    Image(systemName: e.symbol)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(e.emptyTitle)
                        .font(titleFont(e))
                        .multilineTextAlignment(.center)
                }
                VStack(alignment: .leading, spacing: 10) {
                    signInNotice
                    AgentsComposer()
                    contextRow
                }
                .frame(maxWidth: 720)
            }
            .padding(.horizontal, 32)
            Spacer(minLength: 40)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {  // 调试：-agentsFolderPicker YES 启动时打开文件夹选择器（截图用）
            if UserDefaults.standard.bool(forKey: "agentsFolderPicker") {
                try? await Task.sleep(for: .seconds(2))
                store.pickingFolder = true
            }
        }
    }

    /// 每个 agent 的标题字体，模仿各自应用：Claude 用衬线体，Codex / Antigravity 用无衬线，opencode 用等宽
    private func titleFont(_ e: Agents.Engine) -> Font {
        switch e {
        case .claude: .system(size: 32, weight: .regular, design: .serif)
        case .codex: .system(size: 28, weight: .medium)
        case .antigravity: .system(size: 28, weight: .regular)
        case .opencode: .system(size: 24, weight: .medium, design: .monospaced)
        }
    }

    /// 当前账户没登录：输入框上方提示去登录
    @ViewBuilder private var signInNotice: some View {
        let e = store.engine
        if e.hasAccounts, let a = store.activeAccount(e, store.target), !a.loggedIn {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                Text("\(e.title) isn't signed in on \(Agents.targetName(store.target)).")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Sign In…") { store.sheet = .signIn(Agents.SignInRequest(engine: e, target: store.target, account: a.isDefault ? nil : a.id)) }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.orange.opacity(0.08), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.orange.opacity(0.25), lineWidth: 0.5))
        }
    }

    private var contextRow: some View {
        @Bindable var store = store
        return HStack(spacing: 2) {
            Menu {
                ForEach(store.targets) { t in
                    Button {
                        store.setTarget(t.id)
                    } label: {
                        Label { Text(Agents.targetName(t.id)); Text(t.detail) } icon: {
                            Image(systemName: t.id == store.target ? "checkmark" : (t.id == "local" ? "laptopcomputer" : "server.rack"))
                        }
                    }
                    .disabled(t.online == false || !store.engine.available(on: t.id))
                }
            } label: {
                Label(Agents.targetName(store.target), systemImage: store.target == "local" ? "laptopcomputer" : "server.rack")
            }
            .agentsBarMenu()
            .controlSize(.regular)
            .help("Machine")

            Button { store.pickingFolder = true } label: {
                Label(folderName, systemImage: "folder")
            }
            .buttonStyle(.accessoryBar)
            .controlSize(.regular)
            .help(store.draft.cwd)
            .popover(isPresented: $store.pickingFolder, arrowEdge: .bottom) {
                AgentsFolderPicker(target: store.target) { p in
                    store.draft.cwd = p
                    store.pickingFolder = false
                    store.focusToken += 1
                } onCancel: { store.pickingFolder = false }
            }

            let folders = store.recentFolders(store.target).filter { $0 != store.draft.cwd }
            if !folders.isEmpty {
                Divider().frame(height: 14).padding(.horizontal, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(folders.prefix(5), id: \.self) { p in
                            Button { store.draft.cwd = p; store.focusToken += 1 } label: {
                                Text(AgentsFmt.base(p)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.accessoryBar)
                            .help(p)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
    }

    private var folderName: String {
        let p = store.draft.cwd.isEmpty ? "~" : store.draft.cwd
        return p == "~" ? "~" : AgentsFmt.base(p)
    }
}

// MARK: - 对话

struct AgentsChatView: View {
    let conv: Agents.Conversation
    @State private var store = AgentsStore.shared
    @State private var shownFrom: Int?
    @State private var atBottom = true
    @State private var pos = ScrollPosition(edge: .bottom)

    private let window = 60

    var body: some View {
        let _ = conv.version
        Group {
            if conv.catchTo > 0 {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Loading chat…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                scroll
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                AgentsWorkPanel(conv: conv)
                AgentsComposer()
            }
                .frame(maxWidth: 780)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
                .padding(.top, 6)
                .frame(maxWidth: .infinity)
        }
        .onChange(of: conv.catchTo) { shownFrom = nil }
    }

    private var scroll: some View {
        let blocks = conv.blocks
        let from = min(shownFrom ?? max(0, blocks.count - window), blocks.count)
        let first = conv.firstPending
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if from > 0 {
                    Button("Show \(from) Earlier Items") {
                        shownFrom = max(0, from - window)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                }
                ForEach(blocks[from...]) { b in
                    AgentsBlockView(block: b, conv: conv, isFirstPending: b === first)
                }
                statusRow
            }
            .frame(maxWidth: 780, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .onAppear { if shownFrom == nil { shownFrom = max(0, blocks.count - window) } }
        }
        .scrollPosition($pos)
        .defaultScrollAnchor(.bottom)
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 80
        } action: { _, v in atBottom = v }
        .onChange(of: conv.version) { if atBottom { pos.scrollTo(edge: .bottom) } }
    }

    @ViewBuilder private var statusRow: some View {
        let s = conv.s
        if conv.reviving || s.status == "starting" {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                AgentsShimmerText(text: String(localized: conv.reviving ? "Reconnecting…" : "Starting…"))
            }
        } else if s.status == "disconnected" {
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.circle").foregroundStyle(.secondary)
                Text("Disconnected from the agent" + (s.error.map { " — " + $0 } ?? ""))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                Spacer()
                Button("Reconnect") { Task { await store.revive(conv) } }
            }
            .font(.callout)
            .padding(12)
            .background(.fill.quinary, in: .rect(cornerRadius: 12))
        } else if conv.isBusy && !conv.hasLive {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                AgentsShimmerText(text: String(localized: conv.sysStatus == "compacting" ? "Compacting context…" : "Working…"))
            }
        }
    }
}

/// 对话列表和对话之间的分隔线：可拖动调整列表宽度
struct AgentsColumnDivider: View {
    @Binding var width: Double
    @State private var start: Double?

    var body: some View {
        Rectangle()
            .fill(.separator)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(.rect)
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in
                            let s0 = start ?? width
                            start = s0
                            width = min(max(s0 + g.translation.width, 240), 440)
                        }
                        .onEnded { _ in start = nil })
            }
            .zIndex(1)
    }
}
