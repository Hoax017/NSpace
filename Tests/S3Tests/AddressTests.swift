import Foundation
import NSpaceContracts
import Testing
@testable import S3

@Suite struct AddressTests {
    private func endpoint(_ host: String, port: Int? = nil, _ options: [String: String] = [:]) throws -> Endpoint {
        try Endpoint(ConnectionProfile(name: "test", kind: "s3", host: host, port: port, options: options))
    }

    @Test(arguments: [
        ("", nil, [:], "bucket", "https://bucket.s3.eu-west-3.amazonaws.com/a%20b/c"),
        ("s3.amazonaws.com", nil, [:], "bucket", "https://bucket.s3.eu-west-3.amazonaws.com/a%20b/c"),
        // Without a certificate for it, and without a name in the DNS
        ("", nil, [:], "my.bucket", "https://s3.eu-west-3.amazonaws.com/my.bucket/a%20b/c"),
        ("", nil, [:], "Old_Bucket", "https://s3.eu-west-3.amazonaws.com/Old_Bucket/a%20b/c"),
        ("", nil, [:], "evil.example/x", "https://s3.eu-west-3.amazonaws.com/evil.example%2Fx/a%20b/c"),
        ("s3.example.com", 9000, [:], "bucket", "https://bucket.s3.example.com:9000/a%20b/c"),
        ("s3.example.com", 443, ["pathStyle": "true"], "bucket", "https://s3.example.com/bucket/a%20b/c"),
        ("127.0.0.1", 9000, ["tls": "false"], "bucket", "http://127.0.0.1:9000/bucket/a%20b/c"),
        ("nas", 80, ["tls": "false"], "bucket", "http://nas/bucket/a%20b/c"),
        ("::1", 9000, [:], "bucket", "https://[::1]:9000/bucket/a%20b/c"),
    ] as [(String, Int?, [String: String], String, String)])
    func theBucketGoesWhereItCan(_ host: String, _ port: Int?, _ options: [String: String], _ bucket: String, _ url: String) throws {
        let (origin, name, path) = try endpoint(host, port: port, options).address(bucket: bucket, key: "a b/c", region: "eu-west-3")
        #expect(origin + path == url)
        #expect(origin.hasSuffix("//" + name) && URL(string: url) != nil)
    }

    @Test(arguments: ["a/b", "user@evil.example", "a:1@b", "a b", "a?b", "a#b", "a\\b", "a\nb"])
    func aHostIsOnlyAHost(_ host: String) { #expect(throws: FileSystemError.self) { try endpoint(host) } }

    @Test(arguments: ["evil.example", "a/b", "a@b", "", "-a", "A", "a b", "x\r\ny"])
    func aRegionIsAPlainWord(_ region: String) {
        #expect(!Endpoint.isRegion(region))
        #expect(throws: FileSystemError.self) { try endpoint("", ["region": region]) }
    }

    @Test func theRegionOfAnAmazonHostIsKnown() throws {
        #expect(try endpoint("s3.eu-west-3.amazonaws.com").region == "eu-west-3")
        #expect(try endpoint("").region == "us-east-1")
        #expect(try !endpoint("s3.amazonaws.com.evil.example").isAmazon)
    }

    @Test func aCertificateExceptionIsForTheServerOnly() throws {
        let own = try endpoint("s3.example.com")
        #expect(own.isOwn(host: "bucket.s3.example.com") && own.isOwn(host: "s3.example.com"))
        #expect(!own.isOwn(host: "evils3.example.com") && !own.isOwn(host: "example.com"))
    }

    // MARK: XML

    @Test(arguments: [
        "<!DOCTYPE a [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><a>&x;</a>", "<!DOCTYPE a [<!ENTITY x \"y\">]><a>&x;</a>", "<!DOCTYPE a><a/>",
        "<?xml version=\"1.0\" encoding=\"UTF-7\"?><a/>", "<a>&x;</a>", "<a><b></a>", "<a>", "", "text",
    ])
    func dangerousOrBrokenXMLIsRefused(_ text: String) { #expect(throws: XMLError.self) { try XMLNode.read(Data(text.utf8)) } }

    @Test func anotherEncodingCannotHideAnEntity() {
        #expect(throws: XMLError.self) { try XMLNode.read("<!DOCTYPE a [<!ENTITY x \"y\">]><a>&x;</a>".data(using: .utf16)!) }
    }

    @Test func thereAreLimits() {
        let deep = String(repeating: "<a>", count: 100) + String(repeating: "</a>", count: 100)
        #expect(throws: XMLError.self) { try XMLNode.read(Data(deep.utf8)) }
        #expect(throws: XMLError.self) { try XMLNode.read(Data("<a>\(String(repeating: "x", count: 1 << 20))</a>".utf8)) }
        #expect(throws: XMLError.self) { try XMLNode.read(Data("<a>\(String(repeating: "<b/>", count: 300_000))</a>".utf8)) }
    }

    @Test func textSurvivesXML() throws {
        let text = "a<b>&\"c' é日\t"
        #expect(try XMLNode.read(Data(" \n<a><Key>\(XMLNode.escaped(text))</Key></a>".utf8))["Key"] == text)
    }
}
