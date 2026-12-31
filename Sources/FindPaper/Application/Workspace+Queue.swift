import AppKit
import Foundation

extension Workspace {
    func importPaper() async {
        guard canImport, selected?.institution != .cnki || localPDF != nil || selected?.hasDirectLocator == true else { return }
        if let added = await enqueue(startImmediately: true) { runBatch([added]) }
    }

    @discardableResult
    func enqueue(startImmediately: Bool = false) async -> QueueJob? {
        guard canEnqueue, let queue, let collection = collections.first(where: { $0.id == target }) else { return nil }
        let plan = EnqueuePlan(jobs: jobs, batchIDs: batchIDs, matching: matching, checked: checked,
            explicit: checked.filter(explicitChoice), paperTitle: paperTitle, localPDF: localPDF,
            selectedPDFLabel: selectedPDFLabel, collection: collection, serverID: serverID, mode: mode,
            searchRunning: searchRunning)
        savingQueue = true
        defer { finishQueueWrite() }
        let initialProblem = queueProblem
        let delta: EnqueuePlan.Delta
        do {
            delta = try await Task.detached(priority: .userInitiated) {
                let change = plan.prepare()
                try queue.save(change.added + change.replacements.values)
                return change
            }.value
        } catch {
            queueProblem = "无法加入队列。\(error.localizedDescription)"
            return nil
        }
        if !persistenceFailed && queueProblem == initialProblem { queueProblem = "" }
        let added = delta.added, replacements = delta.replacements, duplicates = delta.duplicates
        if !added.isEmpty || !replacements.isEmpty {
            var snapshot = jobs
            for (position, job) in replacements { snapshot[position] = job }
            snapshot += added
            jobs = snapshot
        }
        defaults.set(collection.id, forKey: "selectedCollection")
        defaults.set(plan.serverID, forKey: "selectedCollectionServerID")
        var messages = [String]()
        if !added.isEmpty { messages.append("已入队 \(added.count) 篇") }
        if !replacements.isEmpty { messages.append("已更新 \(replacements.count) 篇的下载来源") }
        if duplicates > 0 { messages.append("队列已有 \(duplicates) 篇，可在原任务中编辑或换源") }
        if plan.searchRunning && deferredPreview == nil { messages.append("检索完成后核对版本") }
        let notice = messages.joined(separator: "，") + "。"
        if batchActive || persistenceFailed || !queueProblem.isEmpty { searchNote = notice }
        else { outcome = "normal"; stage = notice }
        if startImmediately && terminationReply != nil { return nil }
        return added.first ?? replacements.values.first
    }

    func finishQueueWrite() {
        savingQueue = false
        if let rows = deferredPreview {
            deferredPreview = nil
            resolvePreviews(rows)
        }
        if terminationReply != nil { finishTerminationIfRequested() }
        else if !working && queueProblem.isEmpty && !pendingInstitutionIDs.isEmpty { continueInstitutionQueue() }
    }

    func resolvePreviews(_ rows: [Paper]) {
        // The final snapshot can arrive while the initial insert is still in flight.
        // Keep the first result. Worker exit subsequently supplies an empty fallback.
        if savingQueue {
            if deferredPreview == nil { deferredPreview = rows }
            return
        }
        let pending = jobs.indices.filter { jobs[$0].awaitingVerification == true && jobs[$0].state == .waiting }
        guard !pending.isEmpty else { return }
        let index = PaperVersionIndex(rows, positions: .verified)
        let updated = pending.map { i -> QueueJob in
            var job = jobs[i]
            let current = job.paper
            guard !index.invalidates(current), let location = index.position(of: current.id) else {
                job.state = .failed
                job.message = "检索取消、版本冲突或来源未确认。请移除此项并重新检索。"
                return job
            }
            let row = rows[location.row]
            var confirmed = row.choices[location.choice]
            let options = row.publicationOptions.filter { current.samePublication($0) }
            job.sourceOptions = options.count > 1 ? options : nil
            confirmed.versions = nil
            confirmed.pinned = true
            job.paper = confirmed
            job.awaitingVerification = nil
            job.message = "版本已核对，等待启动。"
            return job
        }
        savingQueue = true
        Task {
            defer { finishQueueWrite() }
            let success = await persist(updated)
            var snapshot = jobs
            for (i, job) in zip(pending, updated) {
                if success { snapshot[i] = job }
                else {
                    // Never let a different lookup confirm a failed verification.
                    snapshot[i].state = .failed
                    snapshot[i].message = "来源核对结果未能保存，请移除此项并重新检索。"
                }
            }
            jobs = snapshot
        }
    }

