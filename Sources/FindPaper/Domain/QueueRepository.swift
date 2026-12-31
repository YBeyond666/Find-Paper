import Foundation

/// Atomic batch saves are the persistence boundary for the queue acknowledgement protocol.
protocol QueueRepository: AnyObject, Sendable {
    func load() throws -> [QueueJob]
    func save(_ jobs: [QueueJob]) throws
    func insertNew(_ jobs: [QueueJob]) throws
    func remove(_ ids: Set<UUID>) throws
}
