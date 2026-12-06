import SwiftUI

/// 连接设置：Spark 的 Tailscale HTTPS 地址（存在本机偏好设置，和 Mac 版同一个键 sparkURL）
struct PhoneSettings: View {
    var firstRun = false
    @Environment(\.dismiss) private var dismiss
    @Environment(StatsStore.self) private var store
    @AppStorage("sparkURL") private var sparkURL = ""
    @State private var draft = ""
    @State private var testing = false
    @State private var result: Result<String, Error>?

    var body: some View {
        Form {
            Section {
                TextField("https://spark.your-tailnet.ts.net", text: $draft)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(test)
            } header: {
                Text("Spark Address")
            } footer: {
                Text("The Tailscale HTTPS address of your Spark — the same one you open in Safari. This iPhone needs Tailscale turned on.")
            }

            Section {
                Button(action: test) {
                    HStack {
                        Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || testing)
                switch result {
                case .success(let host):
                    StatusLabel(text: String(localized: "Connected to \(host)"), state: .ok)
                case .failure(let e):
                    StatusLabel(text: e.localizedDescription, state: .bad)
                case nil:
                    EmptyView()
                }
            }

            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–")
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if firstRun {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { save(); dismiss() }
                        .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onAppear { draft = sparkURL }
        .onDisappear { if !firstRun { save() } }
    }

    private func normalized() -> String {
        var s = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty && !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func save() {
        let s = normalized()
        guard !s.isEmpty, s != sparkURL else { return }
        sparkURL = s
        Task { await store.refresh() }
    }

    /// 先用填写的地址试连，成功了才保存（填错不会覆盖原来能用的地址）
    private func test() {
        let s = normalized()
        guard let url = URL(string: s + "/api/stats"), url.host() != nil else {
            result = .failure(URLError(.badURL))
            return
        }
        testing = true
        result = nil
        Task {
            defer { testing = false }
            do {
                let (data, resp) = try await SparkAPI.session.data(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let st = try JSONDecoder().decode(Stats.self, from: data)
                result = .success(st.hostname ?? url.host() ?? "Spark")
                save()
            } catch {
                result = .failure(error)
            }
        }
    }
}
