import Foundation
import NSpaceContracts

// Private concern: put, move, copy, delete and trash. Nothing shows under a final name before the last rename.

/// A temporary name next to the target, so the last step is a rename on one volume.
/// The process id tells a crash's leftover from a write still running.
func stagingPath(for target: String) -> String {
    (parentPath(target) as NSString).appendingPathComponent(".nspace-partial-p\(getpid())-\(UUID().uuidString)")
}

/// Moving, trashing or deleting "/" is never what anyone meant. Looks at the text only, so a test can call it.
func refuseRoot(_ path: String, _ item: FileLocation) throws {
    guard path.contains(where: { $0 != "/" }) else { throw FileSystemError(.invalidRequest, at: item) }
}

/// A new item needs an existing folder. Says which of the two is wrong.
func checkParent(of path: String, _ location: FileLocation) throws {
    guard path != "/" else { throw FileSystemError(.alreadyExists, at: location) }
    var info = stat()
    guard stat(parentPath(path), &info) == 0 else { throw failure(errno, at: location) }
    guard isKind(info, S_IFDIR) else { throw FileSystemError(.wrongKind, at: location) }
}

/// What stands at the target, once the disposition allows going on. nil when the name is free.
@discardableResult
func checkTarget(_ path: String, _ location: FileLocation, _ disposition: WriteDisposition) throws -> stat? {
    var info = stat()
    guard lstat(path, &info) == 0 else {
        guard errno == ENOENT else { throw failure(errno, at: location) }
        return nil
    }
    guard case .replace(let expected) = disposition else { throw FileSystemError(.alreadyExists, at: location) }
    guard !isKind(info, S_IFDIR) else { throw FileSystemError(.wrongKind, at: location) }
    if let expected, expected != version(info) { throw FileSystemError(.changed, at: location) }
    return info
}

/// Renames `source` to its final name. Without `.replace` the system refuses a name taken in the meantime.
func place(_ source: String, at target: String, _ location: FileLocation, _ disposition: WriteDisposition) throws {
    try checkTarget(target, location, disposition)
    var code: Int32 = 0
    if case .replace = disposition {
        if rename(source, target) != 0 { code = errno }
    } else if renamex_np(source, target, UInt32(RENAME_EXCL)) != 0 {
        code = errno
        if code == ENOTSUP || code == EINVAL {
            // File systems without RENAME_EXCL (exFAT, SMB): looked at just before instead
            code = fileInfo(target) != nil ? EEXIST : (rename(source, target) == 0 ? 0 : errno)
        }
    }
    switch code {
    case 0: return
    case EINVAL: throw FileSystemError(.invalidRequest, at: location)    // A folder into itself
    case ENOTDIR: throw FileSystemError(.wrongKind, at: location)
    default: throw failure(code, at: location)
    }
}

// MARK: Move

func moveItem(_ path: String, _ item: FileLocation, to target: String, _ destination: FileLocation,
              disposition: WriteDisposition) throws {
    try refuseRoot(path, item)
    guard let source = fileInfo(path) else { throw failure(errno, at: item) }
    try checkParent(of: target, destination)
    let existing = fileInfo(target)
    let isOneFile = existing.map { $0.st_ino == source.st_ino && $0.st_dev == source.st_dev } ?? false
    if isOneFile, isOtherSpelling(path, of: target) {
        // Its own name in other letters: nothing is in the way
        guard rename(path, target) == 0 else { throw failure(errno, at: item) }
        return
    }
    if let existing, isKind(source, S_IFDIR), !isKind(existing, S_IFDIR), case .replace = disposition {
        throw FileSystemError(.wrongKind, at: destination)
    }
    if isOneFile, case .replace = disposition {
        // Two hard links to one file: rename would report success and leave both names
        try checkTarget(target, destination, disposition)
        guard unlink(path) == 0 else { throw failure(errno, at: item) }
        return
    }
    try place(path, at: target, destination, disposition)
}

/// Whether both paths are one name of one folder, as the volume compares names
private func isOtherSpelling(_ path: String, of other: String) -> Bool {
    let folder = parentPath(path), otherFolder = parentPath(other)
    guard let above = fileInfoFollowing(folder), let otherAbove = fileInfoFollowing(otherFolder),
          above.st_ino == otherAbove.st_ino, above.st_dev == otherAbove.st_dev else { return false }
    let name = (path as NSString).lastPathComponent, otherName = (other as NSString).lastPathComponent
    // String equality already ignores how accents are composed, and so does APFS
    if name == otherName { return true }
    return pathconf(folder, _PC_CASE_SENSITIVE) == 0 && name.compare(otherName, options: .caseInsensitive) == .orderedSame
}

