import Foundation

struct Collection: Decodable, Identifiable {
    let id: String
    let name: String
}

struct Paper: Codable, Identifiable {
    var title: String
    let authors: [String]
    let venue: String
    let year: String
    let doi: String
    let arxiv: String
    let url: String
    let pdfs: [String]
    var venueSource: String? = nil
    var conferenceTag: String? = nil
    var source: String? = nil
    var edition: String? = nil
    var revision: String? = nil
    var pinned: Bool? = nil
    var versions: [Paper]? = nil
    var publicationType: String?
    var sourceType: String?
    var sourceSubtype: String?
    var withdrawn: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case title, authors, venue, year, doi, arxiv, url, pdfs, source, edition, revision, pinned, versions, withdrawn
        case publicationType = "publication_type"
        case sourceType = "source_type"
        case sourceSubtype = "source_subtype"
        case venueSource = "venue_source"
        case conferenceTag = "conference_tag"
    }

    var id: String { [title, doi, arxiv, url, year, authors.first ?? "", source ?? "", edition ?? "", revision ?? "", pdfs.joined(separator: " ")].joined(separator: "|") }
    var choices: [Paper] { versions ?? [self] }
    var olderRevisions: [String] {
        let known = Set(choices.compactMap(\.revision))
        var result: [String] = []
        for item in choices where item.edition == "arxiv" && !item.isReferenceOnly && !item.arxiv.isEmpty {
            guard let id = item.revision, id.hasPrefix(item.arxiv + "v"),
                  let number = Int(id.dropFirst(item.arxiv.count + 1)), (2...1000).contains(number) else { continue }
            for n in (1..<number).reversed().prefix(50) {
                let candidate = item.arxiv + "v" + String(n)
                if !known.contains(candidate), !result.contains(candidate) { result.append(candidate) }
            }
        }
        return result
    }
    var editionLabel: String {
        if withdrawn == true { return "已撤回 · " + (revision ?? "仅题录") }
        switch edition {
        case "preprint": return "预印本"
        case "arxiv": return "预印本 · " + (revision ?? arxiv)
        case "accepted": return "录用稿"
        case "submitted": return "投稿版"
        case "repository": return "存档稿 · 版本待核对"
        case "published": return "出版记录"
        default: return isReferenceOnly ? "仅题录" : "来源记录"
        }
    }
    var origin: String {
        let host = URL(string: pdfs.first ?? url)?.host
        return host ?? source ?? "本地 PDF"
    }
    var versionDescription: String {
        [editionLabel, source ?? "", year, origin].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var subtitle: String {
        var items = [String(authors.prefix(2).joined(separator: "、")), venue, year]
        if let source, !source.isEmpty { items.append(source) }
        else if let host = URL(string: url)?.host { items.append(host) }
        return items.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Collect all negative evidence before accepting any version, regardless of provider order.
struct PaperVersionIndex {
    private var blockedIDs = Set<String>()
    private var disputedDOIs = Set<String>()
    private var withdrawnRevisions = [String: Set<String?>]()
    private var positions = [String: (row: Int, choice: Int)]()

    enum Positions { case none, all, verified }
    init(_ rows: [Paper], positions mode: Positions = .none) {
        for (i, row) in rows.enumerated() {
            for (j, candidate) in row.choices.enumerated() {
                if candidate.isReferenceOnly { blockedIDs.insert(candidate.id) }
                if !candidate.doi.isEmpty && (candidate.publicationType == "preprint" ||
                    (candidate.edition == "published" && candidate.withdrawn == true)) {
                    disputedDOIs.insert(candidate.doi.lowercased())
                }
                if candidate.withdrawn == true {
                    withdrawnRevisions[candidate.arxiv, default: []].insert(candidate.revision)
                }
                if mode == .all || (mode == .verified && candidate.hasPreviewEvidence) {
                    let id = candidate.id
                    if positions[id] == nil { positions[id] = (i, j) }
                }
            }
        }
    }

    func position(of id: String) -> (row: Int, choice: Int)? { positions[id] }

    func invalidates(_ paper: Paper) -> Bool {
        if !blockedIDs.isEmpty && blockedIDs.contains(paper.id) { return true }
        if paper.edition == "published", !paper.doi.isEmpty {
            return disputedDOIs.contains(paper.doi.lowercased())
        }
        guard paper.edition == "arxiv", let revisions = withdrawnRevisions[paper.arxiv] else { return false }
        return paper.revision == paper.arxiv || revisions.contains(paper.revision)
    }
}

extension Paper {
    var hasPreviewEvidence: Bool {
        guard !isReferenceOnly else { return false }
        if edition == "arxiv" { return revision?.range(of: #"v\d+$"#, options: .regularExpression) != nil }
        return edition == "published" && !doi.isEmpty && publicationType != "preprint" &&
            (!(publicationType ?? "").isEmpty || !(venueSource ?? "").isEmpty)
    }

    func samePublication(_ other: Paper) -> Bool {
        edition == "published" && other.edition == edition && !doi.isEmpty &&
            doi.lowercased() == other.doi.lowercased() && matches(other) &&
            !other.isReferenceOnly && !isReferenceOnly
    }

    var normalizedArxiv: String {
        arxiv.isEmpty ? "" : arxiv.lowercased().replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression)
    }

    static func normalized(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    func matches(_ other: Paper) -> Bool {
        if let revision, let otherRevision = other.revision, revision != otherRevision { return false }
        if let edition, let otherEdition = other.edition, edition != otherEdition { return false }
        let firstDOI = doi.lowercased()
        let secondDOI = other.doi.lowercased()
        let firstArxiv = normalizedArxiv
        let secondArxiv = other.normalizedArxiv
        let sharedDOI = !firstDOI.isEmpty && !secondDOI.isEmpty
        let sharedArxiv = !firstArxiv.isEmpty && !secondArxiv.isEmpty
        if sharedDOI && firstDOI != secondDOI { return false }
        if sharedArxiv && firstArxiv != secondArxiv { return false }
        if sharedDOI || sharedArxiv { return true }
        let normalized = Self.normalized
        guard normalized(title) == normalized(other.title) else { return false }
        if !year.isEmpty, !other.year.isEmpty, year != other.year { return false }
        if let a = authors.first, let b = other.authors.first { return normalized(a) == normalized(b) }
        return (!url.isEmpty && url == other.url) || id == other.id
    }
}

enum InstitutionProvider: String, CaseIterable, Identifiable {
    case cnki, ieee, acm

    var id: Self { self }
    var name: String {
        switch self {
        case .cnki: "中国知网"
        case .ieee: "IEEE Xplore"
        case .acm: "ACM Digital Library"
        }
    }
    var defaultEntry: String {
        switch self {
        case .cnki: "https://fsso.cnki.net/"
        case .ieee: "https://ieeexplore.ieee.org/"
        case .acm: "https://dl.acm.org/"
        }
    }
    var settingsKey: String { rawValue + "Entry" }
}

extension Paper {
    var institution: InstitutionProvider? {
        if ["preprint", "arxiv", "accepted", "submitted", "repository"].contains(edition ?? "") { return nil }
        let host = URL(string: url)?.host?.lowercased() ?? ""
        if source == "中国知网" || doi.lowercased().contains("/j.cnki.") || host == "cnki.net" || host.hasSuffix(".cnki.net") {
            return .cnki
        }
        if doi.hasPrefix("10.1109/") || host == "ieeexplore.ieee.org" { return .ieee }
        if doi.hasPrefix("10.1145/") || host == "dl.acm.org" { return .acm }
        return nil
    }

    var hasDirectLocator: Bool { !doi.isEmpty || !url.isEmpty || !pdfs.isEmpty }
}

enum PaperSearchSource: String, CaseIterable, Identifiable {
    case auto, openalex, crossref, dblp, openreview, arxiv, cnki

    var id: Self { self }
    var label: String {
        switch self {
        case .auto: "自动"
        case .openalex: "OpenAlex"
        case .crossref: "Crossref"
        case .dblp: "DBLP"
        case .openreview: "OpenReview · 仅题录"
        case .arxiv: "arXiv"
        case .cnki: "中国知网"
        }
    }
}

/// OpenReview is a research reference only. Old merged records remain viewable.
enum SourcePolicy {
    static let reviewNotice = "OpenReview 仅供查看题录，不下载或入库。请从其他来源重新检索。"

    static func isOpenReview(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        return host == "openreview.net" || host.hasSuffix(".openreview.net")
    }
}

extension Paper {
    var restriction: String {
        withdrawn == true ? "所选预印本已撤回，不能下载或入库。请核对独立出版记录。" : SourcePolicy.reviewNotice
    }
    var isReferenceOnly: Bool {
        withdrawn == true || SourcePolicy.isOpenReview(URL(string: url)) ||
        [source, venueSource].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains("OpenReview") }
    }
}
