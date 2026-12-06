import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - 登录（POST accounts/login → 打开链接 → Codex 输入一次性代码 / Claude、Antigravity 粘贴授权码 → 轮询直到完成）

struct AgentsSignInSheet: View {
    let request: Agents.SignInRequest
    @State private var store = AgentsStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var engine: Agents.Engine = .claude
    @State private var target = "local"
    @State private var label = ""
    @State private var useDefault = false
    @State private var flow: AgentsJSON?
    @State private var starting = false
    @State private var startError: String?
    @State private var code = ""
    @State private var sendingCode = false
    @State private var opened = false
    @State private var copied = ""

    private var state: String { flow?["state"].str ?? (starting ? "starting" : "") }
    private var reauth: Agents.Account? {
        request.account.flatMap { id in store.accounts[request.target]?.accounts.first { $0.id == id } }
    }
    private var defaultAccount: Agents.Account? {
        store.accounts[target]?.accounts.first { $0.engine == engine && $0.isDefault }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: engine.symbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(reauth != nil ? "Sign In Again" : "Add Account").font(.title3.weight(.semibold))
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 8)
            if flow == nil && !starting {
                setup
            } else {
                steps
            }
            Divider()
            footer.padding(16)
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            engine = request.engine
            target = request.target
            label = request.label
        }
        .task(id: target) { if store.accounts[target] == nil { await store.loadAccounts(target) } }
        .task {  // 调试（截图用）：-agentsLoginID <id> 打开表单时接上一个已经开始的登录流程
            if let id = UserDefaults.standard.string(forKey: "agentsLoginID"), flow == nil,
               let j = try? await AgentsAPI.get("/agents/api/accounts/login?id=\(AgentsAPI.q(id))") {
                engine = Agents.Engine(j["engine"].str); target = j["target"].str ?? target
                flow = j
            }
        }
        .task(id: flow?["id"].str) { await poll() }
        .onDisappear(perform: cancelOnServer)
        .onChange(of: state) { _, s in
            if s == "done" {
                Toasts.shared.show(String(localized: "Signed in"))
                let newID = flow?["account"].str, eng = engine, t = target
                Task {
                    await store.loadAccounts(t, refresh: true)
                    // 当前账户没登录：自动改用刚登录的账户
                    if let id = newID, let cur = store.activeAccount(eng, t), !cur.loggedIn, cur.id != id,
                       let a = store.accounts[t]?.accounts.first(where: { $0.id == id }), a.loggedIn {
                        await store.useAccount(a)
                    }
                }
                dismiss()
            }
        }
    }

    private var subtitle: String {
        if let a = reauth { return "\(a.engine.title) · \(a.path) · \(Agents.targetName(a.target))" }
        return String(localized: "Sign in to \(engine.title) with a \(engine.signInMethod).")
    }

    // MARK: 第一步：选 agent / 机器 / 名字

    private var setup: some View {
        Form {
            if reauth == nil {
                Picker("Agent", selection: $engine) {
                    ForEach(Agents.Engine.allCases.filter(\.hasAccounts)) { e in Text(e.title).tag(e) }
                }
                Picker("Machine", selection: $target) {
                    ForEach(store.targets) { t in Text(Agents.targetName(t.id)).tag(t.id) }
                }
                TextField("Name", text: $label, prompt: Text("Optional, e.g. Work"))
                if let d = defaultAccount, !d.loggedIn {
                    Toggle(isOn: $useDefault) {
                        Text("Use the default folder")
                        Text("Sign in to \(d.path), which \(engine.title) uses when started without options. Otherwise a new folder is created for this account.")
                    }
                }
            }
            if let e = startError {
                AgentsErrorBox(text: e)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
    }

    // MARK: 第二步：打开链接 / 输入代码

    @ViewBuilder private var steps: some View {
        let f = flow ?? .null
        let url = f["url"].str.flatMap(URL.init(string:))
        VStack(alignment: .leading, spacing: 18) {
            if state == "error" || state == "cancelled" {
                AgentsErrorBox(text: f["error"].str ?? (state == "cancelled" ? String(localized: "Sign-in was cancelled.") : String(localized: "Sign-in failed.")))
            } else if url == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Getting the sign-in link from \(Agents.targetName(target))…").foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } else if let url {
                step(1, "Open the sign-in page") {
                    HStack(spacing: 8) {
                        if opened {
                            Button("Open in Browser") { open(url) }
                        } else {
                            Button("Open in Browser") { open(url) }.buttonStyle(.borderedProminent)
                        }
                        Button(copied == "url" ? "Copied" : "Copy Link") { copy(url.absoluteString, "url") }
                    }
                    Text(url.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                if let uc = f["userCode"].str, !uc.isEmpty {
                    step(2, "Enter this code on the page") {
                        HStack(spacing: 12) {
                            Text(uc)
                                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                                .textSelection(.enabled)
                            Button(copied == "code" ? "Copied" : "Copy Code") { copy(uc, "code") }
                        }
                        Text("The code expires after a few minutes.").font(.caption).foregroundStyle(.secondary)
                    }
                } else if f["needsCode"].bool == true {
                    step(2, "Paste the code shown after you sign in") {
                        HStack(spacing: 8) {
                            TextField("Authorization code", text: $code)
                                .textFieldStyle(.roundedBorder)
                                .font(.body.monospaced())
                                .onSubmit(sendCode)
                            if opened {
                                Button("Continue", action: sendCode)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || sendingCode)
                            } else {
                                Button("Continue", action: sendCode)
                                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || sendingCode)
                            }
                        }
                    }
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state == "verifying" ? "Verifying…" : "Waiting for you to finish signing in…")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func step<C: View>(_ n: Int, _ title: LocalizedStringKey, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: .circle)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                content()
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            if flow == nil && !starting {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Sign-In", action: start)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else if state == "error" || state == "cancelled" {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Try Again") { flow = nil; code = ""; opened = false; start() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    // MARK: 请求

    private func start() {
        var body: [String: Any] = ["target": target, "engine": engine.rawValue]
        if let a = reauth { body["account"] = a.id; body["target"] = a.target; body["engine"] = a.engine.rawValue }
        else if let d = request.dir { body["dir"] = d; if !label.isEmpty { body["label"] = label } }
        else if useDefault, defaultAccount?.loggedIn == false { body["useDefault"] = true }
        else { body["label"] = label.trimmingCharacters(in: .whitespaces) }
        starting = true
        startError = nil
        Task {
            do {
                flow = try await AgentsAPI.post("/agents/api/accounts/login", body)
            } catch {
                startError = error.localizedDescription
            }
            starting = false
        }
    }

    private func poll() async {
        guard let id = flow?["id"].str else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1.5))
            if Task.isCancelled || flow?["id"].str != id { return }
            if ["done", "error", "cancelled"].contains(state) { return }
            if let j = try? await AgentsAPI.get("/agents/api/accounts/login?id=\(AgentsAPI.q(id))"), flow?["id"].str == id {
                flow = j
            }
        }
    }

    private func sendCode() {
        guard let id = flow?["id"].str else { return }
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        sendingCode = true
        Task {
            do {
                let j = try await AgentsAPI.post("/agents/api/accounts/login/code", ["id": id, "code": c])
                if !j["state"].isNull { flow = j }
            } catch { Toasts.shared.error(error) }
            sendingCode = false
        }
    }

    /// 取消：关闭表单（onDisappear 里通知服务器结束登录进程，按 Esc 关闭时也一样）
    private func cancel() { dismiss() }

    private func cancelOnServer() {
        if let id = flow?["id"].str, !["done", "error", "cancelled"].contains(state) {
            Task { _ = try? await AgentsAPI.post("/agents/api/accounts/login/cancel", ["id": id]) }
        }
    }

    private func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
        opened = true
    }

    private func copy(_ s: String, _ what: String) {
        Clipboard.copy(s)
        copied = what
    }
}
