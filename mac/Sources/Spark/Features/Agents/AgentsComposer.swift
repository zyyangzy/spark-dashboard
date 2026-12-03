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
}

struct AgentsTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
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
        tv.font = .systemFont(ofSize: NSFont.systemFontSize + 1)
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
        if tv.string != text {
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
    @State private var cmdSel = 0
    @State private var cmdDismissed: String?
    @State private var confirmMode: Agents.Mode?
    @State private var dropping = false

    var body: some View {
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
                if store.input.isEmpty {
                    Text(placeholder)
                        .font(.system(size: NSFont.systemFontSize + 1))
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                }
                AgentsTextView(text: Binding(get: { store.input }, set: { store.input = $0 }),
                               height: $height,
                               focusToken: store.focusToken,
                               onKey: key,
                               onFiles: { store.addFiles($0) },
                               onImage: { store.addImageData($0, ext: $1) })
                    .frame(height: min(max(height, 18), 220))
            }
            .padding(.horizontal, 4)
            HStack(spacing: 2) {
                modeMenu
                modelMenu
                if !store.curEfforts.isEmpty { effortMenu }
                Spacer(minLength: 8)
                Button { store.showFileImporter = true } label: {
                    Image(systemName: "paperclip").font(.body)
                        .frame(width: 26, height: 26)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .help("Attach files (or drag and drop, or paste)")
                sendButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 9)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private var placeholder: String {
        store.conv?.s.status == "running" ? String(localized: "Send a follow-up — it's queued for the agent…") : String(localized: "Ask anything, or describe a task…")
    }

    // MARK: 发送 / 停止（唯一的着色主操作）

    private var sendButton: some View {
        let empty = store.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.attachments.isEmpty
        let stop = store.isRunning && empty
        return Button {
            if stop { Task { await store.interrupt() } } else { Task { await store.send() } }
        } label: {
            Image(systemName: stop ? "stop.fill" : "arrow.up")
                .font(.system(size: stop ? 11 : 13, weight: .bold))
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .tint(stop ? Color.primary : Color.accentColor)
        .disabled(empty && !stop)
        .help(stop ? "Stop (Esc)" : "Send (Return) · Shift-Return for a new line")
        .accessibilityLabel(stop ? "Stop" : "Send")
    }

    // MARK: 模式 / 模型 / 推理强度（系统菜单）

    private var modeMenu: some View {
        let eng = store.curEngine
        let cur = Agents.mode(eng, store.curMode)
        return Menu {
            Picker("Mode", selection: Binding(get: { cur.id }, set: { id in
                let m = Agents.mode(eng, id)
                if m.danger { confirmMode = m } else { store.setMode(id) }
            })) {
                ForEach(Agents.modes(eng)) { m in
                    AgentsMenuRow(title: m.title, subtitle: m.detail, symbol: m.symbol).tag(m.id)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(cur.title, systemImage: cur.symbol)
                .foregroundStyle(cur.danger ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .agentsBarMenu()
        .help("Mode")
    }

    private var modelMenu: some View {
        let list = store.curModels
        let cur = store.curModelInfo
        let name = cur?.name ?? (store.curModel.isEmpty ? String(localized: "Default Model") : store.curModel)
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
            Divider()
            Button("Refresh Models") { Task { await store.loadModels(store.curTarget, store.curEngine, force: true) } }
        } label: {
            Label(name, systemImage: "cpu").foregroundStyle(.secondary)
        }
        .agentsBarMenu()
        .help("Model")
        .task(id: "\(store.curTarget)|\(store.curEngine.rawValue)") { await store.loadModels(store.curTarget, store.curEngine) }
    }

    private var effortMenu: some View {
        let cur = store.curEffort
        return Menu {
            Picker("Reasoning", selection: Binding(get: { cur }, set: { store.setEffort($0) })) {
                AgentsMenuRow(title: "Default", subtitle: Agents.effortDetail("")).tag("")
                ForEach(store.curEfforts, id: \.self) { e in
                    AgentsMenuRow(title: Agents.effortTitle(e), subtitle: Agents.effortDetail(e)).tag(e)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(cur.isEmpty ? String(localized: "Reasoning") : Agents.effortTitle(cur), systemImage: "brain")
                .foregroundStyle(.secondary)
        }
        .agentsBarMenu()
        .help("Reasoning effort")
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
                    .background(.fill.tertiary, in: .rect(cornerRadius: 8))
                    .help(a.path ?? a.name)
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
            if store.conv?.s.status == "running" { Task { await store.interrupt() }; return true }
            return false
        default:
            return false
        }
    }
}

extension View {
    /// 输入栏底部的小菜单按钮（无边框，像 Xcode 编码助手的选项）
    func agentsBarMenu() -> some View {
        self
            .menuStyle(.button)
            .buttonStyle(.accessoryBar)
            .menuIndicator(.visible)
            .controlSize(.small)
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
                            .background(i == selected ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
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
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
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
