import SwiftUI

// MARK: - Mac 版 AgentsExtras 的 iPhone 版本
//
// 共享的 AgentsStore 通过 AgentsExtras 把旁问（/btw、/status …）交给旁问卡片；
// 后台任务追踪（Jobs）和项目（拆分合并、移动）用 Mac 的共享代码；临时提问见 PhoneQuickQuestion.swift。

enum AgentsExtras {
    @MainActor static func hello(_ sid: String, _ n: Int) { AgentsJobs.shared.hello(sid, n) }

    @MainActor static func willApply(_ c: Agents.Conversation, _ e: AgentsJSON) -> Bool {
        let live = AgentsJobs.shared.isLive(c, e)
        if e["type"].str == "spark_btw" {
            AgentsSideNotes.shared.btw(c, e, live: live)
            return true
        }
        return false
    }

    @MainActor static func didApply(_ c: Agents.Conversation) { AgentsJobs.shared.scan(c) }

    @MainActor static func note(_ c: Agents.Conversation, _ head: String, _ text: String) { AgentsSideNotes.shared.note(c, head, text) }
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
