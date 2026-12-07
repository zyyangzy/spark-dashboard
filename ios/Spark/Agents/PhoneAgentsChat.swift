import SwiftUI
import PhotosUI

// MARK: - 对话页
//
// 消息块直接用 Mac 版的 AgentsBlockView（和网页同一套：用户气泡、Markdown、工具调用、权限确认、提问）。
// 手机上的取舍：两边留白更窄；计划 / 改动条和旁问卡片照常在输入框上方；会话信息、改动、导出等放进工具栏菜单。

struct PhoneAgentsChat: View {
    let conv: Agents.Conversation
    @Environment(\.horizontalSizeClass) private var size
    @State private var store = AgentsStore.shared
    @State private var shownFrom: Int?
    @State private var atBottom = true
    @State private var pos = ScrollPosition(edge: .bottom)
    @State private var settled = false

    private let window = 40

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
                AgentsAsideCard(conv: conv)
                AgentsJobsBar(conv: conv)
                AgentsWorkPanel(conv: conv)
                PhoneAgentsComposer()
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, size == .regular ? 20 : 10)
            .padding(.bottom, 8)
            .padding(.top, 4)
            .frame(maxWidth: .infinity)
        }
        .pageBackground()
        .navigationTitle(conv.s.title.isEmpty ? String(localized: "New Chat") : conv.s.title)
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: Binding(get: { store.showInfo }, set: { store.showInfo = $0 })) {
            NavigationStack {
                ScrollView { AgentsInfoPopover(conv: conv).padding(.horizontal, 4) }
                    .navigationTitle("Session Info")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { store.showInfo = false } } }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: conv.catchTo) { shownFrom = nil }
    }

    private var subtitle: String {
        [conv.s.engine.title, Agents.targetName(conv.s.target), store.folderName(conv.info.cwd ?? conv.s.cwd)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if conv.s.isBusy {
                Button("Stop", systemImage: "stop.circle") { Task { await store.interrupt() } }
            } else if ["disconnected", "error"].contains(conv.s.status) {
                Button("Reconnect", systemImage: "arrow.clockwise") { Task { await store.revive(conv) } }
            }
        }
        ToolbarItemGroup(placement: .secondaryAction) {
            Button("Files", systemImage: "folder") { AgentsFiles.shared.show = true }
            Button("Session Info", systemImage: "info.circle") { store.showInfo = true }
            Button("Changes", systemImage: "doc.badge.plus") { store.sheet = .review }
            Button("Rename…", systemImage: "pencil") { store.renameCurrent() }
            Button("Track a Job…", systemImage: "chart.bar.xaxis") { AgentsJobs.shared.askTrack(conv) }
            if let c = store.convChat, c.hid != nil {
                Button("Split…", systemImage: "rectangle.split.2x1") { store.openSplit(c) }
                if Agents.canMove(c) {
                    Menu("Move To", systemImage: "folder") {
                        let cur = store.groupKey(c)
                        ForEach(store.sidebar?.projects.filter { $0.path != cur } ?? []) { p in
                            Button(p.name) { Task { await store.moveChat(c, to: p.path, undo: nil) } }
                        }
                        if cur != Agents.unfiledKey { Button("Unfiled") { Task { await store.moveChat(c, to: "", undo: nil) } } }
                        Divider()
                        Button("Other Folder…") { AgentsProjects.shared.moveOther = c }
                    }
                }
            }
            if conv.s.nativeID != nil {
                Button("Fork", systemImage: "arrow.triangle.branch") { Task { await store.forkChat(conv) } }
            }
            Button("Copy Last Reply", systemImage: "doc.on.doc") { Task { _ = await store.runCommand("/copy") } }
            Button("Export as Markdown", systemImage: "square.and.arrow.up") { store.exportMarkdown(conv) }
            Button(AgentsNotifier.shared.enabled ? "Turn Off Notifications" : "Notify When Agents Finish",
                   systemImage: AgentsNotifier.shared.enabled ? "bell.slash" : "bell") { Task { await AgentsNotifier.shared.toggle() } }
            Button("Close Conversation", systemImage: "xmark.circle") {
                let id = conv.s.id
                PhoneAgentsUI.shared.showDetail = false
                Task { await store.close(id) }
            }
        }
    }

    private var scroll: some View {
        let blocks = conv.blocks
        let from = min(shownFrom ?? max(0, blocks.count - window), blocks.count)
        let first = conv.firstPending
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if from > 0 {
                    Button("Show \(from) Earlier Items") { shownFrom = max(0, from - window) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                }
                ForEach(blocks[from...]) { b in
                    AgentsBlockView(block: b, conv: conv, isFirstPending: b === first)
                }
                AgentsOutboxView(conv: conv)
                AgentsStatusRow(conv: conv)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, size == .regular ? 24 : 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .onAppear { if shownFrom == nil { shownFrom = max(0, blocks.count - window) } }
        }
        .scrollPosition($pos)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.immediately)   // 一滑就收；跟手收要一直拖到键盘上，很难触发
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 80
        } action: { _, v in atBottom = v }
        .onChange(of: conv.version) { if atBottom { pos.scrollTo(edge: .bottom) } }
        .task(id: conv.loadedOnce) {   // 打开时等历史排好版，停到最新一条（每次打开只做一次，不打断往上翻）
            guard conv.loadedOnce, !settled else { return }
            settled = true
            for ms in [50, 300] { try? await Task.sleep(for: .milliseconds(ms)); pos.scrollTo(edge: .bottom) }
        }
        .onChange(of: conv.outbox.count) { old, new in if new > old { pos.scrollTo(edge: .bottom) } }   // 刚发了一条：滚到底，看得到它
    }
}

