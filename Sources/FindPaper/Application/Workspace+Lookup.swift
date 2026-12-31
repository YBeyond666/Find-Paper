import Foundation

extension Workspace {
    /// Read-only metadata traffic has a separate process. Queue writes still use the serial worker.
    func startLookup(_ query: String) {
        let payload: [String: Any] = ["protocolVersion": WorkerProtocol.version,
            "action": WorkerAction.lookup.rawValue, "query": query, "source": searchSource.rawValue,
            "venue": venue, "year": year]
        if !primaryBusy { stage = "正在查询论文…"; outcome = "normal" }
        searchNote = "正在查找…"
        searchRunning = true
        if [.auto, .openalex].contains(searchSource) {
            Task {
                let key = await Task.detached { OpenAlexCredentials.openAlexKey() }.value
                guard searchStatus == .searching else { lookupEnded(); return }
                var authorized = payload
                if !key.isEmpty { authorized["openalexKey"] = key }
                launchLookup(authorized)
            }
        } else { launchLookup(payload) }
    }

    private func launchLookup(_ payload: [String: Any]) {
        do {
            try lookupSession.start(JSONSerialization.data(withJSONObject: payload),
                event: { [weak self] line in self?.lookupEvent(line) },
                exit: { [weak self] _ in self?.lookupEnded() },
                failed: { [weak self] in self?.lookupEnded() })
        } catch {
            searchFailed("无法启动检索服务，请检查安装包。")
            lookupEnded()
        }
    }

    func cancelLookup() {
        guard searchRunning, searchStatus != .cancelled else { return }
        if requestedRevision == nil { discardPreview() }
        searchStatus = .cancelled
        searchNote = "已取消查找。"
        if !primaryBusy { stage = searchNote; outcome = "cancelled" }
        lookupSession.cancel { [weak self] in self?.lookupEnded() }
    }

    private func lookupEvent(_ line: Data) {
        guard searchStatus == .searching else { return }
        do {
            let event = try WorkerMessage.decode(line)
            switch event.event {
            case .preview:
                preview(try WorkerMessage.rows(Paper.self, from: line), message: event.message ?? "")
            case .papers:
                let rows = try WorkerMessage.rows(Paper.self, from: line)
                if requestedRevision != nil { finishRevision(rows) }
                else { showSearchResults(rows, warning: event.warning ?? "") }
            case .error: searchFailed(event.message ?? "检索来源未返回结果。请重新尝试。")
            default: break
            }
        } catch { searchFailed("无法读取检索结果。请重试或切换检索来源。") }
    }

    private func lookupEnded() {
        resolvePreviews([])
        requestedRevision = nil
        searchRunning = false
        if searchStatus == .searching { searchFailed("检索进程未返回结果。请重新尝试。") }
        if terminationReply != nil { finishTerminationIfRequested() }
        else if !primaryBusy && !pendingInstitutionIDs.isEmpty { continueInstitutionQueue() }
    }
}
