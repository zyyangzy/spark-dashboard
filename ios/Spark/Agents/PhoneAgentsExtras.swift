import SwiftUI

// MARK: - Mac 版 AgentsExtras 的 iPhone 版本
//
// 共享的 AgentsStore 通过 AgentsExtras 把旁问（/btw、/status …）交给旁问卡片；
// 后台任务追踪（Jobs）和临时提问（Quick Question）在手机上先不做，这里给最小实现。

enum AgentsExtras {
    @MainActor static func hello(_ sid: String, _ n: Int) {}

    @MainActor static func willApply(_ c: Agents.Conversation, _ e: AgentsJSON) -> Bool {
        if e["type"].str == "spark_btw" {
            AgentsSideNotes.shared.btw(c, e, live: true)
            return true
        }
        return false
    }

    @MainActor static func didApply(_ c: Agents.Conversation) {}

    @MainActor static func note(_ c: Agents.Conversation, _ head: String, _ text: String) { AgentsSideNotes.shared.note(c, head, text) }
}

@MainActor
final class AgentsQuickQuestion {
    static let shared = AgentsQuickQuestion()
    var conv: Agents.Conversation? { nil }
}

@MainActor
final class AgentsJobs {
    static let shared = AgentsJobs()
    func slash(_ c: Agents.Conversation, _ arg: String) async {
        Toasts.shared.show("Jobs are available in Spark for Mac and the web.")
    }
}

@MainActor @Observable
final class AgentsDropState {
    static let shared = AgentsDropState()
    var overArea = false
}

/// 导出的 Markdown：用系统分享面板（共享代码在 iPhone 上调这里）
@MainActor @Observable
final class AgentsExport {
    static let shared = AgentsExport()
    var url: URL?
    static func share(_ url: URL) { shared.url = url }
}
