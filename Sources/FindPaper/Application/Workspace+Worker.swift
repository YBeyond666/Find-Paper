import AppKit
import Foundation

extension Workspace {
    @discardableResult
    func run(_ action: WorkerAction, _ parameters: [String: Any] = [:], jobs: [QueueJob] = [], starting: String) -> Bool {
        guard !working else { return false }
        let probing = action == .checkZotero || action == .checkPDF2zh
        let checkingConnection = action == .checkZotero || action == .collections
        var payload = parameters
        var updateResponse: URL?
        let endpoint = parameters["zoteroURL"] as? String ?? zoteroEndpoint
        payload["protocolVersion"] = WorkerProtocol.version
        payload["action"] = action.rawValue
        payload["zoteroURL"] = endpoint
        if action == .importPaper || action == .batch {
            payload["pdf2zhDirectory"] = pdf2zhDirectory
            if !pdf2zhDirectory.isEmpty {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("find-paper-pdf2zh-\(UUID().uuidString)")
                updateResponse = url
                payload["pdf2zhUpdateResponse"] = url.path
            }
        }
        if action == .checkPDF2zh, let path = parameters["pdf2zhDirectory"] as? String {
            pdf2zhEnvironmentReport = PDF2zhEnvironmentReport(directory: path, state: .checking, message: starting)
        }
        if checkingConnection {
            connectionReport = ZoteroConnectionReport(endpoint: endpoint, state: .checking, message: starting)
        }
        guard workerSession.isAvailable else {
            let message = "内置 Python 或后台脚本不完整，请重新安装 Find Paper。"
            if checkingConnection { reportConnection(.failed, message) }
            if action == .checkPDF2zh { reportPDF2zh(.incomplete, message) }
            if !probing { outcome = "error"; stage = message }
            return false
        }
        activeAction = action
        pdf2zhUpdateResponse = updateResponse
        if !probing { outcome = "normal"; stage = starting }
        primaryBusy = true
        cancelling = false

        if action == .batch {
            preparingBatch = true
            let request = BatchRequest(parameters: payload, jobs: jobs)
            Task {
                let data = await Task.detached(priority: .userInitiated) { try? request.encode() }.value
                preparingBatch = false
                if cancelling { ended(1); return }
                guard let data else { failedToLaunch(); return }
                _ = launchWorker(data)
            }
            return true
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            failedToLaunch()
            return false
        }
        return launchWorker(data)
    }

    private func launchWorker(_ jobData: Data) -> Bool {
        do {
            try workerSession.start(jobData,
                event: { [weak self] line in self?.afterCommit { [weak self] in self?.consume(line) } },
                exit: { [weak self] code in self?.afterCommit { [weak self] in self?.ended(code) } },
                failed: { [weak self] in self?.afterCommit { [weak self] in self?.transportDidFail() } })
        } catch {
            failedToLaunch()
            return false
        }
        return true
    }

    func replyToWorker(_ token: String, decision: String) {
        guard let controlDirectory, UUID(uuidString: token) != nil else { return }
        do {
            try Data(decision.utf8).write(to: controlDirectory.appendingPathComponent(token), options: .atomic)
        } catch {
            stopAfterSaveFailure("无法确认任务状态。")
        }
    }

    func confirmPDF(_ review: PDFReview, accept: Bool, create: Bool = false) {
        guard pdfReview?.id == review.id else { return }
        pdfReview = nil
        replyToWorker(review.id, decision: create && review.allowNew ? "new" : (accept ? "confirm" : "skip"))
    }

    func stopAfterSaveFailure(_ detail: String) {
        persistenceFailed = true
        queueProblem = "状态保存失败，结果未确认。\(detail)"
        cancel()
        stage = queueProblem
        outcome = "error"
    }