// MARK: - 新对话

struct PhoneAgentsNewChat: View {
    @Environment(\.horizontalSizeClass) private var size
    @State private var store = AgentsStore.shared

    var body: some View {
        @Bindable var store = store
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 8) {
                    AgentsEngineIcon(engine: store.engine, size: 44)
                        .padding(.bottom, 4)
                    Text("What should we work on?")
                        .font(.system(size: size == .regular ? 34 : 28, weight: .bold))
                        .tracking(-0.5)
                    Text("\(store.engine.title) on \(Agents.targetName(store.target))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.top, size == .regular ? 60 : 28)
                contextRow
                signInNotice
                recentProjects
            }
            .frame(maxWidth: 640)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.immediately)   // 一滑就收；跟手收要一直拖到键盘上，很难触发
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                AgentsAsideCard(conv: nil)
                PhoneAgentsComposer()
            }
                .frame(maxWidth: 760)
                .padding(.horizontal, size == .regular ? 20 : 10)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
        }
        .pageBackground()
        .navigationTitle("New Chat")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $store.pickingFolder) {
            NavigationStack {
                AgentsFolderPicker(target: store.target) { p in
                    store.draft.cwd = p
                    store.pickingFolder = false
                } onCancel: { store.pickingFolder = false }
                .navigationTitle("Choose Folder")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// 机器和项目（玻璃胶囊，和 Mac / 网页一样）
    private var contextRow: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Machine", selection: Binding(get: { store.target }, set: { store.setTarget($0) })) {
                        ForEach(store.targets) { t in
                            Label { Text(Agents.targetName(t.id)); Text(t.detail) } icon: {
                                Image(systemName: t.id == "local" ? "laptopcomputer" : "server.rack")
                            }
                            .tag(t.id)
                        }
                    }
                } label: {
                    Label(Agents.targetName(store.target), systemImage: store.target == "local" ? "laptopcomputer" : "server.rack")
                        .lineLimit(1)
                }
                .buttonStyle(.glass)

                Button { store.pickingFolder = true } label: {
                    HStack(spacing: 5) {
                        Label(store.folderName(store.draft.cwd), systemImage: store.draft.cwd.isEmpty ? "tray" : "folder")
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.glass)
            }
        }
    }

    @ViewBuilder private var signInNotice: some View {
        let e = store.engine
        if e.hasAccounts, let a = store.activeAccount(e, store.target), !a.loggedIn {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                Text("\(e.title) isn't signed in on \(Agents.targetName(store.target)).")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Sign In…") { store.sheet = .signIn(Agents.SignInRequest(engine: e, target: store.target, account: a.isDefault ? nil : a.id)) }
            }
            .font(.subheadline)
            .padding(12)
            .background(.orange.opacity(0.08), in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.orange.opacity(0.25), lineWidth: 0.5))
        }
    }

    /// 最近的项目：点一下就选这个文件夹（手机上竖排成列表，比一排横向胶囊好点）
    @ViewBuilder private var recentProjects: some View {
        let ps = store.sidebar?.recentProjects ?? []
        if !ps.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent Projects")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 6)
                ForEach(Array(ps.enumerated()), id: \.element.id) { i, p in
                    let on = store.draftPath(p.path) == store.draft.cwd || p.path == store.draft.cwd
                    if i > 0 { Divider().padding(.leading, 48) }
                    Button {
                        store.draft.cwd = on ? "" : store.draftPath(p.path)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").foregroundStyle(.tint).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).foregroundStyle(.primary).lineLimit(1)
                                Text(AgentsFmt.tilde(p.path, home: store.home)).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            if on { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.bottom, 4)
            .glassPane(radius: 22)
        }
    }
}

// MARK: - 输入框（浮在内容上的功能层：Liquid Glass）

