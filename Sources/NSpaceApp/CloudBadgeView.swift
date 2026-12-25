import AppKit
import CloudStatus

/// How a state looks and reads. Each has a symbol of its own, so no colour is needed to tell them apart.
@MainActor
enum CloudLook {
    static func symbol(_ state: CloudState) -> String {
        switch state {
        case .inCloud: "icloud.and.arrow.down"
        case .downloading: "arrow.down.circle"
        case .uploading: "icloud.and.arrow.up"
        case .waitingToUpload: "icloud.dashed"
        case .downloaded: "checkmark.icloud"
        case .failed: "exclamationmark.icloud"
        }
    }

    /// For the tooltip and VoiceOver
    static func text(_ facts: CloudFacts, _ progress: CloudProgress? = nil) -> String {
        let percent = percent(progress)
        switch facts.state {
        case .inCloud: return L10n.t("cloud.state.inCloud")
        case .downloading: return percent.map { L10n.f("cloud.state.downloadingPercent", $0) } ?? L10n.t("cloud.state.downloading")
        case .uploading: return percent.map { L10n.f("cloud.state.uploadingPercent", $0) } ?? L10n.t("cloud.state.uploading")
        case .waitingToUpload: return L10n.t("cloud.state.waiting")
        case .downloaded: return L10n.t(facts.isFolder ? "cloud.state.folderHere" : "cloud.state.downloaded")
        case .failed(let problem): return L10n.f("cloud.state.failed", problem)
        }
    }

    /// "42%", or nil while the cloud's process does not say
    static func percent(_ progress: CloudProgress?) -> String? {
        progress?.fraction.map { $0.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down)) }
    }
}

/// The state of one item, next to its name. Zero width for an item in no cloud folder. It follows its item only while in a window.
@MainActor
final class CloudBadgeView: NSStackView {
    private let icon = NSImageView()
    private let percent = NSTextField(labelWithString: "")
    private var url: URL?
    private var center: CloudCenter?
    private(set) var shownSymbol: String?
    /// What VoiceOver reads. nil for an item in no cloud folder.
    private(set) var stateText: String?
    /// For a parent that is one element and reads the state in its own name
    var onChange: (() -> Void)?

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 2
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        icon.makeDecorative()
        percent.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        percent.textColor = .secondaryLabelColor
        percent.setAccessibilityElement(false)
        percent.cell?.setAccessibilityElement(false)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(.staticText)
        show(nil, nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    /// nil = an item with no file on this Mac, or none at all
    func follow(_ url: URL?) {
        guard url != self.url else {
            // The same item again after a reload: its state may be new
            if let url, let center { center.follow(url, self) }
            return
        }
        release()
        self.url = url
        show(nil, nil)
        attach()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() } else { attach() }
    }

    private func attach() {
        guard window != nil, center == nil, let url else { return }
        let center = CloudCenter.current
        self.center = center
        center.follow(url, self)
    }

    private func release() {
        if let url { center?.unfollow(url, self) }
        center = nil
    }

    func show(_ facts: CloudFacts?, _ progress: CloudProgress?) {
        let text = facts.map { CloudLook.text($0, progress) }
        defer { if text != stateText { stateText = text; onChange?() } }
        toolTip = text
        setAccessibilityLabel(text)
        setAccessibilityElement(text != nil)
        let isTransfer = facts?.state == .downloading || facts?.state == .uploading
        place(percent, (isTransfer ? CloudLook.percent(progress) : nil).map { percent.stringValue = $0 } != nil)
        let symbol = facts.map { CloudLook.symbol($0.state) }
        guard symbol != shownSymbol else { return }
        shownSymbol = symbol
        icon.image = symbol.flatMap { NSImage.officialSymbol($0) }
        if symbol != nil { place(icon, true, first: true) } else { place(icon, false) }
    }

    /// Only what shows is in the stack, so that an empty badge takes no width
    private func place(_ view: NSView, _ isShown: Bool, first: Bool = false) {
        guard (view.superview != nil) != isShown else { return }
        if isShown { insertArrangedSubview(view, at: first ? 0 : arrangedSubviews.count) } else { view.removeFromSuperview() }
    }

    var testPercent: String? { percent.superview == nil ? nil : percent.stringValue }
}
