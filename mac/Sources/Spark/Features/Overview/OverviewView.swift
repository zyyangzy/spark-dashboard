import SwiftUI
import Charts

/// 概览：布局和网页版一致——
///   GPU · CPU · 内存 · 存储
///   网络 · 服务 + GPU 进程 · 快捷操作
///   远程 GPU
///   运行中的模型 · 运行中的容器
/// 内容层用普通卡片（不用玻璃）；玻璃只在系统的侧边栏和工具栏上。
#if os(macOS)
struct OverviewView: View {
    @Environment(StatsStore.self) private var store
    @Environment(AppState.self) private var app
    @State private var servers = OverviewServers()
    @State private var showShare = false

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                if let s = store.stats {
                    let w = min(geo.size.width, Spark.maxContentWidth) - Spark.pagePadding * 2
                    let wide = w > 1000, medium = w > 680
                    VStack(spacing: Spark.gridSpacing) {
                        EqualRows(columns: wide ? 4 : 2) {
                            GPUCard(stats: s)
                            CPUCard(stats: s)
                            MemoryCard(stats: s)
                            StorageCard(stats: s)
                        }
                        if wide {
                            EqualRows(columns: 3) {
                                NetworkCard(stats: s)
                                VStack(spacing: Spark.gridSpacing) {
                                    ServicesCard(stats: s)
                                    ProcessesCard(stats: s)
                                }
                                QuickActionsCard(stats: s, showShare: $showShare)
                            }
                        } else {
                            // 两列时：网络 + 快捷操作 | 服务 + GPU 进程（不让某张卡独占半行）
                            EqualRows(columns: medium ? 2 : 1) {
                                VStack(spacing: Spark.gridSpacing) {
                                    NetworkCard(stats: s).fixedSize(horizontal: false, vertical: true)
                                    QuickActionsCard(stats: s, showShare: $showShare)
                                }
                                VStack(spacing: Spark.gridSpacing) {
                                    ServicesCard(stats: s).fixedSize(horizontal: false, vertical: true)
                                    ProcessesCard(stats: s)
                                }
                            }
                        }
                        RemoteGPUsCard(servers: servers, open: { app.page = .servers })
                        EqualRows(columns: medium ? 2 : 1) {
                            RunningModelsCard(stats: s, remote: servers.deployments, open: { app.page = .models })
                            ContainersCard(stats: s, open: { app.page = .docker })
                        }
                    }
                    .padding(Spark.pagePadding)
                    .frame(maxWidth: Spark.maxContentWidth)
                    .frame(maxWidth: .infinity)        // 宽窗口里居中，左右留白相等
                } else {
                    ContentUnavailableView {
                        Label(store.error == nil ? "Connecting to Spark…" : "Can't Reach Spark", systemImage: "bolt.horizontal.circle")
                    } description: {
                        Text(store.error ?? SparkAPI.baseURL.absoluteString)
                    } actions: {
                        SettingsLink { Text("Open Settings…") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 400)
                }
            }
            .defaultScrollAnchor(UserDefaults.standard.bool(forKey: "overviewBottom") ? .bottom : .top)   // 调试截图用
        }
        .navigationTitle("Overview")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.refresh(); await servers.load() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh now")
            }
        }
        .sheet(isPresented: $showShare) { ShareSheet() }
        .task { await servers.poll() }
        .onChange(of: app.refreshRequest) { Task { await servers.load() } }
        .focusedSceneValue(\.pageCommands, PageCommands(menu: "Spark", items: [
            PageCommand("Share This Spark…") { showShare = true },
        ]))
    }

    private var subtitle: String {
        guard let s = store.stats else { return "" }
        var parts = [String(localized: "Up \(Fmt.uptime(s.uptime))")]
        if let u = s.updates, u > 0 { parts.append(String(localized: "\(u) updates available")) }
        return parts.joined(separator: " · ")
    }
}
#endif

