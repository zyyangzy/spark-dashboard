import SwiftUI

// MARK: - Models 页面的数据结构（对应 /api/ollama/*、/api/vllm/*、/api/tf/*、/api/hf/*、/api/jobs、/api/remote*）
// 字段尽量可选：服务器版本不同也能解码。

enum ModelsEngine: String, CaseIterable, Identifiable {
    case ollama, vllm, tensorfold
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ollama: "Ollama"
        case .vllm: "vLLM"
        case .tensorfold: "TensorFold"
        }
    }
}

struct ModelsOllamaModel: Decodable, Identifiable {
    var name: String
    var size: Double?
    var modified: String?
    var params: String?
    var quant: String?
    var family: String?
    var loaded: Bool?
    var vram: Double?
    var id: String { name }
    var isLoaded: Bool { loaded == true }
    // 排序键
    var sizeValue: Double { size ?? 0 }
    var paramsText: String { params ?? "" }
    var quantText: String { quant ?? "" }
    var familyText: String { family ?? "" }
    var loadedRank: Int { isLoaded ? 0 : 1 }
}

struct ModelsOllamaSearch: Decodable {
    var results: [ModelsOllamaResult]
    var more: Bool?
}

struct ModelsOllamaResult: Decodable, Identifiable {
    var name: String
    var desc: String?
    var caps: [String]?
    var sizes: [String]?
    var downloads: Double?
    var updated: String?
    var tags: Int?
    var id: String { name }
    var downloadsValue: Double { downloads ?? 0 }
}

struct ModelsOllamaTag: Decodable, Identifiable, Hashable {
    var tag: String
    var size: String?
    var ctx: String?
    var inputs: String?
    var id: String { tag }
}

struct ModelsContainer: Decodable, Identifiable {
    var id: String
    var name: String?
    var image: String?
    var state: String?
    var status: String?
    var created: Double?
    var ports: [Int]?
    var engine: String?
    var model: String?
    var ready: Bool?
    var toolsOk: Bool?       // vLLM 聊天模型是否带工具调用参数启动；nil = 不适用
    var toolsWhy: String?

    var isRunning: Bool { state == "running" }
    var lacksTools: Bool { toolsOk == false }
    var port: Int? { ports?.first }
    var endpoint: String { port.map { SparkAPI.localEndpoint($0) + "/v1" } ?? "–" }
    var modelText: String { model ?? name ?? id }
    var nameText: String { name ?? id }
    var statusRank: Int { !isRunning ? 2 : ready == true ? 0 : 1 }
}

struct ModelsVLLMStatus: Decodable {
    var image: String?
    var present: Bool?
    var deployments: [ModelsContainer]?
}

struct ModelsTFStatus: Decodable {
    var present: Bool?
    var pulling: Bool?
    var image: String?
    var memAvailable: Double?
    var weightsGib: Double?
    var reserveGib: Double?
    var recommended: String?
}

struct ModelsHFLocal: Decodable, Identifiable {
    var id: String
    var size: Double?
    var complete: Bool?
    var job: String?
    var engine: String?
    var downloading: Bool?
    var recipe: Bool?        // 有已保存的自定义部署配方
    var modified: Double?

    var hasRecipe: Bool { recipe == true }
    var isComplete: Bool { complete == true }
    var isDownloading: Bool { downloading == true }
    var isTensorFold: Bool { engine == "tensorfold" }
    var sizeValue: Double { size ?? 0 }
    var modifiedValue: Double { modified ?? 0 }
    var statusRank: Int { isDownloading ? 1 : isComplete ? 0 : job == "paused" ? 2 : 3 }
}

struct ModelsHFResult: Decodable, Identifiable {
    var id: String
    var params: Double?
    var dtypes: [String]?
    var downloads: Double?
    var likes: Double?
    var gated: Bool?
    var task: String?
    var library: String?
    var updated: String?
    var recommended: Bool?   // 只有 /api/tf/search 有

    var paramsValue: Double { params ?? 0 }
    var downloadsValue: Double { downloads ?? 0 }
    var likesValue: Double { likes ?? 0 }
    var updatedText: String { updated ?? "" }
    var taskText: String { task ?? "" }
}

struct ModelsJob: Decodable, Identifiable {
    var id: String
    var kind: String
    var name: String
    var status: String
    var persistent: Bool?
    var completed: Double?
    var total: Double?
    var attempt: Int?
    var error: String?
    var detail: String?
    var started: Double?
    var files: String?

