import AppKit

struct GitTagDialogResult {
    let name: String
    let annotated: Bool
    let message: String
    let pushToOrigin: Bool
}

/// A field inside an alert's accessory view. It takes focus with the caret at
/// the end of the text and in a colour that shows on the dark panel, instead
/// of the shared field editor's default.
private final class CaretTextField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            // The field editor selects all text after this returns.
            DispatchQueue.main.async { [weak self] in
                guard let self, let editor = self.currentEditor() as? NSTextView else { return }
                editor.insertionPointColor = .labelColor
                editor.selectedRange = NSRange(location: self.stringValue.utf16.count, length: 0)
            }
        }
        return accepted
    }
}

private final class GitTagDialogView: NSView {
    let nameField = CaretTextField()
    let typePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let messageField = CaretTextField()
    let pushCheckbox = NSButton(checkboxWithTitle: "Push to origin", target: nil, action: nil)

    static let fieldWidth: CGFloat = 300

    init(suggestion: GitVersionSuggestionInfo, canPush: Bool) {
        super.init(frame: .zero)
        nameField.stringValue = suggestion.version
        nameField.placeholderString = "v1.0.0"
        typePopup.addItems(withTitles: ["Annotated", "Lightweight"])
        messageField.placeholderString = "Optional"
        pushCheckbox.state = canPush ? .on : .off
        pushCheckbox.isEnabled = canPush
        pushCheckbox.toolTip = canPush ? "Push the new tag to origin" : "No origin remote is available"

        let previous = suggestion.previousTag ?? "no previous SemVer tag"
        let detail = NSTextField(wrappingLabelWithString: "Suggested from \(previous) and \(suggestion.commitCount) commit\(suggestion.commitCount == 1 ? "" : "s"). Unknown commit formats use a patch bump.")
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.preferredMaxLayoutWidth = Self.fieldWidth

        // The hint sits in the field column, right under the checkbox, so
        // nothing is left floating between the form and the buttons.
        let grid = NSGridView(views: [
            [label("Name:"), nameField],
            [label("Type:"), typePopup],
            [label("Message:"), messageField],
            [NSGridCell.emptyContentView, pushCheckbox],
            [NSGridCell.emptyContentView, detail],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = Self.fieldWidth
        grid.row(at: 4).topPadding = -2
        for row in 0..<3 { grid.row(at: row).rowAlignment = .firstBaseline }
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor),
            grid.topAnchor.constraint(equalTo: topAnchor),
            grid.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // NSAlert lays out its accessory view by frame: hug the content.
        setFrameSize(fittingSize)
    }

    required init?(coder: NSCoder) { nil }

    private func label(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        return field
    }
}

/// One table row: a commit, or the "Uncommitted Changes" entry on top.
struct GitGraphRow: Equatable {
    var commit: GitCommitInfo?
    var uncommittedCount = 0
    var lane: UInt32
    var passing: [UInt32]
    var incoming: [UInt32]
    var outgoing: [UInt32]
    /// Tags on `origin`; nil when there is no origin or it could not be read.
    var originTags: Set<String>?
    var pinned = false
}

enum GitGraphRows {
    /// Commits in order, with the working-tree entry first when there are
    /// uncommitted changes. That entry hangs off the first (newest) commit.
    static func make(commits: [GitCommitInfo], uncommitted: Int,
                     originTags: Set<String>? = nil, pinned: Set<String> = []) -> [GitGraphRow] {
        var rows = commits.map {
            GitGraphRow(commit: $0, lane: $0.lane, passing: $0.passing,
                        incoming: $0.incoming, outgoing: $0.outgoing, originTags: originTags,
                        pinned: pinned.contains($0.hash))
        }
        if uncommitted > 0 {
            let lane = commits.first?.lane ?? 0
            // The core knows nothing of the working-tree entry, so the
            // newest commit has no line coming in. Without this the line
            // from the Uncommitted dot stops at the row edge.
            if !commits.isEmpty, !rows[0].incoming.contains(lane) { rows[0].incoming.append(lane) }
            rows.insert(GitGraphRow(commit: nil, uncommittedCount: uncommitted, lane: lane,
                                    passing: [], incoming: [], outgoing: commits.isEmpty ? [] : [lane],
                                    originTags: originTags),
                        at: 0)
        }
        return rows
    }

    static func laneCount(_ rows: [GitGraphRow]) -> Int {
        var widest: UInt32 = 0
        for row in rows {
            widest = max(widest, row.lane)
            for lane in row.passing { widest = max(widest, lane) }
            for lane in row.incoming { widest = max(widest, lane) }
            for lane in row.outgoing { widest = max(widest, lane) }
        }
        return Int(widest) + 1
    }
}

/// The Git Graph editor tab: a commit table whose first column draws
/// the branch lanes, like the Git Graph extension in VS Code.
@MainActor
final class GitGraphPanel: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let rowHeight: CGFloat = 24
    static let laneWidth: CGFloat = 14
    /// Commits loaded first, and added each time the list is scrolled to its end.
    static let commitLimit: UInt32 = 500

