import SwiftUI

/// vLLM：引擎、本机部署、服务器上的部署、已下载的 Hugging Face 模型、搜索 Hugging Face
struct ModelsVLLMPane: View {
    @Bindable var store: ModelsStore
    var searchFocus: FocusState<Bool>.Binding? = nil

    var body: some View {
        if let v = store.vllm {
            if v.hasEngine {
                ModelsEngineSection(images: v.images ?? [])
            } else {
                ModelsCallout(symbol: "arrow.down.circle", tint: .accentColor, title: "vLLM Engine Not Downloaded",
                              message: "The NVIDIA vLLM container (\(v.image ?? "–")) is large (~15–20 GB) and only needed once. Deploying a model also downloads it.") {
                    if store.vllmEngineJob != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Download Engine") { store.pullVLLMEngine() }
                    }
                }
            }
        }

        ModelsDeploymentsSection(store: store, rows: store.vllmDeployments, tensorFold: false,
                                 empty: store.vllmError.map { "Docker error: " + $0 } ?? "No deployments — download a model below, then choose Deploy",
                                 footer: "Open WebUI picks up every running deployment (local and on servers) automatically through the Spark model router `http://127.0.0.1:11020/v1` — just choose the model in the chat's model menu. Other OpenAI-compatible tools can use the same address on the Spark.")

        if store.hasServers || !store.remote(for: "vllm").isEmpty {
            ModelsRemoteSection(store: store, engine: "vllm")
        }

        ModelsLocalSection(store: store, rows: store.vllmLocal, tensorFold: false, title: "Downloaded from Hugging Face",
                           empty: "Nothing downloaded yet — search Hugging Face below")

        ModelsHFDiscover(store: store, engine: .vllm, searchFocus: searchFocus).id("search")
    }
}

// MARK: - 本机部署（Docker 容器）

struct ModelsDeploymentsSection: View {
    @Bindable var store: ModelsStore
    let rows: [ModelsContainer]
    let tensorFold: Bool
    let empty: String
    var footer: String?
    @State private var sort = [KeyPathComparator(\ModelsContainer.modelText)]

