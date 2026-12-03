import SwiftUI

/// 占位：原生 Models 页面（由对应的实现替换）。在此之前先嵌入网页版。
struct ModelsRootView: View {
    var body: some View {
        WebPage(path: "/#models", key: "dashboard", tab: "models")
            .navigationTitle("Models")
    }
}
