// 只截指定 app 的窗口：winshot <进程名> <输出.png> [窗口序号]
import CoreGraphics
import Foundation
let args = CommandLine.arguments
let owner = args[1], out = args[2], idx = args.count > 3 ? Int(args[3]) ?? 0 : 0
let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
let wins = list.filter { ($0[kCGWindowOwnerName as String] as? String) == owner && ($0[kCGWindowLayer as String] as? Int) == 0 }
guard idx < wins.count, let id = wins[idx][kCGWindowNumber as String] as? Int else { print("no window"); exit(1) }
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p.arguments = ["-x", "-o", "-l", String(id), out]
try p.run(); p.waitUntilExit()
print("ok \(id)")
