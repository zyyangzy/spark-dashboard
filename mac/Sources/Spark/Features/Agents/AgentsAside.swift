import SwiftUI

// MARK: - 旁问卡片（Side Notes）：/btw 的回答和本地命令（/status /cost /help …）的结果放在输入框上方的卡片里，
// 不进对话正文（和网页版 renderAbove 的 #aside 一样）。收起后是一个胶囊 "Side Notes · N"。

@MainActor @Observable
final class AgentsSideNotes {
    static let shared = AgentsSideNotes()

    struct Item: Identifiable {
        enum Kind { case btw, note }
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

    /// 本地命令的结果（总是展开）
    func note(_ c: Agents.Conversation, _ head: String, _ text: String) {
        nextID += 1
        push(c.s.id, Item(id: "n\(nextID)", kind: .note, head: head, status: "done", body: block(text)), open: true)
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
    let conv: Agents.Conversation
    @State private var notes = AgentsSideNotes.shared
    @State private var asking = false
    @State private var question = ""
    @FocusState private var focused: Bool

    var body: some View {
        let sid = conv.s.id
        let items = notes.list(sid)
        if !items.isEmpty {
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
                Button("Clear") { withAnimation(.smooth(duration: 0.2)) { notes.clear(conv.s.id) } }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Remove all side notes")
                Button { withAnimation(.smooth(duration: 0.2)) { notes.setOpen(conv.s.id, false) } } label: {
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
                .onAppear { proxy.scrollTo(items.last?.id, anchor: .bottom) }
                .onChange(of: items.count) { proxy.scrollTo(items.last?.id, anchor: .bottom) }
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
            } else {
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
                HStack(spacing: 6) { ProgressView().controlSize(.mini); AgentsShimmerText(text: String(localized: "Thinking…")) }
                    .font(.callout)
            } else if it.status == "error" {
                Text(it.body.text).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else {
                AgentsBlockMarkdown(block: it.body)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerBlock(.fill.quinary)
    }

    private func chip(_ items: [AgentsSideNotes.Item]) -> some View {
        Button { withAnimation(.smooth(duration: 0.2)) { notes.setOpen(conv.s.id, true) } } label: {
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
        guard !q.isEmpty else { return }
        question = ""
        let c = conv
        Task {
            do { try await AgentsStore.shared.control(c, ["action": "btw", "q": q]) } catch {
                Toasts.shared.error(error)
                question = q
            }
        }
    }
}
