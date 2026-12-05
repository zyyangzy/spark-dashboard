import SwiftUI
import AppKit

// MARK: - 临时提问（Quick Question）：项目上的浮动小窗
//
// 和网页版一样：在项目里随手问几句，只读模式，不进对话列表；关掉后服务器连记录一起删（页面关了 20 分钟没人看也删）。
// 可以"保留为对话"（Keep）。一次只有一个；换项目会确认。助手只在标题栏选，问过之后固定。
// 这次提问属于哪个项目：等待创建时换了项目 / 关了窗口，迟到的会话直接关掉，不发（"quick question stays in its project"）。
//
// Mac 上是一个真正的浮动面板（NSPanel，utility 级别，App 不在前台时自动隐藏，像 HIG 的 Panels）：
// 可以拖到屏幕任意位置、和主窗口并排；最小化后变成一个可以拖动的胶囊（同一个面板缩小），单击展开。

@MainActor @Observable
final class AgentsQuickQuestion {
    static let shared = AgentsQuickQuestion()

    struct Project: Codable, Equatable {
        var path: String
        var name: String
        var target: String
    }

    /// 只读模式（和网页 QA_MODE 一样）
    static func mode(_ e: Agents.Engine) -> String {
        switch e {
        case .codex: "read-only"
        default: "plan"
        }
    }

    private(set) var project: Project?
    var engine: Agents.Engine = .claude
    private(set) var conv: Agents.Conversation?
    var minimized = false
    var input = ""
    var focusToken = 0
    var confirmClose = false
    var confirmSwitch: Project?

    @ObservationIgnored private var sse: AgentsSSE?
    @ObservationIgnored private var creating: (project: Project, task: Task<Agents.Summary, Error>)?
    @ObservationIgnored private var panel: QuickQuestionPanel?
    @ObservationIgnored private var restored = false
    /// 面板展开时的位置 / 大小，和最小化胶囊的位置（nil = 主窗口右下角）
    @ObservationIgnored private var frame: NSRect? = UserDefaults.standard.string(forKey: "agents.qq.frame").map(NSRectFromString)
    @ObservationIgnored private var pillOrigin: NSPoint?

    var isBusy: Bool { conv.map { ["running", "starting"].contains($0.s.status) } ?? false }
    var canKeep: Bool { conv.map { $0.s.nativeID != nil && !$0.blocks.isEmpty } ?? false }
    var engines: [Agents.Engine] { Agents.Engine.allCases.filter { $0.available(on: project?.target ?? "local") } }

    // MARK: 打开 / 关闭

    /// 在某个项目里打开（已经开着同一个就展开；有内容的另一个项目要先确认）
    func ask(_ p: Project) {
        if project == p { minimized = false; show(); focusToken += 1; return }
        if let c = conv, !c.blocks.isEmpty, project != nil { confirmSwitch = p; show(); return }
        begin(p)
    }

    func begin(_ p: Project) {
        discard()
        project = p
        let st = AgentsStore.shared
        engine = st.engine.available(on: p.target) ? st.engine : .claude
        minimized = false
        input = ""
        save()
        show()
        focusToken += 1
    }

    /// 当前项目（菜单命令用）：打开的对话所在项目，否则新对话选的文件夹
    func currentProject() -> Project? {
        let st = AgentsStore.shared
        let projects = st.sidebar?.projects ?? []
        if let c = st.conv {
            let cwd = c.info.cwd ?? c.s.cwd
            if let p = projects.first(where: { $0.path == cwd }) { return Project(path: p.path, name: p.name, target: c.s.target) }
            return nil
        }
        let d = st.draft.cwd
        guard !d.isEmpty else { return nil }
        let abs = d == "~" || d.hasPrefix("~/") ? st.home + d.dropFirst() : d
        let p = projects.first { $0.path == abs }
        return Project(path: p?.path ?? abs, name: p?.name ?? AgentsFmt.base(abs), target: st.target)
    }

