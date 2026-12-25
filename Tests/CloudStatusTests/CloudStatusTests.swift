import CloudStatus
import Foundation
import NSpaceCloudOnly
import NSpaceTestSupport
import Testing

/// A cloud in memory. No test touches a real cloud folder.
private final class FakeCloud: CloudSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: CloudFacts] = [:]
    private var asked: [String] = []
    /// What macOS answers instead of doing it
    var refusal: (any Error)?
    /// Called before each reading of facts
    var onRead: (@Sendable () -> Void)?

    subscript(path: String) -> CloudFacts? {
        get { lock.withLock { items[path] } }
        set { lock.withLock { items[path] = newValue } }
    }
    /// What was asked of macOS that changes something
    var changes: [String] { lock.withLock { asked } }

    func facts(of url: URL) throws -> CloudFacts? {
        onRead?()
        if url.lastPathComponent == "unreadable" { throw CocoaError(.fileReadNoPermission) }
        return self[url.path]
    }

    func contents(of folder: URL) throws -> [URL] {
        guard self[folder.path]?.copy != CloudFacts.Copy.none else { throw POSIXError(.EDEADLK) }
        return lock.withLock { items.keys.filter { ($0 as NSString).deletingLastPathComponent == folder.path }.sorted().map { URL(fileURLWithPath: $0) } }
            + (folder.lastPathComponent == "withExtras" ? [folder.appendingPathComponent(".DS_Store")] : [])
            + (folder.lastPathComponent == "withStranger" ? [folder.appendingPathComponent("excluded.txt")] : [])
    }

    func startDownload(of url: URL) throws { try change("download", url) }
    func evict(_ url: URL) throws { try change("evict", url) }

    private func change(_ what: String, _ url: URL) throws {
        lock.withLock { asked.append("\(what) \(url.path)") }
        if let refusal { throw refusal }
    }

    func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch { fatalError("not used") }
}

private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
private let folder = CloudFacts(isFolder: true, copy: .current)

@Suite struct CloudFactsTests {
    @Test func theStateSaysWhereTheContentsAre() {
        #expect(CloudFacts(copy: .none).state == .inCloud)
        #expect(CloudFacts(copy: .current).state == .downloaded)
        #expect(CloudFacts(copy: .outdated).state == .downloaded)
        #expect(CloudFacts(copy: .none, isDownloading: true).state == .downloading)
        #expect(CloudFacts(copy: .current, isUploading: true, isUploaded: false).state == .uploading)
        #expect(CloudFacts(copy: .current, isUploaded: false).state == .waitingToUpload)
        #expect(CloudFacts(copy: .none, downloadProblem: "offline").state == .failed("offline"))
        #expect(CloudFacts(copy: .current, isUploaded: false, uploadProblem: "quota").state == .failed("quota"))
        // Trying again: the last failure is over
        #expect(CloudFacts(copy: .none, isDownloading: true, downloadProblem: "offline").state == .downloading)
    }

    @Test func aCopyThatMayBeTheOnlyOneStays() {
        #expect(CloudFacts(copy: .current).removalRefusal == nil)
        #expect(CloudFacts(copy: .current, isUploaded: false).removalRefusal == .notUploaded)
        #expect(CloudFacts(copy: .current, isUploaded: nil).removalRefusal == .notUploaded, "no answer is no yes")
        #expect(CloudFacts(copy: .current, isUploading: true).removalRefusal == .notUploaded)
        #expect(CloudFacts(copy: .current, uploadProblem: "quota").removalRefusal == .notUploaded)
        #expect(CloudFacts(copy: .current, hasConflicts: true).removalRefusal == .conflict)
        #expect(CloudFacts(copy: .none).removalRefusal == .noLocalCopy)
    }

    @Test func aDownloadIsRefusedOnlyWhenThereIsNothingToFetch() {
        #expect(CloudFacts(copy: .none).downloadRefusal == nil)
        #expect(CloudFacts(copy: .none, downloadProblem: "offline").downloadRefusal == nil, "it can be tried again")
        #expect(CloudFacts(copy: .outdated).downloadRefusal == nil)
        #expect(CloudFacts(copy: .current).downloadRefusal == .alreadyDownloaded)
        #expect(CloudFacts(copy: .none, isDownloading: true).downloadRefusal == .alreadyDownloading)
        #expect(folder.downloadRefusal == nil, "items inside can still be only in the cloud")
    }
}