    static let activeStates: Set<String> = ["running", "retrying", "interrupted"]
    var isActive: Bool { Self.activeStates.contains(status) }
    var fraction: Double? {
        guard let t = total, t > 0 else { return nil }
        return min(1, (completed ?? 0) / t)
    }
    var kindTitle: String {
        switch kind {
        case "ollama": "Ollama"
        case "hf": "Hugging Face"
        case "image": "Docker"
        default: kind
        }
    }
    var startedValue: Double { started ?? 0 }
    var fractionValue: Double { fraction ?? 0 }
}

struct ModelsRemote: Decodable, Identifiable {
    var id: String
    var server: String
    var engine: String
    var model: String
    var rport: Int?
    var lport: Int?
    var gpus: [Int]?
    var dir: String?
    var created: Double?
    var want: String?
    var state: String?
    var ready: Bool?
    var forward: Bool?
    var detail: String?
    var dl: Progress?
    struct Progress: Decodable { var completed: Double?; var total: Double? }

    var isStopped: Bool { state == "stopped" }
    var endpoint: String { lport.map { SparkAPI.localEndpoint($0) + "/v1" } ?? "–" }
    var gpuText: String { (gpus ?? []).map(String.init).joined(separator: ", ") }
    var stateText: String { state ?? "" }
    var fraction: Double? {
        guard let t = dl?.total, t > 0 else { return nil }
        return min(1, (dl?.completed ?? 0) / t)
    }
}

struct ModelsGPU: Decodable, Identifiable {
    var index: Int
    var name: String?
    var memTotal: Double?
    var memUsed: Double?
    var cc: Double?
    var util: Double?
    var status: String?
    var users: [String]?
    var id: Int { index }
}

struct ModelsServer: Decodable, Identifiable {
    var name: String
    var online: Bool?
    var available: Int?
    var total: Int?
    var gpus: [ModelsGPU]?
    var info: Info?
    struct Info: Decodable { var arch: String?; var docker: Bool? }
    var id: String { name }
    var isOnline: Bool { online == true }
    /// TensorFold 只能跑在 aarch64 + Docker 的机器上
    var cannotRunTensorFold: Bool { info.map { $0.arch != "aarch64" || $0.docker != true } ?? false }
}

struct ModelsSuggest: Decodable {
    var rport: Int?
    var lport: Int?
    var base: String?
    var gpus: [ModelsGPU]?
    var arch: String?
    var online: Bool?
}

/// GET/POST /api/vllm/recipe：一个已下载模型的部署配方（推荐值、已保存值、生效值）和编辑器需要的说明
struct ModelsRecipeView: Decodable {
    var model: String?
    var task: String?
    var recommended: ModelsRecipe?
    var saved: ModelsRecipe?
    var effective: ModelsRecipe?
    var fixes: [String]?
    var schema: Schema?
    var plan: Plan?
    var warn: Warn?
    var notes: [String]?
    var source: String?

    var isChat: Bool { task == "chat" }

    struct Schema: Decodable {
        var maxPos: Int?
        var hybrid: Bool?
        var tools: Tools?
        var reasoning: Reasoning?
        var thinking: Why?
        var multimodal: Multimodal?
        var kvDtypes: [String]?
        var prefixCaching: Bool?
        var speculative: Speculative?
        var gpuMemTextOnly: Double?
        struct Tools: Decodable { var parsers: [String]?; var recommended: String?; var why: String? }
        struct Reasoning: Decodable { var parsers: [String]?; var recommended: String? }
        struct Why: Decodable { var why: String? }
        struct Multimodal: Decodable { var modalities: [String]?; var limits: Bool? }
        struct Speculative: Decodable { var config: String?; var why: String? }
    }
    struct Warn: Decodable { var code: String?; var need: Double?; var avail: Double?; var stop: [String]? }
    struct Plan: Decodable {
        var weightsGb: Double?
        var draftGb: Double?
        var kvGb: Double?
        var overheadGb: Double?
        var needGb: Double?
        var totalGb: Double?
        var availGb: Double?
        var mmGb: Double?
        var mmWeightsGb: Double?
        var mmOverheadGb: Double?
        var kvTokens: Int?
        var kvPerToken: Double?
    }
}

struct ModelsRecipe: Decodable {
    var gpuMem: Double?
    var maxLen: Int?
    var maxNumSeqs: Int?
    var args: String?
    var env: [String: String]?
}

