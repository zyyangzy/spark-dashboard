import SwiftUI

// MARK: - 输入框上方：计划（可折叠）+ 改动条（"3 files changed +12 −4  Review"）
// 取代以前右侧检查器里的 Plan / Changes 标签页（像 Claude Code 的待办列表、Codex 的计划和改动条）

extension Agents {
    @MainActor
    static func changedFiles(_ c: Conversation) -> [(path: String, rows: [DiffRow])] {
        if c.s.engine == .codex, let d = c.turnDiff, !d.isEmpty { return splitTurnDiff(d) }
        return c.fileOrder.compactMap { p in c.files[p].map { ($0.path, $0.rows) } }
    }

    @MainActor
    static func planSteps(_ c: Conversation) -> (steps: [Todo], note: String?)? {
        if let t = c.todos, !t.isEmpty { return (t, nil) }
        if let p = c.codexPlan, !p.steps.isEmpty { return p }
        return nil
    }
}

struct AgentsWorkPanel: View {
    let conv: Agents.Conversation
    @State private var store = AgentsStore.shared

    var body: some View {
        let _ = conv.version
        let plan = Agents.planSteps(conv)
        let files = Agents.changedFiles(conv)
        if plan != nil || !files.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let plan { planSection(plan) }
                if plan != nil && !files.isEmpty { Divider().padding(.horizontal, 12) }
                if !files.isEmpty { changesBar(files) }
            }
            .background(.background, in: .rect(cornerRadius: Radius.inner))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator.opacity(0.7), lineWidth: 0.5))
        }
    }

    private func planSection(_ plan: (steps: [Agents.Todo], note: String?)) -> some View {
        let done = plan.steps.filter(\.done).count
        let doing = plan.steps.first(where: \.doing)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { store.planOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").foregroundStyle(.secondary).frame(width: 16)
                    Text("Plan").fontWeight(.medium)
                    if !store.planOpen, let doing {
                        Text(doing.text).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    Text("\(done) of \(plan.steps.count) done").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    AgentsRing(fraction: Double(done) / Double(max(plan.steps.count, 1)), tint: done == plan.steps.count ? .green : .accentColor, size: 13, line: 2)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(store.planOpen ? 0 : -90))
                }
                .font(.callout)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(store.planOpen ? "Hide Plan" : "Show Plan")
            if store.planOpen {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let n = plan.note, !n.isEmpty { Text(n).font(.callout).foregroundStyle(.secondary) }
                        AgentsTodoList(todos: plan.steps)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 24)
                }
                .frame(maxHeight: 170)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func changesBar(_ files: [(path: String, rows: [Agents.DiffRow])]) -> some View {
        let add = files.reduce(0) { $0 + $1.rows.filter { $0.kind == "+" }.count }
        let del = files.reduce(0) { $0 + $1.rows.filter { $0.kind == "-" }.count }
        return HStack(spacing: 8) {
            Image(systemName: "doc.on.doc").foregroundStyle(.secondary).frame(width: 16)
            Text(files.count == 1 ? "1 file changed" : "\(files.count) files changed").fontWeight(.medium)
            Text("+\(add)").foregroundStyle(.green).monospacedDigit()
            Text("−\(del)").foregroundStyle(.red).monospacedDigit()
            Text(files.map { AgentsFmt.base($0.path) }.joined(separator: ", "))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button("Review") { store.sheet = .review }
                .controlSize(.small)
                .help("Review the changed files")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - 改动（表单）

struct AgentsReviewSheet: View {
    @State private var store = AgentsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let files = store.conv.map(Agents.changedFiles) ?? []
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Changes").font(.title3.weight(.semibold))
                    if let c = store.conv {
                        Text((files.count == 1 ? String(localized: "1 file") : String(localized: "\(files.count) files")) + " · " + (c.info.cwd ?? c.s.cwd)).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 工作区的 git 状态（不是 git 仓库时不显示）：暂存 / 丢弃 / 提交 / 推送，worktree 合并回去
                    if let c = store.conv {
                        AgentsGitSection(conv: c)
                        if !files.isEmpty {
                            Text("Edits in This Chat").font(.headline).padding(.top, 4)
                        }
                    }
                    if files.isEmpty {
                        EmptyNote(text: "No file changes in this conversation yet.")
                    }
                    ForEach(Array(files.enumerated()), id: \.offset) { _, f in
                        AgentsFileDisclosure(path: f.path, rows: f.rows, initiallyOpen: files.count <= 4)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .macFrame(width: 760, height: 620)
    }
}

// MARK: - 会话信息（工具栏 ⓘ 弹出）

struct AgentsInfoPopover: View {
    let conv: Agents.Conversation
    var embedded = false
    @State private var store = AgentsStore.shared

    var body: some View {
        let _ = conv.version
        let s = conv.s
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: s.engine.symbol).foregroundStyle(.tint)
                Text(s.engine.title + (conv.info.version.map { " " + $0 } ?? "")).font(.headline)
                Spacer()
                StatusLabel(text: Agents.statusTitle(s.status), state: statusState(s.status))
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                row("Machine", Agents.targetName(s.target))
                row("Folder", conv.info.cwd ?? s.cwd, mono: true)
                if let a = account {
                    row("Account", [a.displayName, a.planTitle].compactMap { $0 }.joined(separator: " · "))
                }
                row("Model", modelName)
                if let e = s.effort ?? conv.effort, !e.isEmpty { row("Effort", store.effortTitle(e)) }
                row("Mode", Agents.mode(s.engine, s.mode, in: s.engine == .antigravity ? conv.acpModes : nil).title)
                row("Session", conv.info.session ?? s.nativeID ?? "–", mono: true)
                row("Spark ID", s.id, mono: true)
            }
            if let ctx = conv.contextUse {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Context").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(AgentsFmt.n(ctx.used)) of \(AgentsFmt.n(ctx.max)) · \(Int((ctx.used / ctx.max * 100).rounded()))%")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    AgentsUsageBar(fraction: ctx.used / ctx.max, tint: ctx.used / ctx.max > 0.8 ? .orange : .accentColor)
                }
            }
            let tok = tokens
            if !tok.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tokens").font(.subheadline.weight(.semibold))
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                        ForEach(Array(tok.enumerated()), id: \.offset) { _, r in row(r.0, r.1) }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: embedded ? nil : 360)
    }

    private var account: Agents.Account? {
        guard let id = conv.s.account else { return nil }
        return store.accounts[conv.s.target]?.accounts.first { $0.id == id }
    }

    private var modelName: String {
        let s = conv.s
        let list = s.engine == .antigravity && !conv.acpModels.isEmpty ? conv.acpModels : (store.models["\(s.target)|\(s.engine.rawValue)"] ?? [])
        let mo = Agents.findModel(list, s.model ?? conv.model)
        if let m = conv.model, let mn = mo?.name, m != mn { return "\(mn) (\(m))" }
        return mo?.name ?? conv.model ?? s.model ?? String(localized: "Default model")
    }

    private var tokens: [(LocalizedStringKey, String)] {
        let c = conv
        switch c.s.engine {
        case .claude:
            var r: [(LocalizedStringKey, String)] = []
            if let cost = c.usage.cost { r.append(("Cost", String(format: "$%.3f", cost))) }
            if c.usage.input != nil || c.usage.output != nil {
                r.append(("Last turn", "\(AgentsFmt.n(c.usage.input)) in · \(AgentsFmt.n(c.usage.output)) out · \(AgentsFmt.n(c.usage.cacheRead)) cached"))
            }
            return r
        case .codex:
            let t = c.tokenUsage["total"]
            guard !t.isNull else { return [] }
            return [("Input", "\(AgentsFmt.n(t["inputTokens"].double)) (\(AgentsFmt.n(t["cachedInputTokens"].double)) cached)"),
                    ("Output", AgentsFmt.n(t["outputTokens"].double)), ("Reasoning", AgentsFmt.n(t["reasoningOutputTokens"].double))]
        case .opencode:
            let t = c.ocTokens
            guard !t.isNull else { return [] }
            return [("Input", AgentsFmt.n(t["input"].double)), ("Output", AgentsFmt.n(t["output"].double))]
        case .antigravity:
            let u = c.acpUsage
            guard !u.isNull else { return [] }
            return [("Input", "\(AgentsFmt.n(u["inputTokens"].double)) (\(AgentsFmt.n(u["cachedReadTokens"].double)) cached)"),
                    ("Output", AgentsFmt.n(u["outputTokens"].double)), ("Total", AgentsFmt.n(u["totalTokens"].double))]
        }
    }

    private func statusState(_ s: String) -> StatusLabel.State {
        switch s {
        case "running": .ok
        case "waiting": .warn
        case "error": .bad
        case "starting": .busy
        default: .off
        }
    }

    private func row(_ k: LocalizedStringKey, _ v: String, mono: Bool = false) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v)
                .font(mono ? .system(.callout, design: .monospaced) : .callout)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

struct AgentsFileDisclosure: View {
    let path: String
    let rows: [Agents.DiffRow]
    var initiallyOpen = false
    @State private var open: Bool?

    var body: some View {
        let add = rows.filter { $0.kind == "+" }.count, del = rows.filter { $0.kind == "-" }.count
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.smooth(duration: 0.2)) { open = !isOpen }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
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
            if isOpen {
                AgentsDiffView(path: path, rows: rows, maxRows: 1500)
            }
        }
    }
}

extension AgentsFileDisclosure {
    fileprivate var isOpen: Bool { open ?? initiallyOpen }
}