/// 等高的网格行：每行 columns 个，同一行的卡片一样高（网页版的卡片也是对齐的）
struct EqualRows<Content: View>: View {
    let columns: Int
    @ViewBuilder var content: Content

    var body: some View {
        Group(subviews: content) { subs in
            let rows = stride(from: 0, to: subs.count, by: max(columns, 1)).map { Array(subs[$0..<min($0 + columns, subs.count)]) }
            Grid(alignment: .topLeading, horizontalSpacing: Spark.gridSpacing, verticalSpacing: Spark.gridSpacing) {
                ForEach(rows.indices, id: \.self) { r in
                    GridRow {
                        ForEach(rows[r].indices, id: \.self) { i in
                            rows[r][i]
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                        if rows[r].count < columns {
                            ForEach(0..<(columns - rows[r].count), id: \.self) { _ in Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                        }
                    }
                }
            }
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    var maxY: Double? = nil
    var color: Color = .accentColor

    var body: some View {
        // 从右往左填（最新的点在最右边），像活动监视器
        let off = max(0, 90 - values.count)
        Chart(Array(values.enumerated()).map { ($0.offset + off, $0.element) }, id: \.0) { i, v in
            AreaMark(x: .value("t", i), y: .value("v", v))
                .foregroundStyle(LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                .interpolationMethod(.monotone)
            LineMark(x: .value("t", i), y: .value("v", v))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.6))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartXScale(domain: 0...89)
        .chartYScale(domain: 0...(maxY ?? max(values.max() ?? 1, 1) * 1.15))
        .frame(height: 52)
        .accessibilityHidden(true)
    }
}

private func tempBadge(_ t: Double?) -> some View {
    Group {
        if let t {
            Badge(text: "\(Int(t))°C", tint: t >= 85 ? .red : t >= 70 ? .orange : nil)
        }
    }
}

// MARK: - 第一行

struct GPUCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats
    var body: some View {
        let g = stats.gpu
        Card(title: "GPU", symbol: "cpu") {
            tempBadge(g?.temp)
        } content: {
            BigNumber(value: "\(Int(g?.util ?? 0))", unit: "%")
            Sparkline(values: store.gpuHistory, maxY: 100)
            KV(rows: [
                ("Model", (g?.name ?? "–").replacingOccurrences(of: "NVIDIA ", with: "").components(separatedBy: " (").first ?? "–"),
                ("Power", String(format: "%.1f W", g?.power ?? 0)),
                ("Clock", "\(Int(g?.clock ?? 0)) / \(Int(g?.clockMax ?? 0)) MHz"),
                ("Driver", g?.driver ?? "–"),
            ])
        }
    }
}

struct CPUCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats
    var body: some View {
        let c = stats.cpu
        Card(title: "CPU", symbol: "cpu.fill") {
            tempBadge(c?.temp)
        } content: {
            BigNumber(value: "\(Int(c?.util ?? 0))", unit: "%")
            Sparkline(values: store.cpuHistory, maxY: 100, color: .accentColor)   // 橙色只表示警告
            CoreGrid(cores: c?.cores ?? [])
            KV(rows: [
                ("Load (1/5/15m)", (c?.load ?? []).map { String(format: "%.2f", $0) }.joined(separator: " / ")),
                ("Cores", "\(c?.count ?? 0)"),
            ])
        }
    }
}

struct CoreGrid: View {
    let cores: [Double]
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 10), spacing: 3) {
            ForEach(Array(cores.enumerated()), id: \.offset) { _, v in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(.quaternary.opacity(0.5))
                    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Color.accentColor.gradient)
                        .frame(height: max(0, 16 * min(v, 100) / 100))
                }
                .frame(height: 16)
                .help(String(format: "%.0f%%", v))
            }
        }
        .accessibilityHidden(true)
    }
}

