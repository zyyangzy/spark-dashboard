import SwiftUI

// MARK: - vLLM 部署配方编辑器（本机部署 / 只改配方 / 按配方重启）
// 配方 = 内存预算 + 上下文长度 + 并发数 + 参数原文 + 环境变量。功能 / 性能里的开关直接读写参数原文（VLLMArgs），
// 「高级」里的参数原文改了，开关也跟着变。聊天模型始终保留工具调用参数（Open WebUI、opencode 需要）。

enum ModelsRecipeMode: Equatable {
    case deploy                               // 部署（可选模型）
    case recipe                               // 查看 / 保存配方
    case restart(id: String, name: String)    // 按配方重建这个部署（保留端口和模型名）
}

/// 表单绑定的已有部署：应用后按配方重建它（不是新建）
struct ModelsReplaceTarget: Equatable { let id: String; let name: String }

struct ModelsVLLMDeploySheet: View {
    @Bindable var store: ModelsStore
    let initial: String
    let mode: ModelsRecipeMode
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""
    @State private var view: ModelsRecipeView?
    @State private var loadError: String?
    @State private var loading = false
    @State private var gpuMem = 0.4
    @State private var maxLen = ""
    @State private var seqs = ""
    @State private var args = ""
    @State private var env = ""
    @State private var advanced = false
    @State private var busy = false
    @State private var error: String?
    @State private var confirmRestart = false
    @State private var replace: ModelsReplaceTarget?
    @State private var image = ""                 // 配方指定的镜像；空 = 自动
    @State private var imageSeq = 0               // 换镜像时的请求序号：迟到的旧回答丢掉
    @State private var follow: Follow?            // 部署已开始：表单里跟进进度
    @FocusState private var argsFocused: Bool
    @FocusState private var imageFocused: Bool

    struct Follow {
        let name: String
        let port: Int?
        let replaced: Bool
        var deploy: ModelsDeploy?
        var done: String?            // 结束时的一句话（就绪 / 已取消）
        var finished = false
    }

    private var candidates: [ModelsHFLocal] { store.vllmLocal.filter(\.isComplete) }
    private var schema: ModelsRecipeView.Schema? { view?.schema }
    private var chat: Bool { view?.isChat == true }
    private var opts: VLLMArgs.Options { VLLMArgs.parse(args) }
    private var totalGB: Double { view?.plan?.totalGb ?? store.memTotal / 1_073_741_824 }
    private var isCustom: Bool { view?.saved != nil }

    private var title: String {
        mode == .deploy && replace == nil ? "Deploy with vLLM" : "Deployment Recipe"
    }
    private var confirmTitle: String {
        if mode == .recipe { return "Save Recipe" }
        return replace != nil ? "Apply & Restart" : "Deploy"
    }
    /// 部署进行中（表单在跟进）：不能再点部署
    private var following: Bool { follow.map { !$0.finished } ?? false }

