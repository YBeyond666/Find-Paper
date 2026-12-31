import Foundation

struct QueueSummary {
    var waiting = 0, finished = 0, needsFullText = 0, failed = 0, verifying = 0

    init(_ jobs: [QueueJob]) {
        for job in jobs { count(job, by: 1) }
    }

    mutating func count(_ job: QueueJob, by delta: Int) {
        switch job.state {
        case .done: finished += delta
        case .waiting:
            if job.awaitingVerification == true { verifying += delta } else { waiting += delta }
        case .needsFullText: needsFullText += delta
        case .failed, .interrupted: failed += delta
        case .running: break
        }
    }
}

enum QueueSearch {
    static func matches(_ query: String, in jobs: [QueueJob]) -> Set<UUID> {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var result = Set<UUID>()
        for job in jobs {
            if Task.isCancelled { break }
            let paper = job.paper
            let fields = [paper.title, paper.doi, paper.arxiv, paper.revision ?? "", paper.venue,
                          paper.year, paper.conferenceTag ?? "", paper.source ?? "", job.collectionName]
            let text = (fields + paper.authors).joined(separator: " ").lowercased()
            if words.allSatisfy({ text.contains($0) }) { result.insert(job.id) }
        }
        return result
    }
}
