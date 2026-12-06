import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 日志

struct DockerLogsSheet: View {
    let container: DockerContainer
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error: String?
    @State private var loading = false
    @AppStorage("dockerLogsTail") private var tail = 300
    @AppStorage("dockerLogsFollow") private var follow = true
    @State private var scrollToEnd = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(container.name).font(.headline)
                StatusLabel(text: container.status, state: container.statusState)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ZStack {
                DockerLogTextView(text: text, follow: follow, scrollToEnd: scrollToEnd)
                if let error {
                    ContentUnavailableView("Can't Load Logs", systemImage: "exclamationmark.triangle", description: Text(error))
                        .background(.background)
                } else if text.isEmpty && !loading {
                    ContentUnavailableView("No Output", systemImage: "text.alignleft", description: Text("The container hasn't written anything to its logs."))
                }
            }

            Divider()

            HStack(spacing: 12) {
                Picker("Lines", selection: $tail) {
                    ForEach([100, 300, 1000, 5000], id: \.self) { Text("Last \($0) Lines").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Toggle("Follow", isOn: $follow)
                    .help("Reload every few seconds and keep the newest lines in view")
                Spacer()
                Button("Copy All") { DockerPasteboard.copy(text) }.disabled(text.isEmpty)
                Button("Refresh") { Task { await load() } }.keyboardShortcut("r")
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(minWidth: 720, idealWidth: 920, minHeight: 420, idealHeight: 620)
        .task(id: tail) { await load(); scrollToEnd += 1 }
        .task(id: follow) {
            guard follow else { return }
            scrollToEnd += 1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                await load()
            }
        }
    }

    private struct Logs: Decodable { var logs: String? }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let id = container.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? container.id
            let r: Logs = try await SparkAPI.get("/api/docker/logs?id=\(id)&tail=\(tail)")
            let t = r.logs ?? ""
            if t != text { text = t }
            error = nil
        } catch is CancellationError {
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

#if os(macOS)
/// 只读、可选择、等宽的日志视图（NSTextView：大段文本也流畅，支持 ⌘F 查找）
struct DockerLogTextView: NSViewRepresentable {
    let text: String
    let follow: Bool
    let scrollToEnd: Int

    final class Coordinator { var lastScrollRequest = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSTextView.scrollableTextView()
        let tv = sv.documentView as! NSTextView
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.textContainerInset = NSSize(width: 10, height: 10)
        tv.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        tv.textColor = .textColor
        tv.backgroundColor = .textBackgroundColor
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        let tv = sv.documentView as! NSTextView
        let forced = context.coordinator.lastScrollRequest != scrollToEnd
        context.coordinator.lastScrollRequest = scrollToEnd
        if tv.string != text {
            let clip = sv.contentView
            let atBottom = clip.bounds.maxY >= (sv.documentView?.frame.height ?? 0) - 24
            let keepSelection = tv.selectedRange().length > 0 && !follow
            let sel = tv.selectedRange()
            tv.string = text
            tv.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            tv.textColor = .textColor
            if keepSelection, NSMaxRange(sel) <= (text as NSString).length { tv.setSelectedRange(sel) }
            if follow && (atBottom || forced) || forced { tv.scrollToEndOfDocument(nil) }
        } else if forced {
            tv.scrollToEndOfDocument(nil)
        }
    }
}
#else
/// iPhone：只读、可选择、等宽的日志视图（UITextView：大段文本也流畅，支持查找）
struct DockerLogTextView: UIViewRepresentable {
    let text: String
    let follow: Bool
    let scrollToEnd: Int

    final class Coordinator { var lastScrollRequest = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isFindInteractionEnabled = true
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textColor = .label
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        let forced = context.coordinator.lastScrollRequest != scrollToEnd
        context.coordinator.lastScrollRequest = scrollToEnd
        if tv.text != text {
            let atBottom = tv.contentOffset.y >= tv.contentSize.height - tv.bounds.height - 24
            tv.text = text
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            if (follow && atBottom) || forced {
                DispatchQueue.main.async { tv.scrollRangeToVisible(NSRange(location: max(0, (text as NSString).length - 1), length: 1)) }
            }
        } else if forced {
            tv.scrollRangeToVisible(NSRange(location: max(0, (text as NSString).length - 1), length: 1))
        }
    }
}
#endif

// MARK: - 运行新容器

struct DockerRunSheet: View {
    var initialImage: String
    var onStarted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store = DockerStore.shared

    @State private var image = ""
    @State private var name = ""
    @State private var ports = ""
    @State private var restart = "unless-stopped"
    @State private var env = ""
    @State private var volumes = ""
    @State private var cmd = ""
    @State private var gpu = true
    @State private var running = false
    @State private var error: String?
    @FocusState private var focus: Field?
    enum Field { case image, name }

    private var localTags: [String] { store.images.flatMap(\.tags).filter { !$0.contains("@") }.sorted() }

    var body: some View {
        VStack(spacing: 0) {
            DockerSheetHeader(title: "Run Container", subtitle: "Create and start a new container on the Spark.")
            Form {
                Section {
                    HStack(spacing: 6) {
                        TextField("Image", text: $image, prompt: Text("Required"))
                            .focused($focus, equals: .image)
                        if !localTags.isEmpty {
                            Menu {
                                ForEach(localTags, id: \.self) { t in Button(t) { image = t } }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Choose a local image")
                        }
                    }
                    TextField("Name", text: $name, prompt: Text("Optional"))
                        .focused($focus, equals: .name)
                } footer: {
                    Text("For example ubuntu:24.04. Images that aren't on the Spark yet are pulled automatically.")
                }

                Section {
                    TextField("Ports", text: $ports, prompt: Text(verbatim: "8888:8888"))
                    Picker("Restart Policy", selection: $restart) {
                        Text("Unless Stopped").tag("unless-stopped")
                        Text("Never").tag("no")
                        Text("Always").tag("always")
                        Text("On Failure").tag("on-failure")
                    }
                    Toggle("Use GPU", isOn: $gpu)
                } footer: {
                    Text("Ports are host:container, separated by commas, and bound to localhost on the Spark only. Use a port in the container list to copy its local address.")
                }

                Section("Environment") {
                    DockerMultilineField(text: $env, placeholder: "KEY=VALUE, one per line")
                }
                Section("Mounts") {
                    DockerMultilineField(text: $volumes, placeholder: "~/notebooks:/workspace or volume:/path, one per line")
                }
                Section("Command") {
                    DockerMultilineField(text: $cmd, placeholder: "Leave empty to use the image's default command")
                }
            }
            .formStyle(.grouped)
            .disabled(running)

            Divider()

            HStack(spacing: 10) {
                if running {
                    ProgressView().controlSize(.small)
                    Text("Starting… The first run may need to pull the image.").font(.callout).foregroundStyle(.secondary)
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Run") { run() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(image.trimmingCharacters(in: .whitespaces).isEmpty || running)
            }
            .padding(16)
        }
        .frame(width: 560, height: 660)
        .onAppear {
            image = initialImage
            focus = initialImage.isEmpty ? .image : .name
        }
        .interactiveDismissDisabled(running)
    }

    private func run() {
        let spec: [String: Any] = ["image": image, "name": name, "ports": ports, "env": env, "volumes": volumes,
                                   "cmd": cmd, "restart": restart, "gpu": gpu]
        running = true
        error = nil
        Task {
            do {
                try await DockerAPI.post("/api/docker/run", spec)
                Toasts.shared.show(String(localized: "Container started"))
                onStarted()
                dismiss()
                await store.load(.containers)
            } catch {
                self.error = error.localizedDescription
            }
            running = false
        }
    }
}

/// Form 里的多行等宽输入框（回车换行，不会触发默认按钮）
struct DockerMultilineField: View {
    @Binding var text: String
    let placeholder: LocalizedStringKey

    var body: some View {
        TextEditor(text: $text)
            .font(.body.monospaced())
            .scrollContentBackground(.hidden)
            .frame(minHeight: 44, maxHeight: 80)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.placeholder)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(Text(placeholder))
    }
}

// MARK: - 拉取镜像

struct DockerPullSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = DockerStore.shared
    @State private var image = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            DockerSheetHeader(title: "Pull Image", subtitle: "Download an image from a registry to the Spark.")
            Form {
                Section {
                    TextField("Image", text: $image, prompt: Text("Required"))
                        .focused($focused)
                        .onSubmit(pull)
                } footer: {
                    Text("For example nvcr.io/nvidia/pytorch:25.09-py3. Without a tag, “latest” is pulled. If the download is interrupted, pull again — layers that finished are kept.")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Pull") { pull() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(image.trimmingCharacters(in: .whitespaces).isEmpty || store.pulling)
            }
            .padding(16)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = true }
    }

    private func pull() {
        guard !image.trimmingCharacters(in: .whitespaces).isEmpty, !store.pulling else { return }
        store.startPull(image)
        dismiss()
    }
}

struct DockerSheetHeader: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline)
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 18)
    }
}
