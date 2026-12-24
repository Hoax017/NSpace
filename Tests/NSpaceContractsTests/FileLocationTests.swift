import Foundation
import NSpaceContracts
import Testing

private let connection = ConnectionID()

private func remote(_ names: String...) throws -> RemoteLocation {
    try names.reduce(RemoteLocation(connection: connection)) { $0.appending(try #require(RemoteName($1))) }
}

@Suite struct RemoteNameTests {
    @Test(arguments: ["", ".", "..", "/", "../evil", "a/b", "/etc", "a\0b", "/\u{301}"])
    func aNameThatIsNotOnePathComponentIsRefused(_ text: String) {
        #expect(RemoteName(text) == nil)
        let safe = RemoteName(sanitizing: text)
        #expect(RemoteName(safe.value) != nil)
    }

    @Test(arguments: ["a", "...", ".hidden", "a\\b", "line\nbreak", " ", "~", "é", "a:b"])
    func unusualButHarmlessNamesAreKeptAsTheyAre(_ text: String) {
        #expect(RemoteName(text)?.value == text)
        #expect(RemoteName(sanitizing: text).value == text)
    }

    @Test func twoSpellingsOfAnAccentAreTwoNames() throws {
        let composed = try #require(RemoteName("\u{E9}")), decomposed = try #require(RemoteName("e\u{301}"))
        #expect(composed.value == decomposed.value)
        #expect(composed != decomposed)
        #expect(Set([composed, decomposed]).count == 2)
    }

    @Test func deceptiveCharactersAreVisibleOnScreenAndGoneOnDisk() throws {
        let name = try #require(RemoteName("a\u{202E}fdp.exe\r\n"))
        #expect(name.display == "a\u{FFFD}fdp.exe\u{FFFD}\u{FFFD}")
        #expect(name.local == "a_fdp.exe__")
        #expect(RemoteName("👨‍👩‍👧.txt")?.display == "👨‍👩‍👧.txt")
    }

    @Test func aLongNameFitsOnDiskAndKeepsItsExtension() throws {
        let long = try #require(RemoteName(String(repeating: "é", count: 300) + ".tiff"))
        #expect(long.local.utf8.count <= 255)
        #expect(long.local.hasSuffix("é.tiff"))
        let giant = try #require(RemoteName("a" + String(repeating: "\u{301}", count: 300)))
        #expect(giant.local == "_")
    }

    @Test func decodingChecksTheNameAgain() {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RemoteName.self, from: Data(#""../evil""#.utf8)) }
    }
}

@Suite struct FileLocationTests {
    @Test func aRemotePathIsNeverALocalOne() throws {
        let hosts = FileLocation.remote(try remote("etc", "hosts"))
        let local = try #require(FileLocation(fileURL: URL(fileURLWithPath: "/etc/hosts")))
        #expect(hosts != local)
        #expect(hosts.localURL == nil)
        #expect(local.localURL?.path == "/etc/hosts")
        #expect(!(hosts.remote?.overlapKey.hasPrefix("/") ?? true))
    }

    @Test(arguments: ["https://example.com/etc/hosts", "sftp://example.com/etc", "file://server/share/file", "relative"])
    func onlyAFileOnThisMacBecomesLocal(_ text: String) throws {
        #expect(FileLocation(fileURL: try #require(URL(string: text))) == nil)
    }

    @Test func spellingsOfOneLocalPathAreEqual() throws {
        let plain = try #require(FileLocation(fileURL: URL(fileURLWithPath: "/a/b")))
        let folder = try #require(FileLocation(fileURL: URL(fileURLWithPath: "/a/./c/../b/", isDirectory: true)))
        #expect(plain == folder)
        #expect(plain.hashValue == folder.hashValue)
    }

    @Test func parentsEndAtTheRoot() throws {
        let file = FileLocation.remote(try remote("a", "b"))
        #expect(file.parent == .remote(try remote("a")))
        #expect(file.parent?.parent == .remote(try remote()))
        #expect(file.parent?.parent?.parent == nil)
        #expect(FileLocation(fileURL: URL(fileURLWithPath: "/a"))?.parent?.localURL?.path == "/")
        #expect(FileLocation(fileURL: URL(fileURLWithPath: "/"))?.parent == nil)
    }

    @Test func itemsOfOneNameDifferByID() throws {
        let name = try #require(RemoteName("report")), root = RemoteLocation(connection: connection)
        let first = root.appending(name, id: ItemID(rawValue: "1")), second = root.appending(name, id: ItemID(rawValue: "2"))
        #expect(first != second)
        #expect(first != root.appending(name))
        // They may be the same place for a lock, which only makes one wait
        #expect(first.overlapKey == second.overlapKey)
    }

    @Test func overlapFoldsCaseAndStopsAtWholeNames() throws {
        #expect(try remote("Docs", "a").mayOverlap(folder: remote("docs")))
        #expect(try remote("docs").mayOverlap(folder: remote("docs")))
        #expect(try !remote("docs2").mayOverlap(folder: remote("docs")))
        #expect(try !remote("docs").mayOverlap(folder: remote("docs", "a")))
        #expect(try remote("docs", "\u{301}x").mayOverlap(folder: remote("docs")))
        #expect(try !remote("docs").mayOverlap(folder: RemoteLocation(connection: ConnectionID())))
    }

    @Test func locationsSurviveBeingSaved() throws {
        let id = ItemID(rawValue: "0B-x")
        let locations = [try #require(FileLocation(fileURL: URL(fileURLWithPath: "/a b/é"))), .remote(try remote()),
                         .remote(try remote("a").appending(#require(RemoteName("b\nc")), id: id))]
        let decoded = try JSONDecoder().decode([FileLocation].self, from: JSONEncoder().encode(locations))
        #expect(decoded == locations)
        #expect(decoded[2].remote?.components.last?.id == id)
    }

    @Test(arguments: [#"{"local":"relative"}"#, #"{"local":""}"#, #"{}"#,
                      #"{"remote":{"connection":"9F0B5C1E-7A53-4C0C-8C47-0F4B7E1B2A10","components":[{"name":".."}]}}"#])
    func aDamagedLocationIsRefused(_ json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(FileLocation.self, from: Data(json.utf8)) }
    }
}

@Suite struct ProviderVocabularyTests {
    @Test func anUnknownOutcomeIsNeverRepeatedBlindly() {
        for code in FileSystemError.Code.allCases {
            let known = FileSystemError(code), unknown = FileSystemError(code, effect: .unknown)
            #expect(!known.localizedDescription.isEmpty)
            if case .repeatRequest = unknown.retryAdvice { Issue.record("\(code) would be repeated") }
            if known.errorClass == .transient, code != .cursorExpired { #expect(known.retryAdvice == .repeatRequest(after: nil)) }
        }
        #expect(FileSystemError(.throttled, retryAfter: .seconds(5)).retryAdvice == .repeatRequest(after: .seconds(5)))
        #expect(FileSystemError(.changed).retryAdvice == .afterUserAction)
    }

    @Test func serverTextIsCutAndCleaned() {
        let error = FileSystemError(.serverFailure, detail: "550 a/b\u{1B}[2J" + String(repeating: "x", count: 1000))
        #expect(error.detail?.hasPrefix("550 a/b\u{FFFD}[2J") == true)
        #expect(error.detail?.count == 300)
    }

    @Test func nameRulesFindTheFirstProblem() throws {
        let rules = NameRules(forbiddenCharacters: [":"], reservedNames: ["con"], allowsTrailingDotOrSpace: false, maxNameBytes: 5)
        func problem(_ name: String) throws -> NameRules.Problem? { rules.problem(with: try #require(RemoteName(name))) }
        #expect(try problem("a:b") == .forbiddenCharacter(":"))
        #expect(try problem("a:\u{301}") == .forbiddenCharacter(":"))
        #expect(try problem("CON.t") == .reserved)
        #expect(try problem("cone") == nil)
        #expect(try problem("a.") == .trailingDotOrSpace)
        #expect(try problem("ééé") == .tooLong)
        #expect(NameRules().problem(with: try #require(RemoteName("a:b."))) == nil)
    }

    @Test func aSecretDoesNotPrint() {
        let secret = Secret("hunter2")
        var dumped = ""
        dump(secret, to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), dumped, "\([secret])"] { #expect(!text.contains("hunter2")) }
        #expect(secret.reveal() == Data("hunter2".utf8))
    }

    @Test func aRangeIsNeverNegative() {
        #expect(ByteRange(offset: -5, length: -1) == ByteRange(offset: 0, length: 0))
    }
}
