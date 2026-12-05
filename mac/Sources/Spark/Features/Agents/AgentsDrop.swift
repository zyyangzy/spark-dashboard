import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 拖放附件：整个 Agents 区域都能放（侧栏、对话、新对话、归档），和网页一样
//
// • Finder 里的文件：文件 URL，直接上传；
// • 浏览器 / "照片"里拖出来的图片：多半不是文件 URL，而是图片数据或"文件承诺"（file promise）：先写到临时文件再上传
//   （TIFF / BMP 转成 PNG，HEIC 转成 JPEG，助手都能读）；
// • 读不出来的项目一定会提示，拖放不会悄悄什么都不做；
// • 归档页没有输入框：放下时切到新对话（保留已选的文件夹）再附上。
// 输入框（NSTextView）自己也是拖放目标，文件 / 图片的拖放由它转给这里（见 AgentsNSTextView），文字照常插入。

@MainActor @Observable
final class AgentsDropState {
    static let shared = AgentsDropState()
    /// 正在往窗口里拖文件：显示遮罩。两个来源分开记（从区域拖到输入框上时，两边的进出通知先后不定，不会闪掉）
    var overArea = false
    var overInput = false
    var targeted: Bool { overArea || overInput }
}

@MainActor
enum AgentsDrop {
    /// SwiftUI 拖放接受的类型（文字不在里面：文字拖到输入框里照常插入）
    static let types: [UTType] = [.fileURL, .image, .movie, .audio, .pdf]
    /// 不是文件 URL 时，按这些类型取数据 / 承诺的文件
    nonisolated static let mediaTypes: [UTType] = [.image, .movie, .audio, .pdf]
    nonisolated static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff,
        .init(UTType.jpeg.identifier), .init(UTType.heic.identifier), .init(UTType.gif.identifier), .init(UTType.webP.identifier)]

    static func enter() -> NSDragOperation { AgentsDropState.shared.overInput = true; return .copy }
    static func exit() { AgentsDropState.shared.overInput = false }

    /// 拖的东西里有没有文件 / 图片（只有文字的不算）
    nonisolated static func carriesFiles(_ pb: NSPasteboard) -> Bool {
        pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
            || pb.availableType(from: imageTypes) != nil
    }

    // MARK: SwiftUI（NSItemProvider）

    static func accept(_ providers: [NSItemProvider]) -> Bool {
        AgentsDropState.shared.overArea = false
        guard !providers.isEmpty else { nothing(); return false }
        prepare()
        Task {
            var urls: [URL] = [], failed: [String] = []
            for p in providers {
                if let u = await load(p) { urls.append(u) } else { failed.append(p.suggestedName ?? String(localized: "item")) }
            }
            finish(urls, failed: failed)
        }
        return true
    }

    private static func load(_ p: NSItemProvider) async -> URL? {
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           let u = await withCheckedContinuation({ (c: CheckedContinuation<URL?, Never>) in
               _ = p.loadObject(ofClass: URL.self) { u, _ in c.resume(returning: u?.isFileURL == true ? u : nil) }
           }) {
            return u
        }
        for id in p.registeredTypeIdentifiers {
            guard let t = UTType(id), mediaTypes.contains(where: { t.conforms(to: $0) }) else { continue }
            if let u = await fileRep(p, t) { return u }
            if let u = await dataRep(p, t) { return u }
        }
        return nil
    }

    /// 承诺的文件（"照片"、浏览器）：系统交给我们的临时文件只在回调里有效，马上复制出来
    private static func fileRep(_ p: NSItemProvider, _ t: UTType) async -> URL? {
        let name = p.suggestedName
        return await withCheckedContinuation { (c: CheckedContinuation<URL?, Never>) in
            _ = p.loadFileRepresentation(forTypeIdentifier: t.identifier) { url, _ in
                guard let url else { c.resume(returning: nil); return }
                let dest = tempURL(name: name ?? url.deletingPathExtension().lastPathComponent, type: UTType(filenameExtension: url.pathExtension) ?? t)
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    c.resume(returning: normalize(dest))
                } catch { c.resume(returning: nil) }
            }
        }
    }

    /// 只有数据（浏览器里拖出来的图片）：写到临时文件
    private static func dataRep(_ p: NSItemProvider, _ t: UTType) async -> URL? {
        let name = p.suggestedName
        return await withCheckedContinuation { (c: CheckedContinuation<URL?, Never>) in
            _ = p.loadDataRepresentation(forTypeIdentifier: t.identifier) { data, _ in
                guard let data, !data.isEmpty else { c.resume(returning: nil); return }
                c.resume(returning: write(data, name: name, type: t))
            }
        }
    }

    // MARK: AppKit（输入框上的拖放）

    static func accept(_ pb: NSPasteboard) -> Bool {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            prepare()
            finish(urls, failed: [])
            return true
        }
        // 图片数据先读出来：承诺的文件取不到时用它（拖放结束后剪贴板就没了）
        let fallback: (Data, UTType)? = pb.availableType(from: imageTypes).flatMap { ty in
            pb.data(forType: ty).map { ($0, UTType(ty.rawValue) ?? .png) }
        }
        if let rs = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver], !rs.isEmpty {
            prepare()
            let dir = tempDir()
            let usedFallback = Flag()
            for r in rs {
                r.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: promiseQueue) { url, error in
                    let u = error == nil ? normalize(url) : nil
                    Task { @MainActor in
                        if let u { finish([u], failed: []) }
                        else if let (d, t) = fallback, !usedFallback.on, let u = write(d, name: nil, type: t) {
                            usedFallback.on = true
                            finish([u], failed: [])
                        } else {
                            finish([], failed: [url.lastPathComponent])
                        }
                    }
                }
            }
            return true
        }
        if let (d, t) = fallback, let u = write(d, name: nil, type: t) {
            prepare()
            finish([u], failed: [])
            return true
        }
        nothing()
        return false
    }

    private final class Flag: @unchecked Sendable { var on = false }

    private static let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    // MARK: 收尾

    /// 归档页没有输入框：切到新对话（保留已选的文件夹）
    private static func prepare() {
        let store = AgentsStore.shared
        if store.conv == nil && store.showArchive { store.newChat(keepFolder: true) }
    }

    private static func finish(_ urls: [URL], failed: [String]) {
        if !urls.isEmpty { AgentsStore.shared.addFiles(urls) }
        if !failed.isEmpty {
            let what = failed.count == 1 ? "“\(failed[0])”" : String(localized: "\(failed.count) items")
            Toasts.shared.show(String(localized: "Couldn't read \(what) from the drop. Save it to a file first, then drop or attach the file."), error: true, seconds: 6)
        }
    }

    private static func nothing() {
        Toasts.shared.show(String(localized: "Nothing to attach: drop files or images."), error: true, seconds: 4)
    }

    // MARK: 临时文件

    private nonisolated static func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spark-agents-drop", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.prefix(8).description, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private nonisolated static func tempURL(name: String?, type: UTType) -> URL {
        var base = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        if base.isEmpty { base = type.conforms(to: .image) ? "dropped-image" : "dropped-file" }
        let ext = type.preferredFilenameExtension ?? ""
        let file = ext.isEmpty || base.lowercased().hasSuffix("." + ext) ? base : base + "." + ext
        return tempDir().appendingPathComponent(file)
    }

    private nonisolated static func write(_ data: Data, name: String?, type: UTType) -> URL? {
        let url = tempURL(name: name, type: type)
        do { try data.write(to: url); return normalize(url) } catch { return nil }
    }

    /// TIFF / BMP → PNG，HEIC / HEIF → JPEG（助手读得了；TIFF 往往也大得多）；其余原样
    private nonisolated static func normalize(_ url: URL) -> URL {
        guard let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .image),
              ![UTType.png, .jpeg, .gif, .webP].contains(where: { t.conforms(to: $0) }),
              let data = try? Data(contentsOf: url), let rep = NSBitmapImageRep(data: data) else { return url }
        let heic = t.conforms(to: .heic) || t.conforms(to: .heif)
        guard let out = heic ? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) : rep.representation(using: .png, properties: [:]) else { return url }
        let dest = url.deletingPathExtension().appendingPathExtension(heic ? "jpg" : "png")
        do { try out.write(to: dest); return dest } catch { return url }
    }
}

// MARK: - 整个区域的拖放目标 + 遮罩

struct AgentsDropTarget: ViewModifier {
    @State private var drop = AgentsDropState.shared
    @State private var store = AgentsStore.shared
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: AgentsDrop.types, isTargeted: $targeted) { AgentsDrop.accept($0) }
            .onChange(of: targeted) { drop.overArea = targeted }
            .overlay {
                if drop.targeted { overlay.transition(.opacity) }
            }
            .animation(.smooth(duration: 0.18), value: drop.targeted)
    }

    private var overlay: some View {
        let machine = Agents.targetName(store.curTarget)
        let line = store.conv == nil && store.showArchive
            ? String(localized: "Drop to attach to a new chat on \(machine)")
            : String(localized: "Drop files to upload to \(machine)")
        return ZStack {
            Color.black.opacity(0.16)
            RoundedRectangle(cornerRadius: Radius.outer, style: .continuous)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: Radius.outer, style: .continuous))
                .padding(EdgeInsets(top: 6, leading: 10, bottom: 10, trailing: 10))
            Label(line, systemImage: "arrow.down.doc")
                .font(.title3.weight(.medium))
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .glassEffect(.regular, in: .capsule)   // 浮在内容上的提示：功能层，允许玻璃
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
