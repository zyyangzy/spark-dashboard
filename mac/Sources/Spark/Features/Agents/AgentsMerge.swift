import SwiftUI
import AppKit

// MARK: - Split & Merge（项目菜单）/ Split（对话菜单）
//
// 和网页 mergeSheet / mergeProgress 一样：先选对话、数量、要求和做整理的助手，开始后同一个表单里显示进度；
// 关掉表单任务在后台继续（侧栏项目标题上有进度圆圈）。服务器：POST /agents/api/merge，GET /agents/api/jobs/<id>。

extension Agents {
    /// 拆分合并选择列表里的一行：共享项目里同一话题的几个成员（不同助手接力）是一行
    struct MergeGroup: Identifiable {
        var members: [Chat]
        var key: String
        var title: String
        var mtime: Double
        var active: Bool
        var archived: Bool
        var mergedFrom: Bool
        var engines: [Engine]
        var id: String { key }

        static func key(_ c: Chat) -> String { "\(c.engine.rawValue):\(c.account ?? ""):\(c.hid ?? "")" }

        static func groups(_ rows: [Chat]) -> [MergeGroup] {
            var by: [String: Int] = [:]
            var out: [[Chat]] = []
            for c in rows {
                if let t = c.thread, let i = by[t] { out[i].append(c); continue }
                if let t = c.thread { by[t] = out.count }
                out.append([c])
            }
            return out.map { g0 in
                let g = g0.sorted { ($0.joined ?? 0, $0.mtime) < ($1.joined ?? 0, $1.mtime) }
                let last = g.max { $0.mtime < $1.mtime } ?? g[0]
                var engs: [Engine] = []
                for m in g where !engs.contains(m.engine) { engs.append(m.engine) }
                return MergeGroup(members: g, key: key(g[0]), title: last.title.isEmpty ? g[0].title : last.title, mtime: last.mtime,
                                  active: g.contains(where: \.active), archived: g.allSatisfy(\.archived), mergedFrom: g.contains(where: \.mergedFrom), engines: engs)
            }
        }
    }

    /// 生成的对话数：自动 / 范围 / 精确（按项目记在本机）
    struct MergeCount: Codable, Equatable {
        var mode = "auto"
        var min = 2
        var max = 4
        var n = 3
        var ok: Bool { mode == "auto" || (mode == "exact" ? (1...20).contains(n) : min >= 1 && max <= 20 && min <= max) }
        var body: [String: Any] {
            mode == "range" ? ["mode": "range", "min": min, "max": max] : mode == "exact" ? ["mode": "exact", "n": n] : ["mode": "auto"]
        }
        var summary: String {
            mode == "auto" ? String(localized: "as many chats as there are topics") : mode == "exact" ? "\(n) chat\(n == 1 ? "" : "s")" : "\(min)–\(max) chats"
        }
    }

    static let mergeSteps: [String: String] = [
        "compact": "Compact each chat", "split": "Split chats into topics", "filter": "Leave out parts not about the project",
        "extract": "Extract details and reasoning", "cluster": "Group parts by topic", "check": "Check against your requirements",
        "write": "Write report sections and agent context", "create": "Create topic chats", "index": "Save the report",
        "archive": "Archive the originals", "group": "Plan the report", "report": "Write the report",
        "prepare": "Prepare context", "open": "Open the chat", "send": "Send",
    ]
    static let topicKinds: [String: String] = ["method": "Method", "experiments": "Experiments", "data": "Data", "analysis": "Analysis", "other": "Other"]
    static let leftOutCategories: [String: String] = ["environment": "environment", "deployment": "deployment", "tooling": "tooling", "cleanup": "cleanup", "qa": "Q&A", "other": "other"]

    /// 步骤右侧的说明（服务器只给数字）
    static func stepDetail(_ st: AgentsJSON) -> String {
        let d = st["detail"].string ?? ""
        let key = st["key"].str ?? ""
        let fr = MergeJob.fraction(d)
        let num = Int(d)
        switch key {
        case "filter": if let (a, b) = fr { return "\(a) kept · \(b - a) left out" }
        case "split", "group": if let n = num { return "\(n) part\(n == 1 ? "" : "s")" }
        case "cluster": if let n = num { return "\(n) topic\(n == 1 ? "" : "s")" }
        case "check": if let (a, b) = fr { return a == b ? "all passed" : "\(b - a) not met" }
        case "archive": if let n = num { return "\(n) archived" }
        default: break
        }
        return d
    }

    static func leftOutReason(_ x: AgentsJSON) -> String {
        x["reason"].str.flatMap { $0.isEmpty ? nil : $0 } ?? leftOutCategories[x["category"].str ?? ""] ?? ""
    }
}

// MARK: - 表单

struct AgentsMergeSheet: View {
    let request: Agents.MergeRequest
    @Environment(\.dismiss) private var dismiss
    @State private var store = AgentsStore.shared
    @State private var projects = AgentsProjects.shared

