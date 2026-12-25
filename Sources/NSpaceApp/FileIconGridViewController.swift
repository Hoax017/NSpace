import AppKit
import QuickLookUI
import UniformTypeIdentifiers
import NSpaceContracts
import IconThumb
import FileMetadata
import KeyboardSelection
import ViewStyles

/// Icon grid collection view that reports interaction: a click requests activation of the owning pane; context menu hook;
/// space for Quick Look, double click to open; Return doesn't support rename (an honest beep, no pretending)
@MainActor
final class IconGridCollectionView: NSCollectionView {
    var onInteract: (() -> Void)?
    /// Context menu provider: the argument is the clicked item (nil means empty space, using the directory-level menu)
    var menuProvider: ((IndexPath?) -> NSMenu?)?
    var onSpace: (() -> Void)?
    var onDoubleClick: ((IndexPath) -> Void)?
    /// An arrow key while keyboard selection is under way. True = handled.
    var onCursorKey: ((NSEvent) -> Bool)?

    override func mouseDown(with event: NSEvent) {
        onInteract?()
        super.mouseDown(with: event)
        // Double click: selection was handled by super; dispatch open
        if event.clickCount == 2 {
            let point = convert(event.locationInWindow, from: nil)
            if let ip = indexPathForItem(at: point) { onDoubleClick?(ip) }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onInteract?()
        super.rightMouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        onInteract?()
        return super.becomeFirstResponder()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onInteract?()
        let point = convert(event.locationInWindow, from: nil)
        let ip = indexPathForItem(at: point)
        // Right-clicking an unselected item → make it the only selection first (Finder semantics)
        if let ip, !selectionIndexPaths.contains(ip) {
            deselectAll(nil)
            selectItems(at: [ip], scrollPosition: [])
        }
        return menuProvider?(ip)
    }

    override func keyDown(with event: NSEvent) {
        // Plain ⌘↑/⌘↓ reaching the grid = navigation menu not wired (disabled state): swallow it, so default selection jumps can't replace navigation semantics (I-39);
        // combos with ⇧/⌥/⌃ aren't swallowed and keep system behaviour
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.keyCode == 125 || event.keyCode == 126 { return }
        // Space (49) Quick Look; Return (36/76): the icon view has no inline rename, so an honest beep
        if event.keyCode == 49, let onSpace {
            onSpace()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            NSSound.beep()
            return
        }
        if onCursorKey?(event) == true { return }
        super.keyDown(with: event)
    }
}

/// Icon grid cell: icon (size follows the slider) + two-line truncated file name + rounded selection background
@MainActor
final class FileIconItem: NSCollectionViewItem {
    static let reuseID = NSUserInterfaceItemIdentifier("fileIconItem")

    private let backdrop = NSView()
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let tagDots = TagDotsView()
    private let cloudBadge = CloudBadgeView()
    private var baseInk = NSColor.labelColor
    private var tint: NSColor?
    private var labelBelow: [NSLayoutConstraint] = []
    private var labelBeside: [NSLayoutConstraint] = []
    private var sideIconWidth: NSLayoutConstraint!

    override func loadView() {
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 6
        backdrop.translatesAutoresizingMaskIntoConstraints = false

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 11)
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let root = NSView()
        root.addSubview(backdrop)
        root.addSubview(icon)
        root.addSubview(label)
        tagDots.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tagDots)
        cloudBadge.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(cloudBadge)
        NSLayoutConstraint.activate([
            cloudBadge.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            cloudBadge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            tagDots.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            tagDots.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            backdrop.topAnchor.constraint(equalTo: root.topAnchor, constant: 2),
            backdrop.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -2),
            backdrop.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 2),
            backdrop.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -2),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            label.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
        ])
        labelBelow = [
            // Icon area: 16 side padding makes a square (itemSize = icon side + 32)
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            icon.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            label.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -4),
        ]
        sideIconWidth = icon.widthAnchor.constraint(equalToConstant: 80)
        labelBeside = [
            sideIconWidth,
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ]
        NSLayoutConstraint.activate(labelBelow)
        view = root
        imageView = icon
        textField = label
        // One element an item, with its tags in the name, and not a picture, a text and dots
        icon.makeDecorative()
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.image)
        root.setAccessibilityChildren([])
        cloudBadge.onChange = { [weak self] in self?.nameElement() }
    }

    private func nameElement() {
        view.setAccessibilityLabel([label.stringValue, tagDots.accessibilityLabel(), cloudBadge.stateText].compactMap { $0 }.joined(separator: ", "))
    }

    override var isSelected: Bool { didSet { updateSelection() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { updateSelection() } }

    private func updateSelection() {
        applyInk()
        let active = isSelected || highlightState == .forSelection
        backdrop.layer?.backgroundColor = active
            ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.30).cgColor
            : NSColor.clear.cgColor
        backdrop.layer?.borderColor = NSColor.selectedContentBackgroundColor.cgColor
        backdrop.layer?.borderWidth = active && DisplayNeeds.needsOutlines ? 2 : 0
        view.setAccessibilitySelected(isSelected)
    }

    func apply(_ layout: IconLayout) {
        _ = view
        let beside = layout.label == .right
        NSLayoutConstraint.deactivate(beside ? labelBelow : labelBeside)
        NSLayoutConstraint.activate(beside ? labelBeside : labelBelow)
        sideIconWidth.constant = CGFloat(layout.iconSize)
        label.alignment = beside ? .left : .center
    }

    func configure(icon image: NSImage, name: String, dimmed: Bool) {
        icon.image = image
        icon.alphaValue = dimmed ? 0.5 : 1.0
        label.stringValue = name
        baseInk = dimmed ? .secondaryLabelColor : .labelColor
        tint = nil
        view.setAccessibilityHelp(dimmed ? L10n.t("file.dimmed") : nil)
        nameElement()
        applyInk()
    }

    func decorate(_ decoration: FileDecoration) {
        tagDots.show(decoration.tags)
        cloudBadge.follow(decoration.file)
        nameElement()
        tint = decoration.tint
        if let image = decoration.icon { icon.image = image }
        applyInk()
    }

    private func applyInk() {
        label.textColor = isSelected ? baseInk : (tint ?? baseInk)
    }

    /// Thumbnail arrived: swap the image without rebuilding (keeps selection state)
    func setIcon(_ image: NSImage) {
        icon.image = image
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        icon.image = nil
        icon.alphaValue = 1.0
        label.stringValue = ""
        tagDots.show([])
        cloudBadge.follow(nil)
        tint = nil
    }
}

