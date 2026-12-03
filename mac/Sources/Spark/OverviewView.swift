import SwiftUI
import Charts

/// 概览：内容层用普通卡片（不用玻璃）；玻璃只在系统的侧边栏和工具栏上。
struct OverviewView: View {
    @Environment(StatsStore.self) private var store
    var open: (Page) -> Void

    private let columns = [GridItem(.adaptive(minimum: 280, maximum: 520), spacing: 16, alignment: .top)]

    var body: some View {
        ScrollView {
            if let s = store.stats {
                VStack(spacing: 16) {
                    MemoryCard(stats: s)
                    LazyVGrid(columns: columns, spacing: 16) {
                        GPUCard(stats: s)
                        CPUCard(stats: s)
                        NetworkCard(stats: s)
                        StorageCard(stats: s)
                        ServicesCard(stats: s, open: open)
                        ProcessesCard(stats: s)
                        ContainersCard(stats: s, open: open)
                    }
                }
                .padding(20)
            } else {
                ContentUnavailableView {
                    Label(store.error == nil ? "Connecting to Spark…" : "Can't reach Spark", systemImage: "bolt.horizontal.circle")
                } description: {
                    Text(store.error ?? SparkAPI.baseURL.absoluteString)
                } actions: {
                    SettingsLink { Text("Open Settings…") }
                }
                .frame(maxWidth: .infinity, minHeight: 400)
            }
        }
        .navigationTitle("Overview")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh now")
            }
        }
    }

    private var subtitle: String {
        guard let s = store.stats else { return "" }
        var parts = ["Up " + Fmt.uptime(s.uptime)]
        if let u = s.updates, u > 0 { parts.append("\(u) updates available") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 卡片外壳

struct Card<Content: View, Accessory: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(.tint)
                    .font(.body.weight(.medium))
                    .accessibilityHidden(true)
                Text(title).font(.headline)
                Spacer()
                accessory
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
    }
}

extension Card where Accessory == EmptyView {
    init(title: LocalizedStringKey, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.accessory = EmptyView()
        self.content = content()
    }
}

struct Badge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: .capsule)
    }
}

struct BigNumber: View {
    let value: String
    let unit: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value).font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText())
            Text(unit).font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct KV: View {
    let rows: [(LocalizedStringKey, String)]
    var body: some View {
        Grid(alignment: .leading, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                GridRow {
                    Text(r.0).foregroundStyle(.secondary)
                    Text(r.1).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.callout)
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

// MARK: - 统一内存（签名元素）

struct MemoryCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats

    private func color(_ s: StatsStore.Segment, _ i: Int) -> Color {
        switch s.kind {
        case .model: return [Color.accentColor, .teal, .indigo, .cyan, .mint][i % 5]
        case .other: return .gray
        case .cache: return .gray.opacity(0.45)
        case .free: return .gray.opacity(0.15)
        }
    }

    var body: some View {
        let segs = store.memorySegments
        let total = stats.mem?.total ?? 1
        Card(title: "Unified memory", symbol: "memorychip") {
            Badge(text: String(localized: "CPU + GPU shared"))
        } content: {
            HStack(alignment: .firstTextBaseline) {
                BigNumber(value: Fmt.gb(stats.mem?.used), unit: "/ \(Fmt.gb(stats.mem?.total)) GB")
                Spacer()
                Text("Swap \(Fmt.gb(stats.mem?.swapUsed)) / \(Fmt.gb(stats.mem?.swapTotal)) GB")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(Array(segs.enumerated()), id: \.element.id) { i, s in
                        Rectangle()
                            .fill(color(s, i))
                            .frame(width: max(0, g.size.width * s.bytes / total - 2))
                            .help("\(s.name) · \(Fmt.gb(s.bytes)) GB")
                    }
                }
            }
            .frame(height: 14)
            .clipShape(.capsule)
            .animation(.smooth, value: segs.map(\.bytes))
            .accessibilityElement()
            .accessibilityLabel("Memory \(Fmt.gb(stats.mem?.used)) of \(Fmt.gb(stats.mem?.total)) gigabytes used")

            FlowLegend(items: segs.enumerated().map { i, s in (s.kind == .other ? String(localized: "Other apps") : s.kind == .cache ? String(localized: "Cache") : s.kind == .free ? String(localized: "Free") : s.name, Fmt.gb(s.bytes) + " GB", color(s, i)) })
        }
    }
}

struct FlowLegend: View {
    let items: [(String, String, Color)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 18, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 2.5).fill(it.2).frame(width: 9, height: 9)
                    Text(it.0).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(it.1).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }
}

// MARK: - 其它卡片

struct GPUCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats
    var body: some View {
        let g = stats.gpu
        Card(title: "GPU", symbol: "cpu") {
            if let t = g?.temp { Badge(text: "\(Int(t))°C") }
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
            if let t = c?.temp { Badge(text: "\(Int(t))°C") }
        } content: {
            BigNumber(value: "\(Int(c?.util ?? 0))", unit: "%")
            Sparkline(values: store.cpuHistory, maxY: 100, color: .orange)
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
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 10), spacing: 4) {
            ForEach(Array(cores.enumerated()), id: \.offset) { _, v in
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5))
                    RoundedRectangle(cornerRadius: 3).fill(Color.orange.gradient)
                        .frame(height: max(0, 18 * min(v, 100) / 100))
                }
                .frame(height: 18)
            }
        }
        .accessibilityHidden(true)
    }
}

