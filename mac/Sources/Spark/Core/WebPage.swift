import SwiftUI
import WebKit

/// 还没原生化的页面：嵌入网页版。同一个 key 共用一个 WKWebView（切换标签不重新加载，保留终端等状态）。
/// 注入一段 CSS 隐藏网页自己的导航和标题栏，导航交给原生抽屉。内容区保持网页自己的居中（不要改 margin）。
@MainActor
final class WebViews {
    static let shared = WebViews()
    private var views: [String: WKWebView] = [:]
    private var paths: [String: String] = [:]
    private var tabs: [String: String] = [:]

    static let embedCSS = """
    .appnav, header.top, nav.tabs { display: none !important; }
    :root { --side-w: 0px !important; }
    main { padding-top: 68px !important; }   /* 52pt 透明标题栏 + 16pt：网页延伸到标题栏下面 */
    body::before { display: none !important; }
    """

    /// tab：第一次加载时直接带上 #tab（页面没加载完时用 JS 切页会落空、停在 Overview）；之后只在标签变化时切一次
    func view(for key: String, path: String, tab: String? = nil) -> WKWebView {
        if let v = views[key] {
            if let tab, tabs[key] != tab {
                tabs[key] = tab
                v.evaluateJavaScript("(() => { const b = document.querySelector('[data-tab=\"\(tab)\"]'); if (b) b.click(); else location.hash = '\(tab)'; })()")
            }
            return v
        }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        if key == "dashboard" {
            let js = "(() => { const s = document.createElement('style'); s.textContent = `\(Self.embedCSS)`; document.documentElement.appendChild(s); })();"
            cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.allowsBackForwardNavigationGestures = false
        v.setValue(false, forKey: "drawsBackground")
        #if DEBUG
        v.isInspectable = true
        #endif
        views[key] = v
        paths[key] = path
        tabs[key] = tab
        load(key)
        return v
    }

    private func load(_ key: String) {
        guard let v = views[key], let path = paths[key] else { return }
        let base = tabs[key] == nil ? path : String(path.prefix { $0 != "#" })
        v.load(URLRequest(url: SparkAPI.url(base + (tabs[key].map { "#" + $0 } ?? ""))))
    }

    /// 重新连接：按当前的 Spark 地址重新加载（reload() 会重载旧地址）
    func reloadAll() { views.keys.forEach(load) }
}

struct WebPage: NSViewRepresentable {
    let path: String
    let key: String
    var tab: String? = nil

    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        attach(to: box)
        return box
    }

    func updateNSView(_ box: NSView, context: Context) {
        attach(to: box)
    }

    private func attach(to box: NSView) {
        let web = WebViews.shared.view(for: key, path: path, tab: tab)
        if web.superview !== box {
            web.removeFromSuperview()
            web.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(web)
            NSLayoutConstraint.activate([
                web.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                web.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                web.topAnchor.constraint(equalTo: box.topAnchor),
                web.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            ])
        }
    }
}
