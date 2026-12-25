import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import LocalFiles

// Every change here is made in a temporary folder or on a scratch volume of the test's own.

private let files = LocalFiles()

/// Runs `body` in a folder of its own
private func inFolder(_ body: (URL) async throws -> Void) async throws {
    let dir = try FaultFixture.tempDir("nspace-localfiles")
    defer { FaultFixture.remove(dir) }
    try await body(dir)
}

private func at(_ url: URL) throws -> FileLocation { try #require(FileLocation(fileURL: url)) }

@discardableResult
private func file(_ url: URL, _ text: String = "content") throws -> FileLocation {
    try FaultFixture.write(Data(text.utf8), to: url)
    return try at(url)
}

private func folder(_ url: URL) throws -> FileLocation {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return try at(url)
}

private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

private func names(_ url: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() }

/// The code of the `FileSystemError` that `body` throws
private func code(_ body: () async throws -> Void) async -> FileSystemError.Code? {
    do { try await body(); return nil } catch let error as FileSystemError { return error.code } catch {
        Issue.record("not a FileSystemError: \(error)")
        return nil
    }
}

private func save(_ text: String, to target: FileLocation, _ options: WriteOptions = WriteOptions()) async throws -> FileEntry {
    let writer = try await files.write(target, options: options)
    do {
        try await writer.write(Data(text.utf8))
        return try await writer.commit()
    } catch {
        try await writer.abort()
        throw error
    }
}

private func readAll(_ reader: any FileReader, by count: Int = 4) async throws -> String {
    var data = Data()
    while let next = try await reader.read(upTo: count) { data += next }
    await reader.close()
    return String(decoding: data, as: UTF8.self)
}

@Suite struct ListAndStatTests {
    @Test func aListingTellsEveryKindApart() async throws {
        try await inFolder { dir in
            try file(dir.appendingPathComponent("a.txt"), "hello")
            try file(dir.appendingPathComponent(".hidden"))
            _ = try folder(dir.appendingPathComponent("sub"))
            _ = try folder(dir.appendingPathComponent("Thing.app"))
            try FaultFixture.danglingLink(at: dir.appendingPathComponent("link"))
            #expect(mkfifo(dir.appendingPathComponent("pipe").path, 0o600) == 0)

            let page = try await files.list(try at(dir), after: nil)
            #expect(page.next == nil && page.unsafeNames == 0)
            let found = Dictionary(uniqueKeysWithValues: page.entries.map { ($0.location.displayName ?? "", $0) })
            #expect(found.count == 6)
            #expect(found["a.txt"]?.kind == .file && found["a.txt"]?.size == 5)
            #expect(found["a.txt"]?.contentTypeID == "public.plain-text")
            #expect(found["a.txt"]?.modified != nil && found["a.txt"]?.added != nil)
            #expect(found[".hidden"]?.isHidden == true && found["a.txt"]?.isHidden == false)
            #expect(found["sub"]?.kind == .folder && found["sub"]?.size == nil && found["sub"]?.isPackage == false)
            #expect(found["Thing.app"]?.kind == .folder && found["Thing.app"]?.isPackage == true)
            #expect(found["pipe"]?.kind == .other)
            guard case .symlink(let target?) = found["link"]?.kind else { Issue.record("not a link"); return }
            #expect(target.hasPrefix("missing-"))

            for entry in page.entries {
                let alone = try await files.stat(entry.location)
                #expect(alone.location == entry.location && alone.kind == entry.kind && alone.size == entry.size)
                #expect(alone.modified == entry.modified && alone.isPackage == entry.isPackage && alone.isHidden == entry.isHidden)
                #expect(alone.version?.strength == .weak)
            }
        }
    }

    @Test func aLinkToAFolderOpensAndKeepsItsPath() async throws {
        try await inFolder { dir in
            try file(dir.appendingPathComponent("real/inside"))
            let link = dir.appendingPathComponent("link"), toFile = dir.appendingPathComponent("tofile")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")
            try FileManager.default.createSymbolicLink(atPath: toFile.path, withDestinationPath: "real/inside")
            let dangling = try at(FaultFixture.danglingLink(at: dir.appendingPathComponent("gone")))
            let entries = try await files.listAll(try at(link))
            #expect(entries.map(\.location) == [try at(link.appendingPathComponent("inside"))])
            #expect(await code { _ = try await files.list(dangling, after: nil) } == .notFound)
            #expect(await code { _ = try await files.list(try at(toFile), after: nil) } == .wrongKind)
        }
    }

    @Test func aFolderThatCannotBeListedIsAnErrorAndNeverEmpty() async throws {
        try await inFolder { dir in
            let plain = try file(dir.appendingPathComponent("plain"))
            let closed = try folder(dir.appendingPathComponent("closed"))
            #expect(await code { _ = try await files.list(plain, after: nil) } == .wrongKind)
            #expect(await code { _ = try await files.list(try at(dir.appendingPathComponent("none")), after: nil) } == .notFound)
            #expect(await code { _ = try await files.list(try at(dir), after: ListCursor(token: "x")) } == .cursorExpired)
            let refused = try await FaultFixture.withUnreadable(#require(closed.localURL)) {
                await code { _ = try await files.list(closed, after: nil) }
            }
            #expect(refused == .permissionDenied)
            #expect(await code { _ = try await files.stat(try at(dir.appendingPathComponent("plain/child"))) } == .notFound)
        }
    }

    @Test func aRemoteLocationIsRefused() async throws {
        let remote = FileLocation.remote(RemoteLocation(connection: ConnectionID()))
        #expect(await code { _ = try await files.stat(remote) } == .invalidRequest)
        #expect(await code { _ = try await files.list(remote, after: nil) } == .invalidRequest)
        #expect(await code { _ = try await files.createFolder(remote) } == .invalidRequest)
        #expect(await code { _ = try await files.provider(for: remote) } == .notFound)
    }

    /// ".." after a link leads to the folder above its target, for the system and for the comparison of locations alike
    @Test func dotsActOnTheItemTheLocationNames() async throws {
        try await inFolder { dir in
            try file(dir.appendingPathComponent("b"), "named")
            try file(dir.appendingPathComponent("elsewhere/b"), "other")
            _ = try folder(dir.appendingPathComponent("elsewhere/deep"))
            try FileManager.default.createSymbolicLink(atPath: dir.path + "/link", withDestinationPath: "elsewhere/deep")
            let dotted = try at(URL(fileURLWithPath: dir.path + "/link/../b"))
            #expect(try await readAll(files.read(dotted, range: .all, expecting: nil)) == "other")
            #expect(try dotted == at(dir.appendingPathComponent("elsewhere/b")))
        }
    }

    @Test func capabilitiesDescribeTheVolume() async throws {
        try await inFolder { dir in
            let found = try await files.capabilities(at: try at(dir.appendingPathComponent("not there yet")))
            #expect(found.supports([.serverMove, .serverCopy, .atomicReplace, .rangedRead, .recursiveDelete, .realFolders,
                                    .symlinks, .modificationDate, .trash]))
            #expect(!found.supports(.conditionalWrite))
            #expect(found.changes == .push && found.names.isCaseSensitive != nil)
            let space = try #require(await files.space(at: try at(dir)))
            #expect(try #require(space.available) > 0 && #require(space.total) > #require(space.available))
        }
    }
}

