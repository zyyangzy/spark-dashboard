import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - 后台任务追踪（Jobs）
//
// 和网页版一样，全自动、不询问：服务器发现助手启动了后台任务就自己追踪，有关联的合成一张卡片（/agents/api/trackers）。
// 每张卡片一个主进度，模板和数值由服务器算好（view），这里只负责画。
// 本对话有任务在跑时，输入框上方是一行（像改动栏），点开看全部任务、详情和操作。

extension Agents {
    /// 一个追踪（服务器 trk_public 的结果，原样保留 JSON，按需取字段）
    struct Tracker: Identifiable, Equatable {
        let j: AgentsJSON
        init(_ j: AgentsJSON) { self.j = j }
        static func == (a: Tracker, b: Tracker) -> Bool { a.id == b.id && a.updated == b.updated && a.state == b.state && a.j["redesigning"].truthy == b.j["redesigning"].truthy }

        var id: String { j["id"].string ?? "" }
        var title: String { j["title"].str ?? "Background job" }
        var state: String { j["state"].str ?? "designing" }
        var target: String { j["target"].str ?? "local" }
        var engine: Engine { Engine(j["engine"].str) }
        var sid: String? { j["sid"].str }
        var chat: String? { j["chat"].str }
        var tool: String? { j["tool"].str }
        var updated: Double { j["updated"].double ?? 0 }
        var view: JobsProgress { JobsProgress(j["view"]) }
        var rows: [JobsRow] { j["view"]["rows"].array.map(JobsRow.init) }
        var lines: [String] { j["lines"].array.compactMap(\.str) }
        var isLive: Bool { Self.live(state) }
        static func live(_ s: String) -> Bool { ["running", "stalled", "waiting", "designing"].contains(s) }

        var dot: DotState {
            switch state {
            case "running", "waiting": .busy
            case "stalled", "failed": .bad
            default: .ok
            }
        }

        var stateLabel: String { Self.stateLabel(state) }
        static func stateLabel(_ s: String) -> String {
            switch s {
            case "designing": String(localized: "Looking…")
            case "running": String(localized: "Running")
            case "stalled": String(localized: "No Output Lately")
            case "waiting": String(localized: "Waiting for Log")
            case "done": String(localized: "Finished")
            case "failed": String(localized: "Failed")
            case "ended": String(localized: "Ended")
            default: s.capitalized
            }
        }

        var elapsed: String {
            guard let st = j["started"].double else { return "" }
            return JobsFmt.span((j["finished"].double ?? Date().timeIntervalSince1970) - st)
        }

        @MainActor func mine(_ c: Conversation?) -> Bool {
            guard let c else { return false }
            return sid == c.s.id || (chat != nil && chat == c.s.nativeID)
        }
    }
}

/// 一个主进度：第 3 / 10 轮、12 / 48、完成 1 / 3 …（服务器 trk_view）
struct JobsProgress {
    let j: AgentsJSON
    init(_ j: AgentsJSON) { self.j = j }
    var tpl: String { j["tpl"].str ?? "run" }
    var pct: Double? { j["pct"].double.map { min(1, max(0, $0)) } }
    var line: String { j["line"].str ?? "" }

    /// 主进度的一句话；没有可用的进度就是空
    var head: String {
        let cur = j["cur"].double, tot = j["total"].double, label = j["label"].str ?? ""
        switch tpl {
        case "group":
            let bad = j["failed"].int ?? 0
            return "\(JobsFmt.v(cur)) of \(JobsFmt.v(tot)) finished" + (bad > 0 ? " · \(bad) failed" : "")
        case "steps": return "\(j["stage"].str ?? "") · \(JobsFmt.v(cur)) / \(JobsFmt.v(tot))"
        case "service": return (tot ?? 0) > 1 ? "\(JobsFmt.v(cur)) of \(JobsFmt.v(tot)) running" : ""
        default:
            let name = label.prefix(1).uppercased() + label.dropFirst()
            if let cur, let tot, tot > 0 {
                return name.isEmpty ? "\(JobsFmt.v(cur)) of \(JobsFmt.v(tot))" : "\(name) \(JobsFmt.v(cur)) of \(JobsFmt.v(tot))"
            }
            if let cur { return "\(name) \(JobsFmt.v(cur))".trimmingCharacters(in: .whitespaces) }
            return pct != nil ? name : ""
        }
    }

