import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import S3

/// Every rule of the contract against `TinyS3`. That is a stand-in written for these tests, and not a real S3.
@Suite(.timeLimit(.minutes(5))) struct S3ConformanceTests {
    private static func capabilities(_ features: ProviderCapabilities.Features) -> ProviderCapabilities {
        ProviderCapabilities(features: features.union([.serverCopy, .atomicReplace, .rangedRead, .recursiveDelete]), changes: .poll(minimumInterval: .seconds(60)),
                             names: NameRules(isCaseSensitive: true, maxNameBytes: 1024), maxFileSize: 1_342_177_280_000, maxConcurrentRequests: 8)
    }

    @Test(arguments: ProviderConformance.rules) func conforms(_ rule: ConformanceRule) async throws {
        try await rule.verify { try await Self.subject(.conditionalWrite) }
    }

    /// Short pages, and every file in parts of a few bytes
    @Test(arguments: ProviderConformance.rules) func conformsInSmallPieces(_ rule: ConformanceRule) async throws {
        try await rule.verify {
            try await Self.subject(.conditionalWrite, server: { $0.page = 3 }, sizes: { ($0.part, $0.largestCopy, $0.copyPart, $0.page) = (4, 4, 4, 3) })
        }
    }

    @Test(arguments: ProviderConformance.rules, [TinyS3.Conditions.ignored, .refused])
    func conformsWithoutConditions(_ rule: ConformanceRule, _ conditions: TinyS3.Conditions) async throws {
        try await rule.verify { try await Self.subject([], server: { $0.conditions = conditions; $0.knowsBatches = false }) }
    }

    /// The buckets are the root, and the host name holds the bucket
    @Test(arguments: ProviderConformance.rules) func conformsInOneOfManyBuckets(_ rule: ConformanceRule) async throws {
        try await rule.verify { try await Self.subject(.conditionalWrite, host: "s3.localhost", bucket: "") }
    }

    private static func subject(_ features: ProviderCapabilities.Features, host: String = "127.0.0.1", bucket: String = "bucket",
                                server change: (inout TinyS3.State) -> Void = { _ in }, sizes: (inout Sizes) -> Void = { _ in }) async throws -> ConformanceSubject {
        let server = try TinyS3(change)
        let profile = profile(port: server.port, host: host, bucket: bucket)
        let (provider, root) = try connect(profile, change: sizes)
        let top = bucket.isEmpty ? root.child("bucket") : root
        // Whether the server checks conditions shows with the first small upload
        try await save(provider, top.child("first"), Data("1".utf8))
        // A folder that somebody made, so it stays when it is empty
        return ConformanceSubject(provider: provider, folder: try await provider.createFolder(top.child("work place")).location, capabilities: capabilities(features)) {
            await provider.disconnect()
            server.stop()
        }
    }
}