@Suite struct LocalReadTests {
    @Test func readsAllAndRanges() async throws {
        try await inFolder { dir in
            let item = try file(dir.appendingPathComponent("a"), "0123456789")
            #expect(try await readAll(files.read(item, range: .all, expecting: nil)) == "0123456789")
            #expect(try await readAll(files.read(item, range: ByteRange(offset: 3, length: 5), expecting: nil)) == "34567")
            #expect(try await readAll(files.read(item, range: ByteRange(offset: 8, length: 99), expecting: nil)) == "89")
            #expect(try await readAll(files.read(item, range: ByteRange(offset: 99), expecting: nil)) == "")
            let empty = try file(dir.appendingPathComponent("empty"), "")
            #expect(try await readAll(files.read(empty, range: .all, expecting: nil)) == "")
        }
    }

    @Test func aFileThatChangesStopsTheRead() async throws {
        try await inFolder { dir in
            let url = dir.appendingPathComponent("a"), item = try file(url, "0123456789")
            let version = try await files.stat(item).version
            let reader = try await files.read(item, range: .all, expecting: version)
            #expect(try await reader.read(upTo: 4) == Data("0123".utf8))
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("more".utf8))
            try handle.close()
            #expect(await code { _ = try await reader.read(upTo: 4) } == .changed)
            #expect(await code { _ = try await files.read(item, range: .all, expecting: version) } == .changed)
            await reader.close()
            await reader.close()
            #expect(await code { _ = try await reader.read(upTo: 4) } == .invalidRequest)
        }
    }

    /// Replacing makes another file, and the open one stays whole
    @Test func aFileThatIsReplacedIsStillReadToItsEnd() async throws {
        try await inFolder { dir in
            let item = try file(dir.appendingPathComponent("a"), "old text")
            let reader = try await files.read(item, range: .all, expecting: nil)
            #expect(try await reader.read(upTo: 3) == Data("old".utf8))
            _ = try await save("new", to: item, WriteOptions(disposition: .replace(expecting: nil)))
            #expect(try await readAll(reader) == " text")
        }
    }

    @Test func whatHasNoBytesIsRefusedWithoutWaiting() async throws {
        try await inFolder { dir in
            let pipe = dir.appendingPathComponent("pipe")
            #expect(mkfifo(pipe.path, 0o600) == 0)
            let secret = try file(dir.appendingPathComponent("secret"))
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "secret")
            for url in [pipe, link, dir] {
                #expect(await code { _ = try await files.read(try at(url), range: .all, expecting: nil) } == .wrongKind)
            }
            let refused = try await FaultFixture.withMode(0o000, on: #require(secret.localURL)) {
                await code { _ = try await files.read(secret, range: .all, expecting: nil) }
            }
            #expect(refused == .permissionDenied)
        }
    }
}

