import SwiftUI

// MARK: - Models（手机）
//
// 和 Mac / 网页同一套结构：顶部引擎切换（凹槽 + 玻璃块），下面一张张玻璃卡片，列表是行，搜索在"搜索"卡片里。
// 手机上的取舍（详略）：
// • 每行只有一个最常用的操作（启动 / 停止、部署、下载、加载）；其他操作在长按菜单和左滑里。
// • 列表默认只显示前几行，"Show All" 展开；引擎镜像详情、长说明文字只在 regular 宽度（内屏）显示。
// • 主操作（部署 / 下载）和刷新在系统工具栏里（iPhone Duo 上自动竖排在右侧）。

struct PhoneModels: View {
    @State private var store = ModelsStore()
    @Environment(\.horizontalSizeClass) private var size
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        ModelsEngineSwitcher(engine: $store.engine)
                        Spacer(minLength: 0)
                    }
                    if !store.jobs.isEmpty { PhoneDownloads(store: store) }
                    switch store.engine {
                    case .ollama: ollama
                    case .vllm: vllm
                    case .tensorfold: tensorFold
                    }
                }
                .pageContent()
            }
            .scrollDismissesKeyboard(.interactively)
            .pageBackground()
            .navigationTitle("Models")
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .refreshable { await store.reload(store.engine); await store.search(store.engine) }
            .task {
                while !Task.isCancelled {
                    // reload 每 5 秒已带 loadJobs：只有任务在跑时才额外 1.5 秒跟进
                    if store.hasActiveJobs { await store.loadJobs() }
                    try? await Task.sleep(for: .seconds(1.5))
                }
            }
            .task(id: store.engine) {
                while !Task.isCancelled {
                    await store.reload(store.engine)
                    try? await Task.sleep(for: .seconds(store.engine == .vllm && store.vllmBusy ? 3 : 5))
                }
            }
            .task(id: "\(store.engine.rawValue)|\(store.query(store.engine))|\(store.hfTask.rawValue)") {
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { return }
                await store.search(store.engine)
            }
            .sheet(item: $store.sheet) { s in NavigationStack { sheetView(s) } }
            .confirmationDialog(store.confirm?.title ?? "", isPresented: Binding(
                get: { store.confirm != nil }, set: { if !$0 { store.confirm = nil } }
            ), titleVisibility: .visible, presenting: store.confirm) { c in
                Button(c.button, role: .destructive) { c.action() }
                Button("Cancel", role: .cancel) {}
            } message: { c in
                Text(c.message)
            }
        }
    }

    // MARK: 工具栏：主操作 + 刷新；不常用的（部署到服务器、令牌）在系统溢出菜单里

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(primaryTitle, systemImage: store.engine == .ollama ? "arrow.down" : "plus", action: primaryAction)
                .buttonStyle(.glassProminent)
        }
        ToolbarItemGroup(placement: .secondaryAction) {
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await store.reload(store.engine); await store.search(store.engine) }
            }
            if store.engine != .tensorfold && store.hasServers {
                Button("Deploy on Server", systemImage: "server.rack") {
                    store.sheet = .remoteDeploy(engine: store.engine == .ollama ? "ollama" : "vllm", model: "")
                }
            }
            if store.engine == .vllm {
                Button("Hugging Face Token", systemImage: "key") { store.sheet = .hfToken }
            }
        }
    }

    private var primaryTitle: LocalizedStringKey { store.engine == .ollama ? "Download Model" : "Deploy Model" }

    private func primaryAction() {
        switch store.engine {
        case .ollama: store.sheet = .ollamaDownload("")
        case .vllm: store.sheet = .vllmDeploy("")
        case .tensorfold: store.sheet = .tfDeploy("")
        }
    }

    private var subtitle: String {
        switch store.engine {
        case .ollama:
            if store.ollamaError != nil { return String(localized: "Ollama is not running") }
            let loaded = store.ollama.filter(\.isLoaded).count
            return String(localized: "\(store.ollama.count) installed") + (loaded > 0 ? String(localized: " · \(loaded) loaded") : "")
        case .vllm:
            guard let v = store.vllm else { return "" }
            let running = store.vllmDeployments.filter(\.isRunning).count
            return (v.hasEngine ? String(localized: "Engine ready") : String(localized: "Engine not downloaded")) + String(localized: " · \(running) running")
        case .tensorfold:
            guard let t = store.tf else { return "" }
            let running = store.tfDeployments.filter(\.isRunning).count
            return (t.present == true ? String(localized: "Engine ready") : String(localized: "Engine not downloaded")) + String(localized: " · \(running) running")
        }
    }

    // MARK: 各引擎

    @ViewBuilder private var vllm: some View {
        if let v = store.vllm, !v.hasEngine {
            PhoneCallout(symbol: "arrow.down.circle", title: "vLLM Engine Not Downloaded",
                         message: "About 15–20 GB, downloaded once. Deploying a model also downloads it.") {
                Button("Download Engine") { store.pullVLLMEngine() }.buttonStyle(.pillProminent).disabled(store.vllmEngineJob != nil)
            }
        } else if size == .regular, let images = store.vllm?.images, !images.isEmpty {
            PageCard(title: "Engine", symbol: "shippingbox", count: images.count) {
                StatusLabel(text: String(localized: "Ready"), state: .ok)
            } content: {
                ForEach(images) { im in
                    HStack(spacing: 8) {
                        Text(ModelsDeployText.shortImage(im.ref)).font(.callout.monospaced().weight(.semibold)).lineLimit(1)
                        if im.ngc == true { TagChip(text: "NGC") }
                        Spacer(minLength: 0)
                        Text("vLLM \(im.vllm ?? "?")").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                }
            }
        }
        PhoneDeployments(store: store, rows: store.vllmDeployments, tensorFold: false,
                         empty: store.vllmError.map { "Docker: " + $0 } ?? String(localized: "No deployments yet — download a model, then deploy it"))
        if !store.remote(for: "vllm").isEmpty { PhoneRemote(store: store, engine: "vllm") }
        PhoneLocal(store: store, rows: store.vllmLocal, tensorFold: false, title: String(localized: "Downloaded"))
        PhoneHFSearch(store: store, engine: .vllm, focus: $searchFocused)
    }

    @ViewBuilder private var ollama: some View {
        if let s = store.ollamaStuck {
            PhoneCallout(symbol: "hourglass", title: "Ollama Is Loading a Model",
                         message: "\(String(format: "%.1f", s.gb)) GB on the GPU so far. If this takes long, memory is probably too tight.") {
                Button("Stop") { store.stopOllamaRunner(s.pid) }.buttonStyle(.pill)
            }
        }
        PhoneOllamaInstalled(store: store)
        if !store.remote(for: "ollama").isEmpty { PhoneRemote(store: store, engine: "ollama") }
        PhoneOllamaSearch(store: store, focus: $searchFocused)
    }

    @ViewBuilder private var tensorFold: some View {
        if let st = store.tf, st.present != true {
            PhoneCallout(symbol: "shippingbox", title: st.pulling == true ? "Downloading TensorFold Engine" : "TensorFold Engine Not Downloaded",
                         message: st.pulling == true ? "Progress is shown in Downloads." : "The engine image is pinned by digest and downloaded once.") {
                if st.pulling != true { Button("Download") { store.prepareTF() }.buttonStyle(.pillProminent) }
            }
        }
        PhoneDeployments(store: store, rows: store.tfDeployments, tensorFold: true,
                         empty: String(localized: "No TensorFold deployment"))
        PhoneLocal(store: store, rows: store.tfLocal, tensorFold: true, title: String(localized: "Downloaded Checkpoints"))
        PhoneHFSearch(store: store, engine: .tensorfold, focus: $searchFocused)
    }

    // MARK: 表单（和 Mac 共用）

    @ViewBuilder private func sheetView(_ s: ModelsSheet) -> some View {
        switch s {
        case .ollamaDownload(let n): ModelsOllamaDownloadSheet(store: store, initial: n)
        case .hfDownload(let r): ModelsHFDownloadSheet(store: store, initial: r)
        case .vllmDeploy(let m): ModelsVLLMDeploySheet(store: store, initial: m, mode: .deploy)
        case .vllmRecipe(let m): ModelsVLLMDeploySheet(store: store, initial: m, mode: .recipe)
        case .vllmRestart(let m, let id, let name): ModelsVLLMDeploySheet(store: store, initial: m, mode: .restart(id: id, name: name))
        case .tfDeploy(let m): ModelsTFDeploySheet(store: store, initial: m)
        case .remoteDeploy(let e, let m): ModelsRemoteDeploySheet(store: store, initialEngine: e, initialModel: m)
        case .hfToken: ModelsTokenSheet(store: store)
        case .logs(let src): ModelsLogsSheet(source: src)
        }
    }
}