struct PhoneAgentsComposer: View {
    @State private var store = AgentsStore.shared
    @FocusState private var focused: Bool
    @State private var confirmMode: Agents.Mode?
    @State private var cmdDismissed: String?
    @State private var photo: PhotosPickerItem?
    @State private var choosingPhoto = false

    var body: some View {
        @Bindable var store = store
        let _ = store.conv?.version
        let cmds = commandItems
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                if let c = store.conv { AgentsQueueBox(conv: c) }
                if !cmds.isEmpty {
                    AgentsCommandPopup(items: cmds, selected: -1) { i in pick(cmds, i) }
                }
                box
            }
        }
        .confirmationDialog("This mode lets the agent run any command without asking. Continue?",
                            isPresented: Binding(get: { confirmMode != nil }, set: { if !$0 { confirmMode = nil } }),
                            titleVisibility: .visible, presenting: confirmMode) { m in
            Button("Use \(m.title)", role: .destructive) { store.setMode(m.id) }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(isPresented: $store.showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            guard case .success(let urls) = r else { return }
            // 文件 App 给的是安全作用域 URL：先拷到临时目录再上传
            let local = urls.compactMap { u -> URL? in
                let ok = u.startAccessingSecurityScopedResource()
                defer { if ok { u.stopAccessingSecurityScopedResource() } }
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(u.lastPathComponent)
                try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                return (try? FileManager.default.copyItem(at: u, to: dst)) != nil ? dst : nil
            }
            store.addFiles(local)
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) {
            guard let item = photo else { return }
            photo = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    store.addImageData(data, ext: ext)
                }
            }
        }
        .onChange(of: store.focusToken) { focused = true }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let c = store.conv { AgentsResumedChip(conv: c) }
            if !store.attachments.isEmpty { attachmentsRow }
            HStack(alignment: .top, spacing: 4) {
                TextField(placeholder, text: Binding(get: { store.input }, set: { store.input = $0 }), axis: .vertical)
                    .lineLimit(1...8)
                    .focused($focused)
                    .padding(.leading, 6)
                    .padding(.top, 4)
                if focused { PhoneHideKeyboardButton { focused = false } }
            }
            HStack(spacing: 2) {
                plusMenu
                modeMenu
                modelMenu
                AgentsWorktreePill(compact: true)
                if let c = store.conv { AgentsFastPill(conv: c, compact: true) }
                Spacer(minLength: 4)
                contextRing
                queueButton
                sendButton
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        // 在输入框上往下一划也收键盘（文字很长时往下划是滚动文字，不收）
        .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { g in
            if focused, store.input.count < 160, g.translation.height > 24, g.translation.height > abs(g.translation.width) * 1.5 { focused = false }
        })
    }

    private var placeholder: String {
        store.conv?.s.status == "running" ? String(localized: "Send adds it to this turn now · or queue it") : String(localized: "Ask anything, or describe a task…")
    }

    // MARK: 发送 / 停止（唯一的着色主操作）

    private var sendButton: some View {
        let empty = store.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.attachments.isEmpty
        let stop = store.isRunning && empty
        return Button {
            if stop { Task { await store.interrupt() } } else { Task { await store.send() } }
        } label: {
            Image(systemName: stop ? "stop.fill" : "arrow.up")
                .font(.system(size: stop ? 13 : 17, weight: .semibold))
                .foregroundStyle(stop ? AnyShapeStyle(.background) : AnyShapeStyle(.white))
                .frame(width: 36, height: 36)
                .background(Circle().fill(stop ? Color.primary : Color.accentColor).opacity(empty && !stop ? 0.4 : 1))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .disabled(empty && !stop)
        .accessibilityLabel(stop ? "Stop" : "Send")
        .sensoryFeedback(.impact(weight: .light), trigger: store.conv?.s.id)
    }

    /// 运行中有内容：排到这一轮结束后再发（发送键是插进这一轮）
    @ViewBuilder private var queueButton: some View {
        let empty = store.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.attachments.isEmpty
        if store.conv?.s.status == "running" && !empty {
            Button { Task { await store.send(queue: true) } } label: {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Queue for after this turn")
        }
    }

    // MARK: 附件 / 模式 / 模型

    private var plusMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo") { choosingPhoto = true }
            Button("Attach Files…", systemImage: "paperclip") { store.importImages = false; store.showFileImporter = true }
            if store.conv == nil {
                Divider()
                Button("Choose Folder…", systemImage: "folder") { store.pickingFolder = true }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(.rect)
        }
        .tint(.secondary)
        .accessibilityLabel("Add")
    }

    private var modeMenu: some View {
        let cur = store.curModeInfo
        let modes = store.curModes
        return Menu {
            Picker("Permissions", selection: Binding(get: { cur.id }, set: { id in
                let m = Agents.mode(store.curEngine, id, in: modes)
                if m.danger { confirmMode = m } else { store.setMode(id) }
            })) {
                ForEach(modes) { m in
                    AgentsMenuRow(title: m.title, subtitle: m.detail, symbol: m.symbol).tag(m.id)
                }
            }
        } label: {
            // 外屏上只放图标（模式名在菜单里看），危险模式橙色
            Image(systemName: cur.danger ? "lock.open" : "lock")
                .font(.system(size: 15))
                .foregroundStyle(cur.danger ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(width: 36, height: 36)
                .contentShape(.rect)
        }
        .tint(cur.danger ? .orange : .secondary)
        .accessibilityLabel("Permissions: \(cur.title)")
    }

    private var modelMenu: some View {
        let list = store.curModels
        let cur = store.curModelInfo
        let name = cur?.name ?? (store.curModel.isEmpty ? String(localized: "Default Model") : store.curModel)
        let efforts = store.curEfforts
        let effort = store.curEffort
        return Menu {
            if list.isEmpty {
                Button("Default Model") { store.setModel("") }
            } else {
                Picker("Model", selection: Binding(get: { cur?.id ?? store.curModel }, set: { store.setModel($0) })) {
                    ForEach(list) { m in
                        AgentsMenuRow(title: m.name, subtitle: m.detail ?? "").tag(m.id)
                    }
                }
            }
            if !efforts.isEmpty {
                Picker("Effort", selection: Binding(get: { effort }, set: { store.setEffort($0) })) {
                    if store.curEngine != .antigravity {
                        AgentsMenuRow(title: "Default", subtitle: Agents.effortDetail("")).tag("")
                    }
                    ForEach(efforts, id: \.self) { e in
                        AgentsMenuRow(title: store.effortTitle(e), subtitle: Agents.effortDetail(e)).tag(e)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            Button("Refresh Models", systemImage: "arrow.clockwise") { Task { await store.loadModels(store.curTarget, store.curEngine, force: true) } }
        } label: {
            HStack(spacing: 4) {
                Text(name).lineLimit(1)
                if !effort.isEmpty && !name.localizedCaseInsensitiveContains(store.effortTitle(effort)) {
                    Text(store.effortTitle(effort)).foregroundStyle(.secondary).lineLimit(1)
                }
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .font(.subheadline)
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 6)
            .frame(height: 36)
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityLabel("Model: \(name)")
        .task(id: "\(store.curTarget)|\(store.curEngine.rawValue)") { await store.loadModels(store.curTarget, store.curEngine) }
    }

    @ViewBuilder private var contextRing: some View {
        if let c = store.conv, let ctx = c.contextUse, ctx.max > 0 {
            let f = ctx.used / ctx.max
            AgentsRing(fraction: f, tint: f > 0.8 ? .orange : .secondary, size: 16, line: 2.2)
                .padding(.horizontal, 6)
                .accessibilityLabel("Context \(Int((f * 100).rounded())) percent used")
        }
    }

    private var attachmentsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.attachments) { a in
                    HStack(spacing: 6) {
                        if let img = a.thumb {
                            Image(platformImage: img).resizable().scaledToFill().frame(width: 24, height: 24).clipShape(.rect(cornerRadius: 5))
                        } else {
                            Image(systemName: "doc").foregroundStyle(.secondary)
                        }
                        Text(a.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
                        if a.err != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            if a.source != nil { Button("Retry") { store.retryUpload(a.id) }.font(.caption.weight(.semibold)) }
                        } else if a.path == nil {
                            ProgressView().controlSize(.mini)
                        }
                        Button { store.unattach(a.id) } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(a.name)")
                    }
                    .font(.caption)
                    .padding(.leading, 8)
                    .padding(.vertical, 2)
                    .background(a.err != nil ? AnyShapeStyle(Color.red.opacity(0.12)) : AnyShapeStyle(.fill.tertiary), in: .capsule)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    // MARK: 斜杠命令（输入 / 时在输入框上方列出；点一下就填入 / 运行）

    private var commandItems: [Agents.SlashCommand] {
        store.popupItems(dismissed: cmdDismissed)
    }

    private func pick(_ items: [Agents.SlashCommand], _ i: Int) {
        guard items.indices.contains(i) else { return }
        let x = items[i]
        if x.tag == "none" { return }
        if x.tag == "@" { store.pickMention(x.name); focused = true; return }
        if let c = x.chat { store.pickResume(c); focused = true; return }
        if x.name == "resume" { store.openResume(); focused = true; return }
        store.input = "/" + x.name + (x.arg.isEmpty ? "" : " ")
        if x.arg.isEmpty { Task { await store.send() } } else { focused = true }
    }
}

/// 收起键盘（键盘开着时在输入框右上角）
struct PhoneHideKeyboardButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "keyboard.chevron.compact.down")
                .font(.system(size: 17))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 36)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Hide Keyboard")
    }
}
