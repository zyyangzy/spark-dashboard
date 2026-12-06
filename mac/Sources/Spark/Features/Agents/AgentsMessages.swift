import SwiftUI
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 用户消息（和网页同一套）：附件清单 → 缩略图 / 文件标签；合并 / 交接的上下文 → 文档卡片；复制、编辑后分叉重发
//
// Mac 和 iPhone 共用（见 ios/tools/shared.txt）。

extension Agents {
    /// 发送时附在消息末尾的附件清单的标题（网页英文 / 中文、Mac 版用同一句英文）
    static let attachedLabels = ["Attached files (temporary uploads, deleted after 24 h):", "附件（临时上传，24 小时后自动删除）："]
    static let seeAttached = ["Please look at the attached files.", "请查看附件。"]

    /// 用户消息 -> 正文 + 附件路径（附件清单从正文里拿掉）
    static func splitAttachments(_ text: String) -> (body: String, paths: [String]) {
        for lb in attachedLabels {
            guard let r = text.range(of: "\n\n" + lb + "\n", options: .backwards) else { continue }
            let paths = text[r.upperBound...].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }.filter { !$0.isEmpty }
            var body = String(text[..<r.lowerBound])
            if seeAttached.contains(body) { body = "" }
            return (body, paths)
        }
        return (text, [])
    }

    static func isImagePath(_ p: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "bmp"].contains((p as NSString).pathExtension.lowercased())
    }

    /// 直接交给模型看的附件（图片，Claude 还有 PDF；服务器按引擎再筛一次）
    static func modelAttachment(_ p: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "pdf"].contains((p as NSString).pathExtension.lowercased())
    }

    // 合并 / 拆分 / 交接时 Spark 生成的第一条消息（网页 parseSeed / splitSync）
    static let syncMark = "[Spark handoff]", seedMark = "[Spark merge]", userMark = "\n[Spark user message]\n"

    struct Seed {
        var n = 0
        var part = ""
        var split: String?
        var body = ""
        var agent = ""
        var ctx = ""
        var structured = false
    }

    static func parseSeed(_ s: String) -> Seed {
        let head = s.components(separatedBy: "\n").first ?? s
        var d = Seed()
        if let m = head.firstMatch(#"from (\d+) earlier chat"#) { d.n = Int(m) ?? 0 }
        if let m = head.firstMatch(#"\((?:part|goal|topic): (.+?)\)\.?\s*$"#) { d.part = m }
        d.split = head.firstMatch(#"split from the chat “(.*)”"#)
        if let h = s.firstMatch(#"<!-- spark:human -->\n?([\s\S]*?)\n?<!-- /spark:human -->"#) {
            d.body = h.trimmingCharacters(in: .whitespacesAndNewlines)
            d.structured = true
            if let r = s.range(of: #"<!-- spark:agent(?: path="([^"]*)")? -->\n?([\s\S]*?)\n?<!-- /spark:agent -->"#, options: .regularExpression) {
                let blk = String(s[r])
                d.ctx = blk.firstMatch(#"path="([^"]*)""#) ?? ""
                d.agent = blk.replacingOccurrences(of: #"^<!-- spark:agent[^>]*-->\n?"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\n?<!-- /spark:agent -->$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return d
        }
        var body = s.contains("\n") ? String(s[s.index(after: s.firstIndex(of: "\n")!)...]) : ""
        if let r = body.range(of: #"\n*(?:---\n)?This is the starting context for this chat\.[\s\S]*$"#, options: .regularExpression) { body.removeSubrange(r) }
        d.body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return d
    }

    /// 交接消息 -> (附带的用户原话, 交接的内容)；不是交接消息返回 nil
    static func splitSync(_ s: String) -> (user: String, body: String)? {
        guard s.hasPrefix(syncMark) else { return nil }
        let r = s.range(of: userMark, options: .backwards)
        var body = String(s[s.index(s.startIndex, offsetBy: syncMark.count)..<(r?.lowerBound ?? s.endIndex)])
        body = body.replacingOccurrences(of: #"<!-- spark:sync \{.*?\} -->"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*(Use this only as context:[^\n]*|Acknowledge in one sentence and wait for my next message\. Do not run any tools\.)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (r.map { String(s[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "", body)
    }
}

private extension String {
    /// 第一个匹配的第一个分组
    func firstMatch(_ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: self) else { return nil }
        return String(self[r])
    }
}

// MARK: - 视图

struct AgentsUserMessage: View {
    let block: Agents.Block
    let conv: Agents.Conversation

    var body: some View {
        let text = block.text
        if text.hasPrefix(Agents.seedMark) {
            AgentsDocCard(id: docID, head: seedHead, seed: Agents.parseSeed(text))
        } else if let sy = Agents.splitSync(text) {
            VStack(alignment: .trailing, spacing: 8) {
                AgentsDocCard(id: docID, head: "Context from another agent", seed: Agents.Seed(body: sy.body))
                if !sy.user.isEmpty { AgentsUserBubble(text: sy.user) }
            }
        } else if block.editing {
            AgentsEditBranch(block: block, conv: conv)
        } else {
            let parts = Agents.splitAttachments(text)
            let imgs = Array(NSOrderedSet(array: block.images + parts.paths.filter(Agents.isImagePath))) as? [String] ?? []
            let files = parts.paths.filter { !Agents.isImagePath($0) }
            VStack(alignment: .trailing, spacing: 6) {
                if !imgs.isEmpty {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        ForEach(imgs, id: \.self) { p in AgentsRemoteImage(path: p, conv: conv) }
                    }
                } else if block.nImages > 0 {
                    chip(block.nImages == 1 ? "1 image" : "\(block.nImages) images", symbol: "photo")
                }
                if !parts.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    AgentsUserBubble(text: parts.body)
                }
                if !files.isEmpty {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        ForEach(files, id: \.self) { p in
                            Button { AgentsStore.shared.download(p) } label: { chip(AgentsFmt.base(p), symbol: "doc") }
                                .buttonStyle(.plain)
                                .help(p)
                        }
                    }
                }
                actions(parts.body)
            }
        }
    }

    private var docID: String { (conv.s.nativeID ?? conv.s.id) + ":\(block.text.prefix(400).hashValue)" }
    private var seedHead: String {
        let d = Agents.parseSeed(block.text)
        let src = d.split != nil ? "split from one chat" : d.n > 0 ? "\(d.n) original chat\(d.n == 1 ? "" : "s")" : ""
        return (d.structured ? "Report section" : "Merged context") + (src.isEmpty ? "" : " · " + src)
    }

    private func chip(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 240)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
    }

    /// 复制；编辑后从这里分叉重发（原对话不变）。Antigravity 只能整段分叉，临时提问不分叉。
    private func actions(_ body: String) -> some View {
        HStack(spacing: 2) {
            Spacer(minLength: 0)
            Button { Clipboard.copy(Agents.cleanCmdTags(body), toast: String(localized: "Copied")) } label: {
                Image(systemName: "doc.on.doc").frame(width: 24, height: 22).contentShape(.rect)
            }
            .help("Copy")
            .accessibilityLabel("Copy")
            if AgentsStore.shared.canBranch(conv) {
                Button {
                    for b in conv.blocks where b.editing { b.editing = false }
                    block.editing = true
                } label: {
                    Label("Edit", systemImage: "pencil").frame(height: 22).contentShape(.rect)
                }
                .help("Edit and send as a new branch — this chat stays as it is")
            }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.tertiary)
        .labelStyle(.titleAndIcon)
    }
}

/// 编辑一条用户消息，作为新分支发出
struct AgentsEditBranch: View {
    let block: Agents.Block
    let conv: Agents.Conversation
    @State private var text = ""
    @State private var restore = false
    @State private var busy = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused($focused)
                .frame(minHeight: 70, maxHeight: 260)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.background.secondary, in: .rect(cornerRadius: Radius.pop, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.pop, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { restoreToggle; Spacer(minLength: 8); buttons }
                VStack(alignment: .trailing, spacing: 8) { restoreToggle; HStack(spacing: 8) { buttons } }
            }
            Text("Opens a new chat with the conversation up to here plus your edited message. The original chat is kept.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.leading, 60)
        .padding(.top, 6)
        .onAppear {
            text = Agents.cleanCmdTags(Agents.splitAttachments(block.text).body)
            focused = true
        }
    }

    @ViewBuilder private var restoreToggle: some View {
        if conv.s.engine == .claude {
            Toggle("Also restore files to this point", isOn: $restore)
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .font(.callout)
                .help("Undo the file edits Claude made from this message on (Claude Code's checkpoints)")
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Cancel") { block.editing = false }
            .keyboardShortcut(.cancelAction)
        Button {
            busy = true
            Task {
                await AgentsStore.shared.branch(conv, block, text: text.trimmingCharacters(in: .whitespacesAndNewlines), restoreFiles: restore)
                busy = false
            }
        } label: {
            if busy { ProgressView().controlSize(.small) } else { Label("Send as New Branch", systemImage: "arrow.triangle.branch") }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// 合并 / 交接的上下文：可折叠的文档卡片（默认折叠，助手上下文再藏一层）
struct AgentsDocCard: View {
    let id: String
    let head: String
    let seed: Agents.Seed
    @AppStorage("agents.docsOpen") private var openIDs = ""
    @State private var showCtx = false

    private var open: Bool { openIDs.split(separator: "\n").contains { $0 == id } }
    private func setOpen(_ on: Bool) {
        var l = openIDs.split(separator: "\n").map(String.init).filter { $0 != id }
        if on { l.append(id) }
        openIDs = l.suffix(400).joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.snappy) { setOpen(!open) } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary)
                    Text(head).font(.callout.weight(.semibold))
                    if !seed.part.isEmpty { Text(seed.part).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0)).foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            AgentsMarkdownView(nodes: Agents.MD.parse(seed.body))
                .frame(maxHeight: open ? nil : 120, alignment: .top)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: open ? 1 : 0.55), .init(color: open ? .black : .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            if !open {
                Button("Show All") { withAnimation(.snappy) { setOpen(true) } }
                    .buttonStyle(.borderless)
                    .font(.callout.weight(.medium))
            }
            if !seed.agent.isEmpty {
                DisclosureGroup(isExpanded: $showCtx) {
                    AgentsMarkdownView(nodes: showCtx ? Agents.MD.parse(seed.agent) : [])
                        .padding(.top, 4)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "terminal")
                        Text("Agent context")
                        if !seed.ctx.isEmpty { Text(seed.ctx).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).strokeBorder(.separator, lineWidth: 0.5))
        .padding(.top, 6)
    }
}

/// 会话所在机器上的图片（经 /api/agents/file 读取；缓存在内存里）
struct AgentsRemoteImage: View {
    let path: String
    let conv: Agents.Conversation
    @State private var image: PlatformImage?
    @State private var failed = false

    @MainActor private static var cache: [String: PlatformImage] = [:]

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image).resizable().scaledToFill()
            } else if failed {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 150, height: 110)
        .clipShape(.rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator, lineWidth: 0.5))
        .contentShape(.rect)
        .onTapGesture { AgentsStore.shared.download(path) }
        .help(path)
        .accessibilityLabel("Image \(AgentsFmt.base(path))")
        .task(id: path) { await load() }
    }

    private var query: String {
        "target=\(AgentsAPI.q(conv.s.target))&cwd=\(AgentsAPI.q(conv.info.cwd ?? conv.s.cwd))&path=\(AgentsAPI.q(path))&inline=1"
    }

    private func load() async {
        let key = conv.s.target + "|" + path
        if let hit = Self.cache[key] { image = hit; return }
        do {
            let (data, resp) = try await AgentsAPI.session.data(from: SparkAPI.url("/api/agents/file?" + query))
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let img = PlatformImage(data: data) else { failed = true; return }
            Self.cache[key] = img
            image = img
        } catch { failed = true }
    }
}

