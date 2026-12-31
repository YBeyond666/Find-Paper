import Foundation

/// Exported JSON is an interchange format. Paths and runtime credentials are never trusted on import.
struct QueueBackup: Codable {
    var version: Int? = 1
    let jobs: [QueueJob]
    let unreadable: [QueueStore.RejectedRow]

    static func read(_ url: URL) throws -> QueueBackup {
        let limit = 32 * 1024 * 1024
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) <= limit else {
            throw QueueStoreError("请选择不超过 32 MiB 的普通 JSON 文件。")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let result = try? JSONDecoder().decode(Self.self, from: data),
              result.version == nil || result.version == 1, result.jobs.count <= 50000 else {
            throw QueueStoreError("备份格式无效、版本不支持或超过 50,000 条，当前队列未改变。")
        }
        return result
    }
}

struct QueueRestorePlan: Identifiable {
    let id = UUID()
    let library: String
    let revision: Int
    private(set) var additions: [QueueJob] = []
    private(set) var duplicates = 0, otherLibrary = 0, invalid = 0, files = 0, reviews = 0

    init(backup: QueueBackup, existing: [QueueJob], reserved: Set<UUID>, library: String,
         collections: [Collection], revision: Int) throws {
        guard !library.isEmpty else { throw QueueStoreError("请先连接支持写入的 Zotero 文库。") }
        self.library = library
        self.revision = revision
        invalid = backup.unreadable.count
        var ids = reserved.union(existing.map(\.id))
        var known = existing
        var index = QueueIndex()
        struct Destination: Hashable {
            let key, collection, mode: String
            init(_ job: QueueJob) { key = job.zoteroKey; collection = job.collection; mode = job.mode }
        }
        var keys = Set<Destination>()
        let names = Dictionary(collections.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        func register(_ job: QueueJob, at position: Int) {
            if !job.zoteroKey.isEmpty { keys.insert(Destination(job)) }
            index.insert(job, at: position, includeCompleted: true)
        }
        for (position, job) in existing.enumerated() where job.serverID == library { register(job, at: position) }
        for var row in backup.jobs {
            guard row.serverID == library else { otherLibrary += 1; continue }
            guard let name = names[row.collection], row.awaitingVerification != true,
                  !row.paper.isReferenceOnly, !row.paper.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  PaperOutput(rawValue: row.mode) != nil,
                  row.zoteroKey.isEmpty || row.zoteroKey.range(of: #"^[A-Z0-9]{8}$"#, options: .regularExpression) != nil,
                  !row.originalSaved || !row.zoteroKey.isEmpty else { invalid += 1; continue }
            guard ids.insert(row.id).inserted, !keys.contains(Destination(row)),
                  !index.candidates(row.paper).contains(where: {
                      known[$0].collection == row.collection && known[$0].mode == row.mode && known[$0].paper.matches(row.paper)
                  }) else {
                duplicates += 1
                continue
            }
            row.collectionName = name
            let detachedFile = (row.requiresLocalPDF == true || !row.localPDF.isEmpty) && !row.originalSaved && row.state != .done
            row.requiresLocalPDF = detachedFile
            row.localPDF = ""
            row.localLabel = nil
            row.diagnostic = nil
            row.fullTextPage = nil
            row.ieeeDirectIssue = nil
            row.pdfURL = nil
            row.pdfSource = nil
            row.paper.versions = nil
            row.sourceOptions = nil
            row.automaticSource = nil
            row.progress = nil
            row.reason = nil
            // Never replay a port, task id, output path or consent from a backup.
            // Recovery may still use the local library + input digest ledger.
            let review = row.hasPriorTranslation || row.restartTranslation == true ||
                row.phase == .translate || row.phase == .attachTranslation ||
                (row.originalSaved && row.mode != "none")
            if row.state != .done {
                row.requireExistingItem = row.requireExistingItem == true || !row.zoteroKey.isEmpty ||
                    row.phase == .file || row.phase == .attachOriginal || review
                row.needsTranslationReview = review
                row.state = .interrupted
                row.message = "已暂停，请核对后恢复。"
                if detachedFile { files += 1; row.message += "请重新选择本地 PDF。" }
                if review { reviews += 1; row.message += "仅核对已有译文及本机回执，不自动提交翻译。" }
            } else {
                row.needsTranslationReview = nil
                row.message = "从备份恢复的完成记录，未重新验证附件。"
            }
            row.phase = nil
            row.translation = nil
            row.restartTranslation = nil
            register(row, at: known.count)
            known.append(row)
            additions.append(row)
        }
    }
}
