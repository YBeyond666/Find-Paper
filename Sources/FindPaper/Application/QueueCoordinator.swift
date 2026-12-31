import Foundation

/// Pure transitions. The caller commits durable changes before acknowledging the Worker.
enum QueueCoordinator {
    static func restore(from store: any QueueRepository) throws -> [QueueJob] {
        var saved = try store.load()
        var interrupted: [QueueJob] = []
        for index in saved.indices where saved[index].awaitingVerification == true && saved[index].state != .failed {
            saved[index].state = .failed
            saved[index].message = "未能完成来源核对，请移除此项并重新检索。"
            interrupted.append(saved[index])
        }
        for index in saved.indices where saved[index].state == .running {
            saved[index].markInterrupted()
            interrupted.append(saved[index])
        }
        try store.save(interrupted)
        return saved
    }

    struct Change {
        let job: QueueJob
        let durable: Bool
        let stagedToRemove: String?
    }

    static func reduce(_ previous: QueueJob, event: WorkerMessage, ownsFile: (String) -> Bool) -> Change? {
        var job = previous
        var durable = true
        var stagedToRemove: String?
        if let message = event.message { job.message = message }
        if let phase = event.phase, let typed = QueuePhase(rawValue: phase) { job.phase = typed }
        if let reason = event.reason { job.reason = QueueReason(rawValue: reason) }
        switch event.event {
        case .started:
            job.state = .running
            job.progress = nil
        case .status:
            job.progress = event.progress.flatMap { (0...100).contains($0) ? $0 : nil }
            // Persist phase boundaries and results. Percentage ticks are only needed while the app is open.
            if job.state == .running, job.phase == previous.phase, job.reason == previous.reason {
                durable = event.ack != nil
            }
        case .filed:
            job.zoteroKey = event.key ?? ""
            job.requireExistingItem = true
        case .translation:
            job.translation = event.checkpoint
            job.restartTranslation = nil
            job.needsTranslationReview = event.needsReview
        case .original:
            job.originalSaved = true
            if ownsFile(job.localPDF) {
                stagedToRemove = job.localPDF
                job.localPDF = ""
                job.localLabel = nil
            }
        case .source:
            job.pdfSource = event.label
            job.pdfURL = event.url
        case .directIssue:
            job.ieeeDirectIssue = event.detail
        case .diagnostic:
            job.diagnostic = event.path
        case .complete:
            switch event.outcome {
            case "done": job.state = .done; job.translation = nil; job.needsTranslationReview = nil; job.restartTranslation = nil
            case "missing": job.state = .needsFullText
            default: job.state = .failed
            }
            job.fullTextPage = event.url
            job.progress = nil
        case .error:
            if event.requireExistingItem == true { job.requireExistingItem = true }
            job.state = .failed
            job.progress = nil
        case .cancelled:
            job.markInterrupted()
        default: return nil
        }
        return Change(job: job, durable: durable, stagedToRemove: stagedToRemove)
    }

    static func summary(_ finished: [QueueJob]) -> (String, String) {
        if finished.count == 1, let job = finished.first {
            return (job.message, job.state == .done ? "done" : job.state == .needsFullText ? "missing" : "error")
        }
        let completed = finished.filter { $0.state == .done }.count
        let failed = finished.filter { $0.state == .failed }.count
        let missing = finished.filter { $0.state == .needsFullText }.count
        var summary = ["本批完成 \(completed) 篇"]
        if missing > 0 { summary.append("\(missing) 篇待补全文") }
        if failed > 0 { summary.append("\(failed) 篇失败") }
        return (summary.joined(separator: "，") + "。", failed > 0 ? "error" : missing > 0 ? "missing" : "done")
    }
}
