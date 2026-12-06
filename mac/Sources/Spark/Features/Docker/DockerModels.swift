import SwiftUI

// MARK: - Docker 数据（对应 server.py 的 /api/docker/* 返回）

struct DockerContainer: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var image: String
    var state: String
    var status: String
    var created: Double
    var ports: [Int]

    var isRunning: Bool { state == "running" }
    var createdDate: Date { Date(timeIntervalSince1970: created) }
    /// 端口列排序用（没有端口的排在最后）
    var portSortKey: Int { ports.first ?? Int.max }

    /// 状态颜色：运行中 = 绿；异常退出 = 红（0/137/143 是正常停止，和网页一致）；暂停/重启中 = 橙；其它（正常退出、已创建）= 灰
    var statusState: StatusLabel.State {
        switch state {
        case "running": return .ok
        case "paused", "restarting": return .warn
        case "dead": return .bad
        case "exited":
            if let r = status.range(of: #"Exited \((\d+)\)"#, options: .regularExpression),
               let code = Int(status[r].filter(\.isNumber)), ![0, 137, 143].contains(code) { return .bad }   // 137/143 = docker stop（SIGKILL/SIGTERM），算正常停止
            return .off
        default: return .off
        }
    }
}

struct DockerImage: Decodable, Identifiable, Hashable {
    var id: String
    var fullId: String?
    var tags: [String]
    var size: Double
    var created: Double
    var used: Bool

    /// 名称列只显示 repo:tag（按 digest 的引用很长，放在悬停提示里）
    var namedTags: [String] { let t = tags.filter { !$0.contains("@") }; return t.isEmpty ? tags : t }
    var displayName: String { namedTags.first ?? "<none>" }
    var allTags: String { tags.isEmpty ? "<none>" : namedTags.joined(separator: ", ") }
    var createdDate: Date { Date(timeIntervalSince1970: created) }
    var usedRank: Int { used ? 0 : 1 }
}

struct DockerVolume: Decodable, Identifiable, Hashable {
    var name: String
    var driver: String?
    var mount: String?
    var created: String?

    var id: String { name }
    var driverText: String { driver ?? "–" }
    var mountText: String { mount ?? "–" }
    var createdDate: Date? { created.flatMap { try? Date($0, strategy: .iso8601) } }
    var createdSortKey: Double { createdDate?.timeIntervalSince1970 ?? 0 }
}

/// /api/servers 里我们只关心"哪些远程服务器没有 Docker"
struct DockerServerInfo: Decodable {
    var name: String
    var info: Info?
    struct Info: Decodable { var docker: Bool? }
}

enum DockerTab: String, CaseIterable, Identifiable {
    case containers, images, volumes
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .containers: "Containers"
        case .images: "Images"
        case .volumes: "Volumes"
        }
    }
}

// MARK: - 网络请求（写操作可能很慢：停止容器、首次运行时拉镜像，所以用单独的长超时会话）

enum DockerAPI {
    static let longSession: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 3600
        c.timeoutIntervalForResource = 24 * 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private static func request(_ path: String, _ body: [String: Any]) throws -> URLRequest {
        var req = URLRequest(url: SparkAPI.url(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 3600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Spark")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    private static func errorMessage(_ data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
    }

    @discardableResult
    static func post(_ path: String, _ body: [String: Any] = [:]) async throws -> Data {
        let (data, resp) = try await longSession.data(for: request(path, body))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if let msg = errorMessage(data) { throw SparkError.http(code, msg) }
        if !(200..<300).contains(code) { throw SparkError.http(code, "") }
        return data
    }

    struct PullEvent: Decodable {
        var status: String?
        var completed: Double?
        var total: Double?
        var error: String?
    }

    /// /api/docker/pull 返回 NDJSON 流：每行一个进度事件
    static func pull(_ image: String, onEvent: @MainActor (PullEvent) -> Void) async throws {
        let (bytes, resp) = try await longSession.bytes(for: request("/api/docker/pull", ["image": image]))
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw SparkError.http(h.statusCode, "")
        }
        for try await line in bytes.lines {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty,
                  let ev = try? JSONDecoder().decode(PullEvent.self, from: Data(line.utf8)) else { continue }
            await onEvent(ev)
        }
    }

    /// 容器端口只在 Spark 本机监听，Mac 上打不开；唯一例外是 Open WebUI（Spark 单独对外提供）
    static func webURL(for c: DockerContainer) -> URL? {
        guard c.isRunning, c.image.contains("open-webui") || c.name == "open-webui" else { return nil }
        return SparkAPI.serviceURL("webui")
    }

    @MainActor static func copyEndpoint(_ port: Int) {
        DockerPasteboard.copy(SparkAPI.localEndpoint(port))
        Toasts.shared.show(String(localized: "Copied"))
    }
}

// MARK: - 数据仓库（全局一份：切换页面后拉取进度仍在）

@MainActor @Observable
final class DockerStore {
    static let shared = DockerStore()

