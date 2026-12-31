import Foundation

enum QueueState: String, Codable {
    case waiting, running, done, failed, interrupted, needsFullText

    var label: String {
        switch self {
        case .waiting: "等待"
        case .running: "运行中"
        case .done: "完成"
        case .failed: "失败"
        case .interrupted: "已中断"
        case .needsFullText: "待补全文"
        }
    }
}

enum QueuePhase: String, Codable {
    case prepare, download, file, translate
    case validateCollection = "validate_collection"
    case prepareTranslation = "prepare_translation"
    case attachOriginal = "attach_original"
    case attachTranslation = "attach_translation"

    var label: String {
        switch self {
        case .prepare: "检查 Zotero"
        case .download: "获取全文"
        case .validateCollection: "核对分类"
        case .prepareTranslation: "准备翻译"
        case .file: "保存条目"
        case .attachOriginal: "挂载原文"
        case .translate: "翻译"
        case .attachTranslation: "挂载译文"
        }
    }
}

enum QueueReason: String, Codable {
    case access, authentication, unavailable, network
    case rateLimit = "rate_limit"
    case localFile = "local_file"
    case invalidPDF = "invalid_pdf"

    var label: String {
        switch self {
        case .access: "需浏览器访问"
        case .authentication: "需重新认证"
        case .unavailable: "暂无可用 PDF"
        case .network: "网络错误"
        case .rateLimit: "来源限流"
        case .localFile: "本地文件有误"
        case .invalidPDF: "PDF 校验失败"
        }
    }
}

enum PaperOutput: String, CaseIterable {
    case dual, mono, both, none

    var label: String {
        switch self {
        case .dual: "原文 + 中英双语"
        case .mono: "原文 + 中文单语"
        case .both: "原文 + 两种译文"
        case .none: "仅原文"
        }
    }
}

struct TranslationCheckpoint: Codable {
    let taskId: String
    let stem: String
    let outputDir: String
    let port: Int
    let digest: String
    let mode: String
    let state: String
    var profile: String?
}

struct QueueJob: Codable, Identifiable {
    var id = UUID()
    var paper: Paper
    var collection: String
    var collectionName: String
    var serverID: String
    var mode: String
    var localPDF = ""
    var state: QueueState = .waiting
    var message = ""
    var zoteroKey = ""
    var originalSaved = false
    var diagnostic: String?
    var translation: TranslationCheckpoint?
    var restartTranslation: Bool?
    var needsTranslationReview: Bool?
    var requireExistingItem: Bool?
    var requiresLocalPDF: Bool?

    mutating func markInterrupted() {
        state = .interrupted
        progress = nil
        message = "上次运行中断，可恢复任务。"
        if phase == .file || phase == .attachOriginal {
            requireExistingItem = true
            message = "上次写入结果未确认。恢复时只匹配已有条目。"
        }
        if translationUncertain {
            needsTranslationReview = true
            restartTranslation = nil
            message = "上次翻译状态未确认，恢复时只核对回执和已有译文。"
        }
    }

    var hasPriorTranslation: Bool { translation != nil || needsTranslationReview == true }
    var progress: Int?
    var phase: QueuePhase?
    var reason: QueueReason?
    var fullTextPage: String?
    var pdfSource: String?
    var pdfURL: String?
    var localLabel: String?
    var ieeeDirectIssue: String?
    var awaitingVerification: Bool?
    var sourceOptions: [Paper]?
    var automaticSource: Bool?

    var canSwitchSource: Bool {
        requiresLocalPDF != true && awaitingVerification != true && !originalSaved && !hasPriorTranslation && localPDF.isEmpty &&
        [.waiting, .needsFullText, .interrupted, .failed].contains(state)
    }

    mutating func setSource(_ choice: Paper, automatic: Bool) {
        paper = choice
        paper.versions = nil
        paper.pinned = true
        automaticSource = automatic
        message = automatic ? "已启用同出版版本自动换源。" : "已切换至 " + choice.origin + "，等待下载。"
        state = .waiting
        phase = nil
        reason = nil
        diagnostic = nil
        fullTextPage = nil
        progress = nil
        pdfURL = nil
        pdfSource = nil
        ieeeDirectIssue = nil
    }

    var canSupplement: Bool {
        awaitingVerification != true && !paper.isReferenceOnly && (state == .needsFullText || state == .failed || state == .interrupted) && !originalSaved
    }

    var canTryCampusDirect: Bool {
        requiresLocalPDF != true && awaitingVerification != true && !paper.isReferenceOnly && (state == .waiting || canSupplement) && !originalSaved && localPDF.isEmpty
            && (paper.institution == .cnki || paper.institution == .ieee) && paper.hasDirectLocator
    }

    var modeLabel: String {
        (PaperOutput(rawValue: mode) ?? .dual).label
    }

}