// MARK: - 共用的行和卡片

/// 手机上的一行：左边名字（+ 小标签）和一两行灰字，右边一个主操作
struct PhoneRow<Tags: View, Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var mono = false
    var status: AnyView? = nil
    @ViewBuilder var tags: Tags
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                // 名字和标签一行放得下就一行，放不下标签换到下一行
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(title).font(.body.weight(.semibold)).lineLimit(1)
                        tags
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 6) { tags }
                    }
                }
                if let status { status.font(.footnote) }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(mono ? .footnote.monospaced() : .footnote).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
}

extension PhoneRow where Tags == EmptyView {
    init(title: String, subtitle: String? = nil, mono: Bool = false, status: AnyView? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.init(title: title, subtitle: subtitle, mono: mono, status: status, tags: { EmptyView() }, trailing: trailing)
    }
}

/// 只显示前 limit 行，多了一个"显示全部"
struct Collapsible<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var limit = 5
    var empty = ""
    @ViewBuilder let row: (Item) -> Row
    @State private var all = false

    var body: some View {
        let shown = all ? items : Array(items.prefix(limit))
        RowList(items: shown, empty: empty) { row($0) }
        if items.count > limit {
            Button(all ? "Show Less" : "Show All \(items.count)") { withAnimation(.smooth) { all.toggle() } }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 10)
        }
    }
}