    func reportAccess(_ access: String?, count: Int) {
        let read = "读取 · API v3，已读取 \(count) 个分类。"
        if access == "readonly" {
            reportConnection(.readOnly, read + "\n写入 · 缺少文库标识，当前只读。\n授权 · 不可用，请使用 Zotero 10 或以上版本。")
            return
        }
        let authorization: String
        switch access {
        case "verified": authorization = "本次写入已验证"
        case "denied": authorization = "未获授权，请在 Zotero 中重新允许"
        case "cached": authorization = "有本机凭据，待写入验证"
        default: authorization = "尚未验证，首次写入时请求授权"
        }
        reportConnection(access == "denied" ? .denied : .ready, read + "\n写入 · 已识别本地写入接口。\n授权 · " + authorization + "。")
    }

    private func consume(_ line: Data) {
        guard !persistenceFailed else { return }
        let event: WorkerMessage
        do {
            event = try WorkerMessage.decode(line)
        } catch {
            let reason = "后台消息格式或协议版本不兼容，请检查安装包。"
            if batchActive { stopAfterSaveFailure(reason) }
            else { stage = reason; outcome = "error" }
            return
        }
        if event.event == .confirm {
            guard !cancelling, let token = event.token, UUID(uuidString: token) != nil,
                  let title = event.title, let controlDirectory else { return }
            pdfReview = PDFReview(id: token, title: title, doi: event.doi ?? "",
                                  file: controlDirectory.appendingPathComponent(token + ".pdf"),
                                  existingItem: event.existingItem, hasPreview: event.hasPreview ?? true,
                                  allowNew: event.allowNew == true)
            return
        }
        if event.event == .update {
            if !cancelling, pdf2zhUpdateResponse != nil,
               let current = event.currentVersion, let latest = event.latestVersion {
                pdf2zhUpdate = PDF2zhUpdate(current: current, latest: latest)
                showsPDF2zhUpdate = true
            }
            return
        }
        if activeAction == .checkZotero {
            if event.event == .connection, let count = event.count {
                reportAccess(event.access, count: count)
            } else if let message = event.message {
                reportConnection(.failed, message)
            }
            return
        }
        if activeAction == .checkPDF2zh {
            if let message = event.message {
                reportPDF2zh(event.ready == true ? (event.warning == nil ? .ready : .warning) : .incomplete, message)
            }
            return
        }
        if let id = event.jobID {
            if let access = event.access, connectionReport?.endpoint == zoteroEndpoint,
               let position = jobPositions[id], jobs[position].serverID == serverID {
                reportAccess(access, count: collections.count)
            }
            consumeQueue(event, id: id)
            return
        }
        if let message = event.message {
            if event.event == .status, let progress = event.progress {
                stage = "\(message) · \(progress)%"
            } else {
                stage = message
            }
        }
        switch event.event {
        case .collections:
            guard let rows = try? WorkerMessage.rows(Collection.self, from: line) else { return }
            collections = rows
            let newID = event.serverID ?? ""
            let rememberedID = defaults.string(forKey: "selectedCollectionServerID")
            let canRestore = rememberedID == newID || (rememberedID == nil && zoteroEndpoint == Self.defaultZoteroEndpoint)
            let saved = canRestore ? (defaults.string(forKey: "selectedCollection") ?? "") : ""
            if serverID != newID || !rows.contains(where: { $0.id == target }) {
                target = rows.contains(where: { $0.id == saved }) ? saved : ""
            }
            readOnlyLibrary = newID.isEmpty
            serverID = newID
            reportAccess(newID.isEmpty ? "readonly" : event.access, count: rows.count)
            if newID.isEmpty {
                target = ""
                stage = "Zotero 只读，当前版本不能自动入库。"
                return
            }
            stage = rows.isEmpty ? "请先在 Zotero 创建一个分类。" : "Zotero 已连接。"
        case .filed:
            zoteroKey = event.key ?? ""
            tag = event.tag ?? ""
        case .diagnostic:
            if let path = event.path { diagnosticURL = URL(fileURLWithPath: path) }
        case .error:
            outcome = "error"
            if activeAction == .collections {
                readOnlyLibrary = false
                serverID = ""
                collections = []
                target = ""
                reportConnection(.failed, stage)
            }
        case .cancelled:
            outcome = "cancelled"
        case .complete:
            let result = event.outcome ?? "done"
            outcome = result == "failed" ? "error" : result
        case .finished:
            (stage, outcome) = QueueCoordinator.summary(jobs.filter { batchIDs.contains($0.id) })
        case .paused:
            if event.access == "changed" {
                stopped = true
                serverID = ""
                target = ""
                collections = []
                stage = event.message ?? "文库已变化，队列已暂停。"
                outcome = "error"
                connectionReport = ZoteroConnectionReport(endpoint: zoteroEndpoint, state: .failed, message: stage)
                return
            }
            stage = "队列已暂停，\(waitingCount) 篇等待。"
        default: break
        }
    }

