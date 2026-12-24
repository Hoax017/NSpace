import CryptoKit
import Foundation

// Private concern: Amazon's signature version 4. The secret key never leaves this Mac: only a signature made with it does, and
// that one is good for a single request, on a single day, in a single region.

struct Signer: Sendable {
    let keyID: String
    let secret: Data
    /// Of temporary credentials
    var token: String?
    let region: String
    var service = "s3"

    static let emptyHash = hash(Data())
    static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    /// The headers of a request with those that prove who sends it. `path` and `query` are as they go into the request, encoded once.
    func sign(_ method: String, host: String, path: String, query: String, headers: [String: String], bodyHash: String, at date: Date,
              tellsBodyHash: Bool = true) -> [String: String] {
        let time = Self.stamp(date)
        var headers = headers
        headers["x-amz-date"] = time
        if tellsBodyHash { headers["x-amz-content-sha256"] = bodyHash }
        if let token { headers["x-amz-security-token"] = token }
        let (request, names) = Self.canonicalRequest(method, host: host, path: path, query: query, headers: headers, bodyHash: bodyHash)
        let day = String(time.prefix(8)), scope = "\(day)/\(region)/\(service)/aws4_request"
        let text = ["AWS4-HMAC-SHA256", time, scope, Self.hash(Data(request.utf8))].joined(separator: "\n")
        let key = [day, region, service, "aws4_request"].reduce(Data("AWS4".utf8) + secret) { Self.code($1, key: $0) }
        headers["Authorization"] = "AWS4-HMAC-SHA256 Credential=\(keyID)/\(scope), SignedHeaders=\(names), Signature=\(Self.hex(Self.code(text, key: key)))"
        return headers
    }

    static func canonicalRequest(_ method: String, host: String, path: String, query: String, headers: [String: String], bodyHash: String) -> (text: String, names: String) {
        var signed = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }) { $1 }
        signed["host"] = host
        let names = signed.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let lines = names.map { name in "\(name):" + signed[name]!.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") + "\n" }
        let list = names.joined(separator: ";")
        return ([method, path, query, lines.joined(), list, bodyHash].joined(separator: "\n"), list)
    }

    private static func code(_ text: String, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
    }

    /// "20130524T000000Z"
    static func stamp(_ date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970), parts = tm()
        gmtime_r(&seconds, &parts)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    // MARK: Encoding

    /// Every byte that is not a plain letter, digit or one of -._~ is encoded, once. So is "/", unless this is a path.
    static func encoded(_ text: String, asPath: Bool = false) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                result.append(byte)
            case UInt8(ascii: "/") where asPath:
                result.append(byte)
            default:
                result += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// In the order the signature needs: by encoded name, then by value
    static func query(_ items: [(String, String)]) -> String {
        items.map { (encoded($0.0), encoded($0.1)) }
            .sorted { $0.0 == $1.0 ? $0.1.utf8.lexicographicallyPrecedes($1.1.utf8) : $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
            .map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    /// The reverse, for the keys in a listing. Amazon writes a space as "+", and a plus sign as "%2B". nil when it is no UTF-8.
    static func decoded(_ text: String) -> String? {
        var bytes: [UInt8] = []
        var rest = text.utf8[...]
        while let byte = rest.popFirst() {
            switch byte {
            case UInt8(ascii: "+"): bytes.append(UInt8(ascii: " "))
            case UInt8(ascii: "%"):
                guard let high = rest.popFirst().flatMap(value), let low = rest.popFirst().flatMap(value) else { return nil }
                bytes.append(high << 4 | low)
            default: bytes.append(byte)
            }
        }
        return String(validating: bytes, as: UTF8.self)
    }

    private static func value(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
