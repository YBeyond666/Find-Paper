import Foundation

enum PDF2zhDirectory {
    static func resolve(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = (trimmed as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return nil }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        if containsServer(directory) { return directory }
        let child = directory.appendingPathComponent("server", isDirectory: true)
        return containsServer(child) ? child : directory
    }

    static func detect(in home: URL) -> URL? {
        let candidates = [
            "zotero-pdf2zh", "Documents/zotero-pdf2zh", "Desktop/zotero-pdf2zh",
            "Library/Application Support/zotero-pdf2zh",
        ]
        return candidates.lazy
            .compactMap { resolve(home.appendingPathComponent($0, isDirectory: true).path) }
            .first(where: containsServer)
    }

    private static func containsServer(_ directory: URL) -> Bool {
        let script = directory.appendingPathComponent("server.py")
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: script.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