@Suite struct LocalWriteTests {
    @Test func nothingShowsUnderTheNameBeforeTheCommit() async throws {
        try await inFolder { dir in
            let url = dir.appendingPathComponent("new"), date = Date(timeIntervalSince1970: 1_600_000_000.25)
            let writer = try await files.write(try at(url), options: WriteOptions(size: 6, modified: date))
            try await writer.write(Data("abc".utf8))
            try await writer.write(Data("def".utf8))
            #expect(try names(dir).allSatisfy { $0.hasPrefix(".nspace-partial-") })
            let entry = try await writer.commit()
            #expect(try text(url) == "abcdef" && names(dir) == ["new"])
            #expect(entry.kind == .file && entry.size == 6 && entry.modified == date)
            #expect(try await files.stat(try at(url)).version == entry.version)
            try await writer.abort()
            #expect(try names(dir) == ["new"], "an abort after the commit does nothing")
            #expect(await code { try await writer.write(Data([1])) } == .invalidRequest)
        }
    }

    @Test func aTakenNameIsKeptWheneverItWasTaken() async throws {
        try await inFolder { dir in
            let url = dir.appendingPathComponent("a"), target = try at(url)
            let writer = try await files.write(target, options: WriteOptions())
            try await writer.write(Data("late".utf8))
            try file(url, "first")
            #expect(await code { _ = try await writer.commit() } == .alreadyExists)
            try await writer.abort()
            #expect(await code { _ = try await files.write(target, options: WriteOptions()) } == .alreadyExists)
            #expect(try text(url) == "first" && names(dir) == ["a"])
        }
    }

    @Test func replacingChecksTheVersionTwice() async throws {
        try await inFolder { dir in
            let url = dir.appendingPathComponent("a"), target = try file(url, "one")
            let version = try await files.stat(target).version
            let writer = try await files.write(target, options: WriteOptions(disposition: .replace(expecting: version)))
            try await writer.write(Data("mine".utf8))
            try file(url, "theirs")
            #expect(await code { _ = try await writer.commit() } == .changed)
            try await writer.abort()
            #expect(await code { _ = try await files.write(target, options: WriteOptions(disposition: .replace(expecting: version))) } == .changed)
            #expect(try text(url) == "theirs" && names(dir) == ["a"])

            let current = try await files.stat(target).version
            _ = try await save("two", to: target, WriteOptions(disposition: .replace(expecting: current)))
            #expect(try text(url) == "two")
        }
    }

    @Test func aFolderIsNeverReplacedAndALinkIsNotFollowed() async throws {
        try await inFolder { dir in
            let sub = try folder(dir.appendingPathComponent("sub")), real = dir.appendingPathComponent("real")
            try file(real, "kept")
            let link = dir.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")
            let replace = WriteOptions(disposition: .replace(expecting: nil))
            #expect(await code { _ = try await files.write(sub, options: replace) } == .wrongKind)
            _ = try await save("new", to: try at(link), replace)
            #expect(try text(real) == "kept" && text(link) == "new")
            #expect(try await files.stat(try at(link)).kind == .file)
        }
    }

