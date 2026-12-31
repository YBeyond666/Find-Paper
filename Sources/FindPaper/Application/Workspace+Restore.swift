import AppKit
import UniformTypeIdentifiers

extension Workspace {
    func previewBackup() async {
        guard !working, !openingQueue, queue != nil, !serverID.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.title = "选择 Find Paper 队列备份"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let existing = jobs, library = serverID, categories = collections, revision = queueRevision
        let reserved = Set(rejectedRows.compactMap { UUID(uuidString: $0.id) })
        savingQueue = true
        defer { finishQueueWrite() }
        do {
            let plan = try await Task.detached(priority: .userInitiated) {
                try QueueRestorePlan(backup: QueueBackup.read(url), existing: existing, reserved: reserved,
                                     library: library, collections: categories, revision: revision)
            }.value
            if terminationReply == nil { restorePlan = plan }
        } catch {
            queueProblem = "无法读取备份。\(error.localizedDescription)"
        }
    }

    func mergeBackup(_ plan: QueueRestorePlan) async {
        guard !working, !openingQueue, let queue, !plan.additions.isEmpty, plan.library == serverID,
              plan.revision == queueRevision, plan.additions.allSatisfy({ jobPositions[$0.id] == nil }) else {
            queueProblem = "队列或文库已变化，请重新预览备份。"
            return
        }
        savingQueue = true
        defer { finishQueueWrite() }
        do {
            try await Task.detached(priority: .userInitiated) { try queue.insertNew(plan.additions) }.value
        } catch {
            queueProblem = "恢复已回滚，当前记录未被覆盖。\(error.localizedDescription)"
            return
        }
        queueProblem = ""
        jobs += plan.additions
        outcome = "normal"
        stage = "已合并 \(plan.additions.count) 条记录，未完成任务已暂停。"
    }
}
