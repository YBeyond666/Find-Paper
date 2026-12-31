import Darwin
import Foundation
import SQLite3

struct QueueStoreError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Protect the whole transaction, including nested load/remove during a clear.
final class QueueStore: QueueRepository, @unchecked Sendable {
    private let mutex = NSRecursiveLock()
    private var db: OpaquePointer?
    private var lock: Int32 = -1
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw QueueStoreError("无法创建队列锁。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw QueueStoreError("另一个 Find Paper 窗口正在使用任务队列。")
        }
        lock = fd
        do {
            let file = directory.appendingPathComponent("queue.sqlite3")
            let result = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
            guard result == SQLITE_OK else { throw QueueStoreError("无法打开任务队列。") }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try execute("CREATE TABLE IF NOT EXISTS jobs (id TEXT NOT NULL UNIQUE, payload BLOB NOT NULL)")
        } catch {
            sqlite3_close(db)
            close(fd)
            db = nil
            lock = -1
            throw error
        }
    }

    deinit {
        sqlite3_close(db)
        if lock >= 0 { close(lock) }
    }

    struct RejectedRow: Codable {
        let id: String
        let reason: String
        let payload: Data
    }
    private var rejectedRows: [RejectedRow] = []
    var rejected: [RejectedRow] {
        mutex.lock()
        defer { mutex.unlock() }
        return rejectedRows
    }

    func load() throws -> [QueueJob] {
        mutex.lock()
        defer { mutex.unlock() }
        let query = try prepare("SELECT id, payload FROM jobs ORDER BY rowid")
        defer { sqlite3_finalize(query) }
        var jobs: [QueueJob] = []
        rejectedRows = []
        var result = sqlite3_step(query)
        while result == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(query, 0))
            let data = sqlite3_column_blob(query, 1).map {
                Data(bytes: $0, count: Int(sqlite3_column_bytes(query, 1)))
            } ?? Data()
            do {
                let job = try JSONDecoder().decode(QueueJob.self, from: data)
                guard job.id.uuidString == id else { throw QueueStoreError("记录编号不一致") }
                jobs.append(job)
            } catch {
                rejectedRows.append(RejectedRow(id: id, reason: error.localizedDescription, payload: data))
            }
            result = sqlite3_step(query)
        }
        guard result == SQLITE_DONE else { throw databaseError() }
        return jobs
    }

    func save(_ jobs: [QueueJob]) throws { try write(jobs, replace: true) }

    /// Recheck uniqueness inside the transaction. A backup must never overwrite an existing row.
    func insertNew(_ jobs: [QueueJob]) throws { try write(jobs, replace: false) }

    private func write(_ jobs: [QueueJob], replace: Bool) throws {
        mutex.lock()
        defer { mutex.unlock() }
        guard !jobs.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            let conflict = replace ? " ON CONFLICT(id) DO UPDATE SET payload = excluded.payload" : ""
            let query = try prepare("INSERT INTO jobs (id, payload) VALUES (?, ?)" + conflict)
            defer { sqlite3_finalize(query) }
            for job in jobs {
                let payload = try JSONEncoder().encode(job)
                sqlite3_reset(query)
                guard sqlite3_bind_text(query, 1, job.id.uuidString, -1, transient) == SQLITE_OK,
                      payload.withUnsafeBytes({ sqlite3_bind_blob(query, 2, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw databaseError() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Delete exactly the selected IDs in a single transaction. An unreadable
    /// record must survive even if the database changed after startup.
    func remove(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        mutex.lock()
        defer { mutex.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let read = try prepare("SELECT payload FROM jobs WHERE id = ?")
            defer { sqlite3_finalize(read) }
            let delete = try prepare("DELETE FROM jobs WHERE id = ?")
            defer { sqlite3_finalize(delete) }
            let decoder = JSONDecoder()
            for id in ids {
                sqlite3_reset(read)
                guard sqlite3_bind_text(read, 1, id.uuidString, -1, transient) == SQLITE_OK,
                      sqlite3_step(read) == SQLITE_ROW, let bytes = sqlite3_column_blob(read, 0) else {
                    throw QueueStoreError("队列记录已变化，请重新打开应用核对。")
                }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(read, 0)))
                guard try decoder.decode(QueueJob.self, from: data).id == id else {
                    throw QueueStoreError("记录编号不一致，已取消移除。")
                }
                sqlite3_reset(read)
                sqlite3_reset(delete)
                guard sqlite3_bind_text(delete, 1, id.uuidString, -1, transient) == SQLITE_OK,
                      sqlite3_step(delete) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw databaseError() }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw databaseError() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw databaseError() }
        return statement
    }

    private func databaseError() -> QueueStoreError {
        QueueStoreError(db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "无法访问任务队列。")
    }
}
