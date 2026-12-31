import Foundation
import PDFKit

private struct InstitutionPDFError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum InstitutionPDF {
    static let limit: Int64 = 100 * 1024 * 1024

    static func validate(_ url: URL, title: String, doi: String) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size <= UInt64(limit) else { throw InstitutionPDFError("PDF 超过 100 MB。") }
        try file.seek(toOffset: 0)
        let header = try file.read(upToCount: 5)
        try file.seek(toOffset: size > 4096 ? size - 4096 : 0)
        let tail = try file.readToEnd()
        guard header == Data("%PDF-".utf8), tail?.range(of: Data("%%EOF".utf8)) != nil,
              let document = PDFDocument(url: url), document.pageCount > 0 else {
            throw InstitutionPDFError("站点返回的文件不是完整 PDF。请检查是否下载了登录页或 CAJ 文件。")
        }
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
        }
        let first = document.page(at: 0)?.string ?? ""
        let front = String(first.prefix(1300)).components(separatedBy: "\nReferences").first ?? ""
        let identifiers = front.matches(of: #/(?i)\b10\.\d{4,9}\/[-\w.():;+\/]+/#)
            .map { String($0.output).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:")) }
        if !doi.isEmpty, !identifiers.isEmpty { return identifiers.contains(doi.lowercased()) }
        let expected = normalized(title)
        guard expected.count >= 18 else { return false }
        let lines = front.split(whereSeparator: \.isNewline).prefix(18).map { normalized(String($0)) }
        for start in lines.indices {
            var heading = ""
            for line in lines[start...].prefix(6) {
                heading += line
                if heading == expected { return true }
            }
        }
        return false
    }
}
