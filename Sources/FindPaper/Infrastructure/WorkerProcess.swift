import Foundation
import Darwin

enum WorkerProcess {
    static func bundledPython(in bundle: Bundle = .main) -> URL? {
        bundle.resourceURL?.appendingPathComponent("Python/arm64/bin/python3.12")
    }

    // Recheck birth times before signalling descendants, including engines in separate sessions.
    private struct Child {
        let pid: pid_t
        let seconds: UInt64
        let micros: UInt64

        init?(_ pid: pid_t, parent: pid_t? = nil) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            if let parent, info.pbi_ppid != UInt32(parent) { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            micros = info.pbi_start_tvusec
        }

        func forceStop() {
            guard let current = Child(pid), current.seconds == seconds, current.micros == micros else { return }
            kill(pid, SIGKILL)
        }
    }

    private static func descendants(_ parent: pid_t) -> [Child] {
        var ids = [pid_t](repeating: 0, count: 512)
        let length = Int32(ids.count * MemoryLayout<pid_t>.size)
        guard proc_listchildpids(parent, &ids, length) > 0 else { return [] }
        return ids.compactMap { Child($0, parent: parent) }.flatMap { descendants($0.pid) + [$0] }
    }

    @discardableResult
    static func stop(_ process: Process) -> (@Sendable () -> Void)? {
        guard process.isRunning else { return nil }
        let pid = process.processIdentifier
        let children = descendants(pid)
        process.terminate()
        let cleanup: @Sendable () -> Void = {
            if process.isRunning {
                descendants(pid).forEach { $0.forceStop() }
                if getpgid(pid) == pid { kill(-pid, SIGKILL) }
                else { kill(pid, SIGKILL) }
            }
            children.forEach { $0.forceStop() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: cleanup)
        return cleanup
    }

    // Keep only known error classes, never messages, paths, tokens or request bodies.
    private static func diagnostic(_ bytes: Data) -> String? {
        let text = String(decoding: bytes.suffix(8192), as: UTF8.self)
        let names = ["ModuleNotFoundError", "ImportError", "PermissionError", "TimeoutError",
                     "ConnectionError", "ValueError", "RuntimeError", "MemoryError", "OSError"]
        return names.first { text.contains($0 + ":") }
    }

    @MainActor
    static func launch(
        python: URL,
        script: URL,
        request: Data,
        onDiagnostic: @escaping @MainActor (String) -> Void = { _ in },
        onEvent: @escaping @MainActor (Data) -> Void,
        onExit: @escaping @MainActor (Int32) -> Void,
        onTransportError: @escaping @MainActor () -> Void
    ) throws -> Process {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = python
        process.arguments = ["-E", "-s", "-B", "-u", script.path]
        process.standardInput = input
        process.standardOutput = output
        let errors = Pipe()
        process.standardError = errors
        try process.run()

        Task.detached {
            let stderr = errors.fileHandleForReading
            let stdout = output.fileHandleForReading
            var tail = Data()
            var buffer = Data()
            do {
                try input.fileHandleForWriting.write(contentsOf: request)
                try input.fileHandleForWriting.close()
                var pipes = [pollfd(fd: stdout.fileDescriptor, events: Int16(POLLIN), revents: 0),
                             pollfd(fd: stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)]
                var bytes = [UInt8](repeating: 0, count: 16384)
                var exitSeen: TimeInterval?
                while true {
                    if !process.isRunning {
                        let now = ProcessInfo.processInfo.systemUptime
                        if exitSeen == nil { exitSeen = now }
                        if now - (exitSeen ?? now) > 0.5 { break }
                    }
                    let ready = poll(&pipes, 2, 100)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        throw CocoaError(.fileReadUnknown)
                    }
                    if ready == 0, exitSeen != nil { break }
                    for index in pipes.indices where pipes[index].revents != 0 {
                        let count = Darwin.read(pipes[index].fd, &bytes, bytes.count)
                        if count < 0 && errno == EINTR { continue }
                        if count <= 0 { pipes[index].fd = -1; continue }
                        if index == 1 {
                            tail.append(contentsOf: bytes.prefix(count))
                            tail = Data(tail.suffix(8192))
                            continue
                        }
                        buffer.append(contentsOf: bytes.prefix(count))
                        while let end = buffer.firstIndex(of: 10) {
                            let line = Data(buffer[..<end])
                            buffer.removeSubrange(...end)
                            await onEvent(line)
                        }
                    }
                    if pipes.allSatisfy({ $0.fd < 0 }), !process.isRunning { break }
                }
                if !buffer.isEmpty { await onEvent(buffer) }
                if process.terminationStatus != 0, let reason = diagnostic(tail) { await onDiagnostic(reason) }
                await onExit(process.terminationStatus)
            } catch {
                try? input.fileHandleForWriting.close()
                stop(process)
                await onTransportError()
            }
        }
        return process
    }
}