    var metric: String? {
        guard let l = j["metric"]["label"].str, let v = j["metric"]["value"].double else { return nil }
        return "\(l) \(JobsFmt.v(v))\(j["metric"]["pct"].truthy ? "%" : "")"
    }
    var eta: String? { j["eta"].double.flatMap { $0 > 0 ? "about \(JobsFmt.span($0)) left" : nil } }
}

/// 合并卡片里的一个任务
struct JobsRow: Identifiable {
    let j: AgentsJSON
    init(_ j: AgentsJSON) { self.j = j }
    var id: String { j["id"].str ?? "" }
    var title: String { j["title"].str ?? "" }
    var state: String { j["state"].str ?? "running" }
    var right: String {
        if Agents.Tracker.live(state), let p = JobsProgress(j).pct { return "\(Int(p * 100))%" }
        return Agents.Tracker.stateLabel(state)
    }
}

enum JobsFmt {
    /// 和网页 fmtV 一样：≥1000 取整加千分位，≥10 一位小数，其余三位有效数字
    static func v(_ x: Double?) -> String {
        guard let x, x.isFinite else { return "–" }
        if abs(x) >= 1000 { return Int(x.rounded()).formatted() }
        if abs(x) >= 10 { return trim(String(format: "%.1f", x)) }
        return trim(String(format: "%.3g", x))
    }

    private static func trim(_ s: String) -> String {
        guard s.contains("."), !s.contains("e") else { return s }
        var t = s
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t
    }

    static func span(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(Int((Double(s) / 60).rounded())) min" }
        if s < 86400 { return "\(s / 3600) h \(Int((Double(s % 3600) / 60).rounded())) min" }
        return String(format: "%.1f days", Double(s) / 86400)
    }
}

// MARK: - 状态（全局：轮询）

@MainActor @Observable
final class AgentsJobs {
    static let shared = AgentsJobs()

    /// 弹出的表单：手动追踪 / 换个看法
    enum Sheet: Identifiable {
        case track(sid: String, command: String?)
        case redesign(Agents.Tracker)
        var id: String {
            switch self {
            case .track(let s, _): "track-" + s
            case .redesign(let t): "redo-" + t.id
            }
        }
    }

    var trackers: [Agents.Tracker] = []
    var showPopover = false
    var sheet: Sheet?
    var removing: Agents.Tracker?
    /// 展开了"详情"的追踪
    var detailsOpen: Set<String> = []

    @ObservationIgnored private var prevState: [String: String] = [:]
    @ObservationIgnored private var polling = false
    /// 打开对话时已有的事件数：之后的才是实时发生的
    @ObservationIgnored private var liveFrom: [String: Int] = [:]

    // MARK: 轮询（Agents 页面在前台时每 8 秒，和网页一样）

