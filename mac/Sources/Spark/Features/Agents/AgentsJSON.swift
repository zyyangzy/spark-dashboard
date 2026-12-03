import Foundation

/// 事件流里的消息格式各引擎不同、字段很多：用一个可 Sendable 的轻量 JSON 值来表示（像 JS 里的对象一样按 key 取值）。
enum AgentsJSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case num(Double)
    case str(String)
    case arr([AgentsJSON])
    case obj([String: AgentsJSON])

    // MARK: 解析

    static func parse(_ data: Data) -> AgentsJSON? {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return AgentsJSON(any: any)
    }

    static func parse(_ s: String) -> AgentsJSON? { parse(Data(s.utf8)) }

    init(any: Any) {
        switch any {
        case let s as String: self = .str(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .num(n.doubleValue) }
        case let a as [Any]: self = .arr(a.map(AgentsJSON.init(any:)))
        case let d as [String: Any]:
            var o = [String: AgentsJSON](minimumCapacity: d.count)
            for (k, v) in d { o[k] = AgentsJSON(any: v) }
            self = .obj(o)
        default: self = .null
        }
    }

    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .num(let n): return n == n.rounded() && abs(n) < 1e15 ? Int(n) as Any : n
        case .str(let s): return s
        case .arr(let a): return a.map(\.any)
        case .obj(let o): return o.mapValues(\.any)
        }
    }

    // MARK: 取值（缺失时返回 .null，链式访问不会崩）

    subscript(_ key: String) -> AgentsJSON {
        if case .obj(let o) = self { return o[key] ?? .null }
        return .null
    }

    subscript(_ i: Int) -> AgentsJSON {
        if case .arr(let a) = self, i >= 0, i < a.count { return a[i] }
        return .null
    }

    var string: String? {
        switch self {
        case .str(let s): return s
        case .num(let n): return n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
        default: return nil
        }
    }
    /// 只认字符串（不把数字转成字符串）
    var str: String? { if case .str(let s) = self { return s }; return nil }
    var double: Double? {
        switch self {
        case .num(let n): return n
        case .str(let s): return Double(s)
        default: return nil
        }
    }
    var int: Int? { double.map { Int($0) } }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [AgentsJSON] { if case .arr(let a) = self { return a }; return [] }
    var object: [String: AgentsJSON] { if case .obj(let o) = self { return o }; return [:] }
    var isNull: Bool { if case .null = self { return true }; return false }
    var isObject: Bool { if case .obj = self { return true }; return false }
    var isArray: Bool { if case .arr = self { return true }; return false }
    /// JS 的真值判断（用于 `x || y` 这种写法）
    var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .num(let n): return n != 0
        case .str(let s): return !s.isEmpty
        case .arr, .obj: return true
        }
    }

    func or(_ other: AgentsJSON) -> AgentsJSON { truthy ? self : other }

    /// 合并对象（JS 的 {...a, ...b}）
    func merging(_ other: [String: AgentsJSON]) -> AgentsJSON {
        var o = object
        for (k, v) in other { o[k] = v }
        return .obj(o)
    }

    // MARK: 序列化

    func serialized(pretty: Bool = false) -> String {
        let opts: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed] : [.withoutEscapingSlashes, .fragmentsAllowed]
        guard let d = try? JSONSerialization.data(withJSONObject: any, options: opts) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
}

// MARK: - 小工具

enum AgentsFmt {
    /// 1.2k / 3.4M
    static func n(_ v: Double?) -> String {
        guard let v else { return "–" }
        if v >= 1e6 { return String(format: "%.1fM", v / 1e6) }
        if v >= 1e3 { return String(format: "%.1fk", v / 1e3) }
        return String(Int(v))
    }

    static func dur(ms: Double?) -> String {
        guard let ms else { return "" }
        if ms < 1000 { return "\(Int(ms))ms" }
        if ms < 60000 { return String(format: "%.1fs", ms / 1000) }
        return "\(Int(ms / 60000))m \(Int((ms.truncatingRemainder(dividingBy: 60000) / 1000).rounded()))s"
    }

    static func size(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func ago(_ t: Double?) -> String {
        guard let t, t > 0 else { return "" }
        let d = Date().timeIntervalSince1970 - t
        if d < 60 { return String(localized: "Just now") }
        if d < 3600 { return "\(Int(d / 60))m" }
        if d < 86400 { return "\(Int(d / 3600))h" }
        let date = Date(timeIntervalSince1970: t)
        if d < 6 * 86400 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// 侧栏行尾的短时间（和网页一样）：now / 3m / 2h / 4d / Nov 24
    static func agoShort(_ t: Double?) -> String {
        guard let t, t > 0 else { return "" }
        let d = Date().timeIntervalSince1970 - t
        if d < 60 { return String(localized: "now") }
        if d < 3600 { return "\(Int(d / 60))m" }
        if d < 86400 { return "\(Int(d / 3600))h" }
        if d < 7 * 86400 { return "\(Int(d / 86400))d" }
        return Date(timeIntervalSince1970: t).formatted(.dateTime.month(.abbreviated).day())
    }

    /// 家目录换成 ~
    static func tilde(_ p: String?, home: String) -> String {
        guard let p else { return "" }
        if !home.isEmpty, p == home || p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
        return p
    }

    /// 路径的最后一段
    static func base(_ p: String?) -> String {
        guard let p, !p.isEmpty else { return "~" }
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        if s == "~" || s == "/" { return s }
        return s.split(separator: "/").last.map(String.init) ?? s
    }
}
