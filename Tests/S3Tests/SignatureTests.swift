import Foundation
import Testing
@testable import S3

/// Amazon's published examples, copied from its documentation and its test suite
@Suite struct SignatureTests {
    /// "Signature Calculations for the Authorization Header", Amazon S3 API Reference
    /// https://docs.aws.amazon.com/AmazonS3/latest/developerguide/sig-v4-header-based-auth.html
    @Test(arguments: [
        ("GET", "/test.txt", [], ["Range": "bytes=0-9"], "", "7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972",
         "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"),
        ("PUT", "/test$file.text", [], ["Date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"], "Welcome to Amazon S3.",
         "9e0e90d9c76de8fa5b200d8c849cd5b8dc7a3be3951ddb7f6a76b4158342019d", "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"),
        ("GET", "/", [("lifecycle", "")], [:], "", "9766c798316ff2757b517bc739a67f6213b4ab36dd5da2f94eaebf79c77395ca",
         "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
        ("GET", "/", [("prefix", "J"), ("max-keys", "2")], [:], "", "df57d21db20da04d7fa30298dd4488ba3a2b47ca3a489c74750e0f1e7df1b9b7",
         "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
    ] as [(String, String, [(String, String)], [String: String], String, String, String)])
    func theExamplesOfTheS3Reference(_ method: String, _ key: String, _ query: [(String, String)], _ headers: [String: String], _ body: String, _ requestHash: String, _ signature: String) {
        let signer = Signer(keyID: "AKIAIOSFODNN7EXAMPLE", secret: Data("wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".utf8), region: "us-east-1")
        let host = "examplebucket.s3.amazonaws.com", path = Signer.encoded(key, asPath: true), text = Signer.query(query), bodyHash = Signer.hash(Data(body.utf8))
        let signed = signer.sign(method, host: host, path: path, query: text, headers: headers, bodyHash: bodyHash, at: Date(timeIntervalSince1970: 1_369_353_600))
        #expect(signed["x-amz-date"] == "20130524T000000Z")
        let canonical = Signer.canonicalRequest(method, host: host, path: path, query: text, headers: signed.filter { $0.key != "Authorization" }, bodyHash: bodyHash)
        #expect(Signer.hash(Data(canonical.text.utf8)) == requestHash)
        #expect(signed["Authorization"] == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=\(canonical.names), Signature=\(signature)")
    }

    /// The general test suite for signature version 4, as published in github.com/awslabs/aws-c-auth, tests/aws-signing-test-suite/v4
    @Test(arguments: [
        ("get-vanilla", "/", [], [:], nil, "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"),
        ("get-vanilla-query-order-encoded", "/", [("Param-3", "Value3"), ("Param", "Value2"), ("\u{1234}", "Value1")], [:], nil,
         "371d3713e185cc334048618a97f809c9ffe339c62934c032af5a0e595648fcac"),
        ("get-vanilla-utf8-query", "/", [("\u{1234}", "bar")], [:], nil, "2cdec8eed098649ff3a119c94853b13c643bcf08f8b0a1d91e12c9027818dd04"),
        ("get-unreserved", "/-._~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", [], [:], nil, "07ef7494c76fa4850883e2b006601f940f8a34d404d0cfa977f52a65bbf5f24f"),
        ("get-utf8", "/\u{1234}", [], [:], nil, "8318018e0b0f223aa2bbf98705b62bb787dc9c0e678f255a891fd03141be5d85"),
        ("get-slashes-unnormalized", "//example//", [], [:], nil, "87cca117541a147f6df867677d98a7d80dff226d2bfca9e4ffa899665623c7e5"),
        ("get-header-value-trim", "/", [], ["My-Header1": " value1", "My-Header2": " \"a   b   c\""], nil, "acc3ed3afb60bb290fc8d2dd0098b9911fcaa05412b367055dee359757a9c736"),
        ("get-vanilla-with-session-token", "/", [], [:], "6e86291e8372ff2a2260956d9b8aae1d763fbf315fa00fa31553b73ebf194267",
         "07ec1639c89043aa0e3e2de82b96708f198cceab042d4a97044c66dd9f74e7f8"),
    ] as [(String, String, [(String, String)], [String: String], String?, String)])
    func theGeneralTestSuite(_ name: String, _ path: String, _ query: [(String, String)], _ headers: [String: String], _ token: String?, _ signature: String) {
        let signer = Signer(keyID: "AKIDEXAMPLE", secret: Data("wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY".utf8), token: token, region: "us-east-1", service: "service")
        let signed = signer.sign("GET", host: "example.amazonaws.com", path: Signer.encoded(path, asPath: true), query: Signer.query(query), headers: headers,
                                 bodyHash: Signer.emptyHash, at: Date(timeIntervalSince1970: 1_440_938_160), tellsBodyHash: false)
        #expect(signed["Authorization"]?.hasSuffix("Signature=\(signature)") == true, "\(name)")
    }

    @Test func keysAreEncodedOnceAndReadBack() {
        for key in ["a b", "a+b", "100%", "a%2Fb", "é/日本", "tab\tline\n", "~-._", "?&=#"] {
            #expect(Signer.decoded(Signer.encoded(key)) == key)
        }
        #expect(Signer.decoded("a+b%2Bc") == "a b+c")
        for broken in ["%", "%2", "%zz", "%ff", "a%c3"] { #expect(Signer.decoded(broken) == nil, "\(broken)") }
    }
}