    @Test func aWrongSizeOrPlaceIsRefused() async throws {
        try await inFolder { dir in
            try file(dir.appendingPathComponent("plain"))
            #expect(await code { _ = try await save("abc", to: try at(dir.appendingPathComponent("a")), WriteOptions(size: 9)) } == .invalidRequest)
            #expect(await code { _ = try await save("abc", to: try at(dir.appendingPathComponent("none/a"))) } == .notFound)
            #expect(await code { _ = try await save("abc", to: try at(dir.appendingPathComponent("plain/a"))) } == .wrongKind)
            let long = String(repeating: "a", count: 300)
            #expect(await code { _ = try await save("abc", to: try at(dir.appendingPathComponent(long))) } == .invalidName)
            let refused = try await FaultFixture.withReadOnly(dir) {
                await code { _ = try await save("abc", to: try at(dir.appendingPathComponent("a"))) }
            }
            #expect(refused == .permissionDenied)
            #expect(try names(dir) == ["plain"])
        }
    }

    @Test func abortWorksFromACancelledTask() async throws {
        try await inFolder { dir in
            let target = try at(dir.appendingPathComponent("a"))
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                let writer = try await files.write(target, options: WriteOptions())
                try await writer.write(Data("abc".utf8))
                start.yield()
                while !Task.isCancelled { await Task.yield() }
                await #expect(throws: CancellationError.self) { try await writer.write(Data("def".utf8)) }
                await #expect(throws: FileSystemError.self) { _ = try await writer.commit() }
                try await writer.abort()
            }
            for await _ in started { break }
            task.cancel()
            try await task.value
            #expect(try names(dir).isEmpty)
        }
    }
}

@Suite struct LocalChangeTests {
    @Test func foldersAndLinksAreMadeOnce() async throws {
        try await inFolder { dir in
            let sub = try at(dir.appendingPathComponent("sub")), link = try at(dir.appendingPathComponent("link"))
            #expect(try await files.createFolder(sub).kind == .folder)
            #expect(await code { _ = try await files.createFolder(sub) } == .alreadyExists)
            #expect(await code { _ = try await files.createFolder(try at(dir.appendingPathComponent("x/y"))) } == .notFound)
            #expect(try await files.createSymlink(link, target: "../else where").kind == .symlink(target: "../else where"))
            #expect(await code { _ = try await files.createSymlink(link, target: "b") } == .alreadyExists)
            #expect(await code { _ = try await files.createSymlink(link, target: "") } == .invalidRequest)
        }
    }

    @Test func aFolderAndALinkGetADateOfTheirOwn() async throws {
        try await inFolder { dir in
            let sub = try folder(dir.appendingPathComponent("sub")), date = Date(timeIntervalSince1970: 1_500_000_000.5)
            try file(dir.appendingPathComponent("sub/a"))
            #expect(try await files.setModificationDate(date, of: sub).modified == date)
            let link = try await files.createSymlink(try at(dir.appendingPathComponent("link")), target: "sub").location
            let later = Date(timeIntervalSince1970: 1_600_000_000)
            #expect(try await files.setModificationDate(later, of: link).modified == later)
            #expect(try await files.stat(sub).modified == date, "the target keeps its date")
            #expect(await code { _ = try await files.setModificationDate(date, of: try at(dir.appendingPathComponent("none"))) } == .notFound)
        }
    }

    @Test func moveKeepsWhatIsInTheWay() async throws {
        try await inFolder { dir in
            let a = try file(dir.appendingPathComponent("a"), "a"), b = try file(dir.appendingPathComponent("b"), "b")
            let sub = try folder(dir.appendingPathComponent("sub"))
            #expect(await code { _ = try await files.move(a, to: b, disposition: .createNew) } == .alreadyExists)
            #expect(await code { _ = try await files.move(a, to: sub, disposition: .replace(expecting: nil)) } == .wrongKind)
            #expect(await code { _ = try await files.move(sub, to: a, disposition: .replace(expecting: nil)) } == .wrongKind)
            #expect(await code { _ = try await files.move(sub, to: try at(dir.appendingPathComponent("sub/in")), disposition: .createNew) } == .invalidRequest)
            #expect(await code { _ = try await files.move(try at(dir.appendingPathComponent("none")), to: b, disposition: .createNew) } == .notFound)
            let version = try await files.stat(b).version
            try file(dir.appendingPathComponent("b"), "other")
            #expect(await code { _ = try await files.move(a, to: b, disposition: .replace(expecting: version)) } == .changed)
            #expect(try text(dir.appendingPathComponent("a")) == "a" && text(dir.appendingPathComponent("b")) == "other")

            let moved = try await files.move(a, to: b, disposition: .replace(expecting: nil))
            #expect(moved.location == b && moved.size == 1)
            #expect(try names(dir) == ["b", "sub"])
        }
    }