    /// 关掉并删除（服务器负责删记录）
    private func discard() {
        if let cr = creating {  // 还在创建：好了也立刻关掉
            creating = nil
            Task { if let s = try? await cr.task.value { _ = try? await AgentsAPI.post("/agents/api/sessions/\(s.id)/close") } }
        }
        sse?.stop(); sse = nil
        if let c = conv { Task { _ = try? await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/close") } }
        conv = nil
    }

    func close() {
        discard()
        project = nil
        input = ""
        confirmClose = false
        save()
        panel?.orderOut(nil)
    }

    /// 关闭按钮：问过东西的先确认（关掉会删除）
    func requestClose() {
        if let c = conv, !c.blocks.isEmpty { confirmClose = true } else { close() }
    }

    /// 保留为项目里的普通对话，在主窗口打开
    func keep() async {
        guard let c = conv else { return }
        do {
            try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/keep")
            sse?.stop(); sse = nil
            conv = nil
            project = nil
            save()
            panel?.orderOut(nil)
            let st = AgentsStore.shared
            st.open(c.s)
            Task { await st.loadSidebar(refresh: true) }
            Toasts.shared.show(String(localized: "Kept as a chat in this project"))
        } catch { Toasts.shared.error(error) }
    }

    func setMinimized(_ on: Bool) {
        minimized = on
        if on { pillOrigin = nil }
        save()
        layout()
        if !on { focusToken += 1 }
    }

    // MARK: 发送

    func send() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if let c = conv, c.s.isBusy { await interrupt() }
            return
        }
        guard let p0 = project else { return }
        input = ""
        do {
            if conv == nil {
                if creating == nil || creating?.project != p0 {
                    let e = engine
                    let st = AgentsStore.shared
                    var body: [String: Any] = ["engine": e.rawValue, "target": p0.target, "cwd": p0.path, "mode": Self.mode(e), "ephemeral": true]
                    if p0.target == st.target {
                        body["model"] = st.draftModel(e)
                        body["effort"] = st.draftEffort(e)
                    }
                    creating = (p0, Task { Agents.Summary(try await AgentsAPI.post("/agents/api/sessions", body)) })
                }
                guard let cr = creating else { return }
                let s = try await cr.task.value
                if creating?.task == cr.task { creating = nil }
                guard project == p0 else {  // 等待期间换了项目 / 关了窗口：迟到的会话关掉，不发
                    _ = try? await AgentsAPI.post("/agents/api/sessions/\(s.id)/close")
                    return
                }
                if conv == nil {
                    conv = Agents.Conversation(s)
                    save()
                    connect()
                }
                for _ in 0..<300 where conv?.s.status == "starting" { try? await Task.sleep(for: .milliseconds(200)) }
                guard project == p0, let c = conv else { return }
                if c.s.status == "error" { throw SparkError.http(0, c.s.error ?? "failed to start") }
            }
            guard project == p0, let c = conv else { return }
            try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/send", ["text": text])
        } catch {
            Toasts.shared.error(error)
            if project == p0 && input.isEmpty { input = text }
        }
    }

    func interrupt() async {
        guard let c = conv else { return }
        _ = try? await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/control", ["action": "interrupt"])
    }

    // MARK: 事件流

    private func connect() {
        guard let c = conv, sse == nil else { return }
        let id = c.s.id
        let s = AgentsSSE(url: AgentsAPI.url("/agents/api/sessions/\(id)/events?since=\(c.events)")) { [weak self] items in
            self?.handle(id, items)
        }
        sse = s
        s.start()
    }