/// 排队的消息（输入框上方）：这一轮结束后按顺序发出；可以取回编辑或移除
struct AgentsQueueBox: View {
    let conv: Agents.Conversation

    var body: some View {
        if !conv.queue.isEmpty {
            VStack(spacing: 4) {
                ForEach(Array(conv.queue.enumerated()), id: \.element.id) { i, q in
                    HStack(spacing: 8) {
                        Text(i == 0 ? "Next" : "Then \(i + 1)").font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                        Text(Agents.splitAttachments(q.text).body.isEmpty ? q.text : Agents.splitAttachments(q.text).body)
                            .font(.callout).lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Edit") { Task { await AgentsStore.shared.unqueue(conv, q.id, edit: true) } }
                            .help("Take it back into the message box")
                        Button { Task { await AgentsStore.shared.unqueue(conv, q.id, edit: false) } } label: { Image(systemName: "xmark") }
                            .help("Remove")
                            .accessibilityLabel("Remove queued message")
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect(.regular, in: .rect(cornerRadius: Radius.inner))
                }
            }
        }
    }
}

// MARK: - 动作：分叉、编辑重发、排队、@ 引用文件

extension AgentsStore {
    /// 能不能从某条消息分叉：要有原生 id；Antigravity 只能整段分叉；临时提问不分叉
    func canBranch(_ c: Agents.Conversation) -> Bool {
        c.s.nativeID != nil && c.s.engine != .antigravity && !c.s.ephemeral
    }

