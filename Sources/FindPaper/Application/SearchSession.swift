import Foundation

/// Pure selection state. A change of selected identity invalidates a staged local PDF.
struct SearchSession {
    enum SearchStatus: Equatable {
        case idle, searching, results, cancelled
        case empty(warning: String)
        case failed(message: String)
    }

    var status: SearchStatus = .idle
    var rows: [Paper] = []
    private(set) var checked: Set<String> = []
    private(set) var selected: Paper?
    var title = ""
    var localPDF: URL?
    var localLabel: String?

    var referenceOnly: Bool { !rows.isEmpty && rows.allSatisfy(\.isReferenceOnly) }

    // Keep user choices across successive result snapshots, including records that fall out of the top 20.
    private var chosen: Set<String> = []
    func explicitlyChosen(_ id: String) -> Bool { chosen.contains(id) }
    mutating func receive(_ incoming: [Paper], warning: String, final: Bool = true) {
        let keep = rows.filter { checked.contains($0.id) || chosen.contains($0.id) }
        var refreshed = incoming
        var claimed = Set<Int>()
        var restored = [Paper]()

        // A checked row takes precedence over an unselected version-menu choice.
        let priority = keep.reversed().sorted { checked.contains($0.id) && !checked.contains($1.id) }
        let index = PaperVersionIndex(priority.isEmpty ? [] : incoming, positions: .all)
        for old in priority {
            // A later provider can invalidate an earlier unversioned repository link.
            if index.invalidates(old) {
                checked.remove(old.id)
                chosen.remove(old.id)
                if selected?.id == old.id { selected = nil; title = ""; localPDF = nil; localLabel = nil }
                continue
            }
            if let location = index.position(of: old.id) {
                let i = location.row
                // Multiple provisional rows can converge to one publication. Keep one selection.
                if !claimed.insert(i).inserted {
                    checked.remove(old.id)
                    chosen.remove(old.id)
                    continue
                }
                var selectedVersion = incoming[i].choices[location.choice]
                selectedVersion.versions = refreshed[i].versions
                selectedVersion.pinned = old.pinned == true || refreshed[i].versions != nil
                refreshed[i] = selectedVersion
            } else {
                restored.insert(old, at: 0)
            }
        }
        refreshed.insert(contentsOf: restored, at: 0)
        while refreshed.count > 20,
              let i = refreshed.lastIndex(where: { !checked.contains($0.id) && !chosen.contains($0.id) }) {
            refreshed.remove(at: i)
        }
        rows = refreshed
        let next = checked.count == 1 ? rows.first { checked.contains($0.id) } : nil
        if next?.id != selected?.id {
            title = next?.title ?? ""
            localPDF = nil
            localLabel = nil
        }
        selected = next
        status = final ? (rows.isEmpty ? .empty(warning: warning) : .results) : .searching
        if final, rows.count == 1, checked.isEmpty, keep.isEmpty, let only = rows.first { toggle(only) }
    }

    mutating func addRevision(_ version: Paper, to id: String) -> Bool {
        guard version.edition == "arxiv", !version.isReferenceOnly, let revision = version.revision,
              let index = rows.firstIndex(where: { $0.id == id }),
              rows[index].olderRevisions.contains(revision) else { return false }
        let current = rows[index]
        var variant = version
        variant.versions = nil
        rows[index].versions = current.choices + [variant]
        selectVersion(variant, of: current)
        return true
    }

    mutating func selectVersion(_ version: Paper, of current: Paper) {
        guard !current.isReferenceOnly, !version.isReferenceOnly,
              let index = rows.firstIndex(where: { $0.id == current.id }),
              var choice = rows[index].choices.first(where: { $0.id == version.id }) else { return }
        choice.versions = rows[index].versions
        choice.pinned = true
        chosen.remove(current.id)
        chosen.insert(choice.id)
        rows[index] = choice
        if checked.remove(current.id) != nil { checked.insert(choice.id) }
        if selected?.id == current.id {
            if version.id != current.id { localPDF = nil; localLabel = nil; title = choice.title }
            selected = choice
        }
    }

    mutating func toggle(_ paper: Paper) {
        guard !paper.isReferenceOnly, rows.contains(where: { $0.id == paper.id }) else { return }
        if checked.remove(paper.id) == nil { checked.insert(paper.id) }
        let next = checked.count == 1 ? rows.first { checked.contains($0.id) } : nil
        if selected?.id != next?.id {
            localPDF = nil
            localLabel = nil
        }
        selected = next
        title = next?.title ?? ""
    }

    mutating func useLocal(_ url: URL, query: String) {
        guard !referenceOnly else { return }
        if selected == nil {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = text.isEmpty || URL(string: text)?.scheme != nil ? url.deletingPathExtension().lastPathComponent : text
            self = SearchSession()
            receive([Paper(title: title, authors: [], venue: "", year: "", doi: "", arxiv: "", url: "", pdfs: [])], warning: "")
        }
        localPDF = url
        localLabel = nil
    }
}
