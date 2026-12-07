import SwiftUI

// MARK: - Agents（对话）
//
// 数据层和消息块和 Mac 版共用（AgentsStore / AgentsBlockView / AgentsMarkdown …），这里只是手机的布局：
// • 外屏（compact）：对话列表是根页面，点一个对话 / New Chat 推入对话页；输入框在底部（单手够得着）。
// • 内屏（regular）：NavigationSplitView —— 左边列表、右边对话，和 Mac / 网页的结构一样（多一层层级）。
// • 助手切换（Claude / Codex / opencode / Antigravity）和 Mac 一样是玻璃切换条，放在列表顶部；
//   机器、归档、账户、用量放在工具栏的 More 菜单里（系统溢出菜单），不占列表空间。

/// 手机上的页面状态（不放进共享的 AgentsStore）
@MainActor @Observable
final class PhoneAgentsUI {
    static let shared = PhoneAgentsUI()
    /// 外屏：对话页是否推入
    var showDetail = false
    /// 正在从历史恢复的对话（服务器还没返回会话）：对话页先显示"正在打开"
    var opening: String?
    var showArchive = false
}

struct PhoneAgents: View {
    @Environment(\.horizontalSizeClass) private var size
    @State private var store = AgentsStore.shared
    @State private var ui = PhoneAgentsUI.shared
    @State private var export = AgentsExport.shared
    @State private var jobs = AgentsJobs.shared
    @State private var files = AgentsFiles.shared
    @State private var qq = AgentsQuickQuestion.shared
    @State private var renameText = ""

    var body: some View {
        @Bindable var store = store
        @Bindable var ui = ui
        @Bindable var export = export
        @Bindable var jobs = jobs
        @Bindable var files = files
        Group {
            if size == .regular {
                NavigationSplitView {
                    PhoneAgentsList()
                } detail: {
                    NavigationStack { PhoneAgentsDetail() }
                }
            } else {
                NavigationStack {
                    PhoneAgentsList()
                        .navigationDestination(isPresented: $ui.showDetail) { PhoneAgentsDetail() }
                }
            }
        }
        .task { await store.start() }
        .task { await jobs.run() }
        // 项目：New Project、Split & Merge、报告、Move To › Other Folder（和 Mac 共用）
        .modifier(AgentsProjectsSheets())
        .sheet(isPresented: $jobs.showPopover) {
            NavigationStack {
                ScrollView { AgentsJobsPopover(embedded: true) }
                    .navigationTitle("Jobs")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { jobs.showPopover = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $files.show) {
            NavigationStack {
                AgentsFilesView()
                    .navigationTitle("Files")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { files.show = false } } }
            }
            .toastOverlay()
        }
        .sheet(item: $jobs.sheet) { s in AgentsJobSheet(sheet: s) }
        .sheet(isPresented: Binding(get: { qq.project != nil }, set: { if !$0 { qq.close() } })) { PhoneQuickQuestionSheet() }
        .confirmationDialog(jobs.removing.map { ["running", "stalled", "waiting"].contains($0.state) ? "Stop tracking “\($0.title)”?" : "Remove “\($0.title)”?" } ?? "",
                            isPresented: Binding(get: { jobs.removing != nil }, set: { if !$0 { jobs.removing = nil } }),
                            presenting: jobs.removing) { t in
            Button(["running", "stalled", "waiting"].contains(t.state) ? "Stop Tracking" : "Remove", role: .destructive) {
                Task { await jobs.remove(t) }
            }
        } message: { t in
            Text(t.isLive ? "The job itself keeps running; Spark only stops watching its progress." : "The job's log and output files are not touched.")
        }
        .sheet(item: $store.sheet) { sheet in
            switch sheet {
            case .usage: AgentsUsageSheet()
            case .accounts: AgentsAccountsSheet()
            case .signIn(let r): AgentsSignInSheet(request: r)
            case .review: NavigationStack { AgentsReviewSheet() }
            case .schedules: AgentsSchedulesSheet()
            }
        }
        .sheet(item: Binding(get: { export.url.map(ExportItem.init) }, set: { if $0 == nil { export.url = nil } })) { item in
            ShareLinkSheet(url: item.url)
        }
        .modifier(AgentsAccountDialogs(signingOut: $store.signingOut, removing: $store.removing))
        .modifier(AgentsLinks())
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
            Button("Delete", role: .destructive) { Task { await store.deleteChat(c) } }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            Text("Delete this conversation permanently?\n\n\(String(c.displayTitle.prefix(80)))")
        }
        .alert("Conversation is open somewhere else", isPresented: Binding(get: { store.lockPrompt != nil }, set: { if !$0 { store.lockPrompt = nil } }),
               presenting: store.lockPrompt) { lp in
            Button("Force Take Over", role: .destructive) { lp.onForce() }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This conversation is open in another Codex window. Force Take Over ends that process; the conversation history is kept.")
        }
        // 打开对话：服务器返回会话后结束"正在打开"
        .onChange(of: store.current) { if store.current != nil { ui.opening = nil } }
        // 手机上 showList 平时是 false；共享代码要求显示列表时退回列表
        .onAppear { store.showList = false }
        .onChange(of: store.showList) {
            guard store.showList else { return }
            store.showList = false
            if size != .regular { ui.showDetail = false }
        }
        // 调试（截图用）：-agentsOpen <会话 id> 打开一个已在运行的对话（只读：只订阅事件流）；-agentsNew YES 打开新对话页
        .task {
            let d = UserDefaults.standard
            // -agentsSheet schedules|review|scheduleNew：打开表单（截图用）
            if let sh = d.string(forKey: "agentsSheet") {
                try? await Task.sleep(for: .seconds(3))
                store.sheet = sh == "review" ? .review : .schedules
            }
            if d.string(forKey: "agentsOpen") != nil || d.bool(forKey: "agentsNew") {
                try? await Task.sleep(for: .seconds(1.5))
                if d.bool(forKey: "agentsNew") { store.newChat() }
                if size != .regular { ui.showDetail = true }
            }
        }
    }
}