    func ended(_ exitCode: Int32) {
        defer { finishTerminationIfRequested() }
        clearPDF2zhUpdate()
        primaryBusy = false
        cancelling = false
        let action = activeAction
        activeAction = nil
        let continueInstitutions = action == .batch && exitCode == 0 && !stopped && !pauseRequested
            && terminationReply == nil && queueProblem.isEmpty
        if action == .checkZotero {
            if connectionReport?.state == .checking { reportConnection(.failed, "连接检查未返回结果，请重试。") }
            return
        }
        if action == .checkPDF2zh {
            if pdf2zhEnvironmentReport?.state == .checking {
                reportPDF2zh(.incomplete, "环境检测未返回结果，请重试。")
            }
            return
        }
        if action == .collections, connectionReport?.state == .checking {
            reportConnection(.failed, "连接检查未返回结果，请重试。")
        }
        if persistenceFailed {
            for index in jobs.indices where jobs[index].state == .running && batchIDs.contains(jobs[index].id) {
                jobs[index].state = .interrupted
                jobs[index].progress = nil
                jobs[index].message = queueProblem
            }
            pendingInstitutionIDs.removeAll()
            stage = queueProblem
            outcome = "error"
            clearBatch()
            return
        }
        if batchActive {
            for index in jobs.indices where jobs[index].state == .running && batchIDs.contains(jobs[index].id) {
                var job = jobs[index]
                job.markInterrupted()
                if !save([job]) {
                    stopAfterSaveFailure(queueProblem)
                    job.message = queueProblem
                    jobs[index] = job
                    pendingInstitutionIDs.removeAll()
                    clearBatch()
                    return
                }
                jobs[index] = job
            }
            if stopped && outcome != "error" {
                stage = "队列已停止，未开始的任务保留在队列中。"
                outcome = "cancelled"
            }
        }
        clearBatch()
        if exitCode != 0 && outcome == "normal" {
            stage = "处理进程意外退出。可以重新尝试。" + (workerSession.diagnostic.map { "（\($0)）" } ?? "")
            outcome = "error"
        }
        if continueInstitutions {
            continueInstitutionQueue()
        } else if action == .batch {
            pendingInstitutionIDs.removeAll()
        }
    }

    private func transportDidFail() {
        let message = "无法与 Python 后台进程通信。可重新尝试，队列已保存的内容会保留。"
        if activeAction == .collections || activeAction == .checkZotero { reportConnection(.failed, message) }
        if activeAction == .checkPDF2zh { reportPDF2zh(.incomplete, message) }
        if activeAction != .checkZotero && activeAction != .checkPDF2zh { stage = message; outcome = "error" }
        ended(1)
    }

    private func failedToLaunch() {
        defer { finishTerminationIfRequested() }
        clearPDF2zhUpdate()
        primaryBusy = false
        cancelling = false
        pendingInstitutionIDs.removeAll()
        clearBatch()
        let message = "无法启动内置 Python，请重新安装 Find Paper。"
        if activeAction == .collections || activeAction == .checkZotero { reportConnection(.failed, message) }
        if activeAction == .checkPDF2zh { reportPDF2zh(.incomplete, message) }
        if activeAction != .checkZotero && activeAction != .checkPDF2zh { stage = message; outcome = "error" }
        activeAction = nil
    }
}
