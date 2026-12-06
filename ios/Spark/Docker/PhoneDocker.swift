import SwiftUI

// MARK: - Docker（手机）
//
// 外屏：一列（容器 / 镜像 / 卷），每行一个状态点 + 名字 + 一行灰字，右边一个主操作；点一行进详情，
//   详情里是全部操作和日志。长按 / 左滑也有常用操作。搜索用系统搜索栏（下拉出现，iPhone 上的习惯）。
// 内屏：系统分栏（NavigationSplitView）——左边列表、右边详情（HIG：内屏多显示一层层级；分栏会自动避开折痕）。

struct PhoneDocker: View {
    @State private var store = DockerStore.shared
    @State private var ui = DockerUI()
    @State private var selected: String?

    var body: some View {
        @Bindable var ui = ui
        NavigationSplitView {
            list
                .navigationTitle("Docker")
                .navigationSubtitle(subtitle)
                .searchable(text: $ui.search, prompt: searchPrompt)
                .toolbar { toolbar }
        } detail: {
            NavigationStack {
                if let id = selected, let c = store.containers.first(where: { $0.id == id }) {
                    PhoneContainerDetail(container: c, store: store, ui: ui)
                } else {
                    ContentUnavailableView("Select a Container", systemImage: "shippingbox", description: Text("Its status, ports, actions and logs show up here."))
                        .pageBackground()
                }
            }
        }
        .task(id: ui.tab) {
            while !Task.isCancelled {
                await store.load(ui.tab)
                try? await Task.sleep(for: .seconds(ui.tab == .containers ? 4 : 10))
            }
        }
        .task { await store.loadServers() }
        .sheet(item: $ui.logs) { c in NavigationStack { PhoneDockerLogs(container: c) } }
        .sheet(isPresented: $ui.showRun) { NavigationStack { DockerRunSheet(initialImage: ui.runImage) { ui.tab = .containers } } }
        .sheet(isPresented: $ui.showPull) { NavigationStack { DockerPullSheet() } }
        .confirmationDialog(ui.confirm?.title ?? "", isPresented: Binding(get: { ui.confirm != nil }, set: { if !$0 { ui.confirm = nil } }),
                            titleVisibility: .visible, presenting: ui.confirm) { c in
            Button(c.button, role: .destructive) { confirmed(c) }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            Text(c.message)
        }
    }

    // MARK: 列表

