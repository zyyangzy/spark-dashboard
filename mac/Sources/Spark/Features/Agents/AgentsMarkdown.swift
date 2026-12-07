import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Markdown（块级自己解析；行内交给 AttributedString(markdown:)；代码块单独渲染）

extension Agents {
    enum MD {
        struct ListItem {
            let marker: String
            let text: AttributedString
            let children: [Node]
        }

        enum Node {
            case heading(Int, AttributedString)
            case paragraph(AttributedString)
            case code(lang: String, code: String)
            case list(ordered: Bool, items: [ListItem])
            case quote([Node])
            case table(header: [AttributedString], rows: [[AttributedString]])
            case rule
            case math(String)
            /// 独占一行的图片 ![说明](网址或路径)
            case image(alt: String, src: String)
        }

        static let fileScheme = "spark-agents-file"

        // MARK: 块级解析（移植自网页版 mdInner）

        static func parse(_ src: String) -> [Node] {
            let lines = src.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
            var out: [Node] = []
            var para: [String] = []
            var i = 0
            func flush() {
                if !para.isEmpty { out.append(.paragraph(inline(para.joined(separator: "\n")))); para.removeAll() }
            }
            while i < lines.count {
                let l = lines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                // 代码块
                if let fence = fenceStart(t) {
                    flush()
                    let lang = String(t.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                    var buf: [String] = []
                    i += 1
                    while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { buf.append(lines[i]); i += 1 }
                    i += 1
                    let code = buf.joined(separator: "\n")
                    if ["math", "latex", "tex", "katex"].contains(lang.lowercased()) { out.append(.math(code)) }
                    else { out.append(.code(lang: lang.split(separator: " ").first.map(String.init) ?? "", code: code)) }
                    continue
                }
                if t.isEmpty { flush(); i += 1; continue }
                // $$ 公式块（独占几行）
                if t.hasPrefix("$$") {
                    flush()
                    var buf = [String(t.dropFirst(2))]
                    if t.count > 2 && t.hasSuffix("$$") && t.count >= 4 {
                        out.append(.math(String(t.dropFirst(2).dropLast(2)))); i += 1; continue
                    }
                    i += 1
                    while i < lines.count {
                        let x = lines[i].trimmingCharacters(in: .whitespaces)
                        if x.hasSuffix("$$") { buf.append(String(x.dropLast(2))); i += 1; break }
                        buf.append(lines[i]); i += 1
                    }
                    out.append(.math(buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
                    continue
                }
                // \[ … \] 公式块
                if t.hasPrefix("\\[") {
                    flush()
                    var buf = [String(t.dropFirst(2))]
                    if t.hasSuffix("\\]") && t.count >= 4 {
                        out.append(.math(String(t.dropFirst(2).dropLast(2)))); i += 1; continue
                    }
                    i += 1
                    while i < lines.count {
                        let x = lines[i].trimmingCharacters(in: .whitespaces)
                        if x.hasSuffix("\\]") { buf.append(String(x.dropLast(2))); i += 1; break }
                        buf.append(lines[i]); i += 1
                    }
                    out.append(.math(buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
                    continue
                }
                // 独占一行的图片
                if t.hasPrefix("!["), let m = imageLine(t) {
                    flush()
                    out.append(.image(alt: m.alt, src: m.src))
                    i += 1; continue
                }
                // 标题
                if l.hasPrefix("#") {
                    let hashes = l.prefix { $0 == "#" }.count
                    if hashes <= 6, l.dropFirst(hashes).first == " " {
                        flush()
                        out.append(.heading(hashes, inline(String(l.dropFirst(hashes + 1)))))
                        i += 1; continue
                    }
                }
                // 分隔线
                if isRule(t) { flush(); out.append(.rule); i += 1; continue }
                // 引用
                if t.hasPrefix(">") {
                    flush()
                    var buf: [String] = []
                    while i < lines.count {
                        let x = lines[i].trimmingCharacters(in: .whitespaces)
                        guard x.hasPrefix(">") else { break }
                        var y = x.dropFirst()
                        if y.first == " " { y = y.dropFirst() }
                        buf.append(String(y)); i += 1
                    }
                    out.append(.quote(parse(buf.joined(separator: "\n"))))
                    continue
                }
                // 表格
                if t.hasPrefix("|") && t.hasSuffix("|") && i + 1 < lines.count && isTableSep(lines[i + 1]) {
                    flush()
                    let head = row(l).map { inline($0) }
                    i += 2
                    var rows: [[AttributedString]] = []
                    while i < lines.count {
                        let x = lines[i].trimmingCharacters(in: .whitespaces)
                        guard x.hasPrefix("|") && x.hasSuffix("|") else { break }
                        rows.append(row(lines[i]).map { inline($0) }); i += 1
                    }
                    out.append(.table(header: head, rows: rows))
                    continue
                }
                // 列表
                if let m = listMarker(l) {
                    flush()
                    let ordered = m.ordered, ind = m.indent
                    var items: [(String, [String])] = []
                    while i < lines.count {
                        if let mm = listMarker(lines[i]), mm.indent <= ind + 1 {
                            items.append((mm.marker, [mm.rest])); i += 1; continue
                        }
                        let x = lines[i]
                        if !items.isEmpty, !x.trimmingCharacters(in: .whitespaces).isEmpty, x.hasPrefix("  ") || x.hasPrefix("\t") {
                            var y = Substring(x)
                            var n = 0
                            while n < 4, let f = y.first, f == " " { y = y.dropFirst(); n += 1 }
                            items[items.count - 1].1.append(String(y)); i += 1; continue
                        }
                        break
                    }
                    var k = 0
                    out.append(.list(ordered: ordered, items: items.map { marker, ls in
                        k += 1
                        var first = ls[0]
                        var mk = ordered ? "\(marker)" : "•"
                        if first.hasPrefix("[ ] ") { first.removeFirst(4); mk = "☐" }
                        else if first.lowercased().hasPrefix("[x] ") { first.removeFirst(4); mk = "☑" }
                        return ListItem(marker: mk, text: inline(first), children: ls.count > 1 ? parse(ls.dropFirst().joined(separator: "\n")) : [])
                    }))
                    continue
                }
                para.append(l); i += 1
            }
            flush()
            return out
        }

        private static let imageRE = try? NSRegularExpression(pattern: #"^!\[([^\]]*)\]\(<?([^)\s>]+)>?\)$"#)

        private static func imageLine(_ t: String) -> (alt: String, src: String)? {
            guard let re = imageRE, let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) else { return nil }
            return (String(t[a]), String(t[b]))
        }

        private static func fenceStart(_ t: String) -> String? {
            if t.hasPrefix("```") { return String(t.prefix { $0 == "`" }) }
            if t.hasPrefix("~~~") { return String(t.prefix { $0 == "~" }) }
            return nil
        }

        private static func isRule(_ t: String) -> Bool {
            guard let c = t.first, "-*_".contains(c) else { return false }
            let s = t.filter { $0 != " " }
            return s.count >= 3 && s.allSatisfy { $0 == c }
        }

        private static func isTableSep(_ l: String) -> Bool {
            let t = l.trimmingCharacters(in: .whitespaces)
            return t.contains("-") && t.allSatisfy { "|:- ".contains($0) }
        }

        private static func row(_ r: String) -> [String] {
            var t = r.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") { t.removeLast() }
            return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        private static func listMarker(_ l: String) -> (indent: Int, marker: String, ordered: Bool, rest: String)? {
            let indent = l.prefix { $0 == " " }.count
            let s = l.dropFirst(indent)
            if let f = s.first, "-*+".contains(f), s.dropFirst().first == " " {
                return (indent, String(f), false, String(s.dropFirst(2)))
            }
            let digits = s.prefix { $0.isNumber }
            if !digits.isEmpty, digits.count < 4 {
                let after = s.dropFirst(digits.count)
                if let p = after.first, p == "." || p == ")", after.dropFirst().first == " " {
                    return (indent, digits + ".", true, String(after.dropFirst(2)))
                }
            }
            return nil
        }

        // MARK: 行内

        #if os(macOS)
        static let monoSize = NSFont.systemFontSize - 1
        #else
        static let monoSize = UIFont.preferredFont(forTextStyle: .body).pointSize - 2
        #endif

        static func inline(_ s: String) -> AttributedString {
            // 行内公式 $…$ / \(…\)：转成 Unicode，用衬线斜体；其余部分照常解析 Markdown
            let parts = Agents.TeX.splitInline(s)
            if parts.contains(where: \.math) {
                var a = AttributedString()
                for p in parts {
                    if p.math {
                        var m = AttributedString(Agents.TeX.render(p.text))
                        m.font = .system(.body, design: .serif).italic()
                        a += m
                    } else {
                        a += inlineMarkdown(p.text)
                    }
                }
                return a
            }
            return inlineMarkdown(s)
        }

        private static func inlineMarkdown(_ s: String) -> AttributedString {
            let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                               failurePolicy: .returnPartiallyParsedIfPossible)
            var a = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
            // 代码片段：等宽 + 淡底；看起来像文件路径的变成链接（在 Files 里定位），临时网页的网址也能点
            for run in a.runs {
                let r = run.range
                if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                    a[r].font = .system(size: Self.monoSize, design: .monospaced)
                    a[r].backgroundColor = Color.secondary.opacity(0.12)
                    let text = String(a[r].characters)
                    if run.link == nil {
                        if text.range(of: #"^http://\S+:\d{2,5}([/?#]\S*)?$"#, options: .regularExpression) != nil { a[r].link = URL(string: text) }
                        else if looksLikePath(text, strict: true) { a[r].link = fileURL(text) }
                    }
                } else if let url = run.link, url.scheme == nil || url.scheme == "file" {
                    // [app.py](/abs/path/app.py:12)
                    let p = url.scheme == "file" ? url.path : url.relativeString.removingPercentEncoding ?? url.relativeString
                    if p.hasPrefix("#") { a[r].link = nil } else if looksLikePath(p, strict: false) { a[r].link = fileURL(p) }
                }
            }
            // 裸 URL（系统的 Markdown 解析会自己认一部分，网址后面紧跟中文标点时会把中文也算进去：去掉，交给下面重新认）
            for run in a.runs where run.link?.scheme?.hasPrefix("http") == true {
                let text = String(a[run.range].characters)
                if text.hasPrefix("http"), text.rangeOfCharacter(from: cjkStops) != nil { a[run.range].link = nil }
            }
            let plain = String(a.characters)
            if plain.contains("http"), let det = linkDetector {
                for m in det.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                    guard var url = m.url, url.scheme?.hasPrefix("http") == true else { continue }
                    var range = m.range
                    // 网址后面紧跟中文标点时，系统会把后面的中文也算进网址：在标点处截断
                    let cut = (plain as NSString).substring(with: range) as NSString
                    let stop = cut.rangeOfCharacter(from: cjkStops)
                    if stop.location != NSNotFound {
                        range.length = stop.location
                        guard let u = URL(string: cut.substring(to: stop.location)) else { continue }
                        url = u
                    }
                    guard let r = Range<AttributedString.Index>(range, in: a), a[r].link == nil else { continue }
                    a[r].link = url
                }
            }
            return a
        }

        private static let cjkStops = CharacterSet(charactersIn: "，。；：、！？（）【】《》“”‘’")
        private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

        static func fileURL(_ path: String) -> URL? {
            var c = URLComponents()
            c.scheme = fileScheme
            c.host = "f"
            c.queryItems = [URLQueryItem(name: "p", value: path)]
            return c.url
        }

        static func filePath(_ url: URL) -> String? {
            guard url.scheme == fileScheme else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "p" }?.value
        }

        /// 名字带空格的文档（绝对路径）
        private static let spacePath = #"^(~|\.{1,2}|file://)?/(?!.* (-\w|/))[^\n\t]*\.(pptx?|docx?|xlsx?|key|pages|numbers|pdf|odp|odt|ods|csv|txt|md|html?|zip|png|jpe?g|gif|webp|svg|heic|mp4|mov|webm|mp3|wav|m4a)$"#
        /// 与网页版 looksLikePath 相同的判断
        static func looksLikePath(_ p: String, strict: Bool) -> Bool {
            if p.isEmpty || p.count > 400 { return false }
            if p.range(of: #"^[a-z][\w+.-]*://(?!/)"#, options: [.regularExpression, .caseInsensitive]) != nil && !p.hasPrefix("file://") { return false }
            if p.range(of: #"^(mailto:|#|javascript:|data:)"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }
            if p.replacingOccurrences(of: " ", with: "").range(of: #"[\s<>"'`|*?]"#, options: .regularExpression) != nil { return false }
            if strict && p.contains(" ") && p.range(of: spacePath, options: [.regularExpression, .caseInsensitive]) == nil { return false }
            let c = cleanPath(p)
            let hasExt = c.range(of: #"\.[A-Za-z0-9]{1,10}$"#, options: .regularExpression) != nil
            if p.hasPrefix("file://") || p.hasPrefix("~/") || p.hasPrefix("/") || c.hasPrefix("./") || c.hasPrefix("../") {
                return c.count > 1 && (!strict || hasExt || c.hasSuffix("/") || c.range(of: #"^(~|/(home|data|scratch|mnt|tmp|opt|srv|export|Users|media|workspace))/[^/]"#, options: .regularExpression) != nil)
            }
            if hasExt && c.range(of: #"^[\w.@+-]+(/[\w.@+-]+)+$"#, options: .regularExpression) != nil { return true }
            if c.range(of: #"^[\w.@+-]*[A-Za-z_][\w.@+-]*(/[\w.@+-]+)*/$"#, options: .regularExpression) != nil && (!strict || c.filter { $0 == "/" }.count > 1) { return true }
            return !strict && hasExt && !(c.first?.isNumber ?? false)
        }

        static func cleanPath(_ p: String) -> String {
            var s = p
            if s.hasPrefix("file://") { s.removeFirst(7) }
            if let r = s.range(of: #"(#L\d+(-L?\d+)?|:\d+(:\d+)?)$"#, options: .regularExpression) { s.removeSubrange(r) }
            return s
        }
    }
}

// MARK: - 视图

struct AgentsMarkdownView: View {
    let nodes: [Agents.MD.Node]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(nodes.enumerated()), id: \.offset) { _, n in
                AgentsMDNodeView(node: n)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 某个块的 Markdown（解析结果缓存在块上）
struct AgentsBlockMarkdown: View {
    let block: Agents.Block
    var body: some View {
        AgentsMarkdownView(nodes: nodes)
    }
    private var nodes: [Agents.MD.Node] {
        let t = block.text
        if block.mdCacheText != t {
            block.mdCache = Agents.MD.parse(Agents.cleanCmdTags(t))
            block.mdCacheText = t
        }
        return block.mdCache
    }
}

struct AgentsMDNodeView: View {
    let node: Agents.MD.Node

    var body: some View {
        switch node {
        case .heading(let level, let text):
            Text(text)
                .font(level <= 1 ? .title2.weight(.semibold) : level == 2 ? .title3.weight(.semibold) : .headline)
                .padding(.top, 4)
                .textSelection(.enabled)
        case .paragraph(let text):
            Text(text)
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .code(let lang, let code):
            AgentsCodeBlock(code: code, lang: lang)
        case .image(let alt, let src):
            AgentsMDImage(alt: alt, src: src)
        case .math(let tex):
            Text(Agents.TeX.render(tex))
                .font(.system(.body, design: .serif).italic())
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .textSelection(.enabled)
        case .rule:
            Divider().padding(.vertical, 4)
        case .quote(let nodes):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(.quaternary).frame(width: 3)
                AgentsMarkdownView(nodes: nodes).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(it.marker)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: ordered ? 18 : 10, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(it.text).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            if !it.children.isEmpty { AgentsMarkdownView(nodes: it.children) }
                        }
                    }
                }
            }
        case .table(let header, let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        ForEach(Array(header.enumerated()), id: \.offset) { _, h in Text(h).fontWeight(.semibold) }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                        GridRow {
                            ForEach(Array(r.enumerated()), id: \.offset) { _, c in Text(c).textSelection(.enabled) }
                        }
                    }
                }
                .padding(12)
            }
            .background(.background.secondary, in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator, lineWidth: 0.5))
        }
    }
}

/// 代码块：等宽、可横向滚动、带复制按钮
struct AgentsCodeBlock: View {
    let code: String
    var lang = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lang.isEmpty ? "Code" : lang)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Clipboard.copy(code)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Copy code")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider().opacity(0.6)
            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(12)
            }
        }
        .background(.background.secondary, in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator, lineWidth: 0.5))
    }
}

/// 等宽输出框（命令输出、工具输入）
struct AgentsOutputBox: View {
    let text: String
    var isError = false
    var maxChars = 4000

