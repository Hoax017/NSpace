import Foundation
@testable import NSpaceApp
import NSpaceTestSupport
import Testing

@Suite struct ExternalOpenHistoryTests {
    private let key = "debug.lastExternalOpen"

    @Test func thePathIsNoLongerWritten() throws {
        let writers = try AppSources.all().filter { $0.text.contains("set(") && $0.text.contains("forKey: \"\(key)\"") }
        #expect(writers.map(\.name) == [])
    }

    @Test func theAppClearsWhatOlderVersionsStored() throws {
        let delegate = try #require(try AppSources.all().first { $0.name == "AppDelegate.swift" })
        #expect(delegate.text.contains("ExternalOpenHistory.purgeStoredPath(from: .standard)"))
    }

    @Test func purgingRemovesThePathAndNothingElse() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        let defaults = scratch.defaults
        defaults.set("1|/Users/someone/private.txt", forKey: key)
        defaults.set("kept", forKey: "other")
        ExternalOpenHistory.purgeStoredPath(from: defaults)
        #expect(defaults.object(forKey: key) == nil)
        #expect(defaults.string(forKey: "other") == "kept")
    }
}
