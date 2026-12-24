import Foundation

// Private concern: reading the XML of an answer. It comes from a server that may be hostile, so there is no document type, no
// entity of its own, no encoding that could hide one, and a limit on size, depth, items and the length of a text.

/// One `response` of a multistatus: what the server says about one address
struct Report: Sendable, Equatable {
    var address = ""
    /// For the item as a whole. nil when only its properties have one.
    var status: Int?
    /// nil when the server did not say what kind of item it is
    var isFolder: Bool?
    var size: Int64?
    var modified: Date?
    var created: Date?
    var tag: String?
    var freeBytes: Int64?
    var usedBytes: Int64?
}

struct MultistatusError: Error, Equatable {
    enum Reason: Sendable {
        case tooLarge, tooDeep, tooManyItems, longText
        case notUTF8, otherEncoding, openDeclaration, documentType, entity
        case notWellFormed, notMultistatus
        case cancelled
    }

    let reason: Reason
}

struct MultistatusLimits: Sendable {
    var bytes = 64 << 20
    var depth = 32
    var items = 500_000
    var textBytes = 16 << 10
}

enum Multistatus {
    /// Throws rather than return only the part that could be read. `isCancelled` is asked now and then.
    static func reports(in data: Data, limits: MultistatusLimits = MultistatusLimits(), isCancelled: () -> Bool = { false }) throws -> [Report] {
        guard data.count <= limits.bytes else { throw MultistatusError(reason: .tooLarge) }
        try check(data)
        return try withoutActuallyEscaping(isCancelled) { isCancelled in
            let reader = Reader(limits: limits, isCancelled: isCancelled)
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = reader
            let isWhole = parser.parse()
            if let problem = reader.problem { throw MultistatusError(reason: problem) }
            guard isWhole, reader.isFinished else { throw MultistatusError(reason: .notWellFormed) }
            return reader.reports
        }
    }

