import SwiftUI

/// 菜单栏：图标 + GPU 占用；点开是一块小面板（系统自动给它玻璃材质）。
struct MenuBarLabel: View {
    let store: StatsStore
    var body: some View {
        let gpu = Int(store.stats?.gpu?.util ?? 0)
        HStack(spacing: 3) {
            Image(systemName: store.error == nil ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
            if store.stats != nil {
                Text("\(gpu)%").monospacedDigit()
            }
        }
        .task { store.start() }
    }
}

struct MenuBarPanel: View {
    @Environment(StatsStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(store.stats?.hostname ?? "Spark").font(.headline)
                Spacer()
                if store.error != nil {
                    Label("Offline", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .red))
                } else {
                    Label("Connected", systemImage: "circle.fill").labelStyle(StatusDotStyle(color: .green))
                }
            }
            if let s = store.stats {
                HStack(spacing: 10) {
                    Meter(title: "GPU", value: s.gpu?.util ?? 0, detail: s.gpu?.temp.map { "\(Int($0))°C" } ?? "")
                    Meter(title: "CPU", value: s.cpu?.util ?? 0, detail: s.cpu?.temp.map { "\(Int($0))°C" } ?? "")
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Memory").font(.callout)
                        Spacer()
                        Text("\(Fmt.gb(s.mem?.used)) / \(Fmt.gb(s.mem?.total)) GB").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                    ProgressView(value: (s.mem?.used ?? 0) / max(s.mem?.total ?? 1, 1))
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(s.services ?? []) { svc in
                        HStack(spacing: 8) {
                            StatusDot(state: svc.ok == true ? .ok : svc.installed == false ? .off : .bad)   // 和 Overview 一致：挂了是红点
                            Text(svc.name).font(.callout)
                            Spacer()
                        }
                    }
                }
            } else {
                Text(store.error ?? String(localized: "Connecting…")).font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Open Spark") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                .buttonStyle(.glassProminent)
                Button("New Chat") {
                    openWindow(id: "main")
                    AppState.shared.newChat()
                    NSApp.activate()
                }
                .buttonStyle(.glass)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.glass)
            }
        }
        .padding(16)
        .frame(width: 300)
    }
}

private struct Meter: View {
    let title: String
    let value: Double
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(Int(value))").font(.system(.title, design: .rounded).weight(.semibold)).monospacedDigit()
                Text("%").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: Radius.inner))
    }
}

struct SettingsView: View {
    @Environment(StatsStore.self) private var store
    @AppStorage("sparkURL") private var url = SparkAPI.defaultURL

    var body: some View {
        Form {
            Section {
                TextField("Spark address", text: $url, prompt: Text(SparkAPI.defaultURL))
                    .textContentType(.URL)
                    .onSubmit { reconnect() }
                LabeledContent("Status") {
                    if let e = store.error { Text(e).foregroundStyle(.red) }
                    else if store.stats != nil { Text("Connected to \(store.stats?.hostname ?? "Spark")").foregroundStyle(.secondary) }
                    else { Text("Connecting…").foregroundStyle(.secondary) }
                }
            } footer: {
                Text("The Tailscale address of your Spark, for example https://spark.your-tailnet.ts.net. Spark Dashboard must be reachable from this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Reconnect", action: reconnect).buttonStyle(.glass)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reconnect() {
        Task {
            await store.refresh()
            WebViews.shared.reloadAll()
        }
    }
}
