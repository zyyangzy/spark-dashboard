import SwiftUI
import QuickLook
import UniformTypeIdentifiers

// MARK: - 文件：对话所在机器上的文件管理器（Mac：右侧面板的 Files；iPhone：一张表单），默认在当前项目
//
// 列目录和操作走 /api/files（spark_files.py），下载走 /api/agents/file，预览用系统的 Quick Look（PPT / Word / PDF / 视频都能看）。
// 删除先进废纸篓，底部可以撤销；从不覆盖已有文件。

@MainActor @Observable
final class AgentsFiles {
    static let shared = AgentsFiles()

    struct Entry: Identifiable, Hashable {
        let name: String, rel: String?, dir: Bool, size: Double, mtime: Date, broken: Bool
        var id: String { rel ?? name }
        init(_ j: AgentsJSON) {
            name = j["name"].str ?? ""; rel = j["rel"].str; dir = j["dir"] == .bool(true); size = j["size"].double ?? 0
            mtime = Date(timeIntervalSince1970: j["mtime"].double ?? 0); broken = j["broken"] == .bool(true)
        }
        var symbol: String {
            if dir { return "folder.fill" }
            guard let t = UTType(filenameExtension: (name as NSString).pathExtension) else { return "doc" }
            if t.conforms(to: .image) { return "photo" }
            if t.conforms(to: .movie) { return "film" }
            if t.conforms(to: .audio) { return "waveform" }
            if t.conforms(to: .presentation) { return "rectangle.on.rectangle" }
            if t.conforms(to: .spreadsheet) || t.conforms(to: .commaSeparatedText) { return "tablecells" }
            if t.conforms(to: .archive) { return "doc.zipper" }
            if t.conforms(to: .sourceCode) || t.conforms(to: .script) || t.conforms(to: .json) { return "curlybraces" }
            return t.conforms(to: .text) || t.conforms(to: .pdf) ? "doc.text" : "doc"
        }
    }
    enum Sort: String, CaseIterable { case name, date, size }
    struct Clip { let move: Bool, target: String, paths: [String] }
    struct Trashed { let target: String, label: String, items: Any, ids: Set<String> }

    /// 要求显示（点了对话里的文件地址、菜单）：Mac 打开右侧面板，iPhone 弹出表单
    var show = false
    private(set) var target = "local"
    private(set) var path = ""
    private(set) var home = ""
    private(set) var error: String?
    private(set) var missing: String?
    private(set) var writable = true
    private(set) var busy = false
    private(set) var more = false
    private(set) var entries: [Entry] = []
    private(set) var found: [Entry]?
    private(set) var back: [String] = []
    var sel: Set<String> = []
    var clip: Clip?
    var trashed: Trashed?
    var query = "" { didSet { if query != oldValue { search() } } }
    var hidden = UserDefaults.standard.bool(forKey: "agents.files.hidden") { didSet { UserDefaults.standard.set(hidden, forKey: "agents.files.hidden") } }
    var sort = Sort(rawValue: UserDefaults.standard.string(forKey: "agents.files.sort") ?? "") ?? .name { didSet { UserDefaults.standard.set(sort.rawValue, forKey: "agents.files.sort") } }
    private(set) var uploading = 0
    private(set) var fetching: String?
    private var key: String?
    @ObservationIgnored private var places: [String: String] = [:]
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var searching: Task<Void, Never>?

    var cwd: String {
        let s = AgentsStore.shared
        if let c = s.conv { return c.info.cwd ?? c.s.cwd }
        return s.draft.cwd.isEmpty ? "~" : s.draft.cwd
    }
    var contextKey: String { let s = AgentsStore.shared; return s.conv?.s.id ?? "new|\(s.target)|\(s.draft.cwd)" }

    /// 换了对话：回到那个对话上次看的文件夹，没有就是它的项目文件夹
    func sync() {
        guard key != contextKey else { return }
        enter()
        go(places[contextKey] ?? cwd, remember: false)
    }

    /// 定位到一个文件 / 文件夹（对话里的地址，可以是相对路径）
    func reveal(_ p: String) {
        if key != contextKey { enter() }
        query = ""
        go(Agents.MD.cleanPath(p), remember: !path.isEmpty)
        show = true
    }

