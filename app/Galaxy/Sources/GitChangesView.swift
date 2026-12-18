import AppKit

/// What a changes tab shows.
enum GitChangesSource: Equatable {
    /// What one commit changed, against its first parent.
    case commit(String)
    /// Staged, unstaged and untracked changes against HEAD.
    case workingTree
    /// The files that differ between two commits ("Select for Compare").
    case compare(from: String, to: String)

    var title: String {
        switch self {
        case .commit(let hash): "Changes \(hash.prefix(8))"
        case .workingTree: "Uncommitted Changes"
        case .compare(let from, let to): "Compare \(from.prefix(8)) \u{2192} \(to.prefix(8))"
        }
    }
}

/// How the selected file is shown.
enum GitChangesViewMode: Int {
    case unified
    case sideBySide
    /// The whole file as of the commit (or as it is on disk).
    case file
}

/// One side of a side-by-side row.
struct GitSideBySideLine: Equatable {
    enum Kind { case context, added, removed, blank, header }
    var number: Int?
    var text: String
    var kind: Kind

    static let blank = GitSideBySideLine(number: nil, text: "", kind: .blank)
}

struct GitSideBySideRow: Equatable {
    var left: GitSideBySideLine
    var right: GitSideBySideLine
}

/// Turns one file's unified diff into aligned old/new rows. Pure, so it can
/// be tested.
enum GitSideBySide {
    private static let metadata = ["rename ", "new file", "deleted file", "Binary files", "similarity",
                                   "old mode", "new mode", "copy "]

    static func rows(from diff: String) -> [GitSideBySideRow] {
        var rows: [GitSideBySideRow] = []
        var removed: [GitSideBySideLine] = []
        var added: [GitSideBySideLine] = []
        var oldNumber = 0
        var newNumber = 0
        var inHunk = false

        // Removed and added runs sit next to each other: the first removed
        // line pairs with the first added line, and so on.
        func flush() {
            for i in 0..<max(removed.count, added.count) {
                rows.append(GitSideBySideRow(left: i < removed.count ? removed[i] : .blank,
                                             right: i < added.count ? added[i] : .blank))
            }
            removed = []
            added = []
        }

        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("@@") {
                flush()
                (oldNumber, newNumber) = hunkStart(line)
                inHunk = true
                let header = GitSideBySideLine(number: nil, text: line, kind: .header)
                rows.append(GitSideBySideRow(left: header, right: header))
                continue
            }
            if !inHunk || line.hasPrefix("diff --git") {
                flush()
                inHunk = false
                if metadata.contains(where: line.hasPrefix) {
                    let header = GitSideBySideLine(number: nil, text: line, kind: .header)
                    rows.append(GitSideBySideRow(left: header, right: header))
                }
                continue
            }
            let text = String(line.dropFirst())
            switch line.first {
            case "-":
                removed.append(GitSideBySideLine(number: oldNumber, text: text, kind: .removed))
                oldNumber += 1
            case "+":
                added.append(GitSideBySideLine(number: newNumber, text: text, kind: .added))
                newNumber += 1
            case " ":
                flush()
                rows.append(GitSideBySideRow(
                    left: GitSideBySideLine(number: oldNumber, text: text, kind: .context),
                    right: GitSideBySideLine(number: newNumber, text: text, kind: .context)))
                oldNumber += 1
                newNumber += 1
            default:
                continue
            }
        }
        flush()
        return rows
    }

    /// First old and new line number of a hunk header, `@@ -12,5 +14,7 @@`.
    static func hunkStart(_ header: String) -> (Int, Int) {
        let parts = header.split(separator: " ")
        func number(_ part: Substring?) -> Int {
            guard let part else { return 0 }
            return Int(part.dropFirst().split(separator: ",").first ?? "") ?? 0
        }
        guard parts.count >= 3 else { return (0, 0) }
        return (number(parts[1]), number(parts[2]))
    }

    /// Both sides always get the same number of lines, so they stay aligned
    /// when scrolled together. A removed line next to an added one marks
    /// the words that differ.
    static func attributed(_ rows: [GitSideBySideRow]) -> (left: NSAttributedString, right: NSAttributedString) {
        let left = NSMutableAttributedString()
        let right = NSMutableAttributedString()
        for row in rows {
            var oldWords: [NSRange] = []
            var newWords: [NSRange] = []
            if row.left.kind == .removed, row.right.kind == .added {
                (oldWords, newWords) = GitWordDiff.changedRanges(old: row.left.text, new: row.right.text)
            }
            left.append(attributed(row.left, words: oldWords, wordColor: Theme.diffRemovedWord))
            right.append(attributed(row.right, words: newWords, wordColor: Theme.diffAddedWord))
        }
        return (left, right)
    }

    private static func attributed(_ line: GitSideBySideLine, words: [NSRange], wordColor: NSColor) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        var gutter = "     "
        if let number = line.number { gutter = String(repeating: " ", count: max(0, 4 - String(number).count)) + "\(number) " }
        if line.kind == .header { gutter = "" }
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        switch line.kind {
        case .added: attributes[.backgroundColor] = Theme.diffAdded
        case .removed: attributes[.backgroundColor] = Theme.diffRemoved
        case .blank: attributes[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.08)
        case .header: attributes[.foregroundColor] = Theme.accent
        case .context: break
        }
        let result = NSMutableAttributedString(string: gutter, attributes: attributes)
        if !gutter.isEmpty, line.kind != .blank {
            result.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor,
                                range: NSRange(location: 0, length: result.length))
        }
        result.append(NSAttributedString(string: line.text + "\n", attributes: attributes))
        for range in words {
            result.addAttribute(.backgroundColor, value: wordColor,
                                range: NSRange(location: gutter.utf16.count + range.location, length: range.length))
        }
        return result
    }
}

