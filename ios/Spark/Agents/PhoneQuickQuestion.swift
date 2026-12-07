import SwiftUI

// MARK: - 临时提问（Quick Question）：iPhone 版
//
// 和 Mac / 网页一样：在项目里随手问几句，只读模式，不进对话列表；关掉后服务器连记录一起删。
// 可以"保留为对话"（Keep）。Mac 上是浮动面板，手机上是一个表单（可以拉到半屏，边看对话边问）。

@MainActor @Observable
final class AgentsQuickQuestion {
    static let shared = AgentsQuickQuestion()

    struct Project: Equatable, Identifiable {
        var path: String
        var name: String
        var target: String
        var id: String { target + "|" + path }
    }

    /// 只读模式（和网页 QA_MODE 一样）
    static func mode(_ e: Agents.Engine) -> String { e == .codex ? "read-only" : "plan" }

    /// 表单显示的项目（nil = 没打开）
    var project: Project?
    var engine: Agents.Engine = .claude
    private(set) var conv: Agents.Conversation?
    var input = ""
    var confirmClose = false

    @ObservationIgnored private var sse: AgentsSSE?
    @ObservationIgnored private var creating: Task<Agents.Summary, Error>?

    var isBusy: Bool { conv.map { ["running", "starting"].contains($0.s.status) } ?? false }
    var canKeep: Bool { conv.map { $0.s.nativeID != nil && !$0.blocks.isEmpty } ?? false }

    func ask(_ p: Project) {
        if project == p { return }
        discard()
        let st = AgentsStore.shared
        engine = st.engine.available(on: p.target) ? st.engine : .claude
        input = ""
        project = p
    }

    private func discard() {
        if let cr = creating {
            creating = nil
            Task { if let s = try? await cr.value { _ = try? await AgentsAPI.post("/agents/api/sessions/\(s.id)/close") } }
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
    }

    /// 关闭：问过东西的先确认（关掉会删除）
    func requestClose() {
        if let c = conv, !c.blocks.isEmpty { confirmClose = true } else { close() }
    }

    func keep() async {
        guard let c = conv else { return }
        do {
            try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/keep")
            sse?.stop(); sse = nil
            conv = nil
            project = nil
            let st = AgentsStore.shared
            st.open(c.s)
            PhoneAgentsUI.shared.opening = nil
            PhoneAgentsUI.shared.showDetail = true
            Task { await st.loadSidebar(refresh: true) }
            Toasts.shared.show(String(localized: "Kept as a chat in this project"))
        } catch { Toasts.shared.error(error) }
    }

    func send() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let p0 = project else { return }
        input = ""
        do {
            if conv == nil {
                let e = engine
                let st = AgentsStore.shared
                var body: [String: Any] = ["engine": e.rawValue, "target": p0.target, "cwd": p0.path, "mode": Self.mode(e), "ephemeral": true]
                if p0.target == st.target {
                    body["model"] = st.draftModel(e)
                    body["effort"] = st.draftEffort(e)
                }
                let t = Task { Agents.Summary(try await AgentsAPI.post("/agents/api/sessions", body)) }
                creating = t
                let s = try await t.value
                if creating == t { creating = nil }
                guard project == p0 else { _ = try? await AgentsAPI.post("/agents/api/sessions/\(s.id)/close"); return }
                conv = Agents.Conversation(s)
                connect()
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
                c.s.merge(d); changed = true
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

    private func syncNative(_ c: Agents.Conversation) async {
        guard let j = try? await AgentsAPI.get("/agents/api/sessions?all=1"),
              let s = j.array.first(where: { $0["id"].string == c.s.id }), let n = s["native_id"].str else { return }
        c.s.nativeID = n
        c.version += 1
    }
}

struct PhoneQuickQuestionSheet: View {
    @State private var qq = AgentsQuickQuestion.shared
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var qq = qq
        NavigationStack {
            ScrollView {
                if let c = qq.conv {
                    let _ = c.version
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(c.blocks) { b in AgentsBlockView(block: b, conv: c, isFirstPending: b === c.firstPending) }
                        if qq.isBusy { ProgressView().controlSize(.small) }
                    }
                    .padding(16)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "questionmark.bubble").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("Ask about \(qq.project?.name ?? "this project")").font(.headline)
                        Text("Read-only and not saved: closing deletes it. Keep it to turn it into a chat.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Picker("Agent", selection: $qq.engine) {
                            ForEach(Agents.Engine.allCases.filter { $0.available(on: qq.project?.target ?? "local") }) { e in Text(e.shortTitle).tag(e) }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.immediately)
            .safeAreaInset(edge: .bottom) { composer.padding(10) }
            .navigationTitle("Quick Question")
            .navigationSubtitle(qq.project?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { qq.requestClose() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Keep") { Task { await qq.keep() } }
                        .disabled(!qq.canKeep)
                }
            }
            .confirmationDialog("Close Quick Question?", isPresented: $qq.confirmClose) {
                Button("Close and Delete", role: .destructive) { qq.close() }
                Button("Keep as Chat") { Task { await qq.keep() } }.disabled(!qq.canKeep)
            } message: {
                Text("This question and its answers are deleted.")
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(qq.conv.map { !$0.blocks.isEmpty } ?? false)
        .onAppear { focused = true }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask a quick question…", text: Bindable(qq).input, axis: .vertical)
                .lineLimit(1...5)
                .focused($focused)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            if focused { PhoneHideKeyboardButton { focused = false }.padding(.bottom, 3) }
            Button {
                if qq.isBusy && qq.input.isEmpty { Task { await qq.interrupt() } } else { Task { await qq.send() } }
            } label: {
                Image(systemName: qq.isBusy && qq.input.isEmpty ? "stop.fill" : "arrow.up")
                    .font(.body.weight(.semibold))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .disabled(!qq.isBusy && qq.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel(qq.isBusy && qq.input.isEmpty ? "Stop" : "Send")
            .padding(4)
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}