struct PhoneCallout<Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary)
            actions
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

// MARK: - 下载任务

struct PhoneDownloads: View {
    @Bindable var store: ModelsStore
    var body: some View {
        PageCard(title: "Downloads", symbol: "arrow.down.circle", count: store.jobs.filter(\.isActive).count) {
            RowList(items: store.jobs) { j in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(j.name).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if j.persistent == true && j.isActive && j.status != "interrupted" {
                            Button("Pause", systemImage: "pause.fill") { store.jobAction(j, "pause") }.labelStyle(.iconOnly).buttonStyle(.pill)
                        } else if j.persistent == true && ["paused", "error", "interrupted"].contains(j.status) {
                            Button("Resume", systemImage: "play.fill") { store.jobAction(j, "resume") }.labelStyle(.iconOnly).buttonStyle(.pill)
                        } else if j.persistent == true && !j.isActive {
                            Button("Remove", systemImage: "xmark") { store.jobAction(j, "remove") }.labelStyle(.iconOnly).buttonStyle(.pillQuiet)
                        }
                    }
                    if let f = j.fraction, j.status != "done" {
                        ProgressView(value: f)
                        Text("\(ModelsFmt.size(j.completed)) / \(ModelsFmt.size(j.total)) · \(f.formatted(.percent.precision(.fractionLength(0))))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Text(j.status == "done" ? String(localized: "Done") : j.status == "error" ? (j.error ?? String(localized: "Failed")) : (j.detail ?? j.status.capitalized))
                            .font(.caption).foregroundStyle(j.status == "error" ? .red : .secondary).lineLimit(2)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 10)
            }
        }
    }
}

// MARK: - 部署

struct PhoneDeployments: View {
    @Bindable var store: ModelsStore
    let rows: [ModelsContainer]
    let tensorFold: Bool
    let empty: String

