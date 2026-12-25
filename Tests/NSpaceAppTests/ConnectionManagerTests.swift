import AppKit
import Connections
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import NSpaceApp

/// Refuses what it is told to
private final class RefusingCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private let memory = MemoryCredentialStore()
    private var refusal: CredentialStoreError?
    var accounts: Set<String> { memory.accounts }
    func refuse(_ error: CredentialStoreError?) { lock.withLock { refusal = error } }
    private func check() throws { if let refusal = lock.withLock({ refusal }) { throw refusal } }

    func read(account: String) throws -> Data? { try check(); return try memory.read(account: account) }
    func contains(account: String) throws -> Bool { try check(); return try memory.contains(account: account) }
    func write(_ data: Data, account: String) throws { try check(); try memory.write(data, account: account) }
    func delete(account: String) throws { try check(); try memory.delete(account: account) }
}

@MainActor private func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }

@Suite struct ConnectionFormTests {
    @Test func aConnectionOfEachKindComesBackUnchanged() {
        let options: [ConnectionOptions] = [
            .sftp(SFTPOptions(authentication: .key, identityPath: "/k")), .ftp(FTPOptions(passive: false)), .ftps(FTPSOptions(implicit: true)),
            .webdav(WebDAVOptions(authentication: .token)), .smb(SMBOptions(share: "s", domain: "d")), .s3(S3Options(region: "r", bucket: "b")),
        ]
        for option in options {
            let connection = SavedConnection(name: "n", folderID: UUID(), host: "h", port: 1, user: "u", initialPath: "/p", options: option)
            #expect(ConnectionForm(connection).connection == connection)
            #expect(ConnectionForm(connection).problems.isEmpty)
            #expect(ConnectionForm(connection).secretChanges.isEmpty)
        }
    }

    @Test func emptyNameAndPortHaveFallbacks() {
        var form = ConnectionForm()
        form.host = " example.test "
        form.user = "me"
        #expect(form.connection.name == "example.test")
        #expect(form.connection.port == nil)
        #expect(form.problems.isEmpty)
        form.port = "ssh"
        #expect(form.problems == [.portInvalid])
        form = ConnectionForm()
        #expect(form.problems == [.hostMissing, .userMissing])
    }

    @Test func onlySecretsTheKindUsesAreChangedAndTakenAsTyped() {
        var form = ConnectionForm()
        form.secrets = [.password: " pw ", .accessToken: "t"]
        form.forgotten = [.keyPassphrase]
        #expect(form.secretChanges.count == 1)
        guard case .set(let secret) = form.secretChanges[.password] else { Issue.record("must be set"); return }
        #expect(secret.reveal() == Data(" pw ".utf8))
        form.sftp.authentication = .key
        #expect(form.secretChanges.count == 1)
        guard case .remove = form.secretChanges[.keyPassphrase] else { Issue.record("must be removed"); return }
        form.sftp.authentication = .agent
        #expect(form.secretChanges.isEmpty)
    }

    @Test func addressesShowUnusualPortsOnly() {
        func address(_ host: String, _ port: Int?, _ options: ConnectionOptions = .sftp(SFTPOptions())) -> String {
            ConnectionText.address(SavedConnection(name: "", host: host, port: port, user: "me", options: options))
        }
        #expect(address("h", 22) == "me@h")
        #expect(address("h", 2222) == "me@h:2222")
        #expect(address("::1", 2222) == "me@[::1]:2222")
        #expect(ConnectionText.address(SavedConnection(name: "", host: "", options: .s3(S3Options(region: "eu")))) == "eu")
    }

    @Test func anImportLeavesOutWhatIsKnownOrUnusable() {
        let config = SSHConfig(parsing: "Host a\nHost b\n User x\nHost c\n HostName A\nHost d\n HostName -bad\nHost e\n Port 99999")
        let existing = SavedConnection(name: "mine", host: "b", port: 22, user: "x", options: .sftp(SFTPOptions()))
        let plan = SSHImportPlan(config, existing: [existing], localUser: "me")
        #expect(plan.new.map(\.name) == ["a"])
        #expect(plan.known == 2)
        #expect(plan.unusable == 2)
    }

