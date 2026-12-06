import SwiftUI
import UniformTypeIdentifiers

/// 原生 Agents 页面（和网页版同一套结构）：工具栏中间是 agent 分段控件；左边浮着一块玻璃侧栏（新对话、机器、搜索、
/// 项目 / 未分类、归档、账户），右边是对话、新对话或归档。侧栏的分组、归档都由服务器决定，这里只显示。
struct AgentsRootView: View {
    @Environment(AppState.self) private var app
    @State private var store = AgentsStore.shared
    @State private var renameText = ""
    @AppStorage("agents.listWidth") private var listWidth: Double = 290
    @AppStorage("agents.panelOpen") private var panelOpen = false
    @AppStorage("agents.panelTab") private var panelTab: AgentsPanelTab = .plan
    @State private var jobs = AgentsJobs.shared

    var body: some View {
        @Bindable var store = store
        // 和网页 1:1：三块浮着的玻璃（侧栏 / 对话 / 面板），彼此和窗口边缘都留 10pt；顶栏在对话玻璃里面
        HStack(spacing: Radius.windowInset) {
            if store.showList {
                AgentsListColumn()
                    .frame(width: listWidth)
                    .overlay(alignment: .trailing) { AgentsColumnDivider(width: $listWidth).offset(x: 9) }
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .zIndex(1)
            }
            VStack(spacing: 0) {
                AgentsHeader(panelOpen: $panelOpen, leadingInset: store.showList ? 0 : 64, title: title)
                detail
            }
            .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(.rect(cornerRadius: Radius.window, style: .continuous))
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.window))   // 三块（侧栏 / 对话 / 面板）统一用系统 Liquid Glass
            if panelOpen {
                AgentsSidePanel(tab: $panelTab) { withAnimation(.smooth(duration: 0.25)) { panelOpen = false } }
                    .frame(width: 340)
                    .frame(maxHeight: .infinity)
                    .clipShape(.rect(cornerRadius: Radius.window, style: .continuous))
                    .glassEffect(.regular, in: .rect(cornerRadius: Radius.window))   // 三块（侧栏 / 对话 / 面板）统一用系统 Liquid Glass
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(Radius.windowInset)
        .ignoresSafeArea(.container, edges: .top)
        .background { AgentsWindowChrome(title: title) }
        // 标题栏里的标题视图（即使隐藏）会盖住顶栏按钮、吞掉点击（开关一次抽屉后就会出现）——这一页直接把标题从工具栏里拿掉
        .toolbar(removing: .title)
        .onAppear { AgentsClickTest.run() }
        // 以前打开 Jobs / ⓘ 弹出框的地方（菜单、快捷键、任务条、斜杠命令）现在都打开右侧面板对应的标签
        .onChange(of: jobs.showPopover) { if jobs.showPopover { openPanel(.jobs); jobs.showPopover = false } }
        .onChange(of: store.showInfo) { if store.showInfo { openPanel(.info); store.showInfo = false } }
        .modifier(AgentsDropTarget())   // 整个区域（侧栏 + 对话）都能放文件 / 图片，见 AgentsDrop.swift
        .background { AgentsAmbientBackground() }
        .navigationTitle(title)
        .focusedSceneValue(\.pageCommands, commands)
        .task { await store.start() }
        .onChange(of: app.newChatRequest) { store.newChat() }
        .onChange(of: app.refreshRequest) { store.refreshAll() }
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
        .alert(store.renaming?.title ?? "", isPresented: Binding(get: { store.renaming != nil }, set: { if !$0 { store.renaming = nil } }),
               presenting: store.renaming) { r in
            TextField(r.placeholder, text: $renameText)
            Button("Rename") { Task { await r.perform(renameText) } }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            if !r.message.isEmpty { Text(r.message) }
        }
        .onChange(of: store.renaming?.id) { renameText = store.renaming?.value ?? "" }
        .alert("Delete Chat?", isPresented: Binding(get: { store.deleting != nil }, set: { if !$0 { store.deleting = nil } }),
               presenting: store.deleting) { c in
            Button("Delete", role: .destructive) { Task { await store.deleteAll(c) } }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            let ms = Agents.members(of: c)
            if ms.count > 1 {
                Text("“\(String(c.displayTitle.prefix(80)))” is deleted in all \(ms.count) agents (\(ms.map(\.engine.title).joined(separator: ", "))). This can't be undone.")
            } else {
                Text("Delete this conversation permanently?\n\n\(String(c.displayTitle.prefix(80)))")
            }
        }
        .alert("Conversation is open somewhere else", isPresented: Binding(get: { store.lockPrompt != nil }, set: { if !$0 { store.lockPrompt = nil } }),
               presenting: store.lockPrompt) { lp in
            Button("Force Take Over", role: .destructive) { lp.onForce() }
            Button("Cancel", role: .cancel) {}
        } message: { lp in
            Text(lockMessage(lp))
        }
        .modifier(AgentsProjectsSheets())
        .modifier(AgentsDebugAppearance())
        .modifier(AgentsExtrasHost())
    }