    var containers: [DockerContainer] = []
    var images: [DockerImage] = []
    var volumes: [DockerVolume] = []
    var loaded: Set<DockerTab> = []
    var errors: [DockerTab: String] = [:]
    var serversWithoutDocker: [String] = []
    var pull: Pull?

    struct Pull: Equatable {
        var image: String
        var status = String(localized: "Starting…")
        var completed: Double = 0
        var total: Double = 0
        var error: String?
        var done = false
        var fraction: Double? { total > 0 ? min(completed / total, 1) : nil }
    }

    var pulling: Bool { pull.map { !$0.done && $0.error == nil } ?? false }

    func load(_ tab: DockerTab) async {
        do {
            switch tab {
            case .containers:
                let v: [DockerContainer] = try await SparkAPI.get("/api/docker/containers")
                if v != containers { containers = v }
            case .images:
                let v: [DockerImage] = try await SparkAPI.get("/api/docker/images")
                if v != images { images = v }
            case .volumes:
                let v: [DockerVolume] = try await SparkAPI.get("/api/docker/volumes")
                if v != volumes { volumes = v }
            }
            if errors[tab] != nil { errors[tab] = nil }
        } catch is CancellationError {
            return
        } catch let e as URLError where e.code == .cancelled {
            return
        } catch {
            errors[tab] = error.localizedDescription
        }
        if !loaded.contains(tab) { loaded.insert(tab) }
    }

    func loadServers() async {
        guard let s: [DockerServerInfo] = try? await SparkAPI.get("/api/servers") else { return }
        let names = s.filter { $0.info != nil && $0.info?.docker != true }.map(\.name)
        if names != serversWithoutDocker { serversWithoutDocker = names }
    }

    // MARK: 写操作

    func containerAction(_ action: String, _ items: [DockerContainer]) {
        guard !items.isEmpty else { return }
        let done: String
        switch action {
        case "start": done = String(localized: "Started")
        case "stop": done = String(localized: "Stopped")
        case "restart": done = String(localized: "Restarted")
        default: done = String(localized: "Removed")
        }
        if action != "remove" { Toasts.shared.show(String(localized: "Working…")) }
        perform(items.count == 1 ? "\(done): \(items[0].name)" : "\(done): \(items.count)") {
            defer { Task { await self.load(.containers) } }
            for c in items { try await DockerAPI.post("/api/docker/action", ["id": c.id, "action": action]) }
        }
    }

    func removeImages(_ items: [DockerImage]) {
        perform(String(localized: "Image deleted")) {
            defer { Task { await self.load(.images) } }
            for i in items { try await DockerAPI.post("/api/docker/image-remove", ["id": i.id]) }
        }
    }

    func removeVolumes(_ items: [DockerVolume]) {
        perform(String(localized: "Volume deleted")) {
            defer { Task { await self.load(.volumes) } }
            for v in items { try await DockerAPI.post("/api/docker/volume-remove", ["name": v.name]) }
        }
    }

