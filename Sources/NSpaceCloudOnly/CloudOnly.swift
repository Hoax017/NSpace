import Darwin
import Foundation

// Items whose contents are only in the cloud ("dataless"), and how to read around them. Opening such a file, or listing
// such a folder, makes macOS download it before the call returns. Work nobody asked a download for checks here first.

public enum CloudOnly {
    /// Whether the contents are only in the cloud. Reads the flags of the item itself, which downloads nothing. A link is not followed.
    @Sendable public static func holds(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// Runs `body` so that what it reads on this thread downloads nothing: a file or folder only in the cloud fails with
    /// EDEADLK instead. For blocking work only, since the setting belongs to the thread. See setiopolicy_np(3).
    public static func withoutDownloading<T>(_ body: () throws -> T) rethrows -> T {
        let before = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                           before < 0 ? IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT : before)
        }
        return try body()
    }

    /// For tests: whether this thread may download now
    public static var threadMayDownload: Bool {
        getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) != IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    }
}