    private enum Phase { case loading, setup, progress(String), failed(String) }
    @State private var phase = Phase.loading
    @State private var report: Agents.ReportRequest?

    // 选择
    @State private var cur: [Agents.Chat] = []
    @State private var origs: [Agents.Chat] = []
    @State private var exLast: [String: AgentsJSON] = [:]
    @State private var redo = false
    @State private var sel: Set<String> = []
    @State private var inc: Set<String> = []
    @State private var weng = Agents.Engine.claude
    @State private var wmodel = ""
    @State private var extra = ""
    @State private var count = Agents.MergeCount()
    @AppStorage("agents.mergeOptionsOpen") private var optionsOpen = false
    @State private var starting = false
    @State private var startError: String?
    // 拆分：话题对话放在哪里
    @State private var destMode = "here"       // here / proj / new
    @State private var destPath = ""
    @State private var destName = ""
    @State private var destFolder = ""
    @State private var destFolderEdited = false
    @State private var destParent = "~/Projects"
    @State private var pickingParent = false

    private var split: Agents.Chat? { request.split }
    private var tg: String { request.target }
    private var title: String { split == nil ? String(localized: "Split & Merge") : String(localized: "Split") }
    private var storeKey: String { "\(tg):\(request.path)" + (split == nil ? "" : ":split") }

