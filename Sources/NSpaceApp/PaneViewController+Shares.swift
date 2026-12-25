import AppKit
import NSpaceContracts

/// A pane on a share that is not mounted keeps its place, says so, and offers to connect. It goes to the folder by itself as soon
/// as the share is there and its server answers, whoever mounted it.
extension PaneViewController {
    private var shareCenter: ConnectionCenter? { coordinator?.connections ?? .current }

    /// The place to save for a folder of this Mac: on a share, that of its connection, which can be connected again
    func savedLocation(of location: FileLocation) -> FileLocation {
        location.localURL.flatMap { shareCenter?.sharePlace(of: $0) }.map(FileLocation.remote) ?? location
    }

    /// Before a folder is read: one on a share that went away is shown as the place it was
    func noteLostShare() {
        guard let url = activeTab.browser.location.localURL, let place = shareCenter?.lostShare(of: url) else { return }
        activeTab.browser.replace(with: .remote(place))
    }

    var isOnMissingShare: Bool { shareCenter?.isShare(activeTab.browser.location) ?? false }

    /// `connecting` only when the user asked: nothing is mounted by itself
    func findShare(connecting: Bool = false) {
        let place = activeTab.browser.location
        guard isOnMissingShare, let center = shareCenter, let remote = place.remote else { return }
        guard connecting || shareTask == nil else { return }
        shareTask?.cancel()
        if connecting { showPathHint(L10n.t("addressbar.connecting"), color: .secondaryLabelColor) }
        let key = UUID()
        shareKey = key
        shareTask = Task { [weak self] in
            var folder: FileLocation?
            var failure: (any Error)?
            do {
                folder = connecting
                    ? try await center.open(remote.connection, at: "/" + remote.components.map(\.name.value).joined(separator: "/")).location
                    : try await center.findMounted(place)
            } catch { failure = error }
            guard let self, self.shareKey == key else { return }
            self.shareTask = nil
            if connecting { self.hidePathHint() }
            guard self.activeTab.browser.location == place else { return }
            if let folder {
                self.activeTab.browser.replace(with: folder)
                self.applyLocation()
            } else if connecting, let failure, !(failure is CancellationError) {
                self.flashPathHint(RemoteErrorText.message(for: failure, quoting: false))
            }
        }
    }

    func stopFindingShare() {
        guard shareTask != nil else { return }
        shareTask?.cancel()
        shareTask = nil
        shareKey = nil
        hidePathHint()
    }

    @objc func volumeArrived(_ note: Notification) { findShare() }

    @objc func volumeWentAway(_ note: Notification) {
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        leaveShare(at: url.path)
    }

    func leaveShare(at mountPoint: String) {
        guard let here = activeTab.browser.location.localURL?.path, here == mountPoint || here.hasPrefix(mountPoint + "/") else { return }
        noteLostShare()
        if isOnMissingShare { applyLocation() }
    }
}
