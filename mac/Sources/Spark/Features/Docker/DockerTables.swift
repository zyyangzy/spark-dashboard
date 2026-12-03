import SwiftUI

// MARK: - 容器

struct DockerContainersTable: View {
    let store: DockerStore
    @Bindable var ui: DockerUI
    @State private var sortOrder = [KeyPathComparator(\DockerContainer.created, order: .reverse)]

    private var rows: [DockerContainer] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? store.containers : store.containers.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.image.localizedCaseInsensitiveContains(q) || $0.id.hasPrefix(q.lowercased())
        }
        return list.sorted(using: sortOrder)
    }

    var body: some View {
        Table(rows, selection: $ui.containerSelection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { c in
                Text(c.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(c.name)
            }
            .width(min: 140, ideal: 230)
            TableColumn("ID", value: \.id) { c in
                Text(c.id).font(.body.monospaced()).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 110)
            TableColumn("Image", value: \.image) { c in
                Text(c.image).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(c.image)
            }
            .width(min: 120, ideal: 250)
            TableColumn("Status", value: \.state) { c in
                StatusLabel(text: c.status, state: c.statusState).lineLimit(1).help(c.status)
            }
            .width(min: 110, ideal: 180)
            TableColumn("Ports", value: \.portSortKey) { c in
                DockerPortLinks(container: c)
            }
            .width(min: 60, ideal: 110)
            TableColumn("Created", value: \.created) { c in
                Text(c.createdDate, format: .dateTime.year().month(.abbreviated).day()).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110)
        }
        .contextMenu(forSelectionType: DockerContainer.ID.self) { ids in
            DockerContainerMenu(items: store.containers.filter { ids.contains($0.id) }, store: store, ui: ui)
        } primaryAction: { ids in
            if ids.count == 1, let c = store.containers.first(where: { ids.contains($0.id) }) { ui.logs = c }
        }
        .overlay { DockerEmptyState(store: store, tab: .containers, isEmpty: rows.isEmpty, searching: !ui.search.isEmpty) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !store.serversWithoutDocker.isEmpty {
                VStack(spacing: 0) {
                    Divider()
                    Label("Remote Docker isn't available on \(store.serversWithoutDocker.formatted(.list(type: .and))) (no Docker permission). Use a vLLM or Ollama remote deployment instead.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
                .background(.bar)
            }
        }
    }
}

/// 端口：只在 Spark 本机监听（Mac 上打不开），用 PortBadges 复制 http://localhost:<端口>；Open WebUI 例外，可直接打开
struct DockerPortLinks: View {
    let container: DockerContainer
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 6) {
            if container.ports.isEmpty && DockerAPI.webURL(for: container) == nil {
                Text("–").foregroundStyle(.tertiary)
            }
            ForEach(container.ports, id: \.self) { p in
                Menu {
                    Button("Copy \(SparkAPI.localEndpoint(p))") { DockerAPI.copyEndpoint(p) }
                } label: {
                    Text(verbatim: ":\(p)").monospacedDigit()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(container.isRunning ? .primary : .secondary)
                .help("Port \(String(p)) on the Spark (localhost only)")
            }
            if let u = DockerAPI.webURL(for: container) {
                Button("Open", systemImage: "arrow.up.right.square") { openURL(u) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open Open WebUI in your browser")
            }
        }
    }
}

struct DockerContainerMenu: View {
    let items: [DockerContainer]
    let store: DockerStore
    let ui: DockerUI
    @Environment(\.openURL) private var openURL

    var body: some View {
        let running = items.filter(\.isRunning), stopped = items.filter { !$0.isRunning }
        if items.count == 1 {
            Button("Show Logs") { ui.logs = items[0] }
            if let u = DockerAPI.webURL(for: items[0]) {
                Button("Open in Browser") { openURL(u) }
            }
            if !items[0].ports.isEmpty {
                Menu("Copy Port Address") {
                    ForEach(items[0].ports, id: \.self) { p in
                        Button(SparkAPI.localEndpoint(p)) { DockerAPI.copyEndpoint(p) }
                    }
                }
            }
            Divider()
        }
        if !items.isEmpty {
            Button("Start") { store.containerAction("start", stopped) }.disabled(stopped.isEmpty)
            Button("Stop…") { ui.confirm = .stop(running) }.disabled(running.isEmpty)
            Button("Restart") { store.containerAction("restart", running) }.disabled(running.isEmpty)
            Divider()
            if items.count == 1 {
                Button("Copy Name") { DockerPasteboard.copy(items[0].name) }
                Button("Copy ID") { DockerPasteboard.copy(items[0].id) }
                Button("Copy Image") { DockerPasteboard.copy(items[0].image) }
                Divider()
            }
            Button("Remove…", role: .destructive) { ui.confirm = .removeContainers(items) }
        } else {
            Button("Run Container…") { ui.run() }
        }
    }
}

// MARK: - 镜像

struct DockerImagesTable: View {
    let store: DockerStore
    @Bindable var ui: DockerUI
    @State private var sortOrder = [KeyPathComparator(\DockerImage.created, order: .reverse)]

    private var rows: [DockerImage] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? store.images : store.images.filter {
            $0.allTags.localizedCaseInsensitiveContains(q) || $0.id.hasPrefix(q.lowercased())
        }
        return list.sorted(using: sortOrder)
    }

    var body: some View {
        Table(rows, selection: $ui.imageSelection, sortOrder: $sortOrder) {
            TableColumn("Image", value: \.displayName) { i in
                HStack(spacing: 6) {
                    Text(i.allTags).fontWeight(i.tags.isEmpty ? .regular : .medium)
                        .foregroundStyle(i.tags.isEmpty ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle).help(i.tags.joined(separator: "\n"))
                }
            }
            .width(min: 200, ideal: 420)
            TableColumn("In Use", value: \.usedRank) { i in
                if i.used { Text("In Use").foregroundStyle(.green) } else { Text("–").foregroundStyle(.tertiary) }
            }
            .width(min: 50, ideal: 70)
            TableColumn("ID", value: \.id) { i in
                Text(i.id).font(.body.monospaced()).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 110)
            TableColumn("Size", value: \.size) { i in
                Text(Int64(i.size).formatted(.byteCount(style: .file))).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 90)
            TableColumn("Created", value: \.created) { i in
                Text(i.createdDate, format: .dateTime.year().month(.abbreviated).day()).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 110)
        }
        .contextMenu(forSelectionType: DockerImage.ID.self) { ids in
            let items = store.images.filter { ids.contains($0.id) }
            if items.count == 1 {
                Button("Run Container…") { ui.run(image: items[0].displayName) }.disabled(items[0].tags.isEmpty)
                Divider()
                Button("Copy Name") { DockerPasteboard.copy(items[0].displayName) }.disabled(items[0].tags.isEmpty)
                Button("Copy ID") { DockerPasteboard.copy(items[0].fullId ?? items[0].id) }
                Divider()
            }
            if !items.isEmpty {
                Button("Delete…", role: .destructive) { ui.confirm = .removeImages(items) }
            } else {
                Button("Pull Image…") { ui.showPull = true }.disabled(store.pulling)
                Button("Remove Dangling Images…") { ui.confirm = .prune }
            }
        } primaryAction: { ids in
            if ids.count == 1, let i = store.images.first(where: { ids.contains($0.id) }), !i.tags.isEmpty { ui.run(image: i.displayName) }
        }
        .overlay { DockerEmptyState(store: store, tab: .images, isEmpty: rows.isEmpty, searching: !ui.search.isEmpty) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let p = store.pull { DockerPullProgress(pull: p) { store.pull = nil } }
        }
    }
}

/// 镜像拉取进度（表格下方的状态栏，像 Xcode 的下载进度）
struct DockerPullProgress: View {
    let pull: DockerStore.Pull
    var dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Image(systemName: pull.error != nil ? "exclamationmark.triangle.fill" : pull.done ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(pull.error != nil ? Color.red : pull.done ? Color.green : Color.accentColor)
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(pull.image).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(pull.error ?? pull.status).foregroundStyle(pull.error != nil ? Color.red : Color.secondary).lineLimit(1)
                        Spacer()
                        if pull.total > 0, pull.error == nil, !pull.done {
                            Text("\(Int64(pull.completed).formatted(.byteCount(style: .file))) of \(Int64(pull.total).formatted(.byteCount(style: .file))) · \(Int((pull.fraction ?? 0) * 100))%")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    if pull.error == nil && !pull.done {
                        if let f = pull.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    }
                }
                if pull.error != nil || pull.done {
                    Button("Dismiss", systemImage: "xmark.circle.fill", action: dismiss)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }
}

// MARK: - 卷

struct DockerVolumesTable: View {
    let store: DockerStore
    @Bindable var ui: DockerUI
    @State private var sortOrder = [KeyPathComparator(\DockerVolume.name)]

    private var rows: [DockerVolume] {
        let q = ui.search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? store.volumes : store.volumes.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.mountText.localizedCaseInsensitiveContains(q) }
        return list.sorted(using: sortOrder)
    }

    var body: some View {
        Table(rows, selection: $ui.volumeSelection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { v in
                Text(v.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(v.name)
            }
            .width(min: 140, ideal: 260)
            TableColumn("Driver", value: \.driverText) { v in
                Text(v.driverText).foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Location", value: \.mountText) { v in
                Text(v.mountText).font(.body.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(v.mountText)
            }
            .width(min: 160, ideal: 420)
            TableColumn("Created", value: \.createdSortKey) { v in
                if let d = v.createdDate {
                    Text(d, format: .dateTime.year().month(.abbreviated).day()).foregroundStyle(.secondary)
                } else {
                    Text("–").foregroundStyle(.tertiary)
                }
            }
            .width(min: 80, ideal: 110)
        }
        .contextMenu(forSelectionType: DockerVolume.ID.self) { ids in
            let items = store.volumes.filter { ids.contains($0.id) }
            if items.count == 1 {
                Button("Copy Name") { DockerPasteboard.copy(items[0].name) }
                Button("Copy Location") { DockerPasteboard.copy(items[0].mountText) }
                Divider()
            }
            if !items.isEmpty {
                Button("Delete…", role: .destructive) { ui.confirm = .removeVolumes(items) }
            }
        }
        .overlay { DockerEmptyState(store: store, tab: .volumes, isEmpty: rows.isEmpty, searching: !ui.search.isEmpty) }
    }
}

// MARK: - 共用

struct DockerEmptyState: View {
    let store: DockerStore
    let tab: DockerTab
    let isEmpty: Bool
    let searching: Bool

    var body: some View {
        if let e = store.errors[tab], isEmpty {
            ContentUnavailableView {
                Label("Can't Reach Docker", systemImage: "exclamationmark.triangle")
            } description: {
                Text(e)
            } actions: {
                Button("Try Again") { Task { await store.load(tab) } }
            }
        } else if !store.loaded.contains(tab) {
            ProgressView()
        } else if isEmpty {
            if searching {
                ContentUnavailableView.search
            } else {
                switch tab {
                case .containers: ContentUnavailableView("No Containers", systemImage: "shippingbox", description: Text("Run a container to see it here."))
                case .images: ContentUnavailableView("No Images", systemImage: "square.stack.3d.down.right", description: Text("Pull an image to see it here."))
                case .volumes: ContentUnavailableView("No Volumes", systemImage: "externaldrive", description: Text("Volumes that containers create appear here."))
                }
            }
        }
    }
}

enum DockerPasteboard {
    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
