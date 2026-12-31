import AppKit
import Foundation

extension Workspace {
    static func webURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    static func secureEntry(_ text: String) -> URL? {
        guard let url = webURL(text), InstitutionPolicy.secure(url) else { return nil }
        return url
    }

    func entry(for provider: InstitutionProvider) -> String {
        switch provider {
        case .cnki: cnkiEntry
        case .ieee: ieeeEntry
        case .acm: provider.defaultEntry
        }
    }

    func saveInstitutionEntry(_ value: String, for provider: InstitutionProvider) {
        guard provider != .acm, let normalized = Self.secureEntry(value)?.absoluteString else { return }
        if provider == .cnki { cnkiEntry = normalized }
        else { ieeeEntry = normalized }
        defaults.set(normalized, forKey: provider.settingsKey)
    }

    func saveIEEEDirectTemplate(_ value: String) {
        let template = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard template.isEmpty || IEEEInstitutionTarget.isValidTemplate(template) else { return }
        ieeeDirectTemplate = template
        defaults.set(template, forKey: "ieeeDirectTemplate")
    }

    private func ieeeTarget(for job: QueueJob) -> IEEEInstitutionTarget? {
        guard job.paper.institution == .ieee else { return nil }
        let sameDOI = (job.sourceOptions ?? []).filter { job.paper.samePublication($0) }
        let links = [job.paper.url, job.fullTextPage ?? ""] + job.paper.pdfs + sameDOI.map(\.url)
        let number = links.compactMap(Self.webURL).first(where: { $0.host == "ieeexplore.ieee.org" &&
            IEEEInstitutionTarget.articleNumber($0) != nil }).flatMap(IEEEInstitutionTarget.articleNumber)
        guard let number, let article = Self.webURL("https://ieeexplore.ieee.org/document/" + number) else { return nil }
        return IEEEInstitutionTarget(template: ieeeDirectTemplate, article: article)
    }

    func openInstitution(_ provider: InstitutionProvider, job: QueueJob? = nil, entry override: String? = nil) {
        guard !working, let request = makeInstitutionRequest(provider, job: job, override: override) else { return }
        startInstitution(request, inBackground: false)
    }

    func institutionRequest(for job: QueueJob) -> InstitutionAccessRequest? {
        guard !job.paper.isReferenceOnly, let provider = job.paper.institution,
              let request = makeInstitutionRequest(provider, job: job), request.articleURL != nil else { return nil }
        return request
    }

    private func makeInstitutionRequest(_ provider: InstitutionProvider, job: QueueJob? = nil,
                                        override: String? = nil) -> InstitutionAccessRequest? {
        guard job?.paper.isReferenceOnly != true, let entry = Self.secureEntry(override ?? entry(for: provider)) else { return nil }
        let draft = job == nil && override == nil && selected?.institution == provider
        let paper = job?.paper ?? (draft ? selected : nil)
        let title = job?.paper.title ?? (draft ? paperTitle : "")
        let doi = paper?.doi ?? ""
        let resolvedDOI = doi.isEmpty ? nil : Self.webURL("https://doi.org/" + doi)
        let stored = Self.secureEntry(paper?.url ?? "")
        let fullTextPage = job?.fullTextPage.flatMap(Self.secureEntry)
        let resolvedCNKI = provider == .cnki && stored.map(InstitutionAccessRequest.isCNKIArticle) != true &&
            fullTextPage.map(InstitutionAccessRequest.isCNKIArticle) == true ? fullTextPage : nil
        let page = resolvedCNKI ?? stored ?? resolvedDOI
            ?? (provider == .cnki && !title.isEmpty ? Self.cnkiSearchURL(title) : nil)
        return InstitutionAccessRequest(provider: provider, entry: entry, paperPage: page,
            title: title, doi: doi, jobID: job?.id, acceptsDownload: job != nil || draft,
            ieeeTarget: job.flatMap(ieeeTarget(for:)))
    }

    func startInstitution(_ request: InstitutionAccessRequest, inBackground: Bool) {
        let browser = InstitutionBrowser(request: request, report: { [weak self] event in
            self?.handleInstitution(event, request: request)
        }, accept: { [weak self] pdf in
            await self?.acceptInstitutionPDF(pdf, request: request) == true
        })
        institutionBrowser = browser
        if !inBackground { presentedInstitution = browser }
        browser.start(preferEntry: !inBackground)
    }

