import SwiftUI

// MARK: - 概览
//
// 外屏（compact）：先看最重要的——统一内存（签名元素）整宽一张；GPU / CPU / 存储 / 网络缩成 2×2 的小块，
//   只留大数字 + 走势，点进去才是完整卡片（GPU 进程、核心、读写速度、Wi-Fi 等细节）；
//   服务、运行中的模型和容器、快捷操作照常显示。远程 GPU 在 More › Servers。
// 内屏（regular）：和 Mac / 网页一样的完整卡片，两列（偶数列：折叠时正好左右各一列）。

struct PhoneOverview: View {
    @Environment(StatsStore.self) private var store
    @Environment(\.horizontalSizeClass) private var size
    @State private var servers = OverviewServers()
    @State private var showShare = false

    var body: some View {
        ScrollView {
            if let s = store.stats {
                Group {
                    if size == .regular { regular(s) } else { compact(s) }
                }
                .pageContent()
            } else {
                PhoneOffline()
            }
        }
        .pageBackground()
        .navigationTitle("Overview")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Share", systemImage: "globe") { showShare = true }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
            }
        }
        .refreshable { await reload() }
        .sheet(isPresented: $showShare) { NavigationStack { ShareSheet() } }
        .task { await servers.poll() }
        .navigationDestination(for: OverviewDetail.self) { d in d.view }
    }

    private func reload() async {
        async let a: Void = store.refresh()
        async let b: Void = servers.load()
        _ = await (a, b)
    }

    private var subtitle: String {
        guard let s = store.stats else { return "" }
        var parts = [String(localized: "Up \(Fmt.uptime(s.uptime))")]
        if let u = s.updates, u > 0 { parts.append(String(localized: "\(u) updates")) }
        return parts.joined(separator: " · ")
    }

    // MARK: 外屏

    @ViewBuilder private func compact(_ s: Stats) -> some View {
        VStack(spacing: 14) {
            MemoryCard(stats: s)
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    MetricTile(detail: .gpu, title: "GPU", symbol: "cpu", value: "\(Int(s.gpu?.util ?? 0))", unit: "%",
                               badge: s.gpu?.temp.map { "\(Int($0))°" }, history: store.gpuHistory, maxY: 100, color: .accentColor)
                    MetricTile(detail: .cpu, title: "CPU", symbol: "cpu.fill", value: "\(Int(s.cpu?.util ?? 0))", unit: "%",
                               badge: s.cpu?.temp.map { "\(Int($0))°" }, history: store.cpuHistory, maxY: 100, color: .orange)
                }
                GridRow {
                    let d = s.disk
                    let frac = (d?.used ?? 0) / max(d?.total ?? 1, 1)
                    MetricTile(detail: .storage, title: "Storage", symbol: "internaldrive", value: "\(Int(frac * 100))", unit: "%",
                               badge: nil, caption: Fmt.diskBytes((d?.total ?? 0) - (d?.used ?? 0)) + String(localized: " free"),
                               progress: frac, color: frac > 0.9 ? .red : .accentColor)
                    MetricTile(detail: .network, title: "Network", symbol: "wifi", value: Fmt.rate(s.net?.rx), unit: "",
                               badge: nil, caption: "↑ " + Fmt.rate(s.net?.tx), history: store.rxHistory, color: .accentColor,
                               dot: s.net?.internet?.ok == true ? .ok : .bad)
                }
            }
            ServicesCard(stats: s)
            RunningModelsCard(stats: s, remote: servers.deployments) { PhoneNav.shared.tab = .models }
            ContainersCard(stats: s) { PhoneNav.shared.tab = .docker }
            QuickActionsCard(stats: s, showShare: $showShare)
        }
    }

    // MARK: 内屏

    @ViewBuilder private func regular(_ s: Stats) -> some View {
        VStack(spacing: Spark.gridSpacing) {
            EqualRows(columns: 2) {
                GPUCard(stats: s)
                CPUCard(stats: s)
                MemoryCard(stats: s)
                StorageCard(stats: s)
                NetworkCard(stats: s)
                VStack(spacing: Spark.gridSpacing) {
                    ServicesCard(stats: s)
                    ProcessesCard(stats: s)
                }
            }
            QuickActionsCard(stats: s, showShare: $showShare)
            RemoteGPUsCard(servers: servers) { PhoneNav.shared.tab = .more }
            EqualRows(columns: 2) {
                RunningModelsCard(stats: s, remote: servers.deployments) { PhoneNav.shared.tab = .models }
                ContainersCard(stats: s) { PhoneNav.shared.tab = .docker }
            }
        }
    }
}

// MARK: - 小块（外屏 2×2）：大数字 + 走势；点进去是完整卡片

enum OverviewDetail: Hashable {
    case gpu, cpu, storage, network

    @MainActor @ViewBuilder var view: some View {
        OverviewDetailPage(detail: self)
    }
}

struct OverviewDetailPage: View {
    let detail: OverviewDetail
    @Environment(StatsStore.self) private var store

    var body: some View {
        ScrollView {
            if let s = store.stats {
                VStack(spacing: 14) {
                    switch detail {
                    case .gpu:
                        GPUCard(stats: s)
                        ProcessesCard(stats: s)
                    case .cpu: CPUCard(stats: s)
                    case .storage: StorageCard(stats: s)
                    case .network: NetworkCard(stats: s)
                    }
                }
                .pageContent()
            } else {
                PhoneOffline()
            }
        }
        .pageBackground()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var title: LocalizedStringKey {
        switch detail {
        case .gpu: "GPU"
        case .cpu: "CPU"
        case .storage: "Storage"
        case .network: "Network"
        }
    }
}

struct MetricTile: View {
    let detail: OverviewDetail
    let title: LocalizedStringKey
    let symbol: String
    let value: String
    let unit: String
    var badge: String?
    var caption: String? = nil
    var history: [Double]? = nil
    var maxY: Double? = nil
    var progress: Double? = nil
    var color: Color = .accentColor
    var dot: DotState? = nil

    var body: some View {
        NavigationLink(value: detail) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: symbol).foregroundStyle(.tint).font(.subheadline.weight(.medium))
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    if let dot { StatusDot(state: dot, size: 7) }
                    if let badge { Text(badge).font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.secondary) }
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value).font(.system(size: unit.isEmpty ? 20 : 30, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    if !unit.isEmpty { Text(unit).font(.subheadline.weight(.medium)).foregroundStyle(.secondary) }
                }
                Group {
                    if let history {
                        Sparkline(values: history, maxY: maxY, color: color)
                    } else if let progress {
                        ProgressView(value: progress).tint(color).frame(height: 52, alignment: .center)
                    }
                }
                if let caption {
                    Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)   // 同一行的两块一样高、顶端对齐
            .glassPane(radius: 22)
            .contentShape(.rect(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows details")
    }
}
