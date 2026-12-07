import SwiftUI

// MARK: - 旁问卡片（Side Notes）：/btw 的回答和本地命令（/status /cost /help …）的结果放在输入框上方的卡片里，
// 不进对话正文（和网页版 renderAbove 的 #aside 一样）。收起后是一个胶囊 "Side Notes · N"。

@MainActor @Observable
final class AgentsSideNotes {
    static let shared = AgentsSideNotes()

    struct Item: Identifiable {
        enum Kind { case btw, note, cmd }
        let id: String
        let kind: Kind
        /// /btw 的问题，或本地命令名（"/status"）
        let head: String
        /// run / done / error（note 一直是 done）
        var status: String
        /// 回答（Markdown）；用 Block 是为了复用对话里的 Markdown 渲染和缓存
        let body: Agents.Block
    }

    private(set) var items: [String: [Item]] = [:]
    private(set) var open: Set<String> = []
    private var nextID = 0

    func list(_ sid: String) -> [Item] { items[sid] ?? [] }
    func isOpen(_ sid: String) -> Bool { open.contains(sid) }
    func setOpen(_ sid: String, _ on: Bool) { if on { open.insert(sid) } else { open.remove(sid) } }

    func clear(_ sid: String) {
        items[sid] = nil
        open.remove(sid)
    }

    private func push(_ sid: String, _ item: Item, open show: Bool) {
        items[sid, default: []].append(item)
        if show { open.insert(sid) }
    }

    private func block(_ text: String) -> Agents.Block {
        nextID += 1
        let b = Agents.Block(id: -nextID, kind: .note)
        b.text = text
        return b
    }

    /// 正在跑的命令：先显示"运行中"，finish 填结果
    func run(_ sid: String, _ head: String, open show: Bool) -> String {
        nextID += 1
        let id = "c\(nextID)"
        push(sid, Item(id: id, kind: .cmd, head: head, status: "run", body: block("")), open: show)
        return id
    }

    func finish(_ sid: String, _ id: String, _ text: String, error: Bool = false) {
        // 命令跑的时候对话可能从"正在打开"换成了真的：按 id 找
        guard let key = items[sid]?.contains(where: { $0.id == id }) == true ? sid : items.first(where: { $0.value.contains { $0.id == id } })?.key,
              let i = items[key]?.firstIndex(where: { $0.id == id }) else { return }
        items[key]![i].status = error ? "error" : "done"
        let b = items[key]![i].body
        b.text = [b.text, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func remove(_ sid: String, _ id: String) {
        items[sid]?.removeAll { $0.id == id }
        if items[sid]?.isEmpty == true { clear(sid) }
    }

    func move(_ from: String, _ to: String) {
        guard let l = items.removeValue(forKey: from) else { return }
        items[to, default: []] += l
        if open.remove(from) != nil { open.insert(to) }
    }

    /// 本地命令的结果（总是展开）
    func note(_ sid: String, _ head: String, _ text: String) {
        nextID += 1
        push(sid, Item(id: "n\(nextID)", kind: .note, head: head, status: "done", body: block(text)), open: true)
    }

    /// spark_btw 事件：live = 正在发生的（打开对话时重放的历史只记下，不弹开卡片）
    func btw(_ c: Agents.Conversation, _ e: AgentsJSON, live: Bool) {
        let sid = c.s.id
        let id = "b" + (e["id"].string ?? "")
        var list = items[sid] ?? []
        if !list.contains(where: { $0.id == id }) {
            list.append(Item(id: id, kind: .btw, head: e["q"].str ?? "", status: "run", body: block("")))
            if live { open.insert(sid) }
        }
        if let st = e["status"].str, st != "run", let i = list.firstIndex(where: { $0.id == id }) {
            list[i].status = st
            list[i].body.text = e["answer"].str ?? e["error"].str ?? ""
        }
        items[sid] = list
    }
}

// MARK: - 卡片 / 胶囊

struct AgentsAsideCard: View {
    /// nil = 新对话页（/usage、/help 的结果；还没有对话，不能追问）
    let conv: Agents.Conversation?
    private var sid: String { conv?.s.id ?? "new" }
    @State private var notes = AgentsSideNotes.shared
    @State private var asking = false
    @State private var question = ""
    @FocusState private var focused: Bool

    var body: some View {
        let items = notes.list(sid)
        if !items.isEmpty && !AgentsStore.shared.input.hasPrefix("/") {   // 正在选命令 / 对话：让出位置给列表
            if notes.isOpen(sid) {
                card(items)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                chip(items)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.opacity)
            }
        }
    }

    private func card(_ items: [AgentsSideNotes.Item]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Side Notes").font(.callout.weight(.semibold))
                Text("Not part of the conversation").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button("Clear") { withAnimation(.smooth(duration: 0.2)) { notes.clear(sid) } }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Remove all side notes")
                Button { withAnimation(.smooth(duration: 0.2)) { notes.setOpen(sid, false) } } label: {
                    Image(systemName: "chevron.down").fontWeight(.semibold)
                }
                .buttonStyle(.borderless)
                .help("Hide")
                .accessibilityLabel("Hide Side Notes")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(items) { it in row(it).id(it.id) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                }
                .frame(maxHeight: 240)
                .fixedSize(horizontal: false, vertical: true)
                .onAppear { proxy.scrollTo(items.last?.id, anchor: .top) }
                .onChange(of: items.map(\.status)) { proxy.scrollTo(items.last?.id, anchor: .top) }   // 最新一条从头看起
            }

            if asking {
                HStack(spacing: 6) {
                    Text("/btw").font(.callout.monospaced()).foregroundStyle(.secondary)
                    TextField("Ask another side question…", text: $question)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit(send)
                        .onExitCommand { asking = false; question = "" }
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .innerBlock()
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .onAppear { focused = true }
            } else if conv != nil {
                Button("Ask a Follow-up") { asking = true }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.outer))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func row(_ it: AgentsSideNotes.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if it.kind == .btw {
                    Text("/btw").font(.caption.weight(.semibold).monospaced()).foregroundStyle(.secondary)
                    Text(it.head).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(it.head).font(.caption.weight(.semibold).monospaced()).foregroundStyle(.secondary)
                }
            }
            if it.status == "run" {
                HStack(spacing: 6) { ProgressView().controlSize(.mini); AgentsShimmerText(text: String(localized: it.kind == .btw ? "Thinking…" : "Running…")) }
                    .font(.callout)
            } else if it.status == "error" {
                Text(it.body.text).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if it.kind == .cmd && it.body.text.range(of: #"(?m)^\s*(#|\|)|\*\*"#, options: .regularExpression) == nil {
                Text(it.body.text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)   // 纯文本输出：保留换行和缩进
            } else {
                AgentsBlockMarkdown(block: it.body)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerBlock(.fill.quinary)
    }

    private func chip(_ items: [AgentsSideNotes.Item]) -> some View {
        Button { withAnimation(.smooth(duration: 0.2)) { notes.setOpen(sid, true) } } label: {
            HStack(spacing: 6) {
                if items.contains(where: { $0.status == "run" }) { ProgressView().controlSize(.mini) }
                Image(systemName: "text.bubble").foregroundStyle(.secondary)
                Text("Side Notes · \(items.count)")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .help("Show Side Notes")
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let c = conv else { return }
        question = ""
        Task {
            do { try await AgentsStore.shared.control(c, ["action": "btw", "q": q]) } catch {
                Toasts.shared.error(error)
                question = q
            }
        }
    }
}
