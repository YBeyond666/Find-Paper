import Foundation

struct InstitutionAccessRequest: Identifiable {
    let id = UUID()
    let provider: InstitutionProvider
    let entry: URL
    let paperPage: URL?
    let title: String
    let doi: String
    let jobID: UUID?
    let acceptsDownload: Bool
    var ieeeTarget: IEEEInstitutionTarget?
    var searchesCNKI = false

    var articleURL: URL? {
        if let ieeeTarget { return ieeeTarget.url }
        if provider == .cnki, let paperPage, Self.isCNKIArticle(paperPage) { return paperPage }
        if provider == .acm {
            return Self.acmArticle(doi: doi.isEmpty ? paperPage.flatMap(Self.acmDOI) ?? "" : doi)
        }
        return nil
    }

    static func isCNKIHost(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host else { return false }
        return host == "cnki.net" || host.hasSuffix(".cnki.net")
    }

    static func isCNKIArticle(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return isCNKIHost(url) && (path.hasPrefix("/kcms/detail/") || path.hasPrefix("/kcms2/article/abstract"))
    }

    static func isACMHost(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "dl.acm.org" && url.user == nil && url.password == nil
    }

    static func acmDOI(_ url: URL) -> String? {
        guard isACMHost(url), let range = url.path.range(
            of: #"^/doi/(?:(?:abs|full|pdf|epdf)/)?(10\.1145/[^/]+)$"#, options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        return url.path[range].lowercased().components(separatedBy: "/").suffix(2).joined(separator: "/")
    }

    private static func acmArticle(doi: String) -> URL? {
        guard doi.range(of: #"^10\.1145/[A-Za-z0-9._;():-]+$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://dl.acm.org/doi/" + doi)
    }
}

struct IEEEInstitutionTarget {
    let article: URL
    let template: String
    let number: String
    let url: URL

    init?(template: String, article: URL?, number: String? = nil) {
        guard let article, let number = number ?? Self.articleNumber(article),
              article.scheme == "https", article.host == "ieeexplore.ieee.org",
              let url = template.isEmpty ? article : Self.resolve(template, target: article, number: number) else { return nil }
        self.article = article
        self.template = template
        self.number = number
        self.url = url
    }

    static func articleNumber(_ url: URL) -> String? {
        if let tail = url.path.split(separator: "/").last,
           url.path.range(of: #"/document/\d+/?$"#, options: .regularExpression) != nil {
            return String(tail)
        }
        guard url.path.lowercased().contains("/stamp") || url.path.lowercased().hasSuffix(".pdf") else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name.lowercased() == "arnumber" && $0.value?.allSatisfy(\.isNumber) == true }?.value
    }

    static func resolve(_ template: String, target: URL, number: String) -> URL? {
        let pattern = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, pattern.contains("{url}") || pattern.contains("{articleNumber}"),
              !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }),
              let encoded = target.absoluteString.addingPercentEncoding(
                withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
              ) else { return nil }
        let value = pattern.replacingOccurrences(of: "{url}", with: encoded)
            .replacingOccurrences(of: "{articleNumber}", with: number)
        guard !value.contains("{"), !value.contains("}"),
              let url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              let shell = URLComponents(string: pattern.replacingOccurrences(of: "{url}", with: "target")
                .replacingOccurrences(of: "{articleNumber}", with: "number")), shell.host == host else { return nil }
        return InstitutionPolicy.secure(url.url) ? url.url : nil
    }

    static func isValidTemplate(_ template: String) -> Bool {
        let example = URL(string: "https://ieeexplore.ieee.org/document/10825961")!
        return resolve(template, target: example, number: "10825961") != nil
    }

    func isPublisherPage(_ page: URL) -> Bool {
        guard let host = page.host, let gateway = url.host else { return false }
        return host == "ieeexplore.ieee.org" || host == gateway ||
            host == "ieeexplore-ieee-org." + gateway || host == "ieeexplore.ieee.org." + gateway
    }

    func pdfLink(_ link: URL, from page: URL) -> URL? {
        guard link.scheme == "https", link.user == nil, link.password == nil, isPublisherPage(link),
              Self.articleNumber(link).map({ $0 == number }) ?? true else { return nil }
        if link.host == page.host { return link }
        guard link.host == "ieeexplore.ieee.org", template.contains("{url}") else { return nil }
        return Self.resolve(template, target: link, number: number)
    }
}