/// 统一内存（签名元素）：各模型 → 其它程序 → 缓存 → 空闲
struct MemoryCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats

    static func color(_ s: StatsStore.Segment, _ i: Int) -> Color {
        switch s.kind {
        case .model: return [Color.accentColor, .teal, .indigo, .cyan, .mint][i % 5]
        case .other: return .gray
        case .free: return .gray.opacity(0.15)
        }
    }

    private func name(_ s: StatsStore.Segment) -> String {
        switch s.kind {
        case .model: s.name
        case .other: String(localized: "Other apps")
        case .free: String(localized: "Available")
        }
    }

    var body: some View {
        let segs = store.memorySegments
        let total = stats.mem?.total ?? 1
        Card(title: "Memory", symbol: "memorychip") {
            Badge(text: String(localized: "CPU + GPU shared"))
        } content: {
            BigNumber(value: Fmt.gb(stats.mem?.used), unit: "/ \(Fmt.gb(stats.mem?.total)) GB")
            GeometryReader { g in
                HStack(spacing: 1.5) {
                    ForEach(Array(segs.enumerated()), id: \.element.id) { i, s in
                        Rectangle()
                            .fill(Self.color(s, i))
                            .frame(width: max(0, g.size.width * s.bytes / total - 1.5))
                            .help("\(name(s)) · \(Fmt.gb(s.bytes)) GB")
                    }
                }
            }
            .frame(height: 12)
            .clipShape(.capsule)
            .animation(.smooth, value: segs.map(\.bytes))
            .accessibilityElement()
            .accessibilityLabel("Memory \(Fmt.gb(stats.mem?.used)) of \(Fmt.gb(stats.mem?.total)) gigabytes used")

            VStack(spacing: 5) {
                ForEach(Array(segs.enumerated()), id: \.element.id) { i, s in
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2.5).fill(Self.color(s, i)).frame(width: 9, height: 9)
                        Text(name(s)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        Text(Fmt.gb(s.bytes) + " GB").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                // 文件缓存已经算在"可用"里（程序要内存时系统会释放），只注明大小
                if let cache = stats.mem?.cached, cache > 0 {
                    HStack(spacing: 7) {
                        Color.clear.frame(width: 9, height: 9)
                        Text("incl. cache")
                        Spacer(minLength: 6)
                        Text(Fmt.gb(cache) + " GB").monospacedDigit()
                    }
                    .foregroundStyle(.tertiary)
                    .help("File cache counted in Available; the system frees it when apps need memory.")
                }
                if let swap = stats.mem?.swapTotal, swap > 0 {
                    HStack {
                        Text("Swap").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Fmt.gb(stats.mem?.swapUsed)) / \(Fmt.gb(swap)) GB").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
        }
    }
}

struct StorageCard: View {
    let stats: Stats
    var body: some View {
        let d = stats.disk
        let frac = (d?.used ?? 0) / max(d?.total ?? 1, 1)
        Card(title: "Storage", symbol: "internaldrive") {
            Badge(text: "\(Int(frac * 100))%", tint: frac > 0.9 ? .red : nil)
        } content: {
            BigNumber(value: String(format: "%.0f", (d?.used ?? 0) / 1_073_741_824), unit: "GB / " + Fmt.diskBytes(d?.total))
            ProgressView(value: frac).tint(frac > 0.9 ? .red : .accentColor)
            KV(rows: [
                ("Read", Fmt.rate(d?.read)),
                ("Write", Fmt.rate(d?.write)),
                ("Free", Fmt.diskBytes((d?.total ?? 0) - (d?.used ?? 0))),
            ])
        }
    }
}

// MARK: - 第二行

struct NetworkCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats
    var body: some View {
        let n = stats.net
        let top = max((store.rxHistory + store.txHistory).max() ?? 1, 50_000) * 1.15
        Card(title: "Network", symbol: "wifi") {
            if n?.internet?.ok == true { StatusLabel(text: String(localized: "Online"), state: .ok).font(.caption) }
            else { StatusLabel(text: String(localized: "Offline"), state: .bad) }
        } content: {
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Down", systemImage: "arrow.down").font(.caption).foregroundStyle(.secondary)
                    Text(Fmt.rate(n?.rx)).font(.title2.weight(.semibold)).fontDesign(.rounded).monospacedDigit()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Label("Up", systemImage: "arrow.up").font(.caption).foregroundStyle(.secondary)
                    Text(Fmt.rate(n?.tx)).font(.title2.weight(.semibold)).fontDesign(.rounded).monospacedDigit()
                }
            }
            ZStack {
                Sparkline(values: store.rxHistory, maxY: top)
                Sparkline(values: store.txHistory, maxY: top, color: .purple)
            }
            KV(rows: [
                ("Wi-Fi", n?.wifi?.ssid ?? n?.dev ?? "–"),
                ("Signal", n?.wifi?.signal.map { "\($0)%" } ?? "–"),
                ("Latency", n?.internet?.latency.map { "\($0) ms" } ?? "–"),
            ])
            if let ts = stats.tailscale {
                HStack(spacing: 10) {
                    AppTile(symbol: "point.3.connected.trianglepath.dotted", color: .indigo, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Tailscale").font(.callout.weight(.medium))
                        Text("\(ts.online ?? 0)/\(ts.peers ?? 0) devices online").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    StatusLabel(text: ts.state == "Running" ? String(localized: "Connected") : (ts.state ?? "–"), state: ts.state == "Running" ? .ok : .off)
                        .font(.caption)
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: Radius.inner, style: .continuous))
            }
        }
    }
}

