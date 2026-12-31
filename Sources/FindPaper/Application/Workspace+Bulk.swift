import Foundation

struct BulkSubmission {
    struct Pick: Equatable {
        let row: UUID
        let paperID: String
    }
    let server, category, name, output: String
    let single: UUID?
    let picks: [Pick]
    let description: String
}

extension Workspace {
    var canWriteSelection: Bool {
        !working && !openingQueue && !terminating && !readOnlyLibrary && !serverID.isEmpty &&
            queue != nil && !persistenceFailed && !cancelling
    }

    var bulkBlocker: String? {
        if readOnlyLibrary || serverID.isEmpty { return "请先连接可写的 Zotero 文库。" }
        if openingQueue { return "正在读取队列…" }
        if queue == nil || persistenceFailed { return "队列暂不可写，请检查队列提示。" }
        if !canWriteSelection { return "正在处理其他任务，完成后即可入队。" }
        if !collections.contains(where: { $0.id == bulk.target }) { return "请先选择下方的 Zotero 分类。" }
        return nil
    }

    func queuedPaper(for row: BulkRow) -> Paper? {
        guard let id = row.queuedJob, let i = jobPositions[id] else { return nil }
        let job = jobs[i]
        guard job.serverID == serverID, job.collection == bulk.target, job.mode == bulk.mode else { return nil }
        if let selected = row.selected { return job.paper.matches(selected) ? job.paper : nil }
        return row.choices.contains(where: { job.paper.matches($0) }) ? job.paper : nil
    }

    private func resolvedPicks(_ single: UUID?) -> [(BulkSubmission.Pick, Paper)] {
        bulk.rows.compactMap { row in
            if let single, single != row.id { return nil }
            guard let paper = single == nil ? row.selected : row.directCandidate else { return nil }
            return (BulkSubmission.Pick(row: row.id, paperID: paper.id), paper)
        }
    }

    func bulkSubmission(single: UUID? = nil) -> BulkSubmission? {
        guard bulkBlocker == nil, let category = collections.first(where: { $0.id == bulk.target }),
              PaperOutput(rawValue: bulk.mode) != nil else { return nil }
        let pairs = resolvedPicks(single)
        guard let first = pairs.first?.1 else { return nil }
        let description = pairs.count == 1 ? first.title + "\n" + first.versionDescription : "已选 \(pairs.count) 篇"
        return BulkSubmission(server: serverID, category: category.id, name: category.name,
                              output: bulk.mode, single: single, picks: pairs.map(\.0), description: description)
    }

    @discardableResult
    func commitBulk(_ submission: BulkSubmission) async -> Bool {
        let pairs = resolvedPicks(submission.single)
        guard bulkBlocker == nil, !pairs.isEmpty, submission.server == serverID, let queue,
              submission.category == bulk.target, submission.output == bulk.mode,
              PaperOutput(rawValue: submission.output) != nil, submission.picks == pairs.map(\.0),
              let category = collections.first(where: { $0.id == submission.category && $0.name == submission.name }) else {
            bulk.notice = "选择、文库或分类已变化，请重新核对。"
            return false
        }
        let papers = pairs.map(\.1)
        let ids = Set(submission.picks.map(\.paperID))
        let plan = EnqueuePlan(jobs: jobs, batchIDs: [], matching: papers, checked: ids, explicit: ids,
            paperTitle: papers[0].title, localPDF: nil, selectedPDFLabel: nil, collection: category,
            serverID: submission.server, mode: submission.output, searchRunning: false)
        savingQueue = true
        defer { finishQueueWrite() }
        do {
            let change = try await Task.detached(priority: .userInitiated) {
                let delta = plan.prepare(appendOnly: true)
                if !delta.added.isEmpty { try queue.insertNew(delta.added) }
                return delta
            }.value
            if !change.added.isEmpty { jobs += change.added }
            bulk.didCommit(submission.picks, queueIDs: change.queueIDs)
            bulk.notice = change.added.isEmpty ? "所选论文已在队列中。" : "已入队 \(change.added.count) 篇。"
            if !change.added.isEmpty && change.duplicates > 0 {
                bulk.notice += "已跳过 \(change.duplicates) 条重复选择。"
            }
            stage = bulk.notice
            outcome = "normal"
            return true
        } catch {
            bulk.notice = "保存失败，未更改队列。\(error.localizedDescription)"
            return false
        }
    }

    /// Re-evaluate eligibility at confirmation time. Even safe retries only return to waiting.
    func retryNetwork(_ ids: Set<UUID>) async {
        guard canWriteSelection, let queue, !ids.isEmpty else { return }
        let categories = Set(collections.map(\.id))
        var changed = [QueueJob]()
        for var job in jobs where ids.contains(job.id) && job.repairGroup(server: serverID, collections: categories) == .network {
            job.prepareRetry()
            changed.append(job)
        }
        guard changed.count == ids.count else {
            stage = "任务或文库状态已变，请重新核对。"
            return
        }
        savingQueue = true
        defer { finishQueueWrite() }
        do {
            let updates = changed
            try await Task.detached(priority: .userInitiated) { try queue.save(updates) }.value
            var snapshot = jobs
            for job in updates {
                if let index = jobPositions[job.id] { snapshot[index] = job }
            }
            jobs = snapshot
            stage = "\(updates.count) 篇已回到等待队列，尚未启动。"
            outcome = "normal"
        } catch { queueProblem = "重试未保存。\(error.localizedDescription)" }
    }
}