@Suite struct CloudCommandTests {
    @Test func factsLeaveOutWhatIsInNoCloudOrCannotBeRead() async {
        let cloud = FakeCloud()
        cloud["/c/a"] = CloudFacts(copy: .none)
        let found = await CloudStatus(system: cloud).facts(of: [url("/c/a"), url("/c/plain"), url("/c/unreadable")])
        #expect(found == [url("/c/a"): CloudFacts(copy: .none)])
        #expect(cloud.changes.isEmpty, "looking asks for nothing")
    }

    @Test func eachItemOfADownloadHasItsOwnOutcome() async throws {
        let cloud = FakeCloud()
        cloud["/c/a"] = CloudFacts(copy: .none)
        cloud["/c/b"] = CloudFacts(copy: .current)
        let outcomes = try await CloudStatus(system: cloud).download([url("/c/a"), url("/c/b"), url("/c/plain"), url("/c/unreadable")]) { _ in }
        #expect(outcomes.map(\.error?.refusal) == [nil, .alreadyDownloaded, .notInCloud, nil])
        #expect(outcomes.map { $0.error == nil } == [true, false, false, false])
        #expect(cloud.changes == ["download /c/a"])
    }

    @Test(arguments: [CloudFacts(copy: .current, isUploaded: false), CloudFacts(copy: .current, isUploaded: nil),
                      CloudFacts(copy: .current, isUploading: true), CloudFacts(copy: .current, hasConflicts: true)])
    func removingNeverReachesMacOSForAnItemNotUploaded(_ facts: CloudFacts) async throws {
        let cloud = FakeCloud()
        cloud["/c/a"] = facts
        let outcomes = try await CloudStatus(system: cloud).removeDownload([url("/c/a")]) { _ in }
        #expect(outcomes.first?.error?.refusal == facts.removalRefusal)
        #expect(outcomes.first?.error != nil)
        #expect(cloud.changes.isEmpty)
    }

    @Test func aRefusalOfMacOSIsReportedAndNothingElseIsTried() async throws {
        let cloud = FakeCloud()
        cloud["/c/a"] = CloudFacts(copy: .current)
        cloud.refusal = CocoaError(.featureUnsupported)
        let outcomes = try await CloudStatus(system: cloud).removeDownload([url("/c/a")]) { _ in }
        #expect(outcomes.first?.error?.localizedDescription == CocoaError(.featureUnsupported).localizedDescription)
        #expect(outcomes.first?.error?.refusal == nil)
        #expect(cloud.changes == ["evict /c/a"])
    }

    @Test func aFolderIsFreedOnlyWhenEverythingInItIsUploaded() async throws {
        let cloud = FakeCloud()
        cloud["/c/f"] = folder
        cloud["/c/f/sent"] = CloudFacts(copy: .current)
        cloud["/c/f/away"] = CloudFacts(isFolder: true, copy: .none)
        cloud["/c/f/sub"] = folder
        cloud["/c/f/sub/new.txt"] = CloudFacts(copy: .current, isUploaded: false)
        let status = CloudStatus(system: cloud)
        let refused = try await status.removeDownload([url("/c/f")]) { _ in }
        #expect(refused.first?.error?.refusal == .notUploaded)
        #expect(refused.first?.error?.technicalDescription.contains("new.txt") == true)
        #expect(cloud.changes.isEmpty)

        cloud["/c/f/sub/new.txt"] = CloudFacts(copy: .current)
        #expect(try await status.removeDownload([url("/c/f")]) { _ in }.first?.error == nil)
        #expect(cloud.changes == ["evict /c/f"], "macOS frees the folder in one go")
    }

    @Test func aFileNoCloudKnowsHoldsItsFolderBackButFindersOwnFilesDoNot() async throws {
        let cloud = FakeCloud()
        cloud["/c/withExtras"] = folder
        cloud["/c/withStranger"] = folder
        let outcomes = try await CloudStatus(system: cloud).removeDownload([url("/c/withExtras"), url("/c/withStranger")]) { _ in }
        #expect(outcomes.map(\.error?.refusal) == [nil, .notUploaded])
        #expect(cloud.changes == ["evict /c/withExtras"])
    }

