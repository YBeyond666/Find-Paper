import AppKit
import Foundation

enum FindPaperAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

struct ZoteroConnectionReport {
    enum State { case checking, ready, readOnly, denied, failed }
    let endpoint: String
    let state: State
    let message: String
}

struct PDF2zhEnvironmentReport {
    enum State { case checking, ready, warning, incomplete }
    let directory: String
    let state: State
    let message: String
}

struct PDFReview: Identifiable {
    let id: String
    let title: String
    let doi: String
    let file: URL
    var existingItem: String?
    var hasPreview = true
    var allowNew = false
}

struct PDF2zhUpdate {
    let current: String
    let latest: String
}