/// Icon grid view (M9 ⌘1): NSCollectionView + FlowLayout, icons adjustable 48~128 (slider, app-level preference).
/// Shares one DirectoryViewModel with the list (onUpdate multicast); this layer only consumes reads (BG-1: no write-type file APIs);
/// thumbnails are requested async for visible items only and cancelled on scroll-out/suspend (north star of zero waste); semantics match the list:
/// double-click opens, context menu reuses the builder, drag-out/drop use the same volume rules, space for Quick Look.
/// Inline rename isn't supported in this phase (the menu item is honestly grayed out, no faking).
@MainActor
final class FileIconGridViewController: NSViewController, FileRevealTarget, LocationAwareView {
    let model: DirectoryViewModel
    weak var coordinator: FileOpsCoordinator?
    var onNavigate: ((FileLocation) -> Void)?
    var onInteract: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    var onContentChange: (() -> Void)?
    /// The owner changed the layout here, by slider or menu
    var onLayoutChange: (() -> Void)?

    private let collectionView = IconGridCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let sizeSlider = NSSlider()
    private let optionsButton = NSButton()
    /// The item Space acts on, while keyboard selection is under way
    private var keyboardCursor: IndexPath? { didSet { placeKeyboardCursor() } }
    private let keyboardCursorView = KeyboardCursorView()

    /// Target to reveal (select) after an operation completes; the icon view has no inline rename, so the rename flag is ignored
    var pendingReveal: PendingReveal?

    /// Selected item cache (I-32): updated on selection change, the source of truth for restoring selection in applySnapshot.
    /// Looking up selectionIndexPaths directly would mis-map (model.items is already new), making the selection "drift" to the top item after a delete.
    private var selectionCache: Set<ItemKey> = []

    // Grouped view state (M26 v2): the single source of truth for section ↔ model index mapping; never scatter index arithmetic elsewhere.
    // Ungrouped it's one full section (identity mapping); grouped it's one section per group.
    private var sections: [FileGrouping.Group] = []
    // Collapsing was dropped (owner request: group headers are printed on a background strip, not expandable controls).
    // Keeping an always-empty set would leave a half-implementation that "looks collapsible but isn't", so the whole thing was removed.
    private var groupFilterKey: String?
    private let filterPill = FilterPillButton(frame: .zero)

    // Decoration state (derived display layer, disposable at any time)
    private var thumbOverlay: [URL: NSImage] = [:]
    private var thumbTasks: [URL: Task<Void, Never>] = [:]
    /// Thumbnail eligibility cached per UTType (no repeated conforms work on the scroll path)
    private static var thumbEligible: [String: Bool] = [:]

    /// What this view lays out now: the folder's style if it has one, otherwise the app-level preference shared by all pane grids
    private(set) var iconLayout = Preferences.iconLayout
    /// Set while a folder's style decides the layout. Changes then stay with the folder.
    private var folderLayout: IconLayout?

    var focusTarget: NSView { collectionView }

    /// Current directory (destination of empty-space Copy Path / New / Paste; same semantics as the list view)
    var currentLocation: FileLocation { model.location }

