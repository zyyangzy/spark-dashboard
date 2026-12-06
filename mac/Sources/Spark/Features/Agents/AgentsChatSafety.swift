import SwiftUI
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers

// MARK: - 对话安全（和网页版 132c825 / cefbc2d 一致）
//
// • 每个对话（和"新对话"页）各有自己的草稿：文字（inputs）+ 附件（attachmentsByKey）。切换对话时各自留着，附件不会跟到别的对话。
// • 附件上传失败会挡住发送（不会悄悄丢掉附件），可以"重试"或移除。
// • 发送失败：文字和附件放回原来那个对话的草稿，和那里新输入的内容合在一起。
// • 导出用服务器上的完整事件（/sessions/<id>/full）重建一遍，页面里的回放会截断很长的输出。
// • 归档删除按 助手 + 账户 + id 精确匹配，只删确认时列出的那些。

extension Agents.Chat {
    /// 归档里的唯一标识：助手 + 账户 + 原生 id（不同账户可能有同 id 的对话）
    var archiveKey: String { [engine.rawValue, account ?? "", hid ?? "sid:" + (sid ?? "")].joined(separator: ":") }
}

extension Agents.Block {
    /// 问答卡片要提交的答案：多选的选项用逗号连起来，自己填的答案排在选项后面（和网页一致）
    func composedAnswers() -> [String: String] {
        var out: [String: String] = [:]
        for k in Set(picks.keys).union(other.keys) {
            let v = ((picks[k] ?? []) + [(other[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)])
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            if !v.isEmpty { out[k] = v }
        }
        return out
    }
}

extension AgentsStore {
    // MARK: 每个对话各自的附件

    /// 当前对话（或新对话页）的附件
    var attachments: [Agents.Attachment] {
        get { attachmentsByKey[inputKey] ?? [] }
        set { attachmentsByKey[inputKey] = newValue.isEmpty ? nil : newValue }
    }

    /// 把没发出去的文字和附件放回某个对话的草稿（放在已有内容前面，一条都不丢）
    func restoreDraft(_ key: String, text: String, attachments atts: [Agents.Attachment]) {
        let now = inputs[key] ?? ""
        inputs[key] = [text, now].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
        let have = attachmentsByKey[key] ?? []
        let merged = atts.filter { a in !have.contains { $0.id == a.id } } + have
        attachmentsByKey[key] = merged.isEmpty ? nil : merged
        if key == inputKey { focusToken += 1 }
    }

    /// 附件可能已经不在当前对话里（上传中切换了对话）：按 id 在所有草稿里找
    private func updateAttachment(_ id: UUID, _ change: (inout Agents.Attachment) -> Void) {
        for (k, list) in attachmentsByKey {
            if let i = list.firstIndex(where: { $0.id == id }) {
                change(&attachmentsByKey[k]![i])
                return
            }
        }
    }

    private func attachment(_ id: UUID) -> Agents.Attachment? {
        for list in attachmentsByKey.values { if let a = list.first(where: { $0.id == id }) { return a } }
        return nil
    }

    // MARK: 上传：到会话所在机器的临时目录（24 小时后删除），发送时把路径附在消息后

    func addFiles(_ urls: [URL]) {
        let t = curTarget
        for url in urls {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            var a = Agents.Attachment(name: url.lastPathComponent, size: size, target: t)
            a.source = url
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), size < 20_000_000 {
                a.thumb = PlatformImage(contentsOfFile: url.path)
            }
            attachments.append(a)
            upload(a.id)
        }
        focusToken += 1
    }

    /// 上传失败的附件：再传一次（还是传到当初那台机器）
    func retryUpload(_ id: UUID) {
        guard let a = attachment(id), a.err != nil, a.source != nil else { return }
        upload(id)
    }

    func unattach(_ id: UUID) {
        for k in Array(attachmentsByKey.keys) {
            attachmentsByKey[k]?.removeAll { $0.id == id }
            if attachmentsByKey[k]?.isEmpty == true { attachmentsByKey[k] = nil }
        }
    }

