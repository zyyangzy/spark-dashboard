import Foundation
import Observation

/// 每 2 秒拉一次 /api/stats；保留最近 90 个点画折线。窗口和菜单栏共用同一个实例。
@MainActor @Observable
final class StatsStore {
    static let shared = StatsStore()

    var stats: Stats?
    var error: String?
    var lastUpdate: Date?
    var gpuHistory: [Double] = []
    var cpuHistory: [Double] = []
    var rxHistory: [Double] = []
    var txHistory: [Double] = []

    private var task: Task<Void, Never>?
    private let keep = 90

    private init() {}

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refresh() async {
        do {
            let s: Stats = try await SparkAPI.get("/api/stats")
            stats = s
            error = nil
            lastUpdate = .now
            push(&gpuHistory, s.gpu?.util ?? 0)
            push(&cpuHistory, s.cpu?.util ?? 0)
            push(&rxHistory, s.net?.rx ?? 0)
            push(&txHistory, s.net?.tx ?? 0)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func push(_ a: inout [Double], _ v: Double) {
        a.append(v)
        if a.count > keep { a.removeFirst(a.count - keep) }
    }

    // MARK: 统一内存分段（签名元素）：各模型占用 → 其它程序 → 缓存 → 空闲

    struct Segment: Identifiable {
        let id: String
        let name: String
        let bytes: Double
        let kind: Kind
        enum Kind { case model, other, cache, free }
    }

    var memorySegments: [Segment] {
        guard let m = stats?.mem, let total = m.total, let used = m.used else { return [] }
        var models: [String: Double] = [:]
        let containers = stats?.containers ?? []
        for app in stats?.gpu?.apps ?? [] {
            let mem = (app.memMib ?? 0) * 1_048_576
            guard mem > 0 else { continue }
            let name: String
            if let cid = app.container, let c = containers.first(where: { $0.id.hasPrefix(cid) || cid.hasPrefix($0.id) }) {
                name = c.name ?? cid
            } else {
                name = app.name ?? "GPU app"
            }
            models[name, default: 0] += mem
        }
        let modelTotal = models.values.reduce(0, +)
        var segs = models.sorted { $0.value > $1.value }.map { Segment(id: "m-" + $0.key, name: $0.key, bytes: $0.value, kind: .model) }
        let cache = m.cached ?? 0
        segs.append(Segment(id: "other", name: "Other apps", bytes: max(0, used - modelTotal), kind: .other))
        segs.append(Segment(id: "cache", name: "Cache", bytes: cache, kind: .cache))
        segs.append(Segment(id: "free", name: "Free", bytes: max(0, total - used - cache), kind: .free))
        return segs
    }
}
