import Foundation
import Combine

/// A serial batch has one visible live row. Percentage ticks do not republish the workspace.
@MainActor
final class QueueActivity: ObservableObject {
    @Published private(set) var active: QueueJob?
    private var pending: QueueJob?
    private var timer: Task<Void, Never>?

    func tick(_ job: QueueJob) {
        if pending == nil, active?.id == job.id, active?.message == job.message,
           active?.progress == job.progress { return }
        pending = job
        guard timer == nil else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, let self else { return }
            self.active = self.pending
            self.pending = nil
            self.timer = nil
        }
    }

    func reset() {
        timer?.cancel()
        timer = nil
        pending = nil
        if active != nil { active = nil }
    }
}

struct RestoredQueue {
    var store: QueueStore?
    var jobs: [QueueJob] = []
    var rejected: [QueueStore.RejectedRow] = []
    var problem = ""

    init(_ directory: URL) {
        do {
            let db = try QueueStore(directory: directory)
            do {
                jobs = try QueueCoordinator.restore(from: db)
                store = db
            } catch {
                jobs = try db.load()
                problem = "无法写回恢复状态，当前只读，可导出队列。\(error.localizedDescription)"
            }
            rejected = db.rejected
        } catch {
            problem = "任务队列不可用。\(error.localizedDescription)"
        }
    }
}