    var body: some View {
        let (shown, more) = trimmed
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                Text(shown)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.primary.opacity(0.85)))
                    .textSelection(.enabled)
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if more > 0 {
                Text("\(more) more lines").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }

    private var trimmed: (String, Int) {
        guard text.count > maxChars else { return (text, 0) }
        let head = String(text.prefix(maxChars))
        let rest = text.dropFirst(maxChars).split(separator: "\n", omittingEmptySubsequences: false).count
        return (head, rest)
    }
}

/// 文件 diff（+ 绿 / − 红）
struct AgentsDiffView: View {
    let path: String
    let rows: [Agents.DiffRow]
    var maxRows = 400
    var showHeader = true
    @State private var width: CGFloat = 0

    var body: some View {
        let add = rows.filter { $0.kind == "+" }.count, del = rows.filter { $0.kind == "-" }.count
        VStack(alignment: .leading, spacing: 0) {
            if showHeader {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(path).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.head)
                    Spacer()
                    Text("+\(add)").foregroundStyle(.green)
                    Text("−\(del)").foregroundStyle(.red)
                }
                .font(.caption.monospacedDigit())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider().opacity(0.6)
            }
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.prefix(maxRows).enumerated()), id: \.offset) { _, r in
                        HStack(spacing: 0) {
                            Text(r.kind == "@" || r.kind == " " ? " " : String(r.kind))
                                .frame(width: 18)
                                .foregroundStyle(color(r.kind))
                            Text(r.text.isEmpty ? " " : r.text)
                                .foregroundStyle(r.kind == "@" ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                                .fixedSize()
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(.vertical, 0.5)
                        .padding(.trailing, 10)
                        .frame(minWidth: width, alignment: .leading)
                        .background(bg(r.kind))
                    }
                }
                .padding(.vertical, 4)
                .textSelection(.enabled)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            if rows.count > maxRows {
                Text("\(rows.count - maxRows) more lines").font(.caption).foregroundStyle(.tertiary).padding(8)
            }
        }
        .background(.background.secondary, in: .rect(cornerRadius: Radius.inner))
        .clipShape(.rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }

    private func color(_ k: Character) -> Color {
        k == "+" ? .green : k == "-" ? .red : .secondary
    }
    private func bg(_ k: Character) -> Color {
        k == "+" ? .green.opacity(0.12) : k == "-" ? .red.opacity(0.10) : k == "@" ? .secondary.opacity(0.06) : .clear
    }
}

/// Markdown 里的图片：网址直接加载；文件路径经 /api/agents/file 从会话所在机器读
struct AgentsMDImage: View {
    let alt: String
    let src: String
    @State private var store = AgentsStore.shared

    var body: some View {
        if let c = store.conv, let ref = ref {
            AgentsOutputImages(images: [ref], conv: c)
                .accessibilityLabel(alt.isEmpty ? "Image" : alt)
        } else {
            Text("🖼 " + (alt.isEmpty ? src : alt)).foregroundStyle(.secondary)
        }
    }

    private var ref: Agents.ImageRef? {
        if src.hasPrefix("http://") || src.hasPrefix("https://") { return .url(src) }
        if src.hasPrefix("data:image/"), let comma = src.firstIndex(of: ",") { return Agents.ImageRef.base64(String(src[src.index(after: comma)...])) }
        var p = src
        if p.hasPrefix("file://") { p.removeFirst(7) }
        return p.range(of: #"\.(png|jpe?g|gif|webp|bmp)$"#, options: [.regularExpression, .caseInsensitive]) != nil ? .path(p) : nil
    }
}
