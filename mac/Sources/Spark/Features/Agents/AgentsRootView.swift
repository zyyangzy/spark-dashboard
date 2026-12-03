import SwiftUI

/// 占位：原生 Agents 页面（由对应的实现替换）。在此之前先嵌入网页版。
struct AgentsRootView: View {
    var body: some View {
        WebPage(path: "/agents", key: "agents")
            .navigationTitle("Agents")
    }
}