    private func handleInstitution(_ event: InstitutionBrowser.Event, request: InstitutionAccessRequest) {
        guard institutionBrowser?.id == request.id else { return }
        let message: String
        let reason: QueueReason?
        switch event {
        case let .searchResults(papers):
            guard request.searchesCNKI else { return }
            closeInstitution()
            showSearchResults(papers)
            return
        case let .progress(text):
            (message, reason) = (text, nil)
        case let .needsUser(text, issue):
            (message, reason) = (text, issue)
            if presentedInstitution == nil { showInstitution() }
            if issue == .authentication, let app = NSApp, !app.isActive {
                app.activate(ignoringOtherApps: true)
            }
        case let .failed(text, issue):
            (message, reason) = (text, issue)
        }
        if request.searchesCNKI {
            stage = message
            if case .failed = event {
                closeInstitution()
                searchFailed(message)
            }
            return
        }
        updateInstitutionStatus(message, reason: reason, request: request)
        if case .failed = event, presentedInstitution == nil {
            closeInstitution()
            if reason == .rateLimit { pendingInstitutionIDs.removeAll() }
            else if queueProblem.isEmpty { continueInstitutionQueue() }
        }
    }

    private func updateInstitutionStatus(_ message: String, reason: QueueReason?, request: InstitutionAccessRequest) {
        guard !savingQueue, let id = request.jobID,
              let index = jobPositions[id], jobs[index].canSupplement else { return }
        var job = jobs[index]
        job.message = message
        job.reason = reason
        job.phase = .download
        // Transient navigation ticks need no SQLite transaction. Retain actionable states.
        if reason == nil || save([job]) { applyWorkerRow(job, at: index) }
        stage = message
        outcome = reason == nil ? "normal" : "missing"
    }

    func showInstitution() {
        presentedInstitution = institutionBrowser
    }

    func deferInstitution() {
        guard let browser = institutionBrowser, browser.request.jobID != nil else { return }
        if let job = jobs.first(where: { $0.id == browser.request.jobID }) {
            updateInstitutionStatus("已暂缓本篇，稍后可继续认证或补传 PDF。", reason: job.reason ?? .access,
                                    request: browser.request)
        }
        closeInstitution()
        if queueProblem.isEmpty { continueInstitutionQueue() }
    }

    func pauseInstitution() {
        guard let browser = institutionBrowser else { return }
        if browser.request.searchesCNKI {
            closeInstitution()
            searchStatus = .cancelled
            stage = "已取消知网查找。"
            outcome = "cancelled"
            return
        }
        if let job = jobs.first(where: { $0.id == browser.request.jobID }), job.reason == nil {
            updateInstitutionStatus("机构下载已暂停，可再次开始队列。", reason: .access, request: browser.request)
        }
        pendingInstitutionIDs.removeAll()
        closeInstitution()
    }

    func closeInstitution() {
        let browser = institutionBrowser
        presentedInstitution = nil
        institutionBrowser = nil
        browser?.close()
    }

    static func cnkiSearchURL(_ title: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "kns.cnki.net"
        parts.path = "/kns8s/defaultresult/index"
        parts.queryItems = [URLQueryItem(name: "kw", value: title)]
        return parts.url
    }

    func acceptInstitutionPDF(_ pdf: URL, request: InstitutionAccessRequest) async -> Bool {
        guard !busy, institutionBrowser?.id == request.id, request.acceptsDownload else { return false }
        let index = request.jobID.flatMap { id in jobs.firstIndex { $0.id == id && $0.canSupplement } }
        if request.jobID != nil && index == nil { return false }
        let label = request.provider.name + (request.provider == .acm ? " · 网页下载" : " · 机构访问")
        let staged = institutionFiles.appendingPathComponent(UUID().uuidString + ".pdf")
        do {
            try await Task.detached(priority: .userInitiated) {
                let files = FileManager.default
                try files.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                try files.copyItem(at: pdf, to: staged)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
            }.value
            guard !Task.isCancelled, !busy, institutionBrowser?.id == request.id else {
                removeOwnedFile(staged)
                return false
            }
        } catch {
            removeOwnedFile(staged)
            return false
        }
        if let index {
            guard await setSupplement(staged, at: index, label: label) else {
                removeOwnedFile(staged)
                return false
            }
            guard institutionBrowser?.id == request.id, !Task.isCancelled else { return true }
            closeInstitution()
            runBatch([jobs[index]])
        } else {
            localPDF = staged
            selectedPDFLabel = label
            closeInstitution()
            outcome = "normal"
            stage = "已取得机构 PDF。核对题名和分类后即可入库。"
        }
        return true
    }

    func institutionFile(_ path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        guard parent.path == institutionFiles.path, file.pathExtension == "pdf" else { return nil }
        return parent.appendingPathComponent(file.lastPathComponent)
    }

    func pruneInstitutionFiles() {
        guard rejectedRows.isEmpty else { return } // An unreadable job may still own staged PDFs.
        guard let entries = try? FileManager.default.contentsOfDirectory(at: institutionFiles,
                                                                          includingPropertiesForKeys: nil) else { return }
        let used = Set((jobs.map(\.localPDF) + [localPDF?.path ?? ""]).compactMap(institutionFile))
        for url in entries {
            if let file = institutionFile(url.path), !used.contains(file) {
                removeOwnedFile(file)
            }
        }
    }
}