    var body: some View {
        VStack(spacing: 0) {
            header
            switch phase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            case .failed(let e):
                VStack(spacing: 14) {
                    Label(e, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            case .setup:
                setup
            case .progress(let id):
                if let j = projects.jobs[id] {
                    AgentsMergeProgress(job: j, request: request, report: $report) { dismiss() }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 240)
                }
            }
        }
        .frame(width: 620)
        .frame(minHeight: 520, idealHeight: 720, maxHeight: 860)
        .task { await load() }
        .sheet(item: $report) { r in AgentsReportSheet(request: r) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title2.weight(.semibold))
            Group {
                if let s = split {
                    Text("\(s.displayTitle) · \(AgentsFmt.base(AgentsFmt.tilde(s.cwd ?? "", home: store.home)))")
                } else {
                    Text("\(request.name) · \(AgentsFmt.tilde(request.path, home: store.home))")
                }
            }
            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 6)
    }

    // MARK: 载入

    private func load() async {
        if let id = request.jobID, let x = try? await AgentsAPI.get("/agents/api/jobs/\(id)") { showProgress(Agents.MergeJob(x)); return }
        // 这个项目最近的一次拆分合并：还在跑，或者中断 / 出错 / 取消了（可以继续）就先显示它；"重新开始"时跳过
        let jobs = ((try? await AgentsAPI.get("/agents/api/jobs?target=\(AgentsAPI.q(tg))"))?.array ?? []).map(Agents.MergeJob.init)
        let last = jobs.first { $0.kind == "merge" && $0.path == request.path && (split != nil ? $0.isLive : $0.mode == "merge") }
        if let last, request.redo == nil, last.isLive || (!request.fresh && ["interrupted", "error", "cancelled"].contains(last.state)) {
            showProgress(last)
            return
        }
        if split == nil {
            do {
                let d = try await AgentsAPI.get("/agents/api/projects/chats?target=\(AgentsAPI.q(tg))&path=\(AgentsAPI.q(request.path))")
                cur = d["chats"].array.map(Agents.Chat.init)
                origs = d["originals"].array.map(Agents.Chat.init)
                exLast = d["excluded_last"].object
            } catch {
                phase = .failed(error.localizedDescription)
                return
            }
        }
        redo = canRedo && request.redo != false
        inc = Set(request.include)
        resetSelection()
        let engs = workerEngines
        weng = engs.contains(store.engine) ? store.engine : (engs.first ?? .claude)
        wmodel = store.draftModel(weng)
        let d = UserDefaults.standard
        extra = d.string(forKey: "agents.mgExtra." + storeKey) ?? ""
        if let data = d.data(forKey: "agents.mgCount." + storeKey), let c = try? JSONDecoder().decode(Agents.MergeCount.self, from: data) { count = c }
        destParent = d.string(forKey: "agents.newProjParent." + tg) ?? "~/Projects"
        phase = .setup
        await store.loadModels(tg, weng)
    }

    private func showProgress(_ j: Agents.MergeJob) {
        projects.watch(j)
        phase = .progress(j.id)
    }

    private var prev: [Agents.Chat] { cur.filter(\.mergedFrom) }
    private var canRedo: Bool { split == nil && (!prev.isEmpty || !origs.isEmpty) }
    private var rows: [Agents.MergeGroup] { Agents.MergeGroup.groups(redo ? origs + cur.filter { !$0.mergedFrom } : cur) }
    private var workerEngines: [Agents.Engine] { Agents.Engine.allCases.filter { $0.available(on: tg) } }
    private func resetSelection() { sel = Set(rows.filter { !$0.active }.map(\.key)) }
    private var models: [Agents.ModelInfo] { store.models["\(tg)|\(weng.rawValue)"] ?? [] }

    // MARK: 选择界面

    private var setup: some View {
        VStack(spacing: 0) {
            Form {
                if let s = split { splitIntro(s) } else { mergeIntro }
                if split != nil { destSection }
                optionsSection
                requirementsSection
            }
            .formStyle(.grouped)
            .disabled(starting)
            footer
        }
    }

    @ViewBuilder private var mergeIntro: some View {
        let rows = self.rows
        if canRedo {
            Section {
                Picker("What to Merge", selection: Binding(get: { redo }, set: { redo = $0; resetSelection() })) {
                    Text("Re-run on the Original Chats").tag(true)
                    Text("Use Current Chats").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        Section {
            if rows.isEmpty {
                Text("This project has no chats to merge.").foregroundStyle(.secondary)
            } else {
                Toggle("Select All", isOn: Binding(get: { !sel.isEmpty && sel.count == rows.filter { !$0.active }.count },
                                                   set: { on in sel = on ? Set(rows.filter { !$0.active }.map(\.key)) : [] }))
                    .toggleStyle(.checkbox)
                    .fontWeight(.medium)
                ForEach(rows) { g in chatRow(g) }
            }
        } header: {
            Text(redo ? "Starts again from the chats that were merged before (read from the Archive), plus newer chats here. The previous results are replaced when this finishes."
                 : "Each chat is compacted and split into topics; parts about the same topic are merged across chats, and each topic becomes one chat. The agent gets the full working context (paths, commands, parameters); you get PROJECT_REPORT.md, written like a technical report with the method, the reasoning behind it, and the experiments with result tables. Parts about environment setup, deployment or tooling are left out. The originals move to the Archive, where you can restore them.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .textCase(nil)
                .padding(.bottom, 4)
        } footer: {
            if redo && !prev.isEmpty {
                Text("The \(prev.count) chat\(prev.count == 1 ? "" : "s") from the previous run will be archived as “superseded” when this finishes (restorable).")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        let exRows = rows.filter { exLast[$0.key] != nil && sel.contains($0.key) }
        if !exRows.isEmpty {
            Section {
                ForEach(exRows) { g in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        AgentsEngineStack(engines: g.engines)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.title.isEmpty ? String(localized: "New Chat") : g.title).lineLimit(1)
                            Text(Agents.leftOutReason(exLast[g.key] ?? .null)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Toggle("Include Anyway", isOn: Binding(get: { inc.contains(g.key) }, set: { if $0 { inc.insert(g.key) } else { inc.remove(g.key) } }))
                            .toggleStyle(.checkbox)
                    }
                }
            } header: {
                Text("Left Out Last Time")
            } footer: {
                Text("They'll be checked again unless you include them.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func chatRow(_ g: Agents.MergeGroup) -> some View {
        let ex = exLast[g.key]
        return Toggle(isOn: Binding(get: { sel.contains(g.key) }, set: { if $0 { sel.insert(g.key) } else { sel.remove(g.key) } })) {
            HStack(spacing: 8) {
                AgentsEngineStack(engines: g.engines)
                Text(g.title.isEmpty ? String(localized: "New Chat") : g.title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                if g.active {
                    Text("Open in Spark — close it to include").font(.caption).foregroundStyle(.secondary)
                } else if ex != nil && !inc.contains(g.key) {
                    Text("left out last time").font(.caption).foregroundStyle(.orange)
                } else if g.archived {
                    Badge(text: String(localized: "original"))
                } else if g.mergedFrom {
                    Badge(text: String(localized: "merge result"))
                } else {
                    Text(AgentsFmt.agoShort(g.mtime)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(g.active)
        .help([g.title, g.engines.map(\.title).joined(separator: " + "), AgentsFmt.ago(g.mtime), ex.map { "Left out last time: " + Agents.leftOutReason($0) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · "))
    }

    private func splitIntro(_ s: Agents.Chat) -> some View {
        let live = s.active || s.members.contains(where: \.active)
        return Section {
            Text("The chat is split into topics, following your requirements. Each topic becomes its own chat: a write-up of the topic is shown at the top, and the detailed working context (paths, commands, parameters) is given to the agent without cluttering the chat. Everything is kept unless your requirements say to drop something.")
                .fixedSize(horizontal: false, vertical: true)
            Label(live ? "This chat is running now, so it stays open and is not archived; archive it yourself when you no longer need it."
                  : "The original chat moves to the Archive, where you can restore it.", systemImage: live ? "play.circle" : "archivebox")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    // MARK: 拆分：放在哪里

    private var destProjects: [Agents.Project] { (store.side[store.sideKey(tg)]?.projects ?? []).filter { $0.path != request.path } }
    private var newDestPath: String {
        destFolder.agTrimmed.isEmpty ? "" : destParent.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression) + "/" + destFolder.agTrimmed
    }
    private var destOK: Bool {
        destMode == "here" || (destMode == "proj" ? !destPath.isEmpty
                               : !newDestPath.isEmpty && destFolder.agTrimmed.range(of: #"^[\w.+@ -]+$"#, options: .regularExpression) != nil)
    }
    private func slug(_ v: String) -> String {
        var s = v.agTrimmed.lowercased().replacingOccurrences(of: "&", with: " ")
        s = s.replacingOccurrences(of: #"[^\w.+@ -]+"#, with: "", options: .regularExpression).agTrimmed
        s = s.replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression).replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
        return String(s.prefix(60))
    }

    private var destSection: some View {
        let isProject = store.sidebar?.projects.contains { $0.path == request.path || $0.aliases.contains(request.path) } ?? false
        let here = isProject && split?.unfiled != true ? "\(request.name) (where it is now)" : String(localized: "Unfiled (where it is now)")
        return Section("Put the Topic Chats In") {
            Picker("Destination", selection: Binding(get: { destMode == "proj" ? "p:" + destPath : destMode },
                                                     set: { v in destMode = v == "here" ? "here" : v == "new" ? "new" : "proj"; destPath = v.hasPrefix("p:") ? String(v.dropFirst(2)) : "" })) {
                Text(here).tag("here")
                if !destProjects.isEmpty {
                    Section("Projects") {
                        ForEach(destProjects) { p in Text(p.name).tag("p:" + p.path) }
                    }
                }
                Divider()
                Text("New Project…").tag("new")
            }
            .labelsHidden()
            if destMode == "new" {
                TextField("Project Name", text: Binding(get: { destName }, set: { destName = $0; if !destFolderEdited { destFolder = slug($0) } }),
                          prompt: Text("e.g. Develop & Maintain"))
                TextField("Folder Name", text: Binding(get: { destFolder }, set: { destFolder = $0; destFolderEdited = !$0.isEmpty }),
                          prompt: Text("develop-maintain"))
                LabeledContent("Location") {
                    Button { pickingParent = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder").foregroundStyle(.tint)
                            Text(destParent).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .popover(isPresented: $pickingParent, arrowEdge: .trailing) {
                        AgentsFolderPicker(target: tg, adding: true, startPath: destParent, chooseTitle: String(localized: "Choose")) { p in
                            destParent = AgentsFmt.tilde(p, home: store.home)
                            UserDefaults.standard.set(destParent, forKey: "agents.newProjParent." + tg)
                            pickingParent = false
                        } onCancel: { pickingParent = false }
                    }
                }
                if !newDestPath.isEmpty {
                    Text(newDestPath).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: 选项（默认收起：摘要里写着当前选择）和要求

    private var optionsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $optionsOpen) {
                LabeledContent("Number of Resulting Chats") {
                    HStack(spacing: 10) {
                        switch count.mode {
                        case "range":
                            Stepper(value: Binding(get: { count.min }, set: { count.min = $0; if count.max < $0 { count.max = $0 }; saveCount() }), in: 1...20) {
                                Text("\(count.min)").monospacedDigit()
                            }
                            .accessibilityLabel("At Least")
                            Text("–").foregroundStyle(.secondary)
                            Stepper(value: Binding(get: { count.max }, set: { count.max = $0; if count.min > $0 { count.min = $0 }; saveCount() }), in: 1...20) {
                                Text("\(count.max)").monospacedDigit()
                            }
                            .accessibilityLabel("At Most")
                        case "exact":
                            Stepper(value: Binding(get: { count.n }, set: { count.n = $0; saveCount() }), in: 1...20) {
                                Text("\(count.n)").monospacedDigit()
                            }
                            .accessibilityLabel("Exactly")
                        default:
                            Text("One per topic").foregroundStyle(.secondary)
                        }
                        Picker("Count", selection: Binding(get: { count.mode }, set: { count.mode = $0; saveCount() })) {
                            Text("Auto").tag("auto")
                            Text("Range").tag("range")
                            Text("Exact").tag("exact")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                Picker("Agent That Does the Work", selection: Binding(get: { weng }, set: { e in
                    weng = e; wmodel = store.draftModel(e)
                    Task { await store.loadModels(tg, e) }
                })) {
                    ForEach(workerEngines) { e in Text(e.title).tag(e) }
                }
                Picker("Model", selection: $wmodel) {
                    if !models.contains(where: { $0.id.isEmpty }) { Text("Default").tag("") }
                    ForEach(models) { m in Text(m.name.isEmpty ? (m.id.isEmpty ? String(localized: "Default") : m.id) : m.name).tag(m.id) }
                    if !wmodel.isEmpty && !models.contains(where: { $0.id == wmodel }) { Text(wmodel).tag(wmodel) }
                }
            } label: {
                HStack {
                    Text([count.summary, weng.title].joined(separator: " · "))
                    Spacer()
                    if !optionsOpen { Text("Change").foregroundStyle(.tint) }
                }
                .contentShape(.rect)
                .onTapGesture { withAnimation { optionsOpen.toggle() } }
            }
        }
    }

    private var requirementsSection: some View {
        Section {
            TextEditor(text: Binding(get: { extra }, set: { extra = String($0.prefix(4000)); UserDefaults.standard.set(extra, forKey: "agents.mgExtra." + storeKey) }))
                .font(.body)
                .frame(minHeight: 64, maxHeight: 120)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if extra.isEmpty {
                        Text(split != nil ? "e.g. One chat for the data pipeline, one for the model; drop the environment setup"
                             : "e.g. Keep the encoder and the planner apart; all ablations in one topic; write the report in Chinese")
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
        } header: {
            Text("Your Requirements")
        } footer: {
            Text("Optional. Followed strictly and checked one by one at the end.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func saveCount() {
        if let d = try? JSONEncoder().encode(count) { UserDefaults.standard.set(d, forKey: "agents.mgCount." + storeKey) }
    }

    // MARK: 底部按钮

    private var canStart: Bool {
        !starting && count.ok && (split != nil ? destOK : !sel.isEmpty)
    }

    private var startTitle: String {
        if split != nil { return String(localized: "Split") }
        let n = sel.count
        if n == 0 { return String(localized: "Split & Merge") }
        return redo ? "Re-run on \(n) Chat\(n == 1 ? "" : "s")" : "Split & Merge \(n) Chat\(n == 1 ? "" : "s")"
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let startError {
                Label(startError, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.callout)
                    .lineLimit(2)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button { start() } label: {
                if starting {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Starting…") }
                } else {
                    Text(startTitle)
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canStart)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    /// 点了马上有反应：按钮转圈，表单锁住；成功后同一个表单里显示进度
    private func start() {
        guard canStart else { return }
        starting = true
        startError = nil
        var body: [String: Any] = ["target": tg, "path": request.path, "count": count.body, "instructions": extra.agTrimmed,
                                   "worker": ["engine": weng.rawValue, "model": wmodel]]
        if let s = split {
            body["mode"] = "split"
            var chat: [String: Any] = ["engine": s.engine.rawValue, "id": s.hid ?? ""]
            if let a = s.account { chat["account"] = a }
            body["chat"] = chat
            body["dest"] = destMode == "here" ? NSNull()
                : ["path": destMode == "new" ? newDestPath : destPath, "name": destMode == "new" ? destName.agTrimmed : "", "create": destMode == "new"] as [String: Any]
        } else {
            let rows = self.rows
            let pick = rows.filter { sel.contains($0.key) }.flatMap(\.members)
            body["chats"] = pick.map { c -> [String: Any] in
                var x: [String: Any] = ["engine": c.engine.rawValue, "id": c.hid ?? ""]
                if let a = c.account { x["account"] = a }
                return x
            }
            body["redo"] = redo
            body["include"] = inc.filter { k in rows.contains { $0.key == k } && sel.contains(k) }
                .flatMap { k in rows.first { $0.key == k }?.members.map(Agents.MergeGroup.key) ?? [] }
        }
        Task {
            do {
                let j = Agents.MergeJob(try await AgentsAPI.post("/agents/api/merge", body))
                if split != nil && destMode == "new" { await store.loadSidebar() }
                showProgress(j)
            } catch {
                starting = false
                startError = error.localizedDescription
            }
        }
    }
}

// MARK: - 进度（同一个表单里）

struct AgentsMergeProgress: View {
    let job: Agents.MergeJob
    let request: Agents.MergeRequest
    @Binding var report: Agents.ReportRequest?
    let close: () -> Void
    @State private var store = AgentsStore.shared
    @State private var projects = AgentsProjects.shared
    @State private var inc: Set<String> = []
    @State private var busy = false
    @State private var actionError: String?

    var body: some View {
        let j = job
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    top(j)
                    stepsList(j)
                    notices(j)
                    selfCheck(j)
                    topicsList(j)
                    leftOut(j)
                    chatsList(j)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            footer(j)
        }
        .onAppear { projects.visible.insert(j.id) }
        .onDisappear { projects.visible.remove(j.id) }
        .onExitCommand { closeSheet() }
    }

    // MARK: 顶部：现在在做什么 + 进度条

    @ViewBuilder private func top(_ j: Agents.MergeJob) -> some View {
        let pct = j.percent
        VStack(alignment: .leading, spacing: 10) {
            if j.isLive {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(nowText(j)).lineLimit(2)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { t in
                        Text(Self.duration(t.date.timeIntervalSince1970 - (j.created > 0 ? j.created : t.date.timeIntervalSince1970)))
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
            if j.isLive && pct == 0 {
                ProgressView().progressViewStyle(.linear)
            } else {
                ProgressView(value: Double(pct), total: 100)
                    .progressViewStyle(.linear)
                    .tint(j.state == "error" ? .red : j.state == "done" ? .green : .accentColor)
                    .animation(.smooth, value: pct)
            }
            if !j.instructions.isEmpty {
                Text(j.instructions)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .innerBlock()
                    .overlay(alignment: .leading) { Capsule().fill(.tint).frame(width: 3).padding(.vertical, 6).padding(.leading, 3) }
                    .help("Your requirements")
            }
            if j.state == "done" {
                Label(doneText(j), systemImage: "checkmark.circle.fill")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func nowText(_ j: Agents.MergeJob) -> String {
        if j.state == "cancelling" { return String(localized: "Stopping…") }
        guard let st = j.steps.first(where: { $0["status"].str == "running" }) else { return "" }
        let key = st["key"].str ?? ""
        if key == "compact", let c = j.chats.first(where: { $0["status"].str == "running" }) {
            return "Compacting “\(c["title"].str.flatMap { $0.isEmpty ? nil : $0 } ?? c["id"].str ?? "")”"
        }
        if key == "check" { return String(localized: "Checking the plan against your requirements…") }
        if key == "filter" { return String(localized: "Checking which parts are about the project…") }
        let d = Agents.stepDetail(st)
        return (Agents.mergeSteps[key] ?? key) + (d.isEmpty ? "" : " · " + d)
    }

    private func doneText(_ j: Agents.MergeJob) -> String {
        let topics = j.topics.count
        if j.isSplit {
            return "Split into \(topics) topic chat\(topics == 1 ? "" : "s"). " + (j.keptOpen ? "The original chat stays open; archive it when you no longer need it." : "The original chat is in the Archive.")
        }
        let n = topics > 0 ? topics : j.parts.count
        let left = j.chats.filter { $0["relevant"].bool == false }.count
        let used = j.chats.filter { $0["relevant"].bool != false && $0["error"].str == nil }.count
        var s = "Wrote \(j.reportName.isEmpty ? "the report" : j.reportName) and \(n) topic chat\(n == 1 ? "" : "s") from \(used) chats."
        if left > 0 { s += " \(left) chat\(left == 1 ? " was" : "s were") left out and stay where they are." }
        return s
    }

    static func duration(_ s0: Double) -> String {
        let s = max(0, Int(s0)), m = s / 60
        return m >= 60 ? String(format: "%d:%02d:%02d", m / 60, m % 60, s % 60) : String(format: "%d:%02d", m, s % 60)
    }

    // MARK: 步骤

    private func stepsList(_ j: Agents.MergeJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(j.steps.enumerated()), id: \.offset) { _, st in
                let status = st["status"].str ?? "pending"
                HStack(spacing: 8) {
                    Self.statusIcon(status).frame(width: 16)
                    Text(Agents.mergeSteps[st["key"].str ?? ""] ?? (st["key"].str ?? ""))
                        .foregroundStyle(status == "pending" ? .secondary : .primary)
                    Spacer()
                    Text(Agents.stepDetail(st)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .padding(14)
        .innerBlock()
    }

    @ViewBuilder static func statusIcon(_ s: String) -> some View {
        switch s {
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "running": ProgressView().controlSize(.mini)
        case "error": Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case "partial": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        default: Image(systemName: "circle").foregroundStyle(.quaternary)
        }
    }

    @ViewBuilder private func notices(_ j: Agents.MergeJob) -> some View {
        if let e = j.error { errorText(e) }
        if j.state == "cancelled" { errorText(String(localized: "Stopped. Nothing was archived; steps already done are kept and can be continued.")) }
        if j.state == "interrupted" { errorText(String(localized: "Interrupted by a restart. Continue picks up where it stopped.")) }
        if let actionError { errorText(actionError) }
    }

    private func errorText(_ s: String) -> some View {
        Label(s, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .font(.callout)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 自检（每条要求一项；写作方面的要求写完后再检查）

    @ViewBuilder private func selfCheck(_ j: Agents.MergeJob) -> some View {
        let chk = j.checks
        if !chk.isEmpty {
            let allOk = chk.allSatisfy { ($0["ok"].bool == true || $0["fixed"].bool == true) && !$0["pending"].truthy && !$0["review"].truthy }
            let sub = !allOk ? (chk.contains { $0["pending"].truthy } && chk.allSatisfy { $0["ok"].bool == true || $0["fixed"].bool == true || $0["pending"].truthy }
                                ? "writing requirements are checked at the end" : "not everything holds; see below")
                : j.repaired ? "the plan was repaired to meet them" : "everything holds"
            section("Self-Check", sub) {
                ForEach(Array(chk.enumerated()), id: \.offset) { _, x in checkRow(x) }
            }
        }
    }

    private func checkRow(_ x: AgentsJSON) -> some View {
        let pend = x["pending"].truthy, rev = x["review"].truthy, fixed = x["fixed"].bool == true
        let ok = x["ok"].bool == true && !pend && !rev
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if pend { Image(systemName: "circle.dotted").foregroundStyle(.secondary) }
                else if ok { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else if fixed { Image(systemName: "checkmark.circle").foregroundStyle(.tint) }
                else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(x["label"].str ?? "").fixedSize(horizontal: false, vertical: true)
                if let d = x["detail"].str, !d.isEmpty, !pend {
                    Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if pend { Badge(text: String(localized: "checked after writing")) }
            else if rev { Badge(text: String(localized: "needs review"), tint: .orange) }
            else if fixed { Badge(text: String(localized: "fixed"), tint: .accentColor) }
            else if !ok { Badge(text: String(localized: "not met"), tint: .orange) }
        }
    }

    // MARK: 话题 / 报告的部分

    @ViewBuilder private func topicsList(_ j: Agents.MergeJob) -> some View {
        let topics = j.topics, parts = j.parts
        if !topics.isEmpty {
            let segChat: [String: String] = Dictionary(j.chats.flatMap { c in c["segments"].array.compactMap { s in s["id"].string.map { ($0, c["key"].str ?? "") } } },
                                                       uniquingKeysWith: { a, _ in a })
            section(j.isSplit ? "Topic Chats" : "Topics", j.isSplit ? nil : "one chat and one report section each") {
                ForEach(Array(topics.enumerated()), id: \.offset) { _, x in
                    let segs = x["segments"].array.compactMap(\.string)
                    let n = Set(segs.compactMap { segChat[$0] }).count
                    HStack(spacing: 8) {
                        Badge(text: Agents.topicKinds[x["kind"].str ?? ""] ?? "Other")
                        Text(x["title"].str ?? "").lineLimit(1).truncationMode(.tail).help(x["title"].str ?? "")
                        Spacer(minLength: 8)
                        Text("\(segs.count) part\(segs.count == 1 ? "" : "s") · \(n) chat\(n == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                        openButton(x["chat"], worker: j.workerEngine)
                    }
                }
            }
        } else if !parts.isEmpty {
            section("Report Parts and Merged Chats", nil) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, x in
                    HStack(spacing: 8) {
                        Text(x["title"].str ?? "").lineLimit(1)
                        Spacer()
                        openButton(x["chat"], worker: nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private func openButton(_ c: AgentsJSON, worker: Agents.Engine?) -> some View {
        if let id = c["id"].str, let e = Agents.Engine(rawValue: c["engine"].str ?? "") {
            Button {
                close()
                Task { await store.openChatRef(e, id) }
            } label: {
                HStack(spacing: 4) { AgentsEngineIcon(engine: e, size: 14); Text("Open") }
            }
            .controlSize(.small)
            .buttonBorderShape(.capsule)
        } else if let worker {
            AgentsEngineIcon(engine: worker, size: 16).help(worker.title)
        }
    }

    // MARK: 未保留的部分 / 未纳入的对话 / 所有对话

    @ViewBuilder private func leftOut(_ j: Agents.MergeJob) -> some View {
        let left = j.chats.filter { $0["relevant"].bool == false }
        let leftSegs = j.chats.filter { $0["relevant"].bool != false }.flatMap { c in c["segments"].array.filter { $0["relevant"].bool == false }.map { (c, $0) } }
        if !leftSegs.isEmpty {
            section("Parts Left Out", "not about the project") {
                ForEach(Array(leftSegs.enumerated()), id: \.offset) { _, cs in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        AgentsEngineStack(engines: engines(cs.0))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cs.1["title"].str ?? "").lineLimit(1)
                            Text([cs.0["title"].str ?? "", Agents.leftOutReason(cs.1)].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
        }
        if !left.isEmpty {
            section("Chats Left Out", "not merged, not archived") {
                ForEach(Array(left.enumerated()), id: \.offset) { _, c in
                    let key = c["key"].str ?? ""
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        AgentsEngineStack(engines: engines(c))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c["title"].str.flatMap { $0.isEmpty ? nil : $0 } ?? c["id"].str ?? "").lineLimit(1)
                            Text(Agents.leftOutReason(c)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        if j.state == "done" && !j.isSplit {
                            Toggle("Include Anyway", isOn: Binding(get: { inc.contains(key) }, set: { if $0 { inc.insert(key) } else { inc.remove(key) } }))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func chatsList(_ j: Agents.MergeJob) -> some View {
        let used = j.chats.filter { $0["relevant"].bool != false }
        if !used.isEmpty {
            section("Chats", "\(used.count)") {
                ForEach(Array(used.enumerated()), id: \.offset) { _, c in
                    let nseg = c["segments"].array.count
                    HStack(spacing: 8) {
                        Self.statusIcon(c["status"].str ?? "pending").frame(width: 16)
                        AgentsEngineStack(engines: engines(c))
                        Text(c["title"].str.flatMap { $0.isEmpty ? nil : $0 } ?? c["id"].str ?? "").lineLimit(1)
                        Spacer(minLength: 8)
                        if c["error"].str != nil {
                            Text("failed").font(.caption).foregroundStyle(.red)
                        } else if nseg > 1 {
                            Text("\(nseg) parts").font(.caption).foregroundStyle(.secondary)
                        }
                        if c["category"].str == "forced" {
                            Badge(text: String(localized: "included by you"))
                        } else if c["archived_done"].truthy {
                            Text("archived").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .help([c["title"].str ?? "", c["method"].str ?? "", c["error"].str ?? ""].filter { !$0.isEmpty }.joined(separator: "\n"))
                }
            }
        }
    }

    private func engines(_ c: AgentsJSON) -> [Agents.Engine] {
        let ms = c["members"].array
        var out: [Agents.Engine] = []
        for x in (ms.isEmpty ? [c] : ms) { if let e = Agents.Engine(rawValue: x["engine"].str ?? ""), !out.contains(e) { out.append(e) } }
        return out
    }

    private func section<C: View>(_ title: String, _ sub: String?, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text(LocalizedStringKey(title)).font(.headline)
                if let sub { Text("· " + sub).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .innerBlock()
        }
    }

    // MARK: 底部按钮

    private func footer(_ j: Agents.MergeJob) -> some View {
        HStack(spacing: 10) {
            if j.isLive {
                Button(j.state == "cancelling" ? "Stopping…" : (j.isSplit ? "Stop Split" : "Stop Split & Merge")) { act("cancel") }
                    .disabled(j.state == "cancelling" || busy)
                    .help("Stop after the current step; nothing is archived and finished steps can be continued later")
                Spacer()
                Button("Run in Background") { closeSheet() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                if ["interrupted", "error", "cancelled"].contains(j.state) {
                    if !j.isSplit {
                        Button("Start Over…") {
                            close()
                            reopen(redo: nil, include: [], fresh: true)
                        }
                        .help("Discard this run and choose the chats again")
                    }
                    Button("Continue") { act("resume") }
                        .disabled(busy)
                        .help("Pick up where it stopped; finished steps are kept")
                }
                if j.state == "done" && !inc.isEmpty {
                    Button("Re-run Including \(inc.count)…") {
                        close()
                        reopen(redo: true, include: Array(inc), fresh: false)
                    }
                }
                Spacer()
                if j.state == "done" && j.report != nil {
                    Button("Open Report") { report = Agents.ReportRequest(target: j.target, path: j.path, name: j.name) }
                }
                Button("Done") { close() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private func closeSheet() {
        if job.isLive { Toasts.shared.show(String(localized: "Continues in the background — you'll be told when it's done"), seconds: 5) }
        close()
    }

    /// 从完成面板重新打开选择界面（关掉的表单动画结束后再开）
    private func reopen(redo: Bool?, include: [String], fresh: Bool) {
        let p = Agents.MergeRequest(target: request.target, path: request.path, name: request.name, redo: redo, include: include, fresh: fresh)
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            projects.merge = p
        }
    }

    private func act(_ what: String) {
        busy = true
        actionError = nil
        Task {
            do {
                let j = Agents.MergeJob(try await AgentsAPI.post("/agents/api/jobs/\(job.id)/\(what)"))
                projects.jobs[j.id] = j
                projects.watch(j)
            } catch { actionError = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - 项目报告（项目根目录里 Spark 写的报告；里面的对话链接直接在这里打开）

struct AgentsReportSheet: View {
    let request: Agents.ReportRequest
    @Environment(\.dismiss) private var dismiss
    @State private var store = AgentsStore.shared
    @State private var state: Loaded = .loading

    private enum Loaded { case loading, none, failed(String), ok(path: String, mtime: Double?, nodes: [Agents.MD.Node]) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Project Report").font(.title2.weight(.semibold))
                Text(request.name).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if case .ok(let path, _, _) = state {
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                        Toasts.shared.show(String(localized: "Copied"))
                    }
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            Divider()
            switch state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .none:
                ContentUnavailableView("No Report Yet", systemImage: "doc.text", description: Text("Run Split & Merge on this project to write one."))
            case .failed(let e):
                ContentUnavailableView("Can't Open the Report", systemImage: "exclamationmark.triangle", description: Text(e))
            case .ok(let path, let mtime, let nodes):
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text([AgentsFmt.tilde(path, home: store.home), mtime.map { AgentsFmt.ago($0) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        AgentsMarkdownView(nodes: nodes)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .environment(\.openURL, OpenURLAction { url in
                    // 报告里的对话链接：/agents/#c=<助手>:<id>
                    if let f = url.fragment, f.hasPrefix("c=") {
                        let p = f.dropFirst(2).split(separator: ":", maxSplits: 1).map(String.init)
                        if p.count == 2, let e = Agents.Engine(rawValue: p[0]) {
                            AgentsProjects.shared.merge = nil
                            dismiss()
                            Task { await store.openChatRef(e, p[1]) }
                            return .handled
                        }
                    }
                    if let p = Agents.MD.filePath(url) { store.download(p); return .handled }
                    return .systemAction
                })
            }
        }
        .frame(minWidth: 640, idealWidth: 820, minHeight: 480, idealHeight: 760)
        .task { await load() }
    }

    private func load() async {
        do {
            let r = try await AgentsAPI.get("/agents/api/projects/report?target=\(AgentsAPI.q(request.target))&path=\(AgentsAPI.q(request.path))")
            guard let path = r["path"].str else { state = .none; return }
            let text = (r["text"].str ?? "").replacingOccurrences(of: #"<!--[\s\S]*?-->\s*"#, with: "", options: .regularExpression)
            state = .ok(path: path, mtime: r["mtime"].double, nodes: Agents.MD.parse(text))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}
