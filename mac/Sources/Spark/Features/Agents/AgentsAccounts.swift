import SwiftUI

// MARK: - 账户（/agents/api/accounts）：每个 agent 在每台机器上可以有多个账户（不同的配置目录）

extension Agents {
    struct UsageWindow: Identifiable, Equatable {
        let id: Int
        var title: String
        var group: String          // session / weekly
        var percent: Double?       // 已用 0–100
        var resetsAt: Double?
        var detail: String?
        var severity: String?
        var disabled: Bool

        init(_ i: Int, _ j: AgentsJSON) {
            id = i
            title = j["title"].str ?? ""
            group = j["group"].str ?? ""
            percent = j["percent"].double
            resetsAt = j["resetsAt"].double
            detail = j["detail"].str
            severity = j["severity"].str
            disabled = j["disabled"].bool ?? false
        }

        /// 用量偏高：橙色（≥ 100% 或服务器标了严重：红色）
        var tint: Color {
            let p = percent ?? 0
            if p >= 100 || ["critical", "exceeded", "error"].contains(severity ?? "") { return .red }
            if p > 80 || ["high", "warning"].contains(severity ?? "") { return .orange }
            return .accentColor
        }
    }

    struct Account: Identifiable, Equatable {
        var id: String
        var engine: Engine
        var target: String
        var dir: String
        var path: String
        var isDefault: Bool
        var loggedIn: Bool
        var email: String?
        var name: String?
        var org: String?
        var plan: String?
        var method: String?
        var label: String?
        var managed: Bool
        var hidden: Bool
        var active: Bool
        var installed: Bool
        var windows: [UsageWindow]
        var credits: AgentsJSON
        var limitReached: Bool
        var usageError: String?
        var usageAt: Double?

        init(_ j: AgentsJSON) {
            id = j["id"].string ?? ""
            engine = Engine(j["engine"].str)
            target = j["target"].str ?? "local"
            dir = j["dir"].str ?? ""
            path = j["path"].str ?? ""
            isDefault = j["default"].bool ?? false
            loggedIn = j["loggedIn"].bool ?? false
            email = j["email"].str.flatMap { $0.isEmpty ? nil : $0 }
            name = j["name"].str.flatMap { $0.isEmpty ? nil : $0 }
            org = j["org"].str
            plan = j["plan"].str.flatMap { $0.isEmpty ? nil : $0 }
            method = j["method"].str
            label = j["label"].str.flatMap { $0.isEmpty ? nil : $0 }
            managed = j["managed"].bool ?? false
            hidden = j["hidden"].bool ?? false
            active = j["active"].bool ?? false
            installed = j["installed"].bool ?? true
            let u = j["usage"]
            windows = u["windows"].array.enumerated().map { UsageWindow($0.offset, $0.element) }
            credits = u["credits"]
            limitReached = u["limitReached"].bool ?? false
            usageError = u["error"].str
            usageAt = u["at"].double
        }

        /// 显示名：自己起的名字 > 姓名 > 邮箱 > 登录方式
        var displayName: String {
            label ?? name ?? email ?? (loggedIn ? (method ?? engine.signInMethod) : String(localized: "Signed Out"))
        }
        /// 第二行：邮箱（显示名不是邮箱时）
        var secondary: String? {
            if let email, email != displayName { return email }
            return nil
        }
        var initial: String {
            let s = (label ?? name ?? email ?? methodTitle).trimmingCharacters(in: .whitespaces)
            return s.first.map { String($0).uppercased() } ?? "?"
        }
        var planTitle: String? { plan.map(Agents.planTitle) }
        var methodTitle: String { method ?? engine.signInMethod }

        /// 账户条上的小圆环：当前时段（没有就用本周）的用量
        var headlineWindow: UsageWindow? {
            windows.first { $0.group == "session" && $0.percent != nil && !$0.disabled }
                ?? windows.first { $0.percent != nil && !$0.disabled }
        }
    }