    @Test func aChangeOfCaseIsARenameAndNotAConflict() async throws {
        try await inFolder { dir in
            let lower = try file(dir.appendingPathComponent("report"), "text"), upper = try at(dir.appendingPathComponent("Report"))
            _ = try await files.move(lower, to: upper, disposition: .createNew)
            #expect(try names(dir) == ["Report"])
            _ = try await files.move(upper, to: upper, disposition: .createNew)
            #expect(try names(dir) == ["Report"] && text(dir.appendingPathComponent("Report")) == "text")
        }
    }

    /// `rename` says it worked and leaves both names
    @Test func movingOntoAHardLinkOfItselfRemovesTheOldName() async throws {
        try await inFolder { dir in
            let a = try file(dir.appendingPathComponent("a"), "text"), b = try at(dir.appendingPathComponent("b"))
            #expect(link(dir.path + "/a", dir.path + "/b") == 0)
            #expect(await code { _ = try await files.move(a, to: b, disposition: .createNew) } == .alreadyExists)
            _ = try await files.move(a, to: b, disposition: .replace(expecting: nil))
            #expect(try names(dir) == ["b"] && text(dir.appendingPathComponent("b")) == "text")
        }
    }

    @Test func copyLeavesBothAndNothingElse() async throws {
        try await inFolder { dir in
            let url = dir.appendingPathComponent("a"), copy = dir.appendingPathComponent("b")
            let a = try file(url, "text"), b = try at(copy)
            #expect(setxattr(url.path, "user.test", "v", 1, 0, 0) == 0)
            #expect(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0)
            _ = try await files.copy(a, to: b, disposition: .createNew)
            #expect(try text(copy) == "text" && getxattr(copy.path, "user.test", nil, 0, 0, 0) == 1)
            #expect((fileInfo(copy.path)?.st_flags ?? 0) & UInt32(UF_IMMUTABLE) != 0, "still locked, like the original")
            for item in [url, copy] { #expect(chflags(item.path, 0) == 0) }

            #expect(await code { _ = try await files.copy(a, to: b, disposition: .createNew) } == .alreadyExists)
            #expect(await code { _ = try await files.copy(a, to: a, disposition: .replace(expecting: nil)) } == .invalidRequest)
            #expect(await code { _ = try await files.copy(try at(dir), to: try at(dir.appendingPathComponent("c")), disposition: .createNew) } == .wrongKind)
            #expect(try names(dir) == ["a", "b"])
        }
    }

    @Test func deleteTakesAFullFolderOnlyWhenTold() async throws {
        try await inFolder { dir in
            let outside = dir.appendingPathComponent("outside/kept"), sub = dir.appendingPathComponent("sub")
            try file(outside)
            try file(sub.appendingPathComponent("deep/a"))
            try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("link"), withDestinationURL: outside.deletingLastPathComponent())
            #expect(await code { try await files.delete(try at(sub), recursively: false, expecting: nil) } == .folderNotEmpty)
            #expect(try names(sub) == ["deep", "link"])
            try await files.delete(try at(sub), recursively: true, expecting: nil)
            #expect(try names(dir) == ["outside"] && text(outside) == "content", "the link went, its target did not")

            let empty = try folder(dir.appendingPathComponent("empty"))
            try await files.delete(empty, recursively: false, expecting: nil)
            #expect(await code { try await files.delete(empty, recursively: false, expecting: nil) } == .notFound)
            let kept = try at(outside), version = try await files.stat(kept).version
            try file(outside, "edited since")
            #expect(await code { try await files.delete(kept, recursively: false, expecting: version) } == .changed)
        }
    }

