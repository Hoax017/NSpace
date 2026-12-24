import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import SFTP

@Suite(.timeLimit(.minutes(5))) struct SFTPConformanceTests {
    private static let always: ProviderCapabilities.Features = [
        .serverMove, .rangedRead, .realFolders, .symlinks, .modificationDate, .settableDates,
    ]

    private static func subject(_ features: ProviderCapabilities.Features, _ arguments: [String]) throws -> ConformanceSubject {
        let folder = try FaultFixture.tempDir("nspace-sftp")
        let files = fileSystem(serverPath, arguments)
        let capabilities = ProviderCapabilities(features: features, changes: .poll(minimumInterval: .seconds(10)),
                                                names: NameRules(maxNameBytes: 255), maxConcurrentRequests: 8)
        return ConformanceSubject(provider: files, folder: try files.location(folder), capabilities: capabilities) {
            await files.disconnect()
            FaultFixture.remove(folder)
        }
    }

    @Test(arguments: ProviderConformance.rules) func withOpenSSH(_ rule: ConformanceRule) async throws {
        try await rule.verify { try Self.subject(Self.always.union([.atomicReplace, .serverCopy]), []) }
    }

    /// A server that offers nothing beyond version 3
    @Test(arguments: ProviderConformance.rules) func withoutExtensions(_ rule: ConformanceRule) async throws {
        try await rule.verify {
            try Self.subject(Self.always, ["-P", "posix-rename,statvfs,fstatvfs,hardlink,fsync,lsetstat,limits,copy-data"])
        }
    }
}