    var workspace: Workspace? {
        didSet {
            originTags = nil
            // Keep in-flight reads marked busy until they return; they belong
            // to the old workspace and must not overwrite the new one's state.
            if loadingOrigin { originRefreshPending = true }
            if loading { reloadPending = true }
            loadPinned()
            limit = pageSize
            hasMore = false
            branchFilter = nil
            authorFilter = nil
            showRemotes = true
            remoteCheckbox.state = .on
            branchChoices = []
            authorChoices = []
            rebuildChoices()
        }
    }
    /// Size of one page of history. Tests use a small one.
    var pageSize: UInt32 = GitGraphPanel.commitLimit
    /// How many commits to read now; grows by a page when scrolling reaches the end.
    private var limit: UInt32 = GitGraphPanel.commitLimit
    /// The last read filled the limit, so older commits probably exist.
    private(set) var hasMore = false
    /// Status-line text for the result of a context-menu action.
    var onMessage: ((String) -> Void)?
    /// Called after an action changed the repository (branch, tag, HEAD).
    var onRepositoryChanged: (() -> Void)?

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let empty = NSTextField(labelWithString: "No commits")
    private let refreshButton = NSButton()
    private let toolbar = NSStackView()
    private let branchPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let authorPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let remoteCheckbox = NSButton(checkboxWithTitle: "Remote", target: nil, action: nil)
    private let headButton = NSButton()
    private let searchButton = NSButton()
    private let searchField = NSSearchField()
    private let operationProgress = NSProgressIndicator()
    /// Branch the graph starts from; nil shows every ref.
    private(set) var branchFilter: String?
    /// Author the graph is limited to; nil shows everyone.
    private(set) var authorFilter: String?
    /// Whether remote-tracking branches are shown.
    private(set) var showRemotes = true
    /// Names offered by the branch and author pop-ups.
    private var branchChoices: [GitBranchInfo] = []
    private var authorChoices: [String] = []
    private var currentBranch: String?
    /// Bumped by every filter change, so a read that started before it is redone.
    private var generation = 0
    private(set) var rows: [GitGraphRow] = []
    private var timer: Timer?
    private var loading = false
    private var reloadPending = false
    private var loadingOrigin = false
    /// A tag operation can finish while an earlier remote read is in flight.
    private var originRefreshPending = false
    private(set) var isPerformingOperation = false
    private var commits: [GitCommitInfo] = []
    private var uncommitted = 0
    /// Tags on origin as of the last successful read; nil when unknown.
    private(set) var originTags: Set<String>?
    /// Commits the user pinned, saved per workspace.
    private(set) var pinned: Set<String> = []
    /// The commit chosen with "Select for Compare".
    private(set) var compareBase: String?
    /// Opens what a commit, the working tree or a comparison changed, in an editor tab.
    var onOpenChanges: ((GitChangesSource) -> Void)?
    /// Asks which kind of reset to do; nil cancels. Tests replace it.
    var chooseResetMode: (_ detail: String) -> GitResetModeInfo? = { detail in
        let alert = NSAlert()
        alert.messageText = "Reset current branch to this commit"
        alert.informativeText = detail
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
        popup.addItems(withTitles: [
            "Soft: keep all changes staged",
            "Mixed: keep all changes, unstaged",
            "Hard: discard all changes",
        ])
        alert.accessoryView = popup
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return [GitResetModeInfo.soft, .mixed, .hard][popup.indexOfSelectedItem]
    }
    /// Asks before a destructive or history-changing action. Tests replace it.
    var confirm: (_ title: String, _ detail: String, _ button: String) -> Bool = { title, detail, button in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd MMM yyyy HH:mm"
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.table)
        setAccessibilityLabel("Git graph")
        setAccessibilityIdentifier("git-graph-panel")