    init(model: DirectoryViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        model.addOnUpdate { [weak self] in self?.applySnapshot() }
        model.addOnMetadataChange { [weak self] in self?.showMetadataChange() }
        model.addOnError { [weak self] message in self?.showEmptyState(message) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    override func loadView() {
        flowLayout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        flowLayout.sectionHeadersPinToVisibleBounds = true   // M26 v2: floating group headers (matches the list's floatsGroupRows)

        collectionView.collectionViewLayout = flowLayout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(FileIconItem.self, forItemWithIdentifier: FileIconItem.reuseID)
        collectionView.register(IconGroupHeaderView.self,
                                forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                                withIdentifier: IconGroupHeaderView.reuseID)
        collectionView.onInteract = { [weak self] in self?.onInteract?() }
        collectionView.menuProvider = { [weak self] _ in self?.buildMenu() }
        collectionView.onSpace = { [weak self] in self?.toggleQuickLook(nil) }
        collectionView.onCursorKey = { [weak self] event in self?.handleCursorKey(event) ?? false }
        collectionView.onDoubleClick = { [weak self] ip in
            guard let self, let file = self.fileItem(at: ip) else { return }
            self.open(file)
        }
        // Drag: same semantics as the list (drag out NSURL; drop on a directory item or empty space = current directory, ⌥ copies)
        collectionView.registerForDraggedTypes(ItemPasteboard.types)
        collectionView.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        collectionView.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: false)

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // Scroll/size change → recompute thumbnail requests for visible items (requests only for visible items, cancelled on scroll-out)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        // Grouping toggle broadcast: rebuild sections, takes effect at once (shares the notification with the list)
        NotificationCenter.default.addObserver(
            self, selector: #selector(groupingChanged(_:)),
            name: Notification.Name.nspaceGroupingChanged, object: nil)

        // Bottom bar: icon size slider (4pt grid: height 24, right edge 8)
        let separator = NSBox()
        separator.boxType = .separator
        let bottomBar = NSView()
        sizeSlider.minValue = Double(IconLayout.sizes.lowerBound)
        sizeSlider.maxValue = Double(IconLayout.sizes.upperBound)
        sizeSlider.doubleValue = Double(iconLayout.iconSize)
        sizeSlider.isContinuous = true
        sizeSlider.controlSize = .small
        sizeSlider.target = self
        sizeSlider.action = #selector(sliderChanged(_:))
        sizeSlider.toolTip = L10n.t("iconGrid.sizeTooltip")
        sizeSlider.setAccessibilityLabel(L10n.t("iconGrid.sizeTooltip"))
        let optionsTitle = L10n.t("menu.iconOptions")
        optionsButton.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: optionsTitle)
        optionsButton.isBordered = false
        optionsButton.toolTip = optionsTitle
        optionsButton.setAccessibilityLabel(optionsTitle)
        optionsButton.contentTintColor = .secondaryLabelColor
        optionsButton.target = self
        optionsButton.action = #selector(showOptionsMenu(_:))
        filterPill.target = self
        filterPill.action = #selector(clearGroupFilter(_:))
        filterPill.isHidden = true
        for sub in [separator, sizeSlider, optionsButton, filterPill] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            bottomBar.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: bottomBar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            sizeSlider.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -8),
            sizeSlider.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
            sizeSlider.widthAnchor.constraint(equalToConstant: 120),
            optionsButton.trailingAnchor.constraint(equalTo: sizeSlider.leadingAnchor, constant: -8),
            optionsButton.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
            filterPill.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 8),
            filterPill.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
        ])

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let root = NSView()
        for sub in [scrollView, bottomBar, emptyLabel] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 24),
            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 20),
        ])
        view = root
        applyIconLayout()
        applySnapshot()   // The shared model usually already has a snapshot (the list loads first), so present it directly
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        // Another pane may have changed the app-level preference: align on appear
        if folderLayout == nil, Preferences.iconLayout != iconLayout { adopt(Preferences.iconLayout) }
    }

    // MARK: Icon size (slider, app-level UserDefaults)

    @objc private func sliderChanged(_ sender: NSSlider) {
        change { $0.iconSize = Int(sender.doubleValue.rounded()) }
    }

    /// The owner's change: stays with the folder when it has a layout, otherwise goes to the preference
    private func change(_ edit: (inout IconLayout) -> Void) {
        var next = iconLayout
        edit(&next)
        next = IconLayout(iconSize: next.iconSize, spacing: next.spacing, label: next.label)
        guard next != iconLayout else { return }
        if folderLayout != nil { folderLayout = next } else { Preferences.iconLayout = next }
        adopt(next)
        onLayoutChange?()
    }

    /// A folder's style took over, or (nil) let go
    func setFolderLayout(_ layout: IconLayout?) {
        folderLayout = layout
        adopt(layout ?? Preferences.iconLayout)
    }

    /// From now on, changes to the layout stay with this folder
    func keepLayoutWithFolder() { folderLayout = iconLayout }

    private func adopt(_ layout: IconLayout) {
        guard layout != iconLayout else { return }
        let positionChanged = layout.label != iconLayout.label
        let thumbnailChanged = layout.thumbnailSize != iconLayout.thumbnailSize
        iconLayout = layout
        guard isViewLoaded else { return }
        sizeSlider.doubleValue = Double(layout.iconSize)
        applyIconLayout()
        if thumbnailChanged {
            cancelDecorationWork()
            thumbOverlay.removeAll()
        }
        if positionChanged || thumbnailChanged { rebuildAndReloadPreservingSelection() }
        refreshVisibleDecorations()
    }

    private func applyIconLayout() {
        let cell = iconLayout.itemSize
        flowLayout.itemSize = NSSize(width: cell.width, height: cell.height)
        flowLayout.minimumInteritemSpacing = CGFloat(iconLayout.spacing)
        flowLayout.minimumLineSpacing = CGFloat(iconLayout.spacing)
        for item in collectionView.visibleItems() { (item as? FileIconItem)?.apply(iconLayout) }
        flowLayout.invalidateLayout()
        keyboardCursor = nil
    }

    var testFlowLayout: NSCollectionViewFlowLayout? { flowLayout }

    // MARK: Icon options menu (the button beside the slider, and View > View Options)

    @objc private func showOptionsMenu(_ sender: NSButton) {
        let menu = NSMenu()
        IconOptionsMenu.addItems(to: menu, target: self)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    @objc func setIconSpacing(_ sender: NSMenuItem) { change { $0.spacing = sender.tag } }

    @objc func setIconLabelPosition(_ sender: NSMenuItem) {
        guard let position = sender.representedObject as? String, let label = IconLabelPosition(rawValue: position) else { return }
        change { $0.label = label }
    }

    // MARK: Snapshot presentation

    private var lastSnapshotLocation: FileLocation?

    private func applySnapshot() {
        if lastSnapshotLocation != model.location {
            lastSnapshotLocation = model.location
            cancelDecorationWork()
        }
        // Same-directory refreshes clear the thumbnail overlay too: file contents may have changed (the IconThumb cache key includes mtime)
        thumbOverlay.removeAll()
        emptyLabel.isHidden = true
        keyboardCursor = nil           // Positions mean something else after a refresh
        let kept = selectionCache   // I-32: source of truth for the actual pre-delete selection (not the shifted selectionIndexPaths)
        rebuildSections()              // M26 v2: rebuild the section ↔ model mapping when grouped (before reloadData)
        collectionView.reloadData()
        select(kept.map(\.location), scroll: false)   // An empty set goes through too → deselectAll clears explicitly (deleted items don't "drift" onto new ones)
        if model.items.isEmpty, let text = model.emptyText { showEmptyState(text) }
        if !model.items.isEmpty { Announcer.sayEmpty(nil, in: model.location, from: collectionView) }
        revealPendingIfPossible()
        refreshVisibleDecorations()
        onContentChange?()
    }

    private func showEmptyState(_ message: String) {
        emptyLabel.stringValue = message
        emptyLabel.isHidden = false
        Announcer.sayEmpty(message, in: model.location, from: collectionView)
    }

    /// Tags arrived or changed: visible items update in place, and items scrolled in later read them when built
    private func showMetadataChange() {
        for ip in collectionView.indexPathsForVisibleItems() {
            guard let cell = collectionView.item(at: ip) as? FileIconItem,
                  let file = fileItem(at: ip) else { continue }
            cell.decorate(FileDecoration(file, model.metadata[file], largeIcon: true))
        }
    }

    /// Redraws visible items only (cut dimming changed; no rebuild or disk re-read needed)
    func redraw() {
        for ip in collectionView.indexPathsForVisibleItems() {
            guard let cell = collectionView.item(at: ip) as? FileIconItem,
                  let file = fileItem(at: ip) else { continue }
            let cut = coordinator?.isCut(file.location) ?? false
            cell.configure(icon: thumbOverlay[file] ?? Formatters.fullIcon(for: file),
                           name: file.name, dimmed: file.isHidden || cut)
            cell.decorate(FileDecoration(file, model.metadata[file], largeIcon: true))
        }
    }

    // MARK: Grouping conversions (M26 v2): the single source of truth for section ↔ model index mapping

    private var groupingActive: Bool { FileGrouping.active(model) }

    /// Rebuilds the section sequence from the current model.items (already sorted by the reader) + refreshes the filter pill.
    private func rebuildSections() {
        if groupingActive {
            var gs = FileGrouping.groups(for: model)
            if let only = groupFilterKey, !gs.contains(where: { $0.key == only }) { groupFilterKey = nil }
            if let only = groupFilterKey { gs = gs.filter { $0.key == only } }
            sections = gs
        } else {
            sections = [FileGrouping.Group(key: "__all__", title: "", indices: Array(model.items.indices))]
            groupFilterKey = nil
        }
        updateFilterPill()
        flowLayout.headerReferenceSize = groupingActive ? NSSize(width: 100, height: 28) : .zero
        flowLayout.invalidateLayout()
    }

    /// section+item index → model.items index
    private func modelIndex(at ip: IndexPath) -> Int? {
        guard sections.indices.contains(ip.section) else { return nil }
        let sec = sections[ip.section]
        guard sec.indices.indices.contains(ip.item) else { return nil }
        return sec.indices[ip.item]
    }

    private func fileItem(at ip: IndexPath) -> FileItem? {
        guard let i = modelIndex(at: ip), model.items.indices.contains(i) else { return nil }
        return model.items[i]
    }

    /// model index → indexPath (in a filtered-out section → nil)
    private func indexPath(forModelIndex idx: Int) -> IndexPath? {
        for (s, sec) in sections.enumerated() {
            if let pos = sec.indices.firstIndex(of: idx) { return IndexPath(item: pos, section: s) }
        }
        return nil
    }

    private func updateFilterPill() {
        if let only = groupFilterKey, let g = sections.first(where: { $0.key == only }) {
            filterPill.title = L10n.f("group.filter.pill", g.title)
            filterPill.isHidden = false
        } else {
            filterPill.isHidden = true
        }
    }

    /// Rebuilds sections + reloads (preserving URL selection); shared by collapse/filter/toggle changes
    private func rebuildAndReloadPreservingSelection() {
        let kept = selectionCache
        rebuildSections()
        collectionView.reloadData()
        select(kept.map(\.location), scroll: false)
    }

    @objc func toggleGrouping(_ sender: Any?) {
        Preferences.listGrouping.toggle()
        NotificationCenter.default.post(name: Notification.Name.nspaceGroupingChanged, object: nil)
    }

    @objc private func groupingChanged(_ note: Notification) {
        rebuildAndReloadPreservingSelection()
    }

    private func applyGroupFilter(key: String) { groupFilterKey = key; rebuildAndReloadPreservingSelection() }
    @objc private func clearGroupFilter(_ sender: Any?) { groupFilterKey = nil; rebuildAndReloadPreservingSelection() }
    @objc private func groupFilterOnly(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        applyGroupFilter(key: key)
    }
    @objc private func groupFilterAll(_ sender: Any?) { groupFilterKey = nil; rebuildAndReloadPreservingSelection() }

    /// UISelfTest (M26 v2): number of visible sections (grouping on = group count; off = 1)
    var uiTestSectionCount: Int { sections.count }
    var uiTestGroupTitles: [String] { sections.map(\.title) }
    /// The group header really has a background ("printed on a background strip")
    var uiTestGroupHeaderIsBackgroundBar: Bool {
        let h = IconGroupHeaderView(frame: .zero)
        guard let bg = h.layer?.backgroundColor else { return false }
        return bg.alpha > 0.01
    }
    /// Whether the group header still accepts clicks (collapsing was dropped → must be false)
    var uiTestGroupHeaderIsClickable: Bool {
        IconGroupHeaderView.instancesRespond(to: #selector(NSView.mouseDown(with:)))
            && IconGroupHeaderView.uiTestOverridesMouseDown
    }
    func uiTestFilterFirstGroup() { if let k = sections.first?.key { applyGroupFilter(key: k) } }
    func uiTestClearFilter() { groupFilterKey = nil; rebuildAndReloadPreservingSelection() }

    /// UISelfTest (I-59): clears the selection (simulates clicking empty grid space)
    func uiTestClearSelection() { collectionView.deselectAll(nil) }
    var uiTestFilterPillVisible: Bool { !filterPill.isHidden }

    // MARK: On-demand thumbnails (visible items only, cancelled on scroll-out; north star of zero waste)

    @objc private func scrollBoundsChanged(_ note: Notification) {
        refreshVisibleDecorations()
    }

    /// Cancels all in-flight thumbnail requests (called on tab/pane suspend and directory switch; backfilled results are kept)
    func cancelDecorationWork() {
        thumbTasks.values.forEach { $0.cancel() }
        thumbTasks.removeAll()
    }

    /// Issues missing thumbnail requests for visible items; cancels all in-flight requests no longer visible
    func refreshVisibleDecorations() {
        guard view.window != nil, !model.items.isEmpty else { return }
        var wanted = Set<URL>()
        for ip in collectionView.indexPathsForVisibleItems() {
            guard let item = fileItem(at: ip), let url = item.location.localURL else { continue }
            if thumbOverlay[url] == nil, wantsThumbnail(item) {
                wanted.insert(url)
                requestThumbnail(url)
            }
        }
        for (url, task) in thumbTasks where !wanted.contains(url) {
            task.cancel(); thumbTasks[url] = nil
        }
    }

    /// Types worth a content thumbnail: images/audio-video/PDF; directories and app bundles use type icons (no QuickLook request)
    private func wantsThumbnail(_ item: FileItem) -> Bool {
        guard !item.isDirectory, !item.isPackage, let id = item.contentTypeID else { return false }
        if let cached = Self.thumbEligible[id] { return cached }
        let type = UTType(id)
        let ok = type?.conforms(to: .image) == true
            || type?.conforms(to: .audiovisualContent) == true
            || type?.conforms(to: .pdf) == true
        Self.thumbEligible[id] = ok
        return ok
    }

    private func requestThumbnail(_ url: URL) {
        guard thumbTasks[url] == nil else { return }
        // Requested in two steps (x2 pixels internally): slider scaling affects display only and doesn't regenerate repeatedly
        let side = CGFloat(iconLayout.thumbnailSize)
        thumbTasks[url] = Task { [weak self] in
            let cg = await Engines.iconThumb.thumbnail(for: url, size: side)
            guard let self, !Task.isCancelled else { return }
            self.thumbTasks[url] = nil
            guard let cg else { return }
            let image = NSImage(cgImage: cg, size: NSSize(width: side, height: side))
            self.thumbOverlay[url] = image
            guard let idx = self.model.items.firstIndex(where: { $0.location.localURL == url }),
                  let ip = self.indexPath(forModelIndex: idx),
                  let cell = self.collectionView.item(at: ip) as? FileIconItem
            else { return }
            cell.setIcon(image)
        }
    }

    // MARK: Keyboard selection (Space toggles the item at the cursor and moves on)

    private var orderedPaths: [IndexPath] {
        sections.enumerated().flatMap { section, group in
            group.indices.indices.map { IndexPath(item: $0, section: section) }
        }
    }

    func toggleSelectionAtCursor() {
        let paths = orderedPaths
        let last = collectionView.selectionIndexPaths.max().flatMap(paths.firstIndex)
        guard let step = KeyboardSelection.step(cursor: keyboardCursor.flatMap(paths.firstIndex), lastSelected: last,
                                                count: paths.count, isItem: { _ in true }) else { return }
        let path = paths[step.toggle]
        if collectionView.selectionIndexPaths.contains(path) {
            collectionView.deselectItems(at: [path])
        } else {
            collectionView.selectItems(at: [path], scrollPosition: [])
        }
        // Programmatic changes reach no delegate
        selectionDidChange()
        KeyboardCursorView.announce(fileItem(at: path)?.name, isSelected: collectionView.selectionIndexPaths.contains(path), from: collectionView)
        showCursor(at: paths[step.next])
    }

    /// Moves the cursor by items, leaving the selection as built
    func moveKeyboardCursor(by offset: Int) {
        let paths = orderedPaths
        guard let cursor = keyboardCursor.flatMap(paths.firstIndex) else { return }
        let path = paths[KeyboardSelection.move(cursor: cursor, by: offset, count: paths.count, isItem: { _ in true })]
        showCursor(at: path)
        KeyboardCursorView.announce(fileItem(at: path)?.name, isSelected: collectionView.selectionIndexPaths.contains(path), from: collectionView)
    }

    private func showCursor(at path: IndexPath) {
        keyboardCursor = path
        collectionView.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
    }

    private func handleCursorKey(_ event: NSEvent) -> Bool {
        guard keyboardCursor != nil, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return false }
        let cell = flowLayout.itemSize.width + flowLayout.minimumInteritemSpacing
        let inner = collectionView.bounds.width - flowLayout.sectionInset.left - flowLayout.sectionInset.right
        let perRow = max(1, Int((inner + flowLayout.minimumInteritemSpacing) / cell))
        switch event.keyCode {
        case 123: moveKeyboardCursor(by: -1)
        case 124: moveKeyboardCursor(by: 1)
        case 125: moveKeyboardCursor(by: perRow)
        case 126: moveKeyboardCursor(by: -perRow)
        default: return false
        }
        return true
    }

    private func placeKeyboardCursor() {
        let frame = keyboardCursor.flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame }
        keyboardCursorView.show(around: frame, in: collectionView)
    }

    // MARK: Selection state

    var selectedItems: [FileItem] {
        collectionView.selectionIndexPaths.sorted().compactMap { fileItem(at: $0) }
    }

    /// UISelfTest (I-32): raw selection count at the view layer (queries collectionView directly, bypassing model mapping); verifies a real clear after delete
    var uiTestRawSelectionCount: Int { collectionView.selectionIndexPaths.count }

    func select(urls: [URL]) { select(urls.map { FileLocation(onThisMac: $0) }) }

    /// Restores a selection (view mode migration / keeping it over FSEvents refresh); matches standardized paths (trailing-slash differences across sources, I-39);
    /// goes through the group mapping via indexPath(forModelIndex:) (items in collapsed/filtered groups naturally drop out).
    func select(_ locations: [FileLocation], scroll: Bool = true) {
        let wanted = Set(locations)
        var paths = Set<IndexPath>()
        for (i, item) in model.items.enumerated() where wanted.contains(item.location) {
            if let ip = indexPath(forModelIndex: i) { paths.insert(ip) }
        }
        collectionView.deselectAll(nil)
        if !paths.isEmpty {
            collectionView.selectItems(at: paths, scrollPosition: scroll ? .nearestHorizontalEdge : [])
        }
        // Programmatic select/deselect doesn't call the delegate → manually sync the cache to the exact matched set (empty means empty)
        selectionCache = Set(paths.compactMap { fileItem(at: $0).map(ItemKey.init) })
    }

    // MARK: Reveal (select after creating; the icon view has no inline rename, so rename is ignored: honest, no faking)

    /// UISelfTest (I-56): whether a pending reveal is still set (verifies the pending target really moved on a view mode switch)
    var uiTestHasPendingReveal: Bool { pendingReveal != nil }

    private func revealPendingIfPossible() {
        // Standardized path compare + case-insensitive fallback, unified in model.itemIndex(for:) (same fix as I-39/I-55)
        guard let pending = pendingReveal else { return }
        guard let idx = model.itemIndex(for: pending.location),
              let ip = indexPath(forModelIndex: idx)
        else {
            // Target directory loaded but target not found: void the pending target, or it would later "ghost-select" and steal keyboard focus
            if model.isLoadedDirectory(forParentOf: pending.location) { pendingReveal = nil }
            return
        }
        pendingReveal = nil
        collectionView.deselectAll(nil)
        collectionView.selectItems(at: [ip], scrollPosition: .nearestHorizontalEdge)
        selectionCache = [ItemKey(pending.location)]   // I-32: sync the cache source of truth on programmatic selection
        view.window?.makeFirstResponder(collectionView)   // I-48: focus the grid so the selection shows the blue accent (otherwise an unemphasized gray that's nearly invisible)
        onSelectionChange?()
    }

    // MARK: Open behaviour (same semantics as the list: files open in the system default app; folders navigate within the pane)

    private func open(_ item: FileItem) {
        if item.isDirectory && !item.isPackage {
            onNavigate?(item.location)
        } else if let url = item.location.localURL {
            coordinator?.recordAccess(url)   // M28: opening a file = one usage record
            NSWorkspace.shared.open(url)
        } else {
            openOnServer([item])
        }
    }

    // MARK: Context menu (reuses the builder; unimplemented actions gray out automatically)

    private func buildMenu() -> NSMenu {
        FileContextMenuBuilder.menu(selection: selectedItems, folder: currentLocation, target: self)
    }

    // MARK: Menu commands (responder chain; semantics match the list)

    @objc func toggleHiddenFiles(_ sender: Any?) { model.includeHidden.toggle() }
    @objc func refresh(_ sender: Any?) { model.reload() }

    @objc func copyItems(_ sender: Any?) { withSelection(#selector(copyItems(_:))) { coordinator?.copy($0) } }
    @objc func cutItems(_ sender: Any?) { withSelection(#selector(cutItems(_:))) { coordinator?.cut($0) } }
    /// Put Back (only inside the Trash; works only for items in the ledger, others honestly grayed out)
    @objc func putBackItems(_ sender: Any?) { withLocalSelection(#selector(putBackItems(_:))) { coordinator?.putBack($0) } }

    @objc func pasteItems(_ sender: Any?) { withFolder(#selector(pasteItems(_:))) { coordinator?.paste(into: $0, revealIn: self) } }
    /// Copy Path (⌘⇧C): **with nothing selected, falls back to the current directory**. Pressing the shortcut on empty space in a folder
    /// means "copy the path of the folder I'm in" (Finder's ⌥⌘C on empty space also gives the current folder).
    /// It used to pass only selectedURLs, an empty array with no selection, which copyPaths' guard swallowed, so the shortcut seemed dead.
    @objc func copyPath(_ sender: Any?) { copyPath(to: .general) }

    /// For self-tests to inject a private pasteboard (the product path always uses .general)
    func copyPath(to pasteboard: NSPasteboard) {
        copyPathOrAddress(to: pasteboard)
    }
    @objc func copy(_ sender: Any?) { copyItems(sender) }
    @objc func cut(_ sender: Any?) { cutItems(sender) }
    @objc func paste(_ sender: Any?) { pasteItems(sender) }

    @objc func duplicateItems(_ sender: Any?) { withSelection(#selector(duplicateItems(_:))) { coordinator?.duplicate($0) } }
    @objc func moveToTrash(_ sender: Any?) { withSelection(#selector(moveToTrash(_:))) { coordinator?.moveToTrash($0) } }
    @objc func newFolderHere(_ sender: Any?) { withFolder(#selector(newFolderHere(_:))) { coordinator?.newFolder(in: $0, revealIn: self) } }
    @objc func editTags(_ sender: Any?) { withLocalSelection(#selector(editTags(_:))) { _ in coordinator?.metadataActions.editTags(of: selectedItems, host: self) } }
    @objc func editComment(_ sender: Any?) { withLocalSelection(#selector(editComment(_:))) { _ in coordinator?.metadataActions.editComment(of: selectedItems) } }
    @objc func editFolderIcon(_ sender: Any?) { withLocalSelection(#selector(editFolderIcon(_:))) { _ in coordinator?.metadataActions.editFolderIcon(of: selectedItems) } }
    @objc func newFileHere(_ sender: Any?) { withFolder(#selector(newFileHere(_:))) { coordinator?.newFile(in: $0, revealIn: self) } }
    @objc func copyToOtherPane(_ sender: Any?) { withSelection(#selector(copyToOtherPane(_:))) { coordinator?.copyToOtherPane($0) } }
    @objc func moveToOtherPane(_ sender: Any?) { withSelection(#selector(moveToOtherPane(_:))) { coordinator?.moveToOtherPane($0) } }

    @objc func openSelected(_ sender: Any?) {
        guard !refuses(#selector(openSelected(_:))) else { return }
        selectedItems.forEach { open($0) }
    }

    @objc func openWithApp(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let app = item.representedObject as? URL else { return }
        guard !refuses(#selector(openWithApp(_:))) else { return }
        if currentLocation.remote != nil { return openOnServer(selectedItems, with: app) }
        withLocalSelection(#selector(openWithApp(_:))) {
            NSWorkspace.shared.open($0, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @objc func openWithOther(_ sender: Any?) {
        guard !refuses(#selector(openWithOther(_:))) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let app = panel.url else { return }
        if currentLocation.remote != nil { return openOnServer(selectedItems, with: app) }
        NSWorkspace.shared.open(selectedURLs, withApplicationAt: app,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func getInfo(_ sender: Any?) {
        InfoPanel.show(for: selectedItems.first, in: currentLocation)
    }

    @objc func openInTerminal(_ sender: Any?) {
        guard !refuses(#selector(openInTerminal(_:))),
              let folder = (selectedItems.first(where: { $0.isDirectory })?.location ?? currentLocation).localURL else { return }
        TerminalResolver.open(folder)
    }

    @objc func showPackageContents(_ sender: Any?) {
        guard let pkg = selectedItems.first(where: { $0.isPackage }) else { return }
        onNavigate?(pkg.location)
    }

    // MARK: Quick Look (space toggles; same responder-chain panel control as the list)

    /// I-45: dismiss with a fade rather than "shrink to icon" (same as the list view: sourceFrame returns .zero when dismissing)
    private var quickLookDismissing = false

    @objc func toggleQuickLook(_ sender: Any?) {
        if SpaceKey.togglesSelection {
            toggleSelectionAtCursor()
            return
        }
        guard !refusesQuickLook, let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            quickLookDismissing = true
            panel.orderOut(nil)
        } else if !selectedItems.isEmpty {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        quickLookDismissing = false
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

extension FileIconGridViewController: MetadataMenuHost {
    var metadataModel: DirectoryViewModel { model }
    func metadata(for urls: [URL]) -> [URL: ItemMetadata] { model.metadata }
}

// MARK: - Menu validation (enable/disable by selection state; rename unimplemented → not responding grays it out automatically)

extension FileIconGridViewController: @preconcurrency NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        nameTrash(menuItem)
        if RemoteGate.disables(menuItem, for: refusal(of: menuItem.action)) { return false }
        let hasSelection = !collectionView.selectionIndexPaths.isEmpty
        switch menuItem.action {
        // Copy Path is always available: with no selection it falls back to the current directory (same as the list view)
        case #selector(copyPath(_:)):
            return validateCopyPath(menuItem)
        case #selector(putBackItems(_:)):
            return TrashLocation.isInsideTrash(currentLocation) && !selectedURLs.isEmpty
        case #selector(copyItems(_:)), #selector(cutItems(_:)),
             #selector(duplicateItems(_:)), #selector(moveToTrash(_:)), #selector(openSelected(_:)),
             #selector(copyToOtherPane(_:)), #selector(moveToOtherPane(_:)),
             #selector(copy(_:)), #selector(cut(_:)):
            return hasSelection
        // Inside the Trash, disable actions that "bring live files in" (Finder disables them too). These became reachable only once
        // the Trash was browsable: files put here have no undo and no Put Back metadata,
        // so emptying the Trash later would really lose them. Same fix across all three views.
        case #selector(pasteItems(_:)), #selector(paste(_:)):
            if TrashLocation.isInsideTrash(currentLocation) { return false }
            return ItemPasteboard.hasItems(coordinator?.pasteboard ?? .general)
        case #selector(newFolderHere(_:)), #selector(newFileHere(_:)):
            return !TrashLocation.isInsideTrash(currentLocation)
        case #selector(setIconSpacing(_:)):
            menuItem.state = menuItem.tag == iconLayout.spacing ? .on : .off
            return true
        case #selector(setIconLabelPosition(_:)):
            menuItem.state = menuItem.representedObject as? String == iconLayout.label.rawValue ? .on : .off
            return true
        case #selector(toggleGrouping(_:)):
            menuItem.state = Preferences.listGrouping ? .on : .off
            return true
        default:
            return true
        }
    }
}

// MARK: - Data source / delegate

extension FileIconGridViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func numberOfSections(in collectionView: NSCollectionView) -> Int { sections.count }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        guard sections.indices.contains(section) else { return 0 }
        return sections[section].indices.count
    }

    func collectionView(_ collectionView: NSCollectionView,
                        itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: FileIconItem.reuseID, for: indexPath)
        guard let cell = item as? FileIconItem, let file = fileItem(at: indexPath) else { return item }
        cell.apply(iconLayout)
        let cut = coordinator?.isCut(file.location) ?? false
        // Fast path shows the type icon first; a delivered content thumbnail is used directly (upgrade path in requestThumbnail)
        cell.configure(icon: thumbOverlay[file] ?? Formatters.fullIcon(for: file),
                       name: file.name, dimmed: file.isHidden || cut)
        cell.decorate(FileDecoration(file, model.metadata[file], largeIcon: true))
        return item
    }

    /// Group header: "Aug 2026" + item count printed on a background strip. Not collapsible (owner request: no folding);
    /// right-click can still filter by group (a separate feature, not dropped).
    func collectionView(_ collectionView: NSCollectionView,
                        viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        let header = collectionView.makeSupplementaryView(
            ofKind: kind, withIdentifier: IconGroupHeaderView.reuseID, for: indexPath) as! IconGroupHeaderView
        guard groupingActive, sections.indices.contains(indexPath.section) else {
            header.configure(title: "", count: 0); return header
        }
        let g = sections[indexPath.section]
        header.configure(title: g.title, count: g.indices.count)
        header.menuProvider = { [weak self] in self?.buildGroupMenu(key: g.key) }
        return header
    }

    /// Group header context menu (FG-3: Show Only This Group / Show All Groups)
    private func buildGroupMenu(key: String) -> NSMenu {
        let menu = NSMenu()
        let only = menu.addItem(withTitle: L10n.t("group.filter.only"),
                                action: #selector(groupFilterOnly(_:)), keyEquivalent: "")
        only.target = self
        only.representedObject = key
        let all = menu.addItem(withTitle: L10n.t("group.filter.all"),
                               action: #selector(groupFilterAll(_:)), keyEquivalent: "")
        all.target = self
        all.isEnabled = (groupFilterKey != nil)
        return menu
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        keyboardCursor = nil
        selectionDidChange()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        keyboardCursor = nil
        selectionDidChange()
    }

    private func selectionDidChange() {
        // I-32: user clicks arrive here (didSelect/didDeselect) → source-of-truth bookkeeping
        selectionCache = Set(selectedItems.map(ItemKey.init))
        onSelectionChange?()
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.reloadData()
        }
    }

    // MARK: Drag source (can drag to Finder/other apps/another pane/sidebar bookmarks/stash shelf)

    func collectionView(_ collectionView: NSCollectionView,
                        pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        fileItem(at: indexPath).flatMap { ItemPasteboard.writer(for: $0.location) }
    }

    // MARK: Drop target (BG-1: the destination only sends intent; kind decision and submission live in the coordinator)

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: any NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let items = ItemPasteboard.read(draggingInfo.draggingPasteboard)
        guard !items.isEmpty else { return [] }
        // Normalize the destination: directory item = drop into that folder; file item/empty space = drop into the current directory
        var place = currentLocation
        let dropItem = fileItem(at: proposedIndexPath.pointee as IndexPath)
        if dropOperation.pointee == .on, let f = dropItem, f.isDirectory, !f.isPackage {
            place = f.location
        } else {
            dropOperation.pointee = .before
        }
        return DropFeedback.operation(items, into: place, optionCopy: draggingInfo.draggingSourceOperationMask == .copy,
                                      isReachable: model.isServerReachable, in: view.window)
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: any NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        let items = ItemPasteboard.read(draggingInfo.draggingPasteboard)
        guard !items.isEmpty else { return false }
        var place = currentLocation
        if dropOperation == .on, let f = fileItem(at: indexPath), f.isDirectory, !f.isPackage {
            place = f.location
        }
        coordinator?.dropTransfer(items, into: place, forceCopy: draggingInfo.draggingSourceOperationMask == .copy)
        return true
    }

}

// MARK: - Quick Look data source/delegate (multi-selection preview; zoom animation anchored to the item's icon area)

extension FileIconGridViewController: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        selectedURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = selectedURLs
        guard index >= 0, index < urls.count else { return nil }
        return urls[index] as NSURL
    }

    /// Arrow keys on the panel go back to the grid first (all four directions advance the selection, Finder feel)
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, (123...126).contains(Int(event.keyCode)) else { return false }
        collectionView.keyDown(with: event)
        return true
    }

    /// Zoom animation origin = the item's icon area
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        if quickLookDismissing { return .zero }
        guard let url = (item as? NSURL) as URL?,
              let idx = model.items.firstIndex(where: { $0.location.localURL == url }),
              let ip = indexPath(forModelIndex: idx),
              let attrs = collectionView.layoutAttributesForItem(at: ip),
              let window = view.window else { return .zero }
        let rect = collectionView.convert(attrs.frame, to: nil)
        return window.convertToScreen(rect)
    }
}

/// Icon view group header (NSCollectionView section header, M26 v2):
/// "Aug 2026" + item count printed on a background strip. **Not collapsible** (owner request: like QSpace, no folding).
/// The disclosure triangle and block click were removed: an arrow that looks like a button but does nothing is worse than no arrow.
/// Right-click still offers the "Show Only This Group / Show All Groups" filter menu (a separate feature, not dropped).
@MainActor
final class IconGroupHeaderView: NSView {
    static let reuseID = NSUserInterfaceItemIdentifier("iconGroupHeader")

    var menuProvider: (() -> NSMenu?)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12).cgColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)  // tabular-nums
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        for v in [titleLabel, countLabel] { addSubview(v) }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    func configure(title: String, count: Int) {
        titleLabel.stringValue = title
        countLabel.stringValue = L10n.f("group.count", count)
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }

    /// Self-test check: whether this class itself overrides mouseDown (must be false since collapsing was dropped).
    /// Testing "has this method" is useless, since NSView has it anyway; what matters is whether **this class** overrides it.
    static var uiTestOverridesMouseDown: Bool {
        class_getInstanceMethod(IconGroupHeaderView.self, #selector(NSView.mouseDown(with:)))
            != class_getInstanceMethod(NSView.self, #selector(NSView.mouseDown(with:)))
    }
}
