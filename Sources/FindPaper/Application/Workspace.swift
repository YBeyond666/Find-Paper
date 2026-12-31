import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Workspace: ObservableObject {
    static let defaultZoteroEndpoint = "http://127.0.0.1:23119"
    @Published var searchSource: PaperSearchSource {
        didSet {
            defaults.set(searchSource.rawValue, forKey: "paperSearchSource")
            queryChanged()
        }
    }
    @Published var cnkiEntry: String
    @Published var ieeeEntry: String
    @Published var ieeeDirectTemplate: String
    @Published var institutionBrowser: InstitutionBrowser?
    @Published var presentedInstitution: InstitutionBrowser?
    @Published var query = ""
    @Published var venue = ""
    @Published var year = ""
    @Published var mode = "dual"
    @Published var target = ""
    typealias SearchStatus = SearchSession.SearchStatus
    @Published private var searchSession = SearchSession()
    var matching: [Paper] { searchSession.rows }
    var searchStatus: SearchStatus {
        get { searchSession.status }
        set { searchSession.status = newValue }
    }
    var referenceOnlyResults: Bool { searchSession.referenceOnly }
    var selected: Paper? { searchSession.selected }
    var checked: Set<String> { searchSession.checked }
    var paperTitle: String {
        get { searchSession.title }
        set { searchSession.title = newValue }
    }
    @Published var collections: [Collection] = []
    var localPDF: URL? {
        get { searchSession.localPDF }
        set { searchSession.localPDF = newValue }
    }
    @Published var stage = "正在读取 Zotero 分类…"
    @Published var outcome = "normal"
    @Published var zoteroKey = ""
    @Published var tag = ""
    @Published var diagnosticURL: URL?
    @Published var primaryBusy = false
    @Published var searchRunning = false
    @Published var searchNote = ""
    @Published var savingQueue = false
    var deferredPreview: [Paper]?
    var busy: Bool { primaryBusy || searchRunning || clearingQueue || savingQueue }
    var canLookup: Bool {
        !searchRunning && institutionBrowser == nil && !cancelling && !clearingQueue && !savingQueue &&
        (!primaryBusy || ((batchActive || activeAction == .collections) && searchSource != .cnki))
    }
    let bulk: BulkLookup
    let lookupSession: WorkerSession
    var requestedRevision: (row: String, identifier: String)?
    private(set) var summary = QueueSummary([])
    private(set) var queueRevision = 0
    private(set) var searchRevision = 0
    private var updatingSingleRow = false
    private(set) var jobPositions: [UUID: Int] = [:]
    private(set) var jobIDs: [UUID] = []
    private var runningID: UUID?
    var runningJob: QueueJob? {
        guard let id = runningID, let position = jobPositions[id] else { return nil }
        return jobs[position]
    }
    private var processedIDs = Set<UUID>()
    @Published var jobs: [QueueJob] = [] {
        didSet {
            guard !updatingSingleRow else { return }
            jobIDs = jobs.map(\.id)
            jobPositions = Dictionary(jobIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            runningID = jobs.first { $0.state == .running }?.id
            summary = QueueSummary(jobs)
            searchRevision &+= 1
            queueRevision &+= 1
        }
    }
    /// Worker events never change searchable fields or ordering.
    func applyWorkerRow(_ job: QueueJob, at index: Int) {
        let previous = jobs[index]
        precondition(previous.id == job.id)
        if previous.state != job.state {
            if job.state == .running { runningID = job.id }
            else if runningID == job.id { runningID = nil }
            summary.count(previous, by: -1)
            summary.count(job, by: 1)
            queueRevision &+= 1
            if batchIDs.contains(job.id) {
                if job.state == .running || job.state == .waiting { processedIDs.remove(job.id) }
                else { processedIDs.insert(job.id) }
            }
        }
        updatingSingleRow = true
        jobs[index] = job
        updatingSingleRow = false
    }
    @Published var restorePlan: QueueRestorePlan?
    @Published var queueProblem = ""
    @Published var cleanupFailures = Set<URL>()
    var rejectedRows: [QueueStore.RejectedRow] = []
    @Published var batchActive = false
    @Published var pauseRequested = false
    @Published var cancelling = false
    @Published var serverID = ""
    @Published var readOnlyLibrary = false
    @Published private(set) var zoteroEndpoint: String
    @Published var connectionReport: ZoteroConnectionReport?
    @Published private(set) var pdf2zhDirectory: String
    @Published var pdf2zhEnvironmentReport: PDF2zhEnvironmentReport?
    @Published var pdf2zhUpdate: PDF2zhUpdate?
    @Published var showsPDF2zhUpdate = false
    @Published var appearance: FindPaperAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    @Published var pdfReview: PDFReview?
    let workerSession: WorkerSession
    var controlDirectory: URL?
    var persistenceFailed = false
    private(set) var terminating = false
    var terminationReply: (() -> Void)?
    var activeAction: WorkerAction?
    var queue: (any QueueRepository)?
    let queueIO = DispatchQueue(label: "FindPaper.queue", qos: .userInitiated)
    let activity = QueueActivity()
    var committingEvent = false
    var delayedEvents: ArraySlice<() -> Void> = []
    @Published var openingQueue = false
    @Published var clearingQueue = false
    var preparingBatch = false

    var batchIDs: Set<UUID> = [] { didSet { processedIDs.removeAll() } }
    var pendingInstitutionIDs: [UUID] = []
    var pauseFile: URL?
    var pdf2zhUpdateResponse: URL?
    var stopped = false
    let defaults: UserDefaults
    private let homeDirectory: URL
    let institutionFiles: URL
    let translationFiles: URL
    var selectedPDFLabel: String? {
        get { searchSession.localLabel }
        set { searchSession.localLabel = newValue }
    }

    init(queueDirectory: URL? = nil, python: URL? = nil, worker: URL? = Bundle.main.url(forResource: "worker",
         withExtension: "py"), defaults: UserDefaults = .standard, openInBackground: Bool = false,
         bulkLookup: BulkLookup? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = queueDirectory ?? home.appendingPathComponent("Library/Application Support/Paper Inbox", isDirectory: true)
        self.bulk = bulkLookup ?? BulkLookup(python: python ?? WorkerProcess.bundledPython(), worker: worker)
        self.lookupSession = WorkerSession(python: python ?? WorkerProcess.bundledPython(), script: worker)
        self.workerSession = WorkerSession(python: python ?? WorkerProcess.bundledPython(), script: worker)
        self.homeDirectory = home
        self.defaults = defaults
        self.institutionFiles = root.resolvingSymlinksInPath().appendingPathComponent("Institution Downloads", isDirectory: true)
        self.translationFiles = root.appendingPathComponent("待挂载译文", isDirectory: true)
        self.searchSource = PaperSearchSource(rawValue: defaults.string(forKey: "paperSearchSource") ?? "") ?? .auto
        self.cnkiEntry = Self.secureEntry(defaults.string(forKey: "cnkiEntry") ?? "")?.absoluteString ?? InstitutionProvider.cnki.defaultEntry
        self.ieeeEntry = Self.secureEntry(defaults.string(forKey: "ieeeEntry") ?? "")?.absoluteString ?? InstitutionProvider.ieee.defaultEntry
        self.ieeeDirectTemplate = defaults.string(forKey: "ieeeDirectTemplate") ?? ""
        self.appearance = FindPaperAppearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        self.zoteroEndpoint = Self.normalizeZoteroEndpoint(defaults.string(forKey: "zoteroEndpoint") ?? "")
            ?? Self.defaultZoteroEndpoint
        let savedDirectory = defaults.string(forKey: "pdf2zhDirectory").flatMap(PDF2zhDirectory.resolve)
        let selectedDirectory = (savedDirectory ?? PDF2zhDirectory.detect(in: home))?.path ?? ""
        self.pdf2zhDirectory = selectedDirectory
        if selectedDirectory.isEmpty { self.mode = "none" }
        if openInBackground {
            openingQueue = true
            Task {
                let restored = await Task.detached(priority: .userInitiated) { RestoredQueue(root) }.value
                install(restored)
                openingQueue = false
            }
        } else {
            install(RestoredQueue(root))
        }
    }

    private func install(_ restored: RestoredQueue) {
        queue = restored.store
        jobs = restored.jobs
        rejectedRows = restored.rejected
        queueProblem = restored.problem
        if queue != nil { pruneInstitutionFiles() }
    }

    var canImport: Bool {
        !working && queue != nil && !serverID.isEmpty && checked.count == 1 && selected != nil && !paperTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !target.isEmpty
    }
    var canEnqueue: Bool {
        if searchRunning {
            guard searchStatus == .searching, requestedRevision == nil, localPDF == nil,
                  matching.filter({ checked.contains($0.id) && $0.hasPreviewEvidence }).count == checked.count,
                  checked.count != 1 || selected?.title == paperTitle else { return false }
        }
        return !savingQueue && !clearingQueue && (!primaryBusy || batchActive) && !cancelling && !persistenceFailed && institutionBrowser == nil
            && queue != nil && !checked.isEmpty && !target.isEmpty && !serverID.isEmpty
            && (checked.count > 1 || (selected != nil && !paperTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
    }
    var waitingCount: Int { summary.waiting }
    func explicitChoice(_ id: String) -> Bool { searchSession.explicitlyChosen(id) }
    var working: Bool { busy || institutionBrowser != nil }
    var canClearQueue: Bool { !working && queue != nil && !jobs.isEmpty }
    var canStartQueue: Bool {
        guard !terminating, !readOnlyLibrary, queue != nil, !working else { return false }
        if waitingCount > 0 { return true }
        return summary.needsFullText > 0 && jobs.contains {
            $0.state == .needsFullText && institutionRequest(for: $0) != nil
        }
    }
    var localPDFDisplayName: String? {
        localPDF.map { selectedPDFLabel ?? $0.lastPathComponent }
    }
    var batchProgress: String? {
        guard batchActive, !batchIDs.isEmpty else { return nil }
        let processed = processedIDs.count
        return "已处理 \(processed) / \(batchIDs.count)"
    }

    func savePDF2zhDirectory(_ directory: URL) {
        guard !working else { return }
        pdf2zhDirectory = directory.path
        defaults.set(directory.path, forKey: "pdf2zhDirectory")
    }

    func detectPDF2zhDirectory() {
        guard !working else { return }
        defaults.removeObject(forKey: "pdf2zhDirectory")
        pdf2zhDirectory = PDF2zhDirectory.detect(in: homeDirectory)?.path ?? ""
        pdf2zhEnvironmentReport = nil
    }

    func checkPDF2zh(_ directory: URL) {
        run(.checkPDF2zh, ["pdf2zhDirectory": directory.path], starting: "正在检测 PDF2zh 环境…")
    }

    func reportPDF2zh(_ state: PDF2zhEnvironmentReport.State, _ message: String) {
        guard let directory = pdf2zhEnvironmentReport?.directory else { return }
        pdf2zhEnvironmentReport = PDF2zhEnvironmentReport(directory: directory, state: state, message: message)
    }

    func reload() {
        run(.collections, starting: "正在读取 Zotero 分类…")
    }

    static func normalizeZoteroEndpoint(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "http",
              let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/", "/api", "/api/"].contains(parts.path)
        else { return nil }
        let port = parts.port ?? 23119
        guard (1...65535).contains(port) else { return nil }
        switch host {
        case "127.0.0.1", "localhost": return "http://127.0.0.1:\(port)"
        case "::1", "[::1]": return "http://[::1]:\(port)"
        default: return nil
        }
    }

    func checkZotero(_ endpoint: String) {
        guard let normalized = Self.normalizeZoteroEndpoint(endpoint) else { return }
        run(.checkZotero, ["zoteroURL": normalized], starting: "正在测试 Zotero 连接…")
    }

    func applyZotero(_ endpoint: String) {
        guard !working, let normalized = Self.normalizeZoteroEndpoint(endpoint) else { return }
        if zoteroEndpoint != normalized {
            zoteroEndpoint = normalized
            defaults.set(normalized, forKey: "zoteroEndpoint")
            serverID = ""
            collections = []
            target = ""
            zoteroKey = ""
        }
        reload()
    }

    func reportConnection(_ state: ZoteroConnectionReport.State, _ message: String) {
        connectionReport = ZoteroConnectionReport(endpoint: connectionReport?.endpoint ?? zoteroEndpoint,
                                                  state: state, message: message)
    }

    func search() {
        let term = SearchText.submitted(query)
        guard canLookup, !term.isEmpty else { return }
        searchSession = SearchSession()
        searchNote = ""
        if !primaryBusy { zoteroKey = ""; tag = "" }
        if searchSource == .cnki {
            let link = Self.webURL(term)
            let doi = link.flatMap { url in
                ["doi.org", "dx.doi.org"].contains(url.host ?? "") ? String(url.path.dropFirst()) : nil
            }
            let page = link.flatMap { InstitutionAccessRequest.isCNKIHost($0) ? $0 : nil }
                ?? (link == nil || doi != nil ? Self.cnkiSearchURL(doi ?? term) : nil)
            guard let page, let entry = Self.secureEntry(cnkiEntry) else {
                searchFailed("请输入题名、关键词、DOI 或知网网页链接。")
                return
            }
            searchStatus = .searching
            outcome = "normal"
            let request = InstitutionAccessRequest(provider: .cnki, entry: entry, paperPage: page,
                title: term, doi: "", jobID: nil, acceptsDownload: false, searchesCNKI: true)
            startInstitution(request, inBackground: true)
            return
        }
        searchStatus = .searching
        startLookup(term)
    }

    func loadRevision(_ identifier: String, for paper: Paper) {
        guard canLookup, paper.olderRevisions.contains(identifier) else { return }
        requestedRevision = (paper.id, identifier)
        searchStatus = .searching
        startLookup("arXiv:" + identifier)
    }

    func finishRevision(_ rows: [Paper]) {
        guard let target = requestedRevision,
              let version = rows.flatMap(\.choices).first(where: { $0.revision == target.identifier }),
              searchSession.addRevision(version, to: target.row) else {
            searchFailed("未能核对该修订版，已保留原选择。")
            return
        }
        searchStatus = .results
        searchNote = "已切换至 arXiv " + target.identifier + "，题录与附件将使用这一版。"
        if !primaryBusy { stage = searchNote }
    }

    func selectVersion(_ version: Paper, of paper: Paper) {
        searchSession.selectVersion(version, of: paper)
    }

    func preview(_ rows: [Paper], message: String) {
        searchSession.receive(rows, warning: "", final: false)
        searchNote = message
    }

    func discardPreview() { searchSession = SearchSession() }

    func queryChanged() {
        if institutionBrowser?.request.searchesCNKI == true { closeInstitution() }
        searchSession = SearchSession()
        searchNote = ""
        if !primaryBusy { zoteroKey = ""; tag = "" }
        diagnosticURL = nil
    }

    func searchFailed(_ message: String) {
        if requestedRevision == nil && searchRunning { searchSession = SearchSession() }
        searchStatus = .failed(message: message)
        searchNote = message
        guard !primaryBusy else { return }
        stage = message
        outcome = "error"
    }

    func showSearchResults(_ rows: [Paper], warning: String = "") {
        if searchRunning { resolvePreviews(rows) }
        searchSession.receive(rows, warning: warning)
        searchNote = warning
        guard !primaryBusy else { return }
        if referenceOnlyResults {
            stage = matching.first?.restriction ?? SourcePolicy.reviewNotice
            return
        }
        if rows.isEmpty {
            stage = "未找到匹配论文。"
        } else {
            stage = rows.count == 1 ? "请核对论文信息和目标分类。" : "找到 \(rows.count) 条候选，请选择要入库的论文。"
        }
        if !warning.isEmpty && rows.isEmpty { stage = "部分来源暂不可用，请稍后重试。" }
    }

    func toggle(_ paper: Paper) { searchSession.toggle(paper) }

    func choosePDF() {
        guard !referenceOnlyResults, let url = Self.pickPDF() else { return }
        searchSession.useLocal(url, query: query)
        if outcome == "error" || outcome == "missing" {
            stage = "已选择本地原文，可以重新入库。"
            outcome = "normal"
        }
    }

    static func pickPDF() -> URL? {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.pdf]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.title = "选择要入库的 PDF"
        return picker.runModal() == .OK ? picker.url : nil
    }

    func cancel() {
        if institutionBrowser != nil { pauseInstitution(); return }
        if !primaryBusy && searchRunning { cancelLookup(); return }
        if preparingBatch {
            cancelling = true
            stopped = true
            return
        }
        guard !cancelling, workerSession.running else { return }
        cancelling = true
        pdf2zhUpdate = nil
        showsPDF2zhUpdate = false
        stopped = batchActive
        stage = batchActive ? "正在停止队列…" : "正在取消任务…"
        pdfReview = nil
        workerSession.cancel { [weak self] in self?.afterCommit { [weak self] in self?.ended(1) } }
    }

    func applyAppearance() {
        NSApp?.appearance = appearance.appKitAppearance
    }

    func requestTermination(reply: @escaping () -> Void) -> Bool {
        if institutionBrowser != nil { pauseInstitution() }
        guard busy || bulk.active else { return false }
        terminating = true
        terminationReply = reply
        if bulk.active {
            bulk.cancel { [weak self] in
                Task { @MainActor in self?.finishTerminationIfRequested() }
            }
        }
        if searchRunning { cancelLookup() }
        if primaryBusy { cancel() }
        return true
    }

    func openZotero() {
        Self.openZotero(zoteroKey)
    }

    static func openZotero(_ key: String) {
        if !key.isEmpty, let url = URL(string: "zotero://select/library/items/\(key)") {
            NSWorkspace.shared.open(url)
        }
    }

    func answerPDF2zhUpdate(install: Bool) {
        guard pdf2zhUpdate != nil, let response = pdf2zhUpdateResponse, !cancelling else { return }
        do {
            try Data((install ? "update" : "skip").utf8).write(to: response, options: .atomic)
            pdf2zhUpdate = nil
            showsPDF2zhUpdate = false
        } catch {
            cancel()
            stage = "无法保存 PDF2zh 更新选择。请重试。"
        }
    }

    func clearPDF2zhUpdate() {
        pdf2zhUpdate = nil
        showsPDF2zhUpdate = false
        if let pdf2zhUpdateResponse { try? FileManager.default.removeItem(at: pdf2zhUpdateResponse) }
        pdf2zhUpdateResponse = nil
    }

    func finishTerminationIfRequested() {
        guard !busy, !bulk.active else { return }
        let reply = terminationReply
        terminationReply = nil
        reply?()
    }

    func clearBatch() {
        activity.reset()
        pdfReview = nil
        if let controlDirectory { try? FileManager.default.removeItem(at: controlDirectory) }
        controlDirectory = nil
        persistenceFailed = false
        if let pauseFile { try? FileManager.default.removeItem(at: pauseFile) }
        pauseFile = nil
        pauseRequested = false
        batchActive = false
        batchIDs = []
    }
}