    /// The check alone: no test asks the disk to delete "/"
    @Test func theRootIsRefusedBeforeAnyCall() throws {
        let item = try at(URL(fileURLWithPath: "/tmp"))
        for path in ["/", "//", ""] { #expect(throws: FileSystemError.self) { try refuseRoot(path, item) } }
        try refuseRoot("/a", item)
    }

    @Test func aDeleteThatFailsPartWaySaysSo() async throws {
        try await inFolder { dir in
            let sub = dir.appendingPathComponent("sub")
            try file(sub.appendingPathComponent("closed/a"))
            let error = try await FaultFixture.withReadOnly(sub.appendingPathComponent("closed")) {
                await #expect(throws: FileSystemError.self) { try await files.delete(try at(sub), recursively: true, expecting: nil) }
            }
            #expect(error?.code == .permissionDenied && error?.effect == .unknown)
            #expect(FileManager.default.fileExists(atPath: sub.path + "/closed/a"))
        }
    }

    @Test func aStoppedDeleteLeavesTheRest() throws {
        let dir = try FaultFixture.tempDir("nspace-localfiles")
        defer { FaultFixture.remove(dir) }
        try file(dir.appendingPathComponent("sub/a"))
        let stop = StopFlag(), sub = dir.appendingPathComponent("sub")
        stop.set()
        #expect(throws: CancellationError.self) {
            try deleteItem(sub.path, try at(sub), recursively: true, expecting: nil, stop: stop)
        }
        #expect(try names(sub) == ["a"])
        let copy = dir.appendingPathComponent("b")
        #expect(throws: CancellationError.self) {
            try copyFile(sub.path + "/a", try at(sub), to: copy.path, try at(copy), disposition: .createNew, stop: stop)
        }
        #expect(try names(dir) == ["sub"], "a stopped copy leaves nothing")
    }
}

@Suite struct DownloadMarkTests {
    private func mark(_ url: URL) -> String? {
        var bytes = [UInt8](repeating: 0, count: 200)
        let count = getxattr(url.path, "com.apple.quarantine", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        return count < 0 ? nil : String(decoding: bytes.prefix(count), as: UTF8.self)
    }

    @Test func whatIsWrittenForADownloadIsMarkedAndNothingElse() async throws {
        let dir = try FaultFixture.tempDir("nspace-mark")
        defer { FaultFixture.remove(dir) }
        for (name, files) in [("marked", LocalFiles(markingDownloadsFrom: "N;S")), ("plain", LocalFiles())] {
            let folder = dir.appendingPathComponent(name), file = folder.appendingPathComponent("a")
            _ = try await files.createFolder(FileLocation(onThisMac: folder))
            let writer = try await files.write(FileLocation(onThisMac: file), options: WriteOptions())
            try await writer.write(Data("x".utf8))
            _ = try await writer.commit()
            for url in [folder, file] {
                #expect(mark(url)?.hasSuffix(";N_S;") == (name == "marked" ? true : nil))
                #expect(mark(url)?.hasPrefix("0081;") == (name == "marked" ? true : nil))
            }
        }
    }
}

/// On volumes of their own, so the user's Trash and disk are left alone
@Suite(.serialized) struct LocalVolumeTests {
    @Test func trashAndRestore() async throws {
        let volume = try ScratchVolume()
        let url = volume.url.appendingPathComponent("a"), item = try file(url, "text")
        let trashed = try await files.trash(item)
        #expect(trashed.original == item && trashed.trashed != item)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try text(#require(trashed.trashed.localURL)) == "text")
        try file(url, "newer")
        #expect(await code { _ = try await files.restore(trashed) } == .alreadyExists)
        try FileManager.default.removeItem(at: url)
        #expect(try await files.restore(trashed).location == item)
        #expect(try text(url) == "text")
        #expect(await code { _ = try await files.trash(try at(volume.url.appendingPathComponent("none"))) } == .notFound)
    }

    @Test func aMoveToAnotherVolumeIsLeftToTheCaller() async throws {
        let volume = try ScratchVolume()
        try await inFolder { dir in
            let item = try file(dir.appendingPathComponent("a"))
            #expect(await code { _ = try await files.move(item, to: try at(volume.url.appendingPathComponent("a")), disposition: .createNew) } == .unsupported)
            #expect(try names(dir) == ["a"])
            _ = try await files.copy(item, to: try at(volume.url.appendingPathComponent("a")), disposition: .createNew)
            #expect(try text(volume.url.appendingPathComponent("a")) == "content")
        }
    }

