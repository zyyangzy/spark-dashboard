import SwiftUI

/// 归档（右边）：这台机器上所有助手和账户的归档对话，按时间分组（和网页一样）。可恢复、删除所选（先确认；
/// 只删确认时列出的那些，按助手 + 账户 + id，没有"全部删除"——列表可能在确认之后变了）。
/// 哪些对话在归档里由服务器决定，这里只显示。
struct AgentsArchiveView: View {
    @State private var store = AgentsStore.shared

    var body: some View {
        @Bindable var store = store
        let d = store.archive[store.target]
        let items = d?.items ?? []
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Archive").font(.largeTitle.weight(.bold))
                    Text(lead(d))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let err = d?.error { AgentsErrorBox(text: err) }
                ForEach(d?.errors ?? [], id: \.self) { AgentsErrorBox(text: $0) }
                if d == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if items.isEmpty && d?.error == nil {
                    // 空状态在整栏里居中（不是跟着左对齐的标题挤在左边）
                    ContentUnavailableView("The Archive Is Empty", systemImage: "archivebox",
                                           description: Text("Unfiled chats you haven't touched in 30 days show up here."))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                } else if !items.isEmpty {
                    actionBar(items)
                    ForEach(buckets(items), id: \.title) { b in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(b.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(b.items.enumerated()), id: \.element.archiveKey) { i, c in
                                    if i > 0 { Divider().padding(.leading, 70) }
                                    row(c)
                                }
                            }
                            .padding(4)
                            .cardBackground()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)   // 先撑满，再限制最大宽度并居中
            .frame(maxWidth: 820)
            .padding(.horizontal, 32)
            .padding(.top, 24)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .alert(deleteTitle, isPresented: Binding(get: { store.archiveDeleting != nil }, set: { if !$0 { store.archiveDeleting = nil } }),
               presenting: store.archiveDeleting) { del in
            Button("Delete", role: .destructive) { Task { await store.deleteArchived(del) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Their conversation history on \(Agents.targetName(store.target)) is deleted permanently. Folders and files are kept.")
        }
    }

    private func lead(_ d: Agents.Archive?) -> String {
        let n = d?.items.count ?? 0
        let count = d == nil ? String(localized: "Loading…") : n == 1 ? String(localized: "1 chat") : String(localized: "\(n) chats")
        return [Agents.targetName(store.target), count, String(localized: "Unfiled chats move here after 30 days without activity.")].joined(separator: " · ")
    }

    private var deleteTitle: String {
        guard let d = store.archiveDeleting else { return "" }
        let n = d.items.count
        return n == 1 ? String(localized: "Delete 1 chat?") : String(localized: "Delete \(n) chats?")
    }

    // MARK: 全选 / 删除所选

    private func actionBar(_ items: [Agents.Chat]) -> some View {
        let sel = store.archiveSelection.intersection(items.map(\.archiveKey)).count
        let boxes = items.map { c in
            Binding(get: { store.archiveSelection.contains(c.archiveKey) },
                    set: { on in if on { store.archiveSelection.insert(c.archiveKey) } else { store.archiveSelection.remove(c.archiveKey) } })
        }
        return HStack(spacing: 8) {
            Toggle(sources: boxes, isOn: \.self) { Text("Select All") }
                .toggleStyle(.checkbox)
            Spacer()
            Button(sel > 0 ? "Delete \(sel)" : "Delete Selected", role: .destructive) {
                store.archiveDeleting = Agents.ArchiveDeletion(items: items.filter { store.archiveSelection.contains($0.archiveKey) })
            }
            .foregroundStyle(sel == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.red))
            .disabled(sel == 0)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .cardBackground()
    }

    private func row(_ c: Agents.Chat) -> some View {
        let k = c.archiveKey
        let on = store.archiveSelection.contains(k)
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { on }, set: { v in if v { store.archiveSelection.insert(k) } else { store.archiveSelection.remove(k) } }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(c.displayTitle)
            AgentsEngineIcon(engine: c.engine, size: 20)
            Text(c.displayTitle).lineLimit(1)
            Spacer(minLength: 12)
            Text(c.unfiled ? String(localized: "Unfiled") : AgentsFmt.tilde(c.cwd, home: store.home))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: 200, alignment: .leading)
            Text(AgentsFmt.agoShort(c.mtime))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 56, alignment: .trailing)
            Button("Restore") { Task { await store.setArchived(c, false) } }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(on ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
        .contentShape(.rect)
        .onTapGesture { if on { store.archiveSelection.remove(k) } else { store.archiveSelection.insert(k) } }
        .help([c.displayTitle, [c.engine.title, AgentsFmt.tilde(c.cwd, home: store.home), AgentsFmt.ago(c.mtime)].filter { !$0.isEmpty }.joined(separator: " · ")].joined(separator: "\n"))
    }

    // MARK: 分组：今天 / 昨天 / 最近 7 天 / 最近 30 天 / 按月

    private func buckets(_ items: [Agents.Chat]) -> [(title: String, items: [Agents.Chat])] {
        let d0 = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        var out: [(String, [Agents.Chat])] = []
        for c in items {
            let t = c.mtime
            let b = t >= d0 ? String(localized: "Today")
                : t >= d0 - 86400 ? String(localized: "Yesterday")
                : t >= d0 - 7 * 86400 ? String(localized: "Previous 7 Days")
                : t >= d0 - 30 * 86400 ? String(localized: "Previous 30 Days")
                : Date(timeIntervalSince1970: t).formatted(.dateTime.year().month(.wide))
            if out.last?.0 == b { out[out.count - 1].1.append(c) } else { out.append((b, [c])) }
        }
        return out
    }
}
