import SwiftUI
import WebKit

// MARK: - More：不常用的页面和设置
//
// Servers（远程 GPU）是原生的；Network 和 Terminal 先嵌入网页版（网页本身是响应式的，隐藏它自己的导航，交给原生的栏）。

struct PhoneMore: View {
    @Environment(StatsStore.self) private var store

    var body: some View {
        List {
            Section {
                NavigationLink { PhoneServers() } label: {
                    MoreRow(title: "Servers", detail: "Remote GPUs and deployments", symbol: "server.rack", color: .purple)
                }
                NavigationLink { PhoneWebPage(title: "Network", tab: "network") } label: {
                    MoreRow(title: "Network", detail: "Tailscale, Wi-Fi and ports", symbol: "network", color: .blue)
                }
                NavigationLink { PhoneWebPage(title: "Terminal", tab: "terminal") } label: {
                    MoreRow(title: "Terminal", detail: "A shell on the Spark", symbol: "apple.terminal", color: .gray)
                }
            }
            Section {
                NavigationLink { PhoneSettings() } label: {
                    MoreRow(title: "Connection", detail: SparkAPI.baseURL.host() ?? "", symbol: "antenna.radiowaves.left.and.right", color: .green)
                }
            } footer: {
                if let s = store.stats {
                    HStack(spacing: 6) {
                        StatusDot(state: .ok, size: 7)
                        Text("\(s.hostname ?? "Spark") · Up \(Fmt.uptime(s.uptime))")
                    }
                    .padding(.top, 6)
                }
            }
        }
        .pageBackground()
        .navigationTitle("System")
    }
}

private struct MoreRow: View {
    let title: LocalizedStringKey
    let detail: String
    let symbol: String
    let color: Color
    var body: some View {
        HStack(spacing: 14) {
            AppTile(symbol: symbol, color: color, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: Servers（原生）

struct PhoneServers: View {
    @State private var servers = OverviewServers()
    var body: some View {
        ScrollView {
            RemoteGPUsCard(servers: servers) {}
                .pageContent()
        }
        .pageBackground()
        .navigationTitle("Servers")
        .refreshable { await servers.load() }
        .task { await servers.poll() }
    }
}

// MARK: 嵌入网页版（Network / Terminal）

struct PhoneWebPage: View {
    let title: LocalizedStringKey
    let tab: String
    var body: some View {
        // 网页铺满到导航栏下面（WKWebView 自己按安全区留出内边距；边缘的模糊渐隐在 makeView 里设）
        PhoneWebView(tab: tab)
            .ignoresSafeArea()
            .background { AmbientBackground() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
final class PhoneWebViews {
    static let shared = PhoneWebViews()
    private var view: WKWebView?

    /// 隐藏网页自己的导航和标题栏；背景透明，透出原生的环境渐变
    static let css = """
    .appnav, header.top, nav.tabs { display: none !important; }
    :root { --side-w: 0px !important; }
    main { padding-top: 8px !important; }
    body::before { display: none !important; }
    html, body { background: transparent !important; }
    """

    private var loadedBase: URL?
    private var shownTab: String?

    /// 第一次打开时直接带上 #tab 加载（页面还没加载完时用 JS 切页会落空、停在 Overview）；
    /// Spark 地址改了就按新地址重新加载
    func web(tab: String) -> WKWebView {
        let base = SparkAPI.baseURL
        if let view, loadedBase == base {
            if shownTab != tab {
                shownTab = tab
                view.evaluateJavaScript("(() => { const b = document.querySelector('[data-tab=\"\(tab)\"]'); if (b) b.click(); else location.hash = '\(tab)'; })()")
            }
            return view
        }
        let v = view ?? makeView()
        v.load(URLRequest(url: SparkAPI.url("/#" + tab)))
        loadedBase = base
        shownTab = tab
        view = v
        return v
    }

    private func makeView() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let js = "(() => { const s = document.createElement('style'); s.textContent = `\(Self.css)`; document.documentElement.appendChild(s); })();"
        cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.isOpaque = false
        v.backgroundColor = .clear
        v.scrollView.backgroundColor = .clear
        v.scrollView.topEdgeEffect.style = .soft      // 和原生页面一样：滚到导航栏下面时模糊渐隐
        v.scrollView.bottomEdgeEffect.style = .soft
        #if DEBUG
        v.isInspectable = true
        #endif
        return v
    }
}

struct PhoneWebView: UIViewRepresentable {
    let tab: String
    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        box.backgroundColor = .clear
        return box
    }
    func updateUIView(_ box: UIView, context: Context) {
        let web = PhoneWebViews.shared.web(tab: tab)
        if web.superview !== box {
            web.removeFromSuperview()
            web.frame = box.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(web)
        }
    }
}
