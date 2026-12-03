import SwiftUI

/// 弹出的表单（部署 / 下载 / 令牌 / 日志）
enum ModelsSheet: Identifiable {
    case ollamaDownload(String)          // 名字（可空，可带 :tag）
    case hfDownload(String)              // Hugging Face 仓库（可空）
    case vllmDeploy(String)              // 已下载的仓库（可空 = 自己选）；表单就是部署配方编辑器
    case vllmRecipe(String)              // 只查看 / 修改配方（主按钮是保存）
    case vllmRestart(model: String, id: String, name: String)   // 按配方重建运行中的部署（保留端口和模型名）
    case tfDeploy(String)
    case remoteDeploy(engine: String, model: String)   // model 为空 = 通用入口：自己选引擎、填模型
    case hfToken
    case logs(ModelsLogSource)

    var id: String {
        switch self {
        case .ollamaDownload(let n): "od-" + n
        case .hfDownload(let n): "hd-" + n
        case .vllmDeploy(let n): "vd-" + n
        case .vllmRecipe(let n): "vr-" + n
        case .vllmRestart(_, let id, _): "vx-" + id
        case .tfDeploy(let n): "td-" + n
        case .remoteDeploy(let e, let m): "rd-\(e)-\(m)"
        case .hfToken: "token"
        case .logs(let s): "logs-" + s.id
        }
    }
}

enum ModelsLogSource {
    case container(id: String, name: String)
    case remote(id: String)
    var id: String {
        switch self {
        case .container(let id, _): "c-" + id
        case .remote(let id): "r-" + id
        }
    }
    var title: String {
        switch self {
        case .container(_, let name): name
        case .remote(let id): id
        }
    }
}

/// 破坏性操作的确认
struct ModelsConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let button: String
    let action: () -> Void
}

enum ModelsHFTask: String, CaseIterable, Identifiable {
    case llm, text = "text-generation", vision = "image-text-to-text", all = ""
    var id: String { rawValue }
    var title: String {
        switch self {
        case .llm: "LLMs (Text + Vision)"
        case .text: "Text Only"
        case .vision: "Vision-Language"
        case .all: "All Tasks"
        }
    }
}

