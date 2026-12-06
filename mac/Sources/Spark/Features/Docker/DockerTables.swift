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
        if rows.isEmpty {
            DockerEmptyState(store: store, tab: .containers, isEmpty: true, searching: !ui.search.isEmpty)
        } else {
            RowList(items: rows) { c in
                DockerSelectableRow(id: c.id, selection: $ui.containerSelection, onDoubleClick: { ui.logs = c }) {
                    HStack(spacing: 14) {
                        StatusDot(state: c.isRunning ? .ok : c.statusState == .bad ? .bad : .off)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(c.name)
                            HStack(spacing: 10) {
                                Text(c.image).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(c.image)
                                Text(c.id).font(.callout.monospaced()).foregroundStyle(.tertiary)
                            }
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Text(c.status).font(.callout).foregroundStyle(c.statusState == .bad ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                            .lineLimit(1).frame(width: 190, alignment: .leading).help(c.status)
                        DockerPortLinks(container: c).frame(width: 110, alignment: .leading)
                        HStack(spacing: 6) {
                            if c.isRunning {
                                Button("Stop") { ui.confirm = .stop([c]) }.buttonStyle(.pill)
                                Button("Restart") { store.containerAction("restart", [c]) }.buttonStyle(.pill)
                            } else {
                                Button("Start") { store.containerAction("start", [c]) }.buttonStyle(.pill)
                            }
                            Button("Logs") { ui.logs = c }.buttonStyle(.pill)
                            Button("Remove") { ui.confirm = .removeContainers([c]) }.buttonStyle(.pillQuiet)
                        }
                        .frame(width: 280, alignment: .trailing)
                    }
                }
                .contextMenu {
                    let ids = ui.containerSelection.contains(c.id) ? ui.containerSelection : [c.id]
                    DockerContainerMenu(items: store.containers.filter { ids.contains($0.id) }, store: store, ui: ui)
                }
            }
        }
    }
}

/// 可选中的行：单击选中（⌘ 单击多选），双击执行主操作；菜单栏里的命令作用于选中的行
struct DockerSelectableRow<Content: View>: View {
    let id: String
    @Binding var selection: Set<String>
    var onDoubleClick: (() -> Void)? = nil
    @ViewBuilder var content: Content

    var body: some View {
        ListRow(selected: selection.contains(id), onDoubleClick: onDoubleClick) { content }
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.command) {
                    if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
                } else {
                    selection = selection == [id] ? [] : [id]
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
                .menuStyle(.button)
                .buttonStyle(.pill)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(container.isRunning ? .primary : .secondary)
                .help("Port \(String(p)) on the Spark (localhost only)")
            }
            if let u = DockerAPI.webURL(for: container) {
                Button("Open", systemImage: "arrow.up.right") { openURL(u) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.pill)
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
        if rows.isEmpty {
            DockerEmptyState(store: store, tab: .images, isEmpty: true, searching: !ui.search.isEmpty)
        } else {
            RowList(items: rows) { i in
                DockerSelectableRow(id: i.id, selection: $ui.imageSelection, onDoubleClick: { if !i.tags.isEmpty { ui.run(image: i.displayName) } }) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(i.allTags).font(.system(size: 14, weight: i.tags.isEmpty ? .regular : .semibold))
                                    .foregroundStyle(i.tags.isEmpty ? .secondary : .primary)
                                    .lineLimit(1).truncationMode(.middle).help(i.tags.joined(separator: "\n"))
                                if i.used { TagChip(text: String(localized: "In Use"), tint: .green) }
                            }
                            Text(i.id).font(.callout.monospaced()).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 12)
                        Text(Int64(i.size).formatted(.byteCount(style: .file))).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 90, alignment: .trailing)
                        Text(i.createdDate, format: .dateTime.year().month(.abbreviated).day()).foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                        HStack(spacing: 6) {
                            Button("Run…") { ui.run(image: i.displayName) }.buttonStyle(.pill).disabled(i.tags.isEmpty)
                            Button("Delete") { ui.confirm = .removeImages([i]) }.buttonStyle(.pillQuiet)
                        }
                        .frame(width: 150, alignment: .trailing)
                    }
                }
                .contextMenu {
                    Button("Run Container…") { ui.run(image: i.displayName) }.disabled(i.tags.isEmpty)
                    Divider()
                    Button("Copy Name") { DockerPasteboard.copy(i.displayName) }.disabled(i.tags.isEmpty)
                    Button("Copy ID") { DockerPasteboard.copy(i.fullId ?? i.id) }
                    Divider()
                    Button("Delete…", role: .destructive) { ui.confirm = .removeImages([i]) }
                }
            }
        }
    }
}

/// 镜像拉取进度（表格下方的状态栏，像 Xcode 的下载进度）
struct DockerPullProgress: View {
    let pull: DockerStore.Pull
    var dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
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
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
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
        if rows.isEmpty {
            DockerEmptyState(store: store, tab: .volumes, isEmpty: true, searching: !ui.search.isEmpty)
        } else {
            RowList(items: rows) { v in
                DockerSelectableRow(id: v.id, selection: $ui.volumeSelection) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(v.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(v.name)
                                TagChip(text: v.driverText)
                            }
                            Text(v.mountText).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(v.mountText)
                        }
                        Spacer(minLength: 12)
                        Group {
                            if let d = v.createdDate {
                                Text(d, format: .dateTime.year().month(.abbreviated).day())
                            } else { Text("–") }
                        }
                        .foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                        Button("Delete") { ui.confirm = .removeVolumes([v]) }.buttonStyle(.pillQuiet)
                    }
                }
                .contextMenu {
                    Button("Copy Name") { DockerPasteboard.copy(v.name) }
                    Button("Copy Location") { DockerPasteboard.copy(v.mountText) }
                    Divider()
                    Button("Delete…", role: .destructive) { ui.confirm = .removeVolumes([v]) }
                }
            }
        }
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
