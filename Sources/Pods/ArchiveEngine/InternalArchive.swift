import Foundation
import NSpaceContracts

// Private concern: physical implementation of compress / extract.
// Key design, the "staging directory" landing: all output is first written to a hidden staging directory inside the target directory (same volume → atomic rename),
// and moved to its final location on success; cancel or error just deletes the staging directory, so nothing half-finished is left (per the hard rule "cancel cleans up partial output").

extension ArchiveEngineNode {

    // MARK: Compress

    func compress(_ spec: LocalOperation, context: NodeContext, started: Date) async throws -> OperationReceipt {
        let fm = FileManager.default
        guard !spec.sources.isEmpty else {
            throw ArchiveError(.logic, "compress requires at least one source")
        }
        for src in spec.sources where !fm.fileExists(atPath: src.path) {
            throw ArchiveError(.external, "Source not found: \(src.lastPathComponent)", path: src.path)
        }
        let options = spec.archiveOptions ?? ArchiveOptions()
        let isTarGz = options.format.lowercased() == "tar.gz"
        let ext = isTarGz ? "tar.gz" : "zip"

        // Archive entries carry bare names, so two sources with one name (in any case) would overwrite each other on extraction
        var taken = Set<String>()
        for src in spec.sources where !taken.insert(src.lastPathComponent.lowercased()).inserted {
            throw ArchiveError(.logic, "Selected items share the name \(src.lastPathComponent)", path: src.path)
        }

        // The archive lands next to the first source, unless a destination is given
        let sourcesParent = spec.sources[0].deletingLastPathComponent()
        let outputDir = spec.destination ?? sourcesParent
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: outputDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw ArchiveError(.external, "Output folder unavailable: \(outputDir.lastPathComponent)", path: outputDir.path)
        }

        // Archive base name: explicit newName first; single source uses its extensionless name; multiple sources use the first source's parent name (falling back to Archive)
        let baseName: String
        if let n = spec.newName, !n.isEmpty {
            baseName = n
        } else if spec.sources.count == 1 {
            baseName = spec.sources[0].deletingPathExtension().lastPathComponent
        } else {
            let parentName = sourcesParent.lastPathComponent
            baseName = (parentName.isEmpty || parentName == "/") ? "Archive" : parentName
        }
        let finalName = uniqueArchiveName(base: baseName, ext: ext, in: outputDir)

        let inputBytes = spec.sources.reduce(Int64(0)) { $0 + Self.treeSize($1) }
        context.report(.scanTotals(files: 1, bytes: inputBytes))
        context.report(.progress(filesDone: 0, bytesDone: 0, currentPath: finalName))

        // Staging directory (hidden inside the target directory, same volume); output lands here first, then moves out atomically on success
        let staging = outputDir.appendingPathComponent(".nspace-archive-\(UUID().uuidString)")
        try Self.makeDir(staging)
        defer { try? fm.removeItem(at: staging) }
        let stagedArchive = staging.appendingPathComponent(finalName)

        let folders = Self.groupedByFolder(spec.sources)
        let level = compression().level
        // Each -C applies to the names after it, and names stay relative to their own folder
        let tarSources = folders.flatMap { ["-C", $0.url.path] + $0.names }
        do {
            if let password = options.password, !password.isEmpty {
                // tar, not zip: zip offers only the old ZipCrypto, which is easy to break. Resource forks would add ._ entries.
                let settings = "zip:encryption=aes256,zip:compression-level=\(level)"
                let args = ["--format=zip", "--no-mac-metadata", "--options", settings, "-cf", stagedArchive.path]
                try await runWithPassword(Tools.tar, args + tarSources, password: password, archive: stagedArchive)
            } else if isTarGz {
                let args = ["--options", "gzip:compression-level=\(level)", "-czf", stagedArchive.path]
                try await runArchiveTool(Tools.tar, args + tarSources)
            } else {
                // zip has no -C: one run per folder, each adding to the same archive.
                // cwd = the folder → relative paths inside the archive (no absolute prefix)
                for folder in folders {
                    try await runArchiveTool(Tools.zip, ["-r", "-q", "-\(level)", stagedArchive.path] + folder.names, cwd: folder.url)
                }
            }
        } catch is CancellationError {
            throw CancellationError()   // defer cleans up the staging directory (including zip's zi* temp files); the final name never appeared
        }

