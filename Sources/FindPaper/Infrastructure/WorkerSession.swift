import Foundation

/// One execution lane with a single terminal callback, even when a timeout races an exit.
@MainActor
final class WorkerSession {
    private let python: URL?
    private let script: URL?
    private var generation: UUID?
    private var process: Process?
    private var cleanup: (@Sendable () -> Void)?
    private(set) var diagnostic: String?

    init(python: URL?, script: URL?) {
        self.python = python
        self.script = script
    }

    var isAvailable: Bool {
        guard let python, let script else { return false }
        return FileManager.default.isExecutableFile(atPath: python.path)
            && FileManager.default.isReadableFile(atPath: script.path)
    }
    var running: Bool { generation != nil }

    func start(_ data: Data, event: @escaping (Data) -> Void, exit: @escaping (Int32) -> Void,
               failed: @escaping () -> Void) throws {
        guard !running, let python, let script else { throw WorkerProtocol.Failure.malformed }
        let id = UUID()
        diagnostic = nil
        generation = id
        do {
            process = try WorkerProcess.launch(python: python, script: script, request: data,
                onDiagnostic: { [weak self] in if self?.generation == id { self?.diagnostic = $0 } },
                onEvent: { [weak self] in if self?.generation == id { event($0) } },
                onExit: { [weak self] code in self?.finish(id) { exit(code) } },
                onTransportError: { [weak self] in self?.finish(id, failed) })
        } catch {
            generation = nil
            throw error
        }
    }

    func cancel(timedOut: @escaping () -> Void) {
        guard let process, let id = generation else { return }
        cleanup = WorkerProcess.stop(process)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self?.finish(id, timedOut)
        }
    }

    private func finish(_ id: UUID, _ completion: () -> Void) {
        guard generation == id else { return }
        generation = nil
        cleanup?()
        cleanup = nil
        process = nil
        completion()
    }
}