    var body: some View {
        ScrollViewReader { proxy in
            frame
                .onChange(of: view?.model) {
                    // 读到配方后回到顶部（表单内容从加载中的几行变长时，滚动位置会停在中间）
                    Task { @MainActor in
                        proxy.scrollTo("recipe-top", anchor: .top)
                        if UserDefaults.standard.bool(forKey: "modelsSheetBottom") {   // 截图 / 调试
                            advanced = true
                            try? await Task.sleep(for: .milliseconds(300))
                            proxy.scrollTo("recipe-bottom", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: follow?.name) {
                    // 部署开始：进度在表单最上面
                    Task { @MainActor in proxy.scrollTo("recipe-follow", anchor: .top) }
                }
        }
    }

    private var frame: some View {
        ModelsSheetFrame(title: title, subtitle: mode == .deploy && replace == nil ? nil : model, confirm: confirmTitle,
                         confirmDisabled: model.isEmpty || view == nil || loading || following,
                         busy: busy, cancelTitle: follow != nil ? "Close" : "Cancel", width: 580, height: 760, onConfirm: confirm) {
            if mode != .recipe {
                Button("Save Recipe") { save(close: false) }
                    .disabled(view == nil || loading || busy || following)
                    .help("Save these settings as this model's recipe without deploying")
            }
        } content: {
            if let follow { followSection(follow) }
            headerSection
            if let v = view {
                messagesSection(v)
                engineSection(v)
                if chat && hasFeatures { featuresSection }
                performanceSection(v)
                advancedSection(v)
            }
            if let error {
                Section { ModelsFormMessage(text: error, isError: true) }
            }
        }
        .onAppear {
            model = initial.isEmpty ? (candidates.first?.id ?? "") : initial
        }
        .task(id: model) { await load() }
        .task(id: follow?.name) { await followDeploy() }
        .onChange(of: argsFocused) { _, focused in if !focused { textChanged(final: true) } }
        .onChange(of: imageFocused) { _, focused in if !focused { imageChanged() } }
        .alert(restartQuestion, isPresented: $confirmRestart) {
            Button("Apply & Restart") { deploy() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The model is unloaded and loaded again, which takes a few minutes. Its port and model name stay the same.")
        }
    }

    private var restartQuestion: String {
        "Recreate \(replace?.name ?? model) from This Recipe?"
    }

    // MARK: 模型 + 配方状态

    @ViewBuilder private var headerSection: some View {
        Section {
            if mode == .deploy {
                Picker("Model", selection: $model) {
                    if model.isEmpty { Text("Choose a Model").tag("") }
                    ForEach(candidates) { m in Text(m.id).tag(m.id) }
                    if !model.isEmpty && !candidates.contains(where: { $0.id == model }) { Text(model).tag(model) }
                }
            }
            LabeledContent("Recipe") {
                HStack(spacing: 8) {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if view != nil {
                        if isCustom {
                            Button("Reset to Recommended") { reset() }
                                .controlSize(.small)
                                .disabled(busy)
                                .help("Delete the saved recipe and go back to the recommended settings")
                        }
                        Badge(text: isCustom ? "Customized" : "Recommended", tint: isCustom ? .accentColor : .green)
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if mode == .deploy && candidates.isEmpty {
                    ModelsFormMessage(text: "No downloaded model yet — download one from Hugging Face first.")
                }
                if loading {
                    Text("Loading the recommended settings…")
                } else if let loadError {
                    Text(loadError).foregroundStyle(.red)
                } else if let src = view?.source {
                    Text(sourceLine(src))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .id("recipe-top")
    }

    // MARK: 部署进度（部署开始后表单里跟着显示，直到就绪或失败）

    @ViewBuilder private func followSection(_ f: Follow) -> some View {
        Section {
            if let d = f.deploy, d.step == "failed" {
                if let e = d.error { ModelsDeployErrorBox(error: e) } else { ModelsFormMessage(text: "Failed", isError: true) }
            } else if let done = f.done {
                Label(done, systemImage: f.deploy?.step == "cancelled" ? "xmark.circle" : "checkmark.circle.fill")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let d = f.deploy {
                ModelsDeployDetail(deploy: d, showStep: true)
                Text("You can close this window — the deployment card shows the same progress.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Starting…").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(f.replaced ? "Recreating" : "Deploying")
        }
        .id("recipe-follow")
    }

    // MARK: 配方说明：自动补上的工具调用、部署时会做的调整、需要你决定的提醒（比如模型自带代码）

    @ViewBuilder private func messagesSection(_ v: ModelsRecipeView) -> some View {
        let warns = (v.notes ?? []).filter { $0.hasPrefix("warn:") }.map { String($0.dropFirst(5)) }
        let adapt = v.adapt ?? []
        if !(v.fixes ?? []).isEmpty || !adapt.isEmpty || !warns.isEmpty {
            Section {
                if let fixes = v.fixes, !fixes.isEmpty {
                    ModelsFormMessage(text: "Tool calling was added automatically: " + fixes.joined(separator: ", "))
                }
                if !adapt.isEmpty {
                    ModelsFormMessage(text: "Adjusted for this GPU / image at deploy time: " + adapt.map(ModelsDeployText.fix).joined(separator: ", "))
                }
                ForEach(warns, id: \.self) { ModelsFormMessage(text: $0, isError: true) }
            }
        }
    }

    // MARK: 引擎：镜像（留空 = 自动挑选）

    @ViewBuilder private func engineSection(_ v: ModelsRecipeView) -> some View {
        let im = v.image
        let cur = v.effective?.image ?? ""
        let why = cur.isEmpty ? ModelsDeployText.imageWhy(im?.why) : ModelsDeployText.imageWhy("recipe")
        let line = (cur.isEmpty ? "Automatic: " : "") + ModelsDeployText.shortImage(im?.image ?? cur) + " — " + why
            + (im?.vllm.map { " · vLLM \($0)" } ?? "") + (im?.local == false ? " · not downloaded yet — downloaded when you deploy" : "")
        Section("Engine") {
            LabeledContent {
                HStack(spacing: 6) {
                    TextField("vLLM Image", text: $image, prompt: Text("Automatic"))
                        .labelsHidden()
                        .font(.callout.monospaced())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 210)
                        .focused($imageFocused)
                        .onSubmit { imageChanged() }
                    Menu {
                        Button("Automatic") { image = ""; imageChanged() }
                        let refs = v.images ?? []
                        if !refs.isEmpty {
                            Divider()
                            ForEach(refs, id: \.self) { r in Button(r) { image = r; imageChanged() } }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down").accessibilityLabel("Local Images")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Choose a local vLLM image")
                }
            } label: {
                Text("vLLM Image")
                Text(line)
            }
            .help("Leave empty to choose automatically: a local image whose model registry supports this model, else the image named by the official vLLM recipe or README, else vllm/vllm-openai:latest. Any image with vLLM works.\n" + (im?.image ?? ""))
        }
    }

    // MARK: 功能

    private var showThinking: Bool {
        chat && schema?.thinking != nil && (opts.reasoningParser != nil || schema?.reasoning?.recommended != nil)
    }
    private var hasFeatures: Bool {
        guard let sc = schema else { return false }
        return sc.tools != nil || showThinking || sc.reasoning != nil || sc.multimodal != nil || sc.speculative != nil
    }

    @ViewBuilder private var featuresSection: some View {
        let o = opts
        Section("Capabilities") {
            if let t = schema?.tools {
                LabeledContent {
                    HStack(spacing: 10) {
                        Picker("Tool Call Parser", selection: patchBinding(o.toolParser ?? t.recommended ?? "hermes") { .init(toolParser: $0, tools: true) }) {
                            ForEach(withCurrent(t.parsers ?? [], o.toolParser, first: true), id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Toggle("Tool Calling", isOn: .constant(true))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .disabled(true)
                    }
                } label: {
                    Text("Tool Calling")
                    Text("Always on · Open WebUI, opencode")
                }
                .help("Always on: Open WebUI sends tool_choice=\"auto\" and opencode works through tool calls, so every chat model is started with --enable-auto-tool-choice and a matching --tool-call-parser. You can change the parser.\n" + parserWhy(t.why))
            }
            if showThinking {
                Toggle(isOn: patchBinding(o.thinking) { .init(thinking: $0) }) {
                    Text("Thinking")
                    Text("Off: answers without thinking")
                }
                .toggleStyle(.switch)
                .help("Off sets enable_thinking=false as the default for every request (faster, shorter answers). Clients can still turn thinking on per request.")
            }
            if let r = schema?.reasoning {
                Picker(selection: patchBinding(o.reasoningParser ?? "") { .init(reasoningParser: $0) }) {
                    Text("None").tag("")
                    ForEach(withCurrent((r.parsers ?? []).filter { !$0.isEmpty }, o.reasoningParser), id: \.self) { Text($0).tag($0) }
                } label: {
                    Text("Reasoning Parser")
                    Text(r.recommended != nil ? "Splits thinking from the answer" : "None for this model")
                }
                .help(r.recommended.map { "Separates the model's thoughts from the answer so clients can show or hide them. Recommended: \($0)" } ?? "")
            }
            if let mm = schema?.multimodal {
                let mods = mm.modalities ?? []
                Toggle(isOn: Binding(get: { o.multimodal }, set: setMultimodal)) {
                    Text("Multimodal Input")
                    Text(mods.map(modalityName).joined(separator: " · ") + " · off saves \(gb(view?.plan?.mmGb)) GB")
                }
                .toggleStyle(.switch)
                if o.multimodal && mm.limits == true {
                    ForEach(mods, id: \.self) { m in
                        LabeledContent {
                            TextField("\(modalityName(m)) per Request", text: limitBinding(m, mods: mods), prompt: Text("Default"))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .frame(width: 90)
                        } label: {
                            Text("\(modalityName(m)) per Request").padding(.leading, 16)
                        }
                        .help("Maximum items of this kind in one request. Blank = vLLM default; 0 turns this input off.")
                    }
                }
            }
            if let sp = schema?.speculative {
                Toggle(isOn: patchBinding(o.speculative != nil) { .init(speculative: $0 ? (sp.config ?? "") : "") }) {
                    Text("Speculative Decoding (MTP)")
                    Text(specWhy(sp.why))
                }
                .toggleStyle(.switch)
                .help(o.speculative ?? sp.config ?? "")
            }
        }
    }

    // MARK: 性能

    @ViewBuilder private func performanceSection(_ v: ModelsRecipeView) -> some View {
        let o = opts
        Section("Performance") {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent {
                    Text("\(Int((gpuMem * 100).rounded()))% ≈ \(Int((gpuMem * totalGB).rounded())) GB")
                        .monospacedDigit().fontWeight(.semibold).foregroundStyle(.primary)
                } label: {
                    Text("Memory Budget")
                    Text(planShort(v.plan, o))
                }
                // 不用 step：带 step 的 Slider 会画出一排刻度
                Slider(value: Binding(get: { gpuMem }, set: { gpuMem = ($0 * 100).rounded() / 100 }), in: 0.05...0.95) { Text("Memory Budget") }
                    .labelsHidden()
            }
            .help(planLine(v.plan, o) + "\n\nShare of the \(Int(totalGB.rounded())) GB unified memory vLLM may reserve (weights + KV cache). Leave room for Ollama and the system.")
            if let w = v.warn {
                ModelsFormMessage(text: warnLine(w), isError: w.code == "short")
            }
            LabeledContent {
                numberField("Context Length", text: $maxLen, prompt: "Auto")
            } label: {
                Text("Context Length")
                Text(v.schema?.maxPos.map { "Blank = automatic · max \($0.formatted())" } ?? "Blank = the longest that fits the memory budget")
            }
            LabeledContent {
                numberField("Concurrent Requests", text: $seqs, prompt: "256")
            } label: {
                Text("Concurrent Requests")
                Text(v.schema?.hybrid == true ? "Hybrid model: one state cache per request" : "Requests handled at the same time")
            }
            if let kvs = v.schema?.kvDtypes {
                Picker(selection: patchBinding(o.kvCacheDtype) { .init(kvCacheDtype: $0) }) {
                    ForEach(withCurrent(kvs, o.kvCacheDtype), id: \.self) { k in Text(k == "auto" ? "Automatic" : k).tag(k) }
                } label: {
                    Text("KV Cache Precision")
                    Text("fp8 fits about twice the context")
                }
                .help("fp8 halves KV cache memory: about twice the context fits in the same budget, with slightly lower quality.")
            }
            if v.schema?.prefixCaching == true {
                Toggle(isOn: patchBinding(o.prefixCaching) { .init(prefixCaching: $0) }) {
                    Text("Prefix Caching")
                    Text("Reuses shared prompt prefixes")
                }
                .toggleStyle(.switch)
            }
        }
    }

    private func numberField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: Binding(get: { text.wrappedValue }, set: { text.wrappedValue = $0.filter(\.isNumber) }),
                  prompt: Text(prompt))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 100)
    }

    // MARK: 高级：参数原文

    @ViewBuilder private func advancedSection(_ v: ModelsRecipeView) -> some View {
        Section {
            DisclosureGroup("All vLLM Arguments", isExpanded: $advanced) {
                // 参数原文较长：标题在上、输入框占满整行，左对齐便于阅读
                VStack(alignment: .leading, spacing: 6) {
                    Text("Arguments")
                    TextField("Arguments", text: $args, axis: .vertical)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .multilineTextAlignment(.leading)
                        .lineLimit(3...8)
                        .focused($argsFocused)
                        .onSubmit { textChanged(final: true) }
                }
                ModelsMonoField(title: "Environment", text: $env, prompt: "VLLM_FOO=1")
            }
        } header: {
            Text("Advanced")
        } footer: {
            if advanced {
                VStack(alignment: .leading, spacing: 4) {
                    Text("The switches above edit these flags; flags typed here update the switches. Tool calling flags are always kept for chat models.")
                    ForEach(v.notes ?? [], id: \.self) { noteRow($0) }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .id("recipe-bottom")
    }

    // MARK: 开关 <-> 参数原文

    /// 读当前值；写入时把对应的参数改进参数原文
    private func patchBinding<T>(_ value: T, _ patch: @escaping (T) -> VLLMArgs.Patch) -> Binding<T> {
        Binding(get: { value }, set: { args = VLLMArgs.apply(args, patch($0)) })
    }

    private func setMultimodal(_ on: Bool) {
        // 预算没手动改过：随多模态开关在两档推荐值之间切换
        if let rec = view?.recommended?.gpuMem, let text = schema?.gpuMemTextOnly {
            let (from, to) = on ? (text, rec) : (rec, text)
            if abs(gpuMem - from) < 0.005 { gpuMem = to }
        }
        args = VLLMArgs.apply(args, .init(multimodal: on))
    }

    private func limitBinding(_ m: String, mods: [String]) -> Binding<String> {
        Binding(get: { opts.mmLimits[m] ?? "" }, set: { new in
            var lim: [String: Int] = [:]
            for k in mods {
                let s = k == m ? new.filter(\.isNumber) : (opts.mmLimits[k] ?? "")
                if let n = Int(s) { lim[k] = max(0, n) }
            }
            args = VLLMArgs.apply(args, .init(multimodal: true, mmLimits: lim))
        })
    }

    /// 选项列表里没有当前值（手写的参数）时把它也放进去
    private func withCurrent(_ list: [String], _ cur: String?, first: Bool = false) -> [String] {
        guard let cur, !cur.isEmpty, !list.contains(cur) else { return list }
        return first ? [cur] + list : list + [cur]
    }

    /// 参数原文改完：有专门控件的参数（内存、上下文、并发）移到控件里；聊天模型补回工具调用参数
    private func textChanged(final: Bool) {
        guard final, let v = view else { return }
        var it = VLLMArgs.items(args)
        var moved = false
        func take(_ b: String, _ fn: (String) -> Void) {
            let x = VLLMArgs.get(it, b)
            if let s = x?.string { fn(s) }
            if x != nil { VLLMArgs.set(&it, b, nil); moved = true }
        }
        take("--gpu-memory-utilization") { gpuMem = min(0.95, max(0.05, Double($0) ?? 0.4)) }
        take("--max-model-len") { maxLen = (Int($0) ?? 0) > 0 ? $0 : "" }
        take("--max-num-seqs") { seqs = $0 }
        if v.isChat, let t = v.schema?.tools {
            let tp = VLLMArgs.get(it, "--tool-call-parser")?.string
            let plugin = VLLMArgs.get(it, "--tool-parser-plugin")?.string
            if tp == nil || (!(t.parsers ?? []).contains(tp!) && plugin == nil) {
                VLLMArgs.set(&it, "--tool-call-parser", .text(t.recommended ?? "hermes"))
                moved = true
            }
            if VLLMArgs.get(it, "--enable-auto-tool-choice") != .on {
                VLLMArgs.set(&it, "--enable-auto-tool-choice", .on)
                moved = true
            }
        }
        if moved { args = VLLMArgs.text(it) }
    }

    // MARK: 读取 / 保存 / 部署

    private func load() async {
        guard !model.isEmpty else { return }
        view = nil
        loading = true
        loadError = nil
        imageSeq += 1
        // 绑定的部署：从部署行打开的就是那个；否则这个模型已经在本机部署着时绑定到它（应用后重建它，而不是被拒绝）
        if case .restart(let id, let name) = mode {
            replace = ModelsReplaceTarget(id: id, name: name)
        } else {
            replace = store.boundDeployment(model).flatMap { c in c.containerID.map { ModelsReplaceTarget(id: $0, name: c.nameText) } }
        }
        defer { loading = false }
        do {
            var path = "/api/vllm/recipe?model=\(ModelsNet.q(model))"
            if let id = replace?.id { path += "&replace=\(ModelsNet.q(id))" }
            let v: ModelsRecipeView = try await ModelsNet.get(path)
            guard !Task.isCancelled else { return }
            render(v)
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    /// 换了镜像：按那个镜像重新检查（解析器列表、说明、部署时的调整），保留正在编辑的参数
    private func imageChanged() {
        let want = image.trimmingCharacters(in: .whitespaces)
        guard let v = view, want != (v.effective?.image ?? "") else { return }
        imageSeq += 1
        let seq = imageSeq, repo = model
        Task {
            do {
                var path = "/api/vllm/recipe?model=\(ModelsNet.q(repo))&image=\(ModelsNet.q(want))"
                if let id = replace?.id { path += "&replace=\(ModelsNet.q(id))" }
                let n: ModelsRecipeView = try await ModelsNet.get(path)
                // 已经换了别的镜像 / 换了模型 / 关掉了：丢掉这个迟到的回答
                guard seq == imageSeq, repo == model, image.trimmingCharacters(in: .whitespaces) == want, var cur = view else { return }
                cur.schema = n.schema
                cur.notes = n.notes
                cur.image = n.image
                cur.adapt = n.adapt
                cur.images = n.images
                cur.effective?.image = n.effective?.image
                view = cur
                textChanged(final: true)
            } catch {
                if seq == imageSeq { self.error = error.localizedDescription }
            }
        }
    }

    private func render(_ v: ModelsRecipeView) {
        view = v
        image = v.effective?.image ?? ""
        let r = v.effective
        gpuMem = r?.gpuMem ?? gpuMem
        args = r?.args ?? ""
        env = (r?.env ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        maxLen = r?.maxLen.map(String.init) ?? ""
        seqs = r?.maxNumSeqs.map(String.init) ?? ""
    }

    private func recipeBody() -> [String: Any] {
        let envDict = Dictionary(env.split(whereSeparator: \.isWhitespace).compactMap { kv -> (String, String)? in
            guard let i = kv.firstIndex(of: "=") else { return nil }
            return (String(kv[..<i]), String(kv[kv.index(after: i)...]))
        }, uniquingKeysWith: { _, b in b })
        let num = { (s: String) -> Any in Int(s).flatMap { $0 > 0 ? $0 : nil } ?? NSNull() }
        return [
            "gpu_mem": gpuMem,
            "max_len": num(maxLen),
            "max_num_seqs": num(seqs),
            "args": args.replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces),
            "env": envDict,
            "image": image.trimmingCharacters(in: .whitespaces),
        ]
    }

    private func request(_ extra: [String: Any]) -> [String: Any] {
        var b: [String: Any] = ["model": model]
        if let id = replace?.id { b["replace"] = id }
        return b.merging(extra) { _, new in new }
    }

    private func confirm() {
        textChanged(final: true)
        if mode == .recipe {
            save(close: true)
        } else if replace != nil {
            confirmRestart = true
        } else {
            deploy()
        }
    }

    private func save(close: Bool) {
        textChanged(final: true)
        busy = true
        error = nil
        Task {
            do {
                let v = try await ModelsNet.post("/api/vllm/recipe", request(["recipe": recipeBody()]), as: ModelsRecipeView.self)
                render(v)
                Toasts.shared.show("Recipe saved")
                Task { await store.loadVLLM() }
                if close { dismiss() }
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func reset() {
        busy = true
        error = nil
        Task {
            do {
                render(try await ModelsNet.post("/api/vllm/recipe", request(["reset": true]), as: ModelsRecipeView.self))
                Toasts.shared.show("Back to the recommended recipe")
                Task { await store.loadVLLM() }
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func deploy() {
        busy = true
        error = nil
        Task {
            do {
                let data = try await ModelsNet.post("/api/vllm/deploy", request(["recipe": recipeBody(), "save": true]))
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                // 部署在后台进行（选镜像、拉取、启动、失败时自动修正重试）：表单里跟进，关掉也行
                follow = Follow(name: obj?["name"] as? String ?? "", port: obj?["port"] as? Int, replaced: replace != nil)
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    /// 每 2 秒读一次部署状态，直到就绪 / 失败 / 取消（和网页版 depFollow 一致）
    private func followDeploy() async {
        guard let name = follow?.name, follow?.finished == false else { return }
        while !Task.isCancelled {
            guard let st = await store.loadVLLMStatus() else {
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            guard var f = follow, f.name == name else { return }
            let d = (st.deployments ?? []).first { $0.name == name }?.deploy
            f.deploy = d
            let port = f.port.map(String.init) ?? "?"
            switch d?.step {
            case nil:
                f.finished = true
                f.done = f.replaced ? "Recreated on port \(port). Loading takes a few minutes — watch Logs."
                                    : "Deployed on port \(port). Loading can take a few minutes — watch Logs."
            case "ready":
                f.finished = true
                let fx = (d?.visibleFixes ?? []).map(ModelsDeployText.fix)
                f.done = "Ready on port \(port)." + (fx.isEmpty ? "" : "\nAuto-fixed: " + fx.joined(separator: ", "))
            case "failed":
                f.finished = true
            case "cancelled":
                f.finished = true
                f.done = "Cancelled"
            default:
                break
            }
            follow = f
            if f.finished {
                Task { await store.loadVLLM() }
                if d?.step == "ready" {   // 就绪：稍等一下自动关掉
                    try? await Task.sleep(for: .seconds(2.5))
                    if !Task.isCancelled { dismiss() }
                }
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    // MARK: 文字

    private func gb(_ v: Double?) -> String { v.map { $0.formatted(.number.precision(.fractionLength(0...1))) } ?? "–" }

    private func modalityName(_ m: String) -> String {
        switch m {
        case "image": "Images"
        case "video": "Videos"
        case "audio": "Audio"
        default: m.capitalized
        }
    }

    private func parserWhy(_ why: String?) -> String {
        switch why {
        case "readme": "Parser: from the model README"
        case "template": "Parser: from the chat template"
        case "base": "Parser: from the base model README"
        case "official": "Parser: from the official vLLM recipe"
        case "fallback": "Parser: generic fallback — no parser is known for this model"
        default: "Parser: guessed from the model name"
        }
    }

    private func specWhy(_ why: String?) -> String {
        switch why {
        case "readme": "From the README · faster replies"
        case "readme-alt": "README variant · faster, uses more memory"
        default: "Model has MTP layers · untested"
        }
    }

    /// 关掉多模态时扣掉编码器；KV 用 fp8 时同样预算能放两倍 token
    private func planNumbers(_ p: ModelsRecipeView.Plan?, _ o: VLLMArgs.Options) -> (weights: Double, over: Double, need: Double, kvTok: Int?) {
        let mmOff = schema?.multimodal != nil && !o.multimodal
        let weights = (p?.weightsGb ?? 0) - (mmOff ? p?.mmWeightsGb ?? 0 : 0)
        let over = (p?.overheadGb ?? 0) - (mmOff ? p?.mmOverheadGb ?? 0 : 0)
        let need = (p?.needGb ?? 0) - (mmOff ? p?.mmGb ?? 0 : 0)
        var kvTok: Int?
        if let per = p?.kvPerToken, per > 0, let kv = p?.kvGb {
            kvTok = Int((kv * 1_073_741_824 / (per / (o.kvCacheDtype.hasPrefix("fp8") ? 2 : 1))).rounded(.down))
        }
        return (weights, over, need, kvTok)
    }

    private func planShort(_ p: ModelsRecipeView.Plan?, _ o: VLLMArgs.Options) -> String {
        guard p != nil else { return "" }
        return "≈ \(gb(planNumbers(p, o).need)) GB needed · \(gb(p?.availGb)) GB free now"
    }

    private func planLine(_ p: ModelsRecipeView.Plan?, _ o: VLLMArgs.Options) -> String {
        guard let p else { return "" }
        let n = planNumbers(p, o)
        var s = "Weights \(gb(n.weights)) GB"
        if let d = p.draftGb, d > 0 { s += " + draft model \(gb(d)) GB" }
        s += " + KV cache \(gb(p.kvGb)) GB"
        if let t = n.kvTok { s += " (~\(t.formatted()) tokens)" }
        s += " + runtime \(gb(n.over)) GB ≈ \(gb(n.need)) GB · \(gb(p.availGb)) GB free now"
        return s
    }

    private func warnLine(_ w: ModelsRecipeView.Warn) -> String {
        func n(_ v: Double?) -> String { v.map { String(Int($0.rounded())) } ?? "?" }
        if w.code == "short" {
            let stop = w.stop ?? []
            return "Needs about \(n(w.need)) GB but only \(n(w.avail)) GB is free now" + (stop.isEmpty ? " — free some memory first." : " — stop \(stop.joined(separator: ", ")) first.")
        }
        return "Lowered to fit the \(n(w.avail)) GB free now; the context will be shorter."
    }

    private func sourceLine(_ src: String) -> String {
        switch src {
        case "readme-spark": "Settings from the model README's DGX / RTX Spark configuration, checked against this vLLM version."
        case "readme": "Settings from the model README's vLLM command, checked against this vLLM version."
        case "official": "Settings from the official vLLM recipe (recipes.vllm.ai), checked against the chosen image and this GPU."
        default: "Settings inferred from the model files (chat template, config)."
        }
    }

    private func noteSymbol(_ kind: String) -> String {
        switch kind {
        case "skip": "slash.circle"
        case "warn": "exclamationmark.triangle"
        case "fix": "arrow.triangle.2.circlepath"
        case "info": "info.circle"
        default: "checkmark.circle"
        }
    }

    @ViewBuilder private func noteRow(_ note: String) -> some View {
        let parts = note.split(separator: ":", maxSplits: 1).map(String.init)
        let kind = parts.first ?? ""
        let text = parts.count > 1 ? parts[1] : note
        Label {
            Text(text).font(.caption.monospaced())
        } icon: {
            Image(systemName: noteSymbol(kind))
                .foregroundStyle(kind == "warn" ? .orange : kind == "skip" || kind == "info" ? .secondary : kind == "fix" ? Color.accentColor : .green)
        }
    }
}
