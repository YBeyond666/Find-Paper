import Foundation

extension NativeSmoke {
    @MainActor
    static func release125(_ sample: QueueJob, python: URL, scratch: URL) async throws {
        let inputs = try BulkInput.parse("""
        10.1145/ABC
        https://doi.org/10.1145/abc
        DOI: 10.1145/ABC
        arXiv:1706.03762v1
        https://arxiv.org/pdf/1706.03762v1.pdf
        1706.03762v7
        https://example.org/Paper#a
        https://EXAMPLE.org/Paper#b
        A   Title
        a title
        中文文献
        """)
        precondition(inputs.inputs.count == 6 && inputs.duplicates == 5)
        precondition((try? BulkInput.parse("https://user:pass@example.org/item")) == nil)
        precondition((try? BulkInput.parse((0...50).map(String.init).joined(separator: "\n"))) == nil)
        precondition((try? BulkInput.parse("10.1145/")) == nil)
        print("PASS DOI, arXiv version, link and multilingual bulk deduplication, credential and line limits")

        let fullBatch = (1...50).map { "10.1145/\($0)" }
        let mixed = try BulkInput.parse((["https://doi.org/10.1145/", "10.1145/1"] + fullBatch).joined(separator: "\n"))
        precondition(mixed.inputs.count == 51 && mixed.duplicates == 1 && mixed.inputs[0].invalidReason != nil)
        let noisy = try BulkInput.parse(String(repeating: "10.1145/\n", count: 200) + "10.1145/valid")
        precondition(noisy.inputs.count == 52 && noisy.inputs[50].query == "10.1145/valid")
        precondition(noisy.inputs.last?.invalidReason?.contains("150") == true)
        print("PASS invalid rows do not consume valid lookup slots and diagnostic rows stay bounded")

        var row = BulkRow(input: inputs.inputs[1])
        var right = Paper(title: "Original", authors: [], venue: "", year: "", doi: "", arxiv: "1706.03762",
                          url: "", pdfs: [], edition: "arxiv", revision: "1706.03762v1")
        var wrong = right
        wrong.revision = "1706.03762v7"
        row.receive([wrong], warning: "")
        precondition(row.state == .failed)
        wrong.versions = [right, wrong]
        row.receive([wrong], warning: "")
        precondition(row.choices.count == 1 && row.selected == nil)
        row.selection = right.id
        precondition(row.selected?.revision == "1706.03762v1" && row.selected?.pinned == true)
        right.withdrawn = true
        row.receive([right], warning: "")
        precondition(row.choices.isEmpty && row.selection == nil)
        right.withdrawn = false
        right.source = "OpenReview"
        row.receive([right], warning: "")
        precondition(row.choices.isEmpty)
        print("PASS explicit version match only, pinned choice, OpenReview and withdrawn blocked")

        try verifyBoundaries(sample)
        checkVersionIndex()
        let fixture = scratch.appendingPathComponent("bulk_lookup.py")
        let code = #"""
        import json, sys, time, pathlib, os
        request=json.load(sys.stdin)
        assert request['action']=='lookup' and request['source']=='auto'
        assert not request['openalexKey']
        q=request['query']
        root=pathlib.Path(__file__).parent
        with open(root/'events','a') as f: print('start',q,file=f)
        print(json.dumps(dict(event='paper_preview',message='fixture',rows=[])),flush=True)
        if q.startswith('hang'): time.sleep(20)
        if q=='flaky' and not (root/'flaky').exists():
            (root/'flaky').touch()
            print(json.dumps(dict(event='error',message='old failure')),flush=True)
            time.sleep(0.15)
            print(json.dumps(dict(event='error',message='late failure')))
            sys.exit(1)
        time.sleep(0.12)
        with open(root/'events','a') as f: print('end',q,file=f)
        if q=='broken' and not (root/'once').exists():
            (root/'once').touch()
            print(json.dumps(dict(event='error',message='fixture offline')))
            sys.exit(1)
        paper=dict(title=q,authors=['A'],venue='Conf',year='2025',doi='10.1145/abc',arxiv='',url='',pdfs=[],
                   source='Crossref',edition='published',publication_type='proceedings-article')
        if q=='separate': paper['doi']='10.1145/separate'
        if q=='variants': paper['versions']=[paper.copy(),dict(paper,doi='10.1145/other',title='Other')]
        print(json.dumps(dict(event='papers',rows=[paper])))
        """#
        try code.write(to: fixture, atomically: true, encoding: .utf8)
        let suite = "FindPaper.bulk." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let lookup = BulkLookup(python: python, worker: fixture, credentials: { "" })
        let model = Workspace(queueDirectory: scratch.appendingPathComponent("bulk125"), python: python,
                              worker: fixture, defaults: defaults, bulkLookup: lookup)
        let store = model.queue!
        model.serverID = sample.serverID
        model.collections = [Collection(id: sample.collection, name: "Test")]
        func wait() async throws {
            for _ in 0..<400 where lookup.active { try await Task.sleep(nanoseconds: 15_000_000) }
            precondition(!lookup.active)
        }
        lookup.draft = "title\n10.1145/ABC\nbroken\n10.1145/mismatch\nTitle\nhttps://who:secret@example.org/p"
        lookup.start()
        try await wait()
        precondition(lookup.finished == 5 && lookup.duplicates == 1 && lookup.chosen.isEmpty)
        precondition(lookup.rows[2].message == "fixture offline" && lookup.rows[3].state == .failed)
        let lines = try String(contentsOf: scratch.appendingPathComponent("events"), encoding: .utf8)
        var count = 0, peak = 0
        for event in lines.split(separator: "\n") {
            count += event.hasPrefix("start") ? 1 : -1
            peak = max(peak, count)
        }
        precondition(lookup.rows[4].state == .invalid && !lines.contains("secret") && !lines.contains("第 6 行"))
        precondition(count == 0 && (1...2).contains(peak))
        for r in lookup.rows.prefix(2) { lookup.choose(r.id, r.choices[0].id) }
        lookup.retry(lookup.rows[2].id)
        try await wait()
        precondition(lookup.rows[2].state == .ready && lookup.chosen.count == 2 && model.jobs.isEmpty)
        print("PASS bounded lookup workers, per-line errors, retry and no automatic selection")

        lookup.target = sample.collection
        lookup.mode = "dual"
        let selected = model.bulkSubmission()!
        model.serverID = "switched"
        let stale = await model.commitBulk(selected)
        model.serverID = sample.serverID
        lookup.choose(lookup.rows[1].id, nil)
        let partial = await model.commitBulk(selected)
        precondition(!stale && !partial && model.jobs.isEmpty)
        lookup.choose(lookup.rows[1].id, lookup.rows[1].choices[0].id)
        let saved = await model.commitBulk(selected)
        var stored = try store.load()
        precondition(saved && stored.count == 1 && stored[0].paper.pinned == true)
        precondition(stored[0].mode == "dual" && stored[0].collection == sample.collection && stored[0].automaticSource == false)
        precondition(model.waitingCount == 1 && !model.batchActive)
        let original = stored[0].id
        stored[0].state = .done
        try store.save(stored)
        model.jobs = stored
        precondition(lookup.chosen.isEmpty)
        for r in lookup.rows.prefix(2) { lookup.choose(r.id, r.choices[0].id) }
        let repeated = await model.commitBulk(model.bulkSubmission()!)
        precondition(repeated && lookup.chosen.isEmpty && lookup.rows[1].queuedJob == original)
        stored = try store.load()
        precondition(stored.count == 1 && stored[0].id == original && stored[0].state == .done)
        print("PASS bulk insert-only persistence, stale confirmation, duplicate DOI and completed row preservation")

        var safe = QueueJob(paper: sample.paper, collection: sample.collection, collectionName: "Test",
                            serverID: sample.serverID, mode: "none")
        safe.state = .failed
        safe.reason = .network
        safe.phase = .download
        func group(_ job: QueueJob) -> RepairGroup {
            job.repairGroup(server: sample.serverID, collections: [sample.collection])
        }
        precondition(group(safe) == .network)
        var other = safe
        other.reason = .authentication
        precondition(group(other) == .institution)
        other.reason = .invalidPDF
        precondition(group(other) == .missing)
        other.reason = .rateLimit
        precondition(group(other) != .network)
        other = safe
        other.phase = .file
        precondition(group(other) == .library)
        other.prepareRetry()
        precondition(other.requireExistingItem == true)
        other = safe
        other.phase = .translate
        precondition(group(other) == .receipt)
        other.prepareRetry()
        let request = try other.workerPayload()
        precondition(request["needsTranslationReview"] as? Bool == true && request["restartTranslation"] == nil)
        var risky = safe
        risky.id = UUID()
        risky.originalSaved = true
        risky.mode = "dual"
        risky.zoteroKey = "ABCD2345"
        risky.phase = .attachTranslation
        risky.restartTranslation = true
        precondition(group(risky) == .receipt)
        try store.save([safe,risky])
        model.jobs = try store.load()
        await model.retryNetwork([safe.id, risky.id])
        precondition(model.waitingCount == 0)
        await model.retryNetwork([safe.id])
        stored = try store.load()
        precondition(model.waitingCount == 1 && stored.first { $0.id == safe.id }?.state == .waiting)
        precondition(stored.first { $0.id == risky.id }?.state == .failed && !model.batchActive)
        _ = await model.retry(risky.id)
        stored = try store.load()
        let guardRow = stored.first { $0.id == risky.id }!
        precondition(guardRow.hasPriorTranslation && guardRow.restartTranslation == nil && guardRow.requireExistingItem == true)
        print("PASS repair classification, atomic safe-only retry, no implicit paid resubmission or duplicate creation")

        lookup.edit()
        lookup.draft = "10.1145/ABC\nhttps://doi.org/10.1145/\nseparate\nvariants\n10.1145/mismatch\nhang0"
        lookup.mode = "mono"
        lookup.start()
        for _ in 0..<300 where lookup.finished < 5 { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(lookup.active && lookup.rows[1].state == .invalid && lookup.rows[4].state == .failed)
        for i in [1,3,4,5] { precondition(model.bulkSubmission(single: lookup.rows[i].id) == nil) }
        let first = lookup.rows[0], second = lookup.rows[2], versions = lookup.rows[3]
        lookup.choose(second.id, second.choices[0].id)
        let direct = model.bulkSubmission(single: first.id)!
        let beforeCount = model.jobs.count
        lookup.mode = "both"
        let wrongMode = await model.commitBulk(direct)
        precondition(!wrongMode && model.jobs.count == beforeCount)
        lookup.mode = "mono"
        let ok = await model.commitBulk(direct)
        stored = try store.load()
        precondition(ok && lookup.active && stored.count == beforeCount + 1)
        precondition(stored.last?.paper.doi == "10.1145/abc" && stored.last?.mode == "mono")
        precondition(lookup.chosen.map(\.id) == [second.choices[0].id])
        precondition(model.queuedPaper(for: lookup.rows[0]) != nil && !model.batchActive)
        print("PASS direct enqueue before completion, invalid/failed lines untouched, unrelated selection preserved")
        lookup.choose(versions.id, versions.choices[0].id)
        let initial = model.bulkSubmission(single: versions.id)!
        lookup.choose(versions.id, versions.choices[1].id)
        let wrongVersion = await model.commitBulk(initial)
        precondition(!wrongVersion && lookup.chosen.count == 2)
        let multi = await model.commitBulk(model.bulkSubmission()!)
        stored = try store.load()
        precondition(multi && stored.count == beforeCount + 3 && lookup.active && lookup.chosen.isEmpty)
        precondition(Set(stored.suffix(2).map(\.paper.doi)) == ["10.1145/separate","10.1145/other"])
        precondition(lookup.rows[1].state == .invalid && lookup.rows[4].state == .failed)
        print("PASS checked-only enqueue during slow lookup, no ambiguous choice or stale version commit")
        lookup.cancel()
        try await wait()
        let afterCancel = try store.load()
        precondition(afterCancel.count == stored.count && lookup.rows[5].state == .cancelled)
        if let id = lookup.rows[0].queuedJob { await model.remove(id) }
        precondition(model.queuedPaper(for: lookup.rows[0]) == nil)
        print("PASS cancelling remaining lookups preserves inserted tasks, removal clears submitted state")
        lookup.edit()
        lookup.draft = "flaky\nhang4\nlater"
        lookup.start()
        for _ in 0..<300 where lookup.rows.first?.state != .failed { try await Task.sleep(nanoseconds: 10_000_000) }
        let failed = lookup.rows[0]
        precondition(lookup.active && failed.state == .failed)
        lookup.retry(failed.id)
        let retryID = lookup.rows[0].id
        lookup.retry(failed.id)
        lookup.retry(retryID)
        precondition(lookup.rows[0].id == retryID && retryID != failed.id)
        for _ in 0..<400 where lookup.rows[0].state != .ready { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(lookup.active && lookup.rows[0].state == .ready && lookup.rows[1].state == .searching)
        precondition(lookup.rows[2].state == .ready)
        let history = try String(contentsOf: scratch.appendingPathComponent("events"), encoding: .utf8)
        let relevant = history.split(separator: "\n").filter { ["start flaky", "start later"].contains($0) }
        precondition(relevant == ["start flaky", "start later", "start flaky"])
        lookup.cancel()
        lookup.retry(lookup.rows[1].id)
        try await wait()
        precondition(lookup.rows[0].state == .ready && lookup.rows[1].state == .cancelled)
        print("PASS live retry queues once behind pending rows, ignores old callbacks and respects cancellation")
        lookup.edit()
        lookup.draft = "hang1\nhang2\nhang3"
        lookup.start()
        for _ in 0..<100 where !lookup.rows.contains(where: { $0.message == "fixture" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        precondition(lookup.rows.contains { $0.message == "fixture" })
        var replies = 0
        let delayed = model.requestTermination { replies += 1 }
        try await wait()
        await Task.yield()
        precondition(delayed && replies == 1 && lookup.rows.allSatisfy { $0.state == .cancelled })
        print("PASS cancellation stops pending and active lookups and replies to quit exactly once")
    }
}

private extension NativeSmoke {
    static func verifyBoundaries(_ sample: QueueJob) throws {
        var initial = QueueJob(paper: sample.paper, collection: sample.collection,
                               collectionName: "Test", serverID: sample.serverID, mode: "dual")
        initial.state = .running
        func failed(_ phase: String, _ source: QueueJob) throws -> QueueJob {
            let line = try JSONSerialization.data(withJSONObject: ["event":"error", "message":"fixture", "phase":phase])
            let event = try WorkerMessage.decode(line)
            return QueueCoordinator.reduce(source, event: event, ownsFile: { _ in false })!.job
        }
        func group(_ row: QueueJob) -> RepairGroup {
            row.repairGroup(server: sample.serverID, collections: [sample.collection])
        }
        var before = try failed("validate_collection", initial)
        precondition(group(before) == .library)
        before.prepareRetry()
        let request = try before.workerPayload()
        precondition(request["requireExistingItem"] == nil)
        var after = try failed("file", initial)
        after.prepareRetry()
        precondition(after.requireExistingItem == true)
        print("PASS validation failure allows first write, unknown file result still requires existing item")

        initial.zoteroKey = "ITEM0001"
        initial.originalSaved = true
        var startup = try failed("prepare_translation", initial)
        precondition(group(startup) == .environment && !startup.translationUncertain)
        startup.markInterrupted()
        startup.prepareRetry()
        let fresh = try startup.workerPayload()
        precondition(fresh["requireExistingItem"] as? Bool == true && fresh["needsTranslationReview"] == nil)
        precondition(fresh["restartTranslation"] == nil)
        initial.needsTranslationReview = true
        let reviewed = try failed("prepare_translation", initial)
        precondition(group(reviewed) == .receipt)
        initial.needsTranslationReview = nil
        var legacy = try failed("translate", initial)
        precondition(group(legacy) == .receipt)
        legacy.prepareRetry()
        precondition(legacy.needsTranslationReview == true)
        print("PASS unsubmitted startup failure may retry, prior history and ambiguous legacy phases stay protected")
    }

    static func checkVersionIndex() {
        var published = Paper(title:"A", authors:[], venue:"", year:"", doi:"10.1145/ABC", arxiv:"", url:"",
                              pdfs:[], edition:"published", publicationType:"journalArticle")
        let disputed = Paper(title:"B", authors:[], venue:"", year:"", doi:"10.1145/abc", arxiv:"", url:"",
                             pdfs:[], edition:"preprint", publicationType:"preprint")
        var draft = Paper(title:"C", authors:[], venue:"", year:"", doi:"", arxiv:"2001.12345", url:"",
                          pdfs:[], edition:"arxiv", revision:"2001.12345v1")
        var withdrawn = draft
        withdrawn.withdrawn = true
        var other = draft
        other.revision = "2001.12345v2"
        var grouped = published
        grouped.versions = [published, other, disputed, withdrawn]
        let index = PaperVersionIndex([grouped, other], positions: .verified)
        precondition(index.invalidates(published) && index.invalidates(draft) && !index.invalidates(other))
        precondition(index.position(of: other.id)?.row == 0 && index.position(of: other.id)?.choice == 1)
        draft.revision = draft.arxiv
        precondition(index.invalidates(draft))
        published.edition = "accepted"
        precondition(!index.invalidates(published))
        var row = BulkRow(input: BulkInput(query: "A", identity: .title("a")))
        row.receive([grouped], warning: "")
        precondition(row.choices.map(\.id) == [other.id,disputed.id])
        print("PASS indexed evidence preserves case-insensitive DOI conflicts, arXiv revision boundaries and order")
    }
}
