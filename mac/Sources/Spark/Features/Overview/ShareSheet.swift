import SwiftUI

/// 分享这台 Spark（和网页版的分享对话框一致）：新建临时公网链接 + 管理已有链接
struct ShareSheet: View {
    @Environment(\.dismiss) private var dismiss

    struct Link: Decodable, Identifiable {
        var id: String
        var name: String?
        var created: Double?
        var expires: Double?
        var perms: [String]?
        var password: Bool?
        var status: String?
        var url: String?
        var visits: Int?
    }

    static let durations: [(hours: Double, label: LocalizedStringKey)] = [(1, "1 Hour"), (6, "6 Hours"), (24, "1 Day"), (72, "3 Days"), (168, "7 Days")]
    static let perms: [(key: String, title: LocalizedStringKey, detail: LocalizedStringKey)] = [
        ("view", "View", "See the dashboard pages and live status. No actions, terminals, tokens or logs."),
        ("chat", "Chat with Models", "A simple chat page and an OpenAI-compatible API for the running models."),
        ("manage", "Manage Models", "Deploy and stop models, download models, start and stop existing containers."),
        ("full", "Full Control", "Same as you: terminals, Claude Code and Codex, JupyterLab, VS Code, Docker and power. Only for people you fully trust."),
    ]

    @State private var name = ""
    @State private var hours: Double = 24
    @State private var selected: Set<String> = ["view"]
    @State private var password = ""
    @State private var links: [Link] = []
    @State private var creating = false
    @State private var confirmFull = false

    var body: some View {
        NavigationStack {
            Form {
                Section("New Link") {
                    TextField("Name", text: $name, prompt: Text("Optional, for example “Lab demo”"))
                    Picker("Expires After", selection: $hours) {
                        ForEach(Self.durations, id: \.hours) { d in Text(d.label).tag(d.hours) }
                    }
                    SecureField("Password", text: $password, prompt: Text("Optional"))
                }
                Section("Permissions") {
                    ForEach(Self.perms, id: \.key) { p in
                        Toggle(isOn: Binding(get: { selected.contains(p.key) }, set: { on in
                            if on { selected.insert(p.key) } else { selected.remove(p.key) }
                        })) {
                            Text(p.title).foregroundStyle(p.key == "full" ? Color.red : Color.primary)
                            Text(p.detail)
                        }
                        .disabled(p.key == "view")
                    }
                    if selected.contains("full") {
                        Label(password.isEmpty ? "Anyone with the link gets full control of this Spark. Set a password." : "People with the link and password get full control of this Spark.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red).font(.callout)
                    } else if selected.contains("manage") && password.isEmpty {
                        Label("Consider a password: this link can change what runs on the Spark.", systemImage: "info.circle")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
                Section("Links") {
                    if links.isEmpty {
                        Text("No links yet.").foregroundStyle(.secondary)
                    }
                    ForEach(links) { l in linkRow(l) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Share This Spark")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Creating…" : "Create Link") {
                        if selected.contains("full") && password.isEmpty { confirmFull = true } else { create() }
                    }
                    .disabled(creating)
                }
            }
            .confirmationDialog("Share full control without a password?", isPresented: $confirmFull) {
                Button("Create Link", role: .destructive) { create() }
            } message: {
                Text("Anyone who gets the link can control this Spark.")
            }
        }
        .frame(width: 540, height: 640)
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func linkRow(_ l: Link) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(l.name?.isEmpty == false ? l.name! : String(localized: "Untitled link")).font(.callout.weight(.medium))
                    StatusLabel(text: statusText(l.status), state: l.status == "active" ? .ok : l.status == "starting" ? .busy : .off).font(.caption)
                    if l.password == true { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary).help("Password protected") }
                }
                if let u = l.url {
                    Text(u).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                Text(detail(l)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let u = l.url {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(u, forType: .string)
                    Toasts.shared.show(String(localized: "Link copied"))
                }
                .controlSize(.small)
            }
            if l.status == "active" || l.status == "starting" {
                Button("Revoke", role: .destructive) {
                    perform(String(localized: "Link revoked")) { try await SparkAPI.post("/api/share/revoke", ["id": l.id]); await load() }
                }
                .controlSize(.small)
            } else {
                Button("Remove") {
                    perform(nil) { try await SparkAPI.post("/api/share/revoke", ["id": l.id, "remove": true]); await load() }
                }
                .controlSize(.small)
            }
        }
    }

    private func statusText(_ s: String?) -> String {
        switch s {
        case "active": String(localized: "Active")
        case "starting": String(localized: "Starting…")
        case "expired": String(localized: "Expired")
        case "revoked": String(localized: "Revoked")
        default: s ?? ""
        }
    }

    private func detail(_ l: Link) -> String {
        var parts: [String] = []
        if let e = l.expires {
            let d = Date(timeIntervalSince1970: e)
            parts.append(d > .now ? String(localized: "Expires \(d.formatted(.relative(presentation: .named)))") : String(localized: "Expired \(d.formatted(date: .abbreviated, time: .shortened))"))
        }
        parts.append(String(localized: "\(l.visits ?? 0) visits"))
        if let p = l.perms { parts.append(p.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        if let l: [Link] = try? await SparkAPI.get("/api/share") { links = l }
    }

    private func create() {
        creating = true
        Task {
            defer { creating = false }
            do {
                let data = try await SparkAPI.post("/api/share/create", ["name": name, "hours": hours, "perms": Array(selected), "password": password])
                let url = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["url"] as? String
                if let url {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                    Toasts.shared.show(String(localized: "Link created and copied"))
                } else {
                    Toasts.shared.show(String(localized: "Starting the tunnel… the link appears in a few seconds"))
                }
                password = ""
                await load()
            } catch {
                Toasts.shared.error(error)
            }
        }
    }
}