    private func enter() {
        key = contextKey; target = AgentsStore.shared.curTarget
        path = ""; entries = []; back = []; sel = []; query = ""; found = nil; trashed = nil; missing = nil; error = nil
    }

    func full(_ e: Entry) -> String { (path == "/" ? "" : path) + "/" + e.id }

    var rows: [Entry] {
        (found ?? entries).filter { hidden || found != nil || !$0.name.hasPrefix(".") }.sorted { a, b in
            if a.dir != b.dir { return a.dir }
            switch sort {
            case .date where a.mtime != b.mtime: return a.mtime > b.mtime
            case .size where a.size != b.size: return a.size > b.size
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }
    func picked(_ ids: Set<String>) -> [Entry] { rows.filter { ids.contains($0.id) } }

    func go(_ p: String, remember: Bool = true, select: Set<String>? = nil) {
        seq += 1; let n = seq, from = path; busy = true
        Task {
            do {
                let d = try await AgentsAPI.get("/api/files?target=\(AgentsAPI.q(target))&path=\(AgentsAPI.q(p))&cwd=\(AgentsAPI.q(cwd))")
                guard n == seq else { return }
                path = d["path"].str ?? p; home = d["home"].str ?? ""
                if remember, !from.isEmpty, from != path { back.append(from) }
                entries = d["entries"].array.map(Entry.init); more = d["more"] == .bool(true); writable = d["writable"] != .bool(false)
                missing = d["missing"].str; error = nil; found = nil
                if !query.isEmpty { query = "" }
                sel = select ?? Set([d["select"].str].compactMap { $0 })
                if sel.contains(where: { $0.hasPrefix(".") }) { hidden = true }
                if let key { places[key] = path }
            } catch { guard n == seq else { return }; if path.isEmpty { self.error = error.localizedDescription } else { Toasts.shared.error(error) } }
            busy = false
        }
    }
    func goBack() { if let p = back.popLast() { let child = path; go(p, remember: false, select: child.hasPrefix(p) ? [String(child.dropFirst(p.count)).split(separator: "/").first.map(String.init) ?? ""] : nil) } }
    func reload(_ select: Set<String>? = nil) { go(path.isEmpty ? cwd : path, remember: false, select: select) }

    private func search() {
        searching?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { found = nil; return }
        searching = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            busy = true; defer { busy = false }
            if let d = try? await AgentsAPI.get("/api/files?target=\(AgentsAPI.q(target))&path=\(AgentsAPI.q(path))&q=\(AgentsAPI.q(q))&hidden=\(hidden ? "1" : "")"), !Task.isCancelled { found = d["entries"].array.map(Entry.init); sel = [] }
        }
    }

    // MARK: 操作

    private func op(_ body: [String: Any], select: ((AgentsJSON) -> Set<String>)? = nil) {
        perform(nil) { [self] in
            let r = try await AgentsAPI.post("/api/files", body.merging(["target": target]) { $1 })
            reload(select?(r))
        }
    }
    func newFolder(_ name: String) { op(["op": "mkdir", "path": path, "name": name]) { [AgentsFmt.base($0["path"].str ?? "")] } }
    func rename(_ e: Entry, _ name: String) { op(["op": "rename", "path": full(e), "name": name]) { _ in [name] } }
    func paste() {
        guard let c = clip, c.target == target else { return }
        op(["op": c.move ? "move" : "copy", "paths": c.paths, "to": path]) { r in Set(r["paths"].array.compactMap { $0.str.map(AgentsFmt.base) }) }
        if c.move { clip = nil }
    }
    /// 移到废纸篓；那块磁盘没有废纸篓时交给 noTrash（再确认一次才永久删除）
    func trash(_ es: [Entry], noTrash: @escaping ([Entry]) -> Void) {
        guard !es.isEmpty else { return }
        let t = target, label = es.count == 1 ? "“\(es[0].name)”" : String(localized: "\(es.count) items")
        Task {
            do {
                let r = try await AgentsAPI.post("/api/files", ["target": t, "op": "trash", "paths": es.map(full)])
                let x = Trashed(target: t, label: label, items: r["items"].any, ids: Set(es.map(\.id)))
                withAnimation { trashed = x }
                reload()
                try? await Task.sleep(for: .seconds(12))
                if trashed?.ids == x.ids { withAnimation { trashed = nil } }
            } catch SparkError.http(_, let m) where m == "NO_TRASH" { noTrash(es)
            } catch { Toasts.shared.error(error) }
        }
    }
    func undoTrash() {
        guard let t = trashed else { return }
        trashed = nil
        perform(nil) { try await AgentsAPI.post("/api/files", ["target": t.target, "op": "restore", "items": t.items]); if self.target == t.target { self.reload(t.ids) } }
    }
    func deleteForever(_ es: [Entry]) { op(["op": "delete", "paths": es.map(full)]) }

    func upload(_ urls: [URL]) {
        let t = target, dir = path
        uploading += urls.count
        Task {
            var done: Set<String> = []
            for u in urls {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() }; uploading -= 1 }
                var req = URLRequest(url: SparkAPI.url("/api/agents/upload?target=\(AgentsAPI.q(t))&name=\(AgentsAPI.q(u.lastPathComponent))&dir=\(AgentsAPI.q(dir))"))
                req.httpMethod = "POST"; req.timeoutInterval = 600
                req.setValue("1", forHTTPHeaderField: "X-Spark"); req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                do {
                    let (data, resp) = try await AgentsAPI.session.upload(for: req, fromFile: u)
                    let j = AgentsJSON.parse(data) ?? .null
                    guard (resp as? HTTPURLResponse)?.statusCode == 200, let p = j["path"].str else { throw SparkError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, j["error"].str ?? "") }
                    done.insert(AgentsFmt.base(p))
                } catch { Toasts.shared.show(String(localized: "Couldn’t upload “\(u.lastPathComponent)”: \(error.localizedDescription)"), error: true, seconds: 5) }
            }
            if !done.isEmpty, target == t, path == dir { reload(done) }
        }
    }

    /// 取到本机临时目录（Quick Look 预览、iPhone 存到"文件"）
    func fetch(_ e: Entry) async -> URL? {
        fetching = e.id; defer { fetching = nil }
        do {
            let (tmp, resp) = try await AgentsAPI.session.download(from: SparkAPI.url("/api/agents/file?target=\(AgentsAPI.q(target))&cwd=/&path=\(AgentsAPI.q(full(e)))"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw SparkError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, String(localized: "Couldn’t open “\(e.name)”")) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("spark-files", isDirectory: true)
            for old in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? [] {   // 一小时前的预览副本
                if let d = try? old.resourceValues(forKeys: [.creationDateKey]).creationDate, d < .now.addingTimeInterval(-3600) { try? FileManager.default.removeItem(at: old) }
            }
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(e.dir ? e.name + ".tar.gz" : e.name)
            try FileManager.default.moveItem(at: tmp, to: dest)
            return dest
        } catch { Toasts.shared.error(error); return nil }
    }

    // MARK: 对话里的网址：本机 / 服务器上的临时网页经 Spark 转发后再打开

    /// http://…:端口 这类网址交给服务器认；不是自己机器上的就原样打开
    static func openWeb(_ url: URL) -> Bool {
        guard url.scheme == "http", url.port != nil else { return false }
        let t = AgentsStore.shared.curTarget
        Task {
            do {
                let r = try await AgentsAPI.post("/api/ports/open", ["target": t, "url": url.absoluteString])
                guard let u = r["url"].str.flatMap({ URL(string: $0) }) else { return }
                #if os(macOS)
                NSWorkspace.shared.open(u)
                #else
                await UIApplication.shared.open(u)
                #endif
            } catch { Toasts.shared.error(error) }
        }
        return true
    }
}