    struct AccountsInfo {
        var target: String
        var home: String
        var installed: [String: Bool]
        var accounts: [Account]
        var at: Double?
        init(_ j: AgentsJSON) {
            target = j["target"].str ?? "local"
            home = j["home"].str ?? ""
            installed = j["installed"].object.compactMapValues(\.bool)
            accounts = j["accounts"].array.map(Account.init)
            at = j["at"].double
        }
    }

    static func planTitle(_ p: String) -> String {
        switch p.lowercased() {
        case "max": "Max"
        case "pro": "Pro"
        case "prolite", "pro_lite": "Pro Lite"
        case "plus": "Plus"
        case "team": "Team"
        case "business": "Business"
        case "enterprise": "Enterprise"
        case "edu": "Edu"
        case "free": "Free"
        default: p.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// "Resets at 8:40 AM" / "Resets Tuesday 5:00 AM" / "Resets Dec 10, 5:00 AM"
    static func resetText(_ at: Double?) -> String? {
        guard let at else { return nil }
        let d = Date(timeIntervalSince1970: at)
        let now = Date()
        if d <= now { return String(localized: "Resets soon") }
        let cal = Calendar.current
        let time = d.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(d) { return String(localized: "Resets at \(time)") }
        if cal.isDateInTomorrow(d) { return String(localized: "Resets tomorrow at \(time)") }
        if d.timeIntervalSince(now) < 6 * 86400 { return String(localized: "Resets \(d.formatted(.dateTime.weekday(.wide))) \(time)") }
        return String(localized: "Resets \(d.formatted(.dateTime.month(.abbreviated).day())), \(time)")
    }
}

// MARK: - 账户相关的操作

extension AgentsStore {
    func accountList(_ e: Agents.Engine, _ t: String) -> [Agents.Account] {
        (accounts[t]?.accounts ?? []).filter { $0.engine == e && !$0.hidden }
            .sorted { ($0.active ? 0 : 1, $0.isDefault ? 0 : 1) < ($1.active ? 0 : 1, $1.isDefault ? 0 : 1) }
    }

    func activeAccount(_ e: Agents.Engine, _ t: String) -> Agents.Account? {
        let list = (accounts[t]?.accounts ?? []).filter { $0.engine == e }
        return list.first { $0.active } ?? list.first { $0.isDefault }
    }

    /// history / models 请求带上当前账户
    func acctQuery(_ e: Agents.Engine, _ t: String) -> String {
        guard e.hasAccounts, let a = activeAccount(e, t) else { return "" }
        return "&account=\(AgentsAPI.q(a.id))"
    }

    func loadAccounts(_ t: String, refresh: Bool = false) async {
        accountsLoading.insert(t)
        defer { accountsLoading.remove(t) }
        do {
            let j = try await AgentsAPI.get("/agents/api/accounts?target=\(AgentsAPI.q(t))\(refresh ? "&refresh=1" : "")")
            let before = accounts[t].map { info in Set(info.accounts.filter(\.active).map(\.id)) }
            let info = Agents.AccountsInfo(j)
            accounts[t] = info
            accountsError[t] = nil
            // 第一次拿到账户、或当前账户变了：历史 / 模型按账户重新加载
            let after = Set(info.accounts.filter(\.active).map(\.id))
            if before != after, t == target {
                if before != nil { models["\(t)|\(engine.rawValue)"] = nil }
                Task { await loadSidebar(refresh: true) }
                Task { await loadModels(t, engine, force: true) }
            }
        } catch {
            accountsError[t] = error.localizedDescription
        }
    }

    func useAccount(_ a: Agents.Account) async {
        do {
            try await AgentsAPI.post("/agents/api/accounts/update", ["account": a.id, "use": true])
            await loadAccounts(a.target)
            Toasts.shared.show("Using \(a.displayName)")
        } catch { Toasts.shared.error(error) }
    }

    func renameAccount(_ a: Agents.Account, _ label: String) async {
        do {
            try await AgentsAPI.post("/agents/api/accounts/update", ["account": a.id, "label": label.trimmingCharacters(in: .whitespaces)])
            await loadAccounts(a.target)
        } catch { Toasts.shared.error(error) }
    }

    func signOut(_ a: Agents.Account) async {
        do {
            try await AgentsAPI.post("/agents/api/accounts/logout", ["account": a.id])
            await loadAccounts(a.target, refresh: true)
            Toasts.shared.show("Signed out of \(a.displayName)")
        } catch { Toasts.shared.error(error) }
    }

    func forgetAccount(_ a: Agents.Account) async {
        do {
            try await AgentsAPI.post("/agents/api/accounts/forget", ["account": a.id])
            await loadAccounts(a.target)
            Toasts.shared.show("Removed \(a.displayName)")
        } catch { Toasts.shared.error(error) }
    }

    func addExistingFolder(_ t: String, _ e: Agents.Engine, dir: String, label: String) async {
        var body: [String: Any] = ["target": t, "engine": e.rawValue, "dir": dir.trimmingCharacters(in: .whitespaces)]
        if !label.trimmingCharacters(in: .whitespaces).isEmpty { body["label"] = label.trimmingCharacters(in: .whitespaces) }
        do {
            let j = try await AgentsAPI.post("/agents/api/accounts/add", body)
            if !j["accounts"].isNull { accounts[t] = Agents.AccountsInfo(j) } else { await loadAccounts(t) }
            Toasts.shared.show("Added \(dir)")
        } catch { Toasts.shared.error(error) }
    }

    func startSignIn(_ e: Agents.Engine? = nil, target t: String? = nil) {
        let eng = e ?? (engine.hasAccounts ? engine : .claude)
        sheet = .signIn(Agents.SignInRequest(engine: eng, target: t ?? target))
    }
}

// MARK: - 头像（首字母圆）

struct AgentsAvatar: View {
    let text: String
    var size: CGFloat = 26
    var dimmed = false
    var body: some View {
        Text(text)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(dimmed ? AnyShapeStyle(Color.secondary.gradient) : AnyShapeStyle(Color.accentColor.gradient), in: .circle)
            .accessibilityHidden(true)
    }
}

/// 小圆环（用量 / 上下文）
struct AgentsRing: View {
    let fraction: Double
    var tint: Color = .accentColor
    var size: CGFloat = 14
    var line: CGFloat = 2.2
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: line)
            Circle().trim(from: 0, to: min(max(fraction, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

/// 套餐小标签（"Max"、"Pro Lite"）
struct AgentsPlanBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(.fill.tertiary, in: .capsule)
    }
}

// MARK: - 列表底部的账户条（像 Claude 侧边栏底部的 "Name · Max ⌄"）

struct AgentsAccountChip: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        let e = store.engine, t = store.target
        Group {
            if !e.hasAccounts {
                Label("Providers are configured in opencode", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            } else if let a = store.activeAccount(e, t) {
                Menu { menu(e, t, a) } label: { label(a) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .help(a.loggedIn ? "\(a.displayName) · \(a.path)" : String(localized: "Not signed in"))
            } else if store.accountsLoading.contains(t) || store.accounts[t] == nil && store.accountsError[t] == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading account…").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            } else {
                HStack {
                    Text(store.accountsError[t] == nil ? "\(e.title) isn't set up on this machine" : "Accounts unavailable")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("Retry") { Task { await store.loadAccounts(t, refresh: true) } }.controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ a: Agents.Account) -> some View {
        HStack(spacing: 9) {
            AgentsAvatar(text: a.initial, size: 28, dimmed: !a.loggedIn)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(a.loggedIn ? a.displayName : String(localized: "Not Signed In"))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if a.loggedIn, let p = a.planTitle { AgentsPlanBadge(text: p) }
                }
                Text(subtitle(a))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if a.loggedIn, let w = a.headlineWindow, let p = w.percent {
                AgentsRing(fraction: p / 100, tint: w.tint)
                    .help("\(w.title): \(Int(p.rounded()))% used")
            }
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .contentShape(.rect)
    }

    private func subtitle(_ a: Agents.Account) -> String {
        if !a.loggedIn { return String(localized: "Sign in to use \(a.engine.title)") }
        if let w = a.headlineWindow, let p = w.percent {
            return "\(w.title) · \(Int(p.rounded()))% used"
        }
        return a.secondary ?? a.methodTitle
    }

    @ViewBuilder private func menu(_ e: Agents.Engine, _ t: String, _ a: Agents.Account) -> some View {
        let list = store.accountList(e, t)
        Section("\(e.title) on \(Agents.targetName(t))") {
            ForEach(list) { x in
                Button {
                    if !x.active { Task { await store.useAccount(x) } }
                } label: {
                    if x.active {
                        Label { Text(x.displayName); Text(accountDetail(x)) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(x.displayName)
                        Text(accountDetail(x))
                    }
                }
            }
        }
        Divider()
        Button("Usage…") { store.sheet = .usage }
        Button("Manage Accounts…") { store.sheet = .accounts }
        Button("Add Account…") { store.startSignIn(e, target: t) }
        Divider()
        if a.loggedIn {
            Button("Sign Out…") { store.signingOut = a }
        } else {
            Button("Sign In…") { store.sheet = .signIn(Agents.SignInRequest(engine: e, target: t, account: a.id)) }
        }
    }

    private func accountDetail(_ x: Agents.Account) -> String {
        [x.loggedIn ? x.planTitle : String(localized: "Signed out"), x.secondary, x.path].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - 退出登录 / 移除账户的确认

struct AgentsAccountDialogs: ViewModifier {
    @Binding var signingOut: Agents.Account?
    @Binding var removing: Agents.Account?
    @State private var store = AgentsStore.shared

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Sign out of \(signingOut?.displayName ?? "")?",
                                isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
                                titleVisibility: .visible, presenting: signingOut) { a in
                Button("Sign Out", role: .destructive) { Task { await store.signOut(a) } }
                Button("Cancel", role: .cancel) {}
            } message: { a in
                Text("\(a.engine.title) on \(Agents.targetName(a.target)) stops using this account (\(a.path)). Running conversations that use it may stop working. You can sign in again later.")
            }
            .confirmationDialog("Remove \(removing?.displayName ?? "")?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { a in
                Button("Remove", role: .destructive) { Task { await store.forgetAccount(a) } }
                Button("Cancel", role: .cancel) {}
            } message: { a in
                Text(a.managed
                     ? "This account was added in Spark. Its folder \(a.path) is deleted, including its sign-in and settings."
                     : "The folder \(a.path) is kept; Spark only stops showing it. Add it again with Add Existing Folder….")
            }
    }
}

// MARK: - 管理账户（表单）

struct AgentsAccountsSheet: View {
    @State private var store = AgentsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var target = AgentsStore.shared.target
    @State private var renaming: Agents.Account?
    @State private var renameText = ""
    @State private var addingFolder: Agents.Engine?
    @State private var folderPath = ""
    @State private var folderLabel = ""
    @State private var signingOut: Agents.Account?
    @State private var removing: Agents.Account?

    private let engines: [Agents.Engine] = [.claude, .codex, .antigravity]

    var body: some View {
        VStack(spacing: 0) {
            AgentsSheetHeader(title: "Manage Accounts", subtitle: "Sign in to several accounts and choose which one each agent uses.")
            Form {
                Section {
                    Picker("Machine", selection: $target) {
                        ForEach(store.targets) { t in Text(Agents.targetName(t.id)).tag(t.id) }
                    }
                } footer: {
                    Text("Each account lives in its own folder on the machine, so several accounts can stay signed in. Accounts that are already signed in are found automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let err = store.accountsError[target], store.accounts[target] == nil {
                    Section { AgentsErrorBox(text: err) }
                }
                ForEach(engines) { e in
                    Section {
                        let list = store.accountList(e, target)
                        if store.accounts[target] == nil {
                            HStack { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
                        } else if store.accounts[target]?.installed[e.rawValue] == false {
                            Text("\(e.title) isn't installed on this machine.").foregroundStyle(.secondary)
                        } else if list.isEmpty {
                            Text("No accounts yet.").foregroundStyle(.secondary)
                        }
                        ForEach(list) { a in row(a) }
                        // 按钮放在同一张卡片里（每个 agent 一样），不放在分组的页脚
                        if store.accounts[target] != nil && store.accounts[target]?.installed[e.rawValue] != false {
                            HStack(spacing: 8) {
                                Spacer()
                                Button("Add Existing Folder…") { folderPath = ""; folderLabel = ""; addingFolder = e }
                                Button("Add Account…") { store.sheet = .signIn(Agents.SignInRequest(engine: e, target: target)) }
                            }
                            .controlSize(.small)
                        }
                    } header: {
                        Label(e.title, systemImage: e.symbol)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button {
                    Task { await store.loadAccounts(target, refresh: true) }
                } label: {
                    if store.accountsLoading.contains(target) { ProgressView().controlSize(.small) } else { Text("Refresh") }
                }
                .disabled(store.accountsLoading.contains(target))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 620, height: 640)
        .navigationTitle("Manage Accounts")
        .task(id: target) { if store.accounts[target] == nil { await store.loadAccounts(target) } }
        .alert("Rename Account", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let a = renaming { Task { await store.renameAccount(a, renameText) } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A short name like Work or Personal.")
        }
        .alert("Add Existing Folder", isPresented: Binding(get: { addingFolder != nil }, set: { if !$0 { addingFolder = nil } }), presenting: addingFolder) { e in
            TextField(e == .claude ? "~/.claude-work" : e == .codex ? "~/.codex-work" : "~/.gemini-work", text: $folderPath)
            TextField("Name (optional)", text: $folderLabel)
            Button("Add") { Task { await store.addExistingFolder(target, e, dir: folderPath, label: folderLabel) } }
                .disabled(folderPath.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: { e in
            Text("A \(e.title) configuration folder on \(Agents.targetName(target)) that is already signed in.")
        }
        .modifier(AgentsAccountDialogs(signingOut: $signingOut, removing: $removing))
    }

    private func row(_ a: Agents.Account) -> some View {
        HStack(alignment: .center, spacing: 10) {
            AgentsAvatar(text: a.initial, size: 30, dimmed: !a.loggedIn)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(a.displayName).fontWeight(.medium).lineLimit(1)
                    if let p = a.planTitle, a.loggedIn { AgentsPlanBadge(text: p) }
                    if a.isDefault { AgentsPlanBadge(text: String(localized: "Default")) }
                }
                let line = [a.secondary, a.methodTitle == a.displayName ? nil : a.methodTitle].compactMap { $0 }.joined(separator: " · ")
                if !line.isEmpty {
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(a.path)
                    .font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if a.loggedIn {
                Label("Signed In", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .green))
            } else {
                Label("Signed Out", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .secondary))
            }
            if a.active {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
                    .help("In use")
                    .accessibilityLabel("In use")
            } else {
                Button("Use") { Task { await store.useAccount(a) } }
                    .controlSize(.small)
            }
            Menu {
                if !a.active { Button("Use") { Task { await store.useAccount(a) } } }
                Button("Rename…") { renameText = a.label ?? ""; renaming = a }
                if !a.loggedIn {
                    Button("Sign In Again…") { store.sheet = .signIn(Agents.SignInRequest(engine: a.engine, target: a.target, account: a.id)) }
                }
                Button("Copy Folder Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(a.path, forType: .string)
                }
                Divider()
                if a.loggedIn { Button("Sign Out…") { signingOut = a } }
                if !a.isDefault { Button("Remove…", role: .destructive) { removing = a } }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
        .padding(.vertical, 2)
    }
}

/// 表单顶部的标题（macOS 的表单没有标题栏）
struct AgentsSheetHeader: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title3.weight(.semibold))
            if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 2)
    }
}
