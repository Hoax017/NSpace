import AppKit
import FolderSize

/// Behavior settings page (QSpace-aligned subset): Enter/Backspace/drag/double-click blank/default sort/workspace tab limit,
/// plus the "Open Mode" section at the bottom (destination for external open-URL). All items go through Preferences and apply at once to new panes/new operations.
@MainActor
final class BehaviorSettingsPage: NSObject, SettingsPage {
    var pageTitleKey: String { "settings.tab.behavior" }

    // Value tables (tag = index; persisted as string/integer values, which keeps magic numbers from spreading)
    private let enterValues = ["rename", "open"]
    private let backspaceValues = ["ignore", "back", "delete", "up"]
    private let dragValues = ["auto", "copy", "move"]
    private let sortKeyValues = ["name", "dateModified", "size", "kind", "created", "added"]
    private let tabLimitValues = [0, 5, 10, 20]
    private let openTargetValues = ["newTab", "newWindow"]

    func makeView() -> NSView {
        let enterRow = radioRow("settings.behavior.enter",
            optionKeys: ["settings.behavior.enter.rename", "settings.behavior.enter.open"],
            selectedTag: enterValues.firstIndex(of: Preferences.enterAction) ?? 0,
            action: #selector(enterChanged(_:)))

        let backspaceRow = popupRow("settings.behavior.backspace",
            optionKeys: ["settings.behavior.backspace.ignore", "settings.behavior.backspace.back",
                         "settings.behavior.backspace.delete", "settings.behavior.backspace.up"],
            selectedTag: backspaceValues.firstIndex(of: Preferences.backspaceAction) ?? 0,
            action: #selector(backspaceChanged(_:)))

        let dragRow = radioRow("settings.behavior.drag",
            optionKeys: ["settings.behavior.drag.auto", "settings.behavior.drag.copy",
                         "settings.behavior.drag.move"],
            selectedTag: dragValues.firstIndex(of: Preferences.dragBehavior) ?? 0,
            action: #selector(dragChanged(_:)))

        let blank = checkRow("settings.behavior.doubleClickBlank",
            checked: Preferences.doubleClickBlank, action: #selector(doubleClickBlankChanged(_:)))

        // M26: group the list view by year/month (on by default, applies when sorted by date)
        let grouping = checkRow("settings.behavior.listGrouping",
            checked: Preferences.listGrouping, action: #selector(listGroupingChanged(_:)))

        let spaceSelects = checkRow("settings.behavior.spaceSelects",
            checked: Preferences.spaceSelects, action: #selector(spaceSelectsChanged(_:)))

        // M28: smart focused-search ranking by usage (on by default)
        let smartSearch = checkRow("settings.behavior.smartSearchSort",
            checked: Preferences.searchSmartSort, action: #selector(smartSearchSortChanged(_:)))

        let folderSizes = popupRow("settings.behavior.folderSizes",
            optionKeys: ["settings.behavior.folderSizes.all", "settings.behavior.folderSizes.localOnly",
                         "settings.behavior.folderSizes.never"],
            selectedTag: FolderSizeMode.allCases.firstIndex(of: Preferences.folderSizeMode) ?? 0,
            action: #selector(folderSizesChanged(_:)))

        let bringHere = checkRow("settings.behavior.bringToActiveSpace",
            checked: Preferences.bringToActiveSpace, action: #selector(bringToActiveSpaceChanged(_:)))
        let dragShake = checkRow("settings.behavior.dragShake",
            checked: Preferences.dragShake, action: #selector(dragShakeChanged(_:)))

        let sortRow = makeSortRow()

        let tabLimitNote = note("settings.behavior.tabLimit.note")
        // I-17: workspace tab limit (externalized key added in M17, overflow replaces the oldest)
        let wsLimitRow = popupRow("settings.behavior.wsTabLimit",
            optionKeys: ["settings.behavior.tabLimit.none", "settings.behavior.tabLimit.5",
                         "settings.behavior.tabLimit.10", "settings.behavior.tabLimit.20"],
            selectedTag: tabLimitValues.firstIndex(of: Preferences.workspaceTabLimit) ?? 0,
            action: #selector(wsTabLimitChanged(_:)))

        // Open Mode section (QSpace's "Open To")
        let openHeader = sectionHeader("settings.behavior.openSection")
        let openRow = popupRow("settings.behavior.openTarget",
            optionKeys: ["settings.behavior.openTarget.newTab", "settings.behavior.openTarget.newWindow"],
            selectedTag: openTargetValues.firstIndex(of: Preferences.externalOpenTarget) ?? 0,
            action: #selector(openTargetChanged(_:)))
        let openNote = note("settings.behavior.openTarget.note")

        let stack = NSStackView(views: [
            enterRow, backspaceRow, dragRow, blank, spaceSelects, grouping, smartSearch, bringHere, dragShake, folderSizes, sortRow,
            NSBox.separatorLine(), wsLimitRow, tabLimitNote,
            NSBox.separatorLine(), openHeader, openRow, openNote,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return wrap(stack)
    }

    // MARK: Default sort row (key popup beside ascending/descending popup)

    private func makeSortRow() -> NSView {
        let label = fieldLabel("settings.behavior.sort")
        let keyPopup = NSPopUpButton()
        for (i, key) in ["settings.behavior.sort.name", "settings.behavior.sort.dateModified",
                         "settings.behavior.sort.size", "settings.behavior.sort.kind",
                         "column.created", "column.added"].enumerated() {
            keyPopup.addItem(withTitle: L10n.t(key))
            keyPopup.lastItem?.tag = i
        }
        keyPopup.selectItem(withTag: sortKeyValues.firstIndex(of: Preferences.defaultSortKey) ?? 0)
        keyPopup.target = self
        keyPopup.action = #selector(sortKeyChanged(_:))

        let orderPopup = NSPopUpButton()
        for (i, key) in ["settings.behavior.sort.asc", "settings.behavior.sort.desc"].enumerated() {
            orderPopup.addItem(withTitle: L10n.t(key))
            orderPopup.lastItem?.tag = i
        }
        orderPopup.selectItem(withTag: Preferences.defaultSortAscending ? 0 : 1)
        keyPopup.setAccessibilityLabel(label.stringValue)
        orderPopup.setAccessibilityLabel(L10n.t("settings.behavior.sortOrder"))
        orderPopup.target = self
        orderPopup.action = #selector(sortOrderChanged(_:))

        let row = NSStackView(views: [label, keyPopup, orderPopup])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 132).isActive = true
        return row
    }

    // MARK: Row/control factories

    private func fieldLabel(_ key: String) -> NSTextField {
        let l = NSTextField(labelWithString: L10n.t(key))
        l.font = .systemFont(ofSize: 12)
        return l
    }

    private func radioRow(_ labelKey: String, optionKeys: [String], selectedTag: Int,
                          action: Selector) -> NSView {
        let label = fieldLabel(labelKey)
        let radios = NSStackView()
        radios.orientation = .horizontal
        radios.spacing = 8
        radios.setAccessibilityElement(true)
        radios.setAccessibilityRole(.radioGroup)
        radios.setAccessibilityLabel(label.stringValue)
        for (i, key) in optionKeys.enumerated() {
            let b = NSButton(radioButtonWithTitle: L10n.t(key), target: self, action: action)
            b.tag = i
            b.font = .systemFont(ofSize: 12)
            b.state = (i == selectedTag) ? .on : .off
            radios.addArrangedSubview(b)
        }
        let row = NSStackView(views: [label, radios])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 132).isActive = true
        return row
    }

    private func popupRow(_ labelKey: String, optionKeys: [String], selectedTag: Int,
                          action: Selector) -> NSView {
        let label = fieldLabel(labelKey)
        let popup = NSPopUpButton()
        for (i, key) in optionKeys.enumerated() {
            popup.addItem(withTitle: L10n.t(key))
            popup.lastItem?.tag = i
        }
        popup.selectItem(withTag: selectedTag)
        popup.setAccessibilityLabel(label.stringValue)
        popup.target = self
        popup.action = action
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        label.widthAnchor.constraint(equalToConstant: 132).isActive = true
        return row
    }

    private func checkRow(_ titleKey: String, checked: Bool, action: Selector) -> NSButton {
        let b = NSButton(checkboxWithTitle: L10n.t(titleKey), target: self, action: action)
        b.state = checked ? .on : .off
        b.font = .systemFont(ofSize: 12)
        return b
    }

    private func sectionHeader(_ key: String) -> NSTextField {
        let l = NSTextField(labelWithString: L10n.t(key))
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        return l
    }

    private func note(_ key: String) -> NSTextField {
        let n = NSTextField(wrappingLabelWithString: L10n.t(key))
        n.font = .systemFont(ofSize: 11)
        n.textColor = .secondaryLabelColor
        return n
    }

    private func wrap(_ stack: NSStackView) -> NSView {
        let v = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: v.topAnchor),
            stack.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor),
        ])
        return v
    }

    // MARK: Actions (written to Preferences immediately)

    @objc private func enterChanged(_ sender: NSButton) {
        guard enterValues.indices.contains(sender.tag) else { return }
        Preferences.enterAction = enterValues[sender.tag]
    }

    @objc private func backspaceChanged(_ sender: NSPopUpButton) {
        let t = sender.selectedTag()
        guard backspaceValues.indices.contains(t) else { return }
        Preferences.backspaceAction = backspaceValues[t]
    }

    @objc private func dragChanged(_ sender: NSButton) {
        guard dragValues.indices.contains(sender.tag) else { return }
        Preferences.dragBehavior = dragValues[sender.tag]
    }

    @objc private func doubleClickBlankChanged(_ sender: NSButton) {
        Preferences.doubleClickBlank = sender.state == .on
    }

    @objc private func listGroupingChanged(_ sender: NSButton) {
        Preferences.listGrouping = sender.state == .on
        NotificationCenter.default.post(name: .nspaceGroupingChanged, object: nil)  // open panes regroup at once
    }

    @objc private func smartSearchSortChanged(_ sender: NSButton) {
        Preferences.searchSmartSort = sender.state == .on   // takes effect on the next search (read by restartSearch)
    }

    @objc private func spaceSelectsChanged(_ sender: NSButton) {
        Preferences.spaceSelects = sender.state == .on
    }

    @objc private func bringToActiveSpaceChanged(_ sender: NSButton) {
        Preferences.bringToActiveSpace = sender.state == .on
    }

    @objc private func dragShakeChanged(_ sender: NSButton) {
        Preferences.dragShake = sender.state == .on
        (NSApp.delegate as? AppDelegate)?.dragShake.setEnabled(Preferences.dragShake)
    }

    @objc private func folderSizesChanged(_ sender: NSPopUpButton) {
        let t = sender.selectedTag()
        guard FolderSizeMode.allCases.indices.contains(t) else { return }
        Preferences.folderSizeMode = FolderSizeMode.allCases[t]
        NotificationCenter.default.post(name: .nspaceColumnsChanged, object: nil)  // open lists follow at once
    }

    @objc private func sortKeyChanged(_ sender: NSPopUpButton) {
        let t = sender.selectedTag()
        guard sortKeyValues.indices.contains(t) else { return }
        Preferences.defaultSortKey = sortKeyValues[t]
    }

    @objc private func sortOrderChanged(_ sender: NSPopUpButton) {
        Preferences.defaultSortAscending = sender.selectedTag() == 0  // 0 = ascending, 1 = descending
    }

    @objc private func wsTabLimitChanged(_ sender: NSPopUpButton) {
        let t = sender.selectedTag()
        guard tabLimitValues.indices.contains(t) else { return }
        Preferences.workspaceTabLimit = tabLimitValues[t]
    }

    @objc private func openTargetChanged(_ sender: NSPopUpButton) {
        let t = sender.selectedTag()
        guard openTargetValues.indices.contains(t) else { return }
        Preferences.externalOpenTarget = openTargetValues[t]
    }
}