        let columns: [(String, String, CGFloat, CGFloat)] = [
            ("Graph", "Graph", 60, 40),
            ("Description", "Description", 520, 160),
            ("Date", "Date", 130, 100),
            ("Author", "Author", 130, 80),
            ("Commit", "Commit", 80, 60),
        ]
        for (identifier, title, width, minWidth) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            column.minWidth = minWidth
            column.resizingMask = identifier == "Description" ? .autoresizingMask : .userResizingMask
            table.addTableColumn(column)
        }
        table.headerView = NSTableHeaderView()
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .regular
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setAccessibilityIdentifier("git-graph-results")
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked(_:))
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu

        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        refreshButton.isBordered = false
        refreshButton.imagePosition = .imageOnly
        refreshButton.contentTintColor = .secondaryLabelColor
        refreshButton.toolTip = "Refresh"
        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked(_:))
        refreshButton.setAccessibilityLabel("Refresh git graph")
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        configureToolbar()

        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        empty.textColor = .secondaryLabelColor
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.isHidden = true
        addSubview(scroll)
        addSubview(empty)
        addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: Self.toolbarHeight),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // The toolbar fills the width when it fits. In a narrower panel it
        // runs past the right edge rather than breaking its buttons' fixed
        // widths, which logged an Auto Layout conflict on every layout pass.
        let trailing = toolbar.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = .init(999)
        trailing.isActive = true
        rebuildChoices()
    }

    // MARK: Toolbar

    static let toolbarHeight: CGFloat = 36

    private func configureToolbar() {
        func label(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: 12, weight: .semibold)
            return field
        }
        func icon(_ button: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.contentTintColor = .secondaryLabelColor
            button.toolTip = tip
            button.target = self
            button.action = action
            button.setAccessibilityLabel(tip)
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        for popup in [branchPopup, authorPopup] {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 12)
            popup.target = self
            popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
            popup.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
            // Not required: a panel narrower than the toolbar (zero width
            // before its first layout, in tests) would otherwise conflict.
            let minimum = popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 110)
            minimum.priority = .defaultHigh
            minimum.isActive = true
        }
        branchPopup.action = #selector(branchChosen(_:))
        branchPopup.setAccessibilityLabel("Branches")
        branchPopup.setAccessibilityIdentifier("git-graph-branches")
        authorPopup.action = #selector(authorChosen(_:))
        authorPopup.setAccessibilityLabel("Authors")
        authorPopup.setAccessibilityIdentifier("git-graph-authors")

        remoteCheckbox.state = .on
        remoteCheckbox.target = self
        remoteCheckbox.action = #selector(remoteToggled(_:))
        remoteCheckbox.font = .systemFont(ofSize: 12, weight: .semibold)
        remoteCheckbox.setAccessibilityIdentifier("git-graph-remote")

        icon(headButton, "scope", "Scroll to HEAD", #selector(scrollToHeadClicked(_:)))
        icon(searchButton, "magnifyingglass", "Find commit", #selector(searchClicked(_:)))
        icon(refreshButton, "arrow.clockwise", "Refresh", #selector(refreshClicked(_:)))
        refreshButton.setAccessibilityLabel("Refresh git graph")

        searchField.placeholderString = "Subject, author, hash or ref"
        searchField.controlSize = .small
        searchField.target = self
        searchField.action = #selector(searchSubmitted(_:))
        searchField.sendsSearchStringImmediately = false
        searchField.isHidden = true
        searchField.setAccessibilityIdentifier("git-graph-search")
        searchField.widthAnchor.constraint(equalToConstant: 200).isActive = true

        operationProgress.style = .spinning
        operationProgress.controlSize = .small
        operationProgress.isIndeterminate = true
        operationProgress.isDisplayedWhenStopped = false
        operationProgress.isHidden = true
        operationProgress.setAccessibilityLabel("Git operation in progress")
        operationProgress.widthAnchor.constraint(equalToConstant: 16).isActive = true
        operationProgress.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 8
        toolbar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 10)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.setAccessibilityRole(.toolbar)
        for view in [label("Branches:"), branchPopup, label("Authors:"), authorPopup, remoteCheckbox,
                     spacer, searchField, operationProgress, headButton, searchButton, refreshButton] {
            toolbar.addArrangedSubview(view)
        }
    }

    /// Fills both pop-ups from the loaded choices, keeping the selection.
    /// A chosen branch or author that no longer exists falls back to "all".
    private func rebuildChoices() {
        if let branch = branchFilter, !branchChoices.isEmpty,
           !branchChoices.contains(where: { $0.name == branch && (showRemotes || !$0.remote) }) {
            branchFilter = nil
        }
        branchPopup.removeAllItems()
        branchPopup.addItem(withTitle: "Show All")
        branchPopup.menu?.addItem(.separator())
        let locals = branchChoices.filter { !$0.remote }
        let remotes = showRemotes ? branchChoices.filter(\.remote) : []
        for branch in locals + remotes {
            let item = NSMenuItem(title: branch.name, action: nil, keyEquivalent: "")
            item.representedObject = branch.name
            branchPopup.menu?.addItem(item)
        }
        if let branch = branchFilter, !branchChoices.contains(where: { $0.name == branch }) {
            // Chosen before the list arrived; keep it visible.
            let item = NSMenuItem(title: branch, action: nil, keyEquivalent: "")
            item.representedObject = branch
            branchPopup.menu?.addItem(item)
        }
        if let branch = branchFilter { branchPopup.selectItem(withTitle: branch) } else { branchPopup.selectItem(at: 0) }

        authorPopup.removeAllItems()
        authorPopup.addItem(withTitle: "All")
        authorPopup.menu?.addItem(.separator())
        var names = authorChoices
        if let author = authorFilter, !names.contains(author) { names.append(author) }
        for name in names {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = name
            authorPopup.menu?.addItem(item)
        }
        if let author = authorFilter { authorPopup.selectItem(withTitle: author) } else { authorPopup.selectItem(at: 0) }
    }

    /// Reads branch names (and author names when `authors`) off the main thread.
    private func refreshChoices(authors: Bool) {
        guard let workspace else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let branches = try? workspace.gitBranches()
            let names = authors ? (try? workspace.gitAuthors()) : nil
            Task { @MainActor [weak self] in
                guard let self, self.workspace === workspace else { return }
                if let branches {
                    self.branchChoices = branches
                    self.currentBranch = branches.first { $0.current }?.name
                }
                if let names { self.authorChoices = names }
                self.rebuildChoices()
            }
        }
    }

    /// Reloads after a filter changed, from the first page.
    func filtersChanged() {
        generation += 1
        limit = pageSize
        hasMore = false
        refresh()
    }

    func setBranchFilter(_ name: String?) {
        guard name != branchFilter else { return }
        branchFilter = name
        rebuildChoices()
        filtersChanged()
    }

    func setAuthorFilter(_ name: String?) {
        guard name != authorFilter else { return }
        authorFilter = name
        rebuildChoices()
        filtersChanged()
    }

    func setShowRemotes(_ show: Bool) {
        guard show != showRemotes else { return }
        showRemotes = show
        remoteCheckbox.state = show ? .on : .off
        rebuildChoices()
        filtersChanged()
    }

    @objc private func branchChosen(_ sender: NSPopUpButton) {
        setBranchFilter(sender.selectedItem?.representedObject as? String)
    }

    @objc private func authorChosen(_ sender: NSPopUpButton) {
        setAuthorFilter(sender.selectedItem?.representedObject as? String)
    }

    @objc private func remoteToggled(_ sender: NSButton) { setShowRemotes(sender.state == .on) }

    @objc private func scrollToHeadClicked(_ sender: Any?) { scrollToHead() }

    /// Selects and shows the checked-out commit, or says why it cannot.
    func scrollToHead() {
        guard let index = rows.firstIndex(where: { $0.commit?.refs.contains { $0.kind == .head } == true }) else {
            onMessage?("Git: HEAD is not in the loaded commits")
            return
        }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    // MARK: Find

    @objc private func searchClicked(_ sender: Any?) {
        searchField.isHidden.toggle()
        if searchField.isHidden {
            searchField.stringValue = ""
            focus()
        } else {
            window?.makeFirstResponder(searchField)
        }
    }

    @objc private func searchSubmitted(_ sender: NSSearchField) {
        _ = findNext(sender.stringValue)
    }

    static func matches(_ row: GitGraphRow, _ query: String) -> Bool {
        guard let commit = row.commit else { return false }
        let needle = query.lowercased()
        return commit.subject.lowercased().contains(needle)
            || commit.author.lowercased().contains(needle)
            || commit.hash.lowercased().hasPrefix(needle)
            || commit.refs.contains { $0.name.lowercased().contains(needle) }
    }

    /// Selects the next row after the selection that matches `query`,
    /// wrapping around. Returns whether one was found.
    @discardableResult
    func findNext(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, !rows.isEmpty else { return false }
        let start = table.selectedRow
        for offset in 1...rows.count {
            let index = (max(start, -1) + offset) % rows.count
            if Self.matches(rows[index], query) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
                return true
            }
        }
        onMessage?("Git: no commit matches \"\(query)\"")
        return false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Loads now and keeps the graph current while the tab is showing, so a
    /// commit made from the terminal appears without a manual refresh.
    func start() {
        timer?.invalidate()
        refresh(includeOrigin: true)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            onAppKitMainThread { self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// Own background: the editor's path bar sits behind this tab, and the
    /// translucent table header would blur it through.
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Theme.editorBackground.setFill()
        dirtyRect.intersection(bounds).fill()
    }

    /// Keys go to the table, not to the editor hidden behind this tab.
    func focus() { window?.makeFirstResponder(table) }

    @objc private func refreshClicked(_ sender: Any?) { refresh(includeOrigin: true) }

    /// Reloads the commits. Reading origin's tags contacts the network, so
    /// the 5-second poll skips it; opening the tab, the refresh button and
    /// tag actions include it.
    func refresh(includeOrigin: Bool = false) {
        guard let workspace else {
            commits = []
            uncommitted = 0
            originTags = nil
            rebuild()
            return
        }
        if includeOrigin {
            refreshOriginTags(workspace)
            refreshChoices(authors: true)
        }
        if loading {
            reloadPending = true
            return
        }
        loading = true
        let limit = self.limit
        let generation = self.generation
        let branches = branchFilter.map { [$0] } ?? []
        let authors = authorFilter.map { [$0] } ?? []
        let remotes = showRemotes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let commits = (try? workspace.gitLogGraphFiltered(
                limit: limit, branches: branches, authors: authors, includeRemotes: remotes)) ?? []
            let uncommitted = ((try? workspace.gitStatus())??.changes.count) ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loading = false
                guard self.workspace === workspace else {
                    self.reloadPending = false
                    self.refresh()
                    return
                }
                if self.reloadPending {
                    self.reloadPending = false
                    self.refresh()
                    return
                }
                // A filter changed during the read; this result is for the old one.
                if generation != self.generation { self.refresh(); return }
                self.commits = commits
                self.uncommitted = uncommitted
                self.hasMore = commits.count >= Int(limit)
                self.rebuild()
                // The page may not have been enough to fill the view.
                self.loadMoreIfNeeded()
            }
        }
    }

    /// Reads one more page of history. The lanes are laid out over the whole
    /// list, so it is read again with a larger limit rather than appended.
    func loadMore() {
        guard hasMore, !loading, workspace != nil else { return }
        limit += pageSize
        refresh()
    }

    @objc private func scrolled(_ note: Notification) { loadMoreIfNeeded() }

    private func loadMoreIfNeeded() {
        guard hasMore, !loading, !scroll.isHidden else { return }
        let nearEnd = scroll.contentView.bounds.maxY >= table.bounds.height - 12 * Self.rowHeight
        if nearEnd { loadMore() }
    }

    private func refreshOriginTags(_ workspace: Workspace) {
        if loadingOrigin {
            originRefreshPending = true
            return
        }
        loadingOrigin = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result: Result<Set<String>?, Error> = Result { try workspace.gitRemoteTags().map(Set.init) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loadingOrigin = false
                guard self.workspace === workspace else {
                    self.originRefreshPending = false
                    if let currentWorkspace = self.workspace { self.refreshOriginTags(currentWorkspace) }
                    return
                }
                if self.originRefreshPending {
                    // This read may predate a push/delete. Ignore it and use a fresh one.
                    self.originRefreshPending = false
                    self.refreshOriginTags(workspace)
                    return
                }
                switch result {
                case .success(let tags):
                    self.originTags = tags
                case .failure(let error):
                    // The remote is unknown; stale entries must not offer destructive actions.
                    self.originTags = nil
                    self.onMessage?("Git: could not read tags from origin: \(Self.describe(error))")
                }
                self.rebuild()
            }
        }
    }

    private func rebuild() {
        // The working tree hangs off the checked-out branch, so it is hidden
        // when the view is limited to an author or to another branch.
        let showsWorkingTree = authorFilter == nil && (branchFilter == nil || branchFilter == currentBranch)
        apply(GitGraphRows.make(commits: commits, uncommitted: showsWorkingTree ? uncommitted : 0,
                                originTags: originTags, pinned: pinned))
    }

    // MARK: Pinned commits

    private var pinKey: String? { workspace.map { "GitGraphPinned:" + $0.root() } }

    private func loadPinned() {
        compareBase = nil
        guard let key = pinKey else { pinned = []; return }
        pinned = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    func togglePin(_ hash: String) {
        if !pinned.insert(hash).inserted { pinned.remove(hash) }
        if let key = pinKey { UserDefaults.standard.set(pinned.sorted(), forKey: key) }
        rebuild()
    }

    // MARK: Current branch facts

    private var headCommit: GitCommitInfo? { commits.first { $0.refs.contains { $0.kind == .head } } }
    private var isDetached: Bool {
        headCommit?.refs.first { $0.kind == .head }?.name == "HEAD"
    }

    /// Extra warning text when rewriting would diverge from a pushed branch.
    private func remoteNote() -> String {
        guard let workspace, let head = headCommit,
              (try? workspace.gitIsOnRemote(hash: head.hash)) == true else { return "" }
        return " The current commit is already on a remote branch, so pushing afterwards will need a force push."
    }

    func apply(_ next: [GitGraphRow]) {
        guard next != rows else { return }
        rows = next
        let lanes = GitGraphRows.laneCount(next)
        table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("Graph"))?.width =
            min(240, max(40, CGFloat(lanes) * Self.laneWidth + 16))
        table.reloadData()
        empty.isHidden = !next.isEmpty
        scroll.isHidden = next.isEmpty
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard rows.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        for item in contextItems(forRow: row) { menu.addItem(item) }
    }

    /// Items for one row; empty for the uncommitted-changes row, which is
    /// not a commit.
    func contextItems(forRow row: Int) -> [NSMenuItem] {
        guard rows.indices.contains(row), let commit = rows[row].commit else { return [] }
        func item(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = action as AnyObject
            entry.isEnabled = enabled && !isPerformingOperation
            return entry
        }
        let short = String(commit.hash.prefix(8))
        let isHead = commit.hash == headCommit?.hash
        let branch = headCommit?.refs.first { $0.kind == .head }?.name ?? "HEAD"
        var items: [NSMenuItem] = []

        items.append(item("View Changes") { [weak self] in
            self?.openChanges(.commit(commit.hash))
        })
        items.append(.separator())
        items.append(item("Add Tag…") { [weak self] in
            self?.addTag(to: commit)
        })
        items.append(item("Create Branch…") { [weak self] in
            guard let name = Self.promptName("Create Branch", "Branch name") else { return }
            self?.perform("Created branch \(name)") { try $0.gitCreateBranchAt(name: name, hash: commit.hash) }
        })
        items.append(.separator())

        for ref in commit.refs where ref.kind == .branch {
            items.append(item("Checkout Branch \"\(ref.name)\"") { [weak self] in
                self?.perform("Checked out \(ref.name)") { try $0.gitCheckout(name: ref.name) }
            })
        }
        items.append(item("Checkout Commit (Detached)", enabled: !(isHead && isDetached)) { [weak self] in
            self?.perform("Checked out \(short)") { try $0.gitCheckoutCommit(hash: commit.hash) }
        })
        items.append(item("Cherry Pick…", enabled: !isHead) { [weak self] in
            guard let self, self.confirm("Cherry pick \(short)?",
                                         "Applies this commit's changes as a new commit on \(branch). If it conflicts, it is aborted and nothing changes.",
                                         "Cherry Pick") else { return }
            self.perform("Cherry picked \(short)") { try $0.gitCherryPick(hash: commit.hash) }
        })
        items.append(item("Create Fixup Commit") { [weak self] in
            self?.perform("Created fixup commit for \(short)") { try $0.gitCommitFixup(hash: commit.hash) }
        })
        items.append(item("Create Squash Commit") { [weak self] in
            self?.perform("Created squash commit for \(short)") { try $0.gitCommitSquash(hash: commit.hash) }
        })
        items.append(item("Revert…") { [weak self] in
            guard let self, self.confirm("Revert \(short)?",
                                         "Adds a new commit on \(branch) that undoes this commit. If it conflicts, it is aborted and nothing changes.",
                                         "Revert") else { return }
            self.perform("Reverted \(short)") { try $0.gitRevert(hash: commit.hash) }
        })
        if isHead && !isDetached {
            items.append(item("Reset Last Commit (Soft)…") { [weak self] in
                guard let self, self.confirm("Reset last commit?",
                                             "Removes this commit from \(branch) and keeps its changes staged." + self.remoteNote(),
                                             "Reset") else { return }
                self.perform("Reset last commit (soft)") { try $0.gitResetLastCommitSoft() }
            })
        }
        items.append(item("Drop…", enabled: !isDetached) { [weak self] in
            guard let self, self.confirm("Drop \(short)?",
                                         "Removes this commit from \(branch) and replays the commits after it. This rewrites history; if it conflicts it is aborted and nothing changes." + self.remoteNote(),
                                         "Drop") else { return }
            self.perform("Dropped \(short)") { try $0.gitDropCommit(hash: commit.hash) }
        })
        items.append(.separator())

        if !isHead {
            items.append(item("Merge into current branch…") { [weak self] in
                guard let self, self.confirm("Merge \(short) into \(branch)?",
                                             "Creates a merge commit on \(branch). If it conflicts, it is aborted and nothing changes.",
                                             "Merge") else { return }
                self.perform("Merged \(short) into \(branch)") { try $0.gitMerge(hash: commit.hash) }
            })
            items.append(item("Rebase current branch on this Commit…", enabled: !isDetached) { [weak self] in
                guard let self, self.confirm("Rebase \(branch) on \(short)?",
                                             "Replays the commits of \(branch) on top of this commit. This rewrites history; if it conflicts it is aborted and nothing changes." + self.remoteNote(),
                                             "Rebase") else { return }
                self.perform("Rebased \(branch) on \(short)") { try $0.gitRebaseOnto(hash: commit.hash) }
            })
        }
        items.append(item("Reset current branch to this Commit…", enabled: !isDetached) { [weak self] in
            guard let self else { return }
            let detail = "Moves \(branch) to \(short)." + self.remoteNote()
            guard let mode = self.chooseResetMode(detail) else { return }
            if mode == .hard {
                let lost = self.uncommitted > 0
                    ? "\(self.uncommitted) uncommitted change\(self.uncommitted == 1 ? "" : "s") will be permanently lost."
                    : "Working tree and index will be reset."
                guard self.confirm("Hard reset to \(short)?", lost + " This cannot be undone.", "Hard Reset") else { return }
            }
            self.perform("Reset \(branch) to \(short)") { try $0.gitResetTo(hash: commit.hash, mode: mode) }
        })
        items.append(.separator())

        items.append(item("Copy Commit Hash to Clipboard") { Self.copy(commit.hash) })
        items.append(item("Copy Commit Subject to Clipboard") { Self.copy(commit.subject) })
        items.append(.separator())

        if let base = compareBase, base != commit.hash {
            items.append(item("Compare with Selected (\(base.prefix(8)))") { [weak self] in
                self?.openCompare(from: base, to: commit.hash)
            })
        }
        items.append(item(compareBase == commit.hash ? "Unselect for Compare" : "Select for Compare") { [weak self] in
            guard let self else { return }
            self.compareBase = self.compareBase == commit.hash ? nil : commit.hash
            self.onMessage?(self.compareBase == nil ? "Compare selection cleared"
                                                    : "Selected \(short) for compare; right-click another commit")
        })
        items.append(.separator())
        items.append(item(pinned.contains(commit.hash) ? "Unpin Commit" : "Pin Commit") { [weak self] in
            self?.togglePin(commit.hash)
        })

        let tags = commit.refs.filter { $0.kind == .tag }.map(\.name)
        if !tags.isEmpty { items.append(.separator()) }
        for tag in tags {
            items += tagItems(tag) { title, enabled, action in item(title, enabled: enabled, action) }
        }
        return items
    }

    /// Double-click shows what the commit changed, or the working-tree
    /// changes for the Uncommitted row.
    @objc private func rowDoubleClicked(_ sender: Any?) {
        let row = table.clickedRow
        guard rows.indices.contains(row) else { return }
        if let commit = rows[row].commit {
            openChanges(.commit(commit.hash))
        } else {
            openChanges(.workingTree)
        }
    }

    func openChanges(_ source: GitChangesSource) {
        guard workspace != nil else { return }
        onOpenChanges?(source)
    }

    func openCompare(from: String, to: String) {
        openChanges(.compare(from: from, to: to))
    }

    /// Delete / push entries for one tag. Origin entries only appear when
    /// origin's tags are known, so "local only" is never guessed.
    private func tagItems(_ tag: String, _ item: (String, Bool, @escaping () -> Void) -> NSMenuItem) -> [NSMenuItem] {
        var items = [item("Delete Tag \"\(tag)\" (Local)", true) { [weak self] in
            guard let self, self.confirm("Delete tag \"\(tag)\"?",
                                         "The tag is removed from this repository only. Origin is not changed.",
                                         "Delete") else { return }
            self.perform("Deleted local tag \(tag)", removedLocalTag: tag) { try $0.gitDeleteTag(name: tag) }
        }]
        guard let originTags else { return items }
        if originTags.contains(tag) {
            items.append(item("Delete Tag \"\(tag)\" on origin", true) { [weak self] in
                guard let self, self.confirm("Delete tag \"\(tag)\" on origin?",
                                             "This removes the tag from the shared remote, so it disappears for everyone. The local tag is kept.",
                                             "Delete on origin") else { return }
                self.perform("Deleted tag \(tag) on origin", refreshOrigin: true, updatedOriginTag: (tag, false)) {
                    try $0.gitDeleteRemoteTag(name: tag)
                }
            })
        } else {
            items.append(item("Push Tag \"\(tag)\" to origin", true) { [weak self] in
                self?.perform("Pushed tag \(tag) to origin", refreshOrigin: true, updatedOriginTag: (tag, true)) {
                    try $0.gitPushTag(name: tag)
                }
            })
        }
        return items
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? (() -> Void))?()
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func promptName(_ title: String, _ placeholder: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: "")
        field.placeholderString = placeholder
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private func addTag(to commit: GitCommitInfo) {
        guard let workspace else { return }
        let canPush = originTags != nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let suggestion: Result<GitVersionSuggestionInfo, Error> = Result {
                try workspace.gitSuggestVersion(hash: commit.hash)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch suggestion {
                case .failure(let error):
                    self.onMessage?("Git: \(Self.describe(error))")
                case .success(let suggestion):
                    guard let result = Self.promptTag(
                        commit: String(commit.hash.prefix(8)),
                        suggestion: suggestion,
                        canPush: canPush
                    ) else { return }
                    self.perform("Created tag \(result.name)", refreshOrigin: result.pushToOrigin) { workspace in
                        if result.annotated {
                            try workspace.gitCreateAnnotatedTag(
                                name: result.name,
                                hash: commit.hash,
                                message: result.message
                            )
                        } else {
                            try workspace.gitCreateTag(name: result.name, hash: commit.hash)
                        }
                        if result.pushToOrigin {
                            try workspace.gitPushTag(name: result.name)
                        }
                    }
                }
            }
        }
    }

    private static func promptTag(
        commit: String,
        suggestion: GitVersionSuggestionInfo,
        canPush: Bool
    ) -> GitTagDialogResult? {
        let alert = NSAlert()
        alert.messageText = "Add tag to commit \(commit)"
        let form = GitTagDialogView(suggestion: suggestion, canPush: canPush)
        alert.accessoryView = form
        alert.addButton(withTitle: "Add Tag")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = form.nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = form.nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return GitTagDialogResult(
            name: name,
            annotated: form.typePopup.indexOfSelectedItem == 0,
            message: form.messageField.stringValue,
            pushToOrigin: form.pushCheckbox.state == .on
        )
    }

    /// Runs a git operation off the main thread, then reports and reloads.
    /// `success` is the status-line text when it works.
    private func perform(_ success: String, refreshOrigin: Bool = false, updatedOriginTag: (String, Bool)? = nil,
                         removedLocalTag: String? = nil,
                         _ operation: @escaping @Sendable (Workspace) throws -> Void) {
        guard let workspace, !isPerformingOperation else { return }
        isPerformingOperation = true
        operationProgress.isHidden = false
        operationProgress.startAnimation(nil)
        refreshButton.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failure: String? = {
                do { try operation(workspace); return nil } catch { return Self.describe(error) }
            }()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPerformingOperation = false
                self.operationProgress.stopAnimation(nil)
                self.operationProgress.isHidden = true
                self.refreshButton.isEnabled = true
                guard self.workspace === workspace else { return }
                if failure == nil, let removedLocalTag {
                    for index in self.commits.indices {
                        self.commits[index].refs.removeAll { $0.kind == .tag && $0.name == removedLocalTag }
                    }
                    self.rebuild()
                }
                if failure == nil, let (tag, exists) = updatedOriginTag, var tags = self.originTags {
                    if exists { tags.insert(tag) } else { tags.remove(tag) }
                    self.originTags = tags
                    self.rebuild()
                }
                self.onMessage?(failure.map { "Git: \($0)" } ?? success)
                self.onRepositoryChanged?()
                self.refreshChoices(authors: false)
                self.refresh(includeOrigin: refreshOrigin)
            }
        }
    }

    private nonisolated static func describe(_ error: Error) -> String {
        if case CoreError.Io(let message) = error { return message }
        return "\(error)"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let identifier = tableColumn?.identifier.rawValue else { return nil }
        let item = rows[row]
        switch identifier {
        case "Graph":
            let view = (tableView.makeView(withIdentifier: GitGraphLaneView.reuse, owner: self) as? GitGraphLaneView)
                ?? GitGraphLaneView()
            view.identifier = GitGraphLaneView.reuse
            view.row = item
            return view
        case "Description":
            let view = (tableView.makeView(withIdentifier: GitGraphDescriptionView.reuse, owner: self) as? GitGraphDescriptionView)
                ?? GitGraphDescriptionView()
            view.identifier = GitGraphDescriptionView.reuse
            view.row = item
            return view
        default:
            let cell = (tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("git-graph-cell"), owner: self) as? NSTextField)
                ?? NSTextField(labelWithString: "")
            cell.identifier = NSUserInterfaceItemIdentifier("git-graph-cell")
            cell.font = .systemFont(ofSize: 12)
            cell.textColor = .secondaryLabelColor
            cell.lineBreakMode = .byTruncatingTail
            cell.stringValue = Self.text(for: identifier, item: item)
            return cell
        }
    }

    static func text(for column: String, item: GitGraphRow) -> String {
        guard let commit = item.commit else {
            switch column {
            case "Date": return dateFormatter.string(from: Date())
            case "Author", "Commit": return "*"
            default: return ""
            }
        }
        switch column {
        case "Date": return dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(commit.timestamp)))
        case "Author": return commit.author
        case "Commit": return String(commit.hash.prefix(8))
        default: return ""
        }
    }
}