    private func handle(_ id: String, _ items: [AgentsSSE.Item]) {
        guard let c = conv, c.s.id == id, sse != nil else { return }
        var changed = false
        for it in items {
            switch it {
            case .hello(let d):
                c.s.merge(d)
                if ["disconnected", "error"].contains(c.s.status), c.s.nativeID != nil {
                    Task { _ = try? await AgentsAPI.post("/agents/api/sessions/\(id)/revive") }
                }
                changed = true
            case .caught(let n):
                if n > c.events { c.events = n }
            case .ping(let d):
                if let n = d["n"].int, n > c.events { sse?.stop(); sse = nil; connect(); return }
                if let st = d["status"].str, st != c.s.status { c.s.status = st; changed = true }
            case .message(let n, let e):
                if let n, n <= c.events { continue }
                c.events = n ?? c.events + 1
                if e["type"].str == "spark_btw" { continue }
                c.apply(e)
                if e["type"].str == "spark_status", c.s.nativeID == nil { Task { await syncNative(c) } }
                changed = true
            case .closed:
                sse?.stop(); sse = nil
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    if conv === c { connect() }
                }
                return
            }
        }
        if changed { c.version += 1 }
    }

    /// 原生 id 在第一轮开始后才有（"保留"要用）
    private func syncNative(_ c: Agents.Conversation) async {
        guard let j = try? await AgentsAPI.get("/agents/api/sessions?all=1"),
              let s = j.array.first(where: { $0["id"].string == c.s.id }), let n = s["native_id"].str else { return }
        c.s.nativeID = n
        c.version += 1
    }

    // MARK: 保存 / 恢复（重开 App 后接上服务器还留着的那个）

    private func save() {
        let d = UserDefaults.standard
        guard let p = project else { d.removeObject(forKey: "agents.qq"); return }
        var o: [String: Any] = ["path": p.path, "name": p.name, "target": p.target, "engine": engine.rawValue, "min": minimized]
        if let c = conv { o["sid"] = c.s.id }
        d.set(o, forKey: "agents.qq")
    }

    func restore() async {
        guard !restored else { return }
        restored = true
        guard let o = UserDefaults.standard.dictionary(forKey: "agents.qq"), let path = o["path"] as? String else { return }
        project = Project(path: path, name: o["name"] as? String ?? AgentsFmt.base(path), target: o["target"] as? String ?? "local")
        engine = Agents.Engine(o["engine"] as? String)
        minimized = o["min"] as? Bool ?? false
        if let sid = o["sid"] as? String, let j = try? await AgentsAPI.get("/agents/api/sessions?all=1"),
           let s = j.array.first(where: { $0["id"].string == sid && $0["ephemeral"].truthy }) {
            conv = Agents.Conversation(Agents.Summary(s))
            connect()
        }
        save()
        show()
    }

    // MARK: 面板

    private func show() {
        if panel == nil {
            let p = QuickQuestionPanel()
            let host = NSHostingView(rootView: AgentsQuickQuestionView())
            host.sizingOptions = []
            p.contentView = host
            p.onMoved = { [weak self] in self?.remember() }
            panel = p
        }
        layout()
        panel?.orderFrontRegardless()
        panel?.makeKey()
    }

    private func mainFrame() -> NSRect {
        let w = NSApp.windows.first { $0.isVisible && !($0 is NSPanel) && $0.frame.width > 600 }
        return w?.frame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }

    /// 展开：上次的位置和大小（没有就在主窗口右下角）；最小化：胶囊在上次拖到的位置，否则主窗口右下角
    fileprivate func layout() {
        guard let p = panel else { return }
        let m = mainFrame()
        if minimized {
            p.styleMask.remove(.resizable)
            let size = NSSize(width: min(320, max(150, pillWidth())), height: 40)
            let o = pillOrigin ?? NSPoint(x: m.maxX - size.width - 20, y: m.minY + 20)
            p.setFrame(NSRect(origin: o, size: size), display: true, animate: false)
        } else {
            p.styleMask.insert(.resizable)
            var f = frame ?? NSRect(x: m.maxX - 400 - 20, y: m.minY + 20, width: 400, height: min(560, m.height - 40))
            if let s = NSScreen.screens.first(where: { $0.visibleFrame.intersects(f) })?.visibleFrame ?? NSScreen.main?.visibleFrame {
                f.size.width = min(f.width, s.width); f.size.height = min(f.height, s.height)
                f.origin.x = min(max(f.minX, s.minX), s.maxX - f.width)
                f.origin.y = min(max(f.minY, s.minY), s.maxY - f.height)
            }
            p.setFrame(f, display: true, animate: false)
        }
        p.invalidateShadow()
    }

    private func pillWidth() -> CGFloat {
        let t = String(localized: "Quick Question") + " · " + (project?.name ?? "")
        let w = (t as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)]).width
        return w + 16 + 8 + 8 + 32
    }

    fileprivate func remember() {
        guard let p = panel else { return }
        if minimized { pillOrigin = p.frame.origin } else {
            frame = p.frame
            UserDefaults.standard.set(NSStringFromRect(p.frame), forKey: "agents.qq.frame")
        }
    }

    /// 拖动（标题栏 / 胶囊）：按屏幕坐标移动面板
    @ObservationIgnored private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    fileprivate func drag(_ ended: Bool) {
        guard let p = panel else { return }
        let m = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (m, p.frame.origin) }
        guard let s = dragStart else { return }
        p.setFrameOrigin(NSPoint(x: s.origin.x + m.x - s.mouse.x, y: s.origin.y + m.y - s.mouse.y))
        if ended { dragStart = nil; remember() }
    }
}

/// 无边框的浮动面板：能成为 key（要打字），App 不在前台时隐藏
final class QuickQuestionPanel: NSPanel {
    var onMoved: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 560), styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        minSize = NSSize(width: 300, height: 260)
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        title = String(localized: "Quick Question")
        NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onMoved?() }
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - 面板内容

struct AgentsQuickQuestionView: View {
    @State private var qq = AgentsQuickQuestion.shared

    var body: some View {
        if qq.project != nil {
            if qq.minimized { pill } else { window }
        }
    }

    // MARK: 最小化：胶囊（整个都能拖；不动就是单击展开）

