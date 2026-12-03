import SwiftUI

/// 占位：原生 Docker 页面（由对应的实现替换）。在此之前先嵌入网页版。
struct DockerRootView: View {
    var body: some View {
        WebPage(path: "/#docker", key: "dashboard", tab: "docker")
            .navigationTitle("Docker")
    }
}
