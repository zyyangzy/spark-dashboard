import SwiftUI

/// 原生 Models 页面：工具栏中间是引擎分段控件（Ollama / vLLM / TensorFold），
/// 右侧是搜索框和唯一的着色主操作；内容是可排序的表格。
struct ModelsRootView: View {
    @State private var store = ModelsStore()
    @Environment(AppState.self) private var app
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var store = store
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !store.jobs.isEmpty {
                    ModelsJobsSection(store: store)
                }
                switch store.engine {
                case .ollama: ModelsOllamaPane(store: store)
                case .vllm: ModelsVLLMPane(store: store)
                case .tensorfold: ModelsTensorFoldPane(store: store)
                }
            }
            .padding(Spark.pagePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Models")
        .navigationSubtitle(subtitle)
        .searchable(text: store.queryBinding(store.engine), placement: .toolbar, prompt: Text(searchPrompt))
        .searchFocused($searchFocused)
        .toolbar { toolbar }
        .focusedSceneValue(\.pageCommands, commands)
        // 后台刷新：下载任务 1.5 秒一次，当前引擎的列表 5 秒一次
        .task {
            while !Task.isCancelled {
                await store.loadJobs()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
        .task(id: store.engine) {
            var first = true
            while !Task.isCancelled {
                await store.reload(store.engine)
                if first { first = false; store.openDebugSheet() }
                // 有进行中的部署 / 正在探测的镜像：3 秒一次（和网页版一致）
                try? await Task.sleep(for: .seconds(store.engine == .vllm && store.vllmBusy ? 3 : 5))
            }
        }
        // 搜索：输入停顿 350 ms 后自动搜索；空搜索显示热门
        .task(id: "\(store.engine.rawValue)|\(store.query(store.engine))|\(store.hfTask.rawValue)") {
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            await store.search(store.engine)
        }
        .onChange(of: app.refreshRequest) {
            Task {
                await store.reload(store.engine)
                await store.search(store.engine)
            }
        }
        .sheet(item: $store.sheet) { sheet in
            sheetView(sheet)
        }
        .confirmationDialog(store.confirm?.title ?? "", isPresented: Binding(
            get: { store.confirm != nil }, set: { if !$0 { store.confirm = nil } }
        ), titleVisibility: .visible, presenting: store.confirm) { c in
            Button(c.button, role: .destructive) { c.action() }
            Button("Cancel", role: .cancel) {}
        } message: { c in
            Text(c.message)
        }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Engine", selection: $store.engine) {
                ForEach(ModelsEngine.allCases) { e in Text(e.title).tag(e) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Model engine")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Refresh")
            if store.engine != .tensorfold && store.hasServers {
                Button {
                    store.sheet = .remoteDeploy(engine: store.engine == .ollama ? "ollama" : "vllm", model: "")
                } label: {
                    Label("Deploy on Server…", systemImage: "server.rack")
                }
                .help("Deploy a model on a remote server")
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button(primaryTitle, action: primaryAction)
                .buttonStyle(.borderedProminent)
                .help(primaryHelp)
        }
    }

    private var primaryTitle: String { store.engine == .ollama ? "Download Model…" : "Deploy Model…" }
    private var primaryHelp: String {
        switch store.engine {
        case .ollama: "Download a model from ollama.com"
        case .vllm: "Deploy a downloaded Hugging Face model with vLLM"
        case .tensorfold: "Deploy a Qwen3.8-Flash-Next checkpoint with TensorFold"
        }
    }

    private func primaryAction() {
        switch store.engine {
        case .ollama: store.sheet = .ollamaDownload("")
        case .vllm: store.sheet = .vllmDeploy("")
        case .tensorfold: store.sheet = .tfDeploy("")
        }
    }

    private func refresh() {
        Task {
            await store.reload(store.engine)
            await store.search(store.engine)
        }
    }

    private var searchPrompt: String {
        switch store.engine {
        case .ollama: "Search ollama.com"
        case .vllm: "Search Hugging Face"
        case .tensorfold: "Filter Checkpoints"
        }
    }

    private var subtitle: String {
        switch store.engine {
        case .ollama:
            if store.ollamaError != nil { return "Ollama is not running" }
            let loaded = store.ollama.filter(\.isLoaded).count
            return "\(store.ollama.count) installed" + (loaded > 0 ? " · \(loaded) loaded" : "")
        case .vllm:
            guard let v = store.vllm else { return "" }
            let running = store.vllmDeployments.filter(\.isRunning).count
            let deploying = store.vllmDeployments.filter { $0.deploy?.isActive == true }.count
            return (v.hasEngine ? "Engine ready" : "Engine not downloaded") + " · \(running) running" + (deploying > 0 ? " · \(deploying) deploying" : "")
        case .tensorfold:
            guard let t = store.tf else { return "" }
            let running = store.tfDeployments.filter(\.isRunning).count
            return (t.present == true ? "Engine ready" : t.pulling == true ? "Downloading engine" : "Engine not downloaded")
                + " · \(running) running · \(Int(t.memAvailable ?? 0)) GB free"
        }
    }

    // MARK: 菜单栏命令（Models 菜单）

    private var commands: PageCommands {
        var items: [PageCommand] = ModelsEngine.allCases.enumerated().map { i, e in
            PageCommand("Show \(e.title)", key: KeyEquivalent(Character(String(i + 1))), modifiers: [.command, .option]) { store.engine = e }
        }
        items.append(.divider)
        items.append(PageCommand("Download Ollama Model…", key: "d", modifiers: [.command, .shift]) {
            store.engine = .ollama; store.sheet = .ollamaDownload("")
        })
        items.append(PageCommand("Download from Hugging Face…") { store.sheet = .hfDownload("") })
        items.append(PageCommand("Deploy with vLLM…", key: "n", modifiers: [.command, .shift]) {
            store.engine = .vllm; store.sheet = .vllmDeploy("")
        })
        items.append(PageCommand("Deploy with TensorFold…") { store.engine = .tensorfold; store.sheet = .tfDeploy("") })
        items.append(PageCommand("Deploy on Server…", disabled: !store.hasServers) {
            store.sheet = .remoteDeploy(engine: store.engine == .ollama ? "ollama" : "vllm", model: "")
        })
        items.append(.divider)
        items.append(PageCommand("Hugging Face Token…") { store.sheet = .hfToken })
        items.append(PageCommand("Search Models", key: "f") { searchFocused = true })
        return PageCommands(menu: "Models", items: items)
    }

    // MARK: 表单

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