    var body: some View {
        let rows = rows.sorted(using: sort)
        ModelsSection(title: "Deployments", symbol: "play.circle", count: rows.count, footer: footer) {
            RowList(items: rows, empty: empty) { c in
                ListRow(onDoubleClick: {
                    if let id = c.containerID { store.sheet = .logs(.container(id: id, name: c.nameText)) }
                }) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(c.modelText).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(c.modelText)
                                if c.lacksTools { noToolsBadge(c) }
                            }
                            HStack(spacing: 12) {
                                Text(c.nameText).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).help(c.status ?? "")
                                if c.port != nil {
                                    Text(c.endpoint).font(.callout.monospaced()).lineLimit(1).textSelection(.enabled)
                                }
                            }
                            .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        ModelsContainerStatus(c: c).frame(width: 150, alignment: .leading)
                        HStack(spacing: 6) {
                            primaryButton(c).buttonStyle(.pill)
                            ModelsMoreMenu { menu(c) }
                        }
                        .frame(width: 150, alignment: .trailing)
                    }
                }
                .contextMenu { menu(c) }
            }
            if !tensorFold {
                ModelsDeployActivity(store: store, rows: rows)
            }
        }
    }

    private func isDeploying(_ c: ModelsContainer) -> Bool { c.deploy?.isActive == true }
    /// 失败的部署（或还没有容器就取消了的）：只剩查看原因、改配方、移除
    private func isFailed(_ c: ModelsContainer) -> Bool {
        guard let d = c.deploy else { return false }
        return d.step == "failed" || (d.step == "cancelled" && c.containerID == nil)
    }

    /// 行尾的一个按钮：部署中 = 取消；失败 = 移除这条；其他 = 启动 / 停止
    @ViewBuilder private func primaryButton(_ c: ModelsContainer) -> some View {
        if isDeploying(c) {
            Button("Cancel…") { store.deployCancel(c, ask: true) }
                .help("Cancel this deployment")
        } else if isFailed(c) {
            Button("Dismiss") { store.deployCancel(c, ask: false) }
                .help("Remove this failed deployment from the list")
        } else if c.containerID != nil {
            Button(c.isRunning ? "Stop" : "Start") { store.container(c, c.isRunning ? "stop" : "start") }
        }
    }

    /// 没带工具调用参数启动的聊天模型：Open WebUI 的工具和 opencode 用不了；能按配方重建时点一下就打开配方
    @ViewBuilder private func noToolsBadge(_ c: ModelsContainer) -> some View {
        let tip = "Not started with tool calling — Open WebUI tools and opencode won't work" + (c.toolsWhy.map { $0.isEmpty ? "" : " (\($0))" } ?? "")
        if !tensorFold && store.canRestartWithRecipe(c) {
            Button { store.restartWithRecipe(c) } label: {
                Badge(text: "No Tool Calling", tint: .orange)
            }
            .buttonStyle(.plain)
            .help(tip + ". Click to restart it with its recipe.")
            .accessibilityHint("Restart with Recipe")
        } else {
            Badge(text: "No Tool Calling", tint: .orange).help(tip)
        }
    }

    /// 和网页版部署行的按钮一致：部署中（日志、取消）/ 失败（详情、编辑配方、移除）/ 正常（修复或编辑配方、日志、启停、删除）
    @ViewBuilder private func menu(_ c: ModelsContainer) -> some View {
        if isDeploying(c) {
            if let id = c.containerID { Button("Show Logs") { store.sheet = .logs(.container(id: id, name: c.nameText)) } }
            Divider()
            Button("Cancel Deploy…", role: .destructive) { store.deployCancel(c, ask: true) }
        } else if isFailed(c) {
            if c.deploy?.error != nil { Button("Show Details") { store.showDeployLog(c) } }
            if store.isLocalModel(c.model) { Button("Edit Recipe…") { store.editRecipe(c) } }
            Button("Dismiss") { store.deployCancel(c, ask: false) }
            if c.containerID != nil && !c.isRunning {
                Divider()
                Button("Remove…", role: .destructive) { store.container(c, "remove") }
            }
        } else {
            if let id = c.containerID {
                Button("Show Logs") { store.sheet = .logs(.container(id: id, name: c.nameText)) }
            }
            if c.port != nil {
                Button("Copy Endpoint") { modelsCopy(c.endpoint) }
            }
            if !tensorFold && store.canRestartWithRecipe(c) {
                Divider()
                // 出了问题 / 没开工具调用：修复；健康的部署也能直接改配方。都是应用后按配方重建（端口和模型名不变）
                Button(c.problem != nil ? "Fix & Redeploy…" : c.lacksTools ? "Restart with Recipe…" : "Edit Recipe…") { store.restartWithRecipe(c) }
                    .help("Recreate this deployment from the model's recipe (same port). The model reloads.")
            }
            if c.containerID != nil {
                Divider()
                Button(c.isRunning ? "Stop" : "Start") { store.container(c, c.isRunning ? "stop" : "start") }
                Button("Remove…", role: .destructive) { store.container(c, "remove") }
            }
        }
    }
}

// MARK: - 引擎：本机的 vLLM 镜像和它们支持的架构

struct ModelsEngineSection: View {
    let images: [ModelsVLLMImage]

