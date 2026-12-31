import Foundation

enum WorkerAction: String {
    case collections, lookup, batch
    case checkZotero = "check_zotero"
    case checkPDF2zh = "check_pdf2zh"
    case importPaper = "import"
}

extension QueueJob {
    func workerPayload() throws -> [String: Any] {
        var payload: [String: Any] = ["jobID": id.uuidString, "paper": try JSONSerialization.jsonObject(with: JSONEncoder().encode(paper)),
         "collection": collection, "serverID": serverID, "mode": mode, "localPDF": localPDF,
         "originalSaved": originalSaved, "zoteroKey": zoteroKey, "localLabel": localLabel ?? ""]
        guard requiresLocalPDF != true, awaitingVerification != true else { throw WorkerProtocol.Failure.malformed }
        if automaticSource == true && paper.samePublication(paper) {
            let alternatives = (sourceOptions ?? []).filter { paper.id != $0.id && paper.samePublication($0) }
            payload["publicationAlternatives"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(alternatives))
        }
        if requireExistingItem == true { payload["requireExistingItem"] = true }
        if needsTranslationReview == true { payload["needsTranslationReview"] = true }
        if restartTranslation == true { payload["restartTranslation"] = true }
        if let translation {
            payload["translation"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(translation))
        }
        return payload
    }
}

/// Captures an immutable copy of the batch settings before leaving the main actor.
struct BatchRequest {
    let parameters: [String: Any]
    let jobs: [QueueJob]

    func encode() throws -> Data {
        var payload = parameters
        payload["jobs"] = try jobs.map { try $0.workerPayload() }
        let key = OpenAlexCredentials.openAlexKey()
        if !key.isEmpty { payload["openalexKey"] = key }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}
