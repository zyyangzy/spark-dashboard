import SwiftUI

// MARK: - vLLM 自愈部署：步骤、自动修正、失败原因与建议（和网页版 depBox / depErrHtml / fixText 同一套文字和规则）

enum ModelsDeployText {
    /// nvcr.io/nvidia/vllm:25.09-py3 -> vllm:25.09-py3
    static func shortImage(_ ref: String?) -> String {
        let s = (ref ?? "").replacingOccurrences(of: #"^[\w.-]+\.[\w.-]+(:\d+)?/"#, with: "", options: .regularExpression)
        return s.split(separator: "/").last.map(String.init) ?? s
    }

    static func step(_ s: String?) -> String {
        switch s {
        case "queued": "Queued"
        case "probing": "Checking Image"
        case "pulling": "Downloading Image"
        case "creating": "Creating"
        case "starting": "Starting"
        case "loading": "Loading Weights"
        case "warmup": "Warming Up"
        case "retrying": "Retrying"
        case "ready": "Ready"
        case "failed": "Failed"
        case "cancelled": "Cancelled"
        default: (s ?? "").capitalized
        }
    }

    /// 镜像是怎么选出来的
    static func imageWhy(_ why: String?) -> String {
        switch why {
        case "registry": "supports this architecture"
        case "official": "named by the official vLLM recipe"
        case "readme": "named in the model README"
        case "transformers": "Transformers backend (not in any registry)"
        case "latest": "newest vLLM — no local image supports this model"
        case "pending": "still checking local images"
        case "recipe": "set in this recipe"
        case "arch": "switched: the first image didn't support this model"
        default: "default image"
        }
    }

    static func errorTitle(_ code: String?) -> String {
        switch code {
        case "memory": "Not enough memory for the KV cache"
        case "util_high": "Less free memory than the reserved budget"
        case "arch": "This vLLM image doesn't support the model's architecture"
        case "kernel": "A GPU kernel this setting needs is missing"
        case "bad_arg": "vLLM rejected an argument"
        case "bad_choice": "vLLM rejected an argument value"
        case "tool_parser": "Tool parser not available"
        case "reasoning_parser": "Reasoning parser not available"
        case "remote_code": "The model needs --trust-remote-code"
        case "oom": "Out of memory while loading"
        case "hf_missing": "Model files are missing from the local cache"
        case "port": "Port already in use"
        case "timeout": "Not ready in time"
        case "pull": "Image download failed"
        case "start": "The container could not start"
        case "gone": "The container was removed"
        case "error": "Deploy error"
        default: "vLLM exited"
        }
    }

    static func suggestion(_ e: ModelsDeployError) -> String {
        let i = e.info
        if i?.kind == "memory" {
            let using = i?.using ?? []
            return "Needs about \(i?.needGb?.text ?? "?") GB; \(i?.availGb?.text ?? "?") GB is available."
                + (using.isEmpty ? "" : " Using memory now: \(using.joined(separator: ", ")).")
                + " Stop other models, or lower the context length / turn off multimodal or speculative decoding in the recipe, then deploy again."
        }
        if i?.kind == "arch" || e.code == "arch" {
            return "Download a newer vLLM image (\(i?.image ?? "vllm/vllm-openai:latest")) or set one in the recipe, then deploy again."
        }
        switch e.code {
        case "util_high": return "Free some memory or lower the GPU memory budget in the recipe."
        case "kernel": return "Change the KV-cache precision / quantization in the recipe, or use a newer vLLM image."
        case "oom": return "Free memory (stop other models) and try again."
        case "hf_missing": return "Download the model again — some files are missing."
        case "timeout": return "Check the logs: loading took more than an hour."
        case "pull": return "Check the network and the image name, then try again."
        case "port": return "Stop whatever uses the port and try again."
        case "memory": return "Stop other models, or lower the context length / turn off multimodal or speculative decoding in the recipe, then deploy again."
        default: return "Open Details to see the log, adjust the recipe and deploy again."
        }
    }

    static func fix(_ f: ModelsDeployFix) -> String {
        func pc(_ v: ModelsLooseValue?) -> String { v?.number.map { "\(Int(($0 * 100).rounded()))%" } ?? v?.text ?? "auto" }
        func v(_ x: ModelsLooseValue?) -> String { x?.text ?? "auto" }
        switch f.code {
        case "gpu_mem": return "GPU memory \(pc(f.from)) → \(pc(f.to))"
        case "image": return "image \(shortImage(f.from?.text)) → \(shortImage(f.to?.text))"
        case "hw": return "\(f.flag ?? "") \(v(f.from)) → \(f.to?.text ?? "none") (not available on this GPU)"
        case "drop": return "removed " + (f.flag ?? "") + (f.from?.text.map { " " + $0 } ?? "")
        case "tools": return f.text ?? ""
        case "remote_code": return "added --trust-remote-code"
        case "max_len": return "context \(v(f.from)) → \(v(f.to))"
        case "max_num_seqs": return "max concurrent requests \(v(f.from)) → \(v(f.to))"
        case "kv_dtype": return "KV cache \(v(f.from)) → \(v(f.to))"
        case "tool_parser": return "tool parser \(v(f.from)) → \(v(f.to))"
        default: return "\(f.code ?? "") \(v(f.from)) → \(v(f.to))"
        }
    }
}

// MARK: - 失败原因（红色块：原因 + 一行详情 + 建议）

struct ModelsDeployErrorBox: View {
    let error: ModelsDeployError
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(ModelsDeployText.errorTitle(error.code), systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.red)
            if let d = error.detail, !d.isEmpty {
                Text(d).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(3).truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(d)
            }
            Text(ModelsDeployText.suggestion(error)).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .innerBlock(Color.red.opacity(0.1))
    }
}

