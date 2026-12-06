import Foundation

// MARK: - /api/stats 的数据结构（字段都可选：服务器版本不同也能解码）

struct Stats: Decodable {
    var gpu: GPU?
    var mem: Mem?
    var cpu: CPU?
    var disk: Disk?
    var net: Net?
    var services: [Service]?
    var containers: [Container]?
    var vllm: [VLLM]?
    var tailscale: Tailscale?
    var hostname: String?
    var uptime: Double?
    var updates: Int?
    var desktop: Desktop?
    var screen: Screen?
    var boost: Boost?
    var modelsLoaded: [LoadedModel]?

    struct Desktop: Decodable { var active: Bool?; var control: Bool? }
    struct Screen: Decodable { var off: Bool?; var service: Bool? }
    struct Boost: Decodable { var service: Bool?; var on: Bool?; var pl1W: Double?; var socC: Double?; var action: String? }
    struct LoadedModel: Decodable, Identifiable { var name: String; var size: Double?; var id: String { name } }

    struct GPU: Decodable {
        var name: String?
        var util: Double?
        var temp: Double?
        var power: Double?
        var clock: Double?
        var clockMax: Double?
        var driver: String?
        var apps: [GPUApp]?
    }
    struct GPUApp: Decodable, Identifiable {
        var pid: String?
        var name: String?
        var user: String?
        var memMib: Double?
        var container: String?
        var id: String { pid ?? UUID().uuidString }
    }
    struct Mem: Decodable {
        var total: Double?
        var used: Double?
        var cached: Double?
        var swapTotal: Double?
        var swapUsed: Double?
    }
    struct CPU: Decodable {
        var util: Double?
        var cores: [Double]?
        var temp: Double?
        var load: [Double]?
        var count: Int?
    }
    struct Disk: Decodable {
        var total: Double?
        var used: Double?
        var read: Double?
        var write: Double?
    }
    struct Net: Decodable {
        var rx: Double?
        var tx: Double?
        var internet: Internet?
        var wifi: Wifi?
        var dev: String?
        struct Internet: Decodable { var ok: Bool?; var latency: Int? }
        struct Wifi: Decodable { var ssid: String?; var signal: Int? }
    }
    struct Service: Decodable, Identifiable {
        var name: String
        var ok: Bool?
        var tab: String?
        var open: String?
        var installed: Bool?
        var id: String { name }
    }
    struct Container: Decodable, Identifiable {
        var id: String
        var name: String?
        var image: String?
        var state: String?
        var status: String?
        var ports: [Int]?
    }
    struct VLLM: Decodable {
        var name: String?
        var model: String?
        var engine: String?
        var ports: [Int]?
    }
    struct Tailscale: Decodable {
        var state: String?
        var online: Int?
        var peers: Int?
    }
}

// MARK: - 客户端

enum SparkError: LocalizedError {
    case http(Int, String)
    var errorDescription: String? {
        switch self { case .http(let c, let m): return m.isEmpty ? "HTTP \(c)" : m }
    }
}

/// 连接 Spark Dashboard（默认经 Tailscale 的 HTTPS 地址）。写操作带 X-Spark: 1，和网页版一致。
struct SparkAPI {
    static let defaultURL = "https://spark.your-tailnet.ts.net"  // 真实地址在 设置 里填，存在本机偏好设置
    static var baseURL: URL {
        let s = UserDefaults.standard.string(forKey: "sparkURL") ?? defaultURL
        return URL(string: s.trimmingCharacters(in: .whitespaces)) ?? URL(string: defaultURL)!
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    /// 网页服务的地址（和网页版一致）：Open WebUI 走 Tailscale 的 8443 端口，Jupyter / VS Code 走 /open/ 跳转
    static func serviceURL(_ key: String) -> URL? {
        switch key {
        case "webui":
            var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            c?.port = 8443
            c?.path = "/"
            return c?.url
        case "jupyter": return url("/open/jupyter")
        case "code": return url("/open/code")
        default: return nil
        }
    }

    /// Spark 本机上某个端口的服务（模型 API 等）。这些端口只在 Spark 本机监听，从别的电脑访问需要经 SSH 转发，
    /// 所以界面上只显示端口并提供"复制地址"，不直接打开。
    static func localEndpoint(_ port: Int) -> String { "http://localhost:\(port)" }

    static func url(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)!.absoluteURL
    }

    static func get<T: Decodable>(_ path: String, as: T.Type = T.self) async throws -> T {
        let (data, resp) = try await session.data(from: url(path))
        try check(resp, data)
        return try decoder.decode(T.self, from: data)
    }

    @discardableResult
    static func post(_ path: String, _ body: [String: Any] = [:]) async throws -> Data {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Spark")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        try check(resp, data)
        return data
    }

    private static func check(_ resp: URLResponse, _ data: Data) throws {
        guard let h = resp as? HTTPURLResponse else { return }
        if !(200..<300).contains(h.statusCode) {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw SparkError.http(h.statusCode, msg ?? "")
        }
    }
}

// MARK: - 格式化

enum Fmt {
    static func bytes(_ v: Double?, digits: Int = 1) -> String {
        guard let v else { return "–" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var x = v, i = 0
        while x >= 1000 && i < units.count - 1 { x /= 1000; i += 1 }
        return String(format: "%.\(i < 2 ? 0 : digits)f %@", x, units[i])
    }
    /// 磁盘容量：和网页一样按 1024 进位（已用 / 总量 / 剩余在同一张卡片里必须同一口径）
    static func diskBytes(_ v: Double?) -> String {
        guard let v else { return "–" }
        let tb = 1_099_511_627_776.0, gb = 1_073_741_824.0
        return v >= tb ? String(format: "%.1f TB", v / tb) : String(format: "%.1f GB", v / gb)
    }
    static func gb(_ v: Double?) -> String {
        guard let v else { return "–" }
        return String(format: "%.1f", v / 1_073_741_824)  // 和网页版一致：GiB，显示为 GB
    }
    static func rate(_ v: Double?) -> String {
        guard let v else { return "–" }
        return bytes(v) + "/s"
    }
    static func uptime(_ s: Double?) -> String {
        guard let s else { return "" }
        let d = Int(s) / 86400, h = Int(s) % 86400 / 3600, m = Int(s) % 3600 / 60
        return d > 0 ? "\(d)d \(h)h \(m)m" : h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}
