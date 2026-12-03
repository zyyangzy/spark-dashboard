import SwiftUI

// MARK: - 用 vLLM 部署（本机）

struct ModelsVLLMDeploySheet: View {
    @Bindable var store: ModelsStore
    let initial: String
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""
    @State private var profile: ModelsProfile?
    @State private var profileError: String?
    @State private var loading = false
    @State private var gpuMem = 0.4
    @State private var maxLen = ""
    @State private var extra = ""
    @State private var env = ""
    @State private var busy = false
    @State private var error: String?

    private var candidates: [ModelsHFLocal] { store.vllmLocal.filter(\.isComplete) }
    private var totalGB: Double { profile?.plan?.totalGb ?? store.memTotal / 1_073_741_824 }
    private var engineReady: Bool { store.vllm?.present == true }

    var body: some View {
        ModelsSheetFrame(title: "Deploy with vLLM", confirm: "Deploy",
                         confirmDisabled: model.isEmpty || !engineReady || loading, busy: busy, width: 560, onConfirm: deploy) {
            Section {
                Picker("Model", selection: $model) {
                    if model.isEmpty { Text("Choose a Model").tag("") }
                    ForEach(candidates) { m in Text(m.id).tag(m.id) }
                    if !model.isEmpty && !candidates.contains(where: { $0.id == model }) { Text(model).tag(model) }
                }
            } footer: {
                if candidates.isEmpty {
                    ModelsFormMessage(text: "No downloaded model yet — download one from Hugging Face first.")
                }
            }

            if !engineReady {
                Section {
                    ModelsFormMessage(text: "The vLLM engine (\(store.vllm?.image ?? "container image")) is not downloaded yet.", isError: true)
                    Button("Download Engine") { store.pullVLLMEngine() }
                        .disabled(store.vllmEngineJob != nil)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Memory Budget") {
                        Text("\(Int((gpuMem * 100).rounded()))% ≈ \(Int((gpuMem * totalGB).rounded())) GB").monospacedDigit()
                    }
                    Slider(value: $gpuMem, in: 0.05...0.95, step: 0.01) {
                        Text("Memory Budget")
                    }
                    .labelsHidden()
                }
                if let p = profile?.plan {
                    ModelsFormMessage(text: planLine(p))
                }
                if let w = profile?.warn {
                    ModelsFormMessage(text: warnLine(w), isError: w.code == "short")
                }
            } header: {
                Text("Memory")
            } footer: {
                Text("Share of the \(Int(totalGB.rounded())) GB unified memory vLLM may reserve (weights + KV cache). Leave room for Ollama and the system.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                TextField("Max Context Length", text: $maxLen, prompt: Text("Automatic"))
                    .monospacedDigit()
            } footer: {
                Text("Leave blank to let vLLM pick the longest context that fits the memory budget.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                ModelsMonoField(title: "Extra Arguments", text: $extra, prompt: "--enable-auto-tool-choice --tool-call-parser hermes", vertical: true)
                ModelsMonoField(title: "Environment", text: $env, prompt: "VLLM_FOO=1")
            } header: {
                Text("vLLM Arguments")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if loading {
                        HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Loading the recommended settings…") }
                    } else if let profileError {
                        Text(profileError).foregroundStyle(.red)
                    } else if let src = profile?.source {
                        Text(sourceLine(src))
                    }
                    ForEach(profile?.notes ?? [], id: \.self) { n in
                        noteRow(n)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            if let error {
                Section { ModelsFormMessage(text: error, isError: true) }
            }
        }
        .onAppear {
            model = initial.isEmpty ? (candidates.first?.id ?? "") : initial
        }
        .task(id: model) { await loadProfile() }
    }

    private func loadProfile() async {
        guard !model.isEmpty else { return }
        loading = true
        profileError = nil
        defer { loading = false }
        do {
            let r: ModelsProfile = try await ModelsNet.get("/api/vllm/profile?model=\(ModelsNet.q(model))")
            guard !Task.isCancelled else { return }
            profile = r
            gpuMem = r.gpuMem ?? gpuMem
            extra = r.extra ?? ""
            env = (r.env ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            maxLen = r.maxLen.map(String.init) ?? ""
        } catch {
            if !Task.isCancelled { profile = nil; profileError = error.localizedDescription }
        }
    }

    private func planLine(_ p: ModelsProfile.Plan) -> String {
        func n(_ v: Double?) -> String { v.map { $0.formatted(.number.precision(.fractionLength(0...1))) } ?? "–" }
        var s = "Weights \(n(p.weightsGb)) GB"
        if let d = p.draftGb, d > 0 { s += " + draft model \(n(d)) GB" }
        s += " + KV cache \(n(p.kvGb)) GB"
        if let t = p.kvTokens { s += " (~\(t.formatted()) tokens)" }
        s += " + runtime \(n(p.overheadGb)) GB ≈ \(n(p.needGb)) GB · \(n(p.availGb)) GB free now"
        return s
    }

    private func warnLine(_ w: ModelsProfile.Warn) -> String {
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
        default: "Settings inferred from the model files (chat template, config)."
        }
    }

    @ViewBuilder private func noteRow(_ note: String) -> some View {
        let parts = note.split(separator: ":", maxSplits: 1).map(String.init)
        let kind = parts.first ?? ""
        let text = parts.count > 1 ? parts[1] : note
        Label {
            Text(text).font(.caption.monospaced())
        } icon: {
            Image(systemName: kind == "skip" ? "slash.circle" : kind == "warn" ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(kind == "warn" ? .orange : kind == "skip" ? .secondary : .green)
        }
    }

    private func deploy() {
        busy = true
        error = nil
        let envDict = Dictionary(env.split(whereSeparator: \.isWhitespace).compactMap { kv -> (String, String)? in
            guard let i = kv.firstIndex(of: "=") else { return nil }
            return (String(kv[..<i]), String(kv[kv.index(after: i)...]))
        }, uniquingKeysWith: { _, b in b })
        let body: [String: Any] = [
            "model": model,
            "gpu_mem": gpuMem,
            "max_len": Int(maxLen.trimmingCharacters(in: .whitespaces)).map { $0 as Any } ?? NSNull(),
            "extra": extra.replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression),
            "env": envDict,
        ]
        Task {
            do {
                let data = try await ModelsNet.post("/api/vllm/deploy", body)
                let port = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["port"] as? Int
                Toasts.shared.show(port.map { "Deployed — loading the model. API on the Spark: \(SparkAPI.localEndpoint($0))/v1" } ?? "Deployed", seconds: 6)
                await store.loadVLLM()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

// MARK: - 用 TensorFold 部署

struct ModelsTFDeploySheet: View {
    @Bindable var store: ModelsStore
    let initial: String
    @Environment(\.dismiss) private var dismiss
    @State private var model = ""
    @State private var parallel = 8
    @State private var context = 262_144
    @State private var vision = true
    @State private var force = false
    @State private var memError = false
    @State private var busy = false
    @State private var error: String?

    private var candidates: [ModelsHFLocal] { store.tfLocal.filter(\.isComplete) }
    private var st: ModelsTFStatus? { store.tf }
    private var need: Int {
        guard let st else { return 0 }
        return Int((st.weightsGib ?? 81) + Double(ModelsFmt.kvGib(context)) + 8 + (vision ? 2 : 0) + (st.reserveGib ?? 9) + 2)
    }
    private var low: Bool { (st?.memAvailable ?? 0) < Double(need) }

    var body: some View {
        ModelsSheetFrame(title: "Deploy with TensorFold", confirm: "Deploy",
                         confirmDisabled: model.isEmpty || st?.present != true, busy: busy, width: 540, onConfirm: deploy) {
            Section {
                Picker("Checkpoint", selection: $model) {
                    if model.isEmpty { Text("Choose a Checkpoint").tag("") }
                    ForEach(candidates) { m in Text(m.id).tag(m.id) }
                    if !model.isEmpty && !candidates.contains(where: { $0.id == model }) { Text(model).tag(model) }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Qwen3.8-Flash-Next is too big for vLLM on 120 GB. TensorFold (MiaAI-Lab's single-Spark recipe) serves it in about 81 GB with tool calling, reasoning and vision.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let rec = st?.recommended, !model.isEmpty, model != rec {
                        ModelsFormMessage(text: "The recipe was measured with \(rec). Other Qwen3.8-Flash-Next checkpoints may load, but memory use and speed are untested.")
                    }
                }
            }

            Section("Engine") {
                if st?.present == true {
                    LabeledContent("Image") {
                        Text(st?.image ?? "–").font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    }
                } else if st?.pulling == true {
                    LabeledContent("Image") {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Downloading…").foregroundStyle(.secondary) }
                    }
                } else {
                    ModelsFormMessage(text: "The TensorFold engine image is not downloaded yet (the recipe author's prebuilt image, pinned by digest).", isError: true)
                    Button("Download Engine") { store.prepareTF() }
                }
            }

            Section("Settings") {
                LabeledContent("Requests at Once") {
                    HStack(spacing: 4) {
                        TextField("Requests at Once", value: $parallel, format: .number)
                            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 50)
                        Stepper("Requests at Once", value: $parallel, in: 1...64).labelsHidden()
                    }
                }
                Picker("Context Window", selection: $context) {
                    Text("32K").tag(32_768)
                    Text("64K").tag(65_536)
                    Text("128K").tag(131_072)
                    Text("256K").tag(262_144)
                }
                Toggle("Image and Video Input (+2 GB)", isOn: $vision)
            }

            Section {
                LabeledContent("Needed to Start", value: "~\(need) GB")
                LabeledContent("Available Now", value: "\(Int(st?.memAvailable ?? 0)) GB")
                if low || memError {
                    Toggle("Start Anyway", isOn: $force)
                }
            } header: {
                Text("Memory")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(parallel) requests × \(ModelsFmt.kvGib(context)) GB of context cache are reserved inside the engine.")
                        .font(.callout).foregroundStyle(.secondary)
                    if low {
                        ModelsFormMessage(text: "Not enough free memory: stop other models (Ollama / vLLM) and turn off the desktop from Overview, then try again.", isError: true)
                    }
                }
            }

            if let error {
                Section { ModelsFormMessage(text: error, isError: true) }
            }
        }
        .onAppear {
            model = initial.isEmpty ? (candidates.first(where: { $0.id == store.tf?.recommended })?.id ?? candidates.first?.id ?? "") : initial
        }
        .task {
            // 打开期间每 3 秒刷新一次可用内存和引擎状态（和网页版一样）
            while !Task.isCancelled {
                await store.loadTFStatus()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func deploy() {
        busy = true
        error = nil
        Task {
            do {
                let data = try await ModelsNet.post("/api/tf/deploy", ["model": model, "parallel": parallel, "context": context, "vision": vision, "force": force])
                let port = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["port"] as? Int ?? 8888
                Toasts.shared.show("Started. Loading ~81 GB of weights takes about 10 minutes — watch Logs. API on the Spark: \(SparkAPI.localEndpoint(port))/v1", seconds: 8)
                await store.loadTF()
                dismiss()
            } catch {
                let m = error.localizedDescription
                if let r = m.range(of: #"^MEM:(\d+):(\d+)$"#, options: .regularExpression) {
                    let parts = m[r].split(separator: ":")
                    self.error = "Needs ~\(parts[1]) GB of free memory to start; \(parts[2]) GB available now."
                    memError = true
                } else {
                    self.error = m
                }
            }
            busy = false
        }
    }
}

// MARK: - 部署到远程服务器（vLLM / Ollama）

struct ModelsRemoteDeploySheet: View {
    @Bindable var store: ModelsStore
    let initialEngine: String
    let initialModel: String
    @Environment(\.dismiss) private var dismiss
    @State private var engine = "vllm"
    @State private var model = ""
    @State private var pick = false
    @State private var server = ""
    @State private var suggest: ModelsSuggest?
    @State private var gpus: Set<Int> = []
    @State private var rport = ""
    @State private var lport = ""
    @State private var dir = ""
    @State private var gpuMem = 0.9
    @State private var maxLen = ""
    @State private var extra = ""
    @State private var busy = false
    @State private var error: String?

    private var trimmed: String { model.trimmingCharacters(in: .whitespaces) }
    private var online: [ModelsServer] { store.onlineServers }
    private var chosen: [ModelsGPU] { (suggest?.gpus ?? []).filter { gpus.contains($0.index) } }

    var body: some View {
        ModelsSheetFrame(title: engine == "vllm" ? "Deploy with vLLM on a Server" : "Deploy with Ollama on a Server",
                         subtitle: pick ? nil : trimmed, confirm: "Deploy",
                         confirmDisabled: trimmed.isEmpty || server.isEmpty || gpus.isEmpty, busy: busy, width: 580, onConfirm: deploy) {
            if pick {
                Section {
                    Picker("Engine", selection: $engine) {
                        Text("vLLM").tag("vllm")
                        Text("Ollama").tag("ollama")
                    }
                    .pickerStyle(.segmented)
                    ModelsMonoField(title: "Model", text: $model, prompt: engine == "vllm" ? "Qwen/Qwen3-8B" : "qwen3:8b")
                } footer: {
                    Text("A Hugging Face repository for vLLM, or an Ollama tag for Ollama.").font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                if online.isEmpty {
                    ModelsFormMessage(text: "No server is online — add one on the Servers page.", isError: true)
                } else {
                    Picker("Server", selection: $server) {
                        ForEach(online) { s in
                            Text("\(s.name) — \(s.available ?? 0) of \(s.total ?? 0) GPUs available").tag(s.name)
                        }
                    }
                }
            }

            if let g = suggest?.gpus {
                Section {
                    if g.isEmpty {
                        Text("No NVIDIA GPU found").foregroundStyle(.secondary)
                    }
                    ForEach(g) { gpu in
                        Toggle(isOn: Binding(get: { gpus.contains(gpu.index) }, set: { on in
                            if on { gpus.insert(gpu.index) } else { gpus.remove(gpu.index) }
                        })) {
                            gpuRow(gpu)
                        }
                        .toggleStyle(.checkbox)
                    }
                } header: {
                    Text("GPUs")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if chosen.contains(where: { $0.status == "busy" || $0.status == "shared" }) {
                            ModelsFormMessage(text: "Some selected GPUs are in use by others — the model may not fit.", isError: true)
                        }
                        if engine == "vllm" && ModelsFmt.isFP4(trimmed), let old = chosen.first(where: { ($0.cc ?? 0) < 10 }) {
                            ModelsFormMessage(text: "This is an FP4 checkpoint; \(old.name ?? "this GPU") (pre-Blackwell) cannot run FP4 — choose a BF16/FP8 version instead.", isError: true)
                        }
                    }
                }
            } else if !server.isEmpty {
                Section("GPUs") { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            }

            Section("Ports and Folder") {
                TextField("Port on the Server", text: $rport).monospacedDigit()
                TextField("Local Port (Forwarded to the Spark)", text: $lport).monospacedDigit()
                ModelsMonoField(title: "Model Folder on the Server", text: $dir)
            }

            if engine == "vllm" {
                Section("vLLM") {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("GPU Memory") { Text("\(Int((gpuMem * 100).rounded()))%").monospacedDigit() }
                        Slider(value: $gpuMem, in: 0.3...0.95, step: 0.05) { Text("GPU Memory") }.labelsHidden()
                    }
                    TextField("Max Context Length", text: $maxLen, prompt: Text("Automatic")).monospacedDigit()
                    ModelsMonoField(title: "Extra Arguments", text: $extra, vertical: true)
                }
            }

            Section {
                Text("First use installs the engine into the server's install directory (no root needed). The model is downloaded on the server, the service starts in the background, and its port is forwarded to the Spark automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            if let error {
                Section { ModelsFormMessage(text: error, isError: true) }
            }
        }
        .onAppear {
            pick = initialModel.isEmpty
            engine = initialEngine
            model = initialModel
            server = online.first?.name ?? ""
        }
        .task { if store.servers.isEmpty { await store.loadServers(); if server.isEmpty { server = online.first?.name ?? "" } } }
        .task(id: "\(server)|\(engine)") { await loadSuggest() }
        .task(id: "\(engine)|\(trimmed)") {
            // 模型名变化：更新文件夹，并取推荐的工具调用参数
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
            updateDir()
            if engine == "vllm" && trimmed.contains("/"),
               let r: ModelsRecommend = try? await ModelsNet.get("/api/vllm/recommend?model=\(ModelsNet.q(trimmed))"), let a = r.args {
                extra = a
            }
        }
    }

    @ViewBuilder private func gpuRow(_ g: ModelsGPU) -> some View {
        let (label, state): (String, StatusLabel.State) = switch g.status {
        case "available": ("Available", .ok)
        case "mine": ("Mine", .busy)
        case "shared": ("Shared", .busy)
        case "busy": ("Busy", .bad)
        default: (g.status?.capitalized ?? "–", .off)
        }
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("GPU \(g.index) · \(g.name ?? "GPU") · \(Int(((g.memTotal ?? 0) / 1024).rounded())) GB")
                Text(String(format: "%.1f GB used · %d%% utilization", (g.memUsed ?? 0) / 1024, Int(g.util ?? 0)) + ((g.users ?? []).isEmpty ? "" : " · " + (g.users ?? []).joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            StatusLabel(text: label, state: state)
        }
    }

    private func loadSuggest() async {
        guard !server.isEmpty else { return }
        suggest = nil
        do {
            let s: ModelsSuggest = try await ModelsNet.get("/api/remote/suggest?server=\(ModelsNet.q(server))&engine=\(engine)")
            guard !Task.isCancelled else { return }
            suggest = s
            gpus = Set((s.gpus ?? []).filter { $0.status == "available" }.prefix(1).map(\.index))
            rport = s.rport.map(String.init) ?? ""
            lport = s.lport.map(String.init) ?? ""
            updateDir()
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func updateDir() {
        guard let base = suggest?.base else { return }
        let folder = (trimmed.isEmpty ? "MODEL" : trimmed).replacingOccurrences(of: #"[^\w.-]+"#, with: "--", options: .regularExpression)
        dir = engine == "vllm" ? "\(base)/models/\(folder)" : "\(base)/ollama-models"
    }

    private func deploy() {
        busy = true
        error = nil
        let body: [String: Any] = [
            "server": server, "engine": engine, "model": trimmed, "gpus": Array(gpus).sorted(),
            "rport": Int(rport) ?? 0, "lport": Int(lport) ?? 0, "dir": dir,
            "gpu_mem": gpuMem, "max_len": Int(maxLen.trimmingCharacters(in: .whitespaces)).map { $0 as Any } ?? NSNull(), "extra": extra,
        ]
        Task {
            do {
                let data = try await ModelsNet.post("/api/remote/deploy", body)
                let lp = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["lport"] as? Int
                Toasts.shared.show("Deployment started. When ready it is available on the Spark at \(SparkAPI.localEndpoint(lp ?? 0))/v1.", seconds: 6)
                await store.loadRemote()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}
