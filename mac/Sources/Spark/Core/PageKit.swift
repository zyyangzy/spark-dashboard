import SwiftUI

// MARK: - 列表页共用组件（Models / Docker，和网页版同一套版式）
//
// 网页版的列表不是表格：没有表头、没有分割线和排序箭头，每一行是一块悬停时才显出底色的圆角区域，
// 主要信息（名字 + 小标签）在左，次要信息一行灰字，操作是一排小胶囊按钮靠右。
// 搜索框在它要搜索的卡片里，而不是在窗口工具栏上；页面顶部一行：左边分段切换，右边主操作。

/// 页面顶部一行：左边分段切换，右边主操作（网页 .seg + 右侧蓝色按钮）
struct PageControlRow<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 12) {
            leading
            Spacer(minLength: 12)
            trailing
        }
        .controlSize(.large)
    }
}

/// 卡片里的搜索框：胶囊、淡填充、左边放大镜，有内容时右边一个清除按钮
struct InlineSearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding? = nil
    var busy = false
    var onSubmit: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            field
            if busy { ProgressView().controlSize(.small) }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear")
                .accessibilityLabel("Clear")
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(.fill.tertiary, in: .capsule)
        .overlay(Capsule().strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
    }

    @ViewBuilder private var field: some View {
        let tf = TextField(prompt, text: $text).textFieldStyle(.plain).onSubmit(onSubmit)
        if let focus { tf.focused(focus) } else { tf }
    }
}

/// 列表里的一行：悬停时显出圆角底色；双击执行主操作
struct ListRow<Content: View>: View {
    var selected = false
    var onDoubleClick: (() -> Void)? = nil
    @ViewBuilder var content: Content
    @State private var hover = false

    var body: some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? AnyShapeStyle(Color.accentColor.opacity(0.16)) : AnyShapeStyle(Color.primary.opacity(hover ? 0.05 : 0)))
            }
            .contentShape(.rect(cornerRadius: 12))
            .onHover { hover = $0 }
            .animation(.smooth(duration: 0.15), value: hover)
            .simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleClick?() }, including: onDoubleClick == nil ? .subviews : .all)
    }
}

/// 一列行，行之间一条很淡、两端内缩的线（网页 .hf-row 之间的分隔）；空列表显示提示
struct RowList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var empty: String = ""
    var divided = true
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        if items.isEmpty {
            if !empty.isEmpty {
                Text(empty).font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                    if divided && i > 0 {
                        Rectangle().fill(.separator.opacity(0.45)).frame(height: 0.5).padding(.horizontal, 12)
                    }
                    row(it)
                }
            }
        }
    }
}

/// 行尾的小胶囊按钮（网页 .btn.sm）：灰底；prominent = 蓝底白字；quiet = 更淡（删除这类不常用的）
struct PillButtonStyle: ButtonStyle {
    enum Kind { case normal, prominent, quiet }
    var kind: Kind = .normal
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let large = size == .large || size == .extraLarge
        let small = size == .small || size == .mini
        return configuration.label
            .font(.system(size: large ? 14 : small ? 12 : 13, weight: kind == .prominent ? .semibold : .medium))
            .lineLimit(1)
            .foregroundStyle(kind == .prominent ? AnyShapeStyle(.white) : kind == .quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .padding(.horizontal, large ? 16 : small ? 10 : 12)
            .frame(height: large ? 36 : small ? 24 : 28)
            .background {
                Capsule().fill(kind == .prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(hover ? 0.13 : 0.08)))
                    .brightness(kind == .prominent && hover ? 0.06 : 0)
            }
            .contentShape(.capsule)
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .onHover { hover = $0 }
            .animation(.smooth(duration: 0.15), value: hover)
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static var pillProminent: PillButtonStyle { PillButtonStyle(kind: .prominent) }
    static var pillQuiet: PillButtonStyle { PillButtonStyle(kind: .quiet) }
}

/// 行尾"更多"菜单：圆形 ⋯
struct RowMoreMenu<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Menu { content } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.08), in: .circle)
                .contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More Actions")
        .accessibilityLabel("More")
    }
}

/// 行里的一组次要信息：图标 + 文字（下载数、更新时间等，网页 .hf-meta）
struct MetaItem: View {
    let symbol: String?
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).imageScale(.small).accessibilityHidden(true) }
            Text(text).monospacedDigit()
        }
    }
}

/// 小标签：网页 .tag（浅蓝 = 能力，灰 = 格式）
struct TagChip: View {
    let text: String
    var tint: Color? = nil
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .fixedSize()   // 标签不折行（窄屏上整行放不下时由外层换到下一行）
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.14), in: .capsule)
    }
}

/// 卡片：标题（+ 数量）在左，配件在右，下面是内容；平面玻璃（和 Overview 的卡片一样）
struct PageCard<Accessory: View, Content: View>: View {
    let title: String
    var symbol: String? = nil
    var count: Int? = nil
    var footer: String? = nil
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
                Text(title).font(.system(size: 16, weight: .semibold))
                if let count, count > 0 { Badge(text: "\(count)") }
                Spacer(minLength: 8)
                accessory
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            content
            if let footer {
                Text(.init(footer))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground()
    }
}

extension PageCard where Accessory == EmptyView {
    init(title: String, symbol: String? = nil, count: Int? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, symbol: symbol, count: count, footer: footer, accessory: { EmptyView() }, content: content)
    }
}

/// 页面链接（huggingface.co ↗）
struct CardLink: View {
    let title: String
    let url: URL
    var body: some View {
        Link(destination: url) {
            HStack(spacing: 4) { Text(title); Image(systemName: "arrow.up.right").imageScale(.small) }
        }
        .font(.callout)
    }
}
