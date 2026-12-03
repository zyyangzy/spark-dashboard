import SwiftUI

/// vLLM：引擎、本机部署、服务器上的部署、已下载的 Hugging Face 模型、搜索 Hugging Face
struct ModelsVLLMPane: View {
    @Bindable var store: ModelsStore

    var body: some View {
        if let v = store.vllm, v.present != true {
            ModelsCallout(symbol: "arrow.down.circle", tint: .accentColor, title: "vLLM Engine Not Downloaded",
                          message: "The NVIDIA vLLM container (\(v.image ?? "–")) is large (~15–20 GB) and only needed once.") {
                if store.vllmEngineJob != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Download Engine") { store.pullVLLMEngine() }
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

        ModelsHFDiscover(store: store, engine: .vllm)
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
    @State private var selection: Set<String> = []

    var body: some View {
        let rows = rows.sorted(using: sort)
        ModelsSection(title: "Deployments", count: rows.count, footer: footer) {
            ModelsTableBox(rows: rows.count, maxRows: 6, empty: empty) {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Model", value: \.modelText) { c in
                        HStack(spacing: 6) {
                            Text(c.modelText).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(c.modelText)
                            if c.lacksTools { noToolsBadge(c) }
                        }
                    }
                    .width(min: 160, ideal: 260)
                    TableColumn("Container", value: \.nameText) { c in
                        Text(c.nameText).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .help(c.status ?? "")
                    }
                    .width(min: 100, ideal: 180)
                    TableColumn("Endpoint on Spark") { c in
                        Text(c.endpoint).font(.callout.monospaced()).lineLimit(1)
                    }
                    .width(min: 150, ideal: 200)
                    TableColumn("Status", value: \.statusRank) { c in ModelsContainerStatus(c: c) }
                        .width(min: 90, ideal: 120)
                    TableColumn("") { c in
                        HStack(spacing: 6) {
                            Button(c.isRunning ? "Stop" : "Start") { store.container(c, c.isRunning ? "stop" : "start") }
                            ModelsMoreMenu { menu(c) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 90, ideal: 100, max: 120)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let c = rows.first(where: { ids.contains($0.id) }) {
                        Button(c.isRunning ? "Stop" : "Start") { store.container(c, c.isRunning ? "stop" : "start") }
                        Divider()
                        menu(c)
                    }
                } primaryAction: { ids in
                    if let c = rows.first(where: { ids.contains($0.id) }) { store.sheet = .logs(.container(id: c.id, name: c.nameText)) }
                }
            }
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

    @ViewBuilder private func menu(_ c: ModelsContainer) -> some View {
        Button("Show Logs") { store.sheet = .logs(.container(id: c.id, name: c.nameText)) }
        if c.port != nil {
            Button("Copy Endpoint") { modelsCopy(c.endpoint) }
        }
        if !tensorFold && store.canRestartWithRecipe(c) {
            Divider()
            Button("Restart with Recipe…") { store.restartWithRecipe(c) }
                .help("Recreate this deployment from the model's recipe (same port). The model reloads.")
            if let m = c.model { Button("Edit Recipe…") { store.sheet = .vllmRecipe(m) } }
        }
        Divider()
        Button("Remove…", role: .destructive) { store.container(c, "remove") }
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
    @State private var selection: Set<String> = []

    var body: some View {
        let rows = rows.sorted(using: sort)
        let recommended = store.tf?.recommended
        ModelsSection(title: title, count: rows.count) {
            ModelsTableBox(rows: rows.count, empty: store.hfLocalLoaded ? empty : "Loading…") {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Repository", value: \.id) { m in
                        HStack(spacing: 6) {
                            Text(m.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(m.id)
                            if tensorFold && m.id == recommended { Badge(text: "Recommended", tint: .accentColor) }
                            if !m.isTensorFold && m.hasRecipe {
                                Badge(text: "Custom Recipe", tint: .accentColor).help("Deploys with this model's saved recipe")
                            }
                        }
                    }
                    .width(min: 200, ideal: 360)
                    TableColumn("Size", value: \.sizeValue) { m in
                        Text(ModelsFmt.size(m.size)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Modified", value: \.modifiedValue) { m in
                        Text(ModelsFmt.date(m.modified)).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 110)
                    TableColumn("Status", value: \.statusRank) { m in ModelsLocalStatus(m: m) }
                        .width(min: 90, ideal: 110)
                    TableColumn("") { m in
                        HStack(spacing: 6) {
                            if m.isComplete {
                                if !m.isTensorFold {
                                    Button("Recipe…") { store.sheet = .vllmRecipe(m.id) }
                                        .help("View or adjust this model's deployment recipe")
                                }
                                Button("Deploy…") { deploy(m) }
                            } else if !m.isDownloading {
                                Button("Resume") { store.hfDownload(m.id) }
                            }
                            ModelsMoreMenu { menu(m) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 100, ideal: tensorFold ? 110 : 180, max: tensorFold ? 130 : 200)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let m = rows.first(where: { ids.contains($0.id) }) {
                        if m.isComplete { Button("Deploy…") { deploy(m) } }
                        if m.isComplete && !m.isTensorFold { Button("Edit Recipe…") { store.sheet = .vllmRecipe(m.id) } }
                        if !m.isComplete && !m.isDownloading { Button("Resume Download") { store.hfDownload(m.id) } }
                        Divider()
                        menu(m)
                    }
                } primaryAction: { ids in
                    if let m = rows.first(where: { ids.contains($0.id) }), m.isComplete { deploy(m) }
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
    @Environment(\.openURL) private var openURL
    @State private var sort: [KeyPathComparator<ModelsHFResult>] = []
    @State private var selection: Set<String> = []

    private var tf: Bool { engine == .tensorfold }

    var body: some View {
        let rows = (tf ? store.tfResults : store.hfResults).sorted(using: sort)
        let local = store.hfLocalIDs
        let q = store.query(engine)
        ModelsSection(title: tf ? "Compatible Checkpoints" : (q.isEmpty ? "Popular on Hugging Face" : "Results on Hugging Face"),
                      footer: tf ? "Only checkpoints this engine can serve are listed: Qwen3.8-Flash-Next (qwen4_exp) quantized with NVIDIA ModelOpt (NVFP4)." : nil) {
            if store.searching.contains(engine) { ProgressView().controlSize(.small) }
            if !tf {
                Picker("Task", selection: $store.hfTask) {
                    ForEach(ModelsHFTask.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                Button {
                    store.sheet = .hfToken
                } label: {
                    Label(store.hfTokenSet == true ? "Token Set" : "Add Token…", systemImage: "key")
                }
                .controlSize(.small)
                .help("Hugging Face access token for gated models")
            }
            Link(destination: tf ? ModelsLinks.tfRecipe : URL(string: "https://huggingface.co/models")!) {
                Label(tf ? "Recipe" : "huggingface.co", systemImage: "arrow.up.right.square")
            }
            .font(.callout)
        } content: {
            ModelsTableBox(rows: rows.count, maxRows: 14,
                           empty: store.searchError[engine] ?? (store.searching.contains(engine) ? "Searching…" : "No results")) {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Repository", value: \.id) { r in
                        HStack(spacing: 6) {
                            Text(r.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(r.id)
                            if r.gated == true {
                                Image(systemName: "lock.fill").foregroundStyle(.orange).help("Gated — needs a Hugging Face token and license acceptance")
                                    .accessibilityLabel("Gated")
                            }
                        }
                    }
                    .width(min: 200, ideal: 330)
                    TableColumn(tf ? "Notes" : "Precision") { r in
                        if tf {
                            Text(r.recommended == true ? "Recommended · Tested by the Recipe" : "Untested")
                                .foregroundStyle(r.recommended == true ? Color.accentColor : .secondary).lineLimit(1)
                        } else {
                            Text((r.dtypes ?? []).prefix(3).joined(separator: ", ")).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .width(min: 60, ideal: tf ? 200 : 110)
                    TableColumn("Parameters", value: \.paramsValue) { r in
                        Text(ModelsFmt.params(r.params)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Downloads", value: \.downloadsValue) { r in
                        Text(ModelsFmt.compact(r.downloads)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Likes", value: \.likesValue) { r in
                        Text(ModelsFmt.compact(r.likes)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 40, ideal: 60)
                    TableColumn("Updated", value: \.updatedText) { r in
                        Text(ModelsFmt.date(r.updated)).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 110)
                    TableColumn("") { r in
                        HStack(spacing: 6) {
                            if local.contains(r.id) {
                                Text("Downloaded").font(.callout).foregroundStyle(.secondary)
                            } else {
                                Button("Download…") { store.sheet = .hfDownload(r.id) }
                            }
                            ModelsMoreMenu { menu(r) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 120, ideal: 130, max: 150)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let r = rows.first(where: { ids.contains($0.id) }) {
                        if !local.contains(r.id) { Button("Download…") { store.sheet = .hfDownload(r.id) } }
                        Divider()
                        menu(r)
                    }
                } primaryAction: { ids in
                    if let id = ids.first, !local.contains(id) { store.sheet = .hfDownload(id) }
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
