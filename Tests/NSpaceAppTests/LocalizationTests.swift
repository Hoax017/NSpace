import Foundation
import NSpaceTestSupport
import Testing
@testable import NSpaceApp

// Localization (L68). en is the reference: every other language in Resources must hold exactly its keys, with format
// specifiers that take the same arguments, or String(format:) reads the wrong argument and can crash. The tables are
// read from the repository, since the test bundle carries none. Texts that count something are in Localizable.stringsdict.

private let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let resources = root.appendingPathComponent("Resources")

/// The languages shipped besides English
private func otherLanguages() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: resources.path)
        .filter { $0.hasSuffix(".lproj") && $0 != "en.lproj" }
        .map { String($0.dropLast(".lproj".count)) }
        .sorted()
}

private func table(_ url: URL) throws -> [String: String] {
    try #require(NSDictionary(contentsOf: url) as? [String: String], "\(url.lastPathComponent) does not parse")
}

private func plist(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
}

/// One entry of Localizable.stringsdict: a format naming its counts as `%1$#@items@`, and the plural forms of each count
private struct PluralEntry {
    struct Count {
        let type: String
        let forms: [String: String]
    }
    let format: String
    let counts: [String: Count]

    private static let reference = try! NSRegularExpression(pattern: #"%([1-9][0-9]*)\$#@([A-Za-z]+)@"#)

    /// The counts the format names, by argument position
    var positions: [Int: String] {
        var found: [Int: String] = [:]
        for match in Self.reference.matches(in: format, range: NSRange(format.startIndex..., in: format)) {
            found[Int(format[Range(match.range(at: 1), in: format)!])!] = String(format[Range(match.range(at: 2), in: format)!])
        }
        return found
    }

    /// The same text as a plain format, with every count reading its number directly
    var plainFormat: String {
        positions.reduce(format) { text, item in
            text.replacingOccurrences(of: "%\(item.key)$#@\(item.value)@", with: "%\(item.key)$\(counts[item.value]?.type ?? "?")")
        }
    }

    /// Every text a reader can see a piece of
    var texts: [String] { [format] + counts.values.flatMap(\.forms.values) }
}

private func plurals(_ language: String) throws -> [String: PluralEntry] {
    let raw = try plist(resources.appendingPathComponent("\(language).lproj/Localizable.stringsdict"))
    return try raw.mapValues { value in
        var entry = try #require(value as? [String: Any])
        let named = entry.removeValue(forKey: "NSStringLocalizedFormatKey") as? String
        let format = try #require(named)
        return PluralEntry(format: format, counts: try entry.mapValues { value in
            var count = try #require(value as? [String: String])
            let rule = count.removeValue(forKey: "NSStringFormatSpecTypeKey")
            #expect(rule == "NSStringPluralRuleType")
            let type = count.removeValue(forKey: "NSStringFormatValueTypeKey")
            return PluralEntry.Count(type: try #require(type), forms: count)
        })
    }
}

/// Keys written more than once in a strings file: the parser keeps the last one silently
private func duplicateKeys(_ url: URL) throws -> [String] {
    let text = try String(contentsOf: url, encoding: .utf8)
    let key = try NSRegularExpression(pattern: #"^\s*"((?:[^"\\]|\\.)*)"\s*="#, options: .anchorsMatchLines)
    var seen = Set<String>(), twice = [String]()
    for match in key.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        let name = String(text[Range(match.range(at: 1), in: text)!])
        if !seen.insert(name).inserted { twice.append(name) }
    }
    return twice
}

/// The arguments a format string reads, by position: `%@ %d` and `%2$d %1$@` read the same two
enum FormatArguments {
    private static let specifier = try! NSRegularExpression(
        pattern: #"%(?:([1-9][0-9]*)\$)?[-+ 0#']*[0-9]*(?:\.[0-9]+)?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGaAcCsSp%])"#)

    /// Position → conversion (length modifier included: %d and %ld differ in size), or why the string is unusable
    static func of(_ format: String) -> Result<[Int: String], FormatProblem> {
        var arguments: [Int: String] = [:]
        var next = 1, positional = false, sequential = false
        for match in specifier.matches(in: format, range: NSRange(format.startIndex..., in: format)) {
            let conversion = String(format[Range(match.range(at: 3), in: format)!])
            if conversion == "%" { continue }
            let length = Range(match.range(at: 2), in: format).map { String(format[$0]) } ?? ""
            let position: Int
            if let explicit = Range(match.range(at: 1), in: format) {
                positional = true
                position = Int(format[explicit])!
            } else {
                sequential = true
                position = next
                next += 1
            }
            if positional && sequential { return .failure(.mixed) }
            let type = length + conversion
            if let earlier = arguments[position], earlier != type { return .failure(.conflict(position)) }
            arguments[position] = type
        }
        if let highest = arguments.keys.max(), highest != arguments.count { return .failure(.gap) }
        return .success(arguments)
    }
}

enum FormatProblem: Error, Equatable {
    /// `%1$@` and `%d` in one string
    case mixed
    /// One position read as two types
    case conflict(Int)
    /// `%2$@` with no `%1$`
    case gap
}

@Suite struct FormatArgumentsTests {
    @Test func reorderedPositionsReadTheSameArguments() throws {
        #expect(try FormatArguments.of("%@ (%d%%)").get() == [1: "@", 2: "d"])
        #expect(try FormatArguments.of("%2$d sur %1$@").get() == [1: "@", 2: "d"])
        #expect(try FormatArguments.of("%ld éléments").get() == [1: "ld"])
        #expect(try FormatArguments.of("100 %% sans argument").get() == [:])
    }

    @Test func unusableFormatsAreCaught() {
        #expect(FormatArguments.of("%1$@ et %d") == .failure(.mixed))
        #expect(FormatArguments.of("%2$@") == .failure(.gap))
        #expect(FormatArguments.of("%1$@ %1$d") == .failure(.conflict(1)))
    }

    @Test func aDifferentLengthIsADifferentArgument() throws {
        #expect(FormatArguments.of("%d") != FormatArguments.of("%ld"))
    }
}

@Suite struct LocalizationTests {
    @Test func everyLanguageHasExactlyTheEnglishKeys() throws {
        let english = try table(resources.appendingPathComponent("en.lproj/Localizable.strings"))
        let englishPlurals = try plurals("en")
        #expect(english.count > 900)
        #expect(englishPlurals.count > 50)
        #expect(Set(english.keys).isDisjoint(with: englishPlurals.keys), "a key belongs to one table")
        let languages = try otherLanguages()
        #expect(languages.contains("fr"))
        for language in languages {
            let other = try table(resources.appendingPathComponent("\(language).lproj/Localizable.strings"))
            let missing = Set(english.keys).subtracting(other.keys).sorted()
            let extra = Set(other.keys).subtracting(english.keys).sorted()
            #expect(missing.isEmpty, "\(language) lacks \(missing)")
            #expect(extra.isEmpty, "\(language) has keys English does not: \(extra)")
            let unmatched = Set(englishPlurals.keys).symmetricDifference(try plurals(language).keys).sorted()
            #expect(unmatched.isEmpty, "\(language) and English differ on the plural keys \(unmatched)")
        }
    }

    @Test func noStringsFileRepeatsAKey() throws {
        for language in try ["en"] + otherLanguages() {
            let url = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            let twice = try duplicateKeys(url)
            #expect(twice.isEmpty, "\(language): \(twice)")
        }
    }

    @Test func translationsTakeTheSameFormatArguments() throws {
        let english = try table(resources.appendingPathComponent("en.lproj/Localizable.strings"))
        for (key, value) in english {
            #expect(throws: Never.self, "en \(key)") { try FormatArguments.of(value).get() }
        }
        for language in try otherLanguages() {
            let other = try table(resources.appendingPathComponent("\(language).lproj/Localizable.strings"))
            for (key, value) in other {
                guard let reference = english[key] else { continue }
                let expected = FormatArguments.of(reference)
                let found = FormatArguments.of(value)
                #expect(found == expected, "\(language) \(key): \(value)")
            }
            let englishPlurals = try plurals("en")
            for (key, entry) in try plurals(language) {
                guard let reference = englishPlurals[key] else { continue }
                let expected = try FormatArguments.of(reference.plainFormat).get()
                #expect(FormatArguments.of(entry.plainFormat) == .success(expected), "\(language) \(key): \(entry.format)")
            }
        }
    }

    /// French typography: a no-break space before : ; ! ? and inside « », the ellipsis character, the typographic apostrophe
    @Test func frenchFollowsFrenchTypography() throws {
        let french = try table(resources.appendingPathComponent("fr.lproj/Localizable.strings"))
        let infoPlist = try table(resources.appendingPathComponent("fr.lproj/InfoPlist.strings"))
        let services = try table(resources.appendingPathComponent("fr.lproj/ServicesMenu.strings"))
        let breakingSpace = try NSRegularExpression(pattern: #" [:;!?»]|« |\p{L}[:!?](?:\s|$)"#)
        let single = [french, infoPlist, services].flatMap { $0.map { ($0.key, $0.value) } }
        let counted = try plurals("fr").flatMap { key, entry in entry.texts.map { (key, $0) } }
        for (key, value) in single + counted {
            let range = NSRange(value.startIndex..., in: value)
            #expect(breakingSpace.firstMatch(in: value, range: range) == nil, "\(key): \(value)")
            #expect(!value.contains("..."), "\(key) uses three dots, not …")
            #expect(!value.contains("'"), "\(key) uses ' rather than ’")
            #expect(!value.contains("“") && !value.contains("”"), "\(key) uses English quotes rather than « »")
        }
    }

    @Test func theAppBundleDeclaresItsLanguages() throws {
        let info = try plist(root.appendingPathComponent("Support/Info.plist"))
        #expect(info["CFBundleDevelopmentRegion"] as? String == "en")
        #expect(info["CFBundleLocalizations"] as? [String] == ["en"] + (try otherLanguages()))
    }

    /// InfoPlist.strings may only name keys Info.plist has (or a document type name), and must cover every usage description
    @Test func infoPlistTextsAreTranslated() throws {
        let info = try plist(root.appendingPathComponent("Support/Info.plist"))
        let typeNames = (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).compactMap { $0["CFBundleTypeName"] as? String }
        let known = Set(info.keys).union(typeNames)
        let usage = Set(info.keys.filter { $0.hasSuffix("UsageDescription") })
        #expect(!usage.isEmpty)
        for language in try otherLanguages() {
            let strings = try table(resources.appendingPathComponent("\(language).lproj/InfoPlist.strings"))
            #expect(Set(strings.keys).subtracting(known).isEmpty, "\(language) names unknown keys")
            #expect(usage.subtracting(strings.keys).isEmpty, "\(language) lacks \(usage.subtracting(strings.keys).sorted())")
            #expect(Set(typeNames).subtracting(strings.keys).isEmpty, "\(language) lacks a document type name")
        }
    }

    /// ServicesMenu.strings is keyed by the English menu title of each NSServices entry
    @Test func servicesMenuTitlesAreTranslated() throws {
        let info = try plist(root.appendingPathComponent("Support/Info.plist"))
        let titles = Set((info["NSServices"] as? [[String: Any]] ?? []).compactMap { ($0["NSMenuItem"] as? [String: String])?["default"] })
        #expect(titles.count == 4)
        for language in try otherLanguages() {
            let strings = try table(resources.appendingPathComponent("\(language).lproj/ServicesMenu.strings"))
            #expect(Set(strings.keys) == titles, "\(language)")
            #expect(strings.values.allSatisfy { $0.contains("NSpace") }, "\(language): each title names the app")
        }
    }

    @Test func everyExtensionIsNamedInEveryLanguage() throws {
        let extensions = root.appendingPathComponent("Support/Extensions")
        let folders = try FileManager.default.contentsOfDirectory(atPath: extensions.path).filter { !$0.hasPrefix(".") }
        #expect(folders.count == 2)
        for folder in folders {
            let base = extensions.appendingPathComponent(folder)
            let info = try plist(base.appendingPathComponent("Info.plist"))
            #expect(info["CFBundleDevelopmentRegion"] as? String == "en", "\(folder)")
            #expect(info["CFBundleLocalizations"] as? [String] == ["en"] + (try otherLanguages()), "\(folder)")
            for language in try otherLanguages() {
                let strings = try table(base.appendingPathComponent("\(language).lproj/InfoPlist.strings"))
                let name = try #require(strings["CFBundleDisplayName"], "\(folder) \(language)")
                #expect(name != info["CFBundleDisplayName"] as? String, "\(folder) \(language) is not translated")
            }
        }
    }

    @Test func theBuildShipsEveryLanguage() throws {
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        #expect(script.contains("for LPROJ in Resources/*.lproj"))
        #expect(!script.contains("cp -R Resources/en.lproj"))
        #expect(script.contains(#""$LPROJ"/Localizable.stringsdict"#), "the extensions need the plurals too")
    }
}

/// Plurals: "1 item", "2 items", and in French "0 élément"
@Suite struct PluralTests {
    /// The CLDR forms a count can take in each language. A new language must be added here before it can ship.
    private static let requiredForms: [String: Set<String>] = ["en": ["one", "other"], "fr": ["one", "other"]]

    /// Numbers that change no word next to them, in any language. Everything else that prints a number belongs in Localizable.stringsdict.
    private static let plainNumbers: Set<String> = [
        "group.year", "batch.progress", "inspector.pixels", "tasks.atOnce", "tasks.status.running", "tasks.status.waiting",
        "tasks.status.withPercent",
        "sync.summary",                                                         // verbs in the infinitive, no noun
        "search.truncated", "extension.stash.tooMany", "share.tooMany",         // fixed limits, far above 1
        "exit code %lld", "Keychain: error %lld", "The system random generator failed (%lld).",
        "There is no pane %lld; this window has %lld.",
    ]

    private static func languages() throws -> [String] { try ["en"] + otherLanguages() }

    @Test func everyCountHasEveryFormItsLanguageNeeds() throws {
        for language in try Self.languages() {
            let required = try #require(Self.requiredForms[language], "say which plural forms \(language) needs")
            for (key, entry) in try plurals(language) {
                #expect(!entry.counts.isEmpty, "\(language) \(key) counts nothing")
                #expect(Set(entry.positions.values) == Set(entry.counts.keys), "\(language) \(key): \(entry.format)")
                #expect(entry.positions.count == entry.counts.count, "\(language) \(key) names a count twice")
                for (name, count) in entry.counts {
                    #expect(Set(count.forms.keys) == required, "\(language) \(key) \(name)")
                    for (form, text) in count.forms {
                        #expect(FormatArguments.of(text) == .success([1: count.type]), "\(language) \(key) \(name) \(form): \(text)")
                    }
                }
            }
        }
    }

    @Test func aTextThatPrintsANumberHasPlurals() throws {
        var printing: Set<String> = []
        for language in try Self.languages() {
            for (key, value) in try table(resources.appendingPathComponent("\(language).lproj/Localizable.strings")) {
                let types = try FormatArguments.of(value).get().values
                if types.contains(where: { "dDiuU".contains($0.last!) }) { printing.insert(key) }
            }
        }
        let missing = printing.subtracting(Self.plainNumbers).sorted()
        #expect(missing.isEmpty, "move to Localizable.stringsdict: \(missing)")
        #expect(Self.plainNumbers.subtracting(printing).isEmpty, "no longer printing a number")
    }

    @Test func noPluralKeyIsRepeated() throws {
        for language in try Self.languages() {
            let url = resources.appendingPathComponent("\(language).lproj/Localizable.stringsdict")
            let keys = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("\t<key>") }
            #expect(keys.count == Set(keys).count, "\(language)")
            #expect(keys.count == (try plurals(language).count), "\(language): one tab before each key")
        }
    }

    /// Through L10n's lookup and the system's own rules. The app formats without a locale and gets the rule of the language it
    /// runs in; the test process runs in English, so the language is named here.
    @Test func theSystemPicksTheRightForm() throws {
        for language in try Self.languages() {
            let bundle = try #require(Bundle(path: resources.appendingPathComponent("\(language).lproj").path))
            for (key, entry) in try plurals(language) {
                let types = try FormatArguments.of(entry.plainFormat).get()
                for number in [0, 1, 2, 5] {
                    let singular = language == "fr" ? number < 2 : number == 1
                    let arguments: [any CVarArg] = types.sorted { $0.key < $1.key }.map { $0.value == "@" ? "x" as any CVarArg : number as any CVarArg }
                    var expected = entry.positions.reduce(entry.format) { text, item in
                        let form = entry.counts[item.value]?.forms[singular ? "one" : "other"] ?? "?"
                        return text.replacingOccurrences(of: "%\(item.key)$#@\(item.value)@", with: String(format: form, number))
                    }
                    for (position, type) in types where type == "@" {
                        expected = expected.replacingOccurrences(of: "%\(position)$@", with: "x")
                    }
                    let shown = String(format: L10n.lookup(key, in: bundle, fallback: nil), locale: Locale(identifier: language), arguments: arguments)
                    #expect(shown == expected, "\(language) \(key)")
                }
            }
        }
    }
}

/// Messages of the pods and the kernel: each is keyed by its English text, which the code holds
@Suite struct PodMessageTests {
    /// Text in the pods that is not a message: scripts, names on disk, tool output, developer notes
    private static let notMessages: Set<String> = [
        "%@ %@", "%@ %@%@", "%@ %@.%@",                                             // numbered file names
        "untitled folder", "Library/Application Support/NSpace", "NSpace archive passwords",
        "NSpace connection",                                                        // names the item in Keychain Access
        "All Photos",                                                               // the app shows its own title for this album
        "%K CONTAINS[cd] %@",                                                       // Spotlight predicate
        " link to ", "Enter passphrase:", "incorrect passphrase", "tar: Error exit delayed",    // read from tar
        "Enter passphrase for key '", "HOST IDENTIFICATION HAS CHANGED", "REVOKED HOST KEY", "is revoked", "marked as revoked",  // read from ssh
        "Host key verification failed", "host key is known for", "strict checking", "has changed and you have requested strict checking",
        "Permission denied (", "Too many authentication failures", "No more authentication methods", "subsystem request failed",
        "Could not resolve hostname", "Can't assign requested address", "Connection refused", "Connection closed", "Connection reset",
        "Broken pipe", "Host is down", "Network is down", "Network is unreachable", "No route to host", "timed out", "not responding",
        "no such file", "permission denied", "bad message", "operation unsupported",    // what OpenSSH calls its SFTP errors
        "AUTH TLS", "MLST type;size;modify;",                                       // commands of FTP
        "too many", "max clients", "already connected", "connection limit",         // read from an FTP server
        "not found", "does not exist", "doesn't exist", "cannot find the",
        "%@ %@ %@", "Include %@", "SFTP %@",                                        // lines for ssh, and a protocol version
        "on run argv", "set theComment to item 1 of argv", "tell application \"Finder\"", "repeat with thePath in rest of argv",
        "set comment of (POSIX file (thePath as text) as alias) to theComment", "end repeat", "end tell", "end run",
        "HTTP %@", "EEE, dd MMM yyyy HH:mm:ss zzz",                                 // WebDAV: a status, and the date format of HTTP
        "<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">",    // S3: two requests, and the header with the signature
        "<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>",
        "AWS4-HMAC-SHA256 Credential=%@/%@, SignedHeaders=%@, Signature=%@",
        " 2>/dev/null || { printf '\\036%s folder\\n' %@; exit 126; }nset --", "( eval \"$nspace_command\" ) </dev/nullnprintf '\\036%s end %s\\n' %@ \"$?\"n%@n",    // RemoteCommands: lines for sh
        ") break;; esac; s=$s$l$n; done; eval ", "); n=${n%x}; s=; while :; do IFS= read -r l || exit 125; ", "case $l in ",
        "exec /bin/sh -c 'echo nspace%@x$((%@+%@)); IFS= read -r l && eval \"$l\"'", "nif [ -n \"$h\" ]; then LC_ALL=$o; else unset LC_ALL; finunset h o n l sn",
        "request failed on channel", "not a terminal", "not to a terminal", "not from a terminal", "not a tty", "terminal is required",      // read from ssh and from programs without a terminal
        "opening terminal", "term environment variable", "tty get", "no tty present", "connected to a terminal",
        "not a setting value",                                                      // decoding detail, replaced by a message
        "merge = recursive union; a same-named source file replaces a target file; same-named subfolders recurse; a file and a folder of the same name are both kept",
    ]

    /// The string literals of a Swift source, nested ones included, with every interpolation written `%@`
    static func literals(_ source: String) -> [String] {
        let text = Array(source)
        var found: [String] = [], i = 0
        func literal() -> String {
            var out = ""
            i += 1
            while i < text.count, text[i] != "\"", text[i] != "\n" {
                guard text[i] == "\\", i + 1 < text.count else { out.append(text[i]); i += 1; continue }
                i += 1
                if text[i] == "(" {
                    var depth = 0
                    repeat {
                        if text[i] == "\"" { found.append(literal()); continue }
                        if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                        i += 1
                    } while depth > 0 && i < text.count
                    out += "%@"
                } else {
                    out.append(text[i]); i += 1
                }
            }
            i += 1
            return out
        }
        while i < text.count {
            if text[i] == "/", i + 1 < text.count, text[i + 1] == "/" {
                while i < text.count, text[i] != "\n" { i += 1 }
            } else if text[i] == "\"" {
                found.append(literal())
            } else {
                i += 1
            }
        }
        return found
    }

    private static func isProse(_ text: String) -> Bool { text.contains(/[A-Za-z@,)”"]:? [A-Za-z%(“"]/) }

    private static func sources() throws -> [String] {
        try ["Sources/Pods", "Sources/NSpaceKernel", "Sources/NSpaceWeb", "Sources/NSpaceSSH"].flatMap { folder in
            let base = root.appendingPathComponent(folder)
            return try FileManager.default.subpathsOfDirectory(atPath: base.path).filter { $0.hasSuffix(".swift") }
                .map { try String(contentsOf: base.appendingPathComponent($0), encoding: .utf8) }
        }
    }

    @Test func literalsAreRead() {
        let source = #"""
        throw E("Could not read \(name.isEmpty ? "it (all)" : name): \(reason)")  // not "this one"
        let quoted = "\"\(name)\" is gone"
        """#
        #expect(Self.literals(source) == ["it (all)", "Could not read %@: %@", "\"%@\" is gone"])
    }

    @Test func everyMessageIsInTheTables() throws {
        let strings = try table(resources.appendingPathComponent("en.lproj/Localizable.strings"))
        // Keys of the app's own texts are dotted names, without a space
        let keys = Set((Array(strings.keys) + (try plurals("en").keys)).filter { $0.contains(" ") }
            .map { $0.replacingOccurrences(of: "%lld", with: "%@") })
        let written = Set(try Self.sources().flatMap(Self.literals))
        let missing = written.filter(Self.isProse).subtracting(keys).subtracting(Self.notMessages).sorted()
        #expect(missing.isEmpty, "add to Localizable.strings in every language: \(missing)")
        #expect(keys.subtracting(written).isEmpty, "no pod says \(keys.subtracting(written).sorted())")
        #expect(Self.notMessages.subtracting(written).isEmpty)
        for (key, value) in strings where key.contains(" ") { #expect(value == key, "the key is the English text") }
    }

    /// The compiler derives the key from the interpolated text: a French reader must get the French one, arguments in place
    @Test func aMessageReadsInFrench() throws {
        let french = try #require(Bundle(path: resources.appendingPathComponent("fr.lproj").path))
        let name = "a.txt"
        #expect(String(localized: "Could not move \(name): \("x")", bundle: french) == "Impossible de déplacer a.txt\u{a0}: x")
        #expect(String(localized: "\(name) (\(1) more failed)", bundle: french) == "a.txt (1 autre en échec)")
        #expect(String(localized: "\(name) (\(3) more failed)", bundle: french) == "a.txt (3 autres en échec)")
    }

    /// Every pod error keeps its English text next to the one it shows
    @Test func everyPodErrorTakesALocalizableMessage() throws {
        for source in try Self.sources() {
            for declaration in source.matches(of: /struct (\w+): ClassifiedError[^\n]*\n(?:.*\n)*?}\n/) {
                let body = String(declaration.output.0)
                #expect(body.contains("LocalizedError"), "\(declaration.output.1)")
                #expect(body.contains("_ message: LocalizedStringResource"), "\(declaration.output.1)")
                #expect(body.contains("technicalDescription = String(localized: english)"), "\(declaration.output.1)")
            }
        }
    }
}

/// A key the preferred language lacks shows in English, not as its key
@Suite struct L10nFallbackTests {
    @Test func aMissingKeyFallsBackToEnglish() throws {
        let dir = try FaultFixture.tempDir("nspace-l10n")
        defer { FaultFixture.remove(dir) }
        let english = dir.appendingPathComponent("en.lproj"), french = dir.appendingPathComponent("fr.lproj")
        for (folder, text) in [(english, #""a" = "A"; "b" = "B";"#), (french, #""a" = "À";"#)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("Localizable.strings"))
        }
        let fr = try #require(Bundle(path: french.path)), en = try #require(Bundle(path: english.path))
        #expect(L10n.lookup("a", in: fr, fallback: en) == "À")
        #expect(L10n.lookup("b", in: fr, fallback: en) == "B")
        #expect(L10n.lookup("c", in: fr, fallback: en) == "c")
        #expect(L10n.lookup("b", in: fr, fallback: nil) == "b")
    }
}
