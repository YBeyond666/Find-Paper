import Foundation

enum RepairGroup: String, CaseIterable {
    case network = "网络重试"
    case institution = "机构认证"
    case missing = "补充全文"
    case environment = "翻译环境"
    case receipt = "翻译核对"
    case library = "入库核对"
    case manual = "手动处理"
}

extension QueueJob {
    var needsRepair: Bool { [.failed, .interrupted, .needsFullText].contains(state) }

    var translationUncertain: Bool {
        hasPriorTranslation || restartTranslation == true || phase == .attachTranslation || phase == .translate
    }

    /// Never carry one-shot consent through another failure. Preserve a receipt if one exists.
    mutating func protectRecovery() {
        guard needsRepair else { return }
        if phase == .file || phase == .attachOriginal || !zoteroKey.isEmpty || originalSaved || translationUncertain {
            requireExistingItem = true
        }
        if translationUncertain {
            needsTranslationReview = true
            restartTranslation = nil
        }
    }

    func repairGroup(server: String, collections: Set<String>) -> RepairGroup {
        if awaitingVerification == true || paper.isReferenceOnly { return .manual }
        if server.isEmpty || serverID != server || !collections.contains(collection) { return .library }
        if translationUncertain { return .receipt }
        if phase == .prepareTranslation { return .environment }
        if phase == .validateCollection || phase == .file || phase == .attachOriginal || originalSaved ||
            (requireExistingItem == true && zoteroKey.isEmpty) { return .library }
        if requiresLocalPDF == true || [.invalidPDF, .localFile].contains(reason) { return .missing }
        if reason == .authentication || (paper.institution != nil && (reason == .access || state == .needsFullText)) {
            return .institution
        }
        if state == .failed && reason == .network && (phase == .prepare || phase == .download)
            && localPDF.isEmpty && requireExistingItem != true && zoteroKey.isEmpty &&
            PaperOutput(rawValue: mode) != nil && !paper.title.isEmpty {
            return .network
        }
        if reason == .rateLimit { return .manual }
        if canSupplement && (state == .needsFullText || phase == .download) { return .missing }
        return .manual
    }

    mutating func prepareRetry(restart: Bool = false) {
        protectRecovery()
        if restart {
            translation = nil
            needsTranslationReview = nil
            restartTranslation = true
        }
        state = .waiting
        message = hasPriorTranslation ? "将核对已有译文和回执，未确认时不重新提交。" :
            (originalSaved ? "重试时将复用已入库的原文。" : "")
        progress = nil
        diagnostic = nil
        phase = nil
        reason = nil
    }
}
