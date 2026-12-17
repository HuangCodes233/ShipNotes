import Foundation

@MainActor
protocol WorkspaceDraftStoring {
    func load() throws -> [WorkspaceDraft]
    /// Synchronous. Must not return before every save enqueued earlier has
    /// been applied, so a flush is never overtaken by an older write.
    func save(_ drafts: [WorkspaceDraft]) throws
    /// Saves off the main actor when the store supports it. Writes run in
    /// call order; `completion` runs on an arbitrary thread. Returns false
    /// (without calling `completion`) when the caller must use `save`.
    func enqueueSave(_ drafts: [WorkspaceDraft], completion: @escaping @Sendable (Error?) -> Void) -> Bool
}

extension WorkspaceDraftStoring {
    func enqueueSave(_ drafts: [WorkspaceDraft], completion: @escaping @Sendable (Error?) -> Void) -> Bool {
        false
    }
}

@MainActor
final class InMemoryWorkspaceDraftStore: WorkspaceDraftStoring {
    var drafts: [WorkspaceDraft] = []

    func load() throws -> [WorkspaceDraft] { drafts }
    func save(_ drafts: [WorkspaceDraft]) throws { self.drafts = drafts }
}

@MainActor
struct FileWorkspaceDraftStore: WorkspaceDraftStoring {
    let fileURL: URL

    /// Explicit directories keep tests and previews away from user documents.
    /// Packaged apps use their own bundle domain, including private builds.
    init(directory: URL? = nil, applicationIdentifier: String? = nil) {
        if let directory {
            fileURL = directory.appendingPathComponent("workspace-drafts-v1.json")
        } else {
            let identifier = applicationIdentifier ?? Bundle.main.bundleIdentifier ?? "org.shipnotes.app"
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            fileURL = support.appendingPathComponent(identifier, isDirectory: true)
                .appendingPathComponent("WorkspaceDrafts", isDirectory: true)
                .appendingPathComponent("workspace-drafts-v1.json")
        }
    }

    /// One serial queue for every file store: writes (background or
    /// synchronous) are applied strictly in the order they were issued, even
    /// if two store values point at the same file.
    private nonisolated static let ioQueue = DispatchQueue(
        label: "org.shipnotes.workspace-drafts.io", qos: .utility)

    func load() throws -> [WorkspaceDraft] {
        let fileURL = self.fileURL
        // Queued behind pending writes, so a load sees every earlier save.
        return try Self.ioQueue.sync {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let document = try decoder.decode(WorkspaceDraftDocument.self, from: Data(contentsOf: fileURL))
            guard document.schemaVersion == 1 else { throw WorkspaceDraftStoreError.unsupportedSchema }
            return document.drafts
        }
    }

    /// Waits for in-flight background writes, then writes on the caller's
    /// thread's behalf. Used for termination flushes.
    func save(_ drafts: [WorkspaceDraft]) throws {
        let fileURL = self.fileURL
        try Self.ioQueue.sync { try Self.write(drafts, to: fileURL) }
    }

    func enqueueSave(_ drafts: [WorkspaceDraft], completion: @escaping @Sendable (Error?) -> Void) -> Bool {
        let fileURL = self.fileURL
        Self.ioQueue.async {
            do {
                try Self.write(drafts, to: fileURL)
                completion(nil)
            } catch {
                completion(error)
            }
        }
        return true
    }

    private nonisolated static func write(_ drafts: [WorkspaceDraft], to fileURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(WorkspaceDraftDocument(drafts: drafts))
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A failed write leaves the previous complete document in place.
        try data.write(to: fileURL, options: .atomic)
    }
}

enum WorkspaceDraftStoreError: LocalizedError {
    case unsupportedSchema

    var errorDescription: String? {
        L("This workspace draft file was created by a newer version of ShipNotes.")
    }
}
