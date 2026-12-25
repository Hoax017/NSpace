import Foundation
import NSpaceContracts
import Testing
import NSpaceWeb
@testable import WebDAV

@Suite struct AddressTests {
    private func address(host: String = "example.com", port: Int? = nil, path: String = "", tls: Bool = true) throws -> Address {
        try Address(ConnectionProfile(name: "", kind: "webdav", host: host, port: port, options: ["tls": String(tls), "initialPath": path]))
    }

    @Test func aRequestIsEncodedOnce() throws {
        let address = try address(path: "/dav files/%20/")
        #expect(address.origin == "https://example.com")
        var folder = RemoteLocation(connection: address.connection)
        #expect(address.text(of: folder, asFolder: true) == "https://example.com/dav%20files/%2520/")
        for name in ["a%2Fb", "q?x#y", "..."] { folder = folder.appending(RemoteName(name)!) }
        let text = address.text(of: folder, asFolder: false)
        #expect(text == "https://example.com/dav%20files/%2520/a%252Fb/q%3Fx%23y/...")
        #expect(URL(string: text)?.absoluteString == text, "Foundation must not touch it")
    }

    @Test func theRootOfAServerIsASlash() throws {
        let address = try address(host: "::1", port: 8443)
        #expect(address.text(of: RemoteLocation(connection: address.connection), asFolder: true) == "https://[::1]:8443/")
        #expect(try self.address(port: 80, tls: false).origin == "http://example.com")
    }

    @Test(arguments: ["", "a/b", "user@evil.example", "a:1@b", "a b", "a?b", "a#b", "a\\b", "a\nb", "[::1]"])
    func aHostThatIsMoreThanAHostIsRefused(_ host: String) {
        #expect(throws: FileSystemError.self) { try address(host: host) }
    }

    @Test func aStartingPathCannotClimb() {
        #expect(throws: FileSystemError.self) { try address(path: "/dav/../secret") }
        #expect(throws: FileSystemError.self) { try address(port: 70_000) }
    }

    @Test func namesInAnAnswerAreDecodedOnce() throws {
        let address = try address()
        func names(_ text: String) -> [String]? { address.names(inAddress: text)?.map(\.value) }
        #expect(names("/dav/a%2520b/") == ["dav", "a%20b"])
        #expect(names("/a%252Fb") == ["a%2Fb"])
        #expect(names("https://EXAMPLE.com:443/a") == ["a"])
        // A server behind a proxy does not know that the outside is encrypted
        #expect(names("http://example.com:8080/a") == ["a"])
        #expect(names("/caf%C3%A9 au lait") == ["caf\u{E9} au lait"])
        #expect(names("/") == [])
        #expect(names("/x/\u{301}y") == ["x", "\u{301}y"])
    }

    @Test(arguments: ["", "a", "../a", "//evil.example/a", "https://evil.example/a", "https://example.com@evil.example/a",
                      "https://evil@example.com/a", "file:///etc/passwd", "javascript:/a", "/a%2Fb", "/a/../b", "/a/%2e%2e/b", "/%2E", "/a//b", "/a%00b",
                      "/a%", "/a%2", "/a%zz", "/caf%E9", "/a?b", "/a#b", "https://example.com.evil.example/a"])
    func anAddressThatIsNoListOfNamesIsRefused(_ text: String) throws {
        #expect(try address().names(inAddress: text) == nil)
    }
}

@Suite struct MultistatusTests {
    private func xml(_ inside: String, before: String = "<?xml version=\"1.0\" encoding=\"utf-8\"?>") -> Data {
        Data("\(before)<D:multistatus xmlns:D=\"DAV:\">\(inside)</D:multistatus>".utf8)
    }

    private func reason(_ data: Data, _ limits: MultistatusLimits = MultistatusLimits()) -> MultistatusError.Reason? {
        do {
            _ = try Multistatus.reports(in: data, limits: limits)
            return nil
        } catch {
            return (error as? MultistatusError)?.reason
        }
    }

