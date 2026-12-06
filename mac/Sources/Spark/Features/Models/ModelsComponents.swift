import SwiftUI

// MARK: - 页面分区：一块平面玻璃卡片，标题在卡片里（和 Overview 的卡片一样），表格直接放在卡片上

struct ModelsSection<Content: View, Accessory: View>: View {
    let title: String
    var count: Int? = nil
    var footer: String? = nil
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.headline)
                if let count, count > 0 {
                    Badge(text: "\(count)")
                }
                Spacer(minLength: 8)
                accessory
            }
            .padding(.horizontal, 6)
            content
            if let footer {
                Text(.init(footer))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

extension ModelsSection where Accessory == EmptyView {
    init(title: String, count: Int? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.count = count
        self.footer = footer
        self.accessory = EmptyView()
        self.content = content()
    }
}

/// 页面里的表格：按行数定高（最多 maxRows 行，超出在表格内滚动），空表显示提示
struct ModelsTableBox<T: View>: View {
    let rows: Int
    var maxRows = 10
    var empty: String
    @ViewBuilder var table: T

    static var rowHeight: CGFloat { 28 }
    static var headerHeight: CGFloat { 28 }

    var body: some View {
        let shown = max(rows == 0 ? 2 : rows, 1)
        table
            .tableStyle(.inset(alternatesRowBackgrounds: false))   // 不要隔行底色和分割线：行之间只靠留白
            .scrollContentBackground(.hidden)
            .scrollDisabled(rows <= maxRows)
            .frame(height: Self.headerHeight + CGFloat(min(shown, maxRows)) * Self.rowHeight + 10)
            .overlay {
                if rows == 0 {
                    Text(empty).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, Self.headerHeight)
                        .padding(.horizontal)
                }
            }
    }
}

/// 行尾"更多"菜单（…）
struct ModelsMoreMenu<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("More")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More Actions")
    }
}