    // MARK: 右侧

    @ViewBuilder private var detail: some View {
        ZStack {
            if let c = store.conv {
                AgentsChatView(conv: c).id(c.s.id)
            } else if store.showArchive {
                AgentsArchiveView()
            } else {
                AgentsNewChatView()
            }
        }
    }

    private var title: String {
        if let c = store.conv { return c.s.title.isEmpty ? String(localized: "New Chat") : c.s.title }
        if store.showArchive { return String(localized: "Archive") }
        return String(localized: "New Chat")
    }

    private var subtitle: String {
        if let c = store.conv {
            return [Agents.targetName(c.s.target), c.info.cwd ?? c.s.cwd].joined(separator: " · ")
        }
        return Agents.targetName(store.target)
    }

    private func openPanel(_ t: AgentsPanelTab) {
        panelTab = t
        if !panelOpen { withAnimation(.smooth(duration: 0.25)) { panelOpen = true } }
    }

    private var commands: PageCommands {
        let c = store.conv
        let e = store.engine
        let row = store.convChat
        var items: [PageCommand] = [
            .init("New Chat", key: "o", modifiers: [.command, .shift]) { store.newChat() },
            .init("Stop", key: ".", disabled: !(c?.s.isBusy ?? false)) { Task { await store.interrupt() } },
        ]
        if let c, ["disconnected", "error"].contains(c.s.status) {
            items.append(.init("Reconnect") { Task { await store.revive(c) } })
        }
        items += [
            .divider,
            .init("Rename…", disabled: c == nil) { store.renameCurrent() },
            .init("Archive", disabled: row?.hid == nil || row?.active == true) { if let row { Task { await store.setArchived(row, true) } } },
            .init("Close Conversation", disabled: c == nil) { if let c { Task { await store.close(c.s.id) } } },
            .init("Show Archive") { store.openArchive() },
            .divider,
            .init("New Project…") { AgentsProjects.shared.newProject = true },
            .init("Split…", disabled: row?.hid == nil) { if let row { store.openSplit(row) } },
        ]
        items += AgentsExtras.commands(store)
        items += [
            .divider,
            .init("Attach Files…", key: "a", modifiers: [.command, .shift]) { store.importImages = false; store.showFileImporter = true },
            .init("Copy Last Reply", key: "c", modifiers: [.command, .shift], disabled: c == nil) { Task { _ = await store.runCommand("/copy") } },
            .init("Export as Markdown…", key: "e", modifiers: [.command, .shift], disabled: c == nil) { if let c { store.exportMarkdown(c) } },
            .divider,
            .init("Session Info", key: "i", modifiers: [.command, .control], disabled: c == nil) { store.showInfo = true },
            .init(store.planOpen ? "Collapse Plan" : "Expand Plan", disabled: c.flatMap(Agents.planSteps) == nil) { store.planOpen.toggle() },
            .init("Review Changes…", key: "d", modifiers: [.command, .shift], disabled: c.map { Agents.changedFiles($0).isEmpty } ?? true) { store.sheet = .review },
            .init(store.showList ? "Hide Conversation List" : "Show Conversation List", key: "l", modifiers: [.command, .control]) { withAnimation { store.showList.toggle() } },
            .init(panelOpen ? "Hide Panel" : "Show Panel", key: "p", modifiers: [.command, .control]) { withAnimation(.smooth(duration: 0.25)) { panelOpen.toggle() } },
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

/// Agents 用和整个窗口同一张环境背景（Core/Glass.swift 的 MeshGradient）
struct AgentsAmbientBackground: View {
    var body: some View { AmbientBackground().allowsHitTesting(false) }
}

// MARK: - 侧栏（浮着的玻璃面板，和网页一样）

struct AgentsListColumn: View {
    @State private var store = AgentsStore.shared
    @State private var addingProject = false
    @State private var hoverGroup: String?
    @FocusState private var searchFocused: Bool

    private static let shownPerProject = 5
    private static let unfiledKey = "@unfiled"

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            header
            // 行是按钮（和网页一样）：单击 / 回车打开，已打开的直接切过去，否则从历史恢复。
            // 不绑定 List 的选择，所以列表拿到焦点、方向键移动都不会打开任何对话。
            List {
                content
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            archiveRow
            Divider().padding(.horizontal, 12)
            AgentsAccountChip()
                .padding(.vertical, 2)
        }
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.window))
        .popover(isPresented: $addingProject, arrowEdge: .trailing) {
            AgentsFolderPicker(target: store.target, adding: true) { p in
                addingProject = false
                Task { await store.addProject(p) }
            } onCancel: { addingProject = false }
        }
    }

