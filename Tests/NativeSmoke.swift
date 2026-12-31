import Foundation
import SQLite3

/// Hold disk writes so the main actor must process events before they finish.
private final class GatedQueue: QueueRepository, @unchecked Sendable {
    let store: QueueStore
    let gate = DispatchSemaphore(value: 0)
    init(_ store: QueueStore) { self.store = store }
    func save(_ jobs: [QueueJob]) throws {
        precondition(!Thread.isMainThread)
        precondition(gate.wait(timeout: .now() + 5) == .success)
        try store.save(jobs)
    }
    func load() throws -> [QueueJob] { try store.load() }
    func insertNew(_ jobs: [QueueJob]) throws { try store.insertNew(jobs) }
    func remove(_ ids: Set<UUID>) throws {
        precondition(!Thread.isMainThread)
        try store.remove(ids)
    }
}

@main
struct NativeSmoke {
    static func moduleBoundaries(_ job: QueueJob) throws {
        precondition(LibraryHint(state: .dual, key: "ABCD2345").itemKey == "ABCD2345")
        precondition(LibraryHint(state: .review, key: "ABCD2345").itemKey == nil)
        precondition(LibraryHint(state: .mono, key: "../admin").itemKey == nil)
        print("PASS only validated exact Zotero item hints are actionable")
        var reference = job.paper
        reference.source = "Crossref / OpenReview"
        var selection = SearchSession()
        selection.receive([reference], warning: "")
        selection.toggle(reference)
        precondition(selection.referenceOnly && selection.selected == nil && selection.checked.isEmpty)
        precondition(SourcePolicy.isOpenReview(URL(string: "https://api2.openreview.net/attachment?id=A")))
        precondition(!SourcePolicy.isOpenReview(URL(string: "https://arxiv.org/abs/1706.03762")))
        selection.receive([job.paper], warning: "")
        precondition(selection.selected?.id == job.paper.id)
        let message = try WorkerMessage.decode(Data(#"{"protocolVersion":1,"event":"started","phase":"prepare"}"#.utf8))
        let started = QueueCoordinator.reduce(job, event: message, ownsFile: { _ in false })!
        precondition(started.job.state == .running && started.durable)
        let progress = try WorkerMessage.decode(Data(#"{"event":"status","phase":"prepare","progress":50}"#.utf8))
        let tick = QueueCoordinator.reduce(started.job, event: progress, ownsFile: { _ in false })!
        precondition(!tick.durable && tick.job.progress == 50)
        let bad = try? WorkerMessage.decode(Data(#"{"protocolVersion":999,"event":"complete"}"#.utf8))
        precondition(bad == nil)
        for name in ["translation_checkpoint", "filed", "complete", "confirm_pdf", "error"] {
            let missing = try? WorkerMessage.decode(Data("{\"event\":\"\(name)\"}".utf8))
            precondition(missing == nil)
        }
        let clear = try WorkerMessage.decode(Data(#"{"event":"translation_checkpoint","checkpoint":null}"#.utf8))
        precondition(clear.checkpoint == nil)
        print("PASS Swift reference-only selection, typed protocol and queue transitions")
    }

    @MainActor
    static func phaseTwo(python: URL, scratch: URL, sample: QueueJob) async throws {
        for text in ["http://campus.example/login", "https://user@campus.example",
                     "https://openreview.net/pdf", "blob:https://openreview.net/test", "file:///private"] {
            precondition(!InstitutionPolicy.permits(URL(string: text)))
        }
        precondition(InstitutionPolicy.permits(URL(string: "https://login.example/auth")))
        precondition(InstitutionPolicy.permits(URL(string: "blob:https://dl.acm.org/test"), download: true))
        precondition(!InstitutionPolicy.permits(URL(string: "about:blank"), download: true))
        var budget = TransferBudget(now: 0)
        precondition(budget.check(now: 1, bytes: 50, expected: -1) == nil)
        precondition(budget.check(now: 32, bytes: 50, expected: -1) == .timeout)
        precondition(budget.check(now: 33, bytes: InstitutionPDF.limit + 1, expected: -1) == .size)
        precondition(budget.check(now: 181, bytes: 64, expected: 100) == .timeout)
        print("PASS secure institution URLs, download size, idle and total time limits")

        let paper = Paper(title: "A study with several editions", authors: ["A One"], venue: "CHI",
                          year: "2026", doi: "10.1000/paper", arxiv: "", url: "https://doi.org/10.1000/paper",
                          pdfs: [], conferenceTag: "CHI2026", source: "Crossref", edition: "published")
        func preprint(_ revision: String) -> Paper {
            Paper(title: paper.title, authors: paper.authors, venue: "", year: "2024",
                  doi: "10.48550/arxiv.1706.03762", arxiv: "1706.03762", url: "https://arxiv.org/abs/" + revision,
                  pdfs: ["https://arxiv.org/pdf/" + revision], source: "arXiv", edition: "arxiv", revision: revision, pinned: true)
        }
        var grouped = paper
        let latest = preprint("1706.03762v7")
        grouped.versions = [paper, latest]
        var search = SearchSession()
        search.receive([paper], warning: "", final: false)
        search.toggle(paper)
        search.localPDF = scratch.appendingPathComponent("staged.pdf")
        search.receive([grouped, sample.paper], warning: "", final: false)
        search.selectVersion(latest, of: grouped)
        precondition(search.localPDF == nil && search.checked == [latest.id])
        search.receive([sample.paper, grouped], warning: "", final: true)
        precondition(search.selected?.revision == latest.revision && search.rows[1].choices.count == 2)
        search.toggle(sample.paper)
        let oldest = preprint("1706.03762v1")
        precondition(search.addRevision(oldest, to: latest.id))
        precondition(search.checked == [sample.paper.id, oldest.id] && !oldest.matches(latest))
        var retracted = latest
        retracted.withdrawn = true
        var late = SearchSession()
        late.receive([latest], warning: "", final: false)
        late.toggle(latest)
        late.receive([retracted], warning: "")
        precondition(late.checked.isEmpty && late.selected == nil && late.referenceOnly)
        precondition(retracted.olderRevisions.isEmpty)
        let sameTitle = Paper(title: sample.paper.title, authors: ["Other"], venue: "", year: "2024", doi: "",
                              arxiv: "", url: "", pdfs: [])
        precondition(!sameTitle.matches(sample.paper))
        print("PASS incremental selection, changing revisions, clearing mismatched local PDF and retaining other checks")

        let suite = "FindPaper.Test19." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("http://insecure.example", forKey: "cnkiEntry")
        do {
            var draft = paper
            draft.edition = "preprint"
            draft.publicationType = "preprint"
            draft.sourceType = "posted-content"
            draft.sourceSubtype = "preprint"
            draft.conferenceTag = ""
            var updates = SearchSession()
            updates.receive([paper], warning: "", final: false)
            updates.toggle(paper)
            updates.receive([draft], warning: "")
            precondition(updates.selected == nil && updates.checked.isEmpty && updates.rows.count == 1)
            let decoded = try JSONDecoder().decode(Paper.self, from: JSONEncoder().encode(draft))
            precondition(decoded.editionLabel == "预印本" && decoded.publicationType == "preprint")
            precondition(decoded.sourceType == "posted-content" && decoded.sourceSubtype == "preprint")
            let question = try WorkerMessage.decode(Data(#"{"event":"confirm_pdf","token":"00000000-0000-0000-0000-000000000002","title":"Check","existingItem":"Same title","allowNew":true,"hasPreview":false}"#.utf8))
            precondition(question.allowNew == true && question.existingItem == "Same title" && question.hasPreview == false)
            print("PASS late preprint correction clears publication selection and preserves fields through Codable")
            let dir = scratch.appendingPathComponent("local-dupes")
            let model = Workspace(queueDirectory: dir, python: python, worker: nil, defaults: defaults)
            model.collections = [Collection(id: "TARGET01", name: "Test")]
            model.target = "TARGET01"
            model.serverID = sample.serverID
            model.showSearchResults([sample.paper])
            for path in ["a/x.pdf", "b/x.pdf", "b/x.pdf"] {
                model.localPDF = scratch.appendingPathComponent(path)
                await model.enqueue()
            }
            precondition(model.jobs.count == 2)
            let checkpoint = try WorkerMessage.decode(Data(#"{"event":"translation_checkpoint","checkpoint":{"taskId":"t","stem":"s","outputDir":"out","port":8890,"digest":"abc","mode":"dual","state":"accepted","profile":"0123456789abcdef01234567"}}"#.utf8))
            var retry = model.jobs[0]
            retry.restartTranslation = true
            let change = QueueCoordinator.reduce(retry, event: checkpoint, ownsFile: { _ in false })!
            precondition(change.durable && change.job.restartTranslation == nil)
            let archive = model.queue!
            try archive.save([change.job])
            let restored = try archive.load().first { $0.id == retry.id }!
            let request = try restored.workerPayload()
            precondition((request["translation"] as? [String: Any])?["profile"] as? String == "0123456789abcdef01234567")
            print("PASS same-title different paths remain queued, identical path deduplicated, translation profile restored")
        }
        do {
            let dir = scratch.appendingPathComponent("early-queue")
            let model = Workspace(queueDirectory: dir, python: python, worker: nil, defaults: defaults, openInBackground: true)
            for _ in 0..<100 where model.openingQueue { try await Task.sleep(nanoseconds: 10_000_000) }
            model.searchSource = .auto
            model.primaryBusy = true
            model.activeAction = .collections
            precondition(model.canLookup)
            model.primaryBusy = false
            model.activeAction = nil
            model.serverID = sample.serverID
            model.collections = [Collection(id: "TARGET01", name: "Lab")]
            model.target = "TARGET01"
            model.mode = "none"
            var first = paper
            first.publicationType = "conferencePaper"
            var second = first
            second.source = "OpenAlex"
            var merged = first
            merged.versions = [first, second, latest]
            var session = SearchSession()
            session.receive([first, second], warning: "", final: false)
            session.toggle(first)
            session.toggle(second)
            session.receive([merged], warning: "")
            precondition(session.checked.count == 1 && session.rows.count == 1 && session.selected != nil)
            model.searchRunning = true
            model.preview([first], message: "1/3")
            model.toggle(first)
            precondition(model.canEnqueue && !model.canImport)
            await model.enqueue()
            precondition(model.jobs.count == 1 && model.waitingCount == 0)
            let staged = model.jobs[0]
            precondition((try? staged.workerPayload()) == nil)
            model.showSearchResults([merged])
            model.searchRunning = false
            while model.savingQueue { await Task.yield() }
            let job = model.jobs[0]
            let payload = try job.workerPayload()
            precondition(job.sourceOptions?.count == 2 && model.waitingCount == 1)
            precondition((payload["publicationAlternatives"] as? [Any])?.count == 1)
            model.jobs[0].state = .needsFullText
            model.jobs[0].zoteroKey = "ITEM1234"
            model.selectVersion(second, of: model.matching[0])
            await model.enqueue()
            precondition(model.jobs.count == 1 && model.jobs[0].id == staged.id)
            precondition(model.jobs[0].state == .waiting && model.jobs[0].paper.source == "OpenAlex")
            let switched = try model.jobs[0].workerPayload()
            precondition(switched["publicationAlternatives"] == nil && model.jobs[0].zoteroKey == "ITEM1234")
            await model.switchSource(job.id, to: latest)
            precondition(model.jobs[0].paper.id == second.id)
            await model.switchSource(job.id, to: nil)
            precondition(model.jobs[0].automaticSource == true)
            print("PASS asynchronous restore, early enqueue, merged selections, publication-only fallback and same-job switching")
            await model.clearQueue()
            model.queryChanged()
            model.searchRunning = true
            model.preview([first], message: "1/3")
            model.toggle(first)
            await model.enqueue()
            var unsafe = first
            unsafe.publicationType = "preprint"
            unsafe.edition = "preprint"
            model.showSearchResults([unsafe])
            model.searchRunning = false
            while model.savingQueue { await Task.yield() }
            await model.retry(model.jobs[0].id)
            precondition(model.jobs[0].state == .failed && !model.canStartQueue && !model.jobs[0].canSupplement)
            let stored = try model.queue!.load()
            precondition(stored[0].state == .failed && stored[0].awaitingVerification == true)
            print("PASS late contradiction prevents writes, retries and supplementation")
            let live = QueueActivity()
            var tick = staged
            for i in 1...82 { tick.progress = i; live.tick(tick) }
            try await Task.sleep(nanoseconds: 150_000_000)
            precondition(live.active?.progress == 82)
            live.tick(tick)
            live.reset()
            precondition(live.active == nil)
            print("PASS high-frequency updates coalesce to the last tick and reset at phase boundaries")
        }
        let path = scratch.appendingPathComponent("row-test")
        func sql(_ text: String) {
            var db: OpaquePointer?
            precondition(sqlite3_open(path.appendingPathComponent("queue.sqlite3").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            precondition(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
        }
        do {
            let store = try QueueStore(directory: path)
            try store.save([sample])
            sql("INSERT INTO jobs VALUES ('bad',x'7b7d')")
            let rows = try store.load()
            precondition(rows.count == 1 && store.rejected.first?.payload == Data("{}".utf8))
        }
        do {
            let model = Workspace(queueDirectory: path, python: python, worker: nil, defaults: defaults)
            precondition(model.cnkiEntry == InstitutionProvider.cnki.defaultEntry)
            precondition(model.rejectedRows.count == 1 && model.jobs.count == 1 && model.queueProblem.isEmpty)
            model.serverID = sample.serverID
            model.collections = [Collection(id: sample.collection, name: sample.collectionName)]
            sql("CREATE TRIGGER stop BEFORE UPDATE ON jobs BEGIN SELECT RAISE(ABORT, 'disk full'); END")
            var draft = sample
            draft.mode = "both"
            let failedEdit = await model.edit(draft)
            precondition(failedEdit != nil && model.jobs[0].mode == sample.mode)
            sql("DROP TRIGGER stop")
            let succeededEdit = await model.edit(draft)
            precondition(succeededEdit == nil && model.jobs[0].mode == "both")
            await model.clearQueue()
            precondition(model.jobs.isEmpty)
        }
        do {
            let store = try QueueStore(directory: path)
            let rows = try store.load()
            precondition(rows.isEmpty && store.rejected.count == 1)
            var active = sample
            active.state = .running
            try store.save([active])
            sql("CREATE TRIGGER stop BEFORE UPDATE ON jobs BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
        do {
            let model = Workspace(queueDirectory: path, python: python, worker: nil, defaults: defaults)
            precondition(model.queue == nil && model.jobs.count == 1 && model.queueProblem.contains("只读"))
        }
        print("PASS isolated malformed row, failed edit retry, clear preserves raw bytes and read-only recovery")

        let script = scratch.appendingPathComponent("parallel-lookup.py")
        let raw = String(decoding: try JSONEncoder().encode(grouped), as: UTF8.self)
        let early = String(decoding: try JSONEncoder().encode(oldest), as: UTF8.self)
        try """
            import json, time, sys
            data = json.load(sys.stdin)
            assert data['action'] == 'lookup'
            if data['query'].startswith('arXiv:'):
                record = json.loads(r''\u{27}\(early)''\u{27})
            else:
                record = json.loads(r''\u{27}\(raw)''\u{27})
                print(json.dumps(dict(event='paper_preview', rows=[record], message='partial')), flush=True)
                time.sleep(.1)
            print(json.dumps(dict(event='papers', rows=[record])), flush=True)
            """.write(to: script, atomically: true, encoding: .utf8)
        let queue = scratch.appendingPathComponent("two-lanes")
        defaults.set("crossref", forKey: "paperSearchSource")
        do {
            let model = Workspace(queueDirectory: queue, python: python, worker: script, defaults: defaults)
            model.primaryBusy = true
            model.batchActive = true
            model.stage = "正在翻译"
            model.serverID = sample.serverID
            model.collections = [Collection(id: sample.collection, name: sample.collectionName)]
            model.target = sample.collection
            model.query = paper.title
            model.search()
            precondition(model.searchRunning)
            for _ in 0..<120 where model.searchRunning { try await Task.sleep(nanoseconds: 20_000_000) }
            precondition(model.stage == "正在翻译" && model.matching.count == 1 && model.canLookup)
            model.loadRevision("1706.03762v1", for: model.matching[0])
            for _ in 0..<120 where model.searchRunning { try await Task.sleep(nanoseconds: 20_000_000) }
            precondition(model.selected?.id == oldest.id && model.selected?.conferenceTag == nil)
            await model.enqueue()
            precondition(model.jobs.count == 1 && model.jobs[0].paper.versions == nil && model.primaryBusy)
        }
        let restored = try QueueStore(directory: queue).load()
        precondition(restored.first?.paper.revision == oldest.revision && restored.first?.paper.pinned == true)
        print("PASS lookup during queue processing, exact revision request and single edition persisted")
    }

    @MainActor
    private static func release123(_ sample: QueueJob, root: URL) async throws {
        let suite = "FindPaper.v123." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = Workspace(queueDirectory: root, defaults: defaults)
        let store = model.queue as! QueueStore
        model.serverID = sample.serverID
        model.collections = [Collection(id: sample.collection, name: "New Name")]
        model.connectionReport = ZoteroConnectionReport(endpoint: model.zoteroEndpoint, state: .checking, message: "")
        model.reportAccess("cached", count: 1)
        precondition(model.connectionReport!.message.contains("待写入验证"))
        model.reportAccess("verified", count: 1)
        precondition(model.connectionReport!.message.contains("本次写入已验证"))
        model.reportAccess("denied", count: 1)
        precondition(model.connectionReport?.state == .denied)
        model.reportAccess("readonly", count: 1)
        precondition(model.connectionReport?.state == .readOnly)
        print("PASS Zotero status distinguishes read-only, cached credential and confirmed write")

        var job = sample
        job.state = .running
        job.phase = .translate
        job.mode = "dual"
        job.originalSaved = true
        job.restartTranslation = true
        job.translation = TranslationCheckpoint(taskId: "unsafe", stem: "unsafe", outputDir: "/tmp/untrusted",
                                                port: 1234, digest: "stub", mode: "dual", state: "accepted")
        job.diagnostic = "/untrusted"
        var other = job
        other.id = UUID()
        other.serverID = "unrelated"
        var invalid = job
        invalid.id = UUID()
        invalid.zoteroKey = "!!!"
        var file = sample
        file.id = UUID()
        file.paper.title = "Local file"
        file.zoteroKey = ""
        file.localPDF = "/untrusted/secret.pdf"
        var reserved = sample
        reserved.id = UUID()
        reserved.zoteroKey = ""
        reserved.paper.title = "Reserved"
        var done = sample
        done.id = UUID()
        done.state = .done
        done.zoteroKey = "DONE0001"
        done.paper.title = "Finished"
        var sameWork = done
        sameWork.id = UUID()
        sameWork.zoteroKey = ""
        let backup = QueueBackup(version: nil, jobs: [job, job, other, invalid, file, reserved, done, sameWork], unreadable: [])
        let url = root.appendingPathComponent("backup.json")
        try JSONEncoder().encode(backup).write(to: url)
        let plan = try QueueRestorePlan(backup: QueueBackup.read(url), existing: [], reserved: [reserved.id],
                                        library: model.serverID, collections: model.collections, revision: model.queueRevision)
        precondition(plan.additions.count == 3 && plan.duplicates == 3 && plan.otherLibrary == 1 && plan.invalid == 1)
        precondition(plan.reviews == 1 && plan.files == 1 && model.jobs.isEmpty)
        let stopped = plan.additions[0]
        let request = try stopped.workerPayload()
        precondition(stopped.state == .interrupted && stopped.collectionName == "New Name" && stopped.diagnostic == nil)
        precondition(request["needsTranslationReview"] as? Bool == true && request["requireExistingItem"] as? Bool == true)
        precondition(request["translation"] == nil && request["restartTranslation"] == nil)
        precondition(plan.additions[1].localPDF.isEmpty && (try? plan.additions[1].workerPayload()) == nil)
        try Data("{}".utf8).write(to: url)
        precondition((try? QueueBackup.read(url)) == nil)
        try JSONEncoder().encode(QueueBackup(version: 42, jobs: [], unreadable: [])).write(to: url)
        precondition((try? QueueBackup.read(url)) == nil)
        print("PASS legacy backup preview removes runtime authority, rejects unknown formats and deduplicates by target and identity")
        await model.mergeBackup(plan)
        let rows = try store.load()
        precondition(rows.count == 3 && model.summary.failed == 2 && model.summary.finished == 1 && !model.canStartQueue)
        await model.mergeBackup(plan)
        precondition(model.jobs.count == 3 && !model.queueProblem.isEmpty)
        var collision = rows[0]
        collision.id = UUID()
        do {
            try store.insertNew([collision, rows[1]])
            preconditionFailure("Unexpected backup overwrite")
        } catch {
            let after = try store.load()
            precondition(after.map(\.id) == rows.map(\.id))
        }
        print("PASS rollback of the entire insert-only backup transaction on a late ID collision")
        let second = try QueueRestorePlan(backup: backup, existing: rows, reserved: [reserved.id],
                                         library: model.serverID, collections: model.collections, revision: model.queueRevision)
        precondition(second.additions.isEmpty)
        try store.save([job])
        let interrupted = try QueueCoordinator.restore(from: store)[0]
        precondition(interrupted.state == .interrupted && interrupted.needsTranslationReview == true)
        precondition(interrupted.restartTranslation == nil && interrupted.translation?.taskId == "unsafe")
        print("PASS merge never auto-runs, rejects stale plans, preserves local checkpoints and revokes stale restart consent")

        let gated = GatedQueue(store)
        model.queue = gated
        let retry = Task { await model.retry(job.id) }
        for _ in 0..<100 where !model.savingQueue { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(model.savingQueue && model.jobs[0].state == .interrupted && !model.canStartQueue)
        gated.gate.signal()
        _ = await retry.value
        precondition(model.jobs[0].state == .waiting && model.jobs[0].hasPriorTranslation)
        let supplement = Task { await model.setSupplement(root.appendingPathComponent("sample.pdf"), at: 1) }
        for _ in 0..<100 where !model.savingQueue { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(model.savingQueue && model.jobs[1].localPDF.isEmpty)
        gated.gate.signal()
        let saved = await supplement.value
        precondition(saved && model.jobs[1].state == .waiting && model.jobs[1].requiresLocalPDF != true)
        print("PASS delayed disk on retry and supplement preserves responsiveness and only publishes committed rows")

        let jobs = (0..<2000).map { i -> QueueJob in
            var copy = sample
            copy.id = UUID()
            copy.paper.title = "Topic \(i)"
            copy.state = .waiting
            return copy
        }
        model.jobs = jobs
        model.batchActive = true
        model.batchIDs = Set(model.jobIDs)
        let revision = model.queueRevision, searchRevision = model.searchRevision
        let search = Task.detached { QueueSearch.matches("topic 1987", in: jobs) }
        for (i, original) in jobs.enumerated() {
            var copy = original
            copy.state = .running
            model.applyWorkerRow(copy, at: i)
            copy.phase = .download
            model.applyWorkerRow(copy, at: i)
            copy.state = .done
            model.applyWorkerRow(copy, at: i)
        }
        let found = await search.value
        precondition(model.searchRevision == searchRevision)
        precondition(found == [jobs[1987].id] && model.queueRevision == revision + 4000)
        precondition(model.summary.waiting == 0 && model.summary.finished == 2000)
        precondition(model.batchProgress == "已处理 2000 / 2000" && model.jobPositions[jobs[1987].id] == 1987)
        model.jobs[0].paper.title = "New title"
        precondition(model.searchRevision != searchRevision)
        print("PASS 2,000 rows, 6,000 updates, stable ID lookup, concurrent search and incremental counters")
    }

    @MainActor
    static func main() async throws {
        let arguments = CommandLine.arguments
        let python = URL(fileURLWithPath: arguments[1])
        let scratch = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let legacyJob = """
            {"id":"00000000-0000-0000-0000-000000000001","paper":{"title":"Fixture","authors":[],"venue":"","year":"","doi":"","arxiv":"","url":"","pdfs":[]},"collection":"TARGET01","collectionName":"Test","serverID":"test-library","mode":"none","localPDF":"","state":"needsFullText","message":"Waiting","zoteroKey":"ITEM1234","originalSaved":false}
            """
        let previous = try JSONDecoder().decode(QueueJob.self, from: Data(legacyJob.utf8))
        let longTitle = String(repeating: "SenseAgent: 跨领域 IMU 多模态感知 ", count: 50)
        precondition(SearchText.singleLine(longTitle) == longTitle)
        precondition(SearchText.singleLine("  A\r\n  Study\t\n of\u{2028}中文\u{2029}题名  ") == "A Study of 中文 题名")
        precondition(SearchText.singleLine(" \n\r\n\t ") == "")
        precondition(SearchText.singleLine("https://doi.org/10.1000/abc?x=1&y=2\n") == "https://doi.org/10.1000/abc?x=1&y=2")
        precondition(SearchText.singleLine(" 途中  输入 ") == " 途中  输入 ")
        precondition(SearchText.submitted("  A    title   跨语言  ") == "A title 跨语言")
        print("PASS single-line search preserves long titles and normalizes pasted paragraphs, tabs and CRLF")
        try moduleBoundaries(previous)
        try await release125(previous, python: python, scratch: scratch)
        try await release123(previous, root: scratch.appendingPathComponent("restore123"))
        try await queueWrites(scratch: scratch)
        try await phaseTwo(python: python, scratch: scratch, sample: previous)
        var job = previous
        job.reason = .authentication
        job.ieeeDirectIssue = "需要机构访问"
        let store = try QueueStore(directory: scratch.appendingPathComponent("queue", isDirectory: true))
        try store.save([job])
        let restored = try store.load().first
        precondition(restored?.reason == .authentication && restored?.id == previous.id)
        precondition(restored?.ieeeDirectIssue == job.ieeeDirectIssue && restored?.zoteroKey == previous.zoteroKey)
        print("PASS Swift queue compatibility and persisted institution state")

        let script = scratch.appendingPathComponent("fixture.py")
        try """
            import json
            import sys
            message = json.load(sys.stdin)
            assert message['action'] == 'batch'
            job = message['jobs'][0]
            assert job['zoteroKey'] == 'ITEM1234'
            for item in ({'event': 'status', 'jobID': job['jobID'], 'message': '等待认证'},
                         {'event': 'batch_complete'}):
                print(json.dumps(item, ensure_ascii=False), flush=True)
            """.write(to: script, atomically: true, encoding: .utf8)
        let input = try JSONSerialization.data(withJSONObject: [
            "action": WorkerAction.batch.rawValue,
            "jobs": [job.workerPayload()],
        ])
        let messages = try await withCheckedThrowingContinuation { (completion: CheckedContinuation<[Data], Error>) in
            var events: [Data] = []
            do {
                _ = try WorkerProcess.launch(
                    python: python, script: script, request: input,
                    onEvent: { events.append($0) },
                    onExit: { code in
                        if code == 0 { completion.resume(returning: events) }
                        else { completion.resume(throwing: QueueStoreError("Fixture exited with \(code)")) }
                    },
                    onTransportError: { completion.resume(throwing: QueueStoreError("Fixture pipe error")) }
                )
            } catch {
                completion.resume(throwing: error)
            }
        }
        let events = try messages.compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: String] }
        precondition(events.map { $0["event"] } == ["status", "batch_complete"])
        precondition(events.first?["jobID"] == job.id.uuidString && events.first?["message"] == "等待认证")
        print("PASS Swift/Python request, UTF-8 event order and process exit")
        try await clearQueue(python: python, scratch: scratch, sample: job)
        cnkiSearchResults()
        try pdf2zhDirectory(scratch)
        try await pdf2zhSettings(python: python, scratch: scratch)
        try await pdf2zhUpdateChoice(python: python, scratch: scratch, sample: job)
        try await searchFeedback(python: python, scratch: scratch)
        try await durableImport(python: python, scratch: scratch, failSave: false)
        try await durableImport(python: python, scratch: scratch, failSave: true)
        try await cancellation(python: python, scratch: scratch)
    }

    private static func pdf2zhDirectory(_ scratch: URL) throws {
        let home = scratch.appendingPathComponent("home-for-detection", isDirectory: true)
        let root = home.appendingPathComponent("Desktop/zotero-pdf2zh", isDirectory: true)
        let server = root.appendingPathComponent("server", isDirectory: true)
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        try Data().write(to: server.appendingPathComponent("server.py"))
        precondition(PDF2zhDirectory.detect(in: home)?.path == server.standardizedFileURL.path)
        precondition(PDF2zhDirectory.resolve(root.path)?.path == server.standardizedFileURL.path)
        precondition(PDF2zhDirectory.resolve(server.path)?.path == server.standardizedFileURL.path)
        precondition(PDF2zhDirectory.resolve("https://127.0.0.1:8890") == nil)
        print("PASS PDF2zh detection, parent folder selection and absolute path validation")
    }

    @MainActor
    private static func pdf2zhSettings(python: URL, scratch: URL) async throws {
        let directory = scratch.appendingPathComponent("另一个 PDF2zh 目录", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let worker = scratch.appendingPathComponent("pdf2zh-probe.py")
        try """
            import json
            import sys
            from pathlib import Path
            request = json.load(sys.stdin)
            directory = Path(request['pdf2zhDirectory'])
            assert request['action'] == 'check_pdf2zh' and directory.name == '另一个 PDF2zh 目录'
            print(json.dumps({'event': 'pdf2zh_environment', 'ready': True, 'message': '配置可读取。'}))
            """.write(to: worker, atomically: true, encoding: .utf8)
        let suite = "FindPaper.pdf2zhSmoke." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let queue = scratch.appendingPathComponent("pdf2zh-settings", isDirectory: true)
        let model = Workspace(queueDirectory: queue, python: python, worker: worker, defaults: defaults)
        model.savePDF2zhDirectory(directory)
        precondition(defaults.string(forKey: "pdf2zhDirectory") == directory.path)
        model.checkPDF2zh(directory)
        precondition(model.pdf2zhEnvironmentReport?.state == .checking)
        for _ in 0..<100 where model.busy { try await Task.sleep(nanoseconds: 20_000_000) }
        precondition(model.pdf2zhEnvironmentReport?.state == .ready)
        precondition(model.pdf2zhEnvironmentReport?.directory == directory.path)
        model.detectPDF2zhDirectory()
        precondition(defaults.string(forKey: "pdf2zhDirectory") == nil)
        print("PASS PDF2zh directory settings persist, send the selected path and show the environment result")
    }

    private static func cnkiSearchResults() {
        let page = URL(string: "https://kns.cnki.net/kns8s/defaultresult/index?kw=test")!
        let paper: [String: Any] = [
            "title": " 多模态   论文 ", "authors": ["张三"], "venue": "测试期刊",
            "date": "2026-03-01", "url": "/kcms2/article/abstract?v=1",
        ]
        var foreign = paper
        foreign["url"] = "https://kns.cnki.net.example.com/kcms2/article/abstract?v=1"
        var challenge = paper
        challenge["url"] = "https://kns.cnki.net/verify/home"
        let hits = CNKISearchPage.papers(from: ["rows": [paper, paper, foreign, challenge]], page: page)
        precondition(hits.count == 1 && hits[0].title == "多模态 论文" && hits[0].year == "2026")
        precondition(hits[0].institution == .cnki && hits[0].authors == ["张三"] && hits[0].venue == "测试期刊")
        let many = (1...25).map { i in
            var candidate = paper
            candidate["url"] = "/kcms2/article/abstract?v=\(i)"
            return candidate
        }
        precondition(CNKISearchPage.papers(from: ["rows": many], page: page).count == 20)
        let acm = InstitutionAccessRequest(provider: .acm, entry: URL(string: "https://dl.acm.org/")!,
            paperPage: URL(string: "https://dl.acm.org/doi/pdf/10.1145/3290605.3300834"),
            title: "ACM", doi: "", jobID: nil, acceptsDownload: false)
        precondition(acm.articleURL?.absoluteString == "https://dl.acm.org/doi/10.1145/3290605.3300834")
        print("PASS CNKI resolves and deduplicates official candidate URLs and ACM resolves DOI links")
    }

    @MainActor
    private static func pdf2zhUpdateChoice(python: URL, scratch: URL, sample: QueueJob) async throws {
        let directory = scratch.appendingPathComponent("PDF2zh update fixture", isDirectory: true)
        let queue = scratch.appendingPathComponent("pdf2zh-update", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appendingPathComponent("server.py"))
        var waiting = sample
        waiting.state = .waiting
        waiting.mode = "dual"
        try QueueStore(directory: queue).save([waiting])
        let script = scratch.appendingPathComponent("pdf2zh-update-fixture.py")
        try """
            import json, sys, time
            from pathlib import Path
            req = json.load(sys.stdin)
            response = Path(req['pdf2zhUpdateResponse'])
            id = req['jobs'][0]['jobID']
            print(json.dumps(dict(event='started', jobID=id)), flush=True)
            print(json.dumps(dict(event='pdf2zh_update_available', jobID=id, currentVersion='4.1.8', latestVersion='4.3.0')), flush=True)
            for i in range(200):
                if response.is_file():
                    break
                time.sleep(0.02)
            if not response.is_file() or response.read_text() != 'update':
                print(json.dumps(dict(event='error', jobID=id, message='更新确认文件缺失或内容不符')), flush=True)
                sys.exit(1)
            print(json.dumps(dict(event='complete', jobID=id, outcome='done')))
            print(json.dumps(dict(event='batch_complete')))
            """.write(to: script, atomically: true, encoding: .utf8)
        let suite = "FindPaper.pdf2zhUpdate." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = Workspace(queueDirectory: queue, python: python, worker: script, defaults: defaults)
        model.savePDF2zhDirectory(directory)
        model.runQueue()
        for _ in 0..<100 where model.pdf2zhUpdate == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        precondition(model.showsPDF2zhUpdate && model.pdf2zhUpdate?.latest == "4.3.0")
        let responseURL = model.pdf2zhUpdateResponse!
        model.answerPDF2zhUpdate(install: true)
        precondition((try? Data(contentsOf: responseURL)) == Data("update".utf8))
        for _ in 0..<100 where model.busy { try await Task.sleep(nanoseconds: 20_000_000) }
        precondition(model.jobs.first?.state == .done && !model.showsPDF2zhUpdate,
                     "\(model.stage) · \(model.jobs.first?.message ?? "") · \(model.queueProblem)")
        print("PASS App sends the chosen PDF2zh update decision and the queue continues")
    }

    @MainActor
    private static func queueWrites(scratch: URL) async throws {
        let root = scratch.appendingPathComponent("queue-writes")
        let suite = "FindPaper.queueWrites." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = Workspace(queueDirectory: root, worker: nil, defaults: defaults)
        let repo = GatedQueue(model.queue as! QueueStore)
        model.queue = repo
        model.collections = [Collection(id: "one", name: "视觉 / 情感计算")]
        model.target = "one"
        model.mode = "none"
        model.serverID = "mock"
        let paper = Paper(title: "Emotion Dataset", authors: ["Y. Zhang"], venue: "CVPR", year: "2026",
                          doi: "10.1000/ABC", arxiv: "", url: "", pdfs: [], source: "Crossref",
                          edition: "published", publicationType: "conferencePaper")
        var final = paper
        final.conferenceTag = "CVPR2026"
        model.searchRunning = true
        model.preview([paper], message: "")
        model.toggle(paper)
        let insertion = Task { await model.enqueue() }
        for _ in 0..<200 where !model.savingQueue { try await Task.sleep(nanoseconds: 5_000_000) }
        precondition(model.savingQueue && !model.canEnqueue && !model.canStartQueue && model.jobs.isEmpty)
        model.showSearchResults([final])
        model.resolvePreviews([]) // worker exit before the first insert completes
        model.searchRunning = false
        precondition(model.selected?.conferenceTag == "CVPR2026")
        repo.gate.signal()
        let added = await insertion.value
        precondition(added != nil && model.summary.verifying == 1 && !model.canStartQueue)
        repo.gate.signal()
        for _ in 0..<200 where model.savingQueue { try await Task.sleep(nanoseconds: 5_000_000) }
        let rows = try repo.load()
        precondition(rows.count == 1 && rows[0].paper.conferenceTag == "CVPR2026" && model.canStartQueue)
        print("PASS main actor remains responsive during blocked insert, final metadata wins over worker exit")
        var withdrawn = final
        withdrawn.withdrawn = true
        withdrawn.source = "OpenAlex"
        precondition(PaperVersionIndex([final, withdrawn]).invalidates(paper))
        precondition(QueueSearch.matches("张", in: rows).isEmpty)
        for query in ["zhang 情感", "10.1000/abc", "CVPR2026", "emotion DATaset"] {
            precondition(QueueSearch.matches(query, in: rows) == [rows[0].id])
        }
        print("PASS cross-source withdrawal conflict and queue search by author, category, DOI, title and tag")
        await model.remove(rows[0].id)
        precondition(model.jobs.isEmpty)
        model.showSearchResults([final])
        let immediate = Task { await model.importPaper() }
        for _ in 0..<200 where !model.savingQueue { try await Task.sleep(nanoseconds: 5_000_000) }
        var replies = 0
        precondition(model.requestTermination { replies += 1 })
        precondition(replies == 0 && model.savingQueue)
        repo.gate.signal()
        await immediate.value
        let pending = try repo.load()
        precondition(replies == 1 && !model.primaryBusy && pending.count == 1 && pending[0].state == .waiting)
        precondition(model.outcome == "normal")
        print("PASS quit waits for the queued write and prevents immediate launch after termination")
    }

    @MainActor
    private static func clearQueue(python: URL, scratch: URL, sample: QueueJob) async throws {
        let root = scratch.appendingPathComponent("clear-test", isDirectory: true)
        let externalPDF = scratch.appendingPathComponent("local-input.pdf")
        let staged = root.appendingPathComponent("Institution Downloads", isDirectory: true)
        let temporaryPDF = staged.appendingPathComponent("staged.pdf")
        let translation = root.appendingPathComponent("待挂载译文/\(sample.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: translation, withIntermediateDirectories: true)
        for file in [externalPDF, temporaryPDF, translation.appendingPathComponent("pending.pdf")] {
            try Data().write(to: file)
        }
        do {
            let store = try QueueStore(directory: root)
            var waiting = sample
            waiting.state = .waiting
            waiting.localPDF = temporaryPDF.path
            var done = sample
            done.id = UUID()
            done.state = .done
            done.localPDF = externalPDF.path
            try store.save([waiting, done])
        }
        let suite = "FindPaper.clearSmoke." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        do {
            let model = Workspace(queueDirectory: root, python: python, worker: nil, defaults: defaults)
            precondition(model.jobs.count == 2 && model.canClearQueue)
            model.primaryBusy = true
            await model.clearQueue()
            precondition(model.jobs.count == 2 && FileManager.default.fileExists(atPath: temporaryPDF.path))
            model.primaryBusy = false
            var second = model.jobs[1]
            second.id = UUID()
            try model.queue!.save([second])
            model.jobs.append(second)
            var db: OpaquePointer?
            precondition(sqlite3_open(root.appendingPathComponent("queue.sqlite3").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let trigger = "CREATE TRIGGER block BEFORE DELETE ON jobs WHEN (SELECT COUNT(*) FROM jobs)=2 BEGIN SELECT RAISE(ABORT, 'full'); END"
            precondition(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
            await model.clearCompleted()
            let unchanged = try model.queue!.load()
            precondition(!model.queueProblem.isEmpty && unchanged.count == 3 && model.summary.finished == 2)
            precondition(sqlite3_exec(db, "DROP TRIGGER block", nil, nil, nil) == SQLITE_OK)
            await model.clearCompleted()
            let remaining = try model.queue!.load()
            precondition(remaining.count == 1 && remaining[0].state == .waiting && model.jobs.count == 1)
            precondition(model.summary.finished == 0 && model.waitingCount == 1)
            precondition(FileManager.default.fileExists(atPath: temporaryPDF.path))
            precondition(FileManager.default.fileExists(atPath: translation.path))
            print("PASS completed-only removal rolls back partial deletes and retains pending files and jobs")
            await model.clearQueue()
            precondition(model.jobs.isEmpty && !model.canClearQueue)
        }
        let stored = try QueueStore(directory: root).load()
        precondition(stored.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: temporaryPDF.path))
        precondition(!FileManager.default.fileExists(atPath: translation.path))
        precondition(FileManager.default.fileExists(atPath: externalPDF.path))
        print("PASS queue clear persists, refuses active work and removes only queue-owned PDFs")
    }

    @MainActor
    private static func durableImport(python: URL, scratch: URL, failSave: Bool) async throws {
        let root = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let script = scratch.appendingPathComponent("durable.py")
        try """
            import json, sqlite3, sys, time, uuid
            from pathlib import Path
            req = json.load(sys.stdin)
            if req['action'] == 'collections':
                print(json.dumps(dict(event='collections', rows=[dict(id='C', name='Lab')], serverID='fixture')))
                sys.exit()
            assert req['action'] == 'batch' and len(req['jobs']) == 1
            job = req['jobs'][0]
            db = sqlite3.connect(r'\(root.path)/queue.sqlite3')
            def saved():
                return json.loads(db.execute('select payload from jobs').fetchone()[0])
            assert saved()['state'] == 'waiting'
            def send(event, **values):
                ack = str(uuid.uuid4())
                print(json.dumps(dict(event=event, jobID=job['jobID'], ack=ack, **values)), flush=True)
                path = Path(req['controlDirectory']) / ack
                for _ in range(300):
                    if path.exists():
                        assert path.read_text() == 'saved'
                        path.unlink()
                        return
                    time.sleep(0.01)
                raise RuntimeError('no ack')
            send('started')
            send('filed', key='ITEM0001', tag='CHI2026')
            assert saved()['zoteroKey'] == 'ITEM0001'
            send('original_saved')
            send('translation_checkpoint', checkpoint=dict(taskId='abc',stem='temp',port=8890,outputDir='dir',
                                                            digest='stub',mode='dual',state='accepted'))
            assert saved()['translation']['taskId'] == 'abc' and saved()['originalSaved']
            if \(failSave ? "True" : "False"):
                db.execute("CREATE TRIGGER stop BEFORE UPDATE ON jobs BEGIN SELECT RAISE(ABORT, 'disk full'); END")
                db.commit()
                print(json.dumps(dict(event='complete', jobID=job['jobID'], outcome='done')), flush=True)
                print(json.dumps(dict(event='batch_complete')), flush=True)
            else:
                sys.exit(9)
            """.write(to: script, atomically: true, encoding: .utf8)
        let suite = "FindPaper.recovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        do {
            let model = Workspace(queueDirectory: root, python: python, worker: script, defaults: defaults)
            model.reload()
            for _ in 0..<150 where model.busy { try await Task.sleep(nanoseconds: 20_000_000) }
            model.target = "C"
            let paper = Paper(title: "Research title", authors: [], venue: "", year: "", doi: "", arxiv: "", url: "", pdfs: [])
            model.showSearchResults([paper])
            await model.importPaper()
            precondition(model.jobs.count == 1 && model.batchActive)
            for _ in 0..<300 where model.busy { try await Task.sleep(nanoseconds: 20_000_000) }
            precondition(model.jobs.first?.state == .interrupted && model.jobs.first?.translation?.taskId == "abc")
            if failSave {
                precondition(model.outcome == "error" && model.stage.contains("结果未确认"))
            }
        }
        let saved = try QueueStore(directory: root).load()
        precondition(saved.first?.zoteroKey == "ITEM0001" && saved.first?.translation?.taskId == "abc")
        print(failSave ? "PASS failed terminal save cannot report completion" : "PASS immediate import persisted before work and survives abrupt worker exit")
    }

    @MainActor
    private static func cancellation(python: URL, scratch: URL) async throws {
        let script = scratch.appendingPathComponent("cancel.py")
        let marker = scratch.appendingPathComponent("child-ready")
        try """
            import json, signal, subprocess, sys, time
            from pathlib import Path
            req = json.load(sys.stdin)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            child = subprocess.Popen([sys.executable, '-B', '-c', 'import time; time.sleep(25)'], start_new_session=True)
            Path(r'\(marker.path)').write_text(str(child.pid))
            time.sleep(25)
            """.write(to: script, atomically: true, encoding: .utf8)
        let suite = "FindPaper.stop." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("crossref", forKey: "paperSearchSource")
        let model = Workspace(queueDirectory: scratch.appendingPathComponent("stop"), python: python,
                              worker: script, defaults: defaults)
        model.query = "test"
        model.search()
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let child = Int32(try String(contentsOf: marker, encoding: .utf8))!
        var replies = 0
        let delayed = model.requestTermination { replies += 1 }
        precondition(delayed)
        for _ in 0..<350 where model.busy { try await Task.sleep(nanoseconds: 20_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)
        precondition(!model.busy && replies == 1 && model.searchStatus == .cancelled)
        precondition(kill(child, 0) == -1 && errno == ESRCH)
        print("PASS quit escalates ignored SIGTERM, reaps detached child with open stdout and replies once")
    }

    @MainActor
    private static func searchFeedback(python: URL, scratch: URL) async throws {
        let script = scratch.appendingPathComponent("lookup-fixture.py")
        try """
            import json
            import signal
            import sys
            import time
            payload = json.load(sys.stdin)
            assert payload['action'] == 'lookup'
            assert 'openalexKey' not in payload
            query = payload['query']
            if query == 'silent':
                sys.exit(0)
            if query == 'cancel':
                signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
                time.sleep(5)
                sys.exit(0)
            if query == 'failure':
                print(json.dumps({'event': 'error', 'message': 'Crossref 请求限流。'}))
                sys.exit(1)
            print(json.dumps({'event': 'papers', 'rows': [] if query != 'invalid' else 'invalid',
                              'warning': 'OpenAlex 请求限流。' if query == 'partial' else ''}))
            """.write(to: script, atomically: true, encoding: .utf8)
        let suite = "FindPaper.searchSmoke." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw QueueStoreError("无法创建隔离的搜索测试设置。")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(PaperSearchSource.crossref.rawValue, forKey: "paperSearchSource")
        let model = Workspace(queueDirectory: scratch.appendingPathComponent("search-queue", isDirectory: true),
                              python: python, worker: script, defaults: defaults)
        let cases: [(String, Workspace.SearchStatus)] = [
            ("empty", .empty(warning: "")),
            ("partial", .empty(warning: "OpenAlex 请求限流。")),
            ("failure", .failed(message: "Crossref 请求限流。")),
            ("invalid", .failed(message: "无法读取检索结果。请重试或切换检索来源。")),
            ("silent", .failed(message: "检索进程未返回结果。请重新尝试。")),
            ("cancel", .cancelled),
        ]
        for (query, expected) in cases {
            model.query = query
            model.search()
            precondition(model.searchStatus == .searching)
            if query == "cancel" {
                try await Task.sleep(nanoseconds: 250_000_000)
                model.cancel()
            }
            for _ in 0..<100 where model.busy {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            precondition(model.searchStatus == expected && model.matching.isEmpty, "Unhandled search outcome \(query)")
        }
        model.searchSource = .dblp
        precondition(model.searchStatus == .idle)
        print("PASS candidate feedback for empty, partial, failed, invalid, silent and cancelled searches")
    }
}
