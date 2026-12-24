import Foundation

// Private concern: reading the XML of an answer. It comes from a server that may be hostile, so there is no document type, no
// entity of its own, no encoding that could hide one, and a limit on size, depth, elements and the length of a text.

struct XMLNode: Sendable {
    /// Without a namespace: S3-compatible servers disagree on it
    let name: String
    /// Of an element that holds no others, spaces included, because a key can begin or end with one
    var text = ""
    var children: [XMLNode] = []

    subscript(_ name: String) -> String? { children.first { $0.name == name }?.text }
    func all(_ name: String) -> [XMLNode] { children.filter { $0.name == name } }
}

struct XMLError: Error, Equatable {
    enum Reason: Sendable { case tooLarge, tooDeep, tooManyElements, longText, notUTF8, otherEncoding, openDeclaration, documentType, entity, notWellFormed }
    let reason: Reason
}

struct XMLLimits: Sendable {
    var bytes = 16 << 20
    var depth = 16
    var elements = 200_000
    var textBytes = 16 << 10
}

extension XMLNode {
    /// Throws rather than return only the part that could be read
    static func read(_ data: Data, limits: XMLLimits = XMLLimits()) throws -> XMLNode {
        guard data.count <= limits.bytes else { throw XMLError(reason: .tooLarge) }
        let data = try checked(data)
        let reader = Reader(limits: limits)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        let isWhole = parser.parse()
        if let problem = reader.problem { throw XMLError(reason: problem) }
        guard isWhole, let root = reader.root else { throw XMLError(reason: .notWellFormed) }
        return root
    }

    /// The search for a document type works on ASCII, so whatever could spell it differently is refused first: UTF-16 and
    /// UTF-32 hold zero bytes, EBCDIC does not begin with "<", and UTF-7 has to be declared.
    /// Spaces before the declaration go away: Amazon sends them to keep a connection alive during long work.
    private static func checked(_ data: Data) throws -> Data {
        var start = data[...]
        if start.starts(with: [0xEF, 0xBB, 0xBF]) { start = start.dropFirst(3) }
        start = start.drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
        guard start.first == UInt8(ascii: "<"), !start.contains(0) else { throw XMLError(reason: .notUTF8) }
        guard start.range(of: Data("<!DOCTYPE".utf8)) == nil, start.range(of: Data("<!ENTITY".utf8)) == nil else { throw XMLError(reason: .documentType) }
        guard start.starts(with: Data("<?xml".utf8)) else { return Data(start) }
        guard let end = start.prefix(512).range(of: Data("?>".utf8)) else { throw XMLError(reason: .openDeclaration) }
        let declaration = String(decoding: start[..<end.lowerBound], as: UTF8.self).lowercased()
        if declaration.contains("encoding") {
            let encoding = declaration.firstMatch(of: /encoding\s*=\s*["']([a-z0-9_.\-]+)["']/).map { String($0.1) }
            guard let encoding, ["utf-8", "utf8", "us-ascii", "ascii"].contains(encoding) else { throw XMLError(reason: .otherEncoding) }
        }
        return Data(start)
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private(set) var root: XMLNode?
        private(set) var problem: XMLError.Reason?
        private let limits: XMLLimits
        private var open: [XMLNode] = []
        private var count = 0

        init(limits: XMLLimits) { self.limits = limits }

        private func fail(_ reason: XMLError.Reason, _ parser: XMLParser) {
            if problem == nil { problem = reason }
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            guard problem == nil else { return }
            count += 1
            guard count <= limits.elements else { return fail(.tooManyElements, parser) }
            guard open.count < limits.depth else { return fail(.tooDeep, parser) }
            // What stands between elements is only layout
            if !open.isEmpty { open[open.count - 1].text = "" }
            open.append(XMLNode(name: element))
        }

        func parser(_ parser: XMLParser, foundCharacters characters: String) { add(characters, parser) }
        func parser(_ parser: XMLParser, foundCDATA block: Data) { add(String(decoding: block, as: UTF8.self), parser) }

        private func add(_ characters: String, _ parser: XMLParser) {
            guard problem == nil, let last = open.indices.last, open[last].children.isEmpty else { return }
            open[last].text += characters
            if open[last].text.utf8.count > limits.textBytes { fail(.longText, parser) }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            guard problem == nil, let node = open.popLast() else { return }
            if open.isEmpty { root = node } else { open[open.count - 1].children.append(node) }
        }

        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            fail(.entity, parser)
            return nil
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { fail(.entity, parser) }
        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { fail(.entity, parser) }
    }
}
