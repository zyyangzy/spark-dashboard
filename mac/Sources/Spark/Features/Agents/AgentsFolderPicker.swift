import SwiftUI

/// 项目文件夹选择器（与网页版一致）：不选项目（未分类）+ 最近项目 + 逐级进入的文件夹列表；也能直接输入路径（Tab 补全）。
/// adding = 添加项目（不显示"未分类"和最近项目，回调拿到绝对路径）；否则给新对话选目录（"" = 未分类）。
struct AgentsFolderPicker: View {
    let target: String
    var adding = false
    /// 从哪个文件夹开始（New Project 的位置）；选择按钮的动词（默认 Add / Use），后面跟文件夹名
    var startPath: String? = nil
    var chooseTitle: String? = nil
    let onChoose: (String) -> Void
    let onCancel: () -> Void

    @State private var store = AgentsStore.shared
    @State private var query = ""
    @State private var filter = ""
    @State private var dir: Agents.DirListing?
    @State private var home = ""
    @State private var loading = false
    @State private var hi: Int?
    @State private var showRecent = true
    @State private var seq = 0
    @FocusState private var focused: Bool

    private enum Row: Hashable {
        case unfiled
        case recent(path: String, name: String, named: Bool)
        case dir(path: String, name: String, git: Bool)
    }