@MainActor @Observable
final class ModelsStore {
    // 导航
    var engine: ModelsEngine {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "modelsEngine") }
    }
    var sheet: ModelsSheet?
    var confirm: ModelsConfirmation?

    // 本机
    var ollama: [ModelsOllamaModel] = []
    var ollamaError: String?
    var ollamaLoaded = false
    var ollamaStuck: (pid: String, gb: Double)?
    var busyOllama: Set<String> = []     // 正在加载 / 卸载的模型
    var vllm: ModelsVLLMStatus?
    var vllmError: String?
    var tf: ModelsTFStatus?
    var hfLocal: [ModelsHFLocal] = []
    var hfLocalLoaded = false
    var hfTokenSet: Bool?
    var jobs: [ModelsJob] = []
    var remote: [ModelsRemote] = []
    var servers: [ModelsServer] = []
    var memTotal: Double = 120.2 * 1_073_741_824

    // 搜索
    var queries: [ModelsEngine: String] = [:]
    var hfTask: ModelsHFTask = .llm
    var ollamaResults: [ModelsOllamaResult] = []
    var ollamaPage = 1
    var ollamaMore = false
    var hfResults: [ModelsHFResult] = []
    var tfResults: [ModelsHFResult] = []
    var searching: Set<ModelsEngine> = []
    var searchError: [ModelsEngine: String] = [:]

    init() {
        let d = UserDefaults.standard
        engine = ModelsEngine(rawValue: d.string(forKey: "modelsTab") ?? d.string(forKey: "modelsEngine") ?? "") ?? .ollama
    }

    // MARK: 派生

    var onlineServers: [ModelsServer] { servers.filter(\.isOnline) }
    var hasServers: Bool { !onlineServers.isEmpty }
    var installedOllama: Set<String> { Set(ollama.map(\.name)) }
    var hfLocalIDs: Set<String> { Set(hfLocal.map(\.id)) }
    var vllmDeployments: [ModelsContainer] { (vllm?.deployments ?? []).filter { $0.engine != "tensorfold" } }
    var tfDeployments: [ModelsContainer] { (vllm?.deployments ?? []).filter { $0.engine == "tensorfold" } }
    var vllmLocal: [ModelsHFLocal] { hfLocal.filter { !$0.isTensorFold } }
    /// 已完成的 TensorFold 检查点，以及正在下载的同类仓库（名字含 Flash-Next）
    var tfLocal: [ModelsHFLocal] {
        hfLocal.filter { $0.isTensorFold || (!$0.isComplete && $0.id.range(of: "flash-next", options: .caseInsensitive) != nil) }
    }
    func remote(for engine: String) -> [ModelsRemote] { remote.filter { $0.engine == engine } }
    var vllmEngineJob: ModelsJob? { jobs.first { $0.kind == "image" && $0.status == "running" } }

    func query(_ e: ModelsEngine) -> String { queries[e, default: ""] }
    func queryBinding(_ e: ModelsEngine) -> Binding<String> {
        Binding(get: { self.queries[e, default: ""] }, set: { self.queries[e] = $0 })
    }

    // MARK: 读取

    func reload(_ e: ModelsEngine) async {
        async let a: Void = loadJobs()
        async let b: Void = loadRemote()
        async let c: Void = loadServers()
        switch e {
        case .ollama: await loadOllama()
        case .vllm: await loadVLLM()
        case .tensorfold: await loadTF()
        }
        _ = await (a, b, c)
    }

    func reloadAll() async {
        await loadOllama(); await loadVLLM(); await loadTF()
    }

    func loadOllama() async {
        do {
            ollama = try await ModelsNet.get("/api/ollama/models")
            ollamaError = nil
        } catch {
            ollama = []
            ollamaError = "Ollama is not running"
        }
        ollamaLoaded = true
        // Ollama 有模型进程在跑、但列表里没有已加载的模型 → 正在加载（可能卡住）
        if let s: ModelsStatsLite = try? await ModelsNet.get("/api/stats") {
            if let t = s.mem?.total { memTotal = t }
            if let r = s.gpu?.apps?.first(where: { $0.user == "ollama" }), let pid = r.pid, !ollama.contains(where: \.isLoaded) {
                ollamaStuck = (pid, (r.memMib ?? 0) / 1024)
            } else {
                ollamaStuck = nil
            }
        }
    }

    func loadVLLM() async {
        do {
            vllm = try await ModelsNet.get("/api/vllm/status")
            vllmError = nil
        } catch {
            vllmError = error.localizedDescription
        }
        await loadHFLocal()
        if let t: ModelsTokenState = try? await ModelsNet.get("/api/hf/token") { hfTokenSet = t.set }
    }

    func loadTF() async {
        async let s: ModelsTFStatus? = try? ModelsNet.get("/api/tf/status")
        async let v: ModelsVLLMStatus? = try? ModelsNet.get("/api/vllm/status")
        if let st = await s { tf = st }
        if let vs = await v { vllm = vs; vllmError = nil }
        await loadHFLocal()
    }

    func loadTFStatus() async {
        if let st: ModelsTFStatus = try? await ModelsNet.get("/api/tf/status") { tf = st }
    }

    func loadHFLocal() async {
        if let l: [ModelsHFLocal] = try? await ModelsNet.get("/api/hf/local") { hfLocal = l }
        hfLocalLoaded = true
    }

    private var runningJobs = 0
    func loadJobs() async {
        guard let j: [ModelsJob] = try? await ModelsNet.get("/api/jobs") else { return }
        jobs = j.sorted { $0.startedValue > $1.startedValue }
        let running = jobs.filter(\.isActive).count
        if running < runningJobs { Task { await reloadAll() } }   // 有任务刚结束，刷新列表
        runningJobs = running
    }

    func loadRemote() async {
        if let r: [ModelsRemote] = try? await ModelsNet.get("/api/remote") { remote = r }
    }

    func loadServers() async {
        if let s: [ModelsServer] = try? await ModelsNet.get("/api/servers") { servers = s }
    }

    // MARK: 搜索（网页版：输入停顿后自动搜索；空查询显示热门）

    func search(_ e: ModelsEngine, more: Bool = false) async {
        let q = query(e).trimmingCharacters(in: .whitespaces)
        searching.insert(e)
        defer { searching.remove(e) }
        do {
            switch e {
            case .ollama:
                let page = more ? ollamaPage + 1 : 1
                let d: ModelsOllamaSearch = try await ModelsNet.get("/api/ollama/search?q=\(ModelsNet.q(q))&page=\(page)")
                guard q == query(e).trimmingCharacters(in: .whitespaces) else { return }
                ollamaResults = more ? ollamaResults + d.results.filter { r in !ollamaResults.contains { $0.name == r.name } } : d.results
                ollamaPage = page
                ollamaMore = d.more == true
            case .vllm:
                let task = hfTask
                let r: [ModelsHFResult] = try await ModelsNet.get("/api/hf/search?q=\(ModelsNet.q(q))&task=\(ModelsNet.q(task.rawValue))")
                guard q == query(e).trimmingCharacters(in: .whitespaces), task == hfTask else { return }
                hfResults = r
            case .tensorfold:
                let r: [ModelsHFResult] = try await ModelsNet.get("/api/tf/search?q=\(ModelsNet.q(q))")
                guard q == query(e).trimmingCharacters(in: .whitespaces) else { return }
                tfResults = r
            }
            searchError[e] = nil
        } catch is CancellationError {
        } catch let e2 as URLError where e2.code == .cancelled {
        } catch {
            searchError[e] = "Search failed: " + error.localizedDescription
        }
    }

    // MARK: 写操作（结果用 Toast 显示）

    func ollamaLoad(_ name: String) {
        busyOllama.insert(name)
        Toasts.shared.show("Loading \(name)… large models can take a while", seconds: 60)
        perform("\(name) loaded and kept in memory") { [self] in
            defer { busyOllama.remove(name); Task { await loadOllama() } }
            try await ModelsNet.post("/api/ollama/load", ["name": name])
        }
    }

    func ollamaUnload(_ name: String) {
        busyOllama.insert(name)
        perform("\(name) unloaded") { [self] in
            defer { busyOllama.remove(name); Task { await loadOllama() } }
            try await ModelsNet.post("/api/ollama/unload", ["name": name])
        }
    }

    func ollamaDelete(_ name: String) {
        confirm = ModelsConfirmation(title: "Delete \(name)?", message: "The model is removed from disk. You can download it again later.", button: "Delete") { [self] in
            perform("Deleted \(name)") { [self] in
                defer { Task { await loadOllama() } }
                try await ModelsNet.post("/api/ollama/delete", ["name": name])
            }
        }
    }

    func stopOllamaRunner(_ pid: String) {
        confirm = ModelsConfirmation(title: "Stop Ollama's Model?", message: "Unloads the model Ollama is loading. If it is stuck, the Ollama service is restarted.", button: "Stop") { [self] in
            Toasts.shared.show("Working…", seconds: 15)
            Task {
                do {
                    let r: ModelsGPUKill = try await ModelsNet.post("/api/gpu/kill", ["pid": pid], as: ModelsGPUKill.self)
                    Toasts.shared.show(r.how == "restarted" ? "Ollama restarted — the stuck load is gone" : "Ollama model unloaded")
                } catch {
                    let msg = error.localizedDescription
                    Toasts.shared.show(msg == "NO_CONTROL" ? "Power control is not installed on Spark (install-power-control.sh)" : msg, error: true, seconds: 8)
                }
                try? await Task.sleep(for: .seconds(2))
                await loadOllama()
            }
        }
    }

    func ollamaPull(_ name: String) {
        perform("Download started: \(name)") { [self] in
            defer { Task { await loadJobs() } }
            try await ModelsNet.post("/api/ollama/pull", ["name": name])
        }
    }

    func hfDownload(_ repo: String) {
        Task {
            do {
                try await ModelsNet.post("/api/hf/download", ["repo": repo])
                Toasts.shared.show("Download started: \(repo)")
            } catch {
                let m = error.localizedDescription
                Toasts.shared.show(m.contains("already") ? "Already downloading" : m, error: true, seconds: 6)
            }
            await loadJobs()
            try? await Task.sleep(for: .seconds(1.5))
            await loadHFLocal()
        }
    }

    func hfDelete(_ repo: String) {
        confirm = ModelsConfirmation(title: "Delete \(repo)?", message: "The downloaded files are removed from Spark's disk.", button: "Delete") { [self] in
            perform("Deleted \(repo)") { [self] in
                defer { Task { await loadHFLocal() } }
                try await ModelsNet.post("/api/hf/delete", ["repo": repo])
            }
        }
    }

    func pullVLLMEngine() {
        guard let image = vllm?.image else { return }
        perform("Download started: \(image)") { [self] in
            defer { Task { await loadJobs(); try? await Task.sleep(for: .seconds(0.5)); await loadVLLM() } }
            try await ModelsNet.post("/api/vllm/pull-image", ["image": image])
        }
    }

    func prepareTF() {
        perform("Downloading the engine image… see Downloads.") { [self] in
            defer { Task { await loadJobs(); await loadTFStatus() } }
            try await ModelsNet.post("/api/tf/prepare")
        }
    }

    func container(_ c: ModelsContainer, _ action: String) {
        let done = ["start": "Started", "stop": "Stopped", "remove": "Removed"][action]
        let run = { [self] in
            if action != "remove" { Toasts.shared.show("Working…") }
            perform(done) { [self] in
                defer { Task { await loadVLLM() } }
                try await ModelsNet.post("/api/docker/action", ["id": c.id, "action": action])
            }
        }
        if action == "remove" {
            confirm = ModelsConfirmation(title: "Remove \(c.nameText)?", message: "The container is stopped and removed. Volumes and downloaded models are kept.", button: "Remove", action: run)
        } else {
            run()
        }
    }

    func remoteAction(_ r: ModelsRemote, _ action: String) {
        let run = { [self] in
            perform("Working…") { [self] in
                defer { Task { await loadRemote() } }
                try await ModelsNet.post("/api/remote/action", ["id": r.id, "action": action])
            }
        }
        if action == "remove" {
            confirm = ModelsConfirmation(title: "Remove \(r.model) from \(r.server)?", message: "The deployment is stopped and removed. Downloaded files stay on the server.", button: "Remove", action: run)
        } else {
            run()
        }
    }

    func jobAction(_ j: ModelsJob, _ action: String) {
        perform(nil) { [self] in
            defer { Task { await loadJobs() } }
            try await ModelsNet.post("/api/jobs/" + action, ["id": j.id])
        }
    }

    /// 能否按配方重建：本机 vLLM 部署，且模型还在本机的 Hugging Face 缓存里
    func canRestartWithRecipe(_ c: ModelsContainer) -> Bool {
        c.engine != "tensorfold" && c.model.map { m in vllmLocal.contains { $0.id == m && $0.isComplete } } == true
    }

    func restartWithRecipe(_ c: ModelsContainer) {
        guard let m = c.model else { return }
        sheet = .vllmRestart(model: m, id: c.id, name: c.nameText)
    }

    /// 截图 / 调试：open Spark.app --args -modelsSheet deploy [-modelsSheetModel org/repo]
    /// （只打开表单、读取配方，不会部署或保存）
    func openDebugSheet() {
        let d = UserDefaults.standard
        guard let s = d.string(forKey: "modelsSheet") else { return }
        // 截图用：-modelsSheetAppearance dark / light（只影响这次运行）
        if let a = d.string(forKey: "modelsSheetAppearance") {
            NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
        }
        let pick = d.string(forKey: "modelsSheetModel").flatMap { m in vllmLocal.first { $0.id == m } } ?? vllmLocal.first(where: \.isComplete)
        switch s {
        case "ollama": sheet = .ollamaDownload("qwen3")
        case "hf": sheet = .hfDownload("Qwen/Qwen3-8B")
        case "deploy": sheet = .vllmDeploy(pick?.id ?? "")
        case "recipe": sheet = .vllmRecipe(pick?.id ?? "")
        case "restart": if let c = vllmDeployments.first(where: canRestartWithRecipe) { restartWithRecipe(c) }
        case "tf": sheet = .tfDeploy(tf?.recommended ?? "")
        case "remote": sheet = .remoteDeploy(engine: "vllm", model: "")
        case "token": sheet = .hfToken
        case "logs": if let c = vllm?.deployments?.first { sheet = .logs(.container(id: c.id, name: c.nameText)) }
        case "confirm": if let m = hfLocal.first { hfDelete(m.id) }
        default: break
        }
    }
}