/// An editor tab: the files one commit (or the working tree, or a
/// comparison) changed on the left, the selected file's diff on the right.
@MainActor
final class GitChangesView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private struct Loaded: Sendable {
        var detail: GitCommitDetailInfo?
        var files: [GitFileDiffInfo]
        var repoRoot: String?
    }

    private nonisolated static let maxFileBytes = 2 * 1024 * 1024

    private let workspace: Workspace
    let source: GitChangesSource
    /// Opens a path relative to the workspace root in the editor.
    var onOpenFile: ((String) -> Void)?
    private let table = NSTableView()
    private let textView = NSTextView()
    private let leftText = NSTextView()
    private let rightText = NSTextView()
    private let leftScroll = NSScrollView()
    private let rightScroll = NSScrollView()
    private let diffScroll = NSScrollView()
    private let sideSplit = NSSplitView()
    private let split = NSSplitView()
    private let header = NSTextField(wrappingLabelWithString: "Loading…")
    private let modeControl = NSSegmentedControl(labels: ["Unified", "Side by Side", "File"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private(set) var files: [GitFileDiffInfo] = []
    private(set) var detail: GitCommitDetailInfo?
    private(set) var mode: GitChangesViewMode = .unified
    private var repoRoot: String?
    private var diffRequest = 0
    private var positionedDivider = false

    /// Text of the unified and file views.
    var shownText: String { textView.string }
    /// Text of the old and new sides.
    var sideTexts: (left: String, right: String) { (leftText.string, rightText.string) }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd MMM yyyy HH:mm"
        return formatter
    }()

    init(workspace: Workspace, source: GitChangesSource) {
        self.workspace = workspace
        self.source = source
        super.init(frame: .zero)
        setAccessibilityIdentifier("git-changes-view")
        buildContent()
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Own background: the editor's path bar sits behind this tab.
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Theme.editorBackground.setFill()
        dirtyRect.intersection(bounds).fill()
    }

    override func layout() {
        super.layout()
        if !positionedDivider, bounds.width > 600 {
            positionedDivider = true
            split.setPosition(300, ofDividerAt: 0)
        }
    }

    /// Keys go to the file list, not to the editor hidden behind this tab.
    func focus() { window?.makeFirstResponder(table) }

    private static func configure(_ view: NSTextView, identifier: String) {
        view.isEditable = false
        view.isRichText = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.isHorizontallyResizable = true
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                   height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("File diff")
        view.setAccessibilityIdentifier(identifier)
    }

    private func buildContent() {
        let status = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("status"))
        status.width = 24
        status.minWidth = 24
        status.maxWidth = 24
        let path = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        path.resizingMask = .autoresizingMask
        table.addTableColumn(status)
        table.addTableColumn(path)
        table.headerView = nil
        table.rowHeight = 22
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("git-changes-files")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu

        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        list.drawsBackground = false
        list.translatesAutoresizingMaskIntoConstraints = false

        header.textColor = .secondaryLabelColor
        header.font = .systemFont(ofSize: 11)
        header.isSelectable = true
        header.maximumNumberOfLines = 12
        header.lineBreakMode = .byTruncatingTail
        header.setAccessibilityIdentifier("git-changes-header")
        header.translatesAutoresizingMaskIntoConstraints = false
        let left = NSView()
        left.addSubview(header)
        left.addSubview(list)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: left.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
            list.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: left.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: left.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: left.bottomAnchor),
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])

        Self.configure(textView, identifier: "git-changes-diff")
        Self.configure(leftText, identifier: "git-changes-diff-old")
        Self.configure(rightText, identifier: "git-changes-diff-new")
        diffScroll.documentView = textView
        diffScroll.hasVerticalScroller = true
        diffScroll.hasHorizontalScroller = true
        diffScroll.translatesAutoresizingMaskIntoConstraints = false

        leftScroll.documentView = leftText
        leftScroll.hasVerticalScroller = false
        leftScroll.hasHorizontalScroller = true
        rightScroll.documentView = rightText
        rightScroll.hasVerticalScroller = true
        rightScroll.hasHorizontalScroller = true
        for scroll in [leftScroll, rightScroll] {
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(sideScrolled(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }
        sideSplit.isVertical = true
        sideSplit.dividerStyle = .thin
        sideSplit.addArrangedSubview(leftScroll)
        sideSplit.addArrangedSubview(rightScroll)
        sideSplit.isHidden = true
        sideSplit.translatesAutoresizingMaskIntoConstraints = false

        modeControl.target = self
        modeControl.action = #selector(modeChanged(_:))
        modeControl.selectedSegment = mode.rawValue
        modeControl.setAccessibilityIdentifier("git-changes-mode")
        modeControl.translatesAutoresizingMaskIntoConstraints = false
        let right = NSView()
        right.addSubview(modeControl)
        right.addSubview(diffScroll)
        right.addSubview(sideSplit)
        NSLayoutConstraint.activate([
            modeControl.topAnchor.constraint(equalTo: right.topAnchor, constant: 6),
            modeControl.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 8),
            diffScroll.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 6),
            diffScroll.leadingAnchor.constraint(equalTo: right.leadingAnchor),
            diffScroll.trailingAnchor.constraint(equalTo: right.trailingAnchor),
            diffScroll.bottomAnchor.constraint(equalTo: right.bottomAnchor),
            sideSplit.topAnchor.constraint(equalTo: diffScroll.topAnchor),
            sideSplit.leadingAnchor.constraint(equalTo: diffScroll.leadingAnchor),
            sideSplit.trailingAnchor.constraint(equalTo: diffScroll.trailingAnchor),
            sideSplit.bottomAnchor.constraint(equalTo: diffScroll.bottomAnchor),
        ])

        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.translatesAutoresizingMaskIntoConstraints = false
        addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor),
            split.trailingAnchor.constraint(equalTo: trailingAnchor),
            split.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// Keeps the old and new sides on the same line.
    @objc private func sideScrolled(_ note: Notification) {
        guard let moved = note.object as? NSClipView else { return }
        let other = moved === leftScroll.contentView ? rightScroll.contentView : leftScroll.contentView
        guard abs(other.bounds.origin.y - moved.bounds.origin.y) > 0.5 else { return }
        other.scroll(to: NSPoint(x: other.bounds.origin.x, y: moved.bounds.origin.y))
        (other.superview as? NSScrollView)?.reflectScrolledClipView(other)
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        setMode(GitChangesViewMode(rawValue: sender.selectedSegment) ?? .unified)
    }

    func setMode(_ newMode: GitChangesViewMode) {
        mode = newMode
        modeControl.selectedSegment = newMode.rawValue
        diffScroll.isHidden = newMode == .sideBySide
        sideSplit.isHidden = newMode != .sideBySide
        showSelected()
    }

    private func load() {
        let (workspace, source) = (workspace, source)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<Loaded, Error> = Result {
                let root = try? workspace.gitRepoRoot()
                switch source {
                case .commit(let hash):
                    return Loaded(detail: try workspace.gitCommitDetail(hash: hash),
                                  files: try workspace.gitCommitFiles(hash: hash), repoRoot: root)
                case .workingTree:
                    return Loaded(detail: nil, files: try workspace.gitWorkingTreeFiles(), repoRoot: root)
                case .compare(let from, let to):
                    return Loaded(detail: nil, files: try workspace.gitCompareFiles(from: from, to: to), repoRoot: root)
                }
            }
            Task { @MainActor [weak self] in self?.loaded(result) }
        }
    }

    private func loaded(_ result: Result<Loaded, Error>) {
        switch result {
        case .success(let loaded):
            detail = loaded.detail
            files = loaded.files
            repoRoot = loaded.repoRoot
            header.stringValue = Self.headerText(source: source, detail: loaded.detail, fileCount: loaded.files.count)
            table.reloadData()
            if !files.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
            else { showMessage("") }
        case .failure(let error):
            header.stringValue = "Could not read changes"
            showMessage(Self.describe(error))
        }
    }

    static func headerText(source: GitChangesSource = .workingTree, detail: GitCommitDetailInfo?, fileCount: Int) -> String {
        let count = fileCount == 0 ? "No changes" : "\(fileCount) changed file\(fileCount == 1 ? "" : "s")"
        if case .compare(let from, let to) = source {
            return "Comparing \(from.prefix(8)) \u{2192} \(to.prefix(8))\n\n\(count)"
        }
        guard let detail else { return count }
        let date = dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(detail.timestamp)))
        var lines = [detail.message, ""]
        lines.append("\(detail.author) <\(detail.email)>")
        lines.append("\(date)  \(detail.hash.prefix(8))")
        if !detail.parents.isEmpty {
            lines.append("Parent: " + detail.parents.map { String($0.prefix(8)) }.joined(separator: ", "))
        }
        lines.append("")
        lines.append(count)
        return lines.joined(separator: "\n")
    }

    private static func describe(_ error: Error) -> String {
        if case CoreError.Io(let message) = error { return message }
        return "\(error)"
    }

    // MARK: File list

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard files.indices.contains(row) else { return nil }
        let file = files[row]
        let cell = NSTextField(labelWithString: "")
        cell.lineBreakMode = .byTruncatingMiddle
        if tableColumn?.identifier.rawValue == "status" {
            cell.stringValue = file.status
            cell.alignment = .center
            cell.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
            cell.textColor = GitDiffText.color(forStatus: file.status)
        } else {
            cell.stringValue = file.oldPath.map { "\($0) \u{2192} \(file.path)" } ?? file.path
            cell.font = .systemFont(ofSize: 12)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        showSelected()
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard files.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        for item in contextItems(forRow: row) { menu.addItem(item) }
    }

    /// `path` as an absolute file URL, or nil when the repository root is unknown.
    private func fileURL(_ file: GitFileDiffInfo) -> URL? {
        repoRoot.map { URL(fileURLWithPath: $0).appendingPathComponent(file.path) }
    }

    /// `absolute` relative to the workspace root, or nil when it lies outside.
    static func workspaceRelativePath(of absolute: String, root: String) -> String? {
        let file = URL(fileURLWithPath: absolute).resolvingSymlinksInPath().path
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard file.hasPrefix(prefix), file.count > prefix.count else { return nil }
        return String(file.dropFirst(prefix.count))
    }

    func contextItems(forRow row: Int) -> [NSMenuItem] {
        guard files.indices.contains(row) else { return [] }
        let file = files[row]
        func item(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = action as AnyObject
            entry.isEnabled = enabled
            return entry
        }
        let url = fileURL(file)
        let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let relative = url.flatMap { Self.workspaceRelativePath(of: $0.path, root: workspace.root()) }
        return [
            item("Open File", enabled: exists && relative != nil && onOpenFile != nil) { [weak self] in
                if let relative { self?.onOpenFile?(relative) }
            },
            item("Reveal in Finder", enabled: exists) {
                if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            },
            .separator(),
            item("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            },
        ]
    }

    @objc private func runMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? (() -> Void))?()
    }

    // MARK: Content

    private func showMessage(_ text: String) {
        textView.string = mode == .sideBySide ? "" : text
        leftText.string = mode == .sideBySide ? text : ""
        rightText.string = ""
    }

    private func showSelected() {
        let row = table.selectedRow
        guard files.indices.contains(row) else { return }
        let file = files[row]
        diffRequest += 1
        let request = diffRequest
        showMessage("Loading…")
        let (workspace, source, mode, root) = (workspace, source, mode, repoRoot)
        let parent = detail?.parents.first
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error> = Result {
                try Self.fetch(workspace, source: source, mode: mode, file: file, parent: parent, repoRoot: root)
            }
            Task { @MainActor [weak self] in
                guard let self, request == self.diffRequest else { return }
                switch result {
                case .success(let text): self.show(text)
                case .failure(let error): self.showMessage(Self.describe(error))
                }
            }
        }
    }

    private nonisolated static func fetch(_ workspace: Workspace, source: GitChangesSource, mode: GitChangesViewMode,
                                          file: GitFileDiffInfo, parent: String?, repoRoot: String?) throws -> String {
        switch (mode, source) {
        case (.file, .commit(let hash)):
            // A deleted file is only there before the commit.
            return try workspace.gitFileAtCommit(hash: file.status == "D" ? (parent ?? hash) : hash, path: file.path)
        case (.file, .compare(let from, let to)):
            return try workspace.gitFileAtCommit(hash: file.status == "D" ? from : to, path: file.path)
        case (.file, .workingTree):
            guard file.status != "D" else { return "File deleted in the working tree." }
            guard let repoRoot else { return "Repository root unknown." }
            let data = try Data(contentsOf: URL(fileURLWithPath: repoRoot).appendingPathComponent(file.path))
            if data.contains(0) { return "Binary file." }
            return String(decoding: data.prefix(maxFileBytes), as: UTF8.self)
        case (_, .commit(let hash)):
            return try workspace.gitCommitFileDiff(hash: hash, path: file.path, oldPath: file.oldPath)
        case (_, .compare(let from, let to)):
            return try workspace.gitCompareDiff(from: from, to: to, path: file.path, oldPath: file.oldPath)
        case (_, .workingTree):
            return try workspace.gitWorkingTreeDiff(path: file.path, oldPath: file.oldPath)
        }
    }

    private func show(_ text: String) {
        switch mode {
        case .unified:
            if text.isEmpty { showMessage("No textual changes (binary or mode change).") }
            else { textView.textStorage?.setAttributedString(GitDiffText.attributed(text)) }
        case .sideBySide:
            let rows = GitSideBySide.rows(from: text)
            if rows.isEmpty {
                showMessage("No textual changes (binary or mode change).")
            } else {
                let sides = GitSideBySide.attributed(rows)
                leftText.textStorage?.setAttributedString(sides.left)
                rightText.textStorage?.setAttributedString(sides.right)
            }
        case .file:
            let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            textView.textStorage?.setAttributedString(NSAttributedString(
                string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        for view in [textView, leftText, rightText] { view.scrollToBeginningOfDocument(nil) }
    }
}