private func fileInfoFollowing(_ path: String) -> stat? {
    var info = stat()
    return stat(path, &info) == 0 ? info : nil
}

// MARK: Copy

func copyFile(_ path: String, _ file: FileLocation, to target: String, _ destination: FileLocation,
              disposition: WriteDisposition, stop: StopFlag) throws {
    guard let source = fileInfo(path) else { throw failure(errno, at: file) }
    guard isKind(source, S_IFREG) else { throw FileSystemError(.wrongKind, at: file) }
    try checkParent(of: target, destination)
    let existing = try checkTarget(target, destination, disposition)
    guard existing?.st_ino != source.st_ino || existing?.st_dev != source.st_dev else {
        throw FileSystemError(.invalidRequest, at: destination)
    }

    let staged = stagingPath(for: target)
    do {
        try cloneOrCopy(path, to: staged, destination, stop: stop)
        // A locked file's copy is locked too, and could then not be renamed
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        let flags = fileInfo(staged)?.st_flags ?? 0
        if flags & locks != 0, chflags(staged, flags & ~locks) != 0 { throw failure(errno, at: destination) }
        try stop.check()
        try place(staged, at: target, destination, disposition)
        if flags & locks != 0 { _ = chflags(target, flags) }
    } catch {
        try discard(staged, destination)
        throw error
    }
}

private func cloneOrCopy(_ source: String, to staged: String, _ destination: FileLocation, stop: StopFlag) throws {
    let state = copyfile_state_alloc()
    defer { copyfile_state_free(state) }
    let callback: copyfile_callback_t = { what, stage, _, _, _, context in
        guard let context else { return Int32(COPYFILE_CONTINUE) }
        if Unmanaged<StopFlag>.fromOpaque(context).takeUnretainedValue().isSet { return Int32(COPYFILE_QUIT) }
        // Going on after a failed write would repeat it for ever on a full disk
        return Int32(what == COPYFILE_COPY_DATA && stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE)
    }
    copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(stop).toOpaque())
    copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
    let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
    guard copyfile(source, staged, state, flags) == 0 else {
        let code = errno
        try stop.check()
        throw failure(code, at: destination)
    }
}

/// Removes staged output. When that fails, the error says where it stayed.
func discard(_ staged: String, _ target: FileLocation) throws {
    guard let info = fileInfo(staged) else { return }
    if info.st_flags != 0 { _ = chflags(staged, 0) }
    guard unlink(staged) != 0, errno != ENOENT else { return }
    throw failure(errno, at: FileLocation(fileURL: URL(fileURLWithPath: staged)) ?? target, effect: .unknown)
}

// MARK: Delete and trash

func deleteItem(_ path: String, _ item: FileLocation, recursively: Bool, expecting expected: ContentVersion?, stop: StopFlag) throws {
    try refuseRoot(path, item)
    guard let info = fileInfo(path) else { throw failure(errno, at: item) }
    if let expected, expected != version(info) { throw FileSystemError(.changed, at: item) }
    guard isKind(info, S_IFDIR) else {
        guard unlink(path) == 0 else { throw failure(errno, at: item) }
        return
    }
    if rmdir(path) == 0 { return }
    guard errno == ENOTEMPTY, recursively else { throw failure(errno, at: item) }

    // Takes links and not their targets, and does not enter a volume mounted below
    let manager = FileManager(), stopper = Stopper(stop)
    manager.delegate = stopper
    do {
        try manager.removeItem(atPath: path)
    } catch {
        try stop.check()
        // Some of the content may be gone
        throw failure(error, at: item, effect: .unknown)
    }
    if fileInfo(path) != nil {
        try stop.check()
        throw FileSystemError(.folderNotEmpty, at: item, effect: .unknown)
    }
}

/// Once stopped, refuses every item that is left
private final class Stopper: NSObject, FileManagerDelegate {
    private let stop: StopFlag
    init(_ stop: StopFlag) { self.stop = stop }
    func fileManager(_ fileManager: FileManager, shouldRemoveItemAtPath path: String) -> Bool { !stop.isSet }
}

func trashItem(_ path: String, _ item: FileLocation) throws -> FileLocation {
    try refuseRoot(path, item)
    guard fileInfo(path) != nil else { throw failure(errno, at: item) }
    var result: NSURL?
    do {
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &result)
    } catch { throw failure(error, at: item) }
    guard let trashed = (result as URL?).flatMap(FileLocation.init(fileURL:)) else {
        // It went to the Trash, but nobody said where
        throw FileSystemError(.serverFailure, at: item, effect: .unknown)
    }
    return trashed
}