    private var pill: some View {
        let st = qq.conv?.s.status
        return HStack(spacing: 8) {
            StatusDot(state: st == nil ? .off : Agents.dotState(st!))
            Text("Quick Question · \(qq.project?.name ?? "")")
                .font(.body.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { _ in qq.drag(false) }
            .onEnded { _ in qq.drag(true) })
        .onTapGesture { withAnimation(.smooth(duration: 0.2)) { qq.setMinimized(false) } }
        .help("Show Quick Question")
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Show Quick Question")
    }

    // MARK: 展开

    private var window: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            content(qq.conv)
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.outer))
        .confirmationDialog("Close and delete this quick question?", isPresented: $qq.confirmClose) {
            Button("Close and Delete", role: .destructive) { qq.close() }
            if qq.canKeep { Button("Keep as Chat") { Task { await qq.keep() } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The conversation is deleted unless you keep it as a chat in “\(qq.project?.name ?? "")”.")
        }
        .confirmationDialog("Start a new quick question?", isPresented: Binding(get: { qq.confirmSwitch != nil }, set: { if !$0 { qq.confirmSwitch = nil } })) {
            Button("Start New", role: .destructive) { if let p = qq.confirmSwitch { qq.confirmSwitch = nil; qq.begin(p) } }
            Button("Cancel", role: .cancel) { qq.confirmSwitch = nil }
        } message: {
            Text("The quick question in “\(qq.project?.name ?? "")” will be closed and deleted.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            // 助手选择器只在标题栏；问过之后助手就固定了
            if qq.conv == nil {
                Menu {
                    Picker("Agent", selection: $qq.engine) {
                        ForEach(qq.engines) { e in Label(e.title, systemImage: e.symbol).tag(e) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Image(systemName: qq.engine.symbol).foregroundStyle(.tint)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .help("\(qq.engine.title) — Choose the Agent")
            } else {
                Image(systemName: qq.engine.symbol).foregroundStyle(.tint)
                    .help(qq.engine.title)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("Quick Question").font(.callout.weight(.semibold))
                Text(qq.project?.name ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(qq.project?.path ?? "")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { _ in qq.drag(false) }
                .onEnded { _ in qq.drag(true) })
            if qq.canKeep {
                Button("Keep") { Task { await qq.keep() } }
                    .controlSize(.small)
                    .help("Keep this as a chat in the project")
            }
            Button { withAnimation(.smooth(duration: 0.2)) { qq.setMinimized(true) } } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless)
                .help("Minimize")
                .accessibilityLabel("Minimize")
            Button { qq.requestClose() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Close and Delete")
                .accessibilityLabel("Close and Delete")
        }
        .fontWeight(.medium)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder private func content(_ c: Agents.Conversation?) -> some View {
        if let c, !c.blocks.isEmpty {
            AgentsQuickQuestionTranscript(conv: c)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "questionmark.bubble").font(.largeTitle).foregroundStyle(.tint)
                Text("Reads this project without changing it. Deleted when closed, unless you keep it as a chat.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if c != nil {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); AgentsShimmerText(text: String(localized: "Working…")) }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @State private var height: CGFloat = 18

    private var composer: some View {
        let busy = qq.isBusy && qq.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 6) {
            AgentsTextView(text: $qq.input, height: $height, composing: .constant(false), focusToken: qq.focusToken, onKey: { k in
                switch k {
                case .send: Task { await qq.send() }; return true
                case .escape:
                    if qq.conv?.s.status == "running" { Task { await qq.interrupt() }; return true }
                    return false
                default: return false
                }
            }, onFiles: { _ in }, onImage: { _, _ in })
            .frame(height: min(max(height, 18), 140))
            .overlay(alignment: .topLeading) {
                if qq.input.isEmpty {
                    Text("Ask about this project…").foregroundStyle(.tertiary).allowsHitTesting(false)
                        .font(.system(size: NSFont.systemFontSize + 1))
                }
            }
            .padding(.vertical, 6)
            Button { Task { await qq.send() } } label: {
                Image(systemName: busy ? "stop.fill" : "arrow.up")
                    .fontWeight(.semibold)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .help(busy ? "Stop" : "Send")
            .accessibilityLabel(busy ? "Stop" : "Send")
            .disabled(!busy && qq.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(.background.opacity(0.7), in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.7), lineWidth: 0.5))
        .padding(10)
    }
}

/// 临时提问的对话内容（复用对话的块）
struct AgentsQuickQuestionTranscript: View {
    let conv: Agents.Conversation
    @State private var pos = ScrollPosition(edge: .bottom)
    @State private var atBottom = true

    var body: some View {
        let _ = conv.version
        let first = conv.firstPending
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(conv.blocks) { b in
                    AgentsBlockView(block: b, conv: conv, isFirstPending: b === first)
                }
                if ["running", "starting"].contains(conv.s.status) && !conv.hasLive && conv.pending.isEmpty {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); AgentsShimmerText(text: String(localized: "Working…")) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($pos)
        .defaultScrollAnchor(.bottom)
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 80
        } action: { _, v in atBottom = v }
        .onChange(of: conv.version) { if atBottom { pos.scrollTo(edge: .bottom) } }
    }
}