/// 页面内的提示条（引擎未下载、Ollama 卡住等）
struct ModelsCallout<Actions: View>: View {
    let symbol: String
    var tint: Color = .orange
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

// MARK: - 状态

struct ModelsContainerStatus: View {
    let c: ModelsContainer
    var body: some View {
        if let d = c.deploy, d.isActive {
            StatusLabel(text: d.stepTitle, state: .busy)
        } else if c.deploy?.step == "failed" {
            StatusLabel(text: "Failed", state: .bad)
        } else if let p = c.problem {
            StatusLabel(text: p.loop == true ? "Crash Loop" : "Exited with Error", state: .bad).help(p.detail ?? "")
        } else if c.deploy?.step == "cancelled" {
            StatusLabel(text: "Cancelled", state: .off)
        } else if !c.isRunning {
            StatusLabel(text: "Stopped", state: .off)
        } else if c.ready == true {
            StatusLabel(text: "Ready", state: .ok)
        } else {
            StatusLabel(text: "Loading Model…", state: .warn)
        }
    }
}

struct ModelsRemoteStatus: View {
    let r: ModelsRemote
    var body: some View {
        HStack(spacing: 8) {
            switch r.state {
            case "ready": StatusLabel(text: "Ready", state: .ok)
            case "stopped": StatusLabel(text: "Stopped", state: .off)
            case "failed": StatusLabel(text: "Failed", state: .bad)
            case "installing": StatusLabel(text: "Installing", state: .warn)
            case "downloading":
                StatusLabel(text: "Downloading", state: .busy)
                if let f = r.fraction {
                    ProgressView(value: f).frame(width: 60).controlSize(.small)
                    Text(f.formatted(.percent.precision(.fractionLength(0)))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            case "pending": StatusLabel(text: "Pending", state: .warn)
            case "starting", "loading", "serving": StatusLabel(text: "Loading Model…", state: .warn)
            default: StatusLabel(text: r.stateText.capitalized, state: .warn)
            }
        }
        .help(r.state != "ready" ? (r.detail ?? "") : "")
    }
}

struct ModelsLocalStatus: View {
    let m: ModelsHFLocal
    var body: some View {
        if m.isDownloading { StatusLabel(text: "Downloading", state: .busy) }
        else if m.isComplete { StatusLabel(text: "Complete", state: .ok) }
        else if m.job == "paused" { StatusLabel(text: "Paused", state: .off) }
        else { StatusLabel(text: "Incomplete", state: .bad) }
    }
}

// MARK: - 下载任务

struct ModelsJobsSection: View {
    @Bindable var store: ModelsStore
    @State private var sort = [KeyPathComparator(\ModelsJob.startedValue, order: .reverse)]

    var body: some View {
        let rows = store.jobs.sorted(using: sort)
        ModelsSection(title: "Downloads", count: store.jobs.filter(\.isActive).count) {
            ModelsTableBox(rows: rows.count, maxRows: 5, empty: "") {
                Table(rows, sortOrder: $sort) {
                    TableColumn("Name", value: \.name) { j in
                        Text(j.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(j.name)
                    }
                    .width(min: 160, ideal: 260)
                    TableColumn("Source", value: \.kindTitle) { j in
                        Text(j.kindTitle).foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 100, max: 130)
                    TableColumn("Progress", value: \.fractionValue) { j in progress(j) }
                        .width(min: 180, ideal: 280)
                    TableColumn("Status", value: \.status) { j in status(j) }
                        .width(min: 110, ideal: 180)
                    TableColumn("") { j in actions(j) }
                        .width(min: 90, ideal: 110, max: 140)
                        .alignment(.trailing)
                }
            }
        }
    }

    @ViewBuilder private func progress(_ j: ModelsJob) -> some View {
        HStack(spacing: 8) {
            if let f = j.fraction, j.status != "done" {
                ProgressView(value: f).controlSize(.small).frame(minWidth: 60)
                Text("\(ModelsFmt.size(j.completed)) / \(ModelsFmt.size(j.total)) · \(f.formatted(.percent.precision(.fractionLength(0))))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            } else if j.isActive {
                ProgressView().controlSize(.small)
                Text(j.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Starting…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if j.status == "done" {
                Text(ModelsFmt.size(j.total)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if let files = j.files {
                Text("\(files) files").font(.caption).foregroundStyle(.tertiary).fixedSize()
            }
        }
    }

    @ViewBuilder private func status(_ j: ModelsJob) -> some View {
        let err = j.error.map { $0.hasPrefix("GATED") ? "This model is gated: add a Hugging Face token and accept the license on its model page.\n" + $0 : $0 }
        Group {
            switch j.status {
            case "running": StatusLabel(text: "Downloading", state: .busy)
            case "done": StatusLabel(text: "Done", state: .ok)
            case "error": StatusLabel(text: "Failed", state: .bad)
            case "paused": StatusLabel(text: "Paused", state: .off)
            case "retrying": StatusLabel(text: "Retrying (#\(j.attempt ?? 0))", state: .warn)
            case "interrupted": StatusLabel(text: "Interrupted — Resuming", state: .warn)
            default: StatusLabel(text: j.status.capitalized, state: .warn)
            }
        }
        .help(err ?? "")
    }

    @ViewBuilder private func actions(_ j: ModelsJob) -> some View {
        if j.persistent == true {
            HStack(spacing: 6) {
                if j.isActive && j.status != "interrupted" {
                    Button("Pause") { store.jobAction(j, "pause") }
                }
                if ["paused", "error", "interrupted"].contains(j.status) {
                    Button("Resume") { store.jobAction(j, "resume") }
                }
                if !j.isActive {
                    Button {
                        store.jobAction(j, "remove")
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove from List")
                    .accessibilityLabel("Remove from List")
                }
            }
            .controlSize(.small).buttonStyle(.bordered)
        }
    }
}

// MARK: - 部署在服务器上的模型（vLLM / Ollama）

struct ModelsRemoteSection: View {
    @Bindable var store: ModelsStore
    let engine: String
    @State private var sort = [KeyPathComparator(\ModelsRemote.model)]
    @State private var selection: Set<String> = []

    var body: some View {
        let rows = store.remote(for: engine).sorted(using: sort)
        ModelsSection(title: "Running on Servers", count: rows.count) {
            ModelsTableBox(rows: rows.count, maxRows: 6, empty: "Nothing deployed on servers yet") {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Model", value: \.model) { r in
                        Text(r.model).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help("\(r.model)\n\(r.dir ?? "")")
                    }
                    .width(min: 160, ideal: 280)
                    TableColumn("Server", value: \.server) { r in
                        Text(r.server).lineLimit(1).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 140)
                    TableColumn("GPUs", value: \.gpuText) { r in
                        Text(r.gpuText).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .width(min: 40, ideal: 60, max: 90)
                    TableColumn("Endpoint") { r in
                        Text(r.endpoint).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                            .help("Forwarded from \(r.server):\(r.rport.map(String.init) ?? "–")")
                    }
                    .width(min: 150, ideal: 220)
                    TableColumn("Status", value: \.stateText) { r in ModelsRemoteStatus(r: r) }
                        .width(min: 100, ideal: 170)
                    TableColumn("") { r in
                        HStack(spacing: 6) {
                            Button(r.isStopped ? "Start" : "Stop") { store.remoteAction(r, r.isStopped ? "start" : "stop") }
                            ModelsMoreMenu { menu(r) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 90, ideal: 100, max: 120)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let r = rows.first(where: { ids.contains($0.id) }) {
                        Button(r.isStopped ? "Start" : "Stop") { store.remoteAction(r, r.isStopped ? "start" : "stop") }
                        Divider()
                        menu(r)
                    }
                } primaryAction: { ids in
                    if let id = ids.first { store.sheet = .logs(.remote(id: id)) }
                }
            }
        }
    }

    @ViewBuilder private func menu(_ r: ModelsRemote) -> some View {
        Button("Show Logs") { store.sheet = .logs(.remote(id: r.id)) }
        Button("Copy Endpoint") { modelsCopy(r.endpoint) }
        Divider()
        Button("Remove…", role: .destructive) { store.remoteAction(r, "remove") }
    }
}

// MARK: - 日志

struct ModelsLogsSheet: View {
    let source: ModelsLogSource
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loading = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty ? (loading ? "" : "No logs") : text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                    Color.clear.frame(height: 1).id("end")
                }
                .background(.background)
                .overlay { if loading && text.isEmpty { ProgressView() } }
                .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
            }
            Divider()
            HStack {
                Text(showingSnapshot ? "Log saved when the deploy failed" : "Last 300 lines").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if hasLiveSource {   // 没有容器的失败快照：不能刷新（否则会显示别的模型的日志）
                    Button("Refresh") { Task { await load() } }
                        .keyboardShortcut("r")
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(minWidth: 760, idealWidth: 880, minHeight: 460, idealHeight: 560)
        .navigationTitle(source.title)
        .task {
            if case .snapshot(_, let snap, _) = source {
                text = snap
                showingSnapshot = true
            } else {
                await load()
            }
        }
    }

    @State private var showingSnapshot = false

    private var hasLiveSource: Bool {
        if case .snapshot(_, _, let cid) = source { return cid != nil }
        return true
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let l: ModelsLogs
            switch source {
            case .container(let id, _): l = try await ModelsNet.get("/api/docker/logs?id=\(ModelsNet.q(id))")
            case .remote(let id): l = try await ModelsNet.get("/api/remote/logs?id=\(ModelsNet.q(id))")
            case .snapshot(_, _, let cid):
                guard let cid else { return }
                l = try await ModelsNet.get("/api/docker/logs?id=\(ModelsNet.q(cid))")
                showingSnapshot = false
            }
            text = l.logs ?? ""
        } catch {
            text = "Error: " + error.localizedDescription
        }
    }
}
