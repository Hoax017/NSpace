import Testing
import Foundation
import NSpaceTestSupport
@testable import VolumeInfo

/// Black-box acceptance: real system volumes (no fakes or mocks)
@Suite struct VolumeInfoTests {
    @Test func volumesContainRootWithCapacity() {
        let vols = VolumeInfo().volumes()
        #expect(!vols.isEmpty)
        let root = vols.first { $0.isRoot }
        #expect(root != nil)
        #expect((root?.totalCapacity ?? 0) > 0)
        #expect((root?.availableCapacity ?? 0) > 0)
        #expect(root?.isEjectable != true)
    }

    /// Read from the kernel's table, in the order and with the names macOS gives
    @Test func theVolumesAreThoseOfMacOS() {
        let expected = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        #expect(Set(VolumeInfo().volumes().map(\.url.path)) == Set(expected.map(\.path)))
    }

    /// The numbers of the table are enough: nothing at this path exists, and nothing asks
    @Test func aShareIsDescribedWithoutAskingIt() {
        var info = statfs()
        (info.f_bsize, info.f_blocks, info.f_bavail, info.f_flags) = (4096, 1000, 10, UInt32(MNT_RDONLY))
        let share = VolumeInfo.networkVolume(URL(fileURLWithPath: "/Volumes/no-such-share", isDirectory: true), info)
        #expect(share.name == "no-such-share" && share.totalCapacity == 4_096_000 && share.availableCapacity == 40_960)
        #expect(share.isNetwork && share.isEjectable && share.isReadOnly && !share.isRoot)
        info.f_blocks = .max
        #expect(VolumeInfo.networkVolume(share.url, info).totalCapacity >= 0, "a number from a server cannot stop the app")
    }

    @Test func ejectRootFailsClassified() {
        // The root volume cannot be ejected: must throw a classified error, not crash
        do {
            try VolumeInfo().eject(URL(fileURLWithPath: "/"))
            Issue.record("Ejecting the root volume should fail")
        } catch let e as VolumeError {
            #expect(e.errorClass == .external)
        } catch {
            Issue.record("Unclassified error:\(error)")
        }
    }
}
