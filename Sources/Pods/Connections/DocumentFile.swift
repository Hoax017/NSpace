import Foundation

// Private concern: one versioned JSON document on disk. A damaged file is moved aside and reported. A file that cannot be
// read, or that a newer NSpace wrote, stays where it is and blocks every save. A failed save leaves file and memory as they were.

struct DocumentFile<Body: Codable> {
    static var version: Int { 1 }

    let url: URL
    let format: String
    /// For messages: "saved connections"
    let label: LocalizedStringResource
    let empty: Body
    /// A document that decodes can still make no sense
    var isSound: (Body) -> Bool = { _ in true }
    private var body: Body?
    /// Set once when a damaged file was moved aside
    var problem: ConnectionError?

    init(url: URL, format: String, label: LocalizedStringResource, empty: Body, isSound: @escaping (Body) -> Bool = { _ in true }) {
        self.url = url
        self.format = format
        self.label = label
        self.empty = empty
        self.isSound = isSound
    }

    private struct Header: Codable {
        let format: String
        let version: Int
    }

    private struct Envelope: Codable {
        let format: String
        let version: Int
        let contents: Body
    }

    /// A failure is not remembered, so the next call tries again
    mutating func load() throws -> Body {
        if let body { return body }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            body = empty
            return empty
        } catch {
            throw ConnectionError(.unreadableFile, "The \(label) could not be read, so nothing will be saved over them: \(error.localizedDescription)")
        }
        let loaded: Body
        do {
            let header = try JSONDecoder().decode(Header.self, from: data)
            guard header.format == format, header.version >= 1 else { return try setAside() }
            guard header.version <= Self.version else {
                throw ConnectionError(.newerFile, "The \(label) were written by a newer version of NSpace. They were left as they are.")
            }
            loaded = try JSONDecoder().decode(Envelope.self, from: data).contents
        } catch let error as ConnectionError {
            throw error
        } catch {
            return try setAside()       // The decoding error could quote the file, so it is not passed on
        }
        guard isSound(loaded) else { return try setAside() }
        body = loaded
        return loaded
    }

    mutating func save(_ new: Body) throws {
        _ = try load()      // Never write over a file that was not read
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Envelope(format: format, version: Self.version, contents: new))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            throw ConnectionError(.saveFailed, "The \(label) could not be saved: \(error.localizedDescription)")
        }
        body = new
    }

    private mutating func setAside() throws -> Body {
        let kept = url.appendingPathExtension("corrupt-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: url, to: kept)
        } catch {
            throw ConnectionError(.unreadableFile, "The \(label) are damaged and the file could not be moved aside, so nothing will be saved over it: \(error.localizedDescription)")
        }
        problem = ConnectionError(.damagedFile, "The \(label) could not be read, because the file is damaged. It was kept at \(kept.path).")
        body = empty
        return empty
    }
}
