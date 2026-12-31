import Foundation

/// Independent read-only lanes. A row becomes selectable only after a clean worker exit.
@MainActor
final class BulkLookup: ObservableObject {
    @Published var draft = ""
    @Published var target = ""
    @Published var mode = "none"
    private var library: String?

    func syncDestination(_ model: Workspace) {
        if library != model.serverID {
            target = library == nil || library == "" ? model.target : ""
            mode = model.mode
            library = model.serverID
        }
        if !model.collections.contains(where: { $0.id == target }) { target = "" }
    }

    func didCommit(_ picks: [BulkSubmission.Pick], queueIDs: [String: UUID]) {
        let items = Dictionary(uniqueKeysWithValues: picks.map { ($0.row, $0.paperID) })
        var snapshot = rows
        for i in snapshot.indices {
            guard let paperID = items[snapshot[i].id], let jobID = queueIDs[paperID] else { continue }
            snapshot[i].queuedJob = jobID
            if snapshot[i].selection == paperID { snapshot[i].selection = nil }
        }
        rows = snapshot
    }

    @Published private(set) var rows: [BulkRow] = []
    @Published private(set) var duplicates = 0
    @Published var notice = ""
    @Published private(set) var active = false
    @Published private(set) var stopping = false
    private let python: URL?
    private let worker: URL?
    private let credentials: @Sendable () -> String
    private var token = UUID()
    private var key = ""
    private var lanes: [UUID: WorkerSession] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var results: [UUID: Task<BulkRow?, Never>] = [:]
    private var onStopped: (() -> Void)?
    private var pending: [Int] = []
    static let concurrency = 2

    init(python: URL?, worker: URL?, credentials: @escaping @Sendable () -> String = { OpenAlexCredentials.openAlexKey() }) {
        self.python = python
        self.worker = worker
        self.credentials = credentials
    }

    var chosen: [Paper] { rows.compactMap(\.selected) }
    var finished: Int { rows.filter { $0.state != .pending && $0.state != .searching }.count }

    func start() {
        guard !active, rows.isEmpty else { return }
        do {
            let parsed = try BulkInput.parse(draft)
            duplicates = parsed.duplicates
            rows = parsed.inputs.map { input in
                if let reason = input.invalidReason {
                    return BulkRow(input: input, state: .invalid, message: reason + " 已跳过，不影响其他论文。")
                }
                return BulkRow(input: input)
            }
            begin(rows.indices.filter { rows[$0].state == .pending })
        } catch { notice = error.localizedDescription }
    }

    func edit() {
        guard !active else { return }
        rows = []
        duplicates = 0
        notice = ""
    }

    func choose(_ id: UUID, _ paperID: String?) {
        guard let i = rows.firstIndex(where: { $0.id == id }), rows[i].state == .ready else { return }
        guard paperID == nil || rows[i].choices.contains(where: { $0.id == paperID }) else { return }
        rows[i].selection = paperID
        notice = ""
    }

    func retry(_ id: UUID? = nil) {
        guard !stopping, !active || id != nil else { return }
        let indices = rows.indices.filter { (id == nil || rows[$0].id == id) &&
            (rows[$0].state == .failed || rows[$0].state == .cancelled) }
        guard !indices.isEmpty else { return }
        for i in indices { rows[i] = BulkRow(input: rows[i].input) }
        if active {
            // popLast drains the original batch first. Never replace its token or credentials.
            pending.insert(contentsOf: indices.reversed(), at: 0)
            pump()
        } else {
            begin(indices)
        }
    }

    private func begin(_ indices: [Int]) {
        pending = indices.reversed()
        notice = ""
        active = true
        token = UUID()
        let generation = token, read = credentials
        Task { [weak self] in
            let value = await Task.detached(priority: .utility) { read() }.value
            guard let self, self.token == generation, self.active else { return }
            self.key = value
            self.pump()
        }
    }

    func cancel(then completion: (() -> Void)? = nil) {
        guard active else { completion?(); return }
        if let completion { onStopped = completion }
        guard !stopping else { return }
        stopping = true
        token = UUID()
        pending.removeAll()
        for i in rows.indices where [.pending, .searching].contains(rows[i].state) {
            rows[i].state = .cancelled
            rows[i].message = "已取消"
        }
        for (id, lane) in lanes {
            timers[id]?.cancel()
            results[id]?.cancel()
            lane.cancel { [weak self] in self?.end(id, success: false) }
        }
        pump()
    }

    private func pump() {
        while lanes.count < Self.concurrency, let i = pending.popLast() {
            let id = rows[i].id
            let lane = WorkerSession(python: python, script: worker)
            rows[i].state = .searching
            rows[i].message = "正在查询…"
            let request: [String: Any] = ["action": "lookup", "protocolVersion": WorkerProtocol.version,
                                          "source": "auto", "query": rows[i].input.query, "openalexKey": key]
            do {
                try lane.start(JSONSerialization.data(withJSONObject: request),
                    event: { [weak self] line in self?.receive(line, index: i, id: id) },
                    exit: { [weak self] code in self?.end(id, success: code == 0) },
                    failed: { [weak self] in self?.end(id, success: false) })
                lanes[id] = lane
                timers[id] = Task { [weak self, weak lane] in
                    try? await Task.sleep(nanoseconds: 90_000_000_000)
                    guard !Task.isCancelled, let self, self.lanes[id] != nil else { return }
                    if self.rows[i].id == id && self.rows[i].state == .searching {
                        self.fail(i, "查询超时，请重试。")
                    }
                    lane?.cancel { [weak self] in self?.end(id, success: false) }
                }
            } catch { fail(i, "无法启动检索服务，请检查安装包。") }
        }
        if lanes.isEmpty && pending.isEmpty {
            active = false
            stopping = false
            key = ""
            let done = onStopped
            onStopped = nil
            done?()
        }
    }

    private func fail(_ i: Int, _ message: String) {
        rows[i].state = .failed
        rows[i].message = message
    }

    private func receive(_ line: Data, index i: Int, id: UUID) {
        guard lanes[id] != nil, rows[i].id == id, rows[i].state == .searching else { return }
        do {
            let message = try WorkerMessage.decode(line)
            switch message.event {
            case .preview: rows[i].message = message.message ?? "正在核对来源…"
            case .papers:
                let snapshot = rows[i]
                results[id]?.cancel()
                results[id] = Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled, let papers = try? WorkerMessage.rows(Paper.self, from: line) else { return nil }
                    var result = snapshot
                    result.receive(papers, warning: message.warning ?? "")
                    return Task.isCancelled ? nil : result
                }
            case .error: fail(i, message.message ?? "查询失败")
            default: break
            }
        } catch { fail(i, "无法读取结果，请重试。") }
    }

    private func end(_ id: UUID, success: Bool) {
        timers.removeValue(forKey: id)?.cancel()
        guard success, let parser = results[id] else {
            results[id]?.cancel()
            finish(id, result: nil, message: "检索服务未正常返回，请重试。")
            return
        }
        // Keep the slot until both the process and the parser have finished.
        Task { [weak self] in
            let row = await parser.value
            self?.finish(id, result: row, message: "无法读取结果，请重试。")
        }
    }

    private func finish(_ id: UUID, result: BulkRow?, message: String) {
        guard lanes.removeValue(forKey: id) != nil else { return }
        results[id] = nil
        if let i = rows.firstIndex(where: { $0.id == id }), rows[i].state == .searching {
            if let result { rows[i] = result }
            else { fail(i, message) }
        }
        pump()
    }
}