    func prune() {
        perform(String(localized: "Dangling images removed")) {
            defer { Task { await self.load(.images) } }
            try await DockerAPI.post("/api/docker/prune")
        }
    }

    func startPull(_ image: String) {
        let image = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty, !pulling else { return }
        pull = Pull(image: image)
        Task {
            do {
                try await DockerAPI.pull(image) { ev in
                    guard var p = self.pull, p.image == image else { return }
                    if let e = ev.error { p.error = e }
                    else if ev.status == "success" { p.done = true; p.status = String(localized: "Done") }
                    else {
                        if let s = ev.status { p.status = s }
                        if let c = ev.completed { p.completed = c }
                        if let t = ev.total { p.total = t }
                    }
                    self.pull = p
                }
                if pull?.done != true && pull?.error == nil { pull?.error = String(localized: "The pull ended unexpectedly.") }
            } catch {
                pull?.error = error.localizedDescription
            }
            if let p = pull, p.image == image {
                if let e = p.error {
                    Toasts.shared.show("\(image): \(e)", error: true, seconds: 6)
                } else {
                    Toasts.shared.show(String(localized: "\(image) pulled"))
                    await load(.images)
                    try? await Task.sleep(for: .seconds(4))
                    if pull == p { pull = nil }
                }
            }
        }
    }
}

// MARK: - 界面状态（选中项、弹窗、确认框）

enum DockerConfirm: Identifiable {
    case stop([DockerContainer])
    case removeContainers([DockerContainer])
    case removeImages([DockerImage])
    case removeVolumes([DockerVolume])
    case prune

    var id: String {
        switch self {
        case .stop(let c): "stop" + c.map(\.id).joined()
        case .removeContainers(let c): "rmc" + c.map(\.id).joined()
        case .removeImages(let i): "rmi" + i.map(\.id).joined()
        case .removeVolumes(let v): "rmv" + v.map(\.id).joined()
        case .prune: "prune"
        }
    }

    private static func names(_ n: [String]) -> String {
        n.count == 1 ? "“\(n[0])”" : String(localized: "\(n.count) items")
    }

    var title: String {
        switch self {
        case .stop(let c): String(localized: "Stop \(Self.names(c.map(\.name)))?")
        case .removeContainers(let c): String(localized: "Remove \(Self.names(c.map(\.name)))?")
        case .removeImages(let i): String(localized: "Delete \(Self.names(i.map(\.displayName)))?")
        case .removeVolumes(let v): String(localized: "Delete \(Self.names(v.map(\.name)))?")
        case .prune: String(localized: "Remove Dangling Images?")
        }
    }

    var message: String {
        switch self {
        case .stop: String(localized: "Anything running in the container, such as a model server, stops responding.")
        case .removeContainers: String(localized: "The container is stopped and deleted. Its volumes are kept.")
        case .removeImages: String(localized: "Containers that still use the image keep working, but you'll need to pull it again to create new ones.")
        case .removeVolumes: String(localized: "Its data is lost permanently.")
        case .prune: String(localized: "Untagged images that no container uses are deleted to free disk space.")
        }
    }

    var button: String {
        switch self {
        case .stop: String(localized: "Stop")
        case .removeContainers: String(localized: "Remove")
        case .removeImages, .removeVolumes: String(localized: "Delete")
        case .prune: String(localized: "Remove")
        }
    }
}

@MainActor @Observable
final class DockerUI {
    var tab: DockerTab = .containers
    var containerSelection = Set<DockerContainer.ID>()
    var imageSelection = Set<DockerImage.ID>()
    var volumeSelection = Set<DockerVolume.ID>()
    var search = ""
    var confirm: DockerConfirm?
    var logs: DockerContainer?
    var showRun = false
    var runImage = ""
    var showPull = false

    func run(image: String = "") {
        runImage = image
        showRun = true
    }
}

enum DockerPasteboard {
    @MainActor static func copy(_ s: String) { Clipboard.copy(s) }
}
