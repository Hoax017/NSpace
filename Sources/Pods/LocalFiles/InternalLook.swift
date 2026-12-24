import Foundation
import NSpaceContracts
import UniformTypeIdentifiers

// Private concern: listing, one item, and what a volume can do

private let entryKeys: Set<URLResourceKey> = [
    .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isRegularFileKey, .isHiddenKey,
    .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey, .contentTypeKey,
]

func fileInfo(_ path: String) -> stat? {
    var info = stat()
    return lstat(path, &info) == 0 ? info : nil
}

func isKind(_ info: stat, _ kind: mode_t) -> Bool { info.st_mode & S_IFMT == kind }

/// Not the change time: a tag or a rename moves that one, and the content is the same
func version(_ info: stat) -> ContentVersion {
    let date = info.st_mtimespec
    return ContentVersion(token: "\(info.st_ino)-\(info.st_size)-\(date.tv_sec).\(date.tv_nsec)", strength: .weak)
}

private func linkTarget(_ path: String) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
    let length = readlink(path, &buffer, buffer.count)
    return length < 0 ? nil : String(decoding: buffer.prefix(length), as: UTF8.self)
}

// MARK: Listing

func listFolder(_ url: URL, path: String, _ folder: FileLocation, stop: StopFlag) throws -> [FileEntry] {
    let urls: [URL]
    do {
        urls = try contents(of: url)
    } catch {
        // `contentsOfDirectory` does not open a link, and says "not a folder" for one
        guard let info = fileInfo(path) else { throw failure(error, at: folder) }
        guard isKind(info, S_IFLNK) else {
            guard isKind(info, S_IFDIR) else { throw FileSystemError(.wrongKind, at: folder, detail: error.localizedDescription) }
            throw failure(error, at: folder)
        }
        return try listLinkedFolder(url, path: path, folder, stop: stop)
    }
    return try entries(urls, stop: stop) { $0 }
}

private func contents(of url: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(entryKeys), options: [])
}

/// The items keep the path that goes through the link
private func listLinkedFolder(_ url: URL, path: String, _ folder: FileLocation, stop: StopFlag) throws -> [FileEntry] {
    guard let resolved = realpath(path, nil) else { throw failure(errno, at: folder) }
    defer { free(resolved) }
    let target = String(cString: resolved)
    guard let info = fileInfo(target), isKind(info, S_IFDIR) else { throw FileSystemError(.wrongKind, at: folder) }
    let urls: [URL]
    do { urls = try contents(of: URL(fileURLWithPath: target, isDirectory: true)) } catch { throw failure(error, at: folder) }
    return try entries(urls, stop: stop) { url.appendingPathComponent($0.lastPathComponent, isDirectory: $0.hasDirectoryPath) }
}

private func entries(_ urls: [URL], stop: StopFlag, address: (URL) -> URL) throws -> [FileEntry] {
    var entries: [FileEntry] = []
    entries.reserveCapacity(urls.count)
    for url in urls {
        try stop.check()
        guard let location = FileLocation(fileURL: address(url)) else { continue }
        guard let values = try? url.resourceValues(forKeys: entryKeys) else {
            // One unreadable item does not fail the folder: it shows with what is known
            entries.append(FileEntry(location: location, kind: .other, isHidden: url.lastPathComponent.utf8.first == UInt8(ascii: ".")))
            continue
        }
        let kind: FileEntry.Kind = if values.isSymbolicLink == true {
            .symlink(target: linkTarget(url.path))
        } else if values.isDirectory == true {
            .folder
        } else {
            values.isRegularFile == true ? .file : .other
        }
        entries.append(entry(location, kind: kind, values, version: fileInfo(url.path).map(version)))
    }
    return entries
}

private func entry(_ location: FileLocation, kind: FileEntry.Kind, _ values: URLResourceValues, version: ContentVersion?) -> FileEntry {
    FileEntry(location: location, kind: kind,
              size: kind == .folder ? nil : values.fileSize.map(Int64.init),
              modified: values.contentModificationDate, created: values.creationDate, added: values.addedToDirectoryDate,
              isHidden: values.isHidden ?? false, isPackage: values.isPackage ?? false,
              contentTypeID: values.contentType?.identifier, version: version)
}

// MARK: One item

func readEntry(_ path: String, _ location: FileLocation, info known: stat? = nil) throws -> FileEntry {
    var info = known ?? stat()
    if known == nil, lstat(path, &info) != 0 { throw failure(errno, at: location) }
    let kind: FileEntry.Kind = switch info.st_mode & S_IFMT {
    case S_IFDIR: .folder
    case S_IFREG: .file
    case S_IFLNK: .symlink(target: linkTarget(path))
    default: .other
    }
    // Made anew: a URL keeps the values it once read
    guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: entryKeys) else {
        let date = info.st_mtimespec
        return FileEntry(location: location, kind: kind, size: kind == .folder ? nil : Int64(info.st_size),
                         modified: Date(timeIntervalSince1970: Double(date.tv_sec) + Double(date.tv_nsec) / 1e9),
                         isHidden: (path as NSString).lastPathComponent.hasPrefix("."), version: version(info))
    }
    return entry(location, kind: kind, values, version: version(info))
}

/// The item a change just made. The change stands even if it cannot be read back, and the error says so.
func resultingEntry(_ path: String, _ location: FileLocation) throws -> FileEntry {
    do {
        return try readEntry(path, location)
    } catch let error as FileSystemError {
        throw FileSystemError(error.code, at: location, effect: .unknown, detail: error.detail)
    }
}

// MARK: Volume

func volumeCapabilities(_ path: String, _ location: FileLocation) throws -> ProviderCapabilities {
    // The item may not exist yet, but its folder does
    let place = fileInfo(path) == nil ? parentPath(path) : path
    let url = URL(fileURLWithPath: place)
    let values: URLResourceValues
    do {
        values = try url.resourceValues(forKeys: [
            .volumeSupportsCaseSensitiveNamesKey, .volumeSupportsSymbolicLinksKey, .volumeMaximumFileSizeKey,
            .volumeIsLocalKey, .volumeIsReadOnlyKey,
        ])
    } catch { throw failure(error, at: location) }

    var features: ProviderCapabilities.Features = [
        .serverMove, .serverCopy, .atomicReplace, .rangedRead, .recursiveDelete, .realFolders, .modificationDate, .settableDates,
    ]
    if values.volumeSupportsSymbolicLinks ?? true { features.insert(.symlinks) }
    if values.volumeIsReadOnly != true,
       (try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)) != nil {
        features.insert(.trash)
    }
    return ProviderCapabilities(
        features: features,
        // macOS reports only this Mac's own changes to a network volume
        changes: values.volumeIsLocal == false ? .poll(minimumInterval: .seconds(10)) : .push,
        // No limit in bytes: APFS counts UTF-16 units of the decomposed name, and the system answers `.invalidName` itself
        names: NameRules(isCaseSensitive: values.volumeSupportsCaseSensitiveNames),
        maxFileSize: values.volumeMaximumFileSize.flatMap { $0 > 0 ? Int64($0) : nil },
        maxConcurrentRequests: Disk.maxConcurrentRequests)
}
