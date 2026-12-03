import SwiftUI

/// 右侧检查器：计划 / 改动 / 会话信息
struct AgentsInspector: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        let c = store.conv
        let _ = c?.version
        VStack(spacing: 0) {
            Picker("Inspector", selection: $store.inspectorTab) {
                ForEach(Agents.InspectorTab.allCases) { t in
                    if t == .changes, let n = c.map(changeCount), n > 0 { Text("Changes \(n)").tag(t) } else { Text(t.title).tag(t) }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let c {
                        switch store.inspectorTab {
                        case .plan: plan(c)
                        case .changes: changes(c)
                        case .info: info(c)
                        }
                    } else {
                        empty("Start or open a conversation to see its plan, file changes and details.")
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .inspectorColumnWidth(min: 260, ideal: 320, max: 520)
    }

    private func changeCount(_ c: Agents.Conversation) -> Int {
        if c.s.engine == .codex, let d = c.turnDiff, !d.isEmpty { return Agents.splitTurnDiff(d).count }
        return c.fileOrder.count
    }

    private func empty(_ t: LocalizedStringKey) -> some View {
        Text(t).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity).multilineTextAlignment(.center).padding(.top, 30)
    }

    // MARK: 计划

    @ViewBuilder private func plan(_ c: Agents.Conversation) -> some View {
        if let todos = c.todos, !todos.isEmpty {
            let done = todos.filter(\.done).count
            sectionTitle("\(done) of \(todos.count) done")
            ProgressView(value: Double(done), total: Double(todos.count))
            AgentsTodoList(todos: todos)
        } else if let p = c.codexPlan, !p.steps.isEmpty {
            if let n = p.note, !n.isEmpty { Text(n).font(.callout).foregroundStyle(.secondary) }
            AgentsTodoList(todos: p.steps)
        } else {
            empty("No plan yet. When the agent breaks work into steps, they show up here.")
        }
    }

    // MARK: 改动

    @ViewBuilder private func changes(_ c: Agents.Conversation) -> some View {
        if c.s.engine == .codex, let d = c.turnDiff, !d.isEmpty {
            ForEach(Array(Agents.splitTurnDiff(d).enumerated()), id: \.offset) { _, f in
                AgentsFileDisclosure(path: f.path, rows: f.rows)
            }
        } else if !c.fileOrder.isEmpty {
            ForEach(c.fileOrder, id: \.self) { p in
                if let f = c.files[p] { AgentsFileDisclosure(path: f.path, rows: f.rows) }
            }
        } else {
            empty("No file changes in this session yet.")
        }
    }

    // MARK: 信息

    @ViewBuilder private func info(_ c: Agents.Conversation) -> some View {
        let s = c.s
        let mo = Agents.findModel(store.models["\(s.target)|\(s.engine.rawValue)"] ?? [], s.model ?? c.model)
        let modelName: String = {
            let n = mo?.name ?? c.model ?? s.model ?? String(localized: "Default model")
            if let m = c.model, let mn = mo?.name, m != mn { return "\(mn) (\(m))" }
            return n
        }()
        VStack(alignment: .leading, spacing: 8) {
            infoRow("Agent", s.engine.title + (c.info.version.map { " " + $0 } ?? ""))
            infoRow("Machine", Agents.targetName(s.target))
            infoRow("Status", Agents.statusTitle(s.status))
            infoRow("Model", modelName)
            if let e = s.effort ?? c.effort { infoRow("Reasoning", Agents.effortTitle(e)) }
            infoRow("Mode", Agents.mode(s.engine, s.mode).title)
            infoRow("Folder", c.info.cwd ?? s.cwd, mono: true)
            infoRow("Session ID", c.info.session ?? s.nativeID ?? "–", mono: true)
        }
        if let ctx = c.contextUse {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle("Context")
                Gauge(value: min(ctx.used, ctx.max), in: 0...ctx.max) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .tint(ctx.used / ctx.max > 0.8 ? .orange : .accentColor)
                Text("\(AgentsFmt.n(ctx.used)) of \(AgentsFmt.n(ctx.max)) tokens · \(Int((ctx.used / ctx.max * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        if s.engine == .claude, let cost = c.usage.cost {
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                sectionTitle("Cost")
                BigNumber(value: String(format: "$%.3f", cost), unit: "")
                if c.usage.input != nil || c.usage.output != nil {
                    Text("Last turn: \(AgentsFmt.n(c.usage.input)) in · \(AgentsFmt.n(c.usage.output)) out · \(AgentsFmt.n(c.usage.cacheRead)) cached")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        if s.engine == .codex, !c.tokenUsage["total"].isNull {
            let tu = c.tokenUsage["total"]
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Tokens")
                infoRow("Input", "\(AgentsFmt.n(tu["inputTokens"].double)) (\(AgentsFmt.n(tu["cachedInputTokens"].double)) cached)")
                infoRow("Output", AgentsFmt.n(tu["outputTokens"].double))
                infoRow("Reasoning", AgentsFmt.n(tu["reasoningOutputTokens"].double))
            }
        }
        if s.engine == .opencode, !c.ocTokens.isNull {
            let t = c.ocTokens
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Tokens")
                infoRow("Input", AgentsFmt.n(t["input"].double))
                infoRow("Output", AgentsFmt.n(t["output"].double))
                if let r = t["reasoning"].double { infoRow("Reasoning", AgentsFmt.n(r)) }
            }
        }
        let rows = rateRows(c)
        if !rows.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Usage Limits")
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(r.name).font(.callout)
                            Spacer()
                            Text("\(Int(r.pct.rounded()))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Gauge(value: min(max(r.pct, 0), 100), in: 0...100) { EmptyView() }
                            .gaugeStyle(.accessoryLinearCapacity)
                            .tint(r.pct > 80 ? .orange : .accentColor)
                        if let at = r.resets {
                            Text("Resets \(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
    }

    private func rateRows(_ c: Agents.Conversation) -> [(name: String, pct: Double, resets: Double?)] {
        let r = c.rate
        guard !r.isNull else { return [] }
        if c.s.engine == .claude {
            return r["unifiedWindows"].object.sorted { $0.key < $1.key }.map { k, v in
                (k.replacingOccurrences(of: "_", with: " ").capitalized, (v["utilization"].double ?? 0) * 100, v["resetsAt"].double)
            }
        }
        return ["primary", "secondary"].compactMap { k in
            let x = r[k]
            guard !x.isNull else { return nil }
            let mins = x["windowDurationMins"].double ?? 0
            let name = mins >= 1440 ? "\(Int((mins / 1440).rounded()))-Day" : "\(Int((mins / 60).rounded()))-Hour"
            return (name, x["usedPercent"].double ?? 0, x["resetsAt"].double)
        }
    }

    private func sectionTitle(_ t: String) -> some View {
        Text(t).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func infoRow(_ k: LocalizedStringKey, _ v: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Text(v)
                .font(mono ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
        }
    }
}

struct AgentsFileDisclosure: View {
    let path: String
    let rows: [Agents.DiffRow]
    @State private var open = false

    var body: some View {
        let add = rows.filter { $0.kind == "+" }.count, del = rows.filter { $0.kind == "-" }.count
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(AgentsFmt.base(path)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("+\(add)").foregroundStyle(.green).font(.caption.monospacedDigit())
                    Text("−\(del)").foregroundStyle(.red).font(.caption.monospacedDigit())
                }
                .font(.callout)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(path)
            if open {
                AgentsDiffView(path: path, rows: rows, maxRows: 1500)
            }
        }
    }
}
