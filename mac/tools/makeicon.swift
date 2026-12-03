// 生成 App 图标：swift tools/makeicon.swift  →  Resources/AppIcon.icns
// macOS 图标网格：1024 画布，824×824 圆角方形（连续曲率，圆角 ≈ 185），居中，带柔和投影。
import SwiftUI
import AppKit

struct IconView: View {
    var body: some View {
        ZStack {
            // 底板：品牌绿（和网页版标志一致），从左上的亮绿到右下的深绿
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.55, green: 0.86, blue: 0.29), Color(red: 0.13, green: 0.56, blue: 0.27)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            // 顶部柔光（像玻璃的高光）
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0)], startPoint: .top, endPoint: .center))
            // 符号：白色 sparkle，带一点深度
            Image(systemName: "sparkle")
                .font(.system(size: 430, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [.white, Color(white: 0.93)], startPoint: .top, endPoint: .bottom))
                .shadow(color: Color(red: 0.05, green: 0.3, blue: 0.1).opacity(0.45), radius: 18, y: 10)
            // 描边高光
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05), .white.opacity(0.2)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 4)
        }
        .frame(width: 824, height: 824)
        .shadow(color: .black.opacity(0.28), radius: 24, y: 14)
        .frame(width: 1024, height: 1024)
    }
}

@MainActor func render(_ size: Int) -> Data {
    let r = ImageRenderer(content: IconView())
    r.scale = CGFloat(size) / 1024
    let cg = r.cgImage!
    let rep = NSBitmapImageRep(cgImage: cg)
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = "build/AppIcon.iconset"
try? fm.removeItem(atPath: set)
try! fm.createDirectory(atPath: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! MainActor.assumeIsolated { render(base) }.write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base).png"))
    try! MainActor.assumeIsolated { render(base * 2) }.write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base)@2x.png"))
}
try! fm.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
try! MainActor.assumeIsolated { render(1024) }.write(to: URL(fileURLWithPath: "build/AppIcon-1024.png"))
print("ok")