/// Colors for lanes, cycled by lane index.
enum GitGraphPalette {
    static let colors: [NSColor] = [
        NSColor(srgbRed: 0.00, green: 0.45, blue: 0.85, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.70, blue: 0.40, alpha: 1),
        NSColor(srgbRed: 0.90, green: 0.55, blue: 0.10, alpha: 1),
        NSColor(srgbRed: 0.70, green: 0.30, blue: 0.80, alpha: 1),
        NSColor(srgbRed: 0.85, green: 0.25, blue: 0.30, alpha: 1),
        NSColor(srgbRed: 0.10, green: 0.70, blue: 0.75, alpha: 1),
    ]

    static func color(_ lane: UInt32) -> NSColor { colors[Int(lane) % colors.count] }
}

/// The lane drawing for one row.
@MainActor
final class GitGraphLaneView: NSView {
    static let reuse = NSUserInterfaceItemIdentifier("git-graph-lanes")

    var row: GitGraphRow? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    private func x(_ lane: UInt32) -> CGFloat {
        8 + CGFloat(lane) * GitGraphPanel.laneWidth + GitGraphPanel.laneWidth / 2
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let row else { return }
        let mid = bounds.midY
        func stroke(_ lane: UInt32, _ from: NSPoint, _ to: NSPoint) {
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .butt
            path.lineJoinStyle = .round
            path.move(to: from)
            if from.x == to.x {
                path.line(to: to)
            } else {
                // One smooth S-curve over the whole half row. Both control
                // points sit on the end lanes, so the line leaves its node
                // and joins the next lane vertically, with no corner.
                let reach = (to.y - from.y) * 0.5
                path.curve(to: to,
                           controlPoint1: NSPoint(x: from.x, y: from.y + reach),
                           controlPoint2: NSPoint(x: to.x, y: to.y - reach))
            }
            GitGraphPalette.color(lane).setStroke()
            path.stroke()
        }
        for lane in row.passing {
            stroke(lane, NSPoint(x: x(lane), y: 0), NSPoint(x: x(lane), y: bounds.maxY))
        }
        for lane in row.incoming {
            stroke(lane, NSPoint(x: x(lane), y: 0), NSPoint(x: x(row.lane), y: mid))
        }
        for lane in row.outgoing {
            stroke(lane, NSPoint(x: x(row.lane), y: mid), NSPoint(x: x(lane), y: bounds.maxY))
        }
        let center = NSPoint(x: x(row.lane), y: mid)
        let radius: CGFloat = 4
        let dot = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                              width: radius * 2, height: radius * 2))
        if row.commit == nil {
            Theme.editorBackground.resolved(for: effectiveAppearance).setFill()
            dot.fill()
            NSColor.secondaryLabelColor.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        } else {
            GitGraphPalette.color(row.lane).setFill()
            dot.fill()
        }
    }
}