// MARK: - 一个部署的进度说明（部署卡片和部署表单共用）

struct ModelsDeployDetail: View {
    let deploy: ModelsDeploy
    /// 表单里：步骤写在第一行（卡片上步骤在标题行的状态里）
    var showStep = false

    var body: some View {
        let d = deploy
        VStack(alignment: .leading, spacing: 7) {
            infoLine(d)
            if d.isActive, let p = d.percent {
                ProgressView(value: Double(min(max(p, 0), 100)), total: 100)
                    .frame(maxWidth: 460)
                    .accessibilityLabel(d.stepTitle)
            }
            let fx = d.visibleFixes
            if !fx.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Auto-Fixed:").foregroundStyle(.secondary)
                    ModelsFlow(spacing: 4) {
                        ForEach(Array(fx.enumerated()), id: \.offset) { _, f in
                            Text(ModelsDeployText.fix(f))
                                .font(.caption)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(.fill.tertiary, in: .capsule)
                        }
                    }
                }
                .font(.callout)
            }
            if d.step == "failed", let e = d.error { ModelsDeployErrorBox(error: e) }
            if let re = d.restoreError {
                ModelsFormMessage(text: "The previous deployment could not be restored. It is stopped as “\(d.oldName ?? "?")”; start or rename it in Containers. \(re)", isError: true)
            } else if d.restored == true && d.step != "ready" {
                Text("The previous deployment was restored.").font(.callout).foregroundStyle(.secondary)
            }
            if let w = d.warnings, !w.isEmpty {
                Text("Ready, with \(w.count) warning(s)").font(.callout).foregroundStyle(.secondary)
                    .help(w.joined(separator: "\n"))
            }
        }
    }

    @ViewBuilder private func infoLine(_ d: ModelsDeploy) -> some View {
        let parts: [String] = [
            showStep ? d.stepTitle : nil,
            d.attempt.flatMap { $0 > 0 ? "Attempt \($0) of \(d.maxAttempts ?? $0)" : nil },
        ].compactMap { $0 }
        if !parts.isEmpty || d.image != nil {
            HStack(spacing: 6) {
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · ")).fontWeight(showStep ? .medium : .regular)
                }
                if let img = d.image {
                    if !parts.isEmpty { Text("·").foregroundStyle(.tertiary) }
                    Text(ModelsDeployText.shortImage(img)).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        .help(img)
                    if let why = d.imageWhy, why != "default" {
                        Text("(\(ModelsDeployText.imageWhy(why)))").foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }
}

/// 简单的换行排列（自动修正的小标签）
struct ModelsFlow: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, w: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing
            row = max(row, sz.height)
            w = max(w, x - spacing)
        }
        return CGSize(width: min(w, maxW), height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            row = max(row, sz.height)
        }
    }
}

// MARK: - 部署卡片：表格下面，每个有进度 / 自动修正 / 失败原因的部署一张

struct ModelsDeployActivity: View {
    @Bindable var store: ModelsStore
    let rows: [ModelsContainer]

    var body: some View {
        let shown = rows.filter(\.hasDeployInfo)
        if !shown.isEmpty {
            VStack(spacing: 10) {
                ForEach(shown) { c in card(c) }
            }
        }
    }

    private func card(_ c: ModelsContainer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(c.modelText).font(.headline).lineLimit(1).truncationMode(.middle).help("\(c.modelText) · \(c.nameText)")
                ModelsContainerStatus(c: c)
                Spacer(minLength: 8)
                actions(c)
            }
            if let d = c.deploy {
                ModelsDeployDetail(deploy: d)
            } else if let p = c.problem {
                ModelsDeployErrorBox(error: p)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }

    /// 和网页版的部署行按钮一致
    @ViewBuilder private func actions(_ c: ModelsContainer) -> some View {
        let d = c.deploy
        HStack(spacing: 6) {
            if d?.isActive == true {
                if let id = c.containerID {
                    Button("Logs") { store.sheet = .logs(.container(id: id, name: c.nameText)) }
                }
                Button("Cancel Deploy…", role: .destructive) { store.deployCancel(c, ask: true) }
            } else if let d, d.step == "failed" || (d.step == "cancelled" && c.containerID == nil) {
                if d.error != nil { Button("Details") { store.showDeployLog(c) } }
                if store.isLocalModel(c.model) {
                    Button("Edit Recipe…") { store.editRecipe(c) }.buttonStyle(.borderedProminent)
                }
                Button("Dismiss") { store.deployCancel(c, ask: false) }
                if c.containerID != nil && !c.isRunning {
                    Button("Remove…", role: .destructive) { store.container(c, "remove") }
                }
            } else if c.problem != nil {
                if store.canRestartWithRecipe(c) {
                    Button("Fix & Redeploy…") { store.restartWithRecipe(c) }.buttonStyle(.borderedProminent)
                        .help("Recreate this deployment from the model's recipe (same port). The model reloads.")
                }
                if let id = c.containerID {
                    Button("Logs") { store.sheet = .logs(.container(id: id, name: c.nameText)) }
                }
            }
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
    }
}