/// 对话里的链接：文件地址 → 在 Files 里定位；临时网页 → 经 Spark 转发后打开
struct AgentsLinks: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let p = Agents.MD.filePath(url) { AgentsFiles.shared.reveal(p); return .handled }
            return AgentsFiles.openWeb(url) ? .handled : .systemAction
        })
    }
}

struct AgentsFilesView: View {
    @State private var fm = AgentsFiles.shared
    @State private var store = AgentsStore.shared
    @State private var finding = false
    @FocusState private var findFocus: Bool
    @State private var preview: URL?
    @State private var naming: AgentsFiles.Entry?
    @State private var newFolder = false
    @State private var name = ""
    @State private var deleting: [AgentsFiles.Entry] = []
    @State private var importing = false
    @State private var saving: URL?
    @State private var dropping = false
    #if os(macOS)
    private let control: CGFloat = 28, rowHeight: CGFloat = 26
    #else
    private let control: CGFloat = 44, rowHeight: CGFloat = 44
    #endif

    var body: some View {
        VStack(spacing: 0) {
            bar
            if finding {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search This Folder", text: $fm.query).textFieldStyle(.plain).focused($findFocus).autocorrectionDisabled()
                    if !fm.query.isEmpty { Button { fm.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Clear") }
                }
                .font(.callout).padding(.horizontal, 10).frame(height: max(28, control - 8)).background(.fill.tertiary, in: .capsule)
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if let m = fm.missing {
                Text("“\(AgentsFmt.base(m))” isn’t there any more. Showing the closest folder.")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
            }
            list
            Divider().opacity(0.5)
            footer
        }
        .onAppear { fm.sync() }
        .onChange(of: fm.contextKey) { fm.sync() }
        .quickLookPreview($preview)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { if case .success(let u) = $0 { fm.upload(u) } }
        #if os(iOS)
        .fileMover(isPresented: Binding(get: { saving != nil }, set: { if !$0 { saving = nil } }), file: saving) { if case .success(let u) = $0 { Toasts.shared.show(String(localized: "Saved \(u.lastPathComponent)")) } }
        #endif
        .alert("Rename", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { e in
            TextField("Name", text: $name)
            Button("Rename") { fm.rename(e, name) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $name)
            Button("Create") { fm.newFolder(name) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(deleting.count == 1 ? "Delete “\(deleting[0].name)” permanently?" : "Delete \(deleting.count) items permanently?", isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            let es = deleting
            Button("Delete", role: .destructive) { fm.deleteForever(es) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This disk has no Trash, so you can’t undo this.") }
    }

    // MARK: 顶部：后退、位置（点开是上级文件夹）、搜索、更多

    private var bar: some View {
        HStack(spacing: 2) {
            icon("chevron.left", "Back") { fm.goBack() }.disabled(fm.back.isEmpty)
            Menu {
                ForEach(ancestors, id: \.self) { p in Button(title(p), systemImage: p == "/" ? "internaldrive" : p == fm.home ? "house" : "folder") { fm.go(p) } }
                Divider()
                Button("Project Folder", systemImage: "square.stack.3d.up") { fm.go(fm.cwd) }
                if !ancestors.contains(fm.home) { Button("Home", systemImage: "house") { fm.go("~") } }
                Divider()
                Button("Copy Folder Path", systemImage: "doc.on.doc") { Clipboard.copy(fm.path, toast: String(localized: "Path copied")) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                    Text(title(fm.path)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .font(.callout).foregroundStyle(.primary).padding(.horizontal, 6).frame(height: control).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help(fm.path)
            icon("magnifyingglass", "Search This Folder") { finding.toggle(); if finding { findFocus = true } else { fm.query = "" } }
            Menu {
                if fm.writable {
                    Button("New Folder…", systemImage: "folder.badge.plus") { name = String(localized: "untitled folder"); newFolder = true }
                    Button("Upload Files…", systemImage: "square.and.arrow.up") { importing = true }
                    if let c = fm.clip, c.target == fm.target { Button("Paste \(c.paths.count) Items", systemImage: "doc.on.clipboard") { fm.paste() } }
                    Divider()
                }
                Picker("Sort By", selection: $fm.sort) {
                    Text("Name").tag(AgentsFiles.Sort.name); Text("Date Modified").tag(AgentsFiles.Sort.date); Text("Size").tag(AgentsFiles.Sort.size)
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Show Hidden Files", isOn: $fm.hidden)
                Button("Refresh", systemImage: "arrow.clockwise") { fm.reload() }
            } label: { glyph("ellipsis") }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("More").accessibilityLabel("More")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func glyph(_ s: String) -> some View { Image(systemName: s).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: control, height: control).contentShape(.rect) }
    private func icon(_ s: String, _ help: LocalizedStringKey, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { glyph(s) }.buttonStyle(.plain).help(help).accessibilityLabel(Text(help))
    }
    private func title(_ p: String) -> String { p.isEmpty ? String(localized: "Files") : p == fm.home ? String(localized: "Home") : p == "/" ? "/" : AgentsFmt.base(p) }
    private var ancestors: [String] {
        var out: [String] = [], p = fm.path
        while !p.isEmpty { out.append(p); if p == "/" { break }; p = (p as NSString).deletingLastPathComponent }
        return out
    }

    // MARK: 列表

    private var list: some View {
        let rows = fm.rows
        return ScrollViewReader { sc in
            listBody(rows)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, rowHeight)
                .overlay {
                    if let e = fm.error {
                        VStack(spacing: 10) { Text(e).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center); Button("Try Again") { fm.reload() } }.padding()
                    } else if rows.isEmpty {
                        if fm.busy { ProgressView().controlSize(.small) }
                        else { Text(fm.query.isEmpty ? "This folder is empty" : "No matches").font(.callout).foregroundStyle(.secondary) }
                    }
                }
                .onChange(of: fm.entries) { if let s = fm.sel.first { Task { withAnimation { sc.scrollTo(s, anchor: .center) } } } }
                .overlay { if dropping { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.tint, lineWidth: 2).padding(4).allowsHitTesting(false) } }
                .dropDestination(for: URL.self) { urls, _ in
                    let f = urls.filter(\.isFileURL)
                    guard fm.writable, !f.isEmpty else { return false }
                    fm.upload(f); return true
                } isTargeted: { dropping = $0 && fm.writable }
        }
        .frame(maxHeight: .infinity)
    }

    #if os(macOS)
    private func listBody(_ rows: [AgentsFiles.Entry]) -> some View {
        List(rows, selection: $fm.sel) { e in row(e).listRowSeparator(.hidden) }
            .listStyle(.inset)   // 圆角的选中底色，和 Finder 一样
            .contextMenu(forSelectionType: String.self) { ids in menu(fm.picked(ids)) } primaryAction: { ids in if let e = fm.picked(ids).first { open(e) } }
            .onKeyPress(.space) { if let e = fm.picked(fm.sel).first, !e.dir { look(e) }; return .handled }
            .onKeyPress(keys: [.upArrow], phases: .down) { k in
                guard k.modifiers.contains(.command), fm.path != "/" else { return .ignored }
                fm.go((fm.path as NSString).deletingLastPathComponent, select: [AgentsFmt.base(fm.path)]); return .handled
            }
            .onDeleteCommand { trash(fm.picked(fm.sel)) }
            .onCopyCommand { copy(fm.picked(fm.sel), move: false); return [] }
            .onCutCommand { copy(fm.picked(fm.sel), move: true); return [] }
    }
    #else
    private func listBody(_ rows: [AgentsFiles.Entry]) -> some View {
        List(rows) { e in
            Button { open(e) } label: { row(e) }
                .buttonStyle(.plain)
                .contextMenu { menu([e]) }
                .swipeActions {
                    if fm.writable { Button("Trash", systemImage: "trash", role: .destructive) { trash([e]) } }
                    Button("Download", systemImage: "arrow.down.circle") { download([e]) }.tint(.accentColor)
                }
                .listRowBackground(fm.sel.contains(e.id) ? Color.accentColor.opacity(0.14) : Color.clear)
        }
        .listStyle(.plain)
    }
    #endif

    private func row(_ e: AgentsFiles.Entry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: e.symbol).foregroundStyle(e.dir ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).frame(width: 18)
            Text(e.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            if fm.fetching == e.id { ProgressView().controlSize(.mini) } else { Text(detail(e)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
        }
        .opacity(fm.clip?.move == true && fm.clip?.target == fm.target && fm.clip?.paths.contains(fm.full(e)) == true ? 0.5 : 1)
        .contentShape(.rect)
        .help(e.id)
        .accessibilityElement(children: .combine)
    }
    private func detail(_ e: AgentsFiles.Entry) -> String {
        if e.broken { return String(localized: "Broken link") }
        if let r = e.rel, r != e.name { return (r as NSString).deletingLastPathComponent }
        if fm.sort == .size && !e.dir { return Fmt.bytes(e.size) }
        return date(e.mtime)
    }
    private func date(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened)
            : Calendar.current.isDate(d, equalTo: .now, toGranularity: .year) ? d.formatted(.dateTime.month(.abbreviated).day()) : d.formatted(.dateTime.year().month(.abbreviated).day())
    }

    @ViewBuilder private func menu(_ es: [AgentsFiles.Entry]) -> some View {
        if es.isEmpty {
            if fm.writable {
                Button("New Folder…") { name = String(localized: "untitled folder"); newFolder = true }
                Button("Upload Files…") { importing = true }
                if fm.clip?.target == fm.target { Button("Paste") { fm.paste() } }
            }
            Button("Copy Folder Path") { Clipboard.copy(fm.path, toast: String(localized: "Path copied")) }
        } else {
            if es.count == 1 { Button(es[0].dir ? "Open" : "Quick Look", systemImage: es[0].dir ? "folder" : "eye") { open(es[0]) } }
            Button(es.count == 1 ? "Download" : "Download \(es.count) Items", systemImage: "arrow.down.circle") { download(es) }
            if es.count == 1 { Button("Copy Path", systemImage: "link") { Clipboard.copy(fm.full(es[0]), toast: String(localized: "Path copied")) } }
            Divider()
            if fm.writable, es.count == 1 { Button("Rename…", systemImage: "pencil") { name = es[0].name; naming = es[0] } }
            Button("Copy", systemImage: "doc.on.doc") { copy(es, move: false) }
            if fm.writable {
                Button("Cut", systemImage: "scissors") { copy(es, move: true) }
                Divider()
                Button("Move to Trash", systemImage: "trash", role: .destructive) { trash(es) }
            }
        }
    }

    private var footer: some View {
        let p = fm.picked(fm.sel), n = fm.rows.count
        return HStack(spacing: 8) {
            if fm.uploading > 0 || (fm.busy && n > 0) { ProgressView().controlSize(.mini) }
            if let t = fm.trashed {
                Text("Moved \(t.label) to the Trash").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Button("Undo") { fm.undoTrash() }.buttonStyle(.pill).controlSize(.small)
            } else {
                Text(fm.uploading > 0 ? "Uploading \(fm.uploading)…" : p.count == 1 ? (p[0].dir ? "1 folder selected" : "\(Fmt.bytes(p[0].size)) · \(date(p[0].mtime))")
                     : p.count > 1 ? "\(p.count) of \(n) selected" : n == 1 ? "1 item" : "\(n)\(fm.more ? "+" : "") items").lineLimit(1)
                Spacer(minLength: 4)
                if !p.isEmpty { Button("Download") { download(p) }.buttonStyle(.pill).controlSize(.small) }
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 16).frame(height: max(40, control))
    }

    // MARK: 动作

    private func open(_ e: AgentsFiles.Entry) { if e.dir { fm.go(fm.full(e)) } else { fm.sel = [e.id]; look(e) } }
    private func look(_ e: AgentsFiles.Entry) {
        guard e.size < 500_000_000 else { Toasts.shared.show(String(localized: "“\(e.name)” is too large to preview. Download it instead."), error: true); return }
        Task { if let u = await fm.fetch(e) { preview = u } }
    }
    private func download(_ es: [AgentsFiles.Entry]) {
        #if os(macOS)
        for e in es { store.download(fm.full(e), clean: false) }
        #else
        if let e = es.first { Task { saving = await fm.fetch(e) } }
        #endif
    }
    private func copy(_ es: [AgentsFiles.Entry], move: Bool) { if !es.isEmpty { fm.clip = .init(move: move, target: fm.target, paths: es.map(fm.full)) } }
    private func trash(_ es: [AgentsFiles.Entry]) { fm.trash(es) { deleting = $0 } }
}