    /// 编辑后从这条消息之前分叉，发出新消息；Claude 可以顺便把文件恢复到那时
    func branch(_ c: Agents.Conversation, _ b: Agents.Block, text: String, restoreFiles: Bool) async {
        guard !text.isEmpty else { return }
        let at: [String: Any] = ["index": c.userIndex(b), "text": Agents.splitAttachments(b.text).body]
        Toasts.shared.show(String(localized: "Creating the branch…"), seconds: 30)
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/fork", ["at": at, "text": text, "restore_files": restoreFiles])
            b.editing = false
            let s = Agents.Summary(r["session"])
            Toasts.shared.show(restoreFiles && !r["session"]["files"].isNull ? String(localized: "Files restored · branch created") : String(localized: "Branch created"))
            open(s)
            Task { await loadSessions(); await loadSidebar(refresh: true) }
        } catch {
            Toasts.shared.error(error)
        }
    }

    /// 整段复制成一个新对话，在新对话里继续（原对话不变）
    func forkChat(_ c: Agents.Conversation) async {
        guard c.s.nativeID != nil else { Toasts.shared.show(String(localized: "Start the conversation first (send a message)")); return }
        Toasts.shared.show(String(localized: "Forking…"), seconds: 30)
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/fork")
            Toasts.shared.show(String(localized: "Forked — this is the copy"))
            open(Agents.Summary(r["session"]))
            Task { await loadSessions(); await loadSidebar(refresh: true) }
        } catch {
            Toasts.shared.error(error)
        }
    }

    /// 取回排队的消息：edit = 放回输入框
    func unqueue(_ c: Agents.Conversation, _ id: String, edit: Bool) async {
        do {
            let r = try await AgentsAPI.post("/agents/api/sessions/\(c.s.id)/unqueue", ["id": id])
            if edit, let t = r["item"]["text"].str {
                input = [t, input].filter { !$0.isEmpty }.joined(separator: "\n\n")
                focusToken += 1
            }
        } catch {
            Toasts.shared.error(error)
        }
    }

    // MARK: @ 引用文件

    /// 输入框末尾的 @词（光标总在末尾时足够用）：返回 (@ 的位置, 查询)
    func mentionToken() -> (start: String.Index, query: String)? {
        let v = input
        guard let r = v.range(of: #"(^|\s)@([^\s@]*)$"#, options: .regularExpression) else { return nil }
        let at = v[r].firstIndex(of: "@")!
        return (at, String(v[v.index(after: at)...]))
    }

    /// 对话目录（新对话用选的项目）
    var mentionCwd: String? {
        if let c = conv { return c.info.cwd ?? c.s.cwd }
        return draft.cwd.isEmpty ? nil : draft.cwd
    }

    /// 补全列表：目录（以 / 结尾）和文件，模糊匹配；文件列表在后台取（缓存 60 秒）
    func mentionItems() -> [Agents.SlashCommand] {
        guard let tok = mentionToken(), let cwd = mentionCwd else { return [] }
        let k = curTarget + "|" + cwd
        guard let list = fileLists[k], Date().timeIntervalSince(list.at) < 60 else {
            loadFileList(curTarget, cwd)
            return fileLists[k].map { Self.fileMatches($0.paths, tok.query) } ?? [Agents.SlashCommand(name: "", detail: String(localized: "Listing files…"), tag: "@")]
        }
        return Self.fileMatches(list.paths, tok.query)
    }

    private func loadFileList(_ t: String, _ cwd: String) {
        let k = t + "|" + cwd
        guard !fileLoading.contains(k) else { return }
        fileLoading.insert(k)
        Task {
            defer { fileLoading.remove(k) }
            guard let j = try? await AgentsAPI.get("/agents/api/files?target=\(AgentsAPI.q(t))&cwd=\(AgentsAPI.q(cwd))") else {
                fileLists[k] = (Date(), []); return
            }
            fileLists[k] = (Date(), j["dirs"].array.compactMap { $0.str.map { $0 + "/" } } + j["files"].array.compactMap(\.str))
        }
    }

    nonisolated static func fileMatches(_ list: [String], _ q: String) -> [Agents.SlashCommand] {
        let q = q.lowercased()
        func sub(_ s: String) -> Bool {
            var it = q.makeIterator(), c = it.next()
            for ch in s where ch == c { c = it.next() }
            return c == nil
        }
        var out: [(Double, String)] = []
        for p in list {
            let lp = p.lowercased(), b = lp.hasSuffix("/") ? String(lp.dropLast()).components(separatedBy: "/").last ?? lp : lp.components(separatedBy: "/").last ?? lp
            let tail = Double(p.count) / 1000
            let sc: Double = q.isEmpty ? Double(p.split(separator: "/").count) * 10 + tail
                : b.hasPrefix(q) ? tail : b.contains(q) ? 1 + tail : lp.contains(q) ? 2 + tail : sub(lp) ? 3 + tail : -1
            if sc >= 0 { out.append((sc, p)) }
        }
        return out.sorted { $0.0 < $1.0 }.prefix(30).map { p in
            let name = p.1.hasSuffix("/") ? (String(p.1.dropLast()).components(separatedBy: "/").last ?? p.1) + "/" : p.1.components(separatedBy: "/").last ?? p.1
            return Agents.SlashCommand(name: p.1, detail: name, tag: "@")
        }
    }

    /// 选中一个文件：把 @词换成 @相对路径（目录不加空格，继续往下选）
    func pickMention(_ path: String) {
        guard let tok = mentionToken(), !path.isEmpty else { return }
        input = String(input[..<tok.start]) + "@" + path + (path.hasSuffix("/") ? "" : " ")
        focusToken += 1
    }
}