    var body: some View {
        ModelsSection(title: "Engine", symbol: "shippingbox", count: images.count,
                      footer: "Each model runs on the image whose model registry supports it. A missing image is downloaded as part of the deploy.") {
            StatusLabel(text: "Ready", state: .ok)
        } content: {
            VStack(spacing: 0) {
                ForEach(Array(images.enumerated()), id: \.element.id) { i, im in
                    if i > 0 { Divider() }
                    HStack(spacing: 8) {
                        Text(ModelsDeployText.shortImage(im.ref)).font(.callout.monospaced().weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                        if im.ngc == true { Badge(text: "NGC") }
                        caps(im).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .help((im.tags ?? [im.ref]).joined(separator: "\n"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .innerBlock()      // 在分区卡片里面：用淡填充的内层块，不再叠一层玻璃
        }
    }

    @ViewBuilder private func caps(_ im: ModelsVLLMImage) -> some View {
        if im.probing == true || (im.vllm == nil && im.error == nil) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking capabilities…")
            }
        } else if im.error != nil {
            Text("Could not read its capabilities").help(im.error ?? "")
        } else {
            Text("vLLM \(im.vllm ?? "?") · transformers \(im.transformers ?? "?") · \(im.archs ?? 0) architectures")
        }
    }
}

// MARK: - 已下载的 Hugging Face 模型

struct ModelsLocalSection: View {
    @Bindable var store: ModelsStore
    let rows: [ModelsHFLocal]
    let tensorFold: Bool
    let title: String
    let empty: String
    @Environment(\.openURL) private var openURL
    @State private var sort = [KeyPathComparator(\ModelsHFLocal.id)]

    var body: some View {
        let rows = rows.sorted(using: sort)
        let recommended = store.tf?.recommended
        ModelsSection(title: title, symbol: "internaldrive", count: rows.count) {
            RowList(items: rows, empty: store.hfLocalLoaded ? empty : "Loading…") { m in
                ListRow(onDoubleClick: { if m.isComplete { deploy(m) } }) {
                    HStack(spacing: 14) {
                        HStack(spacing: 6) {
                            Button { if let u = ModelsLinks.huggingFace(m.id) { openURL(u) } } label: {
                                Text(m.id).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            }
                            .buttonStyle(.plain)
                            .help("Open \(m.id) on Hugging Face")
                            if tensorFold && m.id == recommended { TagChip(text: "Recommended", tint: .accentColor) }
                            if !m.isTensorFold && m.hasRecipe {
                                TagChip(text: "Custom Recipe", tint: .accentColor).help("Deploys with this model's saved recipe")
                            }
                        }
                        Spacer(minLength: 12)
                        Text(ModelsFmt.size(m.size)).monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                        Text(ModelsFmt.date(m.modified)).foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
                        ModelsLocalStatus(m: m).frame(width: 110, alignment: .leading)
                        HStack(spacing: 6) {
                            if m.isComplete {
                                if !m.isTensorFold {
                                    Button("Recipe") { store.sheet = .vllmRecipe(m.id) }
                                        .buttonStyle(.pill)
                                        .help("View or adjust this model's deployment recipe")
                                }
                                Button("Deploy") { deploy(m) }.buttonStyle(.pill)
                            } else if !m.isDownloading {
                                Button("Resume") { store.hfDownload(m.id) }.buttonStyle(.pill)
                            }
                            ModelsMoreMenu { menu(m) }
                        }
                        .frame(width: tensorFold ? 130 : 200, alignment: .trailing)
                    }
                }
                .contextMenu {
                    if m.isComplete { Button("Deploy…") { deploy(m) } }
                    if m.isComplete && !m.isTensorFold { Button("Edit Recipe…") { store.sheet = .vllmRecipe(m.id) } }
                    if !m.isComplete && !m.isDownloading { Button("Resume Download") { store.hfDownload(m.id) } }
                    Divider()
                    menu(m)
                }
            }
        }
    }

    private func deploy(_ m: ModelsHFLocal) {
        store.sheet = m.isTensorFold ? .tfDeploy(m.id) : .vllmDeploy(m.id)
    }

    @ViewBuilder private func menu(_ m: ModelsHFLocal) -> some View {
        if !m.isTensorFold && store.hasServers {
            Button("Deploy on Server…") { store.sheet = .remoteDeploy(engine: "vllm", model: m.id) }
        }
        Button("Open on Hugging Face") { if let u = ModelsLinks.huggingFace(m.id) { openURL(u) } }
        Button("Copy Name") { modelsCopy(m.id) }
        if !m.isDownloading {
            Divider()
            Button("Delete…", role: .destructive) { store.hfDelete(m.id) }
        }
    }
}

// MARK: - 搜索 Hugging Face（vLLM）/ 兼容的检查点（TensorFold）

struct ModelsHFDiscover: View {
    @Bindable var store: ModelsStore
    let engine: ModelsEngine
    var searchFocus: FocusState<Bool>.Binding? = nil
    @Environment(\.openURL) private var openURL

    private var tf: Bool { engine == .tensorfold }

    var body: some View {
        let rows = tf ? store.tfResults : store.hfResults
        let local = store.hfLocalIDs
        let q = store.query(engine)
        ModelsSection(title: tf ? "Compatible Checkpoints" : "Search Hugging Face", symbol: "magnifyingglass",
                      footer: tf ? "Only checkpoints this engine can serve are listed: Qwen3.8-Flash-Next (qwen4_exp) quantized with NVIDIA ModelOpt (NVFP4)." : nil) {
            HStack(spacing: 16) {
                if !tf {
                    Button {
                        store.sheet = .hfToken
                    } label: {
                        Label(store.hfTokenSet == true ? "Token Set" : "Add Token", systemImage: "key")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .font(.callout)
                    .help("Hugging Face access token for gated models")
                }
                CardLink(title: tf ? "Recipe" : "huggingface.co", url: tf ? ModelsLinks.tfRecipe : URL(string: "https://huggingface.co/models")!)
            }
        } content: {
            HStack(spacing: 10) {
                InlineSearchField(prompt: tf ? "Filter checkpoints" : "Search repos, e.g. Qwen3, Llama-3.3, gpt-oss…",
                                  text: store.queryBinding(engine), focus: searchFocus, busy: store.searching.contains(engine))
                if !tf {
                    Picker("Task", selection: $store.hfTask) {
                        ForEach(ModelsHFTask.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.large)
                }
            }
            if !tf && rows.count > 0 {
                Text(q.isEmpty ? "Popular" : "Results").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.top, 2)
            }
            RowList(items: rows, empty: store.searchError[engine] ?? (store.searching.contains(engine) ? "Searching…" : "No results")) { r in
                ListRow(onDoubleClick: { if !local.contains(r.id) { store.sheet = .hfDownload(r.id) } }) {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Button { if let u = ModelsLinks.huggingFace(r.id) { openURL(u) } } label: {
                                    Text(r.id).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                                }
                                .buttonStyle(.plain)
                                .help("Open \(r.id) on Hugging Face")
                                if r.params != nil { TagChip(text: ModelsFmt.params(r.params), tint: .accentColor) }
                                ForEach((r.dtypes ?? []).prefix(3), id: \.self) { TagChip(text: $0) }
                                if r.gated == true {
                                    Image(systemName: "lock.fill").foregroundStyle(.orange).imageScale(.small)
                                        .help("Gated — needs a Hugging Face token and license acceptance")
                                        .accessibilityLabel("Gated")
                                }
                                if tf && r.recommended == true { TagChip(text: "Recommended", tint: .accentColor) }
                            }
                            HStack(spacing: 14) {
                                MetaItem(symbol: "arrow.down", text: ModelsFmt.compact(r.downloads))
                                MetaItem(symbol: "heart", text: ModelsFmt.compact(r.likes))
                                if let t = r.task, !t.isEmpty { Text(t) }
                                if let l = r.library, !l.isEmpty { Text(l) }
                                MetaItem(symbol: "clock", text: ModelsFmt.date(r.updated))
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        HStack(spacing: 6) {
                            if !tf && store.hasServers {
                                Button("On Server…") { store.sheet = .remoteDeploy(engine: "vllm", model: r.id) }.buttonStyle(.pill)
                            }
                            Group {
                                if local.contains(r.id) {
                                    Label("Downloaded", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
                                } else {
                                    Button { store.sheet = .hfDownload(r.id) } label: {
                                        Label("Download", systemImage: "arrow.down")
                                    }
                                    .buttonStyle(.pill)   // 每页只留工具栏一个着色主按钮
                                }
                            }
                            .frame(width: 112)   // 已下载 / 下载 同宽：每行的按钮对齐
                            ModelsMoreMenu { menu(r) }
                        }
                    }
                }
                .contextMenu {
                    if !local.contains(r.id) { Button("Download…") { store.sheet = .hfDownload(r.id) } }
                    Divider()
                    menu(r)
                }
            }
        }
    }

    @ViewBuilder private func menu(_ r: ModelsHFResult) -> some View {
        if !tf && store.hasServers {
            Button("Deploy on Server…") { store.sheet = .remoteDeploy(engine: "vllm", model: r.id) }
        }
        Button("Open on Hugging Face") { if let u = ModelsLinks.huggingFace(r.id) { openURL(u) } }
        Button("Copy Name") { modelsCopy(r.id) }
    }
}
