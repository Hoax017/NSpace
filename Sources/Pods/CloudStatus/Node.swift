import Foundation

/// Construction factory + entry point (Axiom 2: no global state). The system's calls can wait for another process, so they run on
/// queues of their own and never hold a thread of Swift concurrency.
public final class CloudStatus: CloudStatusReporting {
    private let system: any CloudSystem
    private let reading = DispatchQueue(label: "com.nspace.cloudstatus.read", qos: .utility)
    /// Apart from reading: the search of a large folder must not hold back the badges
    private let changing = DispatchQueue(label: "com.nspace.cloudstatus.change", qos: .userInitiated)

    public init(system: any CloudSystem = MacCloud()) { self.system = system }

    public func facts(of urls: [URL]) async -> [URL: CloudFacts] {
        let found = try? await run(on: reading) { [system] flag in
            var found: [URL: CloudFacts] = [:]
            for url in urls {
                try flag.check()
                // Decoration only: an item that cannot be read has no badge
                if let facts = try? system.facts(of: url) { found[url] = facts }
            }
            return found
        }
        return found ?? [:]
    }

    public func download(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void) async throws -> [CloudOutcome] {
        try await forEach(urls, progress) { [system] url, _ in
            guard let facts = try system.facts(of: url) else { throw refused(.notInCloud) }
            if let refusal = facts.downloadRefusal { throw refused(refusal) }
            try system.startDownload(of: url)
        }
    }

    public func removeDownload(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void) async throws -> [CloudOutcome] {
        try await forEach(urls, progress) { [system] url, flag in
            guard let facts = try system.facts(of: url) else { throw refused(.notInCloud) }
            if let refusal = facts.removalRefusal { throw refused(refusal) }
            if facts.isFolder { try checkEverythingIsUploaded(in: url, system, flag) }
            // The only call that frees anything. When macOS refuses, the item stays, and the error says so.
            try system.evict(url)
        }
    }

    public func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch {
        system.watch(url, changed: changed)
    }

    private func forEach(_ urls: [URL], _ progress: @escaping @Sendable (Int) -> Void,
                         _ body: @escaping @Sendable (URL, CancelFlag) throws -> Void) async throws -> [CloudOutcome] {
        try await run(on: changing) { flag in
            var outcomes: [CloudOutcome] = []
            for (index, url) in urls.enumerated() {
                try flag.check()
                do {
                    try body(url, flag)
                    outcomes.append(CloudOutcome(url: url, error: nil))
                } catch let error as CancellationError {
                    throw error
                } catch let error as CloudError {
                    outcomes.append(CloudOutcome(url: url, error: error))
                } catch {
                    outcomes.append(CloudOutcome(url: url, error: CloudError(.external, "\(error.localizedDescription)")))
                }
                progress(index + 1)
            }
            return outcomes
        }
    }

    private func run<T: Sendable>(on queue: DispatchQueue, _ body: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                queue.async { done.resume(with: Result { try flag.check(); return try body(flag) }) }
            }
        } onCancel: {
            flag.set()
        }
    }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.withLock { isSet = true } }
    func check() throws { if lock.withLock({ isSet }) { throw CancellationError() } }
}

private func refused(_ refusal: CloudRefusal) -> CloudError { CloudError(.external, refusal.resource, refusal: refusal) }

/// Finder's own files, which no cloud syncs and Finder writes again
private let finderFiles: Set<String> = [".DS_Store", ".localized"]

/// Throws for the first item that exists only on this Mac. macOS refuses such a folder too; this is the check that NSpace answers for.
private func checkEverythingIsUploaded(in folder: URL, _ system: any CloudSystem, _ flag: CancelFlag) throws {
    var waiting = [folder]
    while let next = waiting.popLast() {
        for url in try system.contents(of: next) where !finderFiles.contains(url.lastPathComponent) {
            try flag.check()
            let name = url.lastPathComponent
            guard let facts = try system.facts(of: url) else {
                throw CloudError(.external, "\(name) in this folder is only on this Mac, so nothing was removed.", refusal: .notUploaded)
            }
            switch facts.removalRefusal {
            // Without a local copy there is nothing to lose, and in a folder nothing to look at
            case .noLocalCopy?: continue
            case nil: if facts.isFolder { waiting.append(url) }
            case .conflict?:
                throw CloudError(.external, "\(name) in this folder has versions in conflict, so nothing was removed.", refusal: .conflict)
            case .alreadyDownloading?:
                throw CloudError(.external, "\(name) in this folder is being downloaded, so nothing was removed.", refusal: .alreadyDownloading)
            case .notUploaded?, .notInCloud?, .alreadyDownloaded?:
                throw CloudError(.external, "\(name) in this folder is not uploaded yet, so nothing was removed.", refusal: .notUploaded)
            }
        }
    }
}
