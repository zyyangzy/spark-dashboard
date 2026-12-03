import SwiftUI
import WebKit

/// 还没原生化的页面：嵌入网页版。同一个 key 共用一个 WKWebView（切换标签不重新加载，保留终端等状态）。
/// 注入一段 CSS 隐藏网页自己的侧边栏和标题栏，导航交给原生侧边栏。
@MainActor
final class WebViews {
    static let shared = WebViews()
    private var views: [String: WKWebView] = [:]

    static let embedCSS = """
    .appnav, header.top, nav.tabs { display: none !important; }
    :root { --side-w: 0px !important; }
    main { margin-left: 0 !important; padding-top: 16px !important; }
    body::before { display: none !important; }
    """

    func view(for key: String, path: String) -> WKWebView {
        if let v = views[key] { return v }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        if key == "dashboard" {
            let js = "(() => { const s = document.createElement('style'); s.textContent = `\(Self.embedCSS)`; document.documentElement.appendChild(s); })();"
            cfg.userContentController.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let v = WKWebView(frame: .zero, configuration: cfg)
        v.allowsBackForwardNavigationGestures = false
        v.setValue(false, forKey: "drawsBackground")
        v.isInspectable = true
        v.load(URLRequest(url: SparkAPI.url(path)))
        views[key] = v
        return v
    }

    func reloadAll() { views.values.forEach { $0.reload() } }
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
        let web = WebViews.shared.view(for: key, path: path)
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
        if let tab {
            // 网页已加载时直接切换标签；没加载完的话 hash 会在加载时生效
            web.evaluateJavaScript("(() => { const b = document.querySelector('[data-tab=\"\(tab)\"]'); if (b) b.click(); else location.hash = '\(tab)'; })()")
        }
    }
}
