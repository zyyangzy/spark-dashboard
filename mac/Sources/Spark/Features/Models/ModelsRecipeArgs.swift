import Foundation

// MARK: - vLLM 参数原文 <-> 配方开关
// 与 server.py 的 args_items / arg_get / arg_set / recipe_options / apply_options、index.html 的 recipeParse / recipeApply
// 同一套规则：开关直接读写参数原文里对应的参数，所以「高级」里的参数原文和开关始终一致。

enum VLLMArgs {
    /// 一个参数：name 为 nil 表示孤立的值（原样保留）；value 为 nil 表示无值参数
    struct Item: Equatable {
        var name: String?
        var value: String?
    }

    /// 参数值：无值参数（开）、--no-xxx（关）、带值
    enum Value: Equatable {
        case on, off
        case text(String)
        var string: String? { if case .text(let s) = self { s } else { nil } }
    }

    // MARK: shell 分词 / 引号（POSIX shlex 的常用子集）

    static func split(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var has = false
        var quote: Character?
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            defer { i += 1 }
            if quote == "'" {
                if c == "'" { quote = nil } else { cur.append(c) }
                continue
            }
            if quote == "\"" {
                if c == "\"" {
                    quote = nil
                } else if c == "\\", i + 1 < chars.count, "\"\\$`".contains(chars[i + 1]) {
                    i += 1
                    cur.append(chars[i])
                } else {
                    cur.append(c)
                }
                continue
            }
            if c == "'" || c == "\"" { quote = c; has = true; continue }
            if c == "\\" && i + 1 < chars.count { i += 1; cur.append(chars[i]); has = true; continue }
            if c.isWhitespace {
                if has { out.append(cur); cur = ""; has = false }
                continue
            }
            cur.append(c)
            has = true
        }
        if has { out.append(cur) }
        return out
    }

    static func quote(_ v: String) -> String {
        if v.range(of: #"^[A-Za-z0-9_@%+=:,./-]+$"#, options: .regularExpression) != nil { return v }
        return "'" + v.replacingOccurrences(of: "'", with: #"'"'"'"#) + "'"
    }

    static func isFlag(_ tk: String) -> Bool {
        tk.count > 1 && tk.hasPrefix("-") && tk.range(of: #"^-[\d.]+(e-?\d+)?$"#, options: .regularExpression) == nil
    }

    /// --speculative_config.method=x -> --speculative-config
    static func base(_ name: String) -> String {
        let n = name.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        let b = n.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? n
        return b.replacingOccurrences(of: "_", with: "-")
    }

    static func neg(_ base: String) -> String { "--no-" + base.dropFirst(2) }

    // MARK: 原文 <-> 参数列表

    static func items(_ text: String) -> [Item] {
        let tk = split(text)
        var out: [Item] = []
        var i = 0
        while i < tk.count {
            let x = tk[i]
            if !isFlag(x) {
                out.append(Item(name: nil, value: x))
            } else if x.hasPrefix("--"), let eq = x.firstIndex(of: "=") {
                out.append(Item(name: String(x[..<eq]), value: String(x[x.index(after: eq)...])))
            } else if i + 1 < tk.count && !isFlag(tk[i + 1]) {
                out.append(Item(name: x, value: tk[i + 1]))
                i += 1
            } else {
                out.append(Item(name: x, value: nil))
            }
            i += 1
        }
        return out
    }

    static func text(_ items: [Item]) -> String {
        items.map { it in
            guard let n = it.name else { return quote(it.value ?? "") }
            return it.value.map { "\(n) \(quote($0))" } ?? n
        }
        .joined(separator: " ")
    }

    /// 最后一次出现的值；--no-xxx 为 .off；没有为 nil（不含点号写法）
    static func get(_ items: [Item], _ b: String) -> Value? {
        var out: Value?
        for it in items {
            guard let n = it.name, !(n.split(separator: "=", maxSplits: 1).first ?? "").contains(".") else { continue }
            let nb = base(n)
            if nb == b { out = it.value.map { .text($0) } ?? .on } else if nb == neg(b) { out = .off }
        }
        return out
    }

    /// nil 删除；已有同名参数时原位替换
    static func set(_ items: inout [Item], _ b: String, _ val: Value?) {
        let hit = { (it: Item) -> Bool in it.name.map { [b, neg(b)].contains(base($0)) } ?? false }
        let pos = items.firstIndex(where: hit)
        items.removeAll(where: hit)
        guard let val else { return }
        let new: Item = switch val {
        case .on: Item(name: b, value: nil)
        case .off: Item(name: neg(b), value: nil)
        case .text(let s): Item(name: b, value: s)
        }
        items.insert(new, at: min(pos ?? items.count, items.count))
    }

    /// JSON 参数（含点号写法 --x.key value）合并成字典；解析不了的忽略
    static func json(_ items: [Item], _ b: String) -> [String: Any] {
        var out: [String: Any] = [:]
        for it in items {
            guard let n = it.name, base(n) == b else { continue }
            let key = n.split(separator: "=", maxSplits: 1).first.map(String.init) ?? n
            if let dot = key.firstIndex(of: ".") {
                let sub = String(key[key.index(after: dot)...])
                if let v = it.value {
                    out[sub] = (try? JSONSerialization.jsonObject(with: Data(v.utf8), options: .fragmentsAllowed)) ?? v
                } else {
                    out[sub] = true
                }
            } else if let v = it.value, !v.isEmpty,
                      let d = (try? JSONSerialization.jsonObject(with: Data(v.utf8))) as? [String: Any] {
                out.merge(d) { _, new in new }
            }
        }
        return out
    }

    static func compactJSON(_ d: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// JSON 布尔值（区分 false 和 0）
    static func bool(_ v: Any?) -> Bool? {
        if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? n.boolValue : nil }
        return v as? Bool
    }

    // MARK: 配方开关

    struct Options: Equatable {
        var tools = false
        var toolParser: String?
        var reasoningParser: String?
        var multimodal = true
        var mmLimits: [String: String] = [:]
        var thinking = true
        var kvCacheDtype = "auto"
        var prefixCaching = true
        var speculative: String?
    }

    static func parse(_ text: String) -> Options {
        let it = items(text)
        let lim = json(it, "--limit-mm-per-prompt")
        let kw = json(it, "--default-chat-template-kwargs")
        let spec = json(it, "--speculative-config")
        var o = Options()
        o.tools = get(it, "--enable-auto-tool-choice") == .on
        o.toolParser = get(it, "--tool-call-parser")?.string
        o.reasoningParser = get(it, "--reasoning-parser")?.string
        o.multimodal = get(it, "--language-model-only") != .on
        for (k, v) in lim {
            let count = (v as? [String: Any])?["count"] ?? v
            if let n = count as? NSNumber, bool(n) == nil { o.mmLimits[k] = n.stringValue } else if let s = count as? String { o.mmLimits[k] = s }
        }
        o.thinking = bool(kw["enable_thinking"]) != false
        o.kvCacheDtype = get(it, "--kv-cache-dtype")?.string ?? "auto"
        o.prefixCaching = get(it, "--enable-prefix-caching") != .off
        o.speculative = spec.isEmpty ? nil : compactJSON(spec)
        return o
    }

    /// 要改的开关；nil = 不动。字符串 "" 表示去掉该参数。
    struct Patch {
        var toolParser: String?
        var tools: Bool?
        var reasoningParser: String?
        var multimodal: Bool?
        var mmLimits: [String: Int]?
        var thinking: Bool?
        var kvCacheDtype: String?
        var prefixCaching: Bool?
        var speculative: String?
    }

    static func apply(_ args: String, _ p: Patch) -> String {
        var it = items(args)
        if let tp = p.toolParser { set(&it, "--tool-call-parser", tp.isEmpty ? nil : .text(tp)) }
        if let t = p.tools { set(&it, "--enable-auto-tool-choice", t ? .on : nil) }
        if let rp = p.reasoningParser { set(&it, "--reasoning-parser", rp.isEmpty ? nil : .text(rp)) }
        if let mm = p.multimodal { set(&it, "--language-model-only", mm ? nil : .on) }
        if p.mmLimits != nil || p.multimodal == false {
            let lim = p.mmLimits ?? [:]
            set(&it, "--limit-mm-per-prompt", !lim.isEmpty && p.multimodal != false ? .text(compactJSON(lim)) : nil)
        }
        if let th = p.thinking {
            var kw = json(it, "--default-chat-template-kwargs")
            if th { kw["enable_thinking"] = nil } else { kw["enable_thinking"] = false }
            set(&it, "--default-chat-template-kwargs", kw.isEmpty ? nil : .text(compactJSON(kw)))
        }
        if let kv = p.kvCacheDtype { set(&it, "--kv-cache-dtype", kv.isEmpty || kv == "auto" ? nil : .text(kv)) }
        if let pc = p.prefixCaching {
            let cur = get(it, "--enable-prefix-caching")
            set(&it, "--enable-prefix-caching", pc ? (cur == .on ? .on : nil) : .off)
        }
        if let sp = p.speculative { set(&it, "--speculative-config", sp.isEmpty ? nil : .text(sp)) }
        return text(it)
    }
}
