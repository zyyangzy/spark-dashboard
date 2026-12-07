import SwiftUI

// MARK: - 端口：谁占用着哪个端口、哪些已经有 https 链接；运行中的模型也在里面（服务器端 spark_ports.py）
//
// 转发出来的网址是 https://<Spark>.ts.net:<端口>/，登录了同一个 Tailscale 网络的设备都能直接打开。

@MainActor @Observable
final class PortsStore {
    static let shared = PortsStore()

    struct Port: Identifiable, Equatable {
        let server: String, port: Int, title: String
        let engine, container, url: String?
        let pid: Int?
        let minor, forwarded, canEnd, canForward, down: Bool
        var id: String { "\(server):\(port)" }
        var place: String { server == "local" ? String(localized: "This Spark") : server }

        init(_ j: AgentsJSON) {
            server = j["server"].str ?? "local"; port = Int(j["port"].double ?? 0); title = j["title"].str ?? ""
            engine = j["engine"].str; container = j["container"].str; url = j["url"].str
            pid = j["pid"].double.map { Int($0) }
            minor = j["minor"] == .bool(true); forwarded = j["forwarded"] == .bool(true)
            canEnd = j["can_end"] == .bool(true); canForward = j["can_forward"] == .bool(true)
            down = j["down"] == .bool(true) && j["unknown"] != .bool(true)
        }
    }

    var ports: [Port] = []
    var servers = ["local"]
    var unreachable: [String] = []
    var loaded = false
    var error: String?
    var busy: Set<String> = []

    /// 卡片显示着的时候每 15 秒看一次
    func run() async {
        while !Task.isCancelled { await load(); try? await Task.sleep(for: .seconds(15)) }
    }

    func load(refresh: Bool = false) async {
        do {
            let d = try await AgentsAPI.get("/api/ports" + (refresh ? "?refresh=1" : ""))
            let new = d["ports"].array.map(Port.init)
            if new != ports { ports = new }
            servers = d["servers"].array.compactMap(\.str)
            if case .obj(let e) = d["errors"] { unreachable = e.keys.sorted() }
            loaded = true; error = nil
        } catch is CancellationError {
        } catch { if (error as? URLError)?.code != .cancelled { self.error = error.localizedDescription } }
    }

    @discardableResult
    func forward(_ server: String, _ port: Int) async -> Bool {
        let id = "\(server):\(port)"
        busy.insert(id); defer { busy.remove(id) }
        do {
            let r = try await AgentsAPI.post("/api/ports/forward", ["server": server, "port": port])
            if let u = r["url"].str { Clipboard.copy(u, toast: String(localized: "Link copied")) }
            await load(refresh: true)
            return true
        } catch { Toasts.shared.error(error); return false }
    }

    func stop(_ p: Port) {
        perform(String(localized: "Stopped forwarding port \(String(p.port))")) {
            try await AgentsAPI.post("/api/ports/unforward", ["server": p.server, "port": p.port]); await self.load(refresh: true)
        }
    }

    func end(_ p: Port) {
        var b: [String: Any] = ["server": p.server, "port": p.port]
        if let pid = p.pid { b["pid"] = pid }
        perform(String(localized: "Port \(String(p.port)) is free")) { try await AgentsAPI.post("/api/ports/end", b); await self.load(refresh: true) }
    }
}

struct PortsCard: View {
    @State private var store = PortsStore.shared
    @State private var showSystem = false
    @State private var ending: PortsStore.Port?
    @State private var adding = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        let main = store.ports.filter { !$0.minor }, system = store.ports.filter(\.minor)
        Card(title: "Ports", symbol: "arrow.left.arrow.right") {
            Button("Forward a Port…") { adding = true }.buttonStyle(.link).font(.caption)
        } content: {
            VStack(spacing: 0) {
                if !store.loaded {
                    if let e = store.error { Text(e).font(.callout).foregroundStyle(.secondary).padding(.vertical, 14) }
                    else { ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 14) }
                } else if main.isEmpty { EmptyNote(text: "Nothing is using a port") }
                ForEach(main) { row($0) }
                ForEach(store.unreachable, id: \.self) { n in
                    Text("\(n) can’t be reached").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }
                if !system.isEmpty {
                    Button { withAnimation(.smooth(duration: 0.2)) { showSystem.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).rotationEffect(.degrees(showSystem ? 90 : 0))
                            Text("System & Background")
                            Text(verbatim: "\(system.count)").monospacedDigit().foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .font(.callout).foregroundStyle(.secondary).frame(minHeight: 32).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showSystem ? "Expanded" : "Collapsed")
                    if showSystem { ForEach(system) { row($0) } }
                }
            }
        }
        .task { await store.run() }
        .sheet(isPresented: $adding) { PortForwardSheet() }
        .alert(ending.map { $0.container != nil ? "Stop the container “\($0.container!)”?" : "End “\($0.title)”?" } ?? "",
               isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }), presenting: ending) { p in
            Button(p.container != nil ? "Stop Container" : "End Process", role: .destructive) { store.end(p) }
            Button("Cancel", role: .cancel) {}
        } message: { p in
            Text("It’s using port \(String(p.port)) on \(p.place). Unsaved work in it will be lost.")
        }
    }

    private func row(_ p: PortsStore.Port) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(p.title).lineLimit(1).truncationMode(.middle)
                    if let e = p.engine { Badge(text: e, tint: .accentColor).fixedSize() }
                }
                Text(verbatim: "\(p.port) · \(p.place)" + (p.down ? " · " + String(localized: "Not running") : ""))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if store.busy.contains(p.id) {
                ProgressView().controlSize(.small)
            } else if let s = p.url, let u = URL(string: s) {
                Button("Open") { openURL(u) }.buttonStyle(.pill).help(s)
                Button { Clipboard.copy(s, toast: String(localized: "Link copied")) } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 12, weight: .medium)).frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.08), in: .circle).contentShape(.circle)
                }
                .buttonStyle(.plain).help("Copy Link").accessibilityLabel("Copy Link")
            } else if p.canForward && !p.minor {
                Button("Forward") { Task { await store.forward(p.server, p.port) } }.buttonStyle(.pill)
            }
            if p.forwarded || p.canEnd || (p.canForward && p.minor) {
                RowMoreMenu {
                    if p.canForward && p.minor { Button("Forward", systemImage: "arrow.left.arrow.right") { Task { await store.forward(p.server, p.port) } } }
                    if p.forwarded { Button("Stop Forwarding", systemImage: "xmark.circle") { store.stop(p) } }
                    if p.canEnd { Button(p.container != nil ? "Stop Container…" : "End Process…", systemImage: "stop.circle", role: .destructive) { ending = p } }
                }
            }
        }
        .font(.callout)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }
}

private struct PortForwardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = PortsStore.shared
    @State private var server = "local"
    @State private var port = ""
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Device", selection: $server) {
                        ForEach(store.servers, id: \.self) { Text($0 == "local" ? String(localized: "This Spark") : $0).tag($0) }
                    }
                    TextField("Port", text: $port, prompt: Text(verbatim: "8000"))
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                } footer: {
                    Text("Get an https link that opens on any device signed in to your Tailscale network.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Forward a Port")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Forward") {
                        guard let n = Int(port) else { return }
                        working = true
                        Task { if await store.forward(server, n) { dismiss() }; working = false }
                    }
                    .disabled(working || !(1...65535).contains(Int(port) ?? 0))
                }
            }
        }
        .macFrame(width: 400, height: 240)
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }
}