private struct ExportItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// 导出的 Markdown：系统分享面板
private struct ShareLinkSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "doc.text").font(.system(size: 44)).foregroundStyle(.secondary)
                Text(url.lastPathComponent).font(.headline).multilineTextAlignment(.center)
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.glassProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", systemImage: "xmark") { dismiss() } } }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 对话列表

struct PhoneAgentsList: View {
    @Environment(\.horizontalSizeClass) private var size
    @State private var store = AgentsStore.shared
    @State private var ui = PhoneAgentsUI.shared
    private static let shownPerProject = 5
    private static let unfiledKey = "@unfiled"

    var body: some View {
        @Bindable var store = store
        @Bindable var ui = ui
        List {
            Section {
                AgentsEngineSwitcher(current: store.engine, target: store.target) { e in
                    withAnimation(.smooth(duration: 0.25)) { store.setEngine(e) }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowSeparator(.hidden)
                if store.targets.count > 1 { machineRow.listRowSeparator(.hidden) }
            }
            content
            if !query.isEmpty {
                Section {
                    AgentsMessageSearch(query: store.search) {
                        store.current = nil
                        ui.opening = "found"
                        if size != .regular { ui.showDetail = true }
                    } onFinished: {
                        if store.current == nil {
                            ui.opening = nil
                            if size != .regular && store.lockPrompt == nil { ui.showDetail = false }
                        }
                    }
                }
            }
            Section {
                Button { store.sheet = .schedules } label: {
                    HStack {
                        Label("Scheduled", systemImage: "clock")
                        Spacer()
                        let n = AgentsWorkspace.shared.schedules.filter(\.enabled).count
                        if n > 0 { Text("\(n)").foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                .foregroundStyle(.primary)
                .task(id: store.target) { await AgentsWorkspace.shared.loadSchedules(store.target) }
                Button { ui.showArchive = true } label: {
                    HStack {
                        Label("Archive", systemImage: "archivebox")
                        Spacer()
                        if let n = store.sidebar?.archived, n > 0 { Text("\(n)").foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .listStyle(.insetGrouped)
        .pageBackground()
        .navigationTitle("Agents")
        .navigationSubtitle(Agents.targetName(store.target))
        .searchable(text: $store.search, prompt: "Search Chats and Projects")
        .refreshable { await reload() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Chat", systemImage: "square.and.pencil") { newChat() }
            }
            ToolbarItem(placement: .primaryAction) { AgentsJobsToolbarButton() }
            ToolbarItemGroup(placement: .secondaryAction) {
                Button("New Project…", systemImage: "folder.badge.plus") { AgentsProjects.shared.newProject = true }
                Button("Accounts", systemImage: "person.crop.circle") { store.sheet = .accounts }
                if store.engine.hasAccounts {
                    Button("Usage", systemImage: "chart.bar") { store.sheet = .usage }
                }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
            }
        }
        .navigationDestination(isPresented: $ui.showArchive) {
            AgentsArchiveView()
                .pageBackground()
                .navigationTitle("Archive")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear { store.openArchive() }
                .onDisappear { store.showArchive = false }
        }
    }

    private func reload() async {
        async let a: Void = store.loadSessions()
        async let b: Void = store.loadSidebar(refresh: true)
        _ = await (a, b)
    }

    private func newChat() {
        store.newChat()
        ui.opening = nil
        if size != .regular { ui.showDetail = true }
    }

    // MARK: 机器

    private var machineRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.targets) { t in
                    let on = t.id == store.target
                    Button { store.setTarget(t.id) } label: {
                        HStack(spacing: 6) {
                            StatusDot(state: t.online == false ? .bad : t.online == true ? .ok : .off)
                            Text(Agents.targetName(t.id)).lineLimit(1)
                        }
                        .font(.subheadline.weight(on ? .semibold : .regular))
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(on ? AnyShapeStyle(.background) : AnyShapeStyle(.fill.tertiary), in: .capsule)
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.engine.available(on: t.id))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 4, trailing: 4))
    }

    // MARK: 项目 / 未分类

    private struct Group: Identifiable {
        let id: String
        let project: Agents.Project?
        let chats: [Agents.Chat]
        let all: [Agents.Chat]
    }

    private var query: String { store.search.trimmingCharacters(in: .whitespaces).lowercased() }

    private func groups(_ d: Agents.Sidebar) -> [Group] {
        let q = query
        var out: [Group] = []
        let raw: [(String, Agents.Project?, [Agents.Chat])] = d.projects.map { ($0.path, $0, $0.chats) } + (d.unfiled.isEmpty ? [] : [(Self.unfiledKey, nil, d.unfiled)])
        for (k, p, chats) in raw {
            if q.isEmpty {
                // 外屏上没有对话的项目不单独占一个分组（新对话页的"最近项目"里能选到）
                if p != nil && chats.isEmpty { continue }
                out.append(Group(id: k, project: p, chats: chats, all: chats)); continue
            }
            let name = p?.name ?? String(localized: "Unfiled")
            if name.lowercased().contains(q) || (p?.path.lowercased().contains(q) ?? false) {
                out.append(Group(id: k, project: p, chats: chats, all: chats))
            } else {
                let hit = chats.filter { $0.title.lowercased().contains(q) }
                if !hit.isEmpty { out.append(Group(id: k, project: p, chats: hit, all: chats)) }
            }
        }
        return out
    }

    @ViewBuilder private var content: some View {
        if let d = store.sidebar {
            let gs = groups(d)
            ForEach(gs) { g in
                Section {
                    let more = query.isEmpty && !store.showAll.contains(g.id) && g.chats.count > Self.shownPerProject + 1
                    ForEach(more ? Array(g.chats.prefix(Self.shownPerProject)) : g.chats) { c in
                        row(c, icons: g.project?.shared == true || g.all.contains(where: \.mergedFrom))
                    }
                    if more {
                        Button("Show \(g.chats.count - Self.shownPerProject) More") { withAnimation { _ = store.showAll.insert(g.id) } }
                            .font(.subheadline)
                    }
                } header: {
                    header(g)
                }
            }
            if gs.isEmpty {
                Section {
                    Text(query.isEmpty ? "No conversations yet." : "No chats match “\(store.search.trimmingCharacters(in: .whitespaces))”.")
                        .foregroundStyle(.secondary)
                }
            }
        } else if store.sideFailed.contains(store.sideKey()) {
            Section { Text("Can't load conversations.").foregroundStyle(.secondary) }
        } else {
            Section {
                HStack(spacing: 8) { ProgressView(); Text("Loading…").foregroundStyle(.secondary) }
            }
        }
    }

    private func header(_ g: Group) -> some View {
        HStack(spacing: 6) {
            Image(systemName: g.project == nil ? "tray" : "folder")
            Text(g.project?.name ?? String(localized: "Unfiled")).lineLimit(1).truncationMode(.middle)
            if g.project?.shared == true {
                Image(systemName: "person.2.fill").font(.caption2).accessibilityLabel("Shared across agents")
            }
            Spacer()
            if let p = g.project {
                Menu {
                    Button("New Chat Here", systemImage: "square.and.pencil") {
                        store.newChat(in: p)
                        ui.opening = nil
                        if size != .regular { ui.showDetail = true }
                    }
                    Button("Quick Question", systemImage: "questionmark.bubble") {
                        AgentsQuickQuestion.shared.ask(.init(path: p.path, name: p.name, target: store.target))
                    }
                    Button("Rename…", systemImage: "pencil") { store.renameProject(p) }
                    Button("Copy Path", systemImage: "doc.on.doc") { Clipboard.copy(p.path); Toasts.shared.show(String(localized: "Copied")) }
                    AgentsProjectMenuItems(project: p)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 24).contentShape(.rect)
                }
                .accessibilityLabel("Project Actions")
            }
        }
    }

    private func row(_ c: Agents.Chat, icons: Bool) -> some View {
        let on = size == .regular && c.sid != nil && (c.sid == store.current || c.members.contains { $0.sid == store.current })
        return Button { open(c) } label: {
            AgentsChatRow(chat: c, icons: icons)
        }
        .tint(.primary)
        .listRowBackground(on ? AnyView(Rectangle().fill(.fill.tertiary)) : nil)
        .accessibilityAddTraits(on ? .isSelected : [])
        .swipeActions(edge: .trailing) {
            if c.hid != nil && c.sid == nil {
                Button("Delete", systemImage: "trash", role: .destructive) { store.deleting = c }
            }
            if let sid = c.sid {
                Button("Close", systemImage: "xmark") { Task { await store.close(sid) } }
                    .tint(.gray)
            }
            if c.hid != nil && !c.active {
                Button("Archive", systemImage: "archivebox") { Task { await store.setArchived(c, true) } }
                    .tint(.indigo)
            }
        }
        .contextMenu {
            Button(c.sid != nil ? "Open" : "Resume Conversation", systemImage: "bubble.left") { open(c) }
            if c.hid != nil { Button("Rename…", systemImage: "pencil") { store.renameChat(c) } }
            AgentsChatMenuItems(chat: c)
            if c.hid != nil && !c.active { Button("Archive", systemImage: "archivebox") { Task { await store.setArchived(c, true) } } }
            if let sid = c.sid { Button("Close Conversation", systemImage: "xmark") { Task { await store.close(sid) } } }
            if c.hid != nil && c.sid == nil {
                Divider()
                Button("Delete…", systemImage: "trash", role: .destructive) { store.deleting = c }
            }
        }
    }

    private func open(_ c: Agents.Chat) {
        if let sid = c.sid, let s = store.sessions.first(where: { $0.id == sid }) {
            store.open(s)
            ui.opening = nil
            if size != .regular { ui.showDetail = true }
            return
        }
        guard c.hid != nil else { return }
        // 从历史恢复：先清掉当前对话（否则推入的页面会先闪一下上一个对话），等服务器返回
        store.current = nil
        ui.opening = c.id
        if size != .regular { ui.showDetail = true }
        Task {
            let ok = await store.resume(c)
            // 失败（报错已用 Toast 提示 / 被锁要确认）：不再转圈；外屏退回列表（已经打了字的留在新对话页，文字在输入框里）
            if !ok && store.current == nil && store.input.isEmpty {
                ui.opening = nil
                if size != .regular && store.lockPrompt == nil { ui.showDetail = false }
            }
        }
    }
}

// MARK: - 右边 / 推入的页面：对话、新对话或"正在打开"

struct PhoneAgentsDetail: View {
    @State private var store = AgentsStore.shared
    @State private var ui = PhoneAgentsUI.shared

    var body: some View {
        if let c = store.conv {
            PhoneAgentsChat(conv: c).id(ObjectIdentifier(c))
        } else if ui.opening != nil {
            VStack(spacing: 10) {
                ProgressView()
                Text("Opening conversation…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .pageBackground()
        } else {
            PhoneAgentsNewChat()
        }
    }
}
