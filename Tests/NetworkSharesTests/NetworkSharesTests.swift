import Foundation
import NetFS
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import NetworkShares

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    @discardableResult func change<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&stored) } }
}

/// A macOS that mounts nothing. Every step can be held until the test lets go.
private final class FakeSystem: ShareSystem {
    typealias Call = (target: ShareTarget, password: String?, mayAsk: Bool)
    let table = Locked<[Mount]>([])
    let calls = Locked<[Call]>([])
    let unmounts = Locked<[Bool]>([])
    let answer = Locked<@Sendable (Call) throws -> [String]>({ _ in throw ShareError(.unreachable) })
    let unmountAnswer = Locked<ShareError?>(nil)
    let hangs = Locked(false)
    let looks = Locked(0)

    static func share(_ name: String = "Public", user: String = "me", host: String = "nas", at point: String? = nil) -> Mount {
        Mount(path: point ?? "/Volumes/\(name)", type: "smbfs", source: "//\(user)@\(host)/\(name)", isNetwork: true)
    }

    /// Mounts what is asked for, when the password is this one
    func accept(password: String? = nil) {
        answer.change { $0 = { [table] call in
            if let password, call.password != password { throw ShareError(.wrongPassword) }
            let mount = Self.share(call.target.share.isEmpty ? "Chosen" : call.target.share)
            table.change { $0.append(mount) }
            return [mount.path]
        } }
    }