    @Test func aFullDiskKeepsTheOldFileAndLeavesNothing() async throws {
        let volume = try ScratchVolume()
        let url = volume.url.appendingPathComponent("a"), target = try file(url, "old")
        try volume.fill()
        let before = try names(volume.url)
        let size = Int64(4 << 20), replace = WriteDisposition.replace(expecting: nil)
        #expect(await code { _ = try await files.write(target, options: WriteOptions(disposition: replace, size: size)) } == .quotaExceeded,
                "known before anything is sent")
        let writer = try await files.write(target, options: WriteOptions(disposition: replace))
        #expect(await code { try await writer.write(Data(count: Int(size))) } == .quotaExceeded)
        try await writer.abort()
        #expect(try text(url) == "old" && names(volume.url) == before)
    }

    @Test func anEjectedVolumeIsAnErrorAndNeverAnEmptyFolder() async throws {
        let volume = try ScratchVolume()
        let url = volume.url.appendingPathComponent("sub/a"), item = try file(url, String(repeating: "x", count: 100_000))
        let reader = try await files.read(item, range: .all, expecting: nil)
        let writer = try await files.write(try at(volume.url.appendingPathComponent("b")), options: WriteOptions())
        try volume.eject()
        #expect(await code { _ = try await files.list(try at(url.deletingLastPathComponent()), after: nil) } == .notFound)
        #expect(await code { _ = try await files.stat(item) } == .notFound)
        #expect(await code { _ = try await reader.read(upTo: 10) } == .interrupted)
        #expect(await code { try await writer.write(Data([1])); _ = try await writer.commit() } == .interrupted)
        try await writer.abort()
        #expect(try names(volume.url).isEmpty, "nothing was written where the volume used to be")
    }
}

@Suite struct LocalWatchAndCancelTests {
    @Test func aWatchSeesTheFolder() async throws {
        try await inFolder { dir in
            var changes = try await files.watch(try at(dir)).makeAsyncIterator()
            try file(dir.appendingPathComponent("new"))
            #expect(try await changes.next() != nil)
            #expect(await code { _ = try await files.watch(try at(dir.appendingPathComponent("new"))) } == .wrongKind)
            #expect(await code { _ = try await files.watch(try at(dir.appendingPathComponent("none"))) } == .notFound)
        }
    }

    @Test func aWatchTellsWhenTheFolderItselfMoves() async throws {
        try await inFolder { dir in
            let sub = dir.appendingPathComponent("sub")
            var changes = try await files.watch(try folder(sub)).makeAsyncIterator()
            try FileManager.default.moveItem(at: sub, to: dir.appendingPathComponent("moved"))
            while let change = try await changes.next() { if change == .mayHaveMissed { break } }
        }
    }

    /// A drive that never answers: the system call stays, the caller does not
    @Test func aCancelledLookDoesNotWaitForTheDrive() async throws {
        let disk = Disk(), location = try at(URL(fileURLWithPath: "/Volumes/stuck/a"))
        let answer = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await disk.look(at: location) { _, _ in
                start.yield()
                answer.wait()
            }
        }
        for await _ in started { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        answer.signal()
    }

    @Test func aStuckDriveHoldsUpNoOther() async throws {
        let disk = Disk(), stuck = try at(URL(fileURLWithPath: "/Volumes/stuck/a"))
        let answer = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let tasks = (0..<Disk.maxConcurrentRequests).map { _ in
            Task { try await disk.look(at: stuck) { _, _ in start.yield(); answer.wait() } }
        }
        var running = 0
        for await _ in started { running += 1; if running == tasks.count { break } }
        #expect(try await disk.look(at: try at(URL(fileURLWithPath: "/tmp"))) { path, _ in path } == "/tmp")
        for _ in tasks { answer.signal() }
        for task in tasks { try await task.value }
    }

    /// Once begun, a change is told as it ended: "cancelled" would hide that it was made
    @Test func aChangeThatBeganIsFinished() async throws {
        let disk = Disk(), location = try at(URL(fileURLWithPath: "/tmp"))
        let go = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await disk.change(at: location) { _, stop in
                start.yield()
                go.wait()
                return stop.isSet
            }
        }
        for await _ in started { break }
        task.cancel()
        go.signal()
        #expect(try await task.value)
    }

    @Test func aCancelledTaskChangesNothing() async throws {
        try await inFolder { dir in
            let target = try at(dir.appendingPathComponent("a"))
            let task = Task {
                while !Task.isCancelled { await Task.yield() }
                _ = try await files.createFolder(target)
            }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(try names(dir).isEmpty)
        }
    }
}