    var body: some View {
        let rows = rows.sorted { $0.statusRank == $1.statusRank ? $0.modelText < $1.modelText : $0.statusRank < $1.statusRank }
        PageCard(title: "Deployments", symbol: "play.circle", count: rows.count) {
            Collapsible(items: rows, empty: empty) { c in
                PhoneRow(title: c.modelText, subtitle: c.port != nil ? c.endpoint : c.nameText, mono: true,
                         status: AnyView(ModelsContainerStatus(c: c))) {
                    if c.lacksTools { TagChip(text: String(localized: "No Tools"), tint: .orange) }
                } trailing: {
                    primary(c)
                }
                .contextMenu { menu(c) }
                .swipeActions { if c.containerID != nil { Button("Logs", systemImage: "text.alignleft") { logs(c) } } }
                .onTapGesture { logs(c) }
            }
            if !tensorFold { ModelsDeployActivity(store: store, rows: rows) }
        }
    }

    private func logs(_ c: ModelsContainer) {
        if let id = c.containerID { store.sheet = .logs(.container(id: id, name: c.nameText)) }
        else if c.deploy?.error != nil { store.showDeployLog(c) }
    }

    @ViewBuilder private func primary(_ c: ModelsContainer) -> some View {
        if c.deploy?.isActive == true {
            Button("Cancel") { store.deployCancel(c, ask: true) }.buttonStyle(.pill)
        } else if c.deploy?.step == "failed" || (c.deploy?.step == "cancelled" && c.containerID == nil) {
            Button("Dismiss") { store.deployCancel(c, ask: false) }.buttonStyle(.pillQuiet)
        } else if c.containerID != nil {
            Button(c.isRunning ? "Stop" : "Start") { store.container(c, c.isRunning ? "stop" : "start") }
                .buttonStyle(.pill)
        }
    }

    @ViewBuilder private func menu(_ c: ModelsContainer) -> some View {
        if c.containerID != nil { Button("Show Logs", systemImage: "text.alignleft") { logs(c) } }
        if c.port != nil { Button("Copy Endpoint", systemImage: "doc.on.doc") { modelsCopy(c.endpoint) } }
        if !tensorFold && store.canRestartWithRecipe(c) {
            Button(c.problem != nil ? "Fix & Redeploy" : "Edit Recipe", systemImage: "slider.horizontal.3") { store.restartWithRecipe(c) }
        }
        if c.containerID != nil && c.deploy?.isActive != true {
            Divider()
            Button("Remove", systemImage: "trash", role: .destructive) { store.container(c, "remove") }
        }
    }
}

// MARK: - 服务器上的部署

struct PhoneRemote: View {
    @Bindable var store: ModelsStore
    let engine: String
    var body: some View {
        let rows = store.remote(for: engine)
        PageCard(title: "On Servers", symbol: "server.rack", count: rows.count) {
            Collapsible(items: rows) { r in
                PhoneRow(title: r.model, subtitle: "\(r.server) · GPU \(r.gpuText)", status: AnyView(ModelsRemoteStatus(r: r))) {
                    Button(r.isStopped ? "Start" : "Stop") { store.remoteAction(r, r.isStopped ? "start" : "stop") }.buttonStyle(.pill)
                }
                .contextMenu {
                    Button("Show Logs", systemImage: "text.alignleft") { store.sheet = .logs(.remote(id: r.id)) }
                    Button("Copy Endpoint", systemImage: "doc.on.doc") { modelsCopy(r.endpoint) }
                    Divider()
                    Button("Remove", systemImage: "trash", role: .destructive) { store.remoteAction(r, "remove") }
                }
            }
        }
    }
}

// MARK: - 已下载（Hugging Face）

