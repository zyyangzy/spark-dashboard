import SwiftUI

// MARK: - 用量（模仿 Claude › Settings › Usage：标题 + 重置时间 / 细进度条 / "52% used"）

struct AgentsUsageSheet: View {
    @State private var store = AgentsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var engine: Agents.Engine = AgentsStore.shared.engine.hasAccounts ? AgentsStore.shared.engine : .claude

    private var enginePicker: some View {
        Picker("Agent", selection: $engine) {
            ForEach(Agents.Engine.allCases.filter(\.hasAccounts)) { e in Text(e.title).tag(e) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    var body: some View {
        let t = store.target
        let list = store.accountList(engine, t)
        VStack(spacing: 0) {
            // 宽的时候标题和切换并排；窄屏（iPhone 外屏）放不下就上下排
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center) {
                    AgentsSheetHeader(title: "Usage", subtitle: "Plan limits on \(Agents.targetName(t))").fixedSize()
                    Spacer(minLength: 12)
                    enginePicker.padding(.trailing, 20).padding(.top, 16)
                }
                VStack(alignment: .leading, spacing: 4) {
                    AgentsSheetHeader(title: "Usage", subtitle: "Plan limits on \(Agents.targetName(t))")
                    enginePicker.padding(.horizontal, 20)
                }
            }
            Form {
                if store.accounts[t] == nil {
                    Section {
                        HStack { ProgressView().controlSize(.small); Text("Loading usage…").foregroundStyle(.secondary) }
                    }
                } else if list.isEmpty {
                    Section {
                        Text("\(engine.title) has no accounts on \(Agents.targetName(t)).").foregroundStyle(.secondary)
                    }
                }
                ForEach(list) { a in
                    Section {
                        if !a.loggedIn {
                            HStack {
                                Text("Signed out").foregroundStyle(.secondary)
                                Spacer()
                                Button("Sign In…") { store.sheet = .signIn(Agents.SignInRequest(engine: a.engine, target: a.target, account: a.id)) }
                            }
                        } else if a.windows.isEmpty && a.usageError == nil {
                            Text("This account doesn't report usage limits.").foregroundStyle(.secondary)
                        }
                        ForEach(a.windows) { w in AgentsUsageRow(window: w) }
                        if a.limitReached {
                            Label("Usage limit reached", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        if let c = credits(a) {
                            LabeledContent {
                                Text(c.value).monospacedDigit()
                            } label: {
                                Text("Usage credits")
                                Text(c.note)
                            }
                        }
                        if let err = a.usageError {
                            Label(err, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        header(a)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let at = store.accounts[t]?.at {
                    Text("Updated \(Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.loadAccounts(t, refresh: true) }
                } label: {
                    if store.accountsLoading.contains(t) { ProgressView().controlSize(.small) } else { Text("Refresh") }
                }
                .disabled(store.accountsLoading.contains(t))
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .macFrame(width: 640, height: 500)
        .task { if store.accounts[t] == nil { await store.loadAccounts(t) } }
    }

    private func header(_ a: Agents.Account) -> some View {
        HStack(spacing: 8) {
            Text(a.active ? String(localized: "Your usage") : a.displayName)
                .font(.headline)
                .foregroundStyle(.primary)
            if let p = a.planTitle, a.loggedIn { Text(p).font(.callout).foregroundStyle(.secondary) }
            Spacer()
            Text([a.active ? a.secondary ?? (a.label ?? a.name) : a.secondary, a.path].compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .textCase(nil)
    }

    /// Claude：{enabled, used, limit, currency}；Codex：{balance, unlimited, has}
    private func credits(_ a: Agents.Account) -> (value: String, note: String)? {
        let c = a.credits
        guard !c.isNull else { return nil }
        if let bal = c["balance"].double {
            if c["has"].bool == false { return nil }
            return (c["unlimited"].bool == true ? String(localized: "Unlimited") : bal.formatted(.number.precision(.fractionLength(0...2))),
                    String(localized: "Credit balance"))
        }
        if let used = c["used"].double {
            let cur = c["currency"].str ?? "USD"
            let money = used.formatted(.currency(code: cur))
            if c["enabled"].bool == false { return (money, String(localized: "Off · used when you hit a plan limit")) }
            if let lim = c["limit"].double { return (money, String(localized: "of \(lim.formatted(.currency(code: cur))) this month")) }
            return (money, String(localized: "Used this month"))
        }
        return nil
    }
}

struct AgentsUsageRow: View {
    #if os(macOS)
    static let labelWidth: CGFloat = 210
    #else
    static let labelWidth: CGFloat = 140
    #endif
    let window: Agents.UsageWindow

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(window.title)
                if let d = window.detail, !d.isEmpty {
                    Text(d).font(.callout).foregroundStyle(.secondary)
                }
                if !window.disabled, let r = Agents.resetText(window.resetsAt) {
                    Text(r).font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(width: Self.labelWidth, alignment: .leading)
            AgentsUsageBar(fraction: window.disabled ? 0 : (window.percent ?? 0) / 100, tint: window.tint)
                .opacity(window.disabled || window.percent == nil ? 0.4 : 1)
            Text(trailing)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var trailing: String {
        if window.disabled { return String(localized: "Off") }
        guard let p = window.percent else { return "–" }
        return String(localized: "\(Int(p.rounded()))% used")
    }
}

/// 细进度条（像 Claude 的用量页）
struct AgentsUsageBar: View {
    let fraction: Double
    var tint: Color = .accentColor
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(tint).frame(width: max(fraction > 0 ? 4 : 0, g.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 5)
    }
}