    func run() async {
        guard !polling else { return }
        polling = true
        defer { polling = false }
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .seconds(8))
        }
    }

    func load() async {
        guard let j = try? await AgentsAPI.get("/agents/api/trackers") else { return }
        let ts = j.array.map(Agents.Tracker.init)
        for t in ts {  // 有任务结束：提示一下
            if let p = prevState[t.id], p != t.state, ["done", "failed", "ended"].contains(t.state) {
                Toasts.shared.show("\(t.title) · \(t.stateLabel)", error: t.state == "failed", seconds: 6)
            }
        }
        prevState = Dictionary(ts.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        if ts != trackers { trackers = ts }
    }

    func mine(_ c: Agents.Conversation?) -> [Agents.Tracker] { trackers.filter { $0.mine(c) } }
    func others(_ c: Agents.Conversation?) -> [Agents.Tracker] { trackers.filter { !$0.mine(c) && $0.isLive } }
    func liveCount(_ c: Agents.Conversation?) -> Int { mine(c).filter(\.isLive).count }

    /// 先关掉任务列表再弹别的（iPhone 上它是一张 sheet：等它收起来，不然后一个弹不出来）
    func leave(_ then: @escaping () -> Void) {
        #if os(macOS)
        showPopover = false
        then()
        #else
        let wait = showPopover
        showPopover = false
        guard wait else { then(); return }
        Task { try? await Task.sleep(for: .milliseconds(600)); then() }
        #endif
    }

    /// 某个"详情"是否展开
    func open(_ id: String) -> Binding<Bool> {
        Binding(get: { self.detailsOpen.contains(id) }, set: { if $0 { self.detailsOpen.insert(id) } else { self.detailsOpen.remove(id) } })
    }

    // MARK: 事件钩子（AgentsStore.handle 调用）

    func hello(_ sid: String, _ n: Int) { liveFrom[sid] = max(liveFrom[sid] ?? 0, n) }

    func isLive(_ c: Agents.Conversation, _ e: AgentsJSON) -> Bool {
        !e["spark_history"].truthy && c.events > (liveFrom[c.s.id] ?? 0)
    }

    // MARK: 找最近的后台命令（手动 /track 用，和网页 bgCommand 一样）

    private static let bgRx = try! NSRegularExpression(
        pattern: #"\bnohup\b|\bsetsid\b|[^&>]&\s*(?:disown\b[^\n]*)?(?:;|$)|\btmux\s+new|\bscreen\s+-\w*d|\bsbatch\b|\bdocker\s+(?:run|compose\s+up)\b[^|;\n]*\s-d\b|\bsystemd-run\b"#,
        options: [.anchorsMatchLines])
    private static let notBgRx = try! NSRegularExpression(pattern: #"^\s*(?:kill|pkill|ps|tail|cat|ls|echo|curl)\b"#)
    private static let heredocRx = try! NSRegularExpression(pattern: #"<<-?\s*(['"]?)(\w+)\1[^\n]*\n[\s\S]*?\n\s*\2\s*(?=\n|$)"#)
    private static let sqRx = try! NSRegularExpression(pattern: #"'[^']*'"#)
    private static let dqRx = try! NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
    private static let commentRx = try! NSRegularExpression(pattern: #"(^|\s)#.*$"#)

    private static func sub(_ rx: NSRegularExpression, _ s: String, _ tpl: String) -> String {
        rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: tpl)
    }
    private static func hit(_ rx: NSRegularExpression, _ s: String) -> Bool {
        rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 只看真正执行的命令：去掉 heredoc 正文、引号里的字符串和注释（里面的 & 不算后台运行）
    static func shellSkeleton(_ cmd: String) -> String {
        var s = sub(heredocRx, cmd, "<<HEREDOC")
        s = sub(sqRx, s, "''")
        s = sub(dqRx, s, "\"\"")
        return s.components(separatedBy: "\n").map { sub(commentRx, $0, "$1") }.joined(separator: "\n")
    }

    static func command(_ tl: Agents.Tool) -> String? {
        let i = tl.input
        if tl.name == "Bash" || tl.name == "cmd" { return i["command"].str }
        if tl.name == "acp", tl.kind == "execute" { return i["CommandLine"].str ?? i["command"].str ?? i["cmd"].str }
        return nil
    }

    static func bgCommand(_ tl: Agents.Tool) -> String? {
        guard let cmd = command(tl), !cmd.isEmpty, tl.status != .err else { return nil }
        if tl.input["run_in_background"].truthy { return cmd }
        let sk = shellSkeleton(cmd)
        return hit(bgRx, sk) && !hit(notBgRx, sk) ? cmd : nil
    }

    // MARK: 操作

    private var lang: String { Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh" : "en" }

    func start(_ c: Agents.Conversation, tool: Agents.Tool?, command: String, hint: String) async {
        let body: [String: Any] = ["sid": c.s.id, "tool": tool?.id ?? "", "command": command, "output": String(tool?.output.suffix(6000) ?? ""),
                                   "hint": hint, "context": String(c.lastReply.suffix(3000)), "lang": lang]
        do {
            let t = Agents.Tracker(try await AgentsAPI.post("/agents/api/trackers", body))
            trackers.removeAll { $0.id == t.id }
            trackers.insert(t, at: 0)
            prevState[t.id] = t.state
            showPopover = true
        } catch { Toasts.shared.error(error) }
    }

    /// 手动追踪：默认最近一个后台命令，没有就用最近一个命令；也可以只写说明
    func latestCommand(_ c: Agents.Conversation) -> Agents.Tool? {
        let all = c.blocks.filter { $0.kind == .tools }.flatMap(\.items).reversed()
        return all.first { Self.bgCommand($0) != nil } ?? all.first { Self.command($0) != nil }
    }

    func track(_ c: Agents.Conversation, hint: String) async {
        let tl = latestCommand(c)
        if tl == nil && hint.isEmpty { Toasts.shared.show(String(localized: "Describe the job first")); return }
        await start(c, tool: tl, command: tl.flatMap(Self.command) ?? "", hint: hint)
    }

    /// /track [what to watch]：没写说明就打开表单
    func slash(_ c: Agents.Conversation, _ arg: String) async {
        if arg.isEmpty { askTrack(c); return }
        let tl = c.blocks.filter { $0.kind == .tools }.flatMap(\.items).reversed().first { Self.bgCommand($0) != nil }
        await start(c, tool: tl, command: tl.flatMap(Self.command) ?? "", hint: arg)
    }

    func askTrack(_ c: Agents.Conversation) {
        showPopover = false
        sheet = .track(sid: c.s.id, command: latestCommand(c).flatMap(Self.command))
    }

    func refresh(_ t: Agents.Tracker) async {
        do { try await AgentsAPI.post("/agents/api/trackers/\(t.id)/refresh"); await load() } catch { Toasts.shared.error(error) }
    }

    func redesign(_ t: Agents.Tracker, hint: String) async {
        do { try await AgentsAPI.post("/agents/api/trackers/\(t.id)/redesign", ["hint": hint]); await load() } catch { Toasts.shared.error(error) }
    }

    func remove(_ t: Agents.Tracker) async {
        do {
            try await AgentsAPI.post("/agents/api/trackers/\(t.id)/remove")
            trackers.removeAll { $0.id == t.id }
        } catch { Toasts.shared.error(error) }
    }
}

// MARK: - 输入框上方的一行：本对话的任务（像改动栏）

struct AgentsJobsBar: View {
    let conv: Agents.Conversation
    @State private var jobs = AgentsJobs.shared

    var body: some View {
        let live = jobs.mine(conv).filter(\.isLive)
        if let t = live.first {
            let v = t.view
            Button { jobs.showPopover = true } label: {
                HStack(spacing: 8) {
                    StatusDot(state: t.dot)
                    Text(t.title).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                    if v.pct == nil, !v.head.isEmpty {
                        Text(v.head).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let p = v.pct {
                        ProgressView(value: p).progressViewStyle(.linear).frame(width: 60).accessibilityHidden(true)
                        Text("\(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if live.count > 1 {
                        Text("+\(live.count - 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.up").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .background(.background, in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.7), lineWidth: 0.5))
            .help("Show Jobs")
        }
    }
}

struct JobsIcon: View {
    let state: String
    var body: some View {
        Group {
            switch state {
            case "done": Image(systemName: "checkmark").foregroundStyle(.green)
            case "failed": Image(systemName: "xmark").foregroundStyle(.red)
            case "stalled": StatusDot(state: .bad)
            case "ended": Image(systemName: "minus").foregroundStyle(.secondary)
            default: StatusDot(state: .busy)
            }
        }
        .font(.caption.weight(.semibold))
        .frame(width: 14)
        .accessibilityLabel(Agents.Tracker.stateLabel(state))
    }
}

// MARK: - 工具栏按钮 + 弹出框（全部任务）

struct AgentsJobsToolbarButton: View {
    @State private var jobs = AgentsJobs.shared
    @State private var store = AgentsStore.shared

    var body: some View {
        let n = jobs.liveCount(store.conv)
        Button { jobs.showPopover.toggle() } label: {
            Label { Text("Jobs") } icon: { JobsGlyph() }
                .labelStyle(.iconOnly)
        }
        .modifier(AgentsTopIcon())
        .badge(n)
        .help(n > 0 ? "Jobs · \(n) running" : "Jobs")
        #if os(macOS)
        .popover(isPresented: $jobs.showPopover, arrowEdge: .bottom) {
            AgentsJobsPopover()
        }
        #endif   // iPhone：由 Agents 根视图弹出（在对话里点那一行也要能打开）
    }
}

struct AgentsJobsPopover: View {
    /// 放在右侧面板里（不是弹出框）：不固定宽高、不再显示"Jobs"标题
    var embedded = false
    @State private var jobs = AgentsJobs.shared
    @State private var store = AgentsStore.shared

    var body: some View {
        let c = store.conv
        let mine = jobs.mine(c)
        let others = jobs.others(c)
        // 默认只看正在跑的（都结束了就看最近一个），其余收进 Earlier
        let live = mine.filter(\.isLive)
        let over = mine.filter { !$0.isLive }.sorted { ($0.j["finished"].double ?? 0) > ($1.j["finished"].double ?? 0) }
        let show = live.isEmpty ? Array(over.prefix(1)) : live
        let old = live.isEmpty ? Array(over.dropFirst()) : over
        VStack(alignment: .leading, spacing: 0) {
            if !embedded { Text("Jobs").font(.headline).padding([.horizontal, .top], 16).padding(.bottom, 10) }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(show) { t in JobsCard(t: t, other: false) }
                    if mine.isEmpty && (c != nil || others.isEmpty) {
                        Text(c != nil
                             ? "No background jobs in this chat. When the agent starts one, its progress appears here on its own."
                             : "Open a chat to see its jobs.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 6)
                    }
                    if !old.isEmpty {
                        DisclosureGroup(isExpanded: jobs.open("old")) {
                            VStack(spacing: 10) { ForEach(old) { t in JobsCard(t: t, other: false) } }.padding(.top, 8)
                        } label: {
                            HStack { Text("Earlier"); Spacer(); Text("\(old.count)").foregroundStyle(.secondary) }.font(.callout)
                        }
                    }
                    if !others.isEmpty {
                        Text("Other Chats").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
                        ForEach(others) { t in JobsCard(t: t, other: true) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, embedded ? 14 : 0)
                .padding(.bottom, 16)
            }
            .frame(maxHeight: embedded ? nil : 560)
            .fixedSize(horizontal: false, vertical: true)
            .scrollDisabled(embedded)
        }
        .frame(width: embedded ? nil : 400)
        .task { await jobs.load() }
    }
}

// MARK: - 一个任务的卡片

struct JobsCard: View {
    let t: Agents.Tracker
    /// 别的对话的任务：只显示一句话和进度
    let other: Bool
    @State private var jobs = AgentsJobs.shared

    var body: some View {
        let st = t.state, v = t.view, rows = t.rows
        let shown = t.isLive || st == "failed" ? 5 : 0
        VStack(alignment: .leading, spacing: 8) {
            header
            if t.isLive && st != "designing" { progress(v, rows.isEmpty) } else if st == "done", let m = v.metric { line(m) }
            if !other {
                if !rows.isEmpty && shown > 0 { rowList(rows.prefix(shown)) }
                if st == "failed", !v.line.isEmpty {
                    Text(v.line).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled).lineLimit(3)
                }
                notes
                details(rows.dropFirst(shown), more: shown > 0)
            }
        }
        .padding(12)
        .innerBlock(.background)
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            JobsIcon(state: t.state).frame(height: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(.callout.weight(.semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Menu {
                Button("Update Now") { Task { await jobs.refresh(t) } }
                Button("Change What’s Shown…") { jobs.leave { jobs.sheet = .redesign(t) } }
                    .disabled(t.state == "designing" || t.j["redesigning"].truthy)
                if let log = t.j["source"]["log"].str ?? t.j["source"]["out"].str {
                    Button("Copy Log Path") { Clipboard.copy(log) }
                }
                Divider()
                Button(t.isLive ? "Stop Tracking…" : "Remove…", role: .destructive) {
                    jobs.leave { jobs.removing = t }
                }
            } label: { Image(systemName: "ellipsis").frame(minWidth: 24, minHeight: 20).contentShape(.rect) }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Job Actions")
                .accessibilityLabel("Job Actions")
        }
    }

    private var subtitle: String {
        let el = t.elapsed
        let parts = t.isLive ? [other ? Agents.targetName(t.target) : "", el.isEmpty ? "" : "\(el) so far"]
            : [other ? Agents.targetName(t.target) : "", t.stateLabel, el.isEmpty ? "" : "took \(el)"]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 一个主进度 + 一行补充；认不出进度时显示最后一行输出
    @ViewBuilder private func progress(_ v: JobsProgress, _ single: Bool) -> some View {
        if let p = v.pct {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(v.head.isEmpty ? String(localized: "Progress") : v.head).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 6)
                    Text("\(Int(p * 100))%").foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.caption)
                ProgressView(value: p).progressViewStyle(.linear).controlSize(.small)
            }
            .accessibilityElement(children: .combine)
        } else if !v.head.isEmpty {
            Text(v.head).font(.caption.weight(.medium))
        }
        let foot = [v.metric, v.eta, t.state == "stalled" ? Agents.Tracker.stateLabel("stalled") : nil].compactMap { $0 }.joined(separator: " · ")
        if !foot.isEmpty { line(foot) }
        if v.pct == nil && single && !other && !v.line.isEmpty {
            Text(v.line).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
    }

    private func rowList(_ rows: ArraySlice<JobsRow>) -> some View {
        VStack(spacing: 6) {
            ForEach(Array(rows)) { r in
                HStack(spacing: 8) {
                    JobsIcon(state: r.state)
                    Text(r.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(r.right).foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func details(_ rest: ArraySlice<JobsRow>, more: Bool) -> some View {
        if !rest.isEmpty || !t.lines.isEmpty {
            DisclosureGroup(isExpanded: jobs.open(t.id)) {
                VStack(alignment: .leading, spacing: 8) {
                    if !rest.isEmpty { rowList(rest) }
                    if !t.lines.isEmpty {
                        Text(t.lines.joined(separator: "\n"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .innerBlock()
                    }
                }
                .padding(.top, 6)
            } label: {
                HStack {
                    Text("Details")
                    Spacer()
                    if !rest.isEmpty { Text(more ? "\(rest.count) more" : "\(rest.count) jobs").foregroundStyle(.secondary) }
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder private var notes: some View {
        let j = t.j
        if let e = j["error"].str { line(e, .orange) }
        if j["redesigning"].truthy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Setting up what you asked to see…")
            }.font(.caption).foregroundStyle(.secondary)
        }
        if let e = j["redesign_error"].str { line("Couldn’t change it: " + e, .orange) }
        if t.isLive, j["poll_error"].str != nil { line(String(localized: "Can’t reach the machine right now"), .orange) }
    }

    private func line(_ s: String, _ color: Color? = nil) -> some View {
        Text(s).font(.caption).foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 表单：Track a Job / Change What’s Shown

struct AgentsJobSheet: View {
    let sheet: AgentsJobs.Sheet
    @Environment(\.dismiss) private var dismiss
    @State private var hint = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .lineLimit(4)
            TextField(placeholder, text: $hint, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirm) { go() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConfirm)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 440)
        #else
        .presentationDetents([.medium])
        #endif
    }

    private var title: String {
        if case .redesign = sheet { return String(localized: "Change What’s Shown") }
        return String(localized: "Track a Job")
    }
    private var confirm: String {
        if case .redesign = sheet { return String(localized: "Change") }
        return String(localized: "Track")
    }
    private var placeholder: String {
        if case .redesign = sheet { return String(localized: "What do you want to see? e.g. epochs and val accuracy") }
        return String(localized: "What to watch (optional): log path, epochs, metrics…")
    }
    private var message: String {
        switch sheet {
        case .redesign(let t): return t.title
        case .track(_, let cmd):
            if let cmd { return String(localized: "Spark will track the job started by: ") + String(cmd.prefix(160)) }
            return String(localized: "Describe the job (where it logs, what it runs).")
        }
    }
    private var canConfirm: Bool {
        if case .track(_, nil) = sheet { return !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return true
    }

    private func go() {
        let h = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        let jobs = AgentsJobs.shared
        switch sheet {
        case .redesign(let t): Task { await jobs.redesign(t, hint: h) }
        case .track(let sid, _):
            if let c = AgentsStore.shared.convs[sid] { Task { await jobs.track(c, hint: h) } }
        }
        dismiss()
    }
}

/// 顶栏 Jobs 图标：三根细竖线 + 底线，和网页的 i-chart（M4 20V10 M10 20V4 M16 20v-7 M22 20H2）同一个线稿
struct JobsGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let k = size.width / 24
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }
            var p = Path()
            p.move(to: pt(4, 20)); p.addLine(to: pt(4, 10))
            p.move(to: pt(10, 20)); p.addLine(to: pt(10, 4))
            p.move(to: pt(16, 20)); p.addLine(to: pt(16, 13))
            p.move(to: pt(22, 20)); p.addLine(to: pt(2, 20))
            ctx.stroke(p, with: .foreground, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}
