import SwiftUI

/// Docker：容器 / 镜像 / 卷（对应网页版的 Docker 选项卡）。
/// 视图切换在页面顶部；每个列表是网页那样的行（行尾有常用操作），更多操作在右键菜单和菜单栏里。
struct DockerRootView: View {
    @Environment(AppState.self) private var app
    @State private var store = DockerStore.shared
    @State private var ui = DockerUI()
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var ui = ui
        // 和网页同一种版式：顶部一行（左边视图切换，右边主操作），下面一块玻璃卡片：标题 + 卡片里的搜索框 + 行列表
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageControlRow {
                    DockerTabSwitcher(tab: ui.tab) { t in withAnimation(.smooth(duration: 0.3)) { ui.tab = t } }
                } trailing: {
                    controls
                }
                PageCard(title: tabTitle, count: count) {
                    InlineSearchField(prompt: String(localized: searchPrompt), text: $ui.search, focus: $searchFocused)
                        .frame(maxWidth: 280)
                } content: {
                    content
                    if ui.tab == .containers && !store.serversWithoutDocker.isEmpty {
                        Label("Remote Docker isn't available on \(store.serversWithoutDocker.formatted(.list(type: .and))) (no Docker permission). Use a vLLM or Ollama remote deployment instead.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                    }
                }
                if ui.tab == .images, let p = store.pull {
                    DockerPullProgress(pull: p) { store.pull = nil }.cardBackground()
                }
            }
            .frame(maxWidth: Spark.maxContentWidth)
            .padding(Spark.pagePadding)
            .frame(maxWidth: .infinity)
        }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("Docker")
            .navigationSubtitle(subtitle)
            .focusedSceneValue(\.pageCommands, commands)
            .task(id: ui.tab) {
                // 页面可见时自动刷新（离开页面时 task 自动取消）
                while !Task.isCancelled {
                    await store.load(ui.tab)
                    try? await Task.sleep(for: .seconds(ui.tab == .containers ? 4 : 10))
                }
            }
            .task { await store.loadServers() }
            .onChange(of: app.refreshRequest) { Task { await store.load(ui.tab) } }
            .sheet(item: $ui.logs) { DockerLogsSheet(container: $0) }
            .sheet(isPresented: $ui.showRun) { DockerRunSheet(initialImage: ui.runImage) { ui.tab = .containers } }
            .sheet(isPresented: $ui.showPull) { DockerPullSheet() }
            .confirmationDialog(ui.confirm?.title ?? "", isPresented: Binding(get: { ui.confirm != nil }, set: { if !$0 { ui.confirm = nil } }), presenting: ui.confirm) { c in
                Button(c.button, role: .destructive) { confirmed(c) }
                Button("Cancel", role: .cancel) {}
            } message: { c in
                Text(c.message)
            }
            .onAppear(perform: debugLaunch)
    }

    @ViewBuilder private var content: some View {
        switch ui.tab {
        case .containers: DockerContainersTable(store: store, ui: ui)
        case .images: DockerImagesTable(store: store, ui: ui)
        case .volumes: DockerVolumesTable(store: store, ui: ui)
        }
    }

    private var tabTitle: String {
        switch ui.tab {
        case .containers: String(localized: "Containers")
        case .images: String(localized: "Images")
        case .volumes: String(localized: "Volumes")
        }
    }

    private var count: Int? {
        switch ui.tab {
        case .containers: store.containers.count
        case .images: store.images.count
        case .volumes: store.volumes.count
        }
    }

    private var searchPrompt: String.LocalizationValue {
        switch ui.tab {
        case .containers: "Search Containers"
        case .images: "Search Images"
        case .volumes: "Search Volumes"
        }
    }

    private var subtitle: String {
        switch ui.tab {
        case .containers:
            guard store.loaded.contains(.containers) else { return "" }
            let running = store.containers.filter(\.isRunning).count
            return String(localized: "\(running) running · \(store.containers.count) total")
        case .images:
            guard store.loaded.contains(.images) else { return "" }
            let size = store.images.reduce(0) { $0 + $1.size }
            return String(localized: "\(store.images.count) images · \(Int64(size).formatted(.byteCount(style: .file)))")
        case .volumes:
            guard store.loaded.contains(.volumes) else { return "" }
            return String(localized: "\(store.volumes.count) volumes")
        }
    }

    // MARK: 选中项

    private var selectedContainers: [DockerContainer] { store.containers.filter { ui.containerSelection.contains($0.id) } }
    private var selectedImages: [DockerImage] { store.images.filter { ui.imageSelection.contains($0.id) } }
    private var selectedVolumes: [DockerVolume] { store.volumes.filter { ui.volumeSelection.contains($0.id) } }

    private func confirmed(_ c: DockerConfirm) {
        switch c {
        case .stop(let items): store.containerAction("stop", items)
        case .removeContainers(let items):
            store.containerAction("remove", items)
            ui.containerSelection.subtract(items.map(\.id))
        case .removeImages(let items):
            store.removeImages(items)
            ui.imageSelection.subtract(items.map(\.id))
        case .removeVolumes(let items):
            store.removeVolumes(items)
            ui.volumeSelection.subtract(items.map(\.id))
        case .prune: store.prune()
        }
    }

    // MARK: 顶部一行右边的操作

    @ViewBuilder private var controls: some View {
        HStack(spacing: 8) {
            Button { Task { await store.load(ui.tab) } } label: {
                Image(systemName: "arrow.clockwise").frame(width: 16)
            }
            .buttonStyle(.pill)
            .help("Refresh")
            .accessibilityLabel("Refresh")
            switch ui.tab {
            case .containers:
                Button { ui.run() } label: { Label("Run Container…", systemImage: "plus") }
                    .buttonStyle(.pillProminent)
                    .help("Create and start a new container")
            case .images:
                Button { ui.confirm = .prune } label: { Label("Remove Dangling", systemImage: "eraser") }
                    .buttonStyle(.pill)
                    .help("Remove untagged images that no container uses")
                Button { ui.showPull = true } label: { Label("Pull Image…", systemImage: "arrow.down") }
                    .buttonStyle(.pillProminent)
                    .help("Download an image from a registry")
                    .disabled(store.pulling)
            case .volumes:
                EmptyView()
            }
        }
    }

    // MARK: 菜单栏命令

    private var commands: PageCommands {
        let tabs: [PageCommand] = [
            .init("Show Containers", key: "1", modifiers: [.command, .option]) { ui.tab = .containers },
            .init("Show Images", key: "2", modifiers: [.command, .option]) { ui.tab = .images },
            .init("Show Volumes", key: "3", modifiers: [.command, .option]) { ui.tab = .volumes },
            .divider,
            .init("Search", key: "f") { searchFocused = true },
        ]
        switch ui.tab {
        case .containers:
            let sel = selectedContainers
            return PageCommands(menu: "Container", items: [
                .init("Run Container…", key: "n", modifiers: [.command, .shift]) { ui.run() },
                .divider,
                .init("Start", key: "s", modifiers: [.command, .option], disabled: !sel.contains { !$0.isRunning }) {
                    store.containerAction("start", sel.filter { !$0.isRunning })
                },
                .init("Stop…", key: ".", modifiers: [.command, .option], disabled: !sel.contains(where: \.isRunning)) {
                    ui.confirm = .stop(sel.filter(\.isRunning))
                },
                .init("Restart", key: "r", modifiers: [.command, .option], disabled: !sel.contains(where: \.isRunning)) {
                    store.containerAction("restart", sel.filter(\.isRunning))
                },
                .divider,
                .init("Show Logs", key: "l", disabled: sel.count != 1) { ui.logs = sel.first },
                .init("Copy Port Address", key: "c", modifiers: [.command, .shift], disabled: !(sel.count == 1 && !sel[0].ports.isEmpty)) {
                    if let p = sel.first?.ports.first { DockerAPI.copyEndpoint(p) }
                },
                .init("Open in Browser", key: "o", disabled: !(sel.count == 1 && DockerAPI.webURL(for: sel[0]) != nil)) {
                    if let c = sel.first, let u = DockerAPI.webURL(for: c) { NSWorkspace.shared.open(u) }
                },
                .divider,
                .init("Remove…", key: .delete, disabled: sel.isEmpty) { ui.confirm = .removeContainers(sel) },
                .divider,
            ] + tabs)
        case .images:
            let sel = selectedImages
            return PageCommands(menu: "Image", items: [
                .init("Pull Image…", key: "n", modifiers: [.command, .shift], disabled: store.pulling) { ui.showPull = true },
                .init("Run Container…", disabled: sel.count != 1 || sel.first?.tags.isEmpty != false) { ui.run(image: sel.first.map(\.displayName) ?? "") },
                .divider,
                .init("Delete…", key: .delete, disabled: sel.isEmpty) { ui.confirm = .removeImages(sel) },
                .init("Remove Dangling Images…") { ui.confirm = .prune },
                .divider,
            ] + tabs)
        case .volumes:
            let sel = selectedVolumes
            return PageCommands(menu: "Volume", items: [
                .init("Delete…", key: .delete, disabled: sel.isEmpty) { ui.confirm = .removeVolumes(sel) },
                .divider,
            ] + tabs)
        }
    }

    // MARK: 调试 / 截图：open Spark.app --args -dockerTab images -dockerSheet run|pull|logs|remove|stop

    private func debugLaunch() {
        let d = UserDefaults.standard
        if let t = d.string(forKey: "dockerTab"), let tab = DockerTab(rawValue: t) { ui.tab = tab }
        guard let sheet = d.string(forKey: "dockerSheet") else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await store.load(.containers)
            await store.load(.images)
            switch sheet {
            case "run": ui.run(image: d.string(forKey: "dockerRunImage") ?? "")
            case "pull": ui.showPull = true
            case "logs": ui.logs = store.containers.first(where: \.isRunning) ?? store.containers.first
            case "remove", "stop":
                if let c = store.containers.first(where: { sheet == "stop" ? $0.isRunning : !$0.isRunning }) {
                    ui.containerSelection = [c.id]
                    ui.confirm = sheet == "stop" ? .stop([c]) : .removeContainers([c])
                }
            default: break
            }
        }
    }
}
