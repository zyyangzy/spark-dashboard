import SwiftUI

/// Ollama：已安装的模型、服务器上的 Ollama 部署、在 ollama.com 上发现模型
struct ModelsOllamaPane: View {
    @Bindable var store: ModelsStore
    var searchFocus: FocusState<Bool>.Binding? = nil
    @Environment(\.openURL) private var openURL
    @State private var sort = [KeyPathComparator(\ModelsOllamaModel.name)]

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

        ModelsOllamaDiscover(store: store, searchFocus: searchFocus).id("search")
    }

    private var installed: some View {
        let rows = store.ollama.sorted(using: sort)
        let loaded = store.ollama.filter(\.isLoaded).count
        return ModelsSection(title: "Installed", symbol: "internaldrive", count: rows.count) {
            if loaded > 0 {
                Text("\(loaded) Loaded").font(.callout).foregroundStyle(.secondary)
            }
        } content: {
            RowList(items: rows, empty: store.ollamaError ?? (store.ollamaLoaded ? "No models yet — search ollama.com below to download one" : "Loading…")) { m in
                ListRow(onDoubleClick: { chat(m.name) }) {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(m.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(m.name)
                                if let f = m.family { TagChip(text: f) }
                            }
                            HStack(spacing: 12) {
                                if let p = m.params { Text(p) }
                                if let q = m.quant { Text(q).font(.callout.monospaced()) }
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Text(ModelsFmt.size(m.size)).monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                        Group {
                            if store.busyOllama.contains(m.name) {
                                HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Working…").foregroundStyle(.secondary) }.font(.callout)
                            } else if m.isLoaded {
                                StatusLabel(text: "Loaded", state: .ok)
                            } else {
                                StatusLabel(text: "Not Loaded", state: .off)
                            }
                        }
                        .frame(width: 110, alignment: .leading)
                        HStack(spacing: 6) {
                            Button(m.isLoaded ? "Unload" : "Load") { toggle(m) }
                                .buttonStyle(.pill)
                                .disabled(store.busyOllama.contains(m.name))
                            ModelsMoreMenu { menu(m) }
                        }
                    }
                }
                .contextMenu {
                    Button(m.isLoaded ? "Unload" : "Load") { toggle(m) }
                    Divider()
                    menu(m)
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
    var searchFocus: FocusState<Bool>.Binding? = nil
    @Environment(\.openURL) private var openURL

    var body: some View {
        let rows = store.ollamaResults
        let installed = store.installedOllama
        ModelsSection(title: "Search ollama.com", symbol: "magnifyingglass") {
            CardLink(title: "ollama.com", url: URL(string: "https://ollama.com/search")!)
        } content: {
            InlineSearchField(prompt: "Search models, e.g. qwen, llama, gemma, deepseek…", text: store.queryBinding(.ollama),
                              focus: searchFocus, busy: store.searching.contains(.ollama))
            RowList(items: rows, empty: store.searchError[.ollama] ?? (store.searching.contains(.ollama) ? "Searching…" : "No results")) { r in
                ListRow(onDoubleClick: { store.sheet = .ollamaDownload(r.name) }) {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(r.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                ForEach(r.caps ?? [], id: \.self) { TagChip(text: $0, tint: .accentColor) }
                            }
                            if let d = r.desc, !d.isEmpty {
                                Text(d).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(d)
                            }
                            HStack(spacing: 8) {
                                // 每个尺寸一个小按钮：点一下直接下载这个尺寸；已安装的打勾
                                ForEach(r.sizes ?? [], id: \.self) { sz in
                                    let have = installed.contains("\(r.name):\(sz)")
                                    Button { store.sheet = .ollamaDownload("\(r.name):\(sz)") } label: {
                                        Label(sz, systemImage: have ? "checkmark" : "arrow.down")
                                    }
                                    .buttonStyle(.pill)
                                    .controlSize(.small)
                                    .help(have ? "\(r.name):\(sz) is installed" : "Download \(r.name):\(sz)")
                                }
                                MetaItem(symbol: "arrow.down", text: ModelsFmt.compact(r.downloads))
                                if let t = r.tags { Text("\(t) tags") }
                                if let u = r.updated { MetaItem(symbol: "clock", text: u) }
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        HStack(spacing: 6) {
                            Button("Download…") { store.sheet = .ollamaDownload(r.name) }.buttonStyle(.pill)
                            ModelsMoreMenu { menu(r) }
                        }
                    }
                }
                .contextMenu {
                    Button("Download…") { store.sheet = .ollamaDownload(r.name) }
                    Divider()
                    menu(r)
                }
            }
            if store.ollamaMore {
                Button("Load More") { Task { await store.search(.ollama, more: true) } }
                    .buttonStyle(.pill)
                    .disabled(store.searching.contains(.ollama))
                    .frame(maxWidth: .infinity)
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
