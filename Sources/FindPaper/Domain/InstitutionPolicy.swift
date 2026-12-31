import Foundation

/// Login, public download and loopback APIs intentionally have separate policies.
enum InstitutionPolicy {
    static func secure(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, !SourcePolicy.isOpenReview(url) else { return false }
        return true
    }

    static func permits(_ url: URL?, download: Bool = false) -> Bool {
        guard let url else { return false }
        if url.absoluteString == "about:blank" { return !download }
        if url.scheme == "blob" { return secure(URL(string: String(url.absoluteString.dropFirst(5)))) }
        return secure(url)
    }
}

struct TransferBudget {
    enum Failure { case size, timeout }
    let start: TimeInterval
    private var lastChange: TimeInterval
    private var lastBytes: Int64 = 0

    init(now: TimeInterval) {
        start = now
        lastChange = now
    }

    mutating func check(now: TimeInterval, bytes: Int64, expected: Int64) -> Failure? {
        if max(bytes, expected) > 100 * 1024 * 1024 { return .size }
        if bytes > lastBytes { lastChange = now; lastBytes = bytes }
        if now - start >= 180 || now - lastChange >= 30 { return .timeout }
        return nil
    }
}
