import SwiftUI

/// Ollama：已安装的模型、服务器上的 Ollama 部署、在 ollama.com 上发现模型
struct ModelsOllamaPane: View {
    @Bindable var store: ModelsStore
    @Environment(\.openURL) private var openURL
    @State private var sort = [KeyPathComparator(\ModelsOllamaModel.name)]
    @State private var selection: Set<String> = []

    var body: some View {
        if let s = store.ollamaStuck {
            ModelsCallout(symbol: "hourglass", title: "Ollama Is Loading a Model",
                          message: String(format: "%.1f GB is on the GPU so far. If this takes long, memory is probably too tight — stop it.", s.gb)) {
                Button("Stop Loading…") { store.stopOllamaRunner(s.pid) }
            }
        }

        installed

        if store.hasServers || !store.remote(for: "ollama").isEmpty {
            ModelsRemoteSection(store: store, engine: "ollama")
        }

        ModelsOllamaDiscover(store: store)
    }

    private var installed: some View {
        let rows = store.ollama.sorted(using: sort)
        let loaded = store.ollama.filter(\.isLoaded).count
        return ModelsSection(title: "Installed", count: rows.count) {
            if loaded > 0 {
                Text("\(loaded) Loaded").font(.callout).foregroundStyle(.secondary)
            }
        } content: {
            ModelsTableBox(rows: rows.count, empty: store.ollamaError ?? (store.ollamaLoaded ? "No models yet — search ollama.com below to download one" : "Loading…")) {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Model", value: \.name) { m in
                        Text(m.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(m.name)
                    }
                    .width(min: 160, ideal: 260)
                    TableColumn("Family", value: \.familyText) { m in
                        Text(m.family ?? "–").foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 90)
                    TableColumn("Parameters", value: \.paramsText) { m in
                        Text(m.params ?? "–").monospacedDigit()
                    }
                    .width(min: 60, ideal: 90)
                    TableColumn("Quantization", value: \.quantText) { m in
                        Text(m.quant ?? "–").font(.callout.monospaced()).foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 100)
                    TableColumn("Size", value: \.sizeValue) { m in
                        Text(ModelsFmt.size(m.size)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Status", value: \.loadedRank) { m in
                        if store.busyOllama.contains(m.name) {
                            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Working…").foregroundStyle(.secondary) }.font(.callout)
                        } else if m.isLoaded {
                            StatusLabel(text: "Loaded", state: .ok)
                        } else {
                            StatusLabel(text: "Not Loaded", state: .off)
                        }
                    }
                    .width(min: 90, ideal: 110)
                    TableColumn("") { m in
                        HStack(spacing: 6) {
                            Button(m.isLoaded ? "Unload" : "Load") { toggle(m) }
                                .disabled(store.busyOllama.contains(m.name))
                            ModelsMoreMenu { menu(m) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 100, ideal: 110, max: 130)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let m = store.ollama.first(where: { ids.contains($0.name) }) {
                        Button(m.isLoaded ? "Unload" : "Load") { toggle(m) }
                        Divider()
                        menu(m)
                    }
                } primaryAction: { ids in
                    if let m = store.ollama.first(where: { ids.contains($0.name) }) { chat(m.name) }
                }
            }
        }
    }

    private func toggle(_ m: ModelsOllamaModel) {
        m.isLoaded ? store.ollamaUnload(m.name) : store.ollamaLoad(m.name)
    }

    private func chat(_ name: String) {
        if let u = ModelsLinks.chat(model: name) { openURL(u) }
    }

    @ViewBuilder private func menu(_ m: ModelsOllamaModel) -> some View {
        Button("Chat in Open WebUI") { chat(m.name) }
        Button("Copy Name") { modelsCopy(m.name) }
        Divider()
        Button("Delete…", role: .destructive) { store.ollamaDelete(m.name) }
    }
}

/// ollama.com 搜索结果（工具栏的搜索框驱动；空搜索显示热门）
struct ModelsOllamaDiscover: View {
    @Bindable var store: ModelsStore
    @Environment(\.openURL) private var openURL
    @State private var sort: [KeyPathComparator<ModelsOllamaResult>] = []
    @State private var selection: Set<String> = []

    var body: some View {
        let rows = store.ollamaResults.sorted(using: sort)
        let q = store.query(.ollama)
        ModelsSection(title: q.isEmpty ? "Popular on ollama.com" : "Results on ollama.com") {
            if store.searching.contains(.ollama) { ProgressView().controlSize(.small) }
            Link(destination: URL(string: "https://ollama.com/search")!) {
                Label("ollama.com", systemImage: "arrow.up.right.square")
            }
            .font(.callout)
        } content: {
            ModelsTableBox(rows: rows.count, maxRows: 14,
                           empty: store.searchError[.ollama] ?? (store.searching.contains(.ollama) ? "Searching…" : "No results")) {
                Table(rows, selection: $selection, sortOrder: $sort) {
                    TableColumn("Model", value: \.name) { r in
                        Text(r.name).fontWeight(.medium).lineLimit(1)
                    }
                    .width(min: 120, ideal: 170)
                    TableColumn("Description") { r in
                        Text(r.desc ?? "").foregroundStyle(.secondary).lineLimit(1).help(r.desc ?? "")
                    }
                    .width(min: 160, ideal: 360)
                    TableColumn("Capabilities") { r in
                        Text((r.caps ?? []).map(\.capitalized).joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .width(min: 80, ideal: 150)
                    TableColumn("Sizes") { r in
                        let installed = store.installedOllama
                        Text((r.sizes ?? []).map { installed.contains("\(r.name):\($0)") ? "\($0) ✓" : $0 }.joined(separator: " · "))
                            .font(.callout.monospaced()).lineLimit(1).help((r.sizes ?? []).joined(separator: ", "))
                    }
                    .width(min: 70, ideal: 160)
                    TableColumn("Downloads", value: \.downloadsValue) { r in
                        Text(ModelsFmt.compact(r.downloads)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Updated") { r in
                        Text(r.updated.map { "\($0) ago" } ?? "–").foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("") { r in
                        HStack(spacing: 6) {
                            Button("Download…") { store.sheet = .ollamaDownload(r.name) }
                            ModelsMoreMenu { menu(r) }
                        }
                        .controlSize(.small).buttonStyle(.bordered)
                    }
                    .width(min: 110, ideal: 120, max: 140)
                    .alignment(.trailing)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let r = rows.first(where: { ids.contains($0.name) }) {
                        Button("Download…") { store.sheet = .ollamaDownload(r.name) }
                        Divider()
                        menu(r)
                    }
                } primaryAction: { ids in
                    if let id = ids.first { store.sheet = .ollamaDownload(id) }
                }
            }
            if store.ollamaMore {
                HStack {
                    Spacer()
                    Button("Load More") { Task { await store.search(.ollama, more: true) } }
                        .disabled(store.searching.contains(.ollama))
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder private func menu(_ r: ModelsOllamaResult) -> some View {
        if store.hasServers {
            Button("Deploy on Server…") { store.sheet = .remoteDeploy(engine: "ollama", model: r.name) }
        }
        Button("Open on ollama.com") { if let u = ModelsLinks.ollamaLibrary(r.name) { openURL(u) } }
    }
}
