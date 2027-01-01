import AppKit
import ModelMonitorCore

/// The menu under the status item. The limits are a chooser for what the menu bar
/// shows: click one to pin it, others to show up to three side by side, a pinned one
/// to unpin it, or Automatic for whichever is most at risk. Below them are the few
/// settings there are.
final class UsageMenu: NSObject, NSMenuDelegate {
    struct Actions {
        var togglePin: (String) -> Void = { _ in }
        var automatic: () -> Void = {}
        var setRemaining: (Bool) -> Void = { _ in }
        var setStyle: (MenuBarView.Style) -> Void = { _ in }
        var setNotify: (Bool) -> Void = { _ in }
        var setIsland: (Bool) -> Void = { _ in }
        var tryIsland: () -> Void = {}
        var setLoginItem: (Bool) -> Void = { _ in }
        var willOpen: () -> Void = {}
    }

    /// What the menu shows beyond the usage view itself.
    struct Extras: Equatable {
        /// Why there is no data, when the app knows (a bridge that does not start, for one).
        var problem: String?
        /// nil hides the item: outside an app bundle there is nothing to register.
        var loginItem: Bool?
        /// Notifications are on here but turned off for the app in System Settings.
        var notificationsBlocked = false
        /// A connected screen has a Dynamic Island. Without one its items are hidden.
        var hasIsland = false
    }

    let menu = NSMenu()
    var actions = Actions()
    private(set) var isOpen = false