/// 服务：和网页版一样只放有网页界面的应用，样式是应用图标
struct ServicesCard: View {
    let stats: Stats
    @Environment(\.openURL) private var openURL

    private static let apps: [(key: String, label: String, symbol: String, color: Color, tip: LocalizedStringKey)] = [
        ("webui", "WebUI", "bubble.left.and.bubble.right.fill", Color(red: 0.04, green: 0.52, blue: 1), "Chat with local models"),
        ("jupyter", "Jupyter", "book.closed.fill", Color(red: 1, green: 0.58, blue: 0), "PyTorch + CUDA notebooks"),
        ("code", "VS Code", "chevron.left.forwardslash.chevron.right", Color(red: 0.35, green: 0.34, blue: 0.84), "VS Code in the browser"),
    ]

    var body: some View {
        Card(title: "Services", symbol: "square.stack.3d.up") {
            HStack(alignment: .top, spacing: 8) {
                ForEach(Self.apps, id: \.key) { app in
                    let svc = stats.services?.first { $0.open == app.key }
                    let ok = svc?.ok == true
                    Button {
                        if let u = SparkAPI.serviceURL(app.key) { openURL(u) }
                    } label: {
                        VStack(spacing: 6) {
                            ServiceIcon(key: app.key, size: 48)
                                .saturation(ok ? 1 : 0)
                                .opacity(ok ? 1 : 0.55)
                                .overlay(alignment: .bottomTrailing) {
                                    StatusDot(state: ok ? .ok : .bad, size: 10)
                                        .padding(2)
                                        .background(Circle().fill(.primary.opacity(0.1)))
                                        .offset(x: 4, y: 4)
                                }
                            Text(app.label).font(.callout.weight(.medium))
                            Text(ok ? "Running" : svc?.installed == false ? "Not Installed" : "Not Running")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(svc == nil || (!ok && svc?.installed == false))
                    .help(app.tip)
                }
            }
        }
    }
}

struct ProcessesCard: View {
    let stats: Stats
    @State private var confirm: Stats.GPUApp?

    var body: some View {
        let apps = (stats.gpu?.apps ?? []).sorted { ($0.memMib ?? 0) > ($1.memMib ?? 0) }
        let containers = stats.containers ?? []
        Card(title: "GPU Processes", symbol: "list.bullet") {
            if apps.isEmpty {
                EmptyNote(text: "No processes on the GPU")
            }
            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.id) { i, a in
                    let cname = a.container.flatMap { cid in containers.first { $0.id.hasPrefix(cid) || cid.hasPrefix($0.id) }?.name }
                    if i > 0 { Divider() }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(cname ?? a.name ?? "–").lineLimit(1)
                            Text("\(a.name ?? "") · PID \(a.pid ?? "–") · \(String(format: "%.1f GB", (a.memMib ?? 0) / 1024))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button(cname != nil ? "Stop Container" : "End") { confirm = a }
                            .controlSize(.small)
                            .disabled(stats.desktop?.control == false && cname == nil)
                    }
                    .font(.callout)
                    .padding(.vertical, 7)
                }
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { a in
            Button(a.container != nil ? "Stop Container" : "End Process", role: .destructive) {
                perform(a.container != nil ? String(localized: "Container stopped") : String(localized: "Process ended")) {
                    try await SparkAPI.post("/api/gpu/kill", ["pid": a.pid ?? ""])
                    try? await Task.sleep(for: .seconds(1.5))
                    await StatsStore.shared.refresh()
                }
            }
        } message: { a in
            Text(a.container != nil ? "This frees its GPU memory." : "It gets SIGTERM, then SIGKILL after 5 seconds.")
        }
    }

    private var confirmTitle: String {
        guard let a = confirm else { return "" }
        let cname = a.container.flatMap { cid in (stats.containers ?? []).first { $0.id.hasPrefix(cid) }?.name }
        return cname.map { String(localized: "Stop the container \($0)?") } ?? String(localized: "End \(a.name ?? "") (PID \(a.pid ?? ""))?")
    }
}

/// 快捷操作：和网页版一样——桌面 / 屏幕 / GPU 满功率 三个开关，分享，重启 / 关机
struct QuickActionsCard: View {
    let stats: Stats
    @Binding var showShare: Bool
    @State private var ask: Ask?

    enum Ask: Identifiable { case reboot, poweroff, desktopOff; var id: Self { self } }   // 重启 / 关机 / 关桌面要确认（会丢未保存的工作），其他快捷操作直接执行

    var body: some View {
        let d = stats.desktop, sc = stats.screen, bo = stats.boost
        let ctl = d?.control == true
        Card(title: "Quick Actions", symbol: "bolt") {
            VStack(spacing: 0) {
                row(symbol: "display", color: .blue, title: "Desktop",
                    sub: d?.active == true ? "On — lid opens to the GNOME desktop" : "Off — lid opens to a command-line login",
                    isOn: Binding(get: { d?.active == true }, set: { on in
                        if on { system("desktop-on", String(localized: "Desktop turned on")) } else { ask = .desktopOff }
                    }), enabled: ctl)
                Divider().padding(.leading, 46)
                row(symbol: "sun.max.fill", color: .orange, title: "Screen",
                    sub: sc?.off == true ? "Off — stays dark even with the lid open" : "On — closing the lid still turns it off",
                    isOn: Binding(get: { sc?.off != true }, set: { on in
                        perform(on ? String(localized: "Screen turned on") : String(localized: "Screen turned off")) {
                            try await SparkAPI.post("/api/screen", ["off": !on]); await refreshSoon()
                        }
                    }), enabled: sc?.service != false)
                Divider().padding(.leading, 46)
                row(symbol: "bolt.fill", color: .pink, title: "GPU Full Power", sub: boostDesc(bo),
                    isOn: Binding(get: { bo?.on == true && bo?.service == true }, set: { on in
                        perform(on ? String(localized: "GPU full power on") : String(localized: "GPU full power off")) {
                            try await SparkAPI.post("/api/boost", ["on": on]); await refreshSoon()
                        }
                    }), enabled: bo?.service == true)
                .help("HP firmware lowers the SoC power limit from 80 W to 45 W after about 2 minutes of load. This keeps it at about 80 W (pauses at 95 °C).")
                Divider().padding(.leading, 46)
                Button { showShare = true } label: {
                    HStack(spacing: 12) {
                        AppTile(symbol: "globe", color: .green, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Share").font(.callout.weight(.medium))
                            Text("Share this Spark through a temporary public link").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 9)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: Radius.inner, style: .continuous))

            // 电源：重启 / 关机两个按钮并排（和网页一致），点了还要确认
            HStack(spacing: 8) {
                Button { ask = .reboot } label: {
                    Label("Restart", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
                }
                .help("Restart the Spark")
                Button(role: .destructive) { ask = .poweroff } label: {
                    Label("Shut Down", systemImage: "power").frame(maxWidth: .infinity)
                }
                .foregroundStyle(.red)
                .help("Shut down the Spark")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(!ctl)
            if !ctl {
                Text("To enable these controls, run install-power-control.sh once on the Spark.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog(askTitle, isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { a in
            switch a {
            case .reboot:
                Button("Restart", role: .destructive) { system("reboot", String(localized: "Restarting…")) }
            case .poweroff:
                Button("Shut Down", role: .destructive) { system("poweroff", String(localized: "Shutting down…")) }
            case .desktopOff:
                Button("Turn Off Desktop", role: .destructive) { system("desktop-off", String(localized: "Desktop turned off")) }
            }
        } message: { a in
            switch a {
            case .reboot: Text("The Spark restarts now. Running models and chats stop.")
            case .poweroff: Text("You will need physical access to turn it back on.")
            case .desktopOff: Text("The GNOME session closes (unsaved work is lost) and the screen switches to a command-line login. This frees the GPU memory the desktop uses.")
            }
        }
    }

    private var askTitle: String {
        switch ask {
        case .reboot: String(localized: "Restart the Spark now?")
        case .poweroff: String(localized: "Shut down the Spark now?")
        case .desktopOff: String(localized: "Turn off the desktop?")
        case nil: ""
        }
    }

    private func system(_ action: String, _ done: String) {
        perform(done) { try await SparkAPI.post("/api/system", ["action": action]); await refreshSoon(2.5) }
    }

    private func refreshSoon(_ s: Double = 1.2) async {
        try? await Task.sleep(for: .seconds(s))
        await StatsStore.shared.refresh()
    }

    private func boostDesc(_ b: Stats.Boost?) -> LocalizedStringKey {
        guard let b, b.service == true else { return "The spark-pl1d service is not running" }
        let pl = Int(b.pl1W ?? 0), soc = Int(b.socC ?? 0)
        if b.on != true { return "Off — firmware lowers the limit to 45 W under load (now \(pl) W)" }
        if b.action == "hot" { return "Paused — SoC \(soc) °C, firmware is cooling it" }
        return "On — power limit \(pl) W · SoC \(soc) °C"
    }

    private func row(symbol: String, color: Color, title: LocalizedStringKey, sub: LocalizedStringKey, isOn: Binding<Bool>, enabled: Bool) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 12) {
                AppTile(symbol: symbol, color: color, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.medium))
                    Text(sub).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .disabled(!enabled)
        .padding(.vertical, 9)
    }
}

// MARK: - 远程 GPU

struct OverviewRemoteServer: Decodable, Identifiable {
    var name: String
    var user: String?
    var online: Bool?
    var error: String?
    var gpus: [GPU]?
    var available: Int?
    var mine: Int?
    var total: Int?
    var id: String { name }

    struct GPU: Decodable, Identifiable {
        var index: Int
        var name: String?
        var memTotal: Double?
        var memUsed: Double?
        var util: Double?
        var temp: Double?
        var status: String?
        var users: [String]?
        var id: Int { index }
    }
}

struct OverviewDeployment: Decodable, Identifiable {
    var model: String?
    var engine: String?
    var server: String?
    var lport: Int?
    var ready: Bool?
    var id: String { "\(server ?? "")-\(model ?? "")-\(lport ?? 0)" }
}

@MainActor @Observable
final class OverviewServers {
    var list: [OverviewRemoteServer]?
    var deployments: [OverviewDeployment] = []

    func load() async {
        async let l: [OverviewRemoteServer]? = try? SparkAPI.get("/api/servers")
        async let d: [OverviewDeployment]? = try? SparkAPI.get("/api/remote")
        if let l = await l { list = l }
        if let d = await d { deployments = d }
    }

    func poll() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .seconds(15))
        }
    }
}

struct RemoteGPUsCard: View {
    let servers: OverviewServers
    var open: () -> Void
    static let mine = Color.purple

    var body: some View {
        Card(title: "Remote GPUs", symbol: "server.rack") {
            HStack(spacing: 12) {
                legend(.green, "Available")
                legend(Self.mine, "Mine")
                legend(.red, "In Use")
                Button("Manage", action: open).buttonStyle(.link)
            }
            .font(.caption)
        } content: {
            if let list = servers.list {
                if list.isEmpty {
                    HStack {
                        Text("No servers yet.").foregroundStyle(.secondary)
                        Button("Add Server…", action: open)
                    }
                    .font(.callout)
                }
                ForEach(list) { sv in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(sv.name).font(.callout.weight(.semibold))
                            if sv.online == true {
                                StatusLabel(text: String(localized: "Online"), state: .ok).font(.caption)
                            } else if sv.online == false {
                                StatusLabel(text: String(localized: "Offline"), state: .bad).font(.caption)
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                            if let t = sv.total, t > 0 {
                                Badge(text: String(localized: "\(sv.available ?? 0)/\(t) available"), tint: .green)
                                if let m = sv.mine, m > 0 { Badge(text: String(localized: "\(m) mine"), tint: Self.mine) }
                            }
                            Spacer()
                        }
                        if let gpus = sv.gpus, !gpus.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: 10)], spacing: 10) {
                                ForEach(gpus) { g in GPUTile(gpu: g, me: sv.user) }
                            }
                        } else {
                            Text(sv.error ?? String(localized: "No GPUs found")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }

    private func legend(_ c: Color, _ t: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 8, height: 8)
            Text(t).foregroundStyle(.secondary)
        }
    }
}

struct GPUTile: View {
    let gpu: OverviewRemoteServer.GPU
    let me: String?