// MARK: - 通知：对话跑完 / 需要审批或回答 / 出错时提醒（不在看那个对话时）

@MainActor
final class AgentsNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AgentsNotifier()

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "agents.notify") }
        set { UserDefaults.standard.set(newValue, forKey: "agents.notify") }
    }
    private var seen: [String: (status: String, at: Date)] = [:]

    /// 启动时设好代理（点通知打开对话）
    func setup() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// 开 / 关；开的时候请求权限
    func toggle() async {
        if enabled { enabled = false; Toasts.shared.show(String(localized: "Notifications off")); return }
        let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard ok else {
            Toasts.shared.show(String(localized: "Notifications are turned off for Spark in System Settings"), error: true, seconds: 6)
            return
        }
        enabled = true
        setup()
        Toasts.shared.show(String(localized: "Notifications on"))
    }

    private var appActive: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// 状态变化：from → to（服务器轮询和事件流都会报告，20 秒内同一状态只提醒一次）
    func statusChanged(_ s: Agents.Summary, from: String?, to: String) {
        guard enabled, let from, from != to, !s.ephemeral else { return }
        let store = AgentsStore.shared
        #if os(macOS)
        let looking = appActive && store.current == s.id && AppState.shared.page == .agents
        #else
        let looking = appActive && store.current == s.id
        #endif
        if looking { return }
        let body: String
        if to == "waiting" { body = String(localized: "Needs your approval or an answer") }
        else if to == "idle" && (from == "running" || from == "waiting") { body = String(localized: "Finished") }
        else if to == "error" || (to == "disconnected" && from == "running") { body = String(localized: "Stopped with an error") }
        else { return }
        if let last = seen[s.id], last.status == to, Date().timeIntervalSince(last.at) < 20 { return }
        seen[s.id] = (to, Date())
        let c = UNMutableNotificationContent()
        c.title = "\(s.engine.title) · \(s.title.isEmpty ? String(localized: "Chat") : String(s.title.prefix(60)))"
        c.body = body
        c.sound = .default
        c.threadIdentifier = "spark-agents"
        c.userInfo = ["sid": s.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "spark-" + s.id, content: c, trigger: nil))
    }

    // 前台时也显示（看的是别的对话）
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    // 点通知：打开那个对话
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let sid = response.notification.request.content.userInfo["sid"] as? String else { return }
        await MainActor.run {
            let store = AgentsStore.shared
            #if os(macOS)
            NSApp.activate()
            AppState.shared.page = .agents
            #else
            PhoneNav.shared.tab = .agents
            #endif
            if let s = store.sessions.first(where: { $0.id == sid }) { store.open(s) }
        }
    }
}