    private func hold() async throws {
        while hangs.value {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    func mounts() -> [Mount] { table.value }
    func mount(_ target: ShareTarget, password: Secret?, mayAsk: Bool) async throws -> [String] {
        let call = (target, password.map { String(decoding: $0.reveal(), as: UTF8.self) }, mayAsk)
        calls.change { $0.append(call) }
        try await hold()
        return try answer.value(call)
    }
    func unmount(_ mountPoint: String, force: Bool) async throws {
        unmounts.change { $0.append(force) }
        try await hold()
        if let error = unmountAnswer.value, !force { throw error }
        table.change { $0.removeAll { $0.path == mountPoint } }
    }
    func look(_ names: [String], on mountPoint: String) async throws -> ShareItem {
        looks.change { $0 += 1 }
        try await hold()
        return .folder(([mountPoint] + names).joined(separator: "/"))
    }
}

private func target(_ share: String = "Public", _ account: ShareTarget.Account = .user("me", domain: ""), host: String = "nas") -> ShareTarget {
    ShareTarget(host: host, share: share, account: account)!
}

private func reason(_ body: () async throws -> Void) async -> ShareError.Reason? {
    do { try await body(); return nil } catch { return (error as? ShareError)?.reason }
}

private let noPassword: NetworkShares.Password = { _ in
    Issue.record("must not be asked")
    return nil
}

@Suite struct ShareTargetTests {
    @Test func theAddressIsSMBAndHoldsNoAccount() {
        let one = ShareTarget(host: "nas.local", port: 4450, share: "My share", account: .user("me", domain: "HOME"))!
        #expect(one.url.absoluteString == "smb://nas.local:4450/My%20share")
        #expect(ShareTarget(host: "nas", account: .ask)?.url.absoluteString == "smb://nas/")
        #expect(ShareTarget(host: "fe80::1%en0", share: "a", account: .guest)?.url.absoluteString == "smb://[fe80::1%25en0]/a")
        #expect(ShareTarget(host: "", share: "a", account: .guest) == nil)
    }

    /// Names are data: none of them can become a password, another host, or another protocol
    @Test(arguments: ["x@evil", "a:b@evil", "?token", "#a", "a\\b", "é", "%2F", "a b", "\n"]) func aNameStaysOneName(_ name: String) throws {
        let share = try #require(ShareTarget(host: "nas", share: name, account: .ask))
        #expect(share.url.host() == "nas" && share.url.user() == nil && share.url.password() == nil && share.url.query() == nil)
        #expect(share.url.lastPathComponent == name && share.url.scheme == "smb")
        guard let host = ShareTarget(host: name, share: "s", account: .ask) else { return }        // Refused is fine too
        #expect(host.url.user() == nil && host.url.password() == nil && host.url.path() == "/s" && host.url.scheme == "smb")
    }

    @Test(arguments: ["a/b", "..", ".", "a\0"]) func aNameThatIsNoneIsRefused(_ name: String) {
        #expect(ShareTarget(host: "nas", share: name, account: .ask) == nil)
    }

    @Test func whatNetFSIsTold() {
        for (account, isGuest) in [(ShareTarget.Account.guest, true), (.ask, false), (.user("me", domain: ""), false)] {
            #expect(SystemShares.openOptions(target("a", account), mayAsk: false)[kNetFSUseGuestKey] as? Bool == (isGuest ? true : nil), "guest only when chosen")
        }
        #expect(SystemShares.openOptions(target(), mayAsk: false)[kNAUIOptionKey] as? String == kNAUIOptionNoUI)
        #expect(SystemShares.openOptions(target(), mayAsk: true)[kNAUIOptionKey] as? String == kNAUIOptionAllowUI)
        let options = SystemShares.mountOptions()
        #expect(options[kNetFSMountFlagsKey] as? Int32 == MNT_NOSUID | MNT_NODEV)
        #expect(options[kNetFSSoftMountKey] as? Bool == true)
        #expect(SystemShares.userName(target("a", .user("me", domain: "HOME"))) == "HOME\\me")
        #expect(SystemShares.userName(target()) == "me" && SystemShares.userName(target("a", .ask)) == nil)
    }

    @Test(arguments: [(EAUTH, ShareError.Reason.wrongPassword), (-128, .declined), (EACCES, .notAllowed), (EHOSTUNREACH, .unreachable),
                      (ETIMEDOUT, .notAnswering), (ENOENT, .shareMissing), (EEXIST, .alreadyMounted), (-5998, .noShares), (-5996, .nothingInCommon),
                      (-5999, .accountRestricted), (-5045, .passwordExpired), (-6004, .guestRefused), (-6602, .failed(-6602))])
    func theNumbersOfNetFS(_ status: Int32, _ reason: ShareError.Reason) {
        #expect((SystemShares.reason(of: status) as? ShareError)?.reason == reason)
    }
}

@Suite struct MountedShareTests {
    private func share(_ source: String, type: String = "smbfs") -> MountedShare? {
        MountedShare(Mount(path: "/Volumes/x", type: type, source: source, isNetwork: true))
    }

    @Test func theSourceIsRead() throws {
        let plain = try #require(share("//HOME;me%40work@nas.local:4450/My%20share"))
        #expect((plain.host, plain.port, plain.share, plain.user, plain.domain) == ("nas.local", 4450, "My share", "me@work", "HOME"))
        let guest = try #require(share("//GUEST:@My%20NAS._smb._tcp.local/Public"))
        #expect(guest.isGuest && guest.host == "My NAS._smb._tcp.local")
        let bare = try #require(share("//[fe80::1]/a/b/c"))
        #expect(bare.user == nil && bare.host == "fe80::1" && bare.folder == "b/c")
        #expect(share("//me@nas") == nil && share("//me@nas/") == nil && share("/dev/disk1") == nil && share("//me@nas/a", type: "afpfs") == nil)
    }

    @Test func whichShareIsMeant() {
        func fit(_ source: String, _ wanted: ShareTarget) -> MountedShare.Fit? { share(source)?.fit(wanted) }
        #expect(fit("//me@NAS/public", target()) == .yes)
        #expect(fit("//me@nas._smb._tcp.local/Public", target(host: "nas.local")) == .yes)
        #expect(fit("//me@nas/Other", target()) == .no)
        #expect(fit("//me@other/Public", target()) == .no)
        #expect(fit("//me@nas:4450/Public", target()) == .no)
        #expect(fit("//me@nas/Public/part", target()) == .no, "only a part of it is there")
        #expect(fit("//you@nas/Public", target()) == .otherAccount)
        #expect(fit("//GUEST:@nas/Public", target()) == .otherAccount)
        #expect(fit("//me@nas/Public", target("Public", .guest)) == .otherAccount)
        #expect(fit("//GUEST:@nas/Public", target("Public", .guest)) == .yes)
        #expect(fit("//you@nas/Public", target("Public", .ask)) == .yes)
        #expect(fit("//WORK;me@nas/Public", target("Public", .user("me", domain: "HOME"))) == .otherAccount)
        #expect(fit("//WORK;me@nas/Public", target()) == .yes)
    }

    @Test func theVolumeOfAPathIsFoundByItsText() {
        let table = [Mount(path: "/", type: "apfs", source: "", isNetwork: false), FakeSystem.share("a"),
                     Mount(path: "/Volumes/a/disk", type: "apfs", source: "", isNetwork: false)]
        #expect(Mount.network(at: "/Volumes/a/x", in: table)?.path == "/Volumes/a")
        #expect(Mount.network(at: "/Volumes/a", in: table) != nil)
        #expect(Mount.network(at: "/Volumes/ab", in: table) == nil)
        #expect(Mount.network(at: "/Volumes/a/disk/x", in: table) == nil)
        #expect(Mount.network(at: NSHomeDirectory()) == nil)
        #expect(Mount.all().contains { $0.path == "/" && !$0.isNetwork })
    }
}

@Suite struct NetworkSharesTests {
    private let system = FakeSystem()
    private func shares(_ limit: Duration = .seconds(60)) -> NetworkShares { NetworkShares(system: system, answerLimit: limit, unmountLimit: limit) }
    private static let right: NetworkShares.Password = { _ in Secret("right") }

    @Test func aShareIsMountedWithThePasswordAndNoDialogOfMacOS() async throws {
        system.accept(password: "right")
        #expect(try await shares().open(target(), password: Self.right) == OpenedShare(mountPoint: "/Volumes/Public", wasMounted: false))
        let call = try #require(system.calls.value.first)
        #expect(call.password == "right" && !call.mayAsk)
        #expect(shares().mounted().map(\.share) == ["Public"])
    }

    @Test func oneThatIsMountedIsUsedAndNobodyIsAsked() async throws {
        system.table.change { $0 = [FakeSystem.share()] }
        #expect(try await shares().open(target(), password: noPassword) == OpenedShare(mountPoint: "/Volumes/Public", wasMounted: true))
        #expect(system.calls.value.isEmpty)
    }

    @Test func oneOfAnotherAccountIsNeitherUsedNorMountedTwice() async {
        system.table.change { $0 = [FakeSystem.share(user: "you")] }
        #expect(await reason { _ = try await shares().open(target(), password: noPassword) } == .otherAccount)
        #expect(system.calls.value.isEmpty)
    }

    @Test func aWrongPasswordIsAskedAgainUntilTheUserStops() async throws {
        system.accept(password: "right")
        let asked = Locked<[Bool]>([])
        _ = try await shares().open(target()) { rejected in
            asked.change { $0.append(rejected) }
            return Secret(asked.value.count < 3 ? "wrong" : "right")
        }
        #expect(asked.value == [false, true, true])
        system.table.change { $0 = [] }
        #expect(await reason { _ = try await shares().open(target()) { $0 ? nil : Secret("wrong") } } == .declined)
        #expect(system.table.value.isEmpty)
    }

    @Test func aGuestIsAskedNothingAndARefusalSaysSo() async {
        system.answer.change { $0 = { _ in throw ShareError(.wrongPassword) } }
        #expect(await reason { _ = try await shares().open(target("Public", .guest), password: noPassword) } == .guestRefused)
        #expect(system.calls.value.map(\.mayAsk) == [false])
    }

    @Test func macOSAsksWithoutAnAccountOrAShare() async throws {
        system.accept()
        _ = try await shares().open(target("Public", .ask), password: noPassword)
        #expect(try await shares().open(target(""), password: Self.right).mountPoint == "/Volumes/Chosen")
        #expect(system.calls.value.map(\.mayAsk) == [true, true])
    }

    @Test(arguments: [ShareError.Reason.unreachable, .shareMissing, .declined, .notAllowed, .nothingInCommon, .failed(5)])
    func aFailureIsReportedOnceAndTriedOnce(_ why: ShareError.Reason) async {
        system.answer.change { $0 = { _ in throw ShareError(why) } }
        #expect(await reason { _ = try await shares().open(target(), password: Self.right) } == why)
        #expect(system.calls.value.count == 1)
    }

    @Test func theFinderWasFaster() async throws {
        system.answer.change { $0 = { [table = system.table] _ in
            table.change { $0 = [FakeSystem.share()] }
            throw ShareError(.alreadyMounted)
        } }
        #expect(try await shares().open(target(), password: Self.right).wasMounted)
        // Under a name that does not tell which one it is
        system.table.change { $0 = [] }
        system.answer.change { $0 = { _ in throw ShareError(.alreadyMounted) } }
        #expect(await reason { _ = try await shares().open(target(), password: Self.right) } == .alreadyMounted)
    }

    @Test func aPathThatIsNoVolumeIsNotBelieved() async {
        system.answer.change { $0 = { _ in ["/etc"] } }
        #expect(await reason { _ = try await shares().open(target(), password: Self.right) } == .failed(0))
    }

    @Test func aSilentServerCanBeCancelled() async throws {
        system.hangs.change { $0 = true }
        let shares = shares()
        let task = Task { try await shares.open(target(), password: Self.right) }
        #expect(await eventually { system.calls.value.count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        system.hangs.change { $0 = false }
        system.accept()
        _ = try await shares.open(target(), password: Self.right)       // Nothing of the first try is in the way
    }

    @Test func twoPanesMountOnce() async throws {
        system.accept()
        system.hangs.change { $0 = true }
        let shares = shares(), asked = Locked(0)
        let tasks = (0..<3).map { _ in Task { try await shares.open(target()) { _ in asked.change { $0 += 1 }; return Secret("x") } } }
        #expect(await eventually { system.calls.value.count == 1 })
        system.hangs.change { $0 = false }
        for task in tasks { #expect(try await task.value.mountPoint == "/Volumes/Public") }
        #expect(system.calls.value.count == 1 && asked.value == 1)
    }

    @Test func whoWaitsGoesOnWhenTheFirstGivesUp() async throws {
        system.accept()
        system.hangs.change { $0 = true }
        let shares = shares()
        let first = Task { try await shares.open(target(), password: Self.right) }
        #expect(await eventually { system.calls.value.count == 1 })
        let second = Task { try await shares.open(target(), password: Self.right) }
        first.cancel()
        _ = await first.result
        system.hangs.change { $0 = false }
        #expect(try await second.value.mountPoint == "/Volumes/Public")
    }

    // MARK: A server that is gone

    @Test func aStuckShareIsAskedOnceAndAgainWhenItIsBack() async throws {
        system.hangs.change { $0 = true }
        let shares = shares(.milliseconds(20))
        #expect(await reason { _ = try await shares.look([], on: "/Volumes/a") } == .notAnswering)
        #expect(await reason { _ = try await shares.look([], on: "/Volumes/a") } == .notAnswering)
        #expect(system.looks.value == 1, "each question costs a thread")
        system.hangs.change { $0 = false }
        #expect(await eventually { (try? await shares.look(["x"], on: "/Volumes/a")) == .folder("/Volumes/a/x") })
    }

    // MARK: Disconnecting

    @Test func openFilesKeepAShareUnlessForced() async throws {
        system.table.change { $0 = [FakeSystem.share()] }
        system.unmountAnswer.change { $0 = ShareError(.busy(app: "TextEdit")) }
        let shares = shares()
        #expect(await reason { try await shares.disconnect("/Volumes/Public") } == .busy(app: "TextEdit"))
        #expect(system.unmounts.value == [false] && shares.mounted().count == 1, "never forced by itself")
        try await shares.disconnect("/Volumes/Public", force: true)
        #expect(shares.mounted().isEmpty)
        try await shares.disconnect("/Volumes/Public")
        #expect(system.unmounts.value == [false, true], "it is gone, so there is nothing to do")
    }

    @Test func aSilentServerDoesNotHoldTheDisconnect() async {
        system.table.change { $0 = [FakeSystem.share()] }
        system.hangs.change { $0 = true }
        #expect(await reason { try await shares(.milliseconds(20)).disconnect("/Volumes/Public") } == .notAnswering)
        system.hangs.change { $0 = false }
    }
}

/// The real macOS, on a disk image: a volume that is refused, forced and looked at. No share is mounted.
@Suite(.serialized) struct SystemSharesTests {
    @Test func aVolumeIsKeptWhileAFileIsOpenAndGoesWhenForced() async throws {
        let volume = try ScratchVolume(), system = SystemShares()
        let mount = try #require(Mount.all().first { $0.path.hasSuffix(volume.url.path) }), point = mount.path
        // Unmounting leaves the disk image attached, and `ScratchVolume` finds it by its mount point only
        defer {
            if !Mount.all().contains(where: { $0.path == point }) {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", "-quiet", "-force", mount.source]
                #expect(throws: Never.self) { try detach.run() }
                detach.waitUntilExit()
                #expect(detach.terminationStatus == 0)
            }
        }
        let file = volume.url.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        guard case .busy = await reason({ try await system.unmount(point, force: false) }) else {
            Issue.record("must be refused")
            return
        }
        #expect(system.mounts().contains { $0.path == point })
        try await system.unmount(point, force: true)
        #expect(!system.mounts().contains { $0.path == point })
        try? handle.close()
    }

    @Test func onlyWhatIsOnTheVolumeIsFound() async throws {
        let dir = try FaultFixture.tempDir("nspace-shares"), system = SystemShares()
        defer { FaultFixture.remove(dir) }
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("docs/é"), withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("docs/a.txt"))
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("out").path, withDestinationPath: "/etc")
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("in").path, withDestinationPath: "docs")
        #expect(try await system.look([], on: dir.path) == .folder(dir.path))
        #expect(try await system.look(["docs", "é"], on: dir.path) == .folder(dir.path + "/docs/é"))
        #expect(try await system.look(["in"], on: dir.path) == .folder(dir.path + "/in"))
        #expect(try await system.look(["docs", "a.txt"], on: dir.path) == .file(dir.path + "/docs/a.txt"))
        for (names, why) in [(["nope"], ShareError.Reason.folderMissing), ([".."], .folderMissing), (["a/../.."], .folderMissing), (["out"], .leadsOut), (["out", "hosts"], .leadsOut)] {
            #expect(await reason { _ = try await system.look(names, on: dir.path) } == why, "\(names)")
        }
    }

    @Test func aRequestCancelledBeforeItStartsMountsNothing() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SystemShares().mount(target(host: "invalid.invalid"), password: nil, mayAsk: false)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
