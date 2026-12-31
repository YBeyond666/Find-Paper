import Foundation

enum CNKISearchPage {
    static let script = #"""
        (() => {
          const text = node => (node?.innerText || node?.textContent || '').trim();
          const meta = name => document.querySelector('meta[name="' + name + '"]')?.content ?? '';
          const body = (document.body?.innerText ?? '').slice(0, 4000);
          const rows = [...document.querySelectorAll(
            '#gridTable tr, table.result-table-list tbody tr, table.GridTableContent tbody tr, .result-list li, .article-list li'
          )].slice(0, 50).flatMap(row => {
            const link = row.querySelector('td.name a[href], a.fz14[href], .title a[href], a.title[href]') ??
              row.querySelector('td:nth-child(2) a[href*="detail"]');
            if (!link || !text(link) || row.getClientRects().length === 0) return [];
            const author = row.querySelector('td.author, .author');
            const names = [...(author?.querySelectorAll('a') ?? [])].map(text).filter(Boolean);
            return [{ title: text(link), url: link.href,
              authors: names.length ? names : text(author).split(/[;,；，、]/).map(s => s.trim()).filter(Boolean),
              venue: text(row.querySelector('td.source, .source')),
              date: text(row.querySelector('td.date, .date, .year')), doi: '' }];
          });
          const title = meta('citation_title') || meta('DC.Title') ||
            text(document.querySelector('.brief .wx-tit h1, .wx-tit h1, h1'));
          return {
            rows,
            article: { title, url: location.href,
              authors: [...document.querySelectorAll('meta[name="citation_author"]')].map(a => a.content)
                .concat(document.querySelector('meta[name="citation_author"]') ? [] :
                  [...document.querySelectorAll('.author h3 a, .wx-tit .author a')].map(text)),
              venue: meta('citation_journal_title') || meta('citation_conference_title'),
              date: meta('citation_publication_date') || meta('citation_date') || meta('DC.Date'),
              doi: meta('citation_doi') || meta('DC.Identifier') },
            empty: /未检索到相关|未查询到相关|未找到相关|没有找到相关|没有检索到|暂无检索结果|检索结果为\s*0|共找到\s*0\s*条/.test(body),
            challenge: /人机验证|请完成验证|请输入验证码|security verification|verify you are human/i.test(
                document.title + ' ' + body.slice(0, 1000)),
            login: Boolean(document.querySelector('input[type="password"]')) &&
                /机构登录|用户登录|请先登录|sign in/i.test(document.title + ' ' + body)
          };
        })()
        """#

    static func papers(from snapshot: [String: Any], page: URL) -> [Paper] {
        guard InstitutionAccessRequest.isCNKIHost(page) else { return [] }
        let rows: [[String: Any]]
        if InstitutionAccessRequest.isCNKIArticle(page), let article = snapshot["article"] as? [String: Any] {
            rows = [article]
        } else {
            rows = snapshot["rows"] as? [[String: Any]] ?? []
        }
        var seen: Set<String> = []
        var papers: [Paper] = []
        for row in rows {
            let title = (row["title"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !title.isEmpty, title.count < 400,
                  let url = (row["url"] as? String).flatMap({ URL(string: $0, relativeTo: page)?.absoluteURL }),
                  InstitutionAccessRequest.isCNKIArticle(url), seen.insert(url.absoluteString).inserted else { continue }
            let date = row["date"] as? String ?? ""
            let year = date.range(of: #"(?:19|20)\d{2}"#, options: .regularExpression).map { String(date[$0]) } ?? ""
            let identifier = (row["doi"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"^(https?://(dx\.)?doi\.org/|doi:\s*)"#,
                                      with: "", options: [.regularExpression, .caseInsensitive])
            let doi = identifier.range(of: #"^10\.\d{4,9}/[^\s?#]+$"#, options: .regularExpression) == nil ? "" : identifier
            papers.append(Paper(title: title, authors: row["authors"] as? [String] ?? [],
                                venue: (row["venue"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                                year: year, doi: doi, arxiv: "", url: url.absoluteString, pdfs: [], source: "中国知网"))
            if papers.count == 20 { break }
        }
        return papers
    }
}
