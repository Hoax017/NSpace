import Foundation
import NSpaceTestSupport
import Testing

@Suite struct ScratchDefaultsTests {
    @Test func theDomainIsStoredInItsOwnFolderAndGoesAwayWithIt() throws {
        let scratch = try ScratchDefaults()
        defer { scratch.remove() }
        scratch.defaults.set("value", forKey: "key")
        scratch.defaults.synchronize()
        #expect(scratch.defaults.persistentDomain(forName: scratch.name)?.count == 1)
        #expect(FileManager.default.fileExists(atPath: scratch.file.path))
        scratch.remove()
        #expect(scratch.defaults.object(forKey: "key") == nil)
        #expect(!FileManager.default.fileExists(atPath: scratch.directory.path))
    }

    @Test func domainsDoNotSeeEachOtherNorTheStandardOne() throws {
        let one = try ScratchDefaults(), two = try ScratchDefaults()
        defer { one.remove(); two.remove() }
        let key = "scratch-\(UUID().uuidString)"
        one.defaults.set("one", forKey: key)
        #expect(two.defaults.object(forKey: key) == nil)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
        two.defaults.set("two", forKey: key)
        #expect(one.defaults.string(forKey: key) == "one")
    }

    /// Reads the sources rather than counting files in ~/Library/Preferences: another test run on this Mac, perhaps of an
    /// older branch, may be adding files there at the same moment.
    @Test func noTestOpensADomainInTheRealPreferencesFolder() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let allowed: Set<String> = ["ScratchDefaults.swift", "ScratchDefaultsTests.swift"]
        let opensDomain = try NSRegularExpression(pattern: #"suiteName\s*:|addSuite\s*\(|CFPreferencesSet|setPersistentDomain\s*\(|applicationID\s*:(?!\s*scratch\.name\b)"#)
        let walker = try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
        var checked = 0
        var offenders: [String] = []
        for case let file as URL in walker where file.pathExtension == "swift" && !allowed.contains(file.lastPathComponent) {
            checked += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            if opensDomain.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                offenders.append(file.lastPathComponent)
            }
        }
        #expect(checked > 50)
        #expect(offenders == [], "use ScratchDefaults, it leaves no file behind")
    }
}