    // MARK: 顶部：新对话、机器、搜索

    private var header: some View {
        @Bindable var store = store
        return VStack(spacing: 10) {
            Button { store.newChat() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus").fontWeight(.medium).foregroundStyle(.tint)
                    Text("New Chat")
                    Spacer(minLength: 4)
                    Text("⌘N").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .contentShape(.rect)
            }
            .buttonStyle(AgentsCardButtonStyle())
            .help("New Chat (⌘N)")
            .clickTestFrame("newchat")

            // 机器标签放不下就换行（和网页一样），不横向滚动、不截断
            ModelsFlow(spacing: 6) {
                ForEach(store.targets) { t in machineChip(t) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 1)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Chats and Projects", text: $store.search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onExitCommand { store.search = ""; searchFocused = false }
                if !store.search.isEmpty {
                    Button { store.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .help("Clear Search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.fill.tertiary, in: .rect(cornerRadius: Radius.inner))
        }
        .padding(.horizontal, 12)
        .padding(.top, 44)      // 红绿灯落在侧栏玻璃的左上角，新对话按钮在它下面留出一整行
        .padding(.bottom, 4)
    }

    private func machineChip(_ t: Agents.Target) -> some View {
        let on = t.id == store.target
        let ok = store.engine.available(on: t.id)
        return Button { store.setTarget(t.id) } label: {
            HStack(spacing: 6) {
                StatusDot(state: t.online == false ? .bad : t.online == true ? .ok : .off)
                Text(Agents.targetName(t.id)).lineLimit(1)
            }
            .font(.callout.weight(on ? .medium : .regular))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background {
                if on {
                    Capsule().fill(.background).shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                } else {
                    Capsule().fill(.fill.quaternary)
                }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(!ok)
        .help(Agents.targetName(t.id) + " · " + t.detail)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: 项目 / 未分类

    private struct SideGroup: Identifiable {
        let id: String
        let project: Agents.Project?
        let chats: [Agents.Chat]
        let all: [Agents.Chat]
    }

    private var query: String { store.search.trimmingCharacters(in: .whitespaces).lowercased() }

    /// 搜索：项目名 / 路径匹配就显示整个项目，否则只显示标题匹配的对话
    private func groups(_ d: Agents.Sidebar) -> [SideGroup] {
        let q = query
        var out: [SideGroup] = []
        let raw: [(String, Agents.Project?, [Agents.Chat])] = d.projects.map { ($0.path, $0, $0.chats) } + (d.unfiled.isEmpty ? [] : [(Self.unfiledKey, nil, d.unfiled)])
        for (k, p, chats) in raw {
            if q.isEmpty { out.append(SideGroup(id: k, project: p, chats: chats, all: chats)); continue }
            let name = p?.name ?? String(localized: "Unfiled")
            if name.lowercased().contains(q) || (p?.path.lowercased().contains(q) ?? false) {
                out.append(SideGroup(id: k, project: p, chats: chats, all: chats))
            } else {
                let hit = chats.filter { $0.title.lowercased().contains(q) }
                if !hit.isEmpty { out.append(SideGroup(id: k, project: p, chats: hit, all: chats)) }
            }
        }
        return out
    }

    @ViewBuilder private var content: some View {
        if let d = store.sidebar {
            let gs = groups(d)
            if query.isEmpty {
                Section {
                    if d.projects.isEmpty {
                        note("Choose a folder when you start a chat, or add one with +.")
                    }
                } header: {
                    HStack {
                        Text("Projects")
                        Spacer()
                        Button { AgentsProjects.shared.newProject = true } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless)
                            .help("New Project…")
                            .accessibilityLabel("New Project…")
                            .padding(.trailing, AgentsChatRow.dotSlot + 6 + 14 - 4)   // 和下面的数字、时间对齐在同一条右边线
                    }
                }
            }
            ForEach(gs) { g in
                Section(isExpanded: Binding(get: { !query.isEmpty || !store.isCollapsed(g.id) },
                                            set: { store.setCollapsed(g.id, !$0) })) {
                    let more = query.isEmpty && !store.showAll.contains(g.id) && g.chats.count > Self.shownPerProject + 1
                    let icons = g.project?.shared == true || g.all.contains(where: \.mergedFrom)  // 共享项目 / 有合并结果：每行都显示助手图标
                    ForEach(more ? Array(g.chats.prefix(Self.shownPerProject)) : g.chats) { c in
                        let on = c.sid != nil && (c.sid == store.current || c.members.contains { $0.sid == store.current })
                        Button { store.openChat(c) } label: { AgentsChatRow(chat: c, icons: icons) }
                            .buttonStyle(.plain)
                            .agentsChatDrag(c)
                            .contextMenu { chatMenu(c) }
                            .listRowBackground(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).fill(on ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.clear)).padding(.horizontal, 10))
                            .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    if more {
                        Button("Show \(g.chats.count - Self.shownPerProject) More") { store.showAll.insert(g.id) }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                    if g.project != nil && g.all.isEmpty { note("No chats here yet") }
                } header: {
                    groupHeader(g)
                }
            }
            if query.isEmpty && d.unfiled.isEmpty { AgentsUnfiledDropZone() }  // 拖动时才出现
            if gs.isEmpty && !query.isEmpty {
                note("No chats match “\(store.search.trimmingCharacters(in: .whitespaces))”.")
            } else if gs.isEmpty && d.projects.isEmpty {
                note("No conversations yet.")
            }
        } else if store.sideFailed.contains(store.sideKey()) {
            note("Can't load conversations.")
        } else {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
        }
    }

    private func groupHeader(_ g: SideGroup) -> some View {
        HStack(spacing: 6) {
            if g.project == nil { Image(systemName: "tray").foregroundStyle(.secondary) }
            Text(g.project?.name ?? String(localized: "Unfiled"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if g.project?.shared == true {
                Image(systemName: "person.2.fill").font(.caption2).foregroundStyle(.secondary)
                    .help("Shared across agents").accessibilityLabel("Shared across agents")
            }
            if store.isCollapsed(g.id) && g.all.contains(where: \.active) {
                StatusDot(state: .ok)
            }
            Spacer(minLength: 4)
            if let p = g.project { AgentsMergeRing(target: store.target, project: p) }
            // 右侧一列和对话行对齐：数字和对话行的时间右对齐；⋯ 只在悬停时出现、替换数字（和 Finder / 邮件的侧栏一样）
            ZStack(alignment: .trailing) {
                if !g.all.isEmpty {
                    Text("\(g.all.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .opacity(g.project != nil && hoverGroup == g.id ? 0 : 1)
                }
                if let p = g.project {
                    Menu { projectMenu(p) } label: { Image(systemName: "ellipsis").font(.caption.weight(.semibold)) }
                        .menuStyle(.button)
                        .buttonStyle(.borderless)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .opacity(hoverGroup == g.id ? 1 : 0)
                        .help("Project Actions")
                }
            }
            .frame(minWidth: 24, alignment: .trailing)
            // 分区标题比列表行往右多伸出 14pt（List 的 sidebar 样式），再加上对话行的"间距 + 状态点"一格，数字才和时间对齐
            Color.clear.frame(width: AgentsChatRow.dotSlot + 6 + 14, height: 1)
        }
        .onHover { hoverGroup = $0 ? g.id : (hoverGroup == g.id ? nil : hoverGroup) }
        .help(g.project.map { AgentsFmt.tilde($0.path, home: store.home) }
              ?? String(localized: "Chats started without a project folder. Each has its own folder in ~/.spark/chats; unused for 30 days, they move to the archive."))
        .contextMenu { if let p = g.project { projectMenu(p) } }
        .agentsChatDrop(g.id)
    }

    @ViewBuilder private func projectMenu(_ p: Agents.Project) -> some View {
        Button("New Chat Here") { store.newChat(in: p) }
        Button("Quick Question…") { AgentsExtras.quickQuestion(p, target: store.target) }
        Button("Rename…") { store.renameProject(p) }
        Button("Copy Path") { copy(p.path) }
        AgentsProjectMenuItems(project: p)
        if p.chats.isEmpty {
            Divider()
            Button("Remove from Sidebar") { Task { await store.removeProject(p) } }
        }
    }

    @ViewBuilder private func chatMenu(_ c: Agents.Chat) -> some View {
        Button(c.sid != nil ? "Open" : "Resume Conversation") { store.openChat(c) }

        Divider()
        AgentsChatMenuItems(chat: c)
        if c.hid != nil { Button("Rename…") { store.renameAll(c) } }
        if c.hid != nil && !c.active { Button("Archive") { Task { await store.archiveAll(c) } } }
        if let sid = c.sid { Button("Close Conversation") { Task { await store.close(sid) } } }
        if c.hid != nil && c.sid == nil {
            Divider()
            Button("Delete…", role: .destructive) { store.deleting = c }
        }
    }

    private func note(_ t: LocalizedStringKey) -> some View {
        Text(t).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 底部：归档

    private var archiveRow: some View {
        let n = store.sidebar?.archived ?? 0
        let on = store.showArchive
        return Button { store.openArchive() } label: {
            HStack(spacing: 8) {
                Image(systemName: "archivebox").foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).frame(width: 18)
                Text("Archive")
                Spacer()
                if n > 0 { Text("\(n)").font(.callout).foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(on ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .clickTestFrame("archive")
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityAddTraits(on ? .isSelected : [])
        .help("Archived chats on \(Agents.targetName(store.target))")
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        Toasts.shared.show(String(localized: "Copied"))
    }
}

/// 侧栏里的按钮（"New Chat"）：内容层的小卡片，悬停 / 按下时变深
struct AgentsCardButtonStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.background.opacity(configuration.isPressed ? 0.6 : hover ? 1 : 0.85), in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
            .onHover { hover = $0 }
    }
}

/// 助手图标：和网页一样的淡色方块 + 彩色字形（Claude 橙、Codex 靛蓝、opencode 中性、Antigravity 蓝）
struct AgentsEngineIcon: View {
    let engine: Agents.Engine
    var size: CGFloat = 22
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let (fg, bg) = colors
        AgentsEngineGlyph(engine: engine)
            .foregroundStyle(fg)
            .frame(width: size * 0.64, height: size * 0.64)
            .frame(width: size, height: size)
            .background(bg, in: .rect(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityLabel(engine.title)
    }

    private var colors: (Color, Color) {
        let dark = scheme == .dark
        switch engine {
        case .claude: return (dark ? Color(hex: 0xE8916F) : Color(hex: 0xB5532F), Color(hex: dark ? 0xE8916F : 0xD97757).opacity(dark ? 0.16 : 0.14))
        case .codex: return (dark ? Color(hex: 0x9D9BFF) : Color(hex: 0x4A5AE0), Color(hex: dark ? 0x9D9BFF : 0x5E5CE6).opacity(dark ? 0.16 : 0.12))
        case .opencode: return (.primary, Color.primary.opacity(dark ? 0.14 : 0.08))
        case .antigravity: return (Color(hex: 0x4285F4), Color.primary.opacity(dark ? 0.14 : 0.08))   // 四色标志放在中性底上
        }
    }
}

/// 字形（与网页 #g-claude / #g-codex / #g-opencode / #g-antigravity 同一组路径，24×24 坐标）
struct AgentsEngineGlyph: View {
    let engine: Agents.Engine
    var body: some View {
        Canvas { ctx, sz in
            let k = min(sz.width, sz.height) / 24
            let t = CGAffineTransform(scaleX: k, y: k)
            let w = 2.2 * k
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            switch engine {
            case .claude:
                let pts: [(CGFloat, CGFloat)] = [(12, 2.5), (13.6, 8.7), (19.1, 5.4), (15.8, 10.9), (22, 12.5), (15.8, 14.1), (19.1, 19.6), (13.6, 16.3),
                                                 (12, 22.5), (10.4, 16.3), (4.9, 19.6), (8.2, 14.1), (2, 12.5), (8.2, 10.9), (4.9, 5.4), (10.4, 8.7)]
                var p = Path(); p.move(to: pt(pts[0].0, pts[0].1)); pts.dropFirst().forEach { p.addLine(to: pt($0.0, $0.1)) }; p.closeSubpath()
                ctx.fill(p.applying(t), with: .foreground)
            case .codex:
                var p = Path(CGRect(x: 4, y: 5, width: 16, height: 14))
                p.move(to: pt(8, 10)); p.addLine(to: pt(11, 12.2)); p.addLine(to: pt(8, 14.4))
                p.move(to: pt(13, 15)); p.addLine(to: pt(17, 15))
                ctx.stroke(p.applying(t), with: .foreground, style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
            case .opencode:
                var p = Path(roundedRect: CGRect(x: 4.5, y: 3.5, width: 15, height: 17), cornerRadius: 2.5)
                p.move(to: pt(9, 3.5)); p.addLine(to: pt(9, 20.5))
                ctx.stroke(p.applying(t), with: .foreground, style: StrokeStyle(lineWidth: w))
            case .antigravity:
                AgentsEngineGlyph.drawAntigravity(&ctx, size: sz)
            }
        }
        .accessibilityHidden(true)
    }
}

extension AgentsEngineGlyph {
    /// 官方 Antigravity 标志（antigravity.google/favicon.svg）重画：拱形轮廓 + 裁在里面的谷歌四色模糊色块
    /// （上黄、右红、左绿、下蓝），坐标就是官方 SVG 的坐标，取景框 (11.9, 13.2, 88×88)
    static func drawAntigravity(_ ctx: inout GraphicsContext, size sz: CGSize) {
        let k = min(sz.width, sz.height) / 88
        let base = CGAffineTransform(translationX: -11.9, y: -13.2).concatenating(CGAffineTransform(scaleX: k, y: k))
        func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        var arch = Path()
        arch.move(to: P(89.6992, 93.695))
        arch.addCurve(to: P(94.9492, 88.445), control1: P(94.3659, 97.195), control2: P(101.366, 94.8617))
        arch.addCurve(to: P(55.8659, 18.445), control1: P(75.6992, 69.7783), control2: P(79.7825, 18.445))
        arch.addCurve(to: P(16.7825, 88.445), control1: P(31.9492, 18.445), control2: P(36.0325, 69.7783))
        arch.addCurve(to: P(22.0325, 93.695), control1: P(9.78251, 95.445), control2: P(17.3658, 97.195))
        arch.addCurve(to: P(55.8659, 59.8617), control1: P(40.1159, 81.445), control2: P(38.9492, 59.8617))
        arch.addCurve(to: P(89.6992, 93.695), control1: P(72.7825, 59.8617), control2: P(71.6159, 81.445))
        arch.closeSubpath()
        let shape = arch.applying(base)
        // (中心 x, y, 半径 rx, ry, 旋转角, 模糊, 颜色)，按官方的叠放顺序
        let blobs: [(CGFloat, CGFloat, CGFloat, CGFloat, Double, CGFloat, UInt32)] = [
            (37, 4, 22.8, 26.8, 96.5, 3.9, 0xFFE432),
            (96.5, 35.1, 29.5, 30.1, 76.9, 18.8, 0xFC413D),
            (9.0, 41.7, 30.8, 39.9, 74.1, 16, 0x00B95C),
            (11.2, 42.9, 30.2, 33.3, 45.6, 16, 0x00B95C),
            (75.8, 104.8, 29.0, 27.9, 76.9, 15.2, 0x3186FF),
            (55.2, 1.0, 33.6, 35.4, 114.2, 13.8, 0xFBBC04),
            (52, 100, 48, 38, -20, 12.3, 0x3186FF),
            (94.2, 58.9, 21, 11.5, 40.6, 11, 0x749BFF),
            (92.6, 23.8, 44.2, 27.5, 34.1, 9.3, 0xFC413D),
            (23.5, 29.6, 23.7, 13.8, 112.5, 11.5, 0xFFEE48),
        ]
        ctx.drawLayer { layer in
            layer.clip(to: shape)
            layer.fill(shape, with: .color(Color(hex: 0x3186FF)))
            for b in blobs {
                layer.drawLayer { l in
                    l.addFilter(.blur(radius: b.5 * k))
                    let e = Path(ellipseIn: CGRect(x: -b.2, y: -b.3, width: b.2 * 2, height: b.3 * 2))
                        .applying(CGAffineTransform(rotationAngle: b.4 * .pi / 180))
                        .applying(CGAffineTransform(translationX: b.0, y: b.1))
                        .applying(base)
                    l.fill(e, with: .color(Color(hex: b.6)))
                }
            }
        }
    }
}

/// 工具栏里的助手切换（和网页一样）：每一项是图标，只有选中的那一项展开名字；滑块和名字的展开都有动画。
/// 本机才有的助手（opencode）在远程机器上变灰。⌥⌘1–⌥⌘4 和菜单命令不变。
struct AgentsEngineSwitcher: View {
    let current: Agents.Engine
    let target: String
    let select: (Agents.Engine) -> Void

    var body: some View {
        GlassSwitcher(items: Agents.Engine.allCases.map { e in
            let ok = e.available(on: target)
            return GlassSwitchItem(id: e, title: e.title, enabled: ok,
                                   help: ok ? e.title : "\(e.title) — \(String(localized: "this Spark only"))",
                                   icon: AnyView(AgentsEngineIcon(engine: e, size: 24)))
        }, selected: current, select: select)
    }
}

/// 一行一个对话：标题 · 时间（在 Spark 里活着时加状态点）
struct AgentsChatRow: View {
    static let dotSlot: CGFloat = 8
    let chat: Agents.Chat
    /// 行首显示助手图标（共享项目 / 有合并结果的项目；同一话题的几个助手叠在一起）
    var icons = false
    @State private var store = AgentsStore.shared

    var body: some View {
        let status = chat.sid.flatMap { store.convs[$0]?.s.status } ?? chat.status ?? ""
        let title = chat.sid.flatMap { store.convs[$0]?.s.title.nonEmpty } ?? chat.displayTitle
        HStack(spacing: 6) {
            if icons { AgentsEngineStack(engines: Agents.engineList(chat), size: 15) }
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Text(AgentsFmt.agoShort(chat.mtime)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            // 状态点永远占一格（没有点也留位置），所有时间、项目的数字都对齐在同一条右边线上
            ZStack {
                if chat.active {
                    StatusDot(state: Agents.dotState(status))
                        .accessibilityLabel(Agents.statusTitle(status))
                }
            }
            .frame(width: Self.dotSlot)
        }
        .contentShape(.rect)
        .help([title, [AgentsFmt.tilde(chat.cwd, home: store.home), AgentsFmt.ago(chat.mtime), chat.active ? Agents.statusTitle(status) : ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")].joined(separator: "\n"))
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 新对话（空状态：居中的标题，上面机器 / 项目，下面输入框和最近的项目）

struct AgentsNewChatView: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        @Bindable var store = store
        let e = store.engine
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            VStack(spacing: 22) {
                // 和网页同一句标题（不随引擎变字体），下面一行副标题
                VStack(spacing: 12) {
                    Text("What should we work on?")
                        .font(.system(size: 40, weight: .bold))
                        .tracking(-0.8)
                    Text("Claude Code, Codex, opencode and Antigravity, on this Spark or your servers.")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                VStack(spacing: 12) {
                    contextRow
                    signInNotice
                    AgentsComposer()
                    recentRow
                }
                .frame(maxWidth: 820)
            }
            .padding(.horizontal, 40)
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
            .background(.orange.opacity(0.08), in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.orange.opacity(0.25), lineWidth: 0.5))
        }
    }

    /// 输入框上方："在哪"——机器和项目（玻璃胶囊，和网页的药丸按钮一样）
    private var contextRow: some View {
        @Bindable var store = store
        return GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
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
                .menuStyle(.button)
                .buttonStyle(.glass)
                .fixedSize()
                .help("Machine")

                Button { store.pickingFolder = true } label: {
                    HStack(spacing: 5) {
                        Label(store.folderName(store.draft.cwd), systemImage: store.draft.cwd.isEmpty ? "tray" : "folder")
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.glass)
                .help(store.draft.cwd.isEmpty ? String(localized: "No project (Unfiled): the chat gets its own new folder in ~/.spark/chats") : store.draft.cwd)
                .popover(isPresented: $store.pickingFolder, arrowEdge: .bottom) {
                    AgentsFolderPicker(target: store.target) { p in
                        store.draft.cwd = p
                        store.pickingFolder = false
                        store.focusToken += 1
                    } onCancel: { store.pickingFolder = false }
                }
            }
        }
    }

    /// 输入框下方：最近的项目（点一下就选这个文件夹）
    @ViewBuilder private var recentRow: some View {
        let ps = store.sidebar?.recentProjects ?? []
        if !ps.isEmpty {
            let cur = store.draft.cwd
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ps) { p in
                        let on = store.draftPath(p.path) == cur || p.path == cur
                        Button { store.draft.cwd = store.draftPath(p.path); store.focusToken += 1 } label: {
                            Label(p.name, systemImage: "folder")
                                .font(.callout)
                                .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .help(AgentsFmt.tilde(p.path, home: store.home))
                    }
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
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
                AgentsAbove(conv: conv)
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
        // LazyVStack：只排版看得见的块。实测一个 3 万事件的长对话：打开时主线程卡顿 ~270ms → ~55ms，
        // 流式输出时每批事件 35–75ms → 2–15ms（VStack 每次都要重新排版窗口里全部 60 个块）
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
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
            .background(.fill.quinary, in: .rect(cornerRadius: Radius.inner))
        } else if conv.isBusy && !conv.hasLive {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                AgentsShimmerText(text: String(localized: conv.sysStatus == "compacting" ? "Compacting context…" : "Working…"))
            }
        }
    }
}

/// 侧栏右边缘：拖动调整宽度（看不见的把手，侧栏本身是浮着的面板）
struct AgentsColumnDivider: View {
    @Binding var width: Double
    @State private var start: Double?

    var body: some View {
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
            .accessibilityHidden(true)
    }
}

/// 顶栏图标按钮：细线（regular 字重）、次要颜色，和网页的 .top .ibtn 一致
struct AgentsTopIcon: ViewModifier {
    func body(content: Content) -> some View {
        content.fontWeight(.regular).foregroundStyle(.secondary)
    }
}
