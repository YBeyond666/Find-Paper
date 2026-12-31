import Foundation

/// Snapshot the user's choices before yielding. Only the resulting delta may be
/// applied to the live queue, whose running jobs can advance during this save.
struct EnqueuePlan {
    let jobs: [QueueJob]
    let batchIDs: Set<UUID>
    let matching: [Paper]
    let checked: Set<String>
    let explicit: Set<String>
    let paperTitle: String
    let localPDF: URL?
    let selectedPDFLabel: String?
    let collection: Collection
    let serverID: String
    let mode: String
    let searchRunning: Bool

    struct Delta {
        let added: [QueueJob]
        let replacements: [Int: QueueJob]
        let duplicates: Int
        let queueIDs: [String: UUID]
    }

    func prepare(appendOnly: Bool = false) -> Delta {
        var index = QueueIndex()
        for (i, job) in jobs.enumerated() where job.serverID == serverID { index.insert(job, at: i, includeCompleted: appendOnly) }
        var added = [QueueJob]()
        var replacements = [Int: QueueJob]()
        var duplicates = 0
        var queueIDs = [String: UUID]()
        for var paper in matching where !paper.isReferenceOnly && checked.contains(paper.id) {
            let choices = paper.publicationOptions
            let manual = explicit.contains(paper.id)
            paper.versions = nil
            let single = checked.count == 1
            if single && !appendOnly { paper.title = paperTitle.trimmingCharacters(in: .whitespacesAndNewlines) }
            let path = single ? localPDF?.path ?? "" : ""
            if let position = index.candidates(paper).first(where: { i in
                let other = i < jobs.count ? jobs[i] : added[i - jobs.count]
                return (appendOnly || other.localPDF == path) && other.collection == collection.id &&
                    other.mode == mode && other.paper.matches(paper)
            }) {
                if appendOnly {
                    queueIDs[paper.id] = position < jobs.count ? jobs[position].id : added[position - jobs.count].id
                }
                if !appendOnly, position < jobs.count, !searchRunning, !batchIDs.contains(jobs[position].id),
                   manual, jobs[position].canSwitchSource, jobs[position].paper.samePublication(paper),
                   jobs[position].paper.id != paper.id {
                    var updated = jobs[position]
                    updated.sourceOptions = choices
                    updated.setSource(paper, automatic: false)
                    replacements[position] = updated
                } else { duplicates += 1 }
                continue
            }
            var job = QueueJob(paper: paper, collection: collection.id, collectionName: collection.name,
                               serverID: serverID, mode: mode, localPDF: path)
            if choices.count > 1 { job.sourceOptions = choices }
            if paper.edition == "published" && !paper.doi.isEmpty {
                job.automaticSource = !manual
                paper.pinned = true
                job.paper = paper
            }
            if searchRunning {
                job.awaitingVerification = true
                job.message = "已锁定所选版本，等待其他来源核对。"
            }
            if single, !path.isEmpty { job.localLabel = selectedPDFLabel }
            if paper.institution == .cnki, !paper.hasDirectLocator, path.isEmpty {
                job.state = .needsFullText
                job.reason = .access
                job.message = "在应用内打开知网机构入口，下载后继续此任务。"
            }
            index.insert(job, at: jobs.count + added.count)
            if appendOnly { queueIDs[paper.id] = job.id }
            added.append(job)
        }
        return Delta(added: added, replacements: replacements, duplicates: duplicates, queueIDs: queueIDs)
    }
}

extension Paper {
    var publicationOptions: [Paper] {
        choices.filter { samePublication($0) }.map { choice in
            var copy = choice
            copy.versions = nil
            return copy
        }
    }
}