        // Success: move the archive to its final location (re-check the unique name before moving, in case something concurrent took it)
        let landedName = uniqueArchiveName(base: baseName, ext: ext, in: outputDir)
        let landed = outputDir.appendingPathComponent(landedName)
        do {
            try fm.moveItem(at: stagedArchive, to: landed)
        } catch {
            throw ArchiveError(.external, "Could not save archive: \(error.localizedDescription)", path: landed.path)
        }
        // Progress uses "input bytes processed" as numerator and denominator (Process has no fine granularity, so it reaches 100% after compression); the archive itself is in createdURLs
        context.report(.progress(filesDone: 1, bytesDone: inputBytes, currentPath: landedName))
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: inputBytes,
                                duration: Date().timeIntervalSince(started), createdURLs: [landed])
    }

    // MARK: Extract

    func extract(_ spec: LocalOperation, context: NodeContext, started: Date) async throws -> OperationReceipt {
        let fm = FileManager.default
        guard !spec.sources.isEmpty else {
            throw ArchiveError(.logic, "extract requires at least one source")
        }
        let options = spec.archiveOptions ?? ArchiveOptions()

        // Pre-check: all sources exist and have a recognized format (otherwise logic: the caller should not dispatch unsupported types)
        for src in spec.sources {
            guard fm.fileExists(atPath: src.path) else {
                throw ArchiveError(.external, "Archive not found: \(src.lastPathComponent)", path: src.path)
            }
            guard ArchiveFormat.detect(src) != nil else {
                throw ArchiveError(.logic, "Unrecognized archive format: \(src.lastPathComponent)", path: src.path)
            }
        }

        let totalBytes = spec.sources.reduce(Int64(0)) { $0 + Self.fileSize($1) }
        context.report(.scanTotals(files: spec.sources.count, bytes: totalBytes))

        var created: [URL] = []
        var done = 0
        var bytesDone: Int64 = 0
        for src in spec.sources {
            context.report(.progress(filesDone: done, bytesDone: bytesDone, currentPath: src.lastPathComponent))
            let landed = try await extractOne(src, options: options, context: context)
            created.append(contentsOf: landed)
            done += 1
            bytesDone += Self.fileSize(src)
            context.report(.progress(filesDone: done, bytesDone: bytesDone, currentPath: src.lastPathComponent))
        }
        return OperationReceipt(id: context.operationID, filesDone: done, bytesDone: bytesDone,
                                duration: Date().timeIntervalSince(started), createdURLs: created)
    }

    /// Extracts one archive and returns the landed top-level URLs (for UI selection). The staging directory ensures cancel or error leaves nothing half-finished.
    private func extractOne(_ archive: URL, options: ArchiveOptions, context: NodeContext) async throws -> [URL] {
        let fm = FileManager.default
        guard let format = ArchiveFormat.detect(archive) else {
            throw ArchiveError(.logic, "Unrecognized archive format: \(archive.lastPathComponent)", path: archive.path)
        }
        let targetBaseDir = options.extractInto ?? archive.deletingLastPathComponent()
        try Self.makeDir(targetBaseDir)  // extractInto may not exist yet

        let staging = targetBaseDir.appendingPathComponent(".nspace-extract-\(UUID().uuidString)")
        try Self.makeDir(staging)
        var stagingAlive = true
        defer { if stagingAlive { try? fm.removeItem(at: staging) } }

        // Land in the staging directory
        do {
            switch format {
            case .zip:
                if let password = options.password, !password.isEmpty {
                    try await runWithPassword(Tools.tar, ["-xf", archive.path, "-C", staging.path],
                                              password: password, archive: archive)
                } else {
                    try await runArchiveTool(Tools.unzip, ["-o", "-q", archive.path, "-d", staging.path])
                }
            case .tarGz:
                try await runArchiveTool(Tools.tar, ["-xzf", archive.path, "-C", staging.path])
            case .tarBz2:
                try await runArchiveTool(Tools.tar, ["-xjf", archive.path, "-C", staging.path])
            case .tarXz:
                try await runArchiveTool(Tools.tar, ["-xJf", archive.path, "-C", staging.path])
            case .tar:
                try await runArchiveTool(Tools.tar, ["-xf", archive.path, "-C", staging.path])
            case .sevenZip, .rar:
                // tar tells the format from the content. Without -P it refuses paths that leave staging.
                try await runArchiveTool(Tools.tar, ["-xf", archive.path, "-C", staging.path], utf8Locale: true)
            case .gzip, .bzip2, .xz:
                try await extractSingleStream(archive, format: format, into: staging)
            }
        } catch is CancellationError {
            throw CancellationError()   // defer cleans up the staging directory
        }

        // Top-level entries inside staging = what was really extracted (more reliable than a pre-read listing)
        let children = try Self.contents(of: staging)
        let topCount = children.count

        var landed: [URL] = []
        if options.createWrapper && topCount > 1 {
            // Wrapper semantics: more than one top-level entry → create a same-named wrapper folder first (by renaming the whole staging directory to the wrapper)
            let stem = Self.archiveStemName(archive, format: format)
            let wrapperName = uniqueArchiveName(base: stem, ext: "", in: targetBaseDir, exists: Self.itemExists)
            let wrapper = targetBaseDir.appendingPathComponent(wrapperName)
            try Self.move(staging, to: wrapper)
            stagingAlive = false   // staging was renamed to the wrapper, so defer no longer deletes it
            landed = [wrapper]
        } else {
            // Only one entry (or no wrapper wanted) → skip the wrapper; a name already taken goes to the conflict panel
            landed = try await land(children, in: targetBaseDir, staging: staging, context: context,
                                    stagingAlive: &stagingAlive)
        }
        return landed
    }

    /// Single-stream compression (.gz/.bz2/.xz/.Z): extracts to a single output file inside staging (stdout redirected)
    func extractSingleStream(_ archive: URL, format: ArchiveFormat, into staging: URL) async throws {
        let fm = FileManager.default
        let outName = ArchiveFormat.singleStreamOutputName(for: archive)
        let outURL = staging.appendingPathComponent(outName)
        guard fm.createFile(atPath: outURL.path, contents: Data()) else {
            throw ArchiveError(.external, "Could not create extraction output: \(outName)", path: outURL.path)
        }
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }
        switch format {
        case .gzip: try await runArchiveTool(Tools.gunzip, ["-c", archive.path], stdoutTo: handle)
        case .bzip2: try await runArchiveTool(Tools.bunzip2, ["-c", archive.path], stdoutTo: handle)
        case .xz: try await runArchiveTool(Tools.xz, ["-dc", archive.path], stdoutTo: handle)
        default: break
        }
    }

    // MARK: Tool invocation (exit code classification)

    /// Runs an archive tool and classifies its exit code: 0 = success; cancelled = CancellationError; non-zero = external (with stderr summary)
    func runArchiveTool(_ tool: String, _ args: [String], cwd: URL? = nil,
                        stdoutTo: FileHandle? = nil, utf8Locale: Bool = false) async throws {
        let result = try await runTool(tool, args, cwd: cwd, stdoutTo: stdoutTo, utf8Locale: utf8Locale)
        if Task.isCancelled { throw CancellationError() }
        if result.status != 0 {
            let summary = Self.stderrSummary(result.stderr)
            let tail: LocalizedStringResource = summary.isEmpty ? "exit code \(Int(result.status))" : "\(summary)"
            throw ArchiveError(.external, "\(URL(fileURLWithPath: tool).lastPathComponent) failed: \(tail)")
        }
    }

    // MARK: Utilities

    /// Sources per parent folder, in selection order.
    /// Always "./name": a name such as -TTpython3 must not become an option, because zip -T -TT runs a program.
    /// "--" is not enough: with it, both zip and tar still fail the option-like names in ArchiveSafetyTests.
    static func groupedByFolder(_ sources: [URL]) -> [(url: URL, names: [String])] {
        var folders: [(url: URL, names: [String])] = []
        for source in sources {
            let folder = source.deletingLastPathComponent().standardizedFileURL
            let name = "./" + source.lastPathComponent
            if let index = folders.firstIndex(where: { $0.url == folder }) {
                folders[index].names.append(name)
            } else {
                folders.append((folder, [name]))
            }
        }
        return folders
    }

    static func makeDir(_ url: URL) throws {
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        catch { throw ArchiveError(.external, "Could not create folder: \(url.lastPathComponent)", path: url.path) }
    }

    /// Size of one file in bytes (0 on failure)
    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    /// Recursive size in bytes (compression progress denominator; 0 on failure, decorative, must not hurt the main path)
    static func treeSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int64) ?? 0
        }
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let f as URL in e {
                let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if v?.isRegularFile == true { total += Int64(v?.fileSize ?? 0) }
            }
        }
        return total
    }

    /// Archive "stem" (archive suffix removed, original case kept), used to name wrapper folders
    static func archiveStemName(_ url: URL, format: ArchiveFormat) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        let suffixes: [String]
        switch format {
        case .zip: suffixes = [".zip"]
        case .tarGz: suffixes = [".tar.gz", ".tgz"]
        case .tarBz2: suffixes = [".tar.bz2", ".tbz2", ".tbz"]
        case .tarXz: suffixes = [".tar.xz", ".txz"]
        case .tar: suffixes = [".tar"]
        case .gzip: suffixes = [".gz", ".z"]
        case .bzip2: suffixes = [".bz2"]
        case .xz: suffixes = [".xz"]
        case .sevenZip: suffixes = [".7z"]
        case .rar: suffixes = [".rar"]
        }
        for s in suffixes where lower.hasSuffix(s) {
            return String(name.dropLast(s.count))
        }
        return name
    }
}