struct PhoneLocal: View {
    @Bindable var store: ModelsStore
    let rows: [ModelsHFLocal]
    let tensorFold: Bool
    let title: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        PageCard(title: title, symbol: "internaldrive", count: rows.count) {
            Collapsible(items: rows.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending },
                        empty: store.hfLocalLoaded ? String(localized: "Nothing downloaded yet — search below") : String(localized: "Loading…")) { m in
                PhoneRow(title: m.id, subtitle: ModelsFmt.size(m.size) + " · " + ModelsFmt.date(m.modified),
                         status: m.isComplete ? nil : AnyView(ModelsLocalStatus(m: m))) {
                    if m.hasRecipe && !m.isTensorFold { TagChip(text: String(localized: "Recipe"), tint: .accentColor) }
                } trailing: {
                    if m.isComplete {
                        Button("Deploy") { deploy(m) }.buttonStyle(.pill)
                    } else if !m.isDownloading {
                        Button("Resume") { store.hfDownload(m.id) }.buttonStyle(.pill)
                    }
                }
                .contextMenu {
                    if m.isComplete && !m.isTensorFold { Button("Edit Recipe", systemImage: "slider.horizontal.3") { store.sheet = .vllmRecipe(m.id) } }
                    if !m.isTensorFold && store.hasServers { Button("Deploy on Server", systemImage: "server.rack") { store.sheet = .remoteDeploy(engine: "vllm", model: m.id) } }
                    Button("Open on Hugging Face", systemImage: "safari") { if let u = ModelsLinks.huggingFace(m.id) { openURL(u) } }
                    Button("Copy Name", systemImage: "doc.on.doc") { modelsCopy(m.id) }
                    if !m.isDownloading {
                        Divider()
                        Button("Delete", systemImage: "trash", role: .destructive) { store.hfDelete(m.id) }
                    }
                }
            }
        }
    }

    private func deploy(_ m: ModelsHFLocal) { store.sheet = m.isTensorFold ? .tfDeploy(m.id) : .vllmDeploy(m.id) }
}

// MARK: - 搜索 Hugging Face

struct PhoneHFSearch: View {
    @Bindable var store: ModelsStore
    let engine: ModelsEngine
    var focus: FocusState<Bool>.Binding
    @Environment(\.openURL) private var openURL

    var body: some View {
        let tf = engine == .tensorfold
        let rows = tf ? store.tfResults : store.hfResults
        let local = store.hfLocalIDs
        PageCard(title: tf ? String(localized: "Compatible Checkpoints") : String(localized: "Search Hugging Face"), symbol: "magnifyingglass") {
            if !tf {
                Menu {
                    Picker("Task", selection: $store.hfTask) {
                        ForEach(ModelsHFTask.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Label(store.hfTask.title, systemImage: "line.3.horizontal.decrease").font(.subheadline)
                }
            }
        } content: {
            InlineSearchField(prompt: tf ? String(localized: "Filter checkpoints") : String(localized: "Search Qwen3, Llama, gpt-oss…"),
                              text: store.queryBinding(engine), focus: focus, busy: store.searching.contains(engine))
            Collapsible(items: rows, limit: 8,
                        empty: store.searchError[engine] ?? (store.searching.contains(engine) ? String(localized: "Searching…") : String(localized: "No results"))) { r in
                PhoneRow(title: r.id,
                         subtitle: [r.params.map { ModelsFmt.params($0) }, "↓ " + ModelsFmt.compact(r.downloads), "♡ " + ModelsFmt.compact(r.likes), ModelsFmt.date(r.updated)]
                            .compactMap { $0 }.joined(separator: "  ·  ")) {
                    if r.gated == true { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange).accessibilityLabel("Gated") }
                    if tf && r.recommended == true { TagChip(text: String(localized: "Recommended"), tint: .accentColor) }
                } trailing: {
                    if local.contains(r.id) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3).accessibilityLabel("Downloaded")
                    } else {
                        Button("Download", systemImage: "arrow.down") { store.sheet = .hfDownload(r.id) }
                            .labelStyle(.iconOnly).buttonStyle(.pill)
                    }
                }
                .contextMenu {
                    if !local.contains(r.id) { Button("Download", systemImage: "arrow.down") { store.sheet = .hfDownload(r.id) } }
                    if !tf && store.hasServers { Button("Deploy on Server", systemImage: "server.rack") { store.sheet = .remoteDeploy(engine: "vllm", model: r.id) } }
                    Button("Open on Hugging Face", systemImage: "safari") { if let u = ModelsLinks.huggingFace(r.id) { openURL(u) } }
                    Button("Copy Name", systemImage: "doc.on.doc") { modelsCopy(r.id) }
                }
            }
        }
    }
}

// MARK: - Ollama

