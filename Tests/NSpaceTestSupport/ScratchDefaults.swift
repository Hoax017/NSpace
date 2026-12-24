import Foundation

/// A private preferences domain that leaves nothing in ~/Library/Preferences.
///
/// `removePersistentDomain` empties a domain but cfprefsd keeps its file. A domain whose name is an absolute path is stored
/// at that path instead, so this one lives in its own temporary folder and goes away with it.
public struct ScratchDefaults {
    public let defaults: UserDefaults
    /// Domain name, also valid as a CFPreferences application id
    public let name: String
    public let directory: URL

    public var file: URL { URL(fileURLWithPath: name + ".plist") }

    public init() throws {
        directory = try FaultFixture.tempDir("nspace-defaults")
        name = directory.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: name) else { throw CocoaError(.fileReadUnknown) }
        self.defaults = defaults
    }

    /// Call when the test is over: the domain is emptied first, so cfprefsd has nothing left to write.
    public func remove() {
        defaults.removePersistentDomain(forName: name)
        defaults.synchronize()
        FaultFixture.remove(directory)
    }
}
