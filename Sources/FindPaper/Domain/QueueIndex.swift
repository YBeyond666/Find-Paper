import Foundation

/// An enqueue transaction builds one snapshot. The next one sees edits, removals and retries.
struct QueueIndex {
    private enum Key: Hashable { case doi(String), arxiv(String), title(String) }
    private var buckets: [Key: [Int]] = [:]

    private func keys(_ p: Paper) -> [Key] {
        var result: [Key] = [.title(Paper.normalized(p.title))]
        if !p.doi.isEmpty { result.append(.doi(p.doi.lowercased())) }
        if !p.arxiv.isEmpty { result.append(.arxiv(p.normalizedArxiv)) }
        return result
    }

    mutating func insert(_ job: QueueJob, at position: Int, includeCompleted: Bool = false) {
        guard includeCompleted || job.state != .done, !(job.awaitingVerification == true && job.state == .failed) else { return }
        for key in keys(job.paper) { buckets[key, default: []].append(position) }
    }

    func candidates(_ paper: Paper) -> [Int] {
        Array(Set(keys(paper).flatMap { buckets[$0] ?? [] })).sorted()
    }
}
