import SwiftUI

// MARK: - 表单外壳：标题 + Form(.grouped) + 底部 取消 / 一个着色确认按钮

struct ModelsSheetFrame<Content: View, Leading: View>: View {
    let title: String
    var subtitle: String? = nil
    let confirm: String
    var confirmDisabled = false
    var busy = false
    /// 部署已经开始（表单只是在跟进进度）时叫 Close
    var cancelTitle = "Cancel"
    var width: CGFloat = 520
    var height: CGFloat = 640
    let onConfirm: () -> Void
    @ViewBuilder var leading: Leading
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                Text(title).font(.headline)
                if let subtitle {
                    Text(subtitle).font(.callout.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
            .padding(.top, 18)
            .padding(.horizontal, 20)
            Form { content }
                .formStyle(.grouped)
                .scrollBounceBehavior(.basedOnSize)
            HStack(spacing: 8) {
                leading
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(cancelTitle, role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirm, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(confirmDisabled || busy)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
            .padding(.top, 4)
        }
        .macFrame(width: width)
        .macFrame(minHeight: 300, idealHeight: height, maxHeight: 760)
    }
}

extension ModelsSheetFrame where Leading == EmptyView {
    init(title: String, subtitle: String? = nil, confirm: String, confirmDisabled: Bool = false, busy: Bool = false,
         width: CGFloat = 520, height: CGFloat = 640, onConfirm: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.confirm = confirm
        self.confirmDisabled = confirmDisabled
        self.busy = busy
        self.width = width
        self.height = height
        self.onConfirm = onConfirm
        self.leading = EmptyView()
        self.content = content()
    }
}

/// 等宽输入框（标签保持系统字体）
struct ModelsMonoField: View {
    let title: String
    @Binding var text: String
    var prompt: String? = nil
    var vertical = false
    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, prompt: prompt.map { Text($0) }, axis: vertical ? .vertical : .horizontal)
                .labelsHidden()
                .font(.callout.monospaced())
                .multilineTextAlignment(vertical ? .leading : .trailing)
                .lineLimit(vertical ? 2...6 : 1...1)
        }
    }
}

/// 表单里的消息行（错误红色、提示灰色）
struct ModelsFormMessage: View {
    let text: String
    var isError = false
    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(isError ? .red : .secondary)
        }
        .font(.callout)
        .foregroundStyle(isError ? .primary : .secondary)
    }
}

// MARK: - 下载 Ollama 模型

struct ModelsOllamaDownloadSheet: View {
    @Bindable var store: ModelsStore
    let initial: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var tags: [ModelsOllamaTag] = []
    @State private var tag = ""
    @State private var loadingTags = false
    @State private var tagsError: String?

    private var base: String { name.split(separator: ":").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "" }
    private var target: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if n.contains(":") || tags.isEmpty { return n }
        return tag.isEmpty ? n : tag
    }
    private var installed: Bool { store.installedOllama.contains(target) || store.installedOllama.contains(target + ":latest") }
    private var selected: ModelsOllamaTag? { tags.first { $0.tag == tag } }

    var body: some View {
        ModelsSheetFrame(title: "Download Ollama Model", confirm: "Download", confirmDisabled: target.isEmpty || installed, height: 500,
                         onConfirm: download) {
            if store.hasServers {
                Button("Deploy on Server…") {
                    store.sheet = .remoteDeploy(engine: "ollama", model: target)
                }
                .disabled(target.isEmpty)
            }
        } content: {
            Section {
                ModelsMonoField(title: "Model", text: $name, prompt: "qwen3 or qwen3:8b")
                if !tags.isEmpty && !name.contains(":") {
                    Picker("Version", selection: $tag) {
                        ForEach(tags) { t in
                            Text(t.tag + (store.installedOllama.contains(t.tag) ? " ✓" : "")).tag(t.tag)
                        }
                    }
                } else if loadingTags {
                    LabeledContent("Version") { ProgressView().controlSize(.small) }
                }
            } footer: {
                if let tagsError { ModelsFormMessage(text: tagsError, isError: true) }
            }
            if let t = selected, !name.contains(":") {
                Section("Details") {
                    LabeledContent("Size", value: t.size ?? "–")
                    LabeledContent("Context", value: t.ctx ?? "–")
                    LabeledContent("Input", value: t.inputs ?? "–")
                }
            }
            if installed {
                Section { ModelsFormMessage(text: "\(target) is already installed.") }
            } else {
                Section {
                    ModelsFormMessage(text: "The download runs on the Spark in the background and can be paused and resumed from Downloads.")
                }
            }
        }
        .onAppear { name = initial }
        .task(id: base) {
            guard !base.isEmpty else { tags = []; return }
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
            loadingTags = true
            defer { loadingTags = false }
            do {
                let t: [ModelsOllamaTag] = try await ModelsNet.get("/api/ollama/tags?name=\(ModelsNet.q(base))")
                tags = t
                tagsError = nil
                if !t.contains(where: { $0.tag == tag }) {
                    tag = t.first(where: { !store.installedOllama.contains($0.tag) })?.tag ?? t.first?.tag ?? ""
                }
            } catch {
                tags = []
                tagsError = error.localizedDescription
            }
        }
    }

    private func download() {
        store.ollamaPull(target)
        dismiss()
    }
}

