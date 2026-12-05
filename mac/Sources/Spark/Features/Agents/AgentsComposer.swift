import SwiftUI
import AppKit

// MARK: - 文本框：NSTextView（输入法组字时回车交给输入法；回车发送、Shift-回车换行；粘贴文件 / 图片）

enum AgentsKey { case send, up, down, tab, escape }

final class AgentsNSTextView: NSTextView {
    var onKey: ((AgentsKey) -> Bool)?
    var onFiles: (([URL]) -> Void)?
    var onImage: ((Data, String) -> Void)?

    override func keyDown(with e: NSEvent) {
        if hasMarkedText() { super.keyDown(with: e); return }
        let mods = e.modifierFlags.intersection([.shift, .option, .command, .control])
        switch e.keyCode {
        case 36, 76:
            if mods.isEmpty, onKey?(.send) == true { return }
        case 125: if mods.isEmpty, onKey?(.down) == true { return }
        case 126: if mods.isEmpty, onKey?(.up) == true { return }
        case 48: if mods.isEmpty, onKey?(.tab) == true { return }
        case 53: if onKey?(.escape) == true { return }
        default: break
        }
        super.keyDown(with: e)
    }

    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            onFiles?(urls); return
        }
        if pb.string(forType: .string) == nil {
            if let png = pb.data(forType: .png) { onImage?(png, "png"); return }
            if let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                onImage?(png, "png"); return
            }
        }
        pasteAsPlainText(sender)
    }

    // 拖进来的文件 / 图片交给 AgentsDrop（和整个窗口的拖放同一套处理和遮罩），文字照常插入
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        AgentsDrop.carriesFiles(sender.draggingPasteboard) ? AgentsDrop.enter() : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        AgentsDrop.carriesFiles(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        AgentsDrop.exit()
        super.draggingExited(sender)
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        AgentsDrop.exit()
        super.draggingEnded(sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        AgentsDrop.carriesFiles(sender.draggingPasteboard) ? true : super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard AgentsDrop.carriesFiles(sender.draggingPasteboard) else { return super.performDragOperation(sender) }
        AgentsDrop.exit()
        return AgentsDrop.accept(sender.draggingPasteboard)
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, AgentsDrop.carriesFiles(sender.draggingPasteboard) { return }
        super.concludeDragOperation(sender)
    }
}

struct AgentsTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var composing: Bool
    var focusToken: Int
    var onKey: (AgentsKey) -> Bool
    var onFiles: ([URL]) -> Void
    var onImage: (Data, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tv = AgentsNSTextView()
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: NSFont.systemFontSize + 2)
        tv.textColor = .labelColor
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.delegate = context.coordinator
        tv.string = text
        let sv = NSScrollView()
        sv.documentView = tv
        sv.drawsBackground = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        context.coordinator.tv = tv
        context.coordinator.bind()
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.bind()
        guard let tv = c.tv else { return }
        // 输入法正在组字（拼音还没上屏）时不能整体覆盖文本，否则组字内容会被冲掉 —— 中文"丢字"就是这么来的
        if tv.string != text && !tv.hasMarkedText() {
            tv.string = text
            c.measure()
        }
        if c.focusToken != focusToken {
            c.focusToken = focusToken
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentsTextView
        weak var tv: AgentsNSTextView?
        var focusToken = -1

        init(_ p: AgentsTextView) { parent = p }

        func bind() {
            tv?.onKey = { [weak self] k in self?.parent.onKey(k) ?? false }
            tv?.onFiles = { [weak self] u in self?.parent.onFiles(u) }
            tv?.onImage = { [weak self] d, e in self?.parent.onImage(d, e) }
        }

        func textDidChange(_ n: Notification) {
            guard let tv else { return }
            // 组字中的拼音不写回 store（它不是正文）；上屏时会再触发一次 textDidChange
            let marked = tv.hasMarkedText()
            if parent.composing != marked { parent.composing = marked }
            if marked { measure(); return }
            if parent.text != tv.string { parent.text = tv.string }
            measure()
        }

        func measure() {
            guard let tv, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let h = max(lm.usedRect(for: tc).height, tv.font.map { lm.defaultLineHeight(for: $0) } ?? 17)
            if abs(parent.height - h) > 0.5 {
                DispatchQueue.main.async { self.parent.height = h }
            }
        }
    }
}

// MARK: - 输入栏（浮在对话上方的功能层：玻璃）

struct AgentsComposer: View {
    @State private var store = AgentsStore.shared
    @State private var height: CGFloat = 18
    @State private var composing = false
    @State private var cmdSel = 0
    @State private var cmdDismissed: String?
    @State private var confirmMode: Agents.Mode?
    @State private var dropping = false

