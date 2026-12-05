import SwiftUI
import AppKit

// MARK: - 后台任务追踪（Jobs）
//
// 和网页版一样：对话里的助手启动后台任务（nohup / & / tmux / sbatch / run_in_background …）时，输入框上方问一句要不要追踪；
// 同意后服务器请这个对话的助手按任务设计 1–10 个进度条，每 15 秒读一次日志（/agents/api/trackers）。
// Mac 上没有右侧检查器：本对话的任务在输入框上方是一行（像改动栏），点开是工具栏 Jobs 按钮的弹出框（全部任务、详情、操作）。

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
        var bars: [AgentsJSON] { j["bars"].array }
        var values: AgentsJSON { j["values"] }
        var lines: [String] { j["lines"].array.compactMap(\.str) }
        var isLive: Bool { ["running", "stalled", "waiting", "designing"].contains(state) }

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
            case "designing": String(localized: "Designing…")
            case "running": String(localized: "Running")
            case "stalled": String(localized: "No Output Lately")
            case "waiting": String(localized: "Waiting for Log")
            case "done": String(localized: "Finished")
            case "failed": String(localized: "Failed")
            case "ended": String(localized: "Process Ended")
            default: s.capitalized
            }
        }

        /// 读的是什么：日志文件名 / tmux / slurm / pid / 进程匹配
        var source: String {
            let s = j["source"]
            if let l = s["log"].str { return AgentsFmt.base(l) }
            if let t = s["tmux"].str { return "tmux " + t }
            if let x = s["slurm"].str { return "slurm " + x }
            if let p = s["pid"].string { return "pid " + p }
            return s["match"].str ?? ""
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

// MARK: - 状态（全局：轮询、检测、询问）

@MainActor @Observable
final class AgentsJobs {
    static let shared = AgentsJobs()

    struct Offer: Identifiable {
        let key: String
        let tool: Agents.Tool
        let cmd: String
        var id: String { key }
    }

    /// 弹出的表单：手动追踪 / 重新设计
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
    /// 会话 id -> 待询问的后台命令（一次只问第一个）
    var offers: [String: [Offer]] = [:]
    /// 展开了"详情"的追踪
    var detailsOpen: Set<String> = []

    @ObservationIgnored private var prevState: [String: String] = [:]
    @ObservationIgnored private var polling = false
    // 检测：只看打开对话之后实时发生的事件（重放的历史不问）
    @ObservationIgnored private var liveFrom: [String: Int] = [:]
    @ObservationIgnored private var scanIdx: [String: Int] = [:]
    @ObservationIgnored private var scanRun: [String: Set<String>] = [:]
    @ObservationIgnored private var lastLive: [String: Bool] = [:]
    @ObservationIgnored private var declined: [String] = UserDefaults.standard.stringArray(forKey: "agents.trkNo") ?? []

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

    // MARK: 事件钩子（AgentsStore.handle 调用）

    func hello(_ sid: String, _ n: Int) { liveFrom[sid] = max(liveFrom[sid] ?? 0, n) }

    func isLive(_ c: Agents.Conversation, _ e: AgentsJSON) -> Bool {
        let live = !e["spark_history"].truthy && c.events > (liveFrom[c.s.id] ?? 0)
        lastLive[c.s.id] = live
        return live
    }

    /// 只看新出现的和还在运行的工具调用；结束时是后台命令就加一条询问
    func scan(_ c: Agents.Conversation) {
        let sid = c.s.id
        guard lastLive[sid] == true else { return }
        let order = c.blocks.lazy.filter { $0.kind == .tools }.flatMap(\.items)
        guard let start = scanIdx[sid] else {
            scanIdx[sid] = order.count
            scanRun[sid] = Set(order.filter { $0.status == .run }.map(\.id))
            return
        }
        var run = scanRun[sid] ?? []
        let all = Array(order)
        if start < all.count { for t in all[start...] { run.insert(t.id) } }
        scanIdx[sid] = all.count
        for id in run {
            guard let tl = c.tools[id] else { run.remove(id); continue }
            if tl.status == .run { continue }
            run.remove(id)
            guard let cmd = Self.bgCommand(tl) else { continue }
            let key = (c.s.nativeID ?? c.s.id) + ":" + tl.id
            if !declined.contains(key), !trackers.contains(where: { $0.tool == tl.id }), !(offers[sid] ?? []).contains(where: { $0.key == key }) {
                offers[sid, default: []].append(Offer(key: key, tool: tl, cmd: cmd))
            }
        }
        scanRun[sid] = run
    }

    func dismissOffer(_ c: Agents.Conversation) {
        guard let of = offers[c.s.id]?.first else { return }
        declined.append(of.key)
        declined = Array(declined.suffix(300))
        UserDefaults.standard.set(declined, forKey: "agents.trkNo")
        offers[c.s.id]?.removeFirst()
    }

    // MARK: 检测后台命令（和网页 bgCommand / shellSkeleton 一样）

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

    func start(_ c: Agents.Conversation, tool: Agents.Tool?, command: String, hint: String, offerKey: String? = nil) async {
        let body: [String: Any] = ["sid": c.s.id, "tool": tool?.id ?? "", "command": command, "output": String(tool?.output.suffix(6000) ?? ""),
                                   "hint": hint, "context": String(c.lastReply.suffix(3000)), "lang": lang]
        do {
            let t = Agents.Tracker(try await AgentsAPI.post("/agents/api/trackers", body))
            trackers.insert(t, at: 0)
            prevState[t.id] = t.state
            if let k = offerKey { offers[c.s.id]?.removeAll { $0.key == k } }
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

// MARK: - 询问："Track this background job?"（输入框上方）

struct AgentsTrackOffer: View {
    let conv: Agents.Conversation
    @State private var jobs = AgentsJobs.shared
    @State private var hint = ""

    var body: some View {
        if let of = jobs.offers[conv.s.id]?.first {
            let more = (jobs.offers[conv.s.id]?.count ?? 1) - 1
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chart.bar.xaxis").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Track this background job?").fontWeight(.semibold)
                            if more > 0 { Text("\(more) more after this").font(.caption).foregroundStyle(.secondary) }
                        }
                        Text(of.cmd.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).prefix(140))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(of.cmd)
                    }
                }
                HStack(spacing: 8) {
                    TextField("What to watch (optional)", text: $hint)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(.fill.tertiary, in: .capsule)
                        .onSubmit(track)
                    Button("Not Now") { jobs.dismissOffer(conv) }
                    Button("Track Progress", action: track)
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .rect(cornerRadius: Radius.outer))
            .id(of.key)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func track() {
        guard let of = jobs.offers[conv.s.id]?.first else { return }
        let h = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        hint = ""
        let c = conv
        Task { await jobs.start(c, tool: of.tool, command: of.cmd, hint: h, offerKey: of.key) }
    }
}

// MARK: - 输入框上方的一行：本对话的任务（像改动栏）

struct AgentsJobsBar: View {
    let conv: Agents.Conversation
    @State private var jobs = AgentsJobs.shared

    var body: some View {
        let mine = jobs.mine(conv)
        if let t = mine.first(where: \.isLive) ?? mine.first {
            Button { jobs.showPopover = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.xaxis").foregroundStyle(.secondary).frame(width: 16)
                    Text(t.title).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                    if let p = JobsBars.mainFraction(t) {
                        ProgressView(value: p).progressViewStyle(.linear).tint(JobsBars.tint(t)).frame(width: 90)
                        Text("\(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    JobsStateLabel(t: t)
                    if mine.count > 1 {
                        Text("+\(mine.count - 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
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

struct JobsStateLabel: View {
    let t: Agents.Tracker
    var body: some View {
        HStack(spacing: 5) {
            if t.state == "designing" || t.j["redesigning"].truthy {
                ProgressView().controlSize(.mini)
            } else {
                StatusDot(state: t.dot)
            }
            Text(t.stateLabel)
                .foregroundStyle(t.state == "failed" ? AnyShapeStyle(.red) : t.state == "done" ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
        }
        .font(.caption)
        .fixedSize()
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
        }
        .modifier(AgentsTopIcon())
        .badge(n)
        .help(n > 0 ? "Jobs · \(n) running" : "Jobs")
        .popover(isPresented: $jobs.showPopover, arrowEdge: .bottom) {
            AgentsJobsPopover()
        }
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if !embedded { Text("Jobs").font(.headline) }
                Spacer()
                if let c, !mine.contains(where: { ["running", "designing"].contains($0.state) }) {
                    Button { jobs.askTrack(c) } label: { Label("Track a Job…", systemImage: "plus") }
                        .controlSize(.small)
                }
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(mine) { t in JobsCard(t: t, other: false) }
                    if mine.isEmpty {
                        Text(c != nil
                             ? "No tracked jobs in this chat. When the agent starts a background job, Spark asks whether to track it; or type /track."
                             : "Open a chat to see its jobs.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.vertical, 6)
                    }
                    if !others.isEmpty {
                        Text("Other Chats").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
                        ForEach(others) { t in JobsCard(t: t, other: true) }
                    }
                }
                .padding(.horizontal, 16)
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
    let other: Bool
    @State private var jobs = AgentsJobs.shared

    var body: some View {
        let st = t.state
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.title).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    Text([t.source, t.elapsed, other ? Agents.targetName(t.target) : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 6)
                JobsStateLabel(t: t).padding(.top, 2)
                Menu {
                    Button("Update Now") { Task { await jobs.refresh(t) } }
                    Button("Redesign the Bars…") { jobs.showPopover = false; jobs.sheet = .redesign(t) }
                        .disabled(st == "designing" || t.j["redesigning"].truthy)
                    if let log = t.j["source"]["log"].str {
                        Button("Copy Log Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(log, forType: .string) }
                    }
                    Divider()
                    Button(["running", "stalled", "waiting"].contains(st) ? "Stop Tracking…" : "Remove…", role: .destructive) {
                        jobs.showPopover = false
                        jobs.removing = t
                    }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Job Actions")
            }
            if st == "designing" {
                Text("\(t.engine.title) is reading the log and choosing progress bars for this job…")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let e = t.j["error"].str, t.bars.isEmpty {
                Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else {
                let (top, rest) = JobsBars.split(t)
                ForEach(Array(top.enumerated()), id: \.offset) { _, b in JobsBarView(t: t, b: b) }
                if !rest.isEmpty || !t.lines.isEmpty {
                    DisclosureGroup(isExpanded: Binding(get: { st == "failed" || jobs.detailsOpen.contains(t.id) },
                                                        set: { if $0 { jobs.detailsOpen.insert(t.id) } else { jobs.detailsOpen.remove(t.id) } })) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(rest.enumerated()), id: \.offset) { _, b in JobsBarView(t: t, b: b) }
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
                            if !rest.isEmpty { Text("\(rest.count) more").foregroundStyle(.secondary) }
                        }
                        .font(.caption)
                    }
                }
            }
            notes
        }
        .padding(12)
        .innerBlock(.background)
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
    }

    @ViewBuilder private var notes: some View {
        let j = t.j, st = t.state
        if j["redesigning"].truthy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Redesigning; the current bars stay until the new ones are ready…")
            }.font(.caption).foregroundStyle(.secondary)
        }
        if let e = j["redesign_error"].str { line("Redesign failed, kept the current bars: " + e, .orange) }
        if let f = j["fail_line"].str, st != "done" {
            Text(f).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled).lineLimit(3)
        }
        if j["missing"].truthy && st != "waiting" { line(String(localized: "The log isn't there yet.")) }
        if j["scanning"].truthy { line(String(localized: "Reading the earlier part of the log…")) }
        if let r = j["runs"].int, r > 1, st != "designing" { line("The log was rewritten; showing run \(r).") }
        if let e = j["poll_error"].str { line(e, .orange) }
    }

    private func line(_ s: String, _ color: Color? = nil) -> some View {
        Text(s).font(.caption).foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 进度条（六种模板）

enum JobsBars {
    /// 默认只显示主进度和一个关键指标；其余进度条和日志收进"详情"
    static func split(_ t: Agents.Tracker) -> (top: [AgentsJSON], rest: [AgentsJSON]) {
        let bs = t.bars
        let mainIdx = bs.firstIndex { ["fraction", "percent"].contains($0["kind"].str ?? "") } ?? (bs.isEmpty ? nil : 0)
        let keyIdx = bs.indices.first { $0 != mainIdx && bs[$0]["kind"].str == "metric" }
        let topIdx = [mainIdx, keyIdx].compactMap { $0 }
        return (bs.indices.filter { topIdx.contains($0) }.map { bs[$0] }, bs.indices.filter { !topIdx.contains($0) }.map { bs[$0] })
    }

    /// 输入框上方那一行用：主进度（0…1）
    static func mainFraction(_ t: Agents.Tracker) -> Double? {
        guard let b = split(t).top.first, let id = b["id"].str else { return nil }
        let v = t.values[id]
        switch b["kind"].str {
        case "fraction":
            guard let cur = v["cur"].double, let tot = v["total"].double ?? b["total"].double, tot > 0 else { return nil }
            return min(1, max(0, cur / tot))
        case "percent":
            return v["pct"].double.map { min(1, max(0, $0 / 100)) }
        default: return nil
        }
    }

    static func tint(_ t: Agents.Tracker) -> Color {
        t.state == "done" ? .green : t.state == "failed" ? .red : .accentColor
    }
}

struct JobsBarView: View {
    let t: Agents.Tracker
    let b: AgentsJSON

    private var v: AgentsJSON { t.values[b["id"].str ?? ""] }
    private var label: String { b["label"].str ?? "" }
    private var live: Bool { ["running", "stalled"].contains(t.state) }

    var body: some View {
        switch b["kind"].str {
        case "fraction": fraction
        case "percent": row(v["pct"].double.map { JobsFmt.v($0) + "%" } ?? "–", pct: v["pct"].double ?? 0)
        case "counter": counter
        case "metric": metric
        case "stages": stages
        default: alive
        }
    }

    private func head(_ right: Text) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 6)
            right.monospacedDigit()
        }
        .font(.caption)
    }

    private func bar(_ pct: Double?) -> some View {
        Group {
            if let pct {
                ProgressView(value: min(100, max(0, pct)), total: 100)
            } else {
                ProgressView()
            }
        }
        .progressViewStyle(.linear)
        .tint(JobsBars.tint(t))
        .controlSize(.small)
    }

    private func row(_ right: String, pct: Double?, sub: String = "") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            head(Text(right).fontWeight(.medium))
            bar(pct)
            if !sub.isEmpty { Text(sub).font(.caption2).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var fraction: some View {
        let tot = v["total"].double ?? b["total"].double
        if let cur = v["cur"].double {
            let pct = tot.flatMap { $0 > 0 ? cur / $0 * 100 : nil }
            VStack(alignment: .leading, spacing: 4) {
                let a = Text("\(JobsFmt.v(cur))\(tot.map { " / " + JobsFmt.v($0) } ?? "")").fontWeight(.medium)
                let b = Text(pct.map { "  \(Int($0))%" } ?? "").foregroundStyle(.secondary)
                head(Text("\(a)\(b)"))
                bar(pct ?? 0)
                if let eta = eta(cur, tot) { Text(eta).font(.caption2).foregroundStyle(.secondary) }
            }
        } else {
            row("–", pct: 0, sub: String(localized: "Waiting for the first line…"))
        }
    }

    private func eta(_ cur: Double, _ tot: Double?) -> String? {
        let h = v["hist"].array
        guard live, let tot, h.count >= 2, let t0 = h[0][0].double, let c0 = h[0][1].double,
              let t1 = h[h.count - 1][0].double, let c1 = h[h.count - 1][1].double, t1 > t0 else { return nil }
        let rate = (c1 - c0) / (t1 - t0)
        return rate > 0 ? "about \(JobsFmt.span((tot - cur) / rate)) left" : nil
    }

    @ViewBuilder private var counter: some View {
        let tot = v["total"].double ?? b["total"].double
        let n = v["count"].double ?? 0
        if let tot, tot > 0, tot <= 24 {
            VStack(alignment: .leading, spacing: 4) {
                head(Text("\(Int(n)) / \(JobsFmt.v(tot))").fontWeight(.medium))
                HStack(spacing: 3) {
                    ForEach(0..<Int(tot), id: \.self) { i in
                        Capsule().fill(Double(i) < n ? AnyShapeStyle(JobsBars.tint(t)) : AnyShapeStyle(.fill.tertiary)).frame(height: 5)
                    }
                }
            }
        } else {
            row(tot.map { "\(Int(n).formatted()) / \(JobsFmt.v($0))" } ?? Int(n).formatted(), pct: tot.map { $0 > 0 ? n / $0 * 100 : 0 })
        }
    }

    @ViewBuilder private var metric: some View {
        let ser = v["series"].array.compactMap(\.double).filter(\.isFinite)
        let val = v["value"].double
        let first = v["first"].double ?? ser.first
        let dir = b["direction"].str
        let target = b["target"].double
        let best = ser.isEmpty ? nil : dir == "up" ? ser.max() : dir == "down" ? ser.min() : nil
        let arrow = ser.count >= 2 ? (ser[ser.count - 1] > ser[ser.count - 2] ? " ↑" : ser[ser.count - 1] < ser[ser.count - 2] ? " ↓" : "") : ""
        let pct: Double? = {
            guard let target, let first, let val, first != target else { return nil }
            return (first - val) / (first - target) * 100
        }()
        let sub = [best.map { "best \(JobsFmt.v($0))" }, target.map { "target \(JobsFmt.v($0))" }].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 4) {
            let a = Text(JobsFmt.v(val)).fontWeight(.medium)
            let b = Text(arrow).foregroundStyle(.secondary)
            head(Text("\(a)\(b)"))
            if ser.count >= 2 { JobsSparkline(values: ser).frame(height: 22) }
            if let pct { bar(pct) }
            if !sub.isEmpty { Text(sub).font(.caption2).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var stages: some View {
        let st = b["stages"].array
        let seen = v["seen"].array.map { $0.bool ?? false }
        let last = seen.lastIndex(of: true)
        VStack(alignment: .leading, spacing: 4) {
            head(Text("\(seen.filter { $0 }.count) / \(st.count)").fontWeight(.medium))
            ForEach(Array(st.enumerated()), id: \.offset) { i, x in
                let on = i < seen.count && seen[i]
                let cur = on && i == last && live
                HStack(spacing: 6) {
                    if cur {
                        ProgressView().controlSize(.mini).frame(width: 12)
                    } else {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(on ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                            .frame(width: 12)
                    }
                    Text(x["label"].str ?? "").foregroundStyle(on ? .primary : .secondary)
                }
                .font(.caption)
            }
        }
    }

    @ViewBuilder private var alive: some View {
        if t.state == "waiting" {
            row(String(localized: "unknown"), pct: nil)
        } else {
            let ago = t.j["log_mtime"].double.map { JobsFmt.span(Date().timeIntervalSince1970 - $0) }
            row(live ? (t.j["alive"].bool == false ? String(localized: "stopped") : String(localized: "running")) : t.stateLabel,
                pct: live ? nil : 100, sub: ago.map { "last output \($0) ago" } ?? "")
        }
    }
}

struct JobsSparkline: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            let lo = values.min() ?? 0, hi = values.max() ?? 1, k = hi - lo == 0 ? 1 : hi - lo
            Path { p in
                for (i, x) in values.enumerated() {
                    let pt = CGPoint(x: g.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1)),
                                     y: g.size.height - 2 - CGFloat((x - lo) / k) * (g.size.height - 4))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            }
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - 表单：Track a Job / Redesign Progress Bars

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
        .frame(width: 440)
    }

    private var title: String {
        if case .redesign = sheet { return String(localized: "Redesign Progress Bars") }
        return String(localized: "Track a Job")
    }
    private var confirm: String {
        if case .redesign = sheet { return String(localized: "Redesign") }
        return String(localized: "Track")
    }
    private var placeholder: String {
        if case .redesign = sheet { return String(localized: "What do you want to see? e.g. per-dataset progress, val accuracy") }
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