// MARK: - 下载 Hugging Face 模型

struct ModelsHFDownloadSheet: View {
    @Bindable var store: ModelsStore
    let initial: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var repo = ""

    private var trimmed: String { repo.trimmingCharacters(in: .whitespaces) }
    private var info: ModelsHFResult? { (store.hfResults + store.tfResults).first { $0.id == trimmed } }
    private var valid: Bool { trimmed.range(of: #"^[\w.-]+/[\w.-]+$"#, options: .regularExpression) != nil }
    private var have: Bool { store.hfLocalIDs.contains(trimmed) }

    var body: some View {
        ModelsSheetFrame(title: "Download from Hugging Face", confirm: "Download", confirmDisabled: !valid || have, height: 520, onConfirm: {
            store.hfDownload(trimmed)
            dismiss()
        }) {
            if store.hasServers && store.engine == .vllm {
                Button("Deploy on Server…") { store.sheet = .remoteDeploy(engine: "vllm", model: trimmed) }
                    .disabled(!valid)
            }
        } content: {
            Section {
                ModelsMonoField(title: "Repository", text: $repo, prompt: "Qwen/Qwen3-8B")
            } footer: {
                if have { ModelsFormMessage(text: "Already downloaded.") }
            }
            if let i = info {
                Section("Details") {
                    LabeledContent("Parameters", value: ModelsFmt.params(i.params))
                    if let d = i.dtypes, !d.isEmpty { LabeledContent("Precision", value: d.joined(separator: ", ")) }
                    if let t = i.task { LabeledContent("Task", value: t) }
                    if let l = i.library { LabeledContent("Library", value: l) }
                    LabeledContent("Downloads", value: ModelsFmt.compact(i.downloads))
                    LabeledContent("Updated", value: ModelsFmt.date(i.updated))
                }
            }
            Section {
                LabeledContent("Access Token") {
                    HStack {
                        Text(store.hfTokenSet == true ? "Set" : "Not Set").foregroundStyle(.secondary)
                        Button(store.hfTokenSet == true ? "Change…" : "Add…") { store.sheet = .hfToken }
                    }
                }
            } footer: {
                if info?.gated == true {
                    ModelsFormMessage(text: "This model is gated: add a Hugging Face token and accept the license on its model page first.", isError: store.hfTokenSet != true)
                } else {
                    ModelsFormMessage(text: "Files are downloaded to Spark's Hugging Face cache. A token is only needed for gated models.")
                }
            }
            if valid {
                Section {
                    Button("Open on Hugging Face") { if let u = ModelsLinks.huggingFace(trimmed) { openURL(u) } }
                        .buttonStyle(.link)
                }
            }
        }
        .onAppear { repo = initial }
    }
}

// MARK: - Hugging Face 令牌

struct ModelsTokenSheet: View {
    @Bindable var store: ModelsStore
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var busy = false

    var body: some View {
        ModelsSheetFrame(title: "Hugging Face Token", confirm: "Save", confirmDisabled: token.trimmingCharacters(in: .whitespaces).isEmpty,
                         busy: busy, width: 460, height: 380, onConfirm: { save(token) }) {
            if store.hfTokenSet == true {
                Button("Clear Token", role: .destructive) { save("") }
            }
        } content: {
            Section {
                SecureField("Token", text: $token, prompt: Text("hf_…"))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Needed only for gated models (Llama, Gemma…). Accept the model's license on its page first. The token is stored only on the Spark.")
                        .foregroundStyle(.secondary)
                    Link("Create a Token on huggingface.co", destination: ModelsLinks.hfTokens)
                }
                .font(.callout)
            }
            Section {
                LabeledContent("Current Token", value: store.hfTokenSet == true ? "Set" : "Not Set")
            }
        }
    }

    private func save(_ value: String) {
        busy = true
        Task {
            do {
                try await ModelsNet.post("/api/hf/token", ["token": value.trimmingCharacters(in: .whitespaces)])
                Toasts.shared.show(value.isEmpty ? "Token cleared" : "Token saved")
                store.hfTokenSet = !value.trimmingCharacters(in: .whitespaces).isEmpty
                await store.loadVLLM()
                dismiss()
            } catch {
                Toasts.shared.error(error)
            }
            busy = false
        }
    }
}