    /// The search for a document type works on ASCII, so whatever could spell it differently is refused first: UTF-16 and
    /// UTF-32 hold zero bytes, EBCDIC does not begin with "<", and UTF-7 has to be declared.
    private static func check(_ data: Data) throws {
        var start = data[...]
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { start = start.dropFirst(3) }
        start = start.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
        guard start.first == UInt8(ascii: "<"), !data.contains(0) else { throw MultistatusError(reason: .notUTF8) }
        guard data.range(of: Data("<!DOCTYPE".utf8)) == nil, data.range(of: Data("<!ENTITY".utf8)) == nil else {
            throw MultistatusError(reason: .documentType)
        }
        guard start.starts(with: Data("<?xml".utf8)) else { return }
        guard let end = start.prefix(512).range(of: Data("?>".utf8)) else { throw MultistatusError(reason: .openDeclaration) }
        let declaration = String(decoding: start[..<end.lowerBound], as: UTF8.self).lowercased()
        guard declaration.contains("encoding") else { return }
        let encoding = declaration.firstMatch(of: /encoding\s*=\s*["']([a-z0-9_.\-]+)["']/).map { String($0.1) }
        guard let encoding, ["utf-8", "utf8", "us-ascii", "ascii", "iso-8859-1", "iso-8859-15", "windows-1252"].contains(encoding) else {
            throw MultistatusError(reason: .otherEncoding)
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private(set) var reports: [Report] = []
        private(set) var problem: MultistatusError.Reason?
        private(set) var isFinished = false
        private let limits: MultistatusLimits
        private let isCancelled: () -> Bool
        /// Names of the open elements. One that is not in the DAV: namespace is "?", so it never matches.
        private var open: [String] = []
        private var report = Report()
        /// What one `propstat` says, taken over only when its status is a success
        private var properties = Report()
        private var propertiesStatus: Int?
        private var text: String?
        private let httpDate = Reader.formatter("EEE, dd MMM yyyy HH:mm:ss zzz")
        private let isoDate = Reader.formatter("yyyy-MM-dd'T'HH:mm:ssXXXXX")

        init(limits: MultistatusLimits, isCancelled: @escaping () -> Bool) {
            self.limits = limits
            self.isCancelled = isCancelled
        }

        private static func formatter(_ format: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }

        private func fail(_ reason: MultistatusError.Reason, _ parser: XMLParser) {
            if problem == nil { problem = reason }
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            guard problem == nil else { return }
            open.append(namespaceURI == "DAV:" ? element : "?")
            guard open.count <= limits.depth else { return fail(.tooDeep, parser) }
            guard open[0] == "multistatus" else { return fail(.notMultistatus, parser) }
            text = nil
            switch open.count {
            case 2 where element == "response":
                guard reports.count < limits.items else { return fail(.tooManyItems, parser) }
                if reports.count % 1000 == 0, isCancelled() { return fail(.cancelled, parser) }
                report = Report()
            case 3 where open[1] == "response":
                if open[2] == "propstat" {
                    properties = Report()
                    propertiesStatus = nil
                } else if open[2] == "href" || open[2] == "status" {
                    text = ""
                }
            case 4 where open[2] == "propstat" && open[3] == "status":
                text = ""
            case 5 where open[2] == "propstat" && open[3] == "prop":
                if open[4] == "resourcetype" { properties.isFolder = false } else { text = "" }
            case 6 where open[2] == "propstat" && open[4] == "resourcetype" && open[5] == "collection":
                properties.isFolder = true
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters characters: String) { add(characters, parser) }
        func parser(_ parser: XMLParser, foundCDATA block: Data) { add(String(decoding: block, as: UTF8.self), parser) }

        private func add(_ characters: String, _ parser: XMLParser) {
            guard text != nil else { return }
            text! += characters
            if text!.utf8.count > limits.textBytes { fail(.longText, parser) }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            guard problem == nil, let name = open.last else { return }
            let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            text = nil
            switch open.count {
            case 1: isFinished = true
            case 2 where name == "response": reports.append(report)
            case 3 where open[1] == "response":
                switch name {
                case "href": if report.address.isEmpty { report.address = value }
                case "status": report.status = Self.status(value)
                case "propstat": if (200..<300).contains(propertiesStatus ?? 200) { takeProperties() }
                default: break
                }
            case 4 where open[2] == "propstat" && name == "status": propertiesStatus = Self.status(value)
            case 5 where open[2] == "propstat" && open[3] == "prop" && !value.isEmpty:
                switch name {
                case "getcontentlength": properties.size = Self.count(value)
                case "getlastmodified": properties.modified = httpDate.date(from: value) ?? isoDate.date(from: value)
                case "creationdate": properties.created = isoDate.date(from: value) ?? httpDate.date(from: value)
                case "getetag": properties.tag = value
                case "quota-available-bytes": properties.freeBytes = Self.count(value)
                case "quota-used-bytes": properties.usedBytes = Self.count(value)
                default: break
                }
            default: break
            }
            open.removeLast()
        }

        private func takeProperties() {
            report.isFolder = properties.isFolder ?? report.isFolder
            report.size = properties.size ?? report.size
            report.modified = properties.modified ?? report.modified
            report.created = properties.created ?? report.created
            report.tag = properties.tag ?? report.tag
            report.freeBytes = properties.freeBytes ?? report.freeBytes
            report.usedBytes = properties.usedBytes ?? report.usedBytes
        }

        /// "HTTP/1.1 200 OK". Anything else counts as a failure, never as a success.
        private static func status(_ line: String) -> Int {
            let parts = line.split(separator: " ")
            return parts.count > 1 && parts[0].hasPrefix("HTTP/") ? Int(parts[1]) ?? 500 : 500
        }

        /// Some servers say -1 or -3 for "unknown" and "no limit"
        private static func count(_ text: String) -> Int64? { Int64(text).flatMap { $0 >= 0 ? $0 : nil } }

        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            fail(.entity, parser)
            return nil
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { fail(.entity, parser) }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            fail(.entity, parser)
        }
    }
}
