import Foundation

struct BulkInput {
    enum Identity: Hashable {
        case doi(String), arxiv(String), web(String), title(String), invalid(Int)
    }
    let query: String
    let identity: Identity
    var invalidReason: String? = nil
    static let limit = 50

    struct Invalid: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func parse(_ text: String) throws -> (inputs: [BulkInput], duplicates: Int) {
        guard text.utf8.count <= 128 * 1024 else { throw Invalid(message: "请分批粘贴，每批最多 128 KiB。") }
        var unique = Set<Identity>(), inputs = [BulkInput](), duplicates = 0, invalidCount = 0
        for (n, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let value = SearchText.submitted(String(line))
            if value.isEmpty { continue }
            let input: Self
            do {
                guard value.utf8.count <= 2048 else { throw Invalid(message: "第 \(n+1) 行太长，请核对换行。") }
                input = try Self.normalize(value, line: n+1)
            } catch let error as Invalid {
                // Bound diagnostic rows separately so malformed lines never take a lookup slot.
                invalidCount += 1
                if invalidCount <= limit {
                    inputs.append(Self(query: "第 \(n+1) 行", identity: .invalid(n), invalidReason: error.message))
                }
                continue
            }
            if unique.insert(input.identity).inserted { inputs.append(input) } else { duplicates += 1 }
            guard unique.count <= limit else { throw Invalid(message: "每批最多 \(limit) 条不同的有效输入，请拆分后再查。") }
        }
        guard !inputs.isEmpty else { throw Invalid(message: "请每行输入一篇论文。") }
        if inputs.allSatisfy({ $0.invalidReason != nil }) {
            throw Invalid(message: inputs[0].invalidReason ?? "请检查输入。")
        }
        if invalidCount > limit {
            inputs.append(Self(query: "其他无效输入", identity: .invalid(-1),
                               invalidReason: "另有 \(invalidCount - limit) 行格式无效。"))
        }
        return (inputs, duplicates)
    }

    private static func normalize(_ value: String, line: Int) throws -> Self {
        var id = value.lowercased()
        if id.hasPrefix("https://") || id.hasPrefix("http://") {
            guard var parts = URLComponents(string: value), let host = parts.host?.lowercased(), !host.isEmpty,
                  parts.user == nil, parts.password == nil, !value.contains(" ") else {
                throw Invalid(message: "第 \(line) 行网址无效或包含登录凭据。")
            }
            parts.scheme = parts.scheme?.lowercased()
            parts.host = host
            parts.fragment = nil
            let path = parts.path.dropFirst().lowercased()
            if ["doi.org", "dx.doi.org"].contains(host) {
                id = path
            } else if ["arxiv.org","www.arxiv.org","export.arxiv.org"].contains(host),
                      path.hasPrefix("abs/") || path.hasPrefix("pdf/") {
                id = String(path.dropFirst(4)).replacingOccurrences(of: #"\.pdf$"#, with: "", options: .regularExpression)
            } else {
                guard let url = parts.string else { throw Invalid(message: "第 \(line) 行网址无效。") }
                return Self(query: url, identity: .web(url))
            }
        }
        id = id.replacingOccurrences(of: #"^(?:doi|arxiv):\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^10\.48550/arxiv\."#, with: "", options: .regularExpression)
        if id.range(of: #"^10\.\d{4,9}/[^\s?#]+$"#, options: .regularExpression) != nil {
            return Self(query: id, identity: .doi(id))
        }
        if id.range(of: #"^(?:\d{4}\.\d{4,5}|[a-z-]+/\d{7})(?:v[1-9]\d*)?$"#, options: .regularExpression) != nil {
            return Self(query: id, identity: .arxiv(id))
        }
        guard !id.hasPrefix("10."), !value.contains("://"), !value.lowercased().hasPrefix("arxiv:"),
              !value.lowercased().hasPrefix("doi:") else {
            throw Invalid(message: "请检查第 \(line) 行的 DOI、arXiv 编号或链接。")
        }
        return Self(query: value, identity: .title(value.lowercased()))
    }

    func accepts(_ paper: Paper) -> Bool {
        guard !paper.isReferenceOnly, !paper.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !paper.pdfs.contains(where: { SourcePolicy.isOpenReview(URL(string: $0)) }) else { return false }
        if paper.edition == "arxiv" {
            guard let revision = paper.revision?.lowercased(), !paper.normalizedArxiv.isEmpty,
                  revision.hasPrefix(paper.normalizedArxiv + "v"),
                  revision.dropFirst(paper.normalizedArxiv.count + 1).allSatisfy({ $0.isNumber }),
                  revision.count > paper.normalizedArxiv.count + 1 else { return false }
        }
        switch identity {
        case let .doi(value): return paper.doi.lowercased() == value
        case let .arxiv(value):
            return paper.edition == "arxiv" && (value == paper.revision?.lowercased() || value == paper.normalizedArxiv)
        case let .web(url): return !SourcePolicy.isOpenReview(URL(string: url))
        case .title: return true
        case .invalid: return false
        }
    }
}

struct BulkRow: Identifiable {
    enum State { case pending, searching, ready, failed, cancelled, invalid }
    let id = UUID()
    let input: BulkInput
    var state = State.pending
    var message = ""
    var choices: [Paper] = []
    var selection: String?
    var queuedJob: UUID?

    /// A single result can be confirmed directly. Ambiguous rows require a version choice.
    var directCandidate: Paper? {
        guard state == .ready else { return nil }
        if let selected { return selected }
        guard choices.count == 1, input.accepts(choices[0]) else { return nil }
        return choices[0]
    }

    var selected: Paper? {
        guard state == .ready, let selection else { return nil }
        return choices.first { $0.id == selection && input.accepts($0) }
    }

    mutating func receive(_ results: [Paper], warning: String) {
        var seen = Set<String>()
        choices = []
        selection = nil
        let index = PaperVersionIndex(results)
        for row in results {
            if Task.isCancelled { return }
            for var paper in row.choices where input.accepts(paper) && !index.invalidates(paper) {
                paper.versions = nil
                paper.pinned = true
                if seen.insert(paper.id).inserted { choices.append(paper) }
            }
        }
        state = choices.isEmpty ? .failed : .ready
        if choices.isEmpty {
            message = results.isEmpty ? (warning.isEmpty ? "未找到论文，请检查输入。" : warning)
                : results.allSatisfy(\.isReferenceOnly) ? results[0].restriction : "未找到标识和版本一致的可用题录。"
        } else { message = warning }
    }
}