    private var view: MenuBarView?
    private var extras = Extras()
    private var layout = ""
    private var rows: [LimitRowView] = []
    /// Lines under the rows that say something and choose nothing.
    private var noteItems: [NSMenuItem] = []
    /// The heading says how many can be chosen: nothing else in the menu would.
    static let chooserTitle = "Show in Menu Bar (Up to Three)"
    private let automaticItem = NSMenuItem(title: "Automatic", action: #selector(chooseAutomatic), keyEquivalent: "")
    // A choice of two, for the menu bar and the rows alike. One item to switch on and off
    // did not say what the menu showed while it was off.
    private let leftItem = NSMenuItem(title: "Show Percent Left", action: #selector(showLeft), keyEquivalent: "")
    private let usedItem = NSMenuItem(title: "Show Percent Used", action: #selector(showUsed), keyEquivalent: "")
    // Chosen once, so it is a level down. Its title says what it is for: with Automatic on
    // there is no pinned limit, and nothing in the menu bar changes. Each style is shown by
    // a picture of itself.
    private let styleItem = NSMenuItem(title: "Pinned Limit Style", action: nil, keyEquivalent: "")
    private let styleItems: [(style: MenuBarView.Style, item: NSMenuItem)] = [
        (.compact, NSMenuItem(title: "Compact", action: #selector(chooseStyle(_:)), keyEquivalent: "")),
        (.full, NSMenuItem(title: "Full", action: #selector(chooseStyle(_:)), keyEquivalent: "")),
    ]
    private let notifyItem = NSMenuItem(title: "Notify at Limits", action: #selector(toggleNotify), keyEquivalent: "")
    private let islandItem = NSMenuItem(title: "Show Resets in Dynamic Island", action: #selector(toggleIsland), keyEquivalent: "")
    // Temporary: plays the animation on demand, for as long as it is being tuned.
    private let tryIslandItem = NSMenuItem(title: "Try Dynamic Island Animation", action: #selector(tryIsland), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLoginItem), keyEquivalent: "")

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.minimumWidth = LimitRowView.width
        for item in [automaticItem, leftItem, usedItem, notifyItem, islandItem, tryIslandItem, loginItem] { item.target = self }
        let styles = NSMenu()
        styles.autoenablesItems = false
        for (style, item) in styleItems {
            item.target = self
            item.representedObject = style
            item.image = Self.sample(of: style)
            styles.addItem(item)
        }
        styleItem.submenu = styles
        if #available(macOS 14.4, *) {
            automaticItem.subtitle = "Shows the limit most at risk"
        } else {
            automaticItem.title = "Automatic (Most at Risk)"
        }
        automaticItem.toolTip = "The menu bar shows whichever limit is most at risk: nearly used up, or ahead of its pace."
        leftItem.toolTip = "The menu bar and this menu count down what is left, like a battery."
        usedItem.toolTip = "The menu bar and this menu count up what is used."
        styleItem.toolTip = "How the limits you pin are drawn in the menu bar."
        islandItem.toolTip = "A limit fills up again in the Dynamic Island when it resets, or when you are next at the Mac."
        tryIslandItem.toolTip = "Fills the first limit in the menu bar up to what it has left now."
    }

    /// Shows a view. False when it is the one already shown, and nothing was touched.
    @discardableResult
    func apply(_ view: MenuBarView, extras: Extras) -> Bool {
        if view == self.view, extras == self.extras { return false }
        self.view = view
        self.extras = extras
        // Rebuilding swaps every item, which a menu that is open shows as a jump, so
        // the items are rebuilt only when their arrangement changes; otherwise the
        // existing rows take the new readings in place.
        let arrangement = ([message(for: view, extras) ?? "", extras.loginItem == nil ? "-" : "+", extras.hasIsland ? "+" : "-", "\(view.notes.count)"]
            + view.groups.flatMap { group in group.items.map { "\(group.key)/\($0.id)" } }).joined(separator: "|")
        if arrangement != layout {
            layout = arrangement
            rebuild(view, extras)
        } else {
            for (row, content) in zip(rows, LimitRowView.Content.rows(of: view)) { row.content = content }
            for (item, note) in zip(noteItems, view.notes) { item.title = note }
        }
        automaticItem.state = view.pinned.isEmpty ? .on : .off
        leftItem.state = view.remaining ? .on : .off
        usedItem.state = view.remaining ? .off : .on
        for (style, item) in styleItems { item.state = view.status.style == style ? .on : .off }
        notifyItem.state = view.notify ? .on : .off
        notifyItem.title = view.notify && extras.notificationsBlocked ? "Notify at Limits (Off in System Settings)" : "Notify at Limits"
        notifyItem.toolTip = "A notification when a limit is on pace to run out early, at 90%, at the limit, and when it resets. Each once per window."
        islandItem.state = view.island ? .on : .off
        tryIslandItem.isEnabled = view.sample != nil
        loginItem.state = extras.loginItem == true ? .on : .off
        return true
    }

    /// The whole menu of an app that cannot read usage at all: why, and a way out.
    func apply(problem: String) {
        let arrangement = "problem|\(problem)"
        if arrangement == layout { return }
        layout = arrangement
        view = nil
        menu.removeAllItems()
        rows = []
        noteItems = []
        let item = NSMenuItem(title: problem, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
        menu.addItem(.separator())
        menu.addItem(Self.quitItem())
    }

    /// A pinned limit in the given style. It is a template, which the menu tints like its
    /// text, so the appearance does not matter.
    private static func sample(of style: MenuBarView.Style) -> NSImage {
        let meter = StatusGlyph.Meter(caption: style == .compact ? "C" : "Claude", text: "", fraction: 0.7, pace: nil, tone: .calm)
        return StatusGlyph.image(for: .init([meter], style: style), appearance: NSAppearance(named: .aqua)!)
    }

    private static func quitItem() -> NSMenuItem {
        NSMenuItem(title: "Quit Model Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// The line that stands in for missing readings.
    private func message(for view: MenuBarView, _ extras: Extras) -> String? {
        switch view.state {
        case .connecting: return extras.problem ?? "Waiting for usage data…"
        case .offline: return extras.problem ?? "Usage bridge offline. Showing the last reading."
        case .empty: return "No usage limits reported yet."
        case .live, .partial: return nil
        }
    }

    private func rebuild(_ view: MenuBarView, _ extras: Extras) {
        menu.removeAllItems()
        rows = []
        noteItems = []
        if let message = message(for: view, extras) {
            let item = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        let contents = LimitRowView.Content.rows(of: view)
        if !contents.isEmpty {
            if #available(macOS 14.0, *) {
                menu.addItem(.sectionHeader(title: Self.chooserTitle))
            } else {
                let header = NSMenuItem(title: Self.chooserTitle, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
            }
            for content in contents {
                let row = LimitRowView(content: content)
                let item = NSMenuItem(title: "\(content.provider) \(content.item.period) \(content.item.value)", action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = content.item.id
                item.view = row
                item.toolTip = content.item.clock.isEmpty ? nil : "Resets \(content.item.clock)"
                row.toolTip = item.toolTip
                rows.append(row)
                menu.addItem(item)
            }
            // Under the rows they would otherwise be among, and disabled: not a choice.
            for note in view.notes {
                let item = NSMenuItem(title: note, action: nil, keyEquivalent: "")
                item.isEnabled = false
                noteItems.append(item)
                menu.addItem(item)
            }
            menu.addItem(automaticItem)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(leftItem)
        menu.addItem(usedItem)
        menu.addItem(styleItem)
        menu.addItem(notifyItem)
        if extras.hasIsland {
            menu.addItem(islandItem)
            menu.addItem(tryIslandItem)
        }
        menu.addItem(.separator())
        if extras.loginItem != nil { menu.addItem(loginItem) }
        menu.addItem(Self.quitItem())
    }

    // MARK: Actions

    @objc private func choose(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { actions.togglePin(id) }
    }
    @objc private func chooseAutomatic() { actions.automatic() }
    @objc private func showLeft() { actions.setRemaining(true) }
    @objc private func showUsed() { actions.setRemaining(false) }
    @objc private func chooseStyle(_ sender: NSMenuItem) {
        if let style = sender.representedObject as? MenuBarView.Style { actions.setStyle(style) }
    }
    @objc private func toggleNotify() { actions.setNotify(!(view?.notify ?? true)) }
    @objc private func toggleIsland() { actions.setIsland(!(view?.island ?? true)) }
    @objc private func tryIsland() { actions.tryIsland() }
    @objc private func toggleLoginItem() { actions.setLoginItem(!(extras.loginItem ?? false)) }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        actions.willOpen()
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
    }

    // The rows draw their own highlight, so they redraw as it moves.
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for row in rows { row.needsDisplay = true }
    }
}