    var body: some View {
        let rows = self.rows
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search, or type a path like ~/Projects", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onChange(of: query) { typed() }
                    .onKeyPress(phases: .down) { press in handleKey(press, rows) }
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            crumbs
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if let dir, !dir.ok {
                            note(dir.error ?? "Cannot open folder")
                        }
                        let nTop = rows.prefix { if case .dir = $0 { return false }; return true }.count
                        let firstRecent = rows.firstIndex { if case .recent = $0 { return true }; return false }
                        ForEach(0..<rows.count, id: \.self) { i in
                            if i == firstRecent { header("Projects") }
                            if nTop > 0 && i == nTop { header("Folders") }
                            row(rows[i], highlighted: hi == i)
                                .id(i)
                                .onTapGesture(count: 2) { if case .dir(let p, _, _) = rows[i] { choose(p) } }
                                .onTapGesture { activate(rows[i]) }
                        }
                        if dir?.ok == true && !rows.contains(where: { if case .dir = $0 { return true }; return false }) {
                            note(filter.isEmpty ? "No subfolders" : "No matching folders")
                        }
                    }
                    .padding(6)
                }
                .onChange(of: hi) { if let hi { proxy.scrollTo(hi) } }
            }
            Divider()
            HStack {
                #if os(macOS)
                Text("Tab completes · Return opens · ⌘Return chooses")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                #endif
                Spacer()
                Button("Cancel") { onCancel() }
                Button(useTitle) { if let dir { choose(dir.path) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(dir?.ok != true)
            }
            .padding(10)
        }
        .macFrame(width: 440, height: 460)
        .task {
            focused = true
            let start = startPath ?? (adding || store.draft.cwd.isEmpty ? "~" : store.draft.cwd)
            let d = await store.dirs(target, start)
            await open(d.ok ? start : "~", keepQuery: false, first: true)
        }
    }

    private var useTitle: String {
        guard let dir else { return chooseTitle ?? String(localized: "Choose") }
        if let chooseTitle { return "\(chooseTitle) “\(name(tilde(dir.path)))”" }
        return adding ? "Add “\(name(tilde(dir.path)))”" : "Use “\(name(tilde(dir.path)))”"
    }

    private var rows: [Row] {
        var out: [Row] = []
        if showRecent && filter.isEmpty && query.isEmpty && !adding {
            out.append(.unfiled)
            out += (store.side[store.sideKey(target)]?.recentProjects ?? []).map { .recent(path: $0.path, name: $0.name, named: $0.named) }
        }
        guard let dir, dir.ok else { return out }
        let f = filter.lowercased()
        var ds = dir.dirs.filter { f.isEmpty ? !$0.name.hasPrefix(".") : $0.name.lowercased().contains(f) }
        if !f.isEmpty { ds.sort { ($0.name.lowercased().hasPrefix(f) ? 0 : 1) < ($1.name.lowercased().hasPrefix(f) ? 0 : 1) } }
        out += ds.prefix(300).map { .dir(path: (dir.path == "/" ? "" : dir.path) + "/" + $0.name, name: $0.name, git: $0.git) }
        return out
    }

    private var crumbs: some View {
        HStack(spacing: 2) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { i, seg in
                        if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.caption) }
                        Button(seg.title) { Task { await open(seg.path) } }
                            .buttonStyle(.borderless)
                            .font(.callout.weight(i == segments.count - 1 ? .semibold : .regular))
                            .foregroundStyle(i == segments.count - 1 ? .primary : .secondary)
                    }
                }
                .padding(.horizontal, 12)
            }
            if let p = dir?.parent {
                Button { Task { await open(p) } } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(.borderless)
                    .help("Enclosing folder")
                    .padding(.trailing, 10)
            }
        }
        .frame(height: 30)
    }

    private var segments: [(title: String, path: String)] {
        guard let dir else { return [] }
        let parts = dir.path.split(separator: "/").map(String.init)
        var acc = ""
        var segs: [(String, String)] = [("/", "/")]
        for p in parts { acc += "/" + p; segs.append((acc == home ? "~" : p, acc)) }
        if !home.isEmpty, dir.path == home || dir.path.hasPrefix(home + "/") {
            let n = home.split(separator: "/").count
            return Array(segs.dropFirst(n))
        }
        return segs
    }

    private func header(_ t: String) -> some View {
        Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 2)
    }

    private func note(_ t: String) -> some View {
        Text(t).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 18)
    }

    private func row(_ r: Row, highlighted: Bool) -> some View {
        HStack(spacing: 8) {
            switch r {
            case .unfiled:
                Image(systemName: "tray").foregroundStyle(.secondary).frame(width: 18)
                Text("No Project (Unfiled)").lineLimit(1)
                Text("~/.spark/chats").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if store.draft.cwd.isEmpty { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(.tint) }
            case .recent(let p, let n, let named):
                Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 18)
                Text(n).lineLimit(1)
                if named { Text(tilde(p)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                Spacer(minLength: 0)
            case .dir(_, let n, let git):
                Image(systemName: "folder.fill").foregroundStyle(.tint).frame(width: 18)
                Text(n).lineLimit(1)
                if git {
                    Text("git").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.fill.tertiary, in: .capsule)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(highlighted ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
        .contentShape(.rect)
    }

    // MARK: 动作

    private func tilde(_ p: String) -> String {
        if !home.isEmpty, p == home || p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
        return p
    }

    private func name(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s == "~" ? "~" : AgentsFmt.base(s)
    }

    private func choose(_ p: String) { onChoose(adding ? p : (tilde(p).isEmpty ? "~" : tilde(p))) }

    private func activate(_ r: Row) {
        switch r {
        case .unfiled: onChoose("")
        case .recent(let p, _, _): choose(p)
        case .dir(let p, _, _): Task { await open(p) }
        }
    }

    private func open(_ path: String, keepQuery: Bool = false, first: Bool = false) async {
        seq += 1
        let my = seq
        if !keepQuery { query = ""; filter = "" }
        loading = true
        let d = await store.dirs(target, path)
        guard my == seq else { return }
        loading = false
        if !d.ok && dir != nil { dir = d; return }
        dir = d
        if !d.home.isEmpty { home = d.home }
        showRecent = first
        hi = !filter.isEmpty && rows.contains(where: { if case .dir = $0 { return true }; return false }) ? rows.firstIndex { if case .dir = $0 { return true }; return false } : nil
    }

    /// 以 / 或 ~ 开头当路径（进入父目录并按最后一段过滤），否则过滤当前目录
    private func typed() {
        let v = query
        if v.hasPrefix("/") || v.hasPrefix("~") {
            let parent: String
            if let i = v.lastIndex(of: "/") {
                parent = v[..<i].isEmpty ? "/" : String(v[..<i])
                filter = String(v[v.index(after: i)...])
            } else {
                parent = "~"
                filter = String(v.dropFirst())
            }
            let want = parent.hasPrefix("~") ? home + parent.dropFirst() : parent
            if dir?.path != want { Task { await open(parent, keepQuery: true) }; return }
        } else {
            filter = v
        }
        showRecent = false
        hi = rows.firstIndex { if case .dir = $0 { return true }; return false }.flatMap { filter.isEmpty ? nil : $0 }
    }

    private func handleKey(_ press: KeyPress, _ rows: [Row]) -> KeyPress.Result {
        let n = rows.count
        switch press.key {
        case .downArrow:
            guard n > 0 else { return .ignored }
            hi = ((hi ?? -1) + 1) % n
            return .handled
        case .upArrow:
            guard n > 0 else { return .ignored }
            hi = ((hi ?? 0) - 1 + n) % n
            return .handled
        case .return:
            if press.modifiers.contains(.command) { if let dir { choose(dir.path) }; return .handled }
            if let hi, rows.indices.contains(hi) { activate(rows[hi]) } else if let dir, filter.isEmpty { choose(dir.path) }
            return .handled
        case .tab:
            let i = hi ?? rows.firstIndex { if case .dir = $0 { return true }; return false }
            if let i, rows.indices.contains(i), case .dir(let p, _, _) = rows[i] { Task { await open(p) }; return .handled }
            return .handled
        case .escape:
            onCancel()
            return .handled
        case .delete:
            if query.isEmpty, let p = dir?.parent { Task { await open(p) }; return .handled }
            return .ignored
        default:
            return .ignored
        }
    }
}