/// Ref pills followed by the commit subject (or the uncommitted-changes
/// label, in bold).
@MainActor
final class GitGraphDescriptionView: NSView {
    static let reuse = NSUserInterfaceItemIdentifier("git-graph-description")

    var row: GitGraphRow? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    private static let pillFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let textFont = NSFont.systemFont(ofSize: 12)

    override func draw(_ dirtyRect: NSRect) {
        guard let row else { return }
        var x: CGFloat = 4
        if row.pinned, let pin = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular)) {
            let tinted = pin.tinted(with: Theme.accent)
            tinted.draw(in: NSRect(x: x, y: (bounds.height - 12) / 2, width: 12, height: 12))
            x += 16
        }
        let textHeight = Self.textFont.boundingRectForFont.height
        let textY = (bounds.height - textHeight) / 2

        guard let commit = row.commit else {
            let title = NSAttributedString(
                string: "Uncommitted Changes (\(row.uncommittedCount))",
                attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                             .foregroundColor: NSColor.labelColor])
            title.draw(at: NSPoint(x: x, y: textY))
            return
        }

        for ref in commit.refs {
            let color = Self.color(for: ref.kind)
            // A tag missing from origin is drawn as an outline.
            let localOnly = ref.kind == .tag && (row.originTags.map { !$0.contains(ref.name) } ?? false)
            let label = NSAttributedString(
                string: ref.name,
                attributes: [.font: Self.pillFont, .foregroundColor: localOnly ? color : NSColor.white])
            let size = label.size()
            let pill = NSRect(x: x, y: (bounds.height - 16) / 2, width: ceil(size.width) + 12, height: 16)
            let shape = NSBezierPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            if localOnly {
                color.setStroke()
                shape.lineWidth = 1
                shape.stroke()
            } else {
                color.setFill()
                shape.fill()
            }
            label.draw(at: NSPoint(x: pill.minX + 6, y: pill.minY + (16 - size.height) / 2))
            x = pill.maxX + 5
        }
        guard x < bounds.width else { return }
        let subject = NSMutableAttributedString(
            string: commit.subject,
            attributes: [.font: Self.textFont, .foregroundColor: NSColor.labelColor])
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        subject.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: subject.length))
        subject.draw(in: NSRect(x: x, y: textY, width: bounds.width - x - 4, height: textHeight))
    }

    private static func color(for kind: GitRefKindInfo) -> NSColor {
        switch kind {
        case .head: Theme.accent
        case .branch: NSColor(srgbRed: 0.20, green: 0.60, blue: 0.35, alpha: 1)
        case .remote: NSColor(srgbRed: 0.45, green: 0.45, blue: 0.55, alpha: 1)
        case .tag: NSColor(srgbRed: 0.80, green: 0.50, blue: 0.10, alpha: 1)
        }
    }
}

private extension NSImage {
    /// A copy filled with `color`, for symbols drawn outside a control.
    func tinted(with color: NSColor) -> NSImage {
        let copy = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return copy
    }
}
