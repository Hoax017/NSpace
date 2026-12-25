import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import FTP

/// Every rule of the contract against the server in `TinyFTP`, with the habits that real ones differ in
@Suite(.timeLimit(.minutes(5))) struct FTPConformanceTests {
    private static func check(_ rule: ConformanceRule, _ features: ProviderCapabilities.Features, _ habits: TinyFTP.Habits) async throws {
        try await rule.verify {
            let server = try TinyFTP(habits)
            let files = try files(port: server.port, habits.protection)
            let capabilities = ProviderCapabilities(features: features.union([.serverMove, .realFolders]), changes: .manual,
                                                    names: NameRules(forbiddenCharacters: ["\r", "\n"]), maxConcurrentRequests: 2)
            return ConformanceSubject(provider: files, folder: try await files.createFolder(files.root.child("test")).location, capabilities: capabilities) {
                await files.disconnect()
                server.stop()
            }
        }
    }

    /// As ProFTPD and Pure-FTPd are said to be
    @Test(arguments: ProviderConformance.rules) func withMachineListings(_ rule: ConformanceRule) async throws {
        try await Self.check(rule, [.rangedRead, .modificationDate, .settableDates], .init())
    }

    /// As vsftpd is said to be: only LIST, and encrypted data has to resume the session. One word it does not say in English.
    @Test(.enabled("needs openssl") { TestIdentity.one != nil }, arguments: ProviderConformance.rules)
    func withListsForPeopleEncrypted(_ rule: ConformanceRule) async throws {
        try await Self.check(rule, [.rangedRead], .init(protection: .explicit, overwrite: .refuses, style: .unix, wantsResumption: true, hasMFMT: false, missing: "Introuvable."))
    }

    /// As the server of Windows is said to be, and with TLS from the first byte
    @Test(.enabled("needs openssl") { TestIdentity.one != nil }, arguments: ProviderConformance.rules)
    func withWindowsListsEncrypted(_ rule: ConformanceRule) async throws {
        try await Self.check(rule, [], .init(protection: .implicit, overwrite: .refuses, style: .windows, hasMFMT: false, hasRestart: false, hasEPSV: false))
    }

    /// Two connections are all it allows
    @Test(arguments: ProviderConformance.rules) func withFewConnections(_ rule: ConformanceRule) async throws {
        try await Self.check(rule, [.rangedRead], .init(overwrite: .deletesFirst, style: .unixWithoutOptions, hasMFMT: false, mostConnections: 2))
    }
}
