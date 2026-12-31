import Foundation

/// Wire version 1 accepts the unversioned v1.17 fixtures. Unknown explicit versions fail closed.
enum WorkerProtocol {
    static let version = 1
    enum Failure: Error { case incompatible, malformed }
}

struct WorkerMessage: Decodable {
    enum Kind: String, Decodable {
        case started, status, filed, diagnostic, complete, error, cancelled, collections, papers
        case preview = "paper_preview"
        case connection = "zotero_connection"
        case environment = "pdf2zh_environment"
        case update = "pdf2zh_update_available"
        case confirm = "confirm_pdf"
        case translation = "translation_checkpoint"
        case original = "original_saved"
        case source = "pdf_source"
        case directIssue = "ieee_direct_issue"
        case finished = "batch_complete"
        case paused = "batch_paused"
    }

    let event: Kind
    let protocolVersion: Int?
    let jobID: UUID?
    let ack: String?
    let phase, message, reason, outcome: String?
    let key, tag, url, detail, label, path: String?
    let progress, count: Int?
    let serverID, access, warning, currentVersion, latestVersion: String?
    let token, title, doi: String?
    let existingItem: String?
    let hasPreview, allowNew, needsReview: Bool?
    let ready, requireExistingItem: Bool?
    let checkpoint: TranslationCheckpoint?

    private struct CheckpointEnvelope: Decodable {
        enum Keys: CodingKey { case checkpoint }
        let value: TranslationCheckpoint?
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            value = try container.decode(TranslationCheckpoint?.self, forKey: .checkpoint)
        }
        func validate() throws {
            if let value {
                guard (1...65535).contains(value.port), ["mono", "dual", "both"].contains(value.mode),
                      ["accepted", "submitting", "fetching", "failed"].contains(value.state),
                      !value.stem.isEmpty, !value.digest.isEmpty else { throw WorkerProtocol.Failure.malformed }
            }
        }
    }

    private struct List<Row: Decodable>: Decodable { let rows: [Row] }

    static func rows<Row: Decodable>(_ type: Row.Type, from data: Data) throws -> [Row] {
        try JSONDecoder().decode(List<Row>.self, from: data).rows
    }

    static func decode(_ data: Data) throws -> WorkerMessage {
        let value = try JSONDecoder().decode(WorkerMessage.self, from: data)
        if let version = value.protocolVersion, version != WorkerProtocol.version {
            throw WorkerProtocol.Failure.incompatible
        }
        if let ack = value.ack, UUID(uuidString: ack) == nil || value.jobID == nil {
            throw WorkerProtocol.Failure.malformed
        }
        switch value.event {
        case .filed:
            guard let key = value.key, key.range(of: #"^[A-Z0-9]{8}$"#, options: .regularExpression) != nil
            else { throw WorkerProtocol.Failure.malformed }
        case .complete:
            guard ["done", "failed", "missing"].contains(value.outcome ?? "") else {
                throw WorkerProtocol.Failure.malformed
            }
        case .confirm:
            guard let token = value.token, UUID(uuidString: token) != nil, value.title?.isEmpty == false
            else { throw WorkerProtocol.Failure.malformed }
        case .translation:
            // Missing is a protocol error. Explicit null releases a completed checkpoint.
            try JSONDecoder().decode(CheckpointEnvelope.self, from: data).validate()
        case .error:
            guard value.message?.isEmpty == false else { throw WorkerProtocol.Failure.malformed }
        default: break
        }
        return value
    }
}