struct PhoneOllamaInstalled: View {
    @Bindable var store: ModelsStore
    @Environment(\.openURL) private var openURL

    var body: some View {
        let rows = store.ollama.sorted { $0.isLoaded != $1.isLoaded ? $0.isLoaded : $0.name < $1.name }
        PageCard(title: "Installed", symbol: "internaldrive", count: rows.count) {
            Collapsible(items: rows, empty: store.ollamaError ?? (store.ollamaLoaded ? String(localized: "No models yet — search below") : String(localized: "Loading…"))) { m in
                PhoneRow(title: m.name,
                         subtitle: [m.params, m.quant, ModelsFmt.size(m.size)].compactMap { $0 }.joined(separator: " · "),
                         status: m.isLoaded ? AnyView(StatusLabel(text: String(localized: "Loaded"), state: .ok)) : nil) {
                    if store.busyOllama.contains(m.name) {
                        ProgressView()
                    } else {
                        Button(m.isLoaded ? "Unload" : "Load") { m.isLoaded ? store.ollamaUnload(m.name) : store.ollamaLoad(m.name) }
                            .buttonStyle(.pill)
                    }
                }
                .contextMenu {
                    Button("Chat in Open WebUI", systemImage: "bubble.left") { if let u = ModelsLinks.chat(model: m.name) { openURL(u) } }
                    Button("Copy Name", systemImage: "doc.on.doc") { modelsCopy(m.name) }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { store.ollamaDelete(m.name) }
                }
            }
        }
    }
}

struct PhoneOllamaSearch: View {
    @Bindable var store: ModelsStore
    var focus: FocusState<Bool>.Binding
    @Environment(\.openURL) private var openURL

    var body: some View {
        let installed = store.installedOllama
        PageCard(title: String(localized: "Search ollama.com"), symbol: "magnifyingglass") {
            InlineSearchField(prompt: String(localized: "Search qwen, llama, gemma…"), text: store.queryBinding(.ollama),
                              focus: focus, busy: store.searching.contains(.ollama))
            RowList(items: store.ollamaResults,
                    empty: store.searchError[.ollama] ?? (store.searching.contains(.ollama) ? String(localized: "Searching…") : String(localized: "No results"))) { r in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(r.name).font(.body.weight(.semibold)).lineLimit(1).layoutPriority(1)
                        ForEach((r.caps ?? []).prefix(3), id: \.self) { TagChip(text: $0, tint: .accentColor) }
                        Spacer(minLength: 0)
                    }
                    if let d = r.desc, !d.isEmpty {
                        Text(d).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                    // 每个尺寸一个小按钮：点一下下载这个尺寸；已安装的打勾。横向滚动，不会挤成两行
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(r.sizes ?? [], id: \.self) { sz in
                                let have = installed.contains("\(r.name):\(sz)")
                                Button { store.sheet = .ollamaDownload("\(r.name):\(sz)") } label: {
                                    Label(sz, systemImage: have ? "checkmark" : "arrow.down")
                                }
                                .buttonStyle(.pill)
                                .controlSize(.small)
                            }
                            if (r.sizes ?? []).isEmpty {
                                Button("Download", systemImage: "arrow.down") { store.sheet = .ollamaDownload(r.name) }
                                    .buttonStyle(.pill).controlSize(.small)
                            }
                            Text("↓ \(ModelsFmt.compact(r.downloads))" + (r.updated.map { " · \($0)" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary).padding(.leading, 4)
                        }
                    }
                    .scrollIndicators(.hidden)
                }
                .padding(.horizontal, 10).padding(.vertical, 11)
                .contextMenu {
                    Button("Download", systemImage: "arrow.down") { store.sheet = .ollamaDownload(r.name) }
                    Button("Open on ollama.com", systemImage: "safari") { if let u = ModelsLinks.ollamaLibrary(r.name) { openURL(u) } }
                }
            }
            if store.ollamaMore {
                Button("Load More") { Task { await store.search(.ollama, more: true) } }
                    .buttonStyle(.pill).frame(maxWidth: .infinity)
                    .disabled(store.searching.contains(.ollama))
            }
        }
    }
}