    @Test func everyKindProblemAndSecretHasItsText() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let table = try ["strings", "stringsdict"].reduce(into: [String: Any]()) { all, kind in
            let url = root.appendingPathComponent("Resources/en.lproj/Localizable.\(kind)")
            all.merge(try #require(NSDictionary(contentsOf: url) as? [String: Any])) { $1 }
        }
        let all: [ConnectionOptions] = SFTPOptions.Authentication.allCases.map { .sftp(SFTPOptions(authentication: $0)) }
            + WebDAVOptions.Authentication.allCases.map { .webdav(WebDAVOptions(authentication: $0)) }
            + [.ftp(FTPOptions()), .ftps(FTPSOptions()), .smb(SMBOptions()), .s3(S3Options())]
        #expect(Set(all.map(\.kind)) == Set(ConnectionKind.allCases))
        let secrets = all.flatMap { option in option.secretKinds.map { ConnectionText.secretKey($0, for: option.kind) } }
        let keys = ConnectionKind.allCases.map { "connections.kind.\($0.rawValue)" }
            + ConnectionProblem.allCases.map { "connections.problem.\($0.rawValue)" }
            + secrets
            + SFTPOptions.Authentication.allCases.map { "connections.auth.\($0.rawValue)" }
            + WebDAVOptions.Authentication.allCases.map { "connections.auth.\($0.rawValue)" }
            + CredentialKind.allCases.flatMap { kind in ConnectionKind.allCases.map { ConnectionText.secretKey(kind, for: $0) } }
            + FileSystemError.Code.allCases.map { "remote.error.\($0.rawValue)" }
        for key in keys { #expect(table[key] != nil, "\(key)") }
        for name in ["ConnectionForm", "ConnectionEditSheet", "ConnectionManagerWindow", "ConnectionDialog", "ConnectionCenter",
                     "RemoteProviders", "SidebarModel", "SidebarViewController", "BreadcrumbBar"] {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/NSpaceApp/\(name).swift"), encoding: .utf8)
            for match in source.matches(of: #/"(connections\.[A-Za-z0-9.]+)"/#) { #expect(table[String(match.1)] != nil, "\(match.1)") }
        }
    }

    @MainActor @Test func aPreferencesExportHasNoConnection() {
        #expect(PreferencesCatalog.kinds.keys.filter { $0.localizedCaseInsensitiveContains("connection") } == ["kb.connections"])
    }
}

@MainActor @Suite final class ConnectionManagerTests {
    private let dir: URL
    private let store = RefusingCredentialStore()
    private let library: ConnectionLibrary
    private let server = InMemoryFileSystem()
    private let center: ConnectionCenter
    private let manager: ConnectionManagerWindowController

    init() throws {
        dir = try FaultFixture.tempDir("nspace-connection-manager")
        library = ConnectionLibrary(directory: dir, credentials: store)
        let server = server
        center = ConnectionCenter(library: library, trust: TrustStore(directory: dir),
                                  providers: RemoteProviders([(.sftp, { _, _, _ in server }), (.ftp, { _, _, _ in server })]),
                                  desk: QuestionDesk { _ in .no })
        manager = ConnectionManagerWindowController(center: center, sshConfig: dir.appendingPathComponent("config"))
    }

    deinit { FaultFixture.remove(dir) }

    private func connection(_ name: String, folder: UUID? = nil) -> SavedConnection {
        SavedConnection(name: name, folderID: folder, host: "example.test", user: "me", options: .sftp(SFTPOptions()))
    }

    private func select(_ connection: SavedConnection) async throws {
        try await library.save(connection)
        await manager.reload(selecting: connection.id.value)
    }

    private var web: SavedConnection { SavedConnection(name: "Web", host: "example.test", options: .webdav(WebDAVOptions())) }

    @Test func everythingInTheWindowAndTheSheetHasAName() async throws {
        let folder = ConnectionFolder(name: "Clients")
        try await library.save(folder)
        try await select(connection("One", folder: folder.id))
        var found = AccessibilityAudit.problems(in: manager.window)
        let kinds: [ConnectionOptions] = [
            .sftp(SFTPOptions()), .ftp(FTPOptions()), .ftps(FTPSOptions()), .webdav(WebDAVOptions()), .smb(SMBOptions(share: "s")), .s3(S3Options(region: "r", bucket: "b")),
        ]
        for options in kinds {
            let form = ConnectionForm(SavedConnection(name: "n", host: "h", user: "u", options: options))
            let sheet = ConnectionEditSheetController(form: form, isNew: false, folders: [folder], savedSecrets: [.password], save: { _ in })
            found += AccessibilityAudit.problems(in: sheet.panel)
        }
        #expect(found.isEmpty, "\(found.joined(separator: "\n"))")
    }

    @Test func connectIsOffWithItsReasonForAKindNothingCanOpen() async throws {
        #expect(!manager.connectButton.isEnabled)
        #expect(manager.connectButton.accessibilityHelp() == L10n.t("connections.connect.selectFirst"))
        try await select(web)
        let reason = L10n.f("connections.connect.unavailable", ConnectionText.kind(.webdav))
        #expect(!manager.connectButton.isEnabled)
        #expect(manager.connectButton.accessibilityHelp() == reason)
        #expect(manager.statusText == reason)
        let entry = NSMenuItem(title: "x", action: #selector(ConnectionManagerWindowController.connectSelected(_:)), keyEquivalent: "")
        #expect(!manager.validateMenuItem(entry))
        #expect(entry.toolTip == reason)

        try await select(connection("One"))
        #expect(manager.connectButton.isEnabled)
        #expect(manager.statusText == " ")
        #expect(manager.validateMenuItem(entry))
        #expect(entry.toolTip == nil)
    }

    @Test func theAppHasAReasonForEveryKindWithoutAProvider() {
        for kind in ConnectionKind.allCases {
            #expect((RemoteProviders.app.refusal(of: kind) == nil) == (RemoteProviders.app[kind] != nil || kind == .smb), "macOS does SMB")
        }
    }

    @Test func connectOpensWhereTheConnectionStarts() async throws {
        await server.setHome("home/me")
        _ = try await server.seedFolder("home/me")
        var opened: [FileLocation] = []
        manager.onOpen = { opened.append($0) }
        let one = SavedConnection(id: server.connection, name: "One", host: "example.test", user: "me", options: .sftp(SFTPOptions()))
        try await select(one)
        await manager.connect(one)
        #expect(opened == [await server.location("home/me")])
        #expect(manager.statusText == " ")
    }

    @Test func aFailedConnectionSaysWhyInTheWindow() async throws {
        let one = connection("One")
        try await select(one)
        await server.setOnline(false)
        await manager.connect(one)
        #expect(manager.statusText.contains(L10n.t("remote.error.offline")))
        #expect(manager.connectButton.isEnabled)
    }

    /// Every kind the app offers can be made from what the sheet saves, without reaching a server
    @Test func theAppsProvidersTakeASavedConnection() throws {
        struct Nobody: CredentialSource, ServerTrust {
            func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? { nil }
            func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
            func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool { false }
        }
        for options: ConnectionOptions in [.webdav(WebDAVOptions()), .webdav(WebDAVOptions(usesTLS: false)), .sftp(SFTPOptions()),
                                           .s3(S3Options(region: "eu-west-1", bucket: "b")), .s3(S3Options(pathStyle: true, usesTLS: false)),
                                           .ftp(FTPOptions()), .ftps(FTPSOptions()), .ftps(FTPSOptions(implicit: true))] {
            let saved = SavedConnection(name: "x", host: options.kind == .s3 ? "" : "example.test", user: "me", initialPath: "/dav", options: options)
            let make = try #require(RemoteProviders.app[saved.kind])
            _ = try make(saved.profile, Nobody(), Nobody())
        }
    }

    @Test func theSheetWarnsAboutClearTextAndASecondConnectionToOneAccount() async throws {
        try await select(connection("One"))
        var form = ConnectionForm()
        form.host = "EXAMPLE.test"
        form.user = "me"
        #expect(manager.makeSheet(form, isNew: true, savedSecrets: []).cautionText == L10n.f("connections.caution.twin", "One"))
        form.user = "you"
        #expect(manager.makeSheet(form, isNew: true, savedSecrets: []).cautionText.isEmpty)
        form.kind = .ftp
        #expect(manager.makeSheet(form, isNew: true, savedSecrets: []).cautionText == L10n.t("connections.caution.clearText"))
        #expect(await manager.makeSheet(form, isNew: true, savedSecrets: []).submit(), "a warning does not stop anyone")
    }

    /// Implicit TLS has a port of its own, and the sheet shows the one that an empty field stands for
    @Test func theEncryptionOfFTPSIsChosenWithItsPort() throws {
        var form = ConnectionForm()
        form.host = "example.test"
        form.kind = .ftps
        let sheet = manager.makeSheet(form, isNew: true, savedSecrets: [])
        func ports() throws -> [String] { descendants(try #require(sheet.panel.contentView)).compactMap { ($0 as? NSTextField)?.placeholderString } }
        #expect(try ports().contains("21") && !ports().contains("990"))
        let content = try #require(sheet.panel.contentView)
        let popup = try #require(descendants(content).compactMap { $0 as? NSPopUpButton }
            .first { $0.accessibilityLabel() == L10n.t("connections.field.encryption") })
        #expect(popup.itemTitles == [L10n.t("connections.encryption.explicit"), L10n.t("connections.encryption.implicit")])
        popup.selectItem(at: 1)
        popup.sendAction(popup.action, to: popup.target)
        #expect(sheet.form.ftps.implicit)
        #expect(try ports().contains("990") && !ports().contains("21"))
    }

    @Test func aTrustedIdentityIsShownInTheSheetAndCanBeRemoved() async throws {
        let one = connection("One")
        try await select(one)
        let key = ServerIdentity(kind: .sshHostKey, host: one.host, port: 22, label: "ssh-ed25519", sha256: Data(repeating: 7, count: 32))
        try await center.trust.trust(key, for: one.id)
        let sheet = manager.makeSheet(ConnectionForm(one), isNew: false, savedSecrets: [], trusted: try await center.trust.servers(of: one))
        func texts() throws -> [String] { descendants(try #require(sheet.panel.contentView)).compactMap { ($0 as? NSTextField)?.stringValue } }
        #expect(try texts().contains(key.fingerprint))
        await sheet.removeTrust(in: try #require(sheet.trusted.first))
        #expect(try !texts().contains(key.fingerprint))
        #expect(try await center.trust.all().isEmpty)
    }

    @Test func aConsentToClearTextIsShownInTheSheetAndCanBeTakenBack() async throws {
        let one = SavedConnection(name: "Old", host: "example.test", options: .webdav(WebDAVOptions(usesTLS: false)))
        try await select(one)
        try await center.trust.allowClearText(to: one.endpoint, for: one.id)
        let sheet = manager.makeSheet(ConnectionForm(one), isNew: false, savedSecrets: [], consent: try await center.trust.clearTextConsent(of: one))
        func buttons() throws -> [NSButton] { descendants(try #require(sheet.panel.contentView)).compactMap { $0 as? NSButton } }
        #expect(try buttons().contains { $0.title == L10n.t("connections.consent.clearText.remove") })
        await sheet.removeConsent()
        #expect(try !buttons().contains { $0.title == L10n.t("connections.consent.clearText.remove") })
        #expect(sheet.problemText.isEmpty)
        #expect(try await center.trust.clearTextConsent(of: one) == nil)
    }

    @Test func foldersComeFirstWithTheirConnections() async throws {
        let folder = ConnectionFolder(name: "Work")
        try await library.save(folder)
        try await library.add([connection("top"), connection("inside", folder: folder.id)])
        await manager.reload()
        #expect(manager.rows.map(\.name) == ["Work", "top"])
        #expect(manager.rows[0].children.map(\.name) == ["inside"])
        #expect(!manager.editButton.isEnabled)
        manager.select(manager.rows[0].children[0])
        #expect(manager.selected?.name == "inside")
        #expect(manager.editButton.isEnabled)
        await manager.reload()
        #expect(manager.selected?.name == "inside")
    }

    @Test func theSheetNamesProblemsAndSavesOnceFixed() async throws {
        let sheet = manager.makeSheet(ConnectionForm(), isNew: true, savedSecrets: [])
        #expect(await sheet.submit() == false)
        #expect(sheet.problemText.contains(L10n.t("connections.problem.hostMissing")))

        var form = ConnectionForm()
        form.host = "example.test"
        form.user = "me"
        form.secrets[.password] = "hunter2"
        let good = manager.makeSheet(form, isNew: true, savedSecrets: [])
        #expect(await good.submit())
        #expect(manager.selected?.name == "example.test")
        #expect(store.accounts.count == 1)
        #expect(good.form.secrets.isEmpty)
    }

    @Test func aRefusedKeychainKeepsTheSheetAndRetryAddsNoSecondConnection() async throws {
        store.refuse(.denied)
        var form = ConnectionForm()
        form.host = "example.test"
        form.user = "me"
        form.secrets[.password] = "hunter2"
        let sheet = manager.makeSheet(form, isNew: true, savedSecrets: [])
        #expect(await sheet.submit() == false)
        #expect(sheet.problemText.contains(L10n.t("connections.error.keychainDenied")))
        #expect(sheet.problemText.contains(L10n.t("connections.error.savedWithoutSecrets")))
        store.refuse(nil)
        #expect(await sheet.submit())
        #expect(manager.list.connections.count == 1)
        #expect(store.accounts.count == 1)
    }

    @Test func everyFieldHasANameForVoiceOver() throws {
        for kind in ConnectionKind.allCases {
            var form = ConnectionForm()
            form.kind = kind
            form.sftp.authentication = .key
            let sheet = manager.makeSheet(form, isNew: false, savedSecrets: Set(CredentialKind.allCases))
            let views = descendants(try #require(sheet.panel.contentView))
            let controls = views.filter { ($0 as? NSTextField)?.isEditable == true || $0 is NSPopUpButton }
            #expect(controls.count >= 6)
            for control in controls { #expect(control.accessibilityLabel()?.isEmpty == false, "\(kind)") }
            // Saved secrets are announced, never shown
            #expect(views.compactMap { $0 as? NSSecureTextField }.allSatisfy { $0.stringValue.isEmpty })
        }
    }

    @Test func duplicatingWhenTheKeychainIsLockedCreatesNothing() async throws {
        let one = connection("One")
        try await library.save(one, secrets: [.password: .set(Secret("pw"))])
        store.refuse(.locked)
        await manager.duplicate(one)
        #expect(manager.list.connections.count == 1)
        #expect(manager.lastProblem == nil)     // It asks instead, which a hidden window answers with no
        store.refuse(nil)
        await manager.duplicate(one)
        #expect(manager.list.connections.count == 2)
        #expect(store.accounts.count == 2)
    }

    @Test func aRefusedDeletionIsShownAndKeepsTheConnection() async throws {
        let one = connection("One")
        try await library.save(one, secrets: [.password: .set(Secret("pw"))])
        store.refuse(.locked)
        await manager.delete(one.id.value, isFolder: false, name: one.name)
        #expect(manager.lastProblem?.message == L10n.t("connections.error.keychainLocked"))
        #expect(manager.list.connections == [one])
        store.refuse(nil)
        await manager.delete(one.id.value, isFolder: false, name: one.name)
        #expect(manager.list.connections.isEmpty)
        #expect(store.accounts.isEmpty)
    }

    @Test func aDamagedFileIsShown() async throws {
        try FaultFixture.write(Data("nope".utf8), to: dir.appendingPathComponent(ConnectionLibrary.fileName))
        await manager.reload()
        #expect(manager.lastProblem?.message.contains("corrupt-") == true)
    }

    @Test func importReadsTheGivenFileOnly() async throws {
        #expect(await manager.planImport() == nil)
        #expect(manager.lastProblem != nil)
        try FaultFixture.write(Data("Host web\n User deploy\n IdentityFile ~/.ssh/web".utf8), to: dir.appendingPathComponent("config"))
        let plan = try #require(await manager.planImport())
        await manager.add(plan)
        #expect(manager.list.connections.map(\.name) == ["web"])
        #expect(manager.list.connections.first?.options == .sftp(SFTPOptions(authentication: .key, identityPath: "~/.ssh/web")))
        #expect(try #require(await manager.planImport()).new.isEmpty)
        #expect(store.accounts.isEmpty)
    }

    @Test func theMenuOpensIt() {
        NSApplication.shared.mainMenu = MainMenu.build()
        #expect(MainMenu.uiTestMenuItem(for: #selector(AppDelegate.showConnections(_:)))?.ownerTitle == L10n.t("menu.go"))
    }
}