    @Test func cancellingStopsBeforeTheNextItem() async throws {
        let cloud = FakeCloud()
        let paths = (0..<50).map { "/c/\($0)" }
        for path in paths { cloud[path] = CloudFacts(copy: .current) }
        let gate = DispatchSemaphore(value: 0)
        cloud.onRead = { gate.wait() }
        let task = Task { try await CloudStatus(system: cloud).removeDownload(paths.map(url)) { _ in } }
        gate.signal()
        #expect(await eventually { cloud.changes.count == 1 })
        task.cancel()
        cloud.onRead = nil
        for _ in paths { gate.signal() }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cloud.changes.count < paths.count)
    }
}

/// macOS itself, on files in the temporary folder, which is in no cloud
@Suite struct MacCloudTests {
    @Test func aPlainFileIsInNoCloudAndSurvivesEveryCommand() async throws {
        let dir = try FaultFixture.tempDir("nspace-cloud")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("a.txt")
        try FaultFixture.write(to: file)
        let mac = MacCloud()
        #expect(try mac.facts(of: file) == nil)
        #expect(try mac.contents(of: dir).map(\.lastPathComponent) == ["a.txt"])
        let status = CloudStatus()
        #expect(try await status.removeDownload([file, dir]) { _ in }.map(\.error?.refusal) == [.notInCloud, .notInCloud])
        #expect(try await status.download([file]) { _ in }.map(\.error?.refusal) == [.notInCloud])
        // Even asked directly, macOS refuses, and there is no fallback that deletes
        #expect(throws: (any Error).self) { try mac.evict(file) }
        #expect(FileManager.default.contents(atPath: file.path) == Data("payload".utf8))
        #expect(throws: (any Error).self) { try mac.facts(of: dir.appendingPathComponent("gone")) }
    }

    @MainActor @Test func theProgressPublishedForAFileIsFollowedAndCancelled() async throws {
        let dir = try FaultFixture.tempDir("nspace-cloud")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("movie.mov")
        try FaultFixture.write(to: file)
        let heard = Heard(), heardOfFolder = Heard()
        let folderWatch = MacCloud().watch(dir) { heardOfFolder.add($0) }
        defer { folderWatch.stop() }
        let watch = MacCloud().watch(file) { heard.add($0) }
        defer { watch.stop() }
        #expect(watch.cancelTransfer() == false, "nothing is being transferred")

        let progress = Progress(parent: nil, userInfo: nil)
        progress.kind = .file
        progress.fileURL = file
        progress.fileOperationKind = .downloading
        progress.totalUnitCount = 100
        progress.isCancellable = true
        progress.cancellationHandler = { heard.cancel() }
        progress.publish()
        #expect(await eventually { heard.values.last == CloudProgress(fraction: 0, canCancel: true) })
        progress.completedUnitCount = 40
        #expect(await eventually { heard.values.last == CloudProgress(fraction: 0.4, canCancel: true) })
        #expect(watch.cancelTransfer())
        #expect(await eventually { heard.wasCancelled })
        progress.unpublish()
        #expect(await eventually { heard.values.last == .some(nil) })
        #expect(watch.cancelTransfer() == false)
        #expect(heardOfFolder.values.isEmpty, "the progress of a file is not that of its folder")
    }
}

private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [CloudProgress?] = []
    private var cancelled = false
    func add(_ value: CloudProgress?) { lock.withLock { heard.append(value) } }
    func cancel() { lock.withLock { cancelled = true } }
    var values: [CloudProgress?] { lock.withLock { heard } }
    var wasCancelled: Bool { lock.withLock { cancelled } }
}

@Suite struct CloudOnlyTests {
    @Test func aPlainItemIsHere() throws {
        let dir = try FaultFixture.tempDir("nspace-cloud")
        defer { FaultFixture.remove(dir) }
        #expect(!CloudOnly.holds(dir))
        #expect(!CloudOnly.holds(dir.appendingPathComponent("gone")))
    }

    @Test func theThreadMayDownloadAgainAfterwards() {
        #expect(CloudOnly.threadMayDownload)
        CloudOnly.withoutDownloading {
            #expect(!CloudOnly.threadMayDownload)
            CloudOnly.withoutDownloading { #expect(!CloudOnly.threadMayDownload) }
            #expect(!CloudOnly.threadMayDownload, "the outer one still holds")
        }
        #expect(CloudOnly.threadMayDownload)
        #expect(throws: CancellationError.self) { try CloudOnly.withoutDownloading { throw CancellationError() } }
        #expect(CloudOnly.threadMayDownload)
    }
}