struct NetworkCard: View {
    @Environment(StatsStore.self) private var store
    let stats: Stats
    var body: some View {
        let n = stats.net
        Card(title: "Network", symbol: "wifi") {
            if n?.internet?.ok == true { Label("Online", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .green)) }
            else { Label("Offline", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .red)) }
        } content: {
            HStack(spacing: 24) {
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
                Sparkline(values: store.rxHistory, maxY: max((store.rxHistory + store.txHistory).max() ?? 1, 50_000) * 1.15)
                Sparkline(values: store.txHistory, maxY: max((store.rxHistory + store.txHistory).max() ?? 1, 50_000) * 1.15, color: .purple)
            }
            KV(rows: [
                ("Wi-Fi", n?.wifi?.ssid ?? n?.dev ?? "–"),
                ("Signal", n?.wifi?.signal.map { "\($0)%" } ?? "–"),
                ("Latency", n?.internet?.latency.map { "\($0) ms" } ?? "–"),
                ("Tailscale", stats.tailscale.map { "\($0.state ?? "–") · \($0.online ?? 0)/\($0.peers ?? 0)" } ?? "–"),
            ])
        }
    }
}

struct StorageCard: View {
    let stats: Stats
    var body: some View {
        let d = stats.disk
        let frac = (d?.used ?? 0) / max(d?.total ?? 1, 1)
        Card(title: "Storage", symbol: "internaldrive") {
            Badge(text: "\(Int(frac * 100))%")
        } content: {
            BigNumber(value: String(format: "%.0f", (d?.used ?? 0) / 1_073_741_824), unit: "GB / " + Fmt.bytes(d?.total))
            ProgressView(value: frac).tint(frac > 0.9 ? .red : .accentColor)
            KV(rows: [
                ("Read", Fmt.rate(d?.read)),
                ("Write", Fmt.rate(d?.write)),
                ("Free", Fmt.bytes((d?.total ?? 0) - (d?.used ?? 0))),
            ])
        }
    }
}

struct ServicesCard: View {
    let stats: Stats
    var open: (Page) -> Void
    @Environment(\.openURL) private var openURL

    private func symbol(_ name: String) -> String {
        switch name.lowercased() {
        case let n where n.contains("ollama"): return "cube.transparent"
        case let n where n.contains("docker"): return "shippingbox"
        case let n where n.contains("webui"): return "bubble.left"
        case let n where n.contains("jupyter"): return "book.pages"
        case let n where n.contains("code"): return "chevron.left.forwardslash.chevron.right"
        case let n where n.contains("opencode"): return "terminal"
        default: return "app.dashed"
        }
    }

    var body: some View {
        Card(title: "Services", symbol: "square.stack.3d.up") {
            VStack(spacing: 2) {
                ForEach(stats.services ?? []) { s in
                    Button {
                        if let t = s.tab, let p = Page(rawValue: t) { open(p) }
                        else if let o = s.open { openURL(SparkAPI.url("/\(o)/")) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: symbol(s.name))
                                .frame(width: 26, height: 26)
                                .foregroundStyle(.white)
                                .background(Color.accentColor.gradient, in: .rect(cornerRadius: 7))
                            Text(s.name)
                            Spacer()
                            Text(s.ok == true ? "Running" : "Stopped")
                                .font(.callout)
                                .foregroundStyle(s.ok == true ? Color.green : Color.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct ProcessesCard: View {
    let stats: Stats
    var body: some View {
        let apps = (stats.gpu?.apps ?? []).sorted { ($0.memMib ?? 0) > ($1.memMib ?? 0) }
        let containers = stats.containers ?? []
        Card(title: "GPU processes", symbol: "list.bullet") {
            if apps.isEmpty {
                Text("No processes on the GPU").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(apps) { a in
                let cname = a.container.flatMap { cid in containers.first { $0.id.hasPrefix(cid) || cid.hasPrefix($0.id) }?.name }
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(cname ?? a.name ?? "–").lineLimit(1)
                        Text("\(a.name ?? "") · PID \(a.pid ?? "–")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(String(format: "%.1f GB", (a.memMib ?? 0) / 1024)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }
}

struct ContainersCard: View {
    let stats: Stats
    var open: (Page) -> Void
    var body: some View {
        let list = (stats.containers ?? []).sorted { ($0.state == "running" ? 0 : 1) < ($1.state == "running" ? 0 : 1) }
        Card(title: "Containers", symbol: "shippingbox") {
            Button("Manage") { open(.docker) }.buttonStyle(.link)
        } content: {
            ForEach(list.prefix(6)) { c in
                HStack(spacing: 8) {
                    Circle().fill(c.state == "running" ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                    Text(c.name ?? c.id).lineLimit(1)
                    Spacer()
                    Text(c.status ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.callout)
            }
        }
    }
}

struct StatusDotStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            configuration.title.font(.caption.weight(.medium)).foregroundStyle(color)
        }
    }
}
