import Foundation

/// A small local store with no rotating backup of short-lived excerpts.
public final class VoiceProfileStore: @unchecked Sendable {
    private let url: URL?
    private let lock = NSLock()
    private var library = VoiceProfileLibrary()
    public let readFailed: Bool

    public init(url: URL?) {
        self.url = url
        if let url, FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url), data.count <= 16 * 1_024 * 1_024,
               let decoded = try? JSONDecoder().decode(VoiceProfileLibrary.self, from: data) {
                library = decoded
                readFailed = false
            } else {
                readFailed = true
            }
        } else {
            readFailed = false
        }
    }

    public func load() -> VoiceProfileLibrary {
        lock.lock()
        defer { lock.unlock() }
        return library
    }

    @discardableResult
    public func save(_ updated: VoiceProfileLibrary) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !readFailed else { return false }
        if updated == library { return true }
        do {
            if let url {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(updated)
                guard data.count <= 16 * 1_024 * 1_024 else { return false }
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            library = updated
            return true
        } catch {
            return false
        }
    }
}