    var body: some View {
        let _ = store.conv?.version
        let cmds = commandItems
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                if !cmds.isEmpty {
                    AgentsCommandPopup(items: cmds, selected: min(cmdSel, cmds.count - 1)) { i in pick(cmds, i, run: true) }
                }
                box
            }
        }
        .confirmationDialog("This mode lets the agent run any command without asking. Continue?",
                            isPresented: Binding(get: { confirmMode != nil }, set: { if !$0 { confirmMode = nil } }),
                            presenting: confirmMode) { m in
            Button("Use \(m.title)", role: .destructive) { store.setMode(m.id) }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: store.input) { cmdSel = 0 }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.attachments.isEmpty { attachmentsRow }
            ZStack(alignment: .topLeading) {
                if store.input.isEmpty && !composing {
                    Text(placeholder)
                        .font(.system(size: NSFont.systemFontSize + 2))
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
                AgentsTextView(text: Binding(get: { store.input }, set: { store.input = $0 }),
                               height: $height,
                               composing: $composing,
                               focusToken: store.focusToken,
                               onKey: key,
                               onFiles: { store.addFiles($0) },
                               onImage: { store.addImageData($0, ext: $1) })
                    .frame(height: min(max(height, 40), 240))
            }
            .padding(.horizontal, 6)
            // 和网页同一排：权限模式、模型（含推理强度） …… 附件、上下文、发送
            HStack(spacing: 6) {
                modeMenu
                modelMenu
                Spacer(minLength: 8)
                contextRing
                plusMenu
                sendButton
                    .padding(.leading, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.outer))
    }

    private var placeholder: String {
        store.conv?.s.status == "running" ? String(localized: "Send a follow-up — it's queued for the agent…") : store.curEngine == .antigravity ? String(localized: "Ask anything, @ to mention, / for actions") : store.curEngine == .codex ? String(localized: "Ask Codex anything") : String(localized: "Ask anything, or describe a task…")
    }

    // MARK: 发送 / 停止（唯一的着色主操作）

    private var sendButton: some View {
        let empty = store.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.attachments.isEmpty
        let stop = store.isRunning && empty
        return Button {
            if stop { Task { await store.interrupt() } } else { Task { await store.send() } }
        } label: {
            // 34pt 实心圆（网页 .send）
            Image(systemName: stop ? "stop.fill" : "arrow.up")
                .font(.system(size: stop ? 12 : 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Circle().fill(stop ? Color.primary : Color.accentColor).opacity(empty && !stop ? 0.45 : 1))
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .disabled(empty && !stop)
        .help(stop ? "Stop (Esc)" : "Send (Return) · Shift-Return for a new line")
        .accessibilityLabel(stop ? "Stop" : "Send")
    }

    // MARK: 模式 / 模型 / 推理强度（系统菜单）

    private var plusMenu: some View {
        Menu {
            Button("Attach Files…") { store.importImages = false; store.showFileImporter = true }
            Button("Add Image…") { store.importImages = true; store.showFileImporter = true }
            Divider()
            Button("Choose Folder…") { store.pickingFolder = true }
                .disabled(store.conv != nil)
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.accessoryBar)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Attach files, add an image or choose a folder")
        .accessibilityLabel("Add")
    }

    /// 权限模式（锁图标；危险模式橙色并先确认）
    private var modeMenu: some View {
        let cur = store.curModeInfo
        let modes = store.curModes
        return Menu {
            Picker("Permissions", selection: Binding(get: { cur.id }, set: { id in
                let m = Agents.mode(store.curEngine, id, in: modes)
                if m.danger { confirmMode = m } else { store.setMode(id) }
            })) {
                ForEach(modes) { m in
                    AgentsMenuRow(title: m.title, subtitle: m.detail, symbol: m.symbol).tag(m.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(cur.title, systemImage: cur.danger ? "lock.open" : "lock")
                .foregroundStyle(cur.danger ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .agentsBarMenu()
        .help("Permissions: \(cur.detail)")
    }

    /// 模型 · 推理强度（"Opus · Medium"、"Gemini 4 Neon · High"），推理强度在子菜单里
    private var modelMenu: some View {
        let list = store.curModels
        let cur = store.curModelInfo
        let name = cur?.name ?? (store.curModel.isEmpty ? String(localized: "Default Model") : store.curModel)
        let efforts = store.curEfforts
        let effort = store.curEffort
        return Menu {
            if list.isEmpty {
                Button("Default Model") { store.setModel("") }
            } else {
                Picker("Model", selection: Binding(get: { cur?.id ?? store.curModel }, set: { store.setModel($0) })) {
                    ForEach(list) { m in
                        let sub = [m.detail, m.resolved != nil && m.resolved != m.name ? m.resolved : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                        AgentsMenuRow(title: m.name, subtitle: sub).tag(m.id)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            if !efforts.isEmpty {
                Divider()
                Menu("Effort") {
                    Picker("Effort", selection: Binding(get: { effort }, set: { store.setEffort($0) })) {
                        if store.curEngine != .antigravity {
                            AgentsMenuRow(title: "Default", subtitle: Agents.effortDetail("")).tag("")
                        }
                        ForEach(efforts, id: \.self) { e in
                            AgentsMenuRow(title: store.effortTitle(e), subtitle: Agents.effortDetail(e)).tag(e)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            Divider()
            Button("Refresh Models") { Task { await store.loadModels(store.curTarget, store.curEngine, force: true) } }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cpu").foregroundStyle(.secondary)
                Text(name).foregroundStyle(.primary.opacity(0.85))
                if !effort.isEmpty && !name.localizedCaseInsensitiveContains(store.effortTitle(effort)) {
                    Text(store.effortTitle(effort)).foregroundStyle(.secondary)
                }
            }
        }
        .agentsBarMenu()
        .help("Model and reasoning effort")
        .task(id: "\(store.curTarget)|\(store.curEngine.rawValue)") { await store.loadModels(store.curTarget, store.curEngine) }
    }

    /// 上下文占用的小圆环
    @ViewBuilder private var contextRing: some View {
        if let c = store.conv, let ctx = c.contextUse, ctx.max > 0 {
            let f = ctx.used / ctx.max
            AgentsRing(fraction: f, tint: f > 0.8 ? .orange : .secondary, size: 15, line: 2.2)
                .padding(.horizontal, 5)
                .help("Context: \(AgentsFmt.n(ctx.used)) of \(AgentsFmt.n(ctx.max)) tokens (\(Int((f * 100).rounded()))%)")
                .accessibilityLabel("Context \(Int((f * 100).rounded())) percent used")
        }
    }

    // MARK: 附件

    private var attachmentsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.attachments) { a in
                    HStack(spacing: 6) {
                        if let img = a.thumb {
                            Image(nsImage: img).resizable().scaledToFill().frame(width: 22, height: 22).clipShape(.rect(cornerRadius: 4))
                        } else {
                            Image(systemName: "doc").foregroundStyle(.secondary)
                        }
                        Text(a.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                        if a.err != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(a.err ?? "")
                            if a.source != nil {
                                Button("Retry") { store.retryUpload(a.id) }
                                    .buttonStyle(.borderless)
                                    .font(.caption.weight(.semibold))
                                    .help("Upload \(a.name) again")
                            }
                        } else if a.path == nil {
                            ProgressView().controlSize(.mini)
                        } else {
                            Text(AgentsFmt.size(a.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Button { store.unattach(a.id) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                            .help("Remove")
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(a.err != nil ? AnyShapeStyle(Color.red.opacity(0.12)) : AnyShapeStyle(.fill.tertiary), in: .capsule)
                    .help(a.err.map { String(localized: "Upload failed: \($0)") } ?? a.path ?? a.name)
                }
            }
        }
    }

    // MARK: 斜杠命令

    private var commandItems: [Agents.SlashCommand] {
        let v = store.input
        guard v.hasPrefix("/"), v != cmdDismissed, v.range(of: #"^/[\w:.-]*$"#, options: .regularExpression) != nil else { return [] }
        return store.commandList(String(v.dropFirst()))
    }

    private func pick(_ items: [Agents.SlashCommand], _ i: Int, run: Bool) {
        guard items.indices.contains(i) else { return }
        let x = items[i]
        store.input = "/" + x.name + (x.arg.isEmpty ? "" : " ")
        store.focusToken += 1
        if run && x.arg.isEmpty { Task { await store.send() } }
    }

    private func key(_ k: AgentsKey) -> Bool {
        let items = commandItems
        if !items.isEmpty {
            switch k {
            case .up: cmdSel = (cmdSel - 1 + items.count) % items.count; return true
            case .down: cmdSel = (cmdSel + 1) % items.count; return true
            case .tab: pick(items, min(cmdSel, items.count - 1), run: false); return true
            case .send: pick(items, min(cmdSel, items.count - 1), run: true); return true
            case .escape: cmdDismissed = store.input; return true
            }
        }
        switch k {
        case .send:
            Task { await store.send() }
            return true
        case .escape:
            return store.escapeInComposer()
        default:
            return false
        }
    }
}

extension View {
    /// 输入栏底部的小菜单按钮（无边框，像 Xcode 编码助手的选项）
    func agentsBarMenu() -> some View {
        self
            // 和网页一样：图标 + 文字 + 小箭头，没有底框；字号 14（网页这一排是 15px）
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.visible)
            .controlSize(.large)
            .font(.system(size: 14))
            .padding(.horizontal, 6)
            .fixedSize()
    }
}

struct AgentsCommandPopup: View {
    let items: [Agents.SlashCommand]
    let selected: Int
    let onPick: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, x in
                        Button { onPick(i) } label: {
                            HStack(spacing: 8) {
                                Text("/" + x.name).font(.callout.weight(.medium).monospaced())
                                if !x.arg.isEmpty { Text(x.arg).font(.caption.monospaced()).foregroundStyle(.secondary) }
                                Text(x.detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(x.tag).font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(i == selected ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Radius.inner))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selected) { proxy.scrollTo(selected, anchor: nil) }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.pop))
    }
}

/// 菜单项：标题 + 说明（macOS 菜单把第二段文字显示为副标题）
struct AgentsMenuRow: View {
    let title: String
    var subtitle = ""
    var symbol: String?
    var body: some View {
        if let symbol {
            Label {
                Text(title)
                if !subtitle.isEmpty { Text(subtitle) }
            } icon: { Image(systemName: symbol) }
        } else {
            Text(title)
            if !subtitle.isEmpty { Text(subtitle) }
        }
    }
}