    @Test func onlyPropertiesThatWereFoundCount() throws {
        let reports = try Multistatus.reports(in: xml("""
            <D:response><D:href>/a &amp; b</D:href>
              <D:propstat><D:prop><D:getcontentlength>12</D:getcontentlength><D:getetag>"x"</D:getetag><D:resourcetype/>
                <D:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</D:getlastmodified><D:creationdate>1994-11-06T08:49:37Z</D:creationdate>
              </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
              <D:propstat><D:prop><D:getcontentlength>99</D:getcontentlength></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
              <D:propstat><D:prop><D:getcontentlength>98</D:getcontentlength></D:prop><D:status>nonsense</D:status></D:propstat>
              <X:propstat xmlns:X="urn:x"><D:prop><D:getcontentlength>97</D:getcontentlength></D:prop></X:propstat>
            </D:response>
            <D:response><D:href><![CDATA[/f/]]></D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype>
              <D:getcontentlength>-5</D:getcontentlength></D:prop></D:propstat></D:response>
            """))
        let date = Date(timeIntervalSince1970: 784_111_777)
        #expect(reports == [Report(address: "/a & b", isFolder: false, size: 12, modified: date, created: date, tag: "\"x\""),
                            Report(address: "/f/", isFolder: true)])
    }

    @Test func entitiesAndDocumentTypesAreRefused() {
        let bomb = "<!DOCTYPE x [<!ENTITY a \"ha\"><!ENTITY b \"&a;&a;&a;\">]>"
        let file = "<!DOCTYPE x [<!ENTITY a SYSTEM \"file:///etc/passwd\">]>"
        for type in [bomb, file, "<!DOCTYPE x SYSTEM \"http://evil.example/x.dtd\">"] {
            #expect(reason(xml("<D:response><D:href>&a;</D:href></D:response>", before: type)) == .documentType)
        }
        #expect(reason(xml("<D:response><D:href>/&undefined;</D:href></D:response>")) != nil)
    }

    @Test func anEncodingCannotHideOne() {
        let text = "<?xml version=\"1.0\"?><!DOCTYPE x><D:multistatus xmlns:D=\"DAV:\"/>"
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            #expect(reason(text.data(using: encoding)!) == .notUTF8)
        }
        for name in ["UTF-7", "utf-16", "IBM037", ""] {
            #expect(reason(xml("", before: "<?xml version=\"1.0\" encoding=\"\(name)\"?>")) == .otherEncoding)
        }
        #expect(reason(xml("", before: "\u{FEFF}<?xml version='1.0' encoding='UTF-8'?>")) == nil)
    }

    @Test func thereAreLimits() {
        var limits = MultistatusLimits()
        limits.items = 2
        let item = "<D:response><D:href>/a</D:href></D:response>"
        #expect(reason(xml(item + item), limits) == nil)
        #expect(reason(xml(item + item + item), limits) == .tooManyItems)
        #expect(reason(xml(String(repeating: "<a>", count: 40) + String(repeating: "</a>", count: 40))) == .tooDeep)
        #expect(reason(xml("<D:response><D:href>/\(String(repeating: "a", count: 20_000))</D:href></D:response>")) == .longText)
        limits.bytes = 10
        #expect(reason(xml(item), limits) == .tooLarge)
    }

    @Test func halfAnAnswerIsNoAnswer() {
        let whole = xml("<D:response><D:href>/a</D:href></D:response>")
        #expect(reason(whole) == nil)
        for length in [0, 1, 50, 80, whole.count - 1] { #expect(reason(whole.prefix(length)) != nil, "\(length)") }
        #expect(reason(Data("<html><body>Sign in</body></html>".utf8)) == .notMultistatus)
        #expect(reason(whole + Data("<again/>".utf8)) != nil)
    }
}

@Suite struct SignInTests {
    @Test func severalChallengesShareALine() {
        let found = Challenge.all(in: #"Digest realm="a, \"b\"", nonce=abc, qop="auth,auth-int", Negotiate, Basic realm="x", charset="UTF-8", Bearer"#)
        #expect(found == [Challenge(scheme: "digest", parameters: ["realm": "a, \"b\"", "nonce": "abc", "qop": "auth,auth-int"]), Challenge(scheme: "negotiate"),
                          Challenge(scheme: "basic", parameters: ["realm": "x", "charset": "UTF-8"]), Challenge(scheme: "bearer")])
        for odd in ["", "=", ",,,", "\"", "Basic realm=\"", "Negotiate abc==", "a=b"] { _ = Challenge.all(in: odd) }
    }

    /// The examples of RFC 7616, 3.9.1
    @Test(arguments: [("MD5", "8ca523f5e9506fed4657c9700eebdbec"), ("SHA-256", "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1")])
    func aDigestIsTheOneOfTheStandard(_ algorithm: String, _ response: String) throws {
        let digest = try #require(Digest(Challenge(scheme: "digest", parameters: [
            "realm": "http-auth@example.org", "qop": "auth, auth-int", "algorithm": algorithm, "nonce": "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v",
            "opaque": "FQhe/qaU925kfnzjCev0ciny7QMkPqMAFRtzCUYo5tdS"])))
        let header = digest.header(user: "Mufasa", password: Data("Circle of Life".utf8), method: "GET", path: "/dir/index.html", count: 1,
                                   clientNonce: "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ")
        #expect(header.contains("response=\"\(response)\"") && header.contains("nc=00000001") && header.contains("qop=auth,"))
    }

    @Test func aDigestThatCannotBeAnsweredIsNotTried() {
        let good = ["realm": "r", "nonce": "n"]
        #expect(Digest(Challenge(scheme: "digest", parameters: good)) != nil)
        for change in [["qop": "auth-int"], ["algorithm": "SHA-512-256"], ["nonce": ""], ["realm": "a\nb"]] {
            #expect(Digest(Challenge(scheme: "digest", parameters: good.merging(change) { $1 })) == nil)
        }
    }

    @Test func aGateLetsSoManyInAndForgetsTheCancelled() async throws {
        let gate = Gate(1)
        try await gate.enter()
        let waiting = Task { try await gate.enter() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        gate.leave()
        try await gate.enter()
        gate.leave()
    }
}
