import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import WebDAV

/// Every rule of the contract against a real server, the Apache of macOS
@Suite(.enabled("the httpd of macOS cannot run here") { ApacheServer.shared != nil }, .timeLimit(.minutes(5)))
struct WebDAVConformanceTests {
    static let capabilities = ProviderCapabilities(
        features: [.serverMove, .serverCopy, .conditionalWrite, .rangedRead, .recursiveDelete, .realFolders],
        changes: .poll(minimumInterval: .seconds(30)), maxConcurrentRequests: 4)

    @Test(arguments: ProviderConformance.rules) func conforms(_ rule: ConformanceRule) async throws {
        try await rule.verify { try Self.subject(area: "open") }
    }

    /// Each request then has a header of its own, and an upload finds out first how to sign in
    @Test(arguments: ProviderConformance.rules) func conformsWithADigest(_ rule: ConformanceRule) async throws {
        try await rule.verify { try Self.subject(area: "digest") }
    }

    private static func subject(area: String) throws -> ConformanceSubject {
        let server = try #require(ApacheServer.shared)
        let (disk, path) = try server.newFolder(in: area)
        let profile = profile(port: server.plainPort, path: path, user: ApacheServer.user)
        let provider = try WebDAV(profile: profile, credentials: TestCredentials(ApacheServer.password), trust: TestTrust(false))
        return ConformanceSubject(provider: provider, folder: profile.root, capabilities: capabilities) {
            await provider.disconnect()
            FaultFixture.remove(disk)
        }
    }
}