struct ModelsRecommend: Decodable { var args: String? }
struct ModelsLogs: Decodable { var logs: String? }
struct ModelsTokenState: Decodable { var set: Bool? }
struct ModelsGPUKill: Decodable { var how: String? }

/// /api/stats 里我们关心的部分（Ollama 是否卡在加载）
struct ModelsStatsLite: Decodable {
    var gpu: GPU?
    var mem: Mem?
    struct GPU: Decodable { var apps: [App]? }
    struct App: Decodable { var pid: String?; var user: String?; var memMib: Double? }
    struct Mem: Decodable { var total: Double? }
}

// MARK: - 网络：长超时（加载大模型、读模型 README 都可能超过 15 秒）

enum ModelsNet {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 660
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static func get<T: Decodable>(_ path: String, as: T.Type = T.self) async throws -> T {
        let (data, resp) = try await session.data(from: SparkAPI.url(path))
        try check(resp, data)
        return try SparkAPI.decoder.decode(T.self, from: data)
    }

    @discardableResult
    static func post(_ path: String, _ body: [String: Any] = [:]) async throws -> Data {
        var req = URLRequest(url: SparkAPI.url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Spark")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        try check(resp, data)
        return data
    }

    static func post<T: Decodable>(_ path: String, _ body: [String: Any], as: T.Type) async throws -> T {
        try SparkAPI.decoder.decode(T.self, from: try await post(path, body))
    }

    private static func check(_ resp: URLResponse, _ data: Data) throws {
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let msg = obj?["error"] as? String
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw SparkError.http(h.statusCode, msg ?? "")
        }
        if let msg { throw SparkError.http(200, msg) }   // 服务器有时 200 + {"error": ...}
    }

    static func q(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }
}

// MARK: - 格式化（和网页版一致：GiB 显示为 GB）

enum ModelsFmt {
    static func size(_ b: Double?) -> String {
        guard let b, b > 0 else { return "–" }
        if b >= 1_073_741_824 { return String(format: "%.1f GB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.0f MB", b / 1_048_576) }
        return String(format: "%.0f KB", b / 1024)
    }
    static func compact(_ n: Double?) -> String {
        guard let n else { return "–" }
        if n >= 1e9 { return String(format: "%.1fB", n / 1e9) }
        if n >= 1e6 { return String(format: "%.1fM", n / 1e6) }
        if n >= 1e3 { return String(format: "%.1fK", n / 1e3) }
        return String(Int(n))
    }
    static func params(_ p: Double?) -> String {
        guard let p, p > 0 else { return "–" }
        if p >= 1e9 { return String(format: p >= 1e10 ? "%.0fB" : "%.1fB", p / 1e9) }
        return String(format: "%.0fM", p / 1e6)
    }
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func date(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "–" }
        guard let d = iso.date(from: s) ?? ISO8601DateFormatter().date(from: s) else { return s }
        return d.formatted(date: .abbreviated, time: .omitted)
    }
    static func date(_ t: Double?) -> String {
        guard let t, t > 0 else { return "–" }
        return Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .omitted)
    }
    /// TensorFold 每个上下文的 KV 缓存（GiB），和网页版同一公式
    static func kvGib(_ ctx: Int) -> Int { Int((17888.0 * Double(ctx) / 1_073_741_824).rounded(.up)) }
    static func isFP4(_ model: String) -> Bool { model.range(of: "(nv|mx)?fp4", options: [.regularExpression, .caseInsensitive]) != nil }
}

// MARK: - 打开的网址（Open WebUI、API 文档、Hugging Face、ollama.com）

enum ModelsLinks {
    /// Open WebUI（唯一能从 Mac 直接打开的模型服务）；模型端口只在 Spark 本机监听，只提供"复制地址"
    static func chat(model: String) -> URL? {
        guard let u = SparkAPI.serviceURL("webui"), var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
        c.queryItems = [URLQueryItem(name: "model", value: model)]
        return c.url
    }
    static func huggingFace(_ repo: String) -> URL? { URL(string: "https://huggingface.co/" + repo) }
    static func ollamaLibrary(_ name: String) -> URL? { URL(string: "https://ollama.com/library/" + name) }
    static let hfTokens = URL(string: "https://huggingface.co/settings/tokens")!
    static let tfRecipe = URL(string: "https://github.com/MiaAI-Lab/Qwen3.8-Flash-Next-Single-DGX-Spark-TensorFold")!
}

@MainActor func modelsCopy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
    Toasts.shared.show("Copied \(s)")
}
