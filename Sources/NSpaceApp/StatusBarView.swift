import AppKit
import NetworkShares
import NSpaceContracts

/// Pane bottom status bar (QSpace style, 24pt): "N items (M selected)" on the left, "X GB available" on the right.
/// Volume capacity is read once per directory change/tab switch (read-only cost at statfs level), never polled: north star zero idle power.
@MainActor
final class StatusBarView: NSView {
    private let countLabel = NSTextField(labelWithString: "")
    private let spaceLabel = NSTextField(labelWithString: "")
    /// Selection pill (10% accent background, corner radius = height/2, tabular digits): shown only with a selection; otherwise only the total countLabel stays
    private let selectionPill = NSView()
    private let selectionLabel = NSTextField(labelWithString: "")

    /// The state of the server, in place of the free space, which is only known for this Mac
    private let serverIcon = NSImageView()
    private let serverLabel = NSTextField(labelWithString: "")
    private let serverButton = NSButton(title: "", target: nil, action: nil)
    private var server: ServerStatus?
    var onServerAction: (() -> Void)?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        // Count/available capacity: tabular digits (tabular-nums) so numbers do not jitter on refresh (Tufte)
        for label in [countLabel, spaceLabel, serverLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }

        serverIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        serverIcon.contentTintColor = .systemOrange
        serverIcon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        serverIcon.makeDecorative()       // The label beside it says it in words
        serverButton.bezelStyle = .rounded
        serverButton.controlSize = .mini
        serverButton.font = .systemFont(ofSize: NSFont.systemFontSize(for: .mini))
        serverButton.target = self
        serverButton.action = #selector(serverTapped)
        let trailing = NSStackView(views: [serverIcon, serverLabel, serverButton, spaceLabel])
        trailing.orientation = .horizontal
        trailing.spacing = 4
        trailing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailing)
        // In a narrow pane the text gives way first and the button last, and none of them widens the window
        serverLabel.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        serverButton.setContentCompressionResistancePriority(.init(480), for: .horizontal)

        // Selection pill (modeled on the stash count pill): 16pt centered in the 24pt bar, corner radius 8 = height/2
        selectionPill.wantsLayer = true
        selectionPill.layer?.cornerRadius = 8
        selectionPill.isHidden = true
        selectionPill.identifier = .init("statusSelectionPill")
        selectionPill.translatesAutoresizingMaskIntoConstraints = false
        selectionLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        selectionLabel.textColor = .labelColor
        selectionLabel.lineBreakMode = .byTruncatingTail
        selectionLabel.translatesAutoresizingMaskIntoConstraints = false
        selectionPill.addSubview(selectionLabel)
        addSubview(selectionPill)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            countLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            selectionPill.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 8),
            selectionPill.centerYAnchor.constraint(equalTo: centerYAnchor),
            selectionPill.heightAnchor.constraint(equalToConstant: 16),
            selectionLabel.leadingAnchor.constraint(equalTo: selectionPill.leadingAnchor, constant: 8),
            selectionLabel.trailingAnchor.constraint(equalTo: selectionPill.trailingAnchor, constant: -8),
            selectionLabel.centerYAnchor.constraint(equalTo: selectionPill.centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            selectionPill.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),
        ])
        show(nil)
        applyAccentColor()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .nspaceThemeChanged, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    deinit { NotificationCenter.default.removeObserver(self) }

    var testTexts: (count: String, space: String) { (countLabel.stringValue, spaceLabel.stringValue) }

    // MARK: Server

    var testServer: (text: String, isWarning: Bool, action: String?) {
        (serverLabel.isHidden ? "" : serverLabel.stringValue, !serverIcon.isHidden, serverButton.isHidden ? nil : serverButton.title)
    }

    func updateServer(_ status: ServerStatus?) {
        guard status != server else { return }
        let before = server
        server = status
        show(status)
        // Said when the server goes and when it is back, not with every minute of age or attempt to reconnect
        guard window?.isKeyWindow == true, before?.isWarning ?? false != status?.isWarning ?? false else { return }
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
            .announcement: status.map { [$0.text, $0.explanation].compactMap { $0 }.joined(separator: ". ") } ?? L10n.t("remote.status.back"),
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    private func show(_ status: ServerStatus?) {
        serverLabel.stringValue = status?.text ?? ""
        serverLabel.toolTip = [status?.text, status?.explanation].compactMap { $0 }.joined(separator: "\n")
        serverLabel.setAccessibilityHelp(status?.explanation)
        serverLabel.isHidden = status == nil
        serverIcon.isHidden = status?.isWarning != true
        serverButton.title = status?.action ?? ""
        serverButton.setAccessibilityLabel(status?.action ?? L10n.t("remote.status.reconnect"))
        serverButton.toolTip = status?.explanation
        serverButton.isHidden = status?.action == nil
    }

    @objc private func serverTapped() { onServerAction?() }

    /// UISelfTest probe: whether the selection pill is currently visible
    var selectionPillVisible: Bool { !selectionPill.isHidden }

    /// Pill background is 10% accent (appearance-aware: re-resolved on light/dark or accent changes; see StashShelfView.applyAccentColors)
    private func applyAccentColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selectionPill.layer?.backgroundColor = Theme.accent.withAlphaComponent(0.10).cgColor
        }
    }

    @objc private func themeChanged() { applyAccentColor() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAccentColor()
    }

    // Appearance-aware opaque backing: updateLayer re-resolves it on light/dark switches. Without a backing,
    // this 24pt status bar was invisible in dark mode self-rendered screenshots (item count/free space unreadable).
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }

    /// Counts: countLabel always shows the total "N items"; with a selection the pill shows "M selected · size", otherwise the pill is hidden
    /// `leftOut` items exist on the server and are not in the list.
    func update(itemCount: Int, selectedCount: Int, selectedBytes: Int64, leftOut: Int = 0) {
        countLabel.stringValue = String(format: L10n.t("status.items"), itemCount)
            + (leftOut > 0 ? " · " + L10n.f("status.leftOut", leftOut) : "")
        if selectedCount > 0 {
            let sizeStr = selectedBytes > 0 ? Formatters.size.string(fromByteCount: selectedBytes) : ""
            selectionLabel.stringValue = sizeStr.isEmpty
                ? String(format: L10n.t("status.selectedCount"), selectedCount)
                : String(format: L10n.t("status.selectedPill"), selectedCount, sizeStr)
            selectionPill.isHidden = false
        } else {
            selectionPill.isHidden = true
        }
    }

    /// Free space on the right: reads the important-usage available capacity of the current directory's volume (read once, never polled);
    /// left blank when unreadable or 0 (read-only volumes, DMGs, etc.) rather than showing a misleading "0 KB available".
    /// Blank on a server too: this Mac's free space says nothing about it.
    func updateVolume(for location: FileLocation) {
        // The server of a share may be gone, and the main thread must not wait to find out
        if let share = location.localURL.flatMap({ Mount.network(at: $0.path) }) { return showSpace(share.available) }
        let capacity = (try? location.localURL?.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        showSpace(capacity)
    }

    private func showSpace(_ capacity: Int64) {
        spaceLabel.stringValue = capacity > 0
            ? String(format: L10n.t("status.available"), Formatters.size.string(fromByteCount: capacity))
            : ""
    }
}