    func switchSource(_ id: UUID, to choice: Paper?) async {
        guard !working, let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].canSwitchSource,
              let options = jobs[i].sourceOptions, let next = choice ?? options.first,
              let verified = options.first(where: { $0.id == next.id }), jobs[i].paper.samePublication(verified) else { return }
        var job = jobs[i]
        job.protectRecovery()
        job.setSource(verified, automatic: choice == nil)
        if await saveRow(job, at: i, changedSource: true) { stage = job.message }
    }

    func runQueue() {
        guard canStartQueue else { return }
        pendingInstitutionIDs = jobs.filter { $0.state == .needsFullText && institutionRequest(for: $0) != nil }.map(\.id)
        let waiting = jobs.filter { $0.state == .waiting && $0.awaitingVerification != true }
        if waiting.isEmpty {
            continueInstitutionQueue()
        } else {
            runBatch(waiting)
        }
    }

    func continueInstitutionQueue() {
        guard !working else { return }
        while !pendingInstitutionIDs.isEmpty {
            let id = pendingInstitutionIDs.removeFirst()
            if let job = jobs.first(where: { $0.id == id && $0.state == .needsFullText }),
               let request = institutionRequest(for: job) {
                startInstitution(request, inBackground: true)
                return
            }
        }
    }

    func runBatch(_ waiting: [QueueJob]) {
        guard !terminating, !working, !readOnlyLibrary, !waiting.isEmpty,
              !waiting.contains(where: { $0.awaitingVerification == true }), queue != nil else { return }
        let blocked = waiting.filter { $0.paper.isReferenceOnly }.map { original in
            var job = original
            job.state = .failed
            job.reason = .unavailable
            job.message = job.paper.restriction
            job.progress = nil
            return job
        }
        if !blocked.isEmpty {
            guard save(blocked) else { return }
            var snapshot = jobs
            for job in blocked {
                if let index = jobPositions[job.id] { snapshot[index] = job }
            }
            jobs = snapshot
            stage = blocked[0].message
            outcome = "error"
        }
        let waiting = waiting.filter { !$0.paper.isReferenceOnly }
        guard !waiting.isEmpty else { continueInstitutionQueue(); return }
        do {
            let control = FileManager.default.temporaryDirectory
                .appendingPathComponent("find-paper-control-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: control, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            controlDirectory = control
            persistenceFailed = false
            batchIDs = Set(waiting.map(\.id))
            batchActive = true
            stopped = false
            let request = FileManager.default.temporaryDirectory.appendingPathComponent("find-paper-pause-\(UUID().uuidString)")
            pauseFile = request
            zoteroKey = ""
            tag = ""
            diagnosticURL = nil
            if !run(.batch, ["pausePath": request.path, "controlDirectory": control.path], jobs: waiting,
                    starting: "正在启动队列 · \(waiting.count) 篇…") {
                pendingInstitutionIDs.removeAll()
                clearBatch()
            }
        } catch {
            clearBatch()
            queueProblem = "无法准备任务队列。\(error.localizedDescription)"
        }
    }

    func pauseQueue() {
        guard batchActive, !pauseRequested, !cancelling, let pauseFile else { return }
        do {
            try Data().write(to: pauseFile, options: .atomic)
            pauseRequested = true
            stage = "当前论文处理完后暂停。"
        } catch {
            queueProblem = "无法请求暂停。\(error.localizedDescription)"
        }
    }

    @discardableResult
    func retry(_ id: UUID, restartTranslation: Bool = false) async -> Bool {
        guard !working, let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].awaitingVerification != true, [.failed, .interrupted, .needsFullText].contains(jobs[index].state) else { return false }
        var job = jobs[index]
        if job.requiresLocalPDF == true {
            stage = "请先补传本地 PDF。"
            return false
        }
        guard !job.paper.isReferenceOnly else { return false }
        job.prepareRetry(restart: restartTranslation)
        return await saveRow(job, at: index)
    }

    func tryCampusDirect(_ id: UUID) async {
        guard !working, let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].canTryCampusDirect else { return }
        if jobs[index].state != .waiting {
            guard await retry(id) else { return }
        }
        if jobs.indices.contains(index), jobs[index].id == id, jobs[index].state == .waiting { runBatch([jobs[index]]) }
    }

    func supplement(_ id: UUID) async {
        guard !working, let index = jobPositions[id], jobs[index].canSupplement,
              let pdf = Self.pickPDF(), jobPositions[id] == index else { return }
        _ = await setSupplement(pdf, at: index)
    }

    func setSupplement(_ pdf: URL, at index: Int, label: String? = nil) async -> Bool {
        guard jobs.indices.contains(index), jobs[index].canSupplement else { return false }
        var job = jobs[index]
        job.protectRecovery()
        job.requiresLocalPDF = nil
        job.localPDF = pdf.path
        job.localLabel = label
        job.state = .waiting
        job.message = label == nil ? "原文已选定，开始队列后继续入库。" : "机构原文已就绪，继续入库。"
        job.reason = nil
        job.phase = nil
        job.progress = nil
        return await saveRow(job, at: index)
    }

    private func saveRow(_ job: QueueJob, at index: Int, changedSource: Bool = false) async -> Bool {
        guard !busy, jobs.indices.contains(index), jobs[index].id == job.id else { return false }
        savingQueue = true
        defer { finishQueueWrite() }
        guard await persist([job]) else { return false }
        if !changedSource {
            applyWorkerRow(job, at: index)
        } else {
            jobs[index] = job
        }
        return true
    }

    func openPaperPage(_ job: QueueJob) {
        let url = Self.webURL(job.fullTextPage ?? "") ?? Self.webURL(job.paper.url)
            ?? (job.paper.source == "中国知网" ? Self.cnkiSearchURL(job.paper.title) : nil)
        if let url { NSWorkspace.shared.open(url) }
    }

    private func persist(_ updates: [QueueJob]) async -> Bool {
        guard let queue else { return false }
        do {
            try await Task.detached(priority: .userInitiated) { try queue.save(updates) }.value
            if !persistenceFailed { queueProblem = "" }
            return true
        } catch {
            queueProblem = "无法保存任务。\(error.localizedDescription)"
            return false
        }
    }

    func edit(_ replacement: QueueJob) async -> String? {
        guard !working, let index = jobs.firstIndex(where: { $0.id == replacement.id }),
              jobs[index].state != .done, jobs[index].awaitingVerification != true, !serverID.isEmpty,
              let collection = collections.first(where: { $0.id == replacement.collection }) else { return "任务状态或文库已变化，请重新核对分类。" }
        var job = replacement
        job.protectRecovery()
        if job.requiresLocalPDF == true && job.localPDF.isEmpty { return "请重新选择备份中引用的本地 PDF。" }
        job.requiresLocalPDF = nil
        job.collectionName = collection.name
        if job.localPDF != jobs[index].localPDF { job.localLabel = nil }
        if job.localPDF != jobs[index].localPDF || job.serverID != serverID { job.originalSaved = false }
        if job.serverID != serverID {
            guard !job.hasPriorTranslation && job.requireExistingItem != true && job.zoteroKey.isEmpty else {
                return "该任务已有写入或翻译记录。请切回原文库恢复。"
            }
            job.zoteroKey = ""
            job.translation = nil
            job.restartTranslation = nil
            job.needsTranslationReview = nil
        }
        job.serverID = serverID
        let needsCNKIPDF = job.paper.institution == .cnki && !job.paper.hasDirectLocator && job.localPDF.isEmpty && !job.originalSaved
        job.state = needsCNKIPDF ? .needsFullText : .waiting
        job.diagnostic = nil
        job.message = needsCNKIPDF ? "在应用内打开知网机构入口，下载后继续此任务。" : ""
        job.phase = nil
        job.reason = needsCNKIPDF ? .access : nil
        job.progress = nil
        savingQueue = true
        defer { finishQueueWrite() }
        guard await persist([job]) else { return queueProblem.isEmpty ? "无法写入队列。草稿已保留。" : queueProblem }
        jobs[index] = job
        pruneInstitutionFiles()
        return nil
    }

    func remove(_ id: UUID) async {
        guard jobs.contains(where: { $0.id == id }) else { return }
        await removeJobs([id], notice: "已从队列移除任务。")
    }

    func clearCompleted() async {
        let ids = Set(jobs.lazy.filter { $0.state == .done }.map(\.id))
        await removeJobs(ids, notice: "已移除 \(ids.count) 条已完成任务。")
    }

    func clearQueue() async {
        await removeJobs(Set(jobs.map(\.id)), notice: "已清空队列。")
    }

    private func removeJobs(_ ids: Set<UUID>, notice: String) async {
        guard canClearQueue, let queue, !ids.isEmpty else { return }
        clearingQueue = true
        defer { clearingQueue = false; finishTerminationIfRequested() }
        let directory = translationFiles
        do {
            let failures = try await Task.detached(priority: .userInitiated) { () throws -> Set<URL> in
                try queue.remove(ids)
                let fm = FileManager.default
                let files = ids.map { directory.appendingPathComponent($0.uuidString, isDirectory: true) }
                return Set(files.filter { url in
                    guard fm.fileExists(atPath: url.path) else { return false }
                    do { try fm.removeItem(at: url); return false } catch { return true }
                })
            }.value
            cleanupFailures.formUnion(failures)
            jobs.removeAll { ids.contains($0.id) }
            pendingInstitutionIDs.removeAll { ids.contains($0) }
            pruneInstitutionFiles()
            queueProblem = ""
            outcome = "normal"
            stage = notice
        } catch {
            queueProblem = "无法移除任务。\(error.localizedDescription)"
        }
    }

    private func removeTranslationFiles(for id: UUID) {
        let directory = translationFiles.appendingPathComponent(id.uuidString, isDirectory: true)
        removeOwnedFile(directory)
    }

    func removeOwnedFile(_ file: URL) {
        do {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            cleanupFailures.remove(file)
        } catch { cleanupFailures.insert(file) }
    }

    func retryCleanup() {
        for file in cleanupFailures where file.deletingLastPathComponent().path == translationFiles.path {
            if !jobs.contains(where: { $0.id.uuidString == file.lastPathComponent && $0.state != .done }) {
                removeOwnedFile(file)
            }
        }
        pruneInstitutionFiles()
    }

    func exportQueue() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Find Paper 队列备份.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let snapshot = QueueBackup(jobs: jobs, unreadable: rejectedRows)
        Task {
            do {
                try await Task.detached {
                    let data = try JSONEncoder().encode(snapshot)
                    try data.write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                }.value
                stage = "已导出队列和隔离记录。"
            } catch { stage = "导出队列失败。\(error.localizedDescription)" }
        }
    }

    func save(_ jobs: [QueueJob]) -> Bool {
        guard let queue else { return false }
        do {
            try queue.save(jobs)
            queueProblem = ""
            return true
        } catch {
            queueProblem = "无法保存任务进度。\(error.localizedDescription)"
            return false
        }
    }

    func afterCommit(_ next: @escaping () -> Void) {
        if committingEvent { delayedEvents.append(next) }
        else { next() }
    }

    private func drainEvents() {
        committingEvent = false
        while !committingEvent && !delayedEvents.isEmpty {
            delayedEvents.removeFirst()()
        }
        if delayedEvents.isEmpty { delayedEvents = [] }
    }

    func consumeQueue(_ event: WorkerMessage, id: UUID) {
        guard batchIDs.contains(id), let index = jobPositions[id] else { return }
        guard let change = QueueCoordinator.reduce(jobs[index], event: event, ownsFile: { institutionFile($0) != nil }) else { return }
        let job = change.job
        if !change.durable {
            activity.tick(job)
            return
        }
        guard let queue else { stopAfterSaveFailure("任务队列不可用。"); return }
        committingEvent = true
        queueIO.async {
            let result = Result { try queue.save([job]) }
            DispatchQueue.main.async {
                defer { self.drainEvents() }
                if case .failure(let error) = result {
                    self.stopAfterSaveFailure(error.localizedDescription)
                    return
                }
                self.commitChange(change, event: event, id: id, index: index)
            }
        }
    }

    private func commitChange(_ change: QueueCoordinator.Change, event: WorkerMessage, id: UUID, index: Int) {
        let job = change.job
        if job.state != .running || job.phase != jobs[index].phase { activity.reset() }
        if batchIDs.count == 1 {
            switch event.event {
            case .status: stage = job.message + (job.progress.map { " · \($0)%" } ?? "")
            case .filed: zoteroKey = job.zoteroKey; tag = event.tag ?? ""
            case .diagnostic: diagnosticURL = job.diagnostic.map { URL(fileURLWithPath: $0) }
            default: break
            }
        }
        applyWorkerRow(job, at: index)
        if let token = event.ack { replyToWorker(token, decision: "saved") }
        if job.state == .done { removeTranslationFiles(for: id) }
        if event.event == .complete, job.state == .needsFullText,
           institutionRequest(for: job) != nil, !pendingInstitutionIDs.contains(id) {
            pendingInstitutionIDs.append(id)
        }
        if let stagedToRemove = change.stagedToRemove {
            if localPDF?.path == stagedToRemove { localPDF = nil }
            pruneInstitutionFiles()
        }
    }
}
