import Foundation

struct LibraryHint: Decodable {
    enum State: String, Decodable {
        case unknown, unmatched, review, metadata, original, dual, mono
    }

    let state: State
    let key: String?

    var title: String {
        switch state {
        case .unknown: "文库未核对"
        case .unmatched: "文库未匹配"
        case .review: "条目或版本待核对"
        case .metadata: "已入库 · 未识别原文"
        case .original: "已入库 · 有原文"
        case .dual: "已入库 · 有中英对照"
        case .mono: "已入库 · 有中文译文"
        }
    }

    var itemKey: String? {
        guard [.metadata, .original, .dual, .mono].contains(state), let key, key.utf8.count == 8,
              key.range(of: #"^[A-Z0-9]{8}$"#, options: .regularExpression) != nil else { return nil }
        return key
    }
}

/// Candidate hints have their own read-only process. Never share a queue or lookup callback.
@MainActor
final class LibraryProbe: ObservableObject {
    struct Target: Equatable {
        let endpoint: String
        let server: String
        let ids: [String]
        let pinned: [Bool]

        @MainActor init?(_ model: Workspace) {
            guard model.searchStatus == .results, !model.searchRunning, !model.batchActive,
                  model.activeAction != .collections, !model.serverID.isEmpty, !model.matching.isEmpty else { return nil }
            endpoint = model.zoteroEndpoint
            server = model.serverID
            ids = model.matching.prefix(20).map(\.id)
            pinned = model.matching.prefix(20).map { $0.pinned == true }
        }
    }

    private struct Request: Encodable {
        let action = "library_status"
        let protocolVersion = WorkerProtocol.version
        let zoteroURL, serverID: String
        let papers: [Paper]
    }

    private struct Reply: Decodable {
        let event, serverID: String
        let protocolVersion: Int
        let rows: [LibraryHint]
    }

    private(set) var current: Target?
    @Published private(set) var hints: [String: LibraryHint] = [:]
    private var session: WorkerSession?
    private var timeout: Task<Void, Never>?

    func stop() {
        current = nil
        timeout?.cancel()
        timeout = nil
        session?.cancel {}
        session = nil
        if !hints.isEmpty { hints = [:] }
    }

    func refresh(_ target: Target?, papers: [Paper]) async {
        guard !Task.isCancelled else { return }
        stop()
        guard let target else { return }
        try? await Task.sleep(nanoseconds: 180_000_000)
        guard !Task.isCancelled, papers.prefix(20).map(\.id) == target.ids else { return }
        current = target
        let request = Request(zoteroURL: target.endpoint, serverID: target.server, papers: papers.prefix(20).map {
            var paper = $0
            paper.versions = nil
            return paper
        })
        let lane = WorkerSession(python: WorkerProcess.bundledPython(),
                                 script: Bundle.main.url(forResource: "worker", withExtension: "py"))
        session = lane
        let finish = { [weak self, weak lane] in
            guard let self, let lane, self.session === lane else { return }
            self.timeout?.cancel()
            self.timeout = nil
            self.session = nil
            if self.hints.isEmpty {
                self.hints = Dictionary(uniqueKeysWithValues: Set(target.ids).map { ($0, LibraryHint(state: .unknown, key: nil)) })
            }
        }
        do {
            try lane.start(JSONEncoder().encode(request), event: { [weak self, weak lane] data in
                guard let self, let lane, self.session === lane,
                      let reply = try? JSONDecoder().decode(Reply.self, from: data),
                      reply.protocolVersion == WorkerProtocol.version, reply.event == "library_status",
                      reply.serverID == target.server, reply.rows.count == target.ids.count else { return }
                self.hints = Dictionary(zip(target.ids, reply.rows), uniquingKeysWith: { first, _ in first })
            }, exit: { _ in finish() }, failed: finish)
            timeout = Task { [weak lane] in
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                guard !Task.isCancelled else { return }
                lane?.cancel {}
                finish()
            }
        } catch { finish() }
    }
}