    private var list: some View {
        @Bindable var ui = ui
        return List(selection: $selected) {
            Section {
                HStack {
                    DockerTabSwitcher(tab: ui.tab) { t in withAnimation(.smooth(duration: 0.3)) { ui.tab = t } }
                    Spacer(minLength: 0)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            switch ui.tab {
            case .containers: containers
            case .images: images
            case .volumes: volumes
            }
            if ui.tab == .containers && !store.serversWithoutDocker.isEmpty {
                Section {} footer: {
                    Text("Remote Docker isn't available on \(store.serversWithoutDocker.formatted(.list(type: .and))). Use a vLLM or Ollama remote deployment instead.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .pageBackground()
        .refreshable { await store.load(ui.tab) }
        .overlay { empty }
    }

    @ViewBuilder private var empty: some View {
        let isEmpty: Bool = {
            switch ui.tab {
            case .containers: filteredContainers.isEmpty
            case .images: filteredImages.isEmpty
            case .volumes: filteredVolumes.isEmpty
            }
        }()
        if isEmpty { DockerEmptyState(store: store, tab: ui.tab, isEmpty: true, searching: !ui.search.isEmpty) }
    }

    private var filteredContainers: [DockerContainer] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        let l = q.isEmpty ? store.containers : store.containers.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.image.localizedCaseInsensitiveContains(q) }
        // 运行中的在前，其余按创建时间从新到旧
        return l.sorted { $0.isRunning != $1.isRunning ? $0.isRunning : $0.created > $1.created }
    }
    private var filteredImages: [DockerImage] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        return (q.isEmpty ? store.images : store.images.filter { $0.allTags.localizedCaseInsensitiveContains(q) }).sorted { $0.created > $1.created }
    }
    private var filteredVolumes: [DockerVolume] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        return (q.isEmpty ? store.volumes : store.volumes.filter { $0.name.localizedCaseInsensitiveContains(q) }).sorted { $0.name < $1.name }
    }

    @ViewBuilder private var containers: some View {
        let rows = filteredContainers
        let running = rows.filter(\.isRunning), stopped = rows.filter { !$0.isRunning }
        if !running.isEmpty {
            Section("Running") { ForEach(running) { containerRow($0) } }
        }
        if !stopped.isEmpty {
            Section("Stopped") { ForEach(stopped) { containerRow($0) } }
        }
    }

    private func containerRow(_ c: DockerContainer) -> some View {
        NavigationLink(value: c.id) {
            HStack(spacing: 12) {
                StatusDot(state: c.isRunning ? .ok : c.statusState == .bad ? .bad : .off)
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(c.status).font(.footnote).foregroundStyle(c.statusState == .bad ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                }
                Spacer(minLength: 6)
                if let p = c.ports.first {
                    Text(verbatim: ":\(p)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
        }
        .listRowBackground(Color.clear.background(.ultraThinMaterial.opacity(0.6)))
        .swipeActions(edge: .trailing) {
            Button("Remove", systemImage: "trash", role: .destructive) { ui.confirm = .removeContainers([c]) }
            Button("Logs", systemImage: "text.alignleft") { ui.logs = c }.tint(.indigo)
        }
        .swipeActions(edge: .leading) {
            if c.isRunning {
                Button("Stop", systemImage: "stop.fill") { ui.confirm = .stop([c]) }.tint(.orange)
                Button("Restart", systemImage: "arrow.clockwise") { store.containerAction("restart", [c]) }.tint(.blue)
            } else {
                Button("Start", systemImage: "play.fill") { store.containerAction("start", [c]) }.tint(.green)
            }
        }
        .contextMenu { DockerContainerMenu(items: [c], store: store, ui: ui) }
    }

    @ViewBuilder private var images: some View {
        Section {
            ForEach(filteredImages) { i in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(i.displayName).font(.body.weight(i.tags.isEmpty ? .regular : .semibold))
                                .foregroundStyle(i.tags.isEmpty ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                            if i.used { TagChip(text: String(localized: "In Use"), tint: .green) }
                        }
                        Text(Int64(i.size).formatted(.byteCount(style: .file)) + " · " + i.createdDate.formatted(.dateTime.year().month(.abbreviated).day()))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Button("Run", systemImage: "play.fill") { ui.run(image: i.displayName) }
                        .labelStyle(.iconOnly).buttonStyle(.pill).disabled(i.tags.isEmpty)
                }
                .padding(.vertical, 3)
                .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { ui.confirm = .removeImages([i]) } }
                .contextMenu {
                    Button("Run Container", systemImage: "play") { ui.run(image: i.displayName) }.disabled(i.tags.isEmpty)
                    Button("Copy Name", systemImage: "doc.on.doc") { DockerPasteboard.copy(i.displayName) }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { ui.confirm = .removeImages([i]) }
                }
            }
        } footer: {
            if let p = store.pull {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(p.image) — \(p.error ?? p.status)").lineLimit(2)
                    if let f = p.fraction, !p.done, p.error == nil { ProgressView(value: f) }
                }
                .padding(.top, 8)
            }
        }
    }

    @ViewBuilder private var volumes: some View {
        Section {
            ForEach(filteredVolumes) { v in
                VStack(alignment: .leading, spacing: 3) {
                    Text(v.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(v.mountText).font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .padding(.vertical, 3)
                .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { ui.confirm = .removeVolumes([v]) } }
                .contextMenu {
                    Button("Copy Name", systemImage: "doc.on.doc") { DockerPasteboard.copy(v.name) }
                    Button("Copy Location", systemImage: "folder") { DockerPasteboard.copy(v.mountText) }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { ui.confirm = .removeVolumes([v]) }
                }
            }
        }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        switch ui.tab {
        case .containers:
            ToolbarItem(placement: .primaryAction) {
                Button("Run Container", systemImage: "plus") { ui.run() }.buttonStyle(.glassProminent)
            }
        case .images:
            ToolbarItem(placement: .primaryAction) {
                Button("Pull Image", systemImage: "arrow.down") { ui.showPull = true }.buttonStyle(.glassProminent).disabled(store.pulling)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Remove Dangling Images", systemImage: "eraser") { ui.confirm = .prune }
            }
        case .volumes:
            ToolbarItem(placement: .secondaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.load(.volumes) } }
            }
        }
    }

    private var searchPrompt: String {
        switch ui.tab {
        case .containers: String(localized: "Search Containers")
        case .images: String(localized: "Search Images")
        case .volumes: String(localized: "Search Volumes")
        }
    }

    private var subtitle: String {
        switch ui.tab {
        case .containers:
            guard store.loaded.contains(.containers) else { return "" }
            return String(localized: "\(store.containers.filter(\.isRunning).count) running · \(store.containers.count) total")
        case .images:
            guard store.loaded.contains(.images) else { return "" }
            return String(localized: "\(store.images.count) images")
        case .volumes:
            guard store.loaded.contains(.volumes) else { return "" }
            return String(localized: "\(store.volumes.count) volumes")
        }
    }

    private func confirmed(_ c: DockerConfirm) {
        switch c {
        case .stop(let items): store.containerAction("stop", items)
        case .removeContainers(let items):
            store.containerAction("remove", items)
            if let s = selected, items.contains(where: { $0.id == s }) { selected = nil }
        case .removeImages(let items): store.removeImages(items)
        case .removeVolumes(let items): store.removeVolumes(items)
        case .prune: store.prune()
        }
    }
}

// MARK: - 容器详情

struct PhoneContainerDetail: View {
    let container: DockerContainer
    let store: DockerStore
    let ui: DockerUI
    @Environment(\.openURL) private var openURL