    private func upload(_ id: UUID) {
        guard let a = attachment(id), let url = a.source else { return }
        updateAttachment(id) { $0.err = nil; $0.path = nil }
        let t = a.target
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var req = URLRequest(url: SparkAPI.url("/api/agents/upload?target=\(AgentsAPI.q(t))&name=\(AgentsAPI.q(a.name))"))
            req.httpMethod = "POST"
            req.setValue("1", forHTTPHeaderField: "X-Spark")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 600
            do {
                let (data, resp) = try await AgentsAPI.session.upload(for: req, fromFile: url)
                let j = AgentsJSON.parse(data) ?? .null
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let p = j["path"].str else {
                    throw SparkError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, j["error"].str ?? "")
                }
                updateAttachment(id) { $0.path = p; $0.name = j["name"].str ?? $0.name }
            } catch {
                updateAttachment(id) { $0.err = error.localizedDescription }
                Toasts.shared.show(String(localized: "Upload failed: \(a.name) — \(error.localizedDescription)"), error: true, seconds: 5)
            }
        }
    }

    // MARK: 导出（完整内容）

    /// 用服务器上的完整事件重建一遍再导出；取不到就导出页面上已有的内容并提示
    func exportMarkdown(_ c0: Agents.Conversation) {
        Task {
            var c = c0
            do {
                let evs = try await AgentsAPI.get("/agents/api/sessions/\(c0.s.id)/full")
                let full = Agents.Conversation(c0.s)
                for e in evs.array { full.apply(e) }
                full.info = c0.info
                c = full
            } catch {
                Toasts.shared.show(String(localized: "Couldn't load the full chat; exporting what's on screen."), error: true, seconds: 5)
            }
            saveMarkdown(c)
        }
    }

    private func saveMarkdown(_ c: Agents.Conversation) {
        var lines = ["# \(c.s.title.isEmpty ? "Spark Agents chat" : c.s.title)", "",
                     "- \(c.s.engine.title) · \(Agents.targetName(c.s.target)) · \(c.info.cwd ?? c.s.cwd)",
                     "- \(Date().formatted(date: .abbreviated, time: .shortened))", ""]
        for b in c.blocks {
            switch b.kind {
            case .user: lines += ["## User", "", Agents.cleanCmdTags(b.text), ""]
            case .text: lines += ["## Assistant", "", Agents.cleanCmdTags(b.text), ""]
            case .tools:
                for x in b.items { lines += ["```", "[\(x.name)] \(String(x.input.serialized().prefix(400)))", "```", ""] }
            default: break
            }
        }
        let base = (c.s.title.isEmpty ? "chat" : c.s.title).replacingOccurrences(of: #"[\\/:*?"<>|\s]+"#, with: "_", options: .regularExpression)
        #if os(macOS)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = String(base.prefix(60)) + ".md"
        if panel.runModal() == .OK, let url = panel.url {
            do { try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8); Toasts.shared.show("Saved \(url.lastPathComponent)") }
            catch { Toasts.shared.error(error) }
        }
        #else
        // iPhone：写到临时目录，交给系统分享面板（存到"文件"、AirDrop …）
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(String(base.prefix(60)) + ".md")
        do { try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8); AgentsExport.share(url) }
        catch { Toasts.shared.error(error) }
        #endif
    }

    // MARK: 审批的键盘规则（和网页一致）
    //
    // 回车永远不会批准（之前一个按着的回车 / 正在输入时按的回车可能落到刚出现的"允许"上）；
    // Esc 只在没有菜单、弹出列表或其他输入框处理它时，才拒绝待审批的请求，否则中断这一轮。

    /// 输入框里按 Esc（斜杠命令列表已经先处理过）：拒绝第一个待审批的请求；没有就中断运行中的这一轮
    func escapeInComposer() -> Bool {
        guard let c = conv else { return false }
        if let b = c.firstPending, let p = b.perm, b.resolved == nil, !p.isQuestion {
            resolvePerm(b, "deny")
            return true
        }
        if c.s.status == "running" { Task { await interrupt() }; return true }
        return false
    }
}

// MARK: - 调试（截图用）：-agentsSafetyDemo drop 只显示拖放遮罩；ask|perm 打开一个只在本机的演示对话（不连服务器、不发任何请求），
// 带一个待审批请求或多选提问，以及一个上传失败（可重试）和一个已上传的附件

extension AgentsStore {
    func safetyDemo(_ kind: String) {
        if kind == "drop" { AgentsDropState.shared.overArea = true; return }   // 只显示拖放遮罩
        let sid = "demo-safety"
        guard let sj = AgentsJSON.parse(#"{"id":"demo-safety","engine":"claude","target":"local","cwd":"~/demo","mode":"default","title":"Safety Demo","status":"running"}"#) else { return }
        let c = Agents.Conversation(Agents.Summary(sj))
        let ask = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"header":"Scope","question":"Which folders should I clean?","multiSelect":true,"options":[{"label":"build/","description":"Compiled output"},{"label":".cache/","description":"Tool caches"},{"label":"dist/","description":"Release archives"}]},{"question":"Keep a backup?","options":[{"label":"Yes"},{"label":"No"}]}]}}}"#
        let perm = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build/ .cache/","description":"Remove build output and caches"}}}"#
        let evs = [
            #"{"type":"spark_user","text":"Clean up the build folder and tell me what you removed."}"#,
            #"{"type":"assistant","spark_history":true,"message":{"id":"m1","content":[{"type":"text","text":"I'll check what's in the build folder first."}]}}"#,
            kind == "ask" ? ask : perm,
        ]
        for e in evs { if let j = AgentsJSON.parse(e) { c.apply(j) } }
        if kind == "ask", let b = c.firstPending {
            b.picks["Which folders should I clean?"] = ["build/", "dist/"]
            b.other["Which folders should I clean?"] = "and node_modules/"
        }
        convs[sid] = c
        current = sid
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("spark-safety-demo.txt")
        try? "demo".write(to: tmp, atomically: true, encoding: .utf8)
        var failed = Agents.Attachment(name: "screenshot.png", size: 182_000, target: "local")
        failed.err = "network error"
        failed.source = tmp
        var ok = Agents.Attachment(name: "notes.md", size: 2_400, target: "local")
        ok.path = "/tmp/spark-uploads/notes.md"
        attachmentsByKey[sid] = [failed, ok]
        inputs[sid] = "Also check the logs"
        c.version += 1
    }
}