    private var color: Color {
        switch gpu.status {
        case "available": .green
        case "mine", "shared": RemoteGPUsCard.mine
        case "busy": .red
        default: .secondary
        }
    }
    private var label: LocalizedStringKey {
        switch gpu.status {
        case "available": "Available"
        case "mine": "Mine"
        case "shared": "Mine + Others"
        case "busy": "In Use"
        default: "Unknown"
        }
    }

    var body: some View {
        let frac = (gpu.memUsed ?? 0) / max(gpu.memTotal ?? 1, 1)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("GPU \(gpu.index)").font(.callout.weight(.semibold))
                Spacer()
                Text(label).font(.caption2.weight(.semibold)).foregroundStyle(color)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(color.opacity(0.14), in: .capsule)
            }
            Text(gpu.name ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            ProgressView(value: frac).tint(color)
            HStack {
                Text(String(format: "%.1f / %.0f GB", (gpu.memUsed ?? 0) / 1024, (gpu.memTotal ?? 0) / 1024))
                Spacer()
                Text("\(Int(gpu.util ?? 0))% · \(gpu.temp.map { "\(Int($0))" } ?? "–")°C")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            let users = gpu.users ?? []
            Text(users.isEmpty ? " " : users.joined(separator: ", "))
                .font(.caption2).foregroundStyle(users.contains(me ?? "\u{0}") ? RemoteGPUsCard.mine : .secondary)
                .lineLimit(1)
        }
        .padding(10)
        .background(color.opacity(0.06), in: .rect(cornerRadius: Radius.inner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous).strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

// MARK: - 最后一行

struct RunningModelsCard: View {
    let stats: Stats
    let remote: [OverviewDeployment]
    var open: () -> Void

    var body: some View {
        let ollama = stats.modelsLoaded ?? []
        let local = stats.vllm ?? []
        let rem = remote.filter { $0.ready == true }
        Card(title: "Running Models", symbol: "cube.transparent") {
            Button("Manage", action: open).buttonStyle(.link).font(.caption)
        } content: {
            if ollama.isEmpty && local.isEmpty && rem.isEmpty {
                EmptyNote(text: "No models running")
            }
            VStack(spacing: 0) {
                ForEach(ollama) { m in
                    modelRow(m.name, engine: "Ollama", trailing: m.size.map { Fmt.gb($0) + " GB" } ?? "", ports: [])
                }
                ForEach(Array(local.enumerated()), id: \.offset) { _, m in
                    modelRow(m.model ?? m.name ?? "–", engine: m.engine == "tensorfold" ? "TensorFold" : "vLLM", trailing: "", ports: m.ports ?? [])
                }
                ForEach(rem) { r in
                    modelRow(r.model ?? "–", engine: r.engine == "vllm" ? "vLLM" : "Ollama", server: r.server, trailing: "", ports: r.lport.map { [$0] } ?? [])
                }
            }
        }
    }

    private func modelRow(_ name: String, engine: String, server: String? = nil, trailing: String, ports: [Int]) -> some View {
        HStack(spacing: 8) {
            StatusDot(state: .ok)
            Text(name).lineLimit(1).truncationMode(.middle)
            Badge(text: engine, tint: .accentColor)
            if let server { Badge(text: "@ \(server)", tint: RemoteGPUsCard.mine) }
            Spacer(minLength: 8)
            if !trailing.isEmpty { Text(trailing).foregroundStyle(.secondary).monospacedDigit() }
            PortBadges(ports: ports)
        }
        .font(.callout)
        .padding(.vertical, 6)
    }
}

/// 端口：这些服务只在 Spark 本机监听，所以显示端口并能复制本机地址（和网页版的端口按钮对应）
/// Overview 的容器卡片和 Docker 列表共用
struct PortBadges: View {
    let ports: [Int]
    var dimmed = false
    var body: some View {
        ForEach(ports, id: \.self) { p in
            Menu {
                Button("Copy \(SparkAPI.localEndpoint(p))") { DockerAPI.copyEndpoint(p) }
            } label: {
                Text(verbatim: ":\(p)").monospacedDigit()
            }
            .menuStyle(.button)
            .buttonStyle(.pill)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(dimmed ? .secondary : .primary)
            .help("Port \(String(p)) on the Spark (localhost only)")
        }
    }
}

struct ContainersCard: View {
    let stats: Stats
    var open: () -> Void
    static let limit = 12
    var body: some View {
        let running = (stats.containers ?? []).filter { $0.state == "running" }
        Card(title: "Running Containers", symbol: "shippingbox") {
            Button("Manage", action: open).buttonStyle(.link).font(.caption)
        } content: {
            if running.isEmpty { EmptyNote(text: "No running containers") }
            VStack(spacing: 0) {
                // 只列前 12 个，剩下的给个数（完整列表在 Docker 页），和网页版一致
                ForEach(running.prefix(Self.limit)) { c in
                    HStack(spacing: 8) {
                        StatusDot(state: .ok)
                        Text(c.name ?? c.id).lineLimit(1)
                        Text(c.image ?? "").font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        PortBadges(ports: c.ports ?? [])
                    }
                    .font(.callout)
                    .padding(.vertical, 6)
                }
                if running.count > Self.limit {
                    Button("\(running.count - Self.limit) More", action: open)
                        .buttonStyle(.link)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                        .help("Show all containers")
                }
            }
        }
    }
}