    var body: some View {
        let c = container
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        StatusDot(state: c.isRunning ? .ok : c.statusState == .bad ? .bad : .off, size: 10)
                        Text(c.status).font(.subheadline).foregroundStyle(c.statusState == .bad ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    }
                    KV(rows: [
                        ("Image", c.image),
                        ("ID", c.id),
                        ("Created", c.createdDate.formatted(date: .abbreviated, time: .shortened)),
                    ])
                    if !c.ports.isEmpty || DockerAPI.webURL(for: c) != nil {
                        HStack(spacing: 8) {
                            ForEach(c.ports, id: \.self) { p in
                                Button { DockerAPI.copyEndpoint(p) } label: { Label(":\(p)", systemImage: "doc.on.doc") }
                                    .buttonStyle(.pill)
                            }
                            if let u = DockerAPI.webURL(for: c) {
                                Button { openURL(u) } label: { Label("Open", systemImage: "arrow.up.right") }.buttonStyle(.pill)
                            }
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardBackground()

                // 操作：大按钮两两一行（手机上好按）
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        if c.isRunning {
                            action("Stop", "stop.fill", .orange) { ui.confirm = .stop([c]) }
                            action("Restart", "arrow.clockwise", .blue) { store.containerAction("restart", [c]) }
                        } else {
                            action("Start", "play.fill", .green) { store.containerAction("start", [c]) }
                            action("Logs", "text.alignleft", .indigo) { ui.logs = c }
                        }
                    }
                    GridRow {
                        if c.isRunning { action("Logs", "text.alignleft", .indigo) { ui.logs = c } }
                        action("Remove", "trash", .red) { ui.confirm = .removeContainers([c]) }
                        if !c.isRunning { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                    }
                }
            }
            .pageContent()
        }
        .pageBackground()
        .navigationTitle(c.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func action(_ title: LocalizedStringKey, _ symbol: String, _ tint: Color, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: symbol)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.glass)
        .tint(tint)
    }
}

// MARK: - 日志（手机版：全屏、等宽、可查找；行数 / 跟随在工具栏）

struct PhoneDockerLogs: View {
    let container: DockerContainer
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error: String?
    @AppStorage("dockerLogsTail") private var tail = 300
    @AppStorage("dockerLogsFollow") private var follow = true
    @State private var scrollToEnd = 0

    var body: some View {
        DockerLogTextView(text: text, follow: follow, scrollToEnd: scrollToEnd)
            .overlay {
                if let error {
                    ContentUnavailableView("Can't Load Logs", systemImage: "exclamationmark.triangle", description: Text(error))
                } else if text.isEmpty {
                    ProgressView()
                }
            }
            .navigationTitle(container.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", systemImage: "xmark") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Toggle(isOn: $follow) { Label("Follow", systemImage: "arrow.down.to.line") }
                    Menu {
                        Picker("Lines", selection: $tail) {
                            ForEach([100, 300, 1000, 5000], id: \.self) { Text("Last \($0) Lines").tag($0) }
                        }
                        Button("Copy All", systemImage: "doc.on.doc") { DockerPasteboard.copy(text) }
                    } label: {
                        Label("Options", systemImage: "line.3.horizontal.decrease")
                    }
                }
            }
            .task(id: tail) { await load(); scrollToEnd += 1 }
            .task(id: follow) {
                guard follow else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if Task.isCancelled { break }
                    await load()
                }
            }
    }

    private struct Logs: Decodable { var logs: String? }

    private func load() async {
        do {
            let id = container.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? container.id
            let r: Logs = try await SparkAPI.get("/api/docker/logs?id=\(id)&tail=\(tail)")
            let t = (r.logs ?? "").strippingANSI
            if t != text { text = t }
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
