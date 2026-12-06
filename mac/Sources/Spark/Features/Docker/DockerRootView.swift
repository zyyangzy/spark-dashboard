import SwiftUI

/// Docker：容器 / 镜像 / 卷（对应网页版的 Docker 选项卡）。
/// 视图切换在工具栏中间的分段控件里；每个列表是可排序的 Table；操作在右键菜单、工具栏和菜单栏里。
struct DockerRootView: View {
    @Environment(AppState.self) private var app
    @State private var store = DockerStore.shared
    @State private var ui = DockerUI()

    var body: some View {
        @Bindable var ui = ui
        // 和 Overview 同一种版式：居中、最大 1440 宽，列表放在一块平面玻璃卡片里；没有隔行底色，透出环境背景
        content
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .scrollContentBackground(.hidden)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .clipShape(.rect(cornerRadius: Radius.outer, style: .continuous))
            .glassPane()
            .frame(maxWidth: Spark.maxContentWidth)
            .padding(Spark.pagePadding)
            .frame(maxWidth: .infinity)
            .noTableGrid()
            .navigationTitle("Docker")
            .navigationSubtitle(subtitle)
            .searchable(text: $ui.search, placement: .toolbar, prompt: searchPrompt)
            .toolbar { toolbar }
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

    private var searchPrompt: LocalizedStringKey {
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

    // MARK: 工具栏

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            DockerTabSwitcher(tab: ui.tab) { t in withAnimation(.smooth(duration: 0.3)) { ui.tab = t } }
        }
        .sharedBackgroundVisibility(.hidden)

        switch ui.tab {
        case .containers:
            let sel = selectedContainers
            ToolbarItemGroup(placement: .primaryAction) {
                Button { store.containerAction("start", sel.filter { !$0.isRunning }) } label: { Label("Start", systemImage: "play.fill") }
                    .help("Start the selected containers")
                    .disabled(!sel.contains { !$0.isRunning })
                Button { ui.confirm = .stop(sel.filter(\.isRunning)) } label: { Label("Stop", systemImage: "stop.fill") }
                    .help("Stop the selected containers")
                    .disabled(!sel.contains(where: \.isRunning))
                Button { store.containerAction("restart", sel.filter(\.isRunning)) } label: { Label("Restart", systemImage: "arrow.triangle.2.circlepath") }
                    .help("Restart the selected containers")
                    .disabled(!sel.contains(where: \.isRunning))
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { ui.logs = sel.first } label: { Label("Show Logs", systemImage: "text.alignleft") }
                    .help("Show the logs of the selected container")
                    .disabled(sel.count != 1)
                Button { ui.confirm = .removeContainers(sel) } label: { Label("Remove", systemImage: "trash") }
                    .help("Remove the selected containers")
                    .disabled(sel.isEmpty)
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button { ui.run() } label: { Label("Run Container…", systemImage: "plus") }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .help("Create and start a new container")
            }
        case .images:
            let sel = selectedImages
            ToolbarItemGroup(placement: .primaryAction) {
                Button { ui.run(image: sel.first.map(\.displayName) ?? "") } label: { Label("Run Container", systemImage: "play") }
                    .help("Run a new container from the selected image")
                    .disabled(sel.count != 1 || sel.first?.tags.isEmpty != false)
                Button { ui.confirm = .removeImages(sel) } label: { Label("Delete", systemImage: "trash") }
                    .help("Delete the selected images")
                    .disabled(sel.isEmpty)
                Button { ui.confirm = .prune } label: { Label("Remove Dangling Images", systemImage: "eraser") }
                    .help("Remove untagged images that no container uses")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button { ui.showPull = true } label: { Label("Pull Image…", systemImage: "arrow.down") }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .help("Download an image from a registry")
                    .disabled(store.pulling)
            }
        case .volumes:
            let sel = selectedVolumes
            ToolbarItem(placement: .primaryAction) {
                Button { ui.confirm = .removeVolumes(sel) } label: { Label("Delete", systemImage: "trash") }
                    .help("Delete the selected volumes")
                    .disabled(sel.isEmpty)
            }
        }
    }

    // MARK: 菜单栏命令

    private var commands: PageCommands {
        let tabs: [PageCommand] = [
            .init("Show Containers", key: "1", modifiers: [.command, .option]) { ui.tab = .containers },
            .init("Show Images", key: "2", modifiers: [.command, .option]) { ui.tab = .images },
            .init("Show Volumes", key: "3", modifiers: [.command, .option]) { ui.tab = .volumes },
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
