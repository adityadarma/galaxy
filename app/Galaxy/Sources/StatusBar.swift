import AppKit

@MainActor
final class StatusBarGitButton: NSButton {
    override var stringValue: String {
        get { title }
        set { title = newValue }
    }
}

/// Error and warning counts in one rounded pill; clicking opens the Problems panel.
@MainActor
final class StatusBarProblemsButton: NSButton {
    private let errorIcon = NSImageView()
    private let errorCount = NSTextField(labelWithString: "0")
    private let warningIcon = NSImageView()
    private let warningCount = NSTextField(labelWithString: "0")
    private(set) var errors = 0
    private(set) var warnings = 0
    private var isHovered = false
    private let row = NSStackView()
    /// Padding inside the hover card. The status bar subtracts it from the
    /// gaps on either side, so the icons sit as far apart as their neighbours.
    static let inset: CGFloat = 4
    /// Height of the hover card: room above and below the 14 pt icons, inside
    /// the 24 pt status bar.
    static let height: CGFloat = 18

    /// The size of the icons and counts; an empty button title adds nothing.
    override var intrinsicContentSize: NSSize { NSSize(width: row.fittingSize.width, height: Self.height) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        setAccessibilityIdentifier("status-problems")
        setAccessibilityLabel("Problems")

        for (icon, symbol) in [(errorIcon, "xmark.circle"), (warningIcon, "exclamationmark.triangle")] {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            icon.contentTintColor = .secondaryLabelColor
        }
        for label in [errorCount, warningCount] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
        }
        row.setViews([errorIcon, errorCount, warningIcon, warningCount], in: .leading)
        row.spacing = 3
        row.setCustomSpacing(8, after: errorCount)
        row.edgeInsets = NSEdgeInsets(top: 0, left: Self.inset, bottom: 0, right: Self.inset)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])
        show(errors: 0, warnings: 0)
        refreshBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The icons and counts are plain subviews; the button takes every click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBackground()
    }

    func show(errors: Int, warnings: Int) {
        self.errors = errors
        self.warnings = warnings
        errorCount.stringValue = "\(errors)"
        warningCount.stringValue = "\(warnings)"
        invalidateIntrinsicContentSize()
        let text = "\(errors) \(errors == 1 ? "error" : "errors"), \(warnings) \(warnings == 1 ? "warning" : "warnings")"
        toolTip = text
        setAccessibilityValue(text)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshBackground()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshBackground()
    }

    /// Plain like its neighbours; the rounded card shows only under the pointer.
    private func refreshBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.08).cgColor
                : NSColor.clear.cgColor
        }
    }
}

/// Bottom status bar: a message on the left, document facts (cursor,
/// indentation, line ending, encoding) on the right.
@MainActor
final class StatusBar: NSView {
    let message = NSTextField(labelWithString: "")
    let largeFileBadge = NSTextField(labelWithString: "Large file")
    let git = StatusBarGitButton(title: "", target: nil, action: nil)
    var onGitClick: (() -> Void)?
    /// Pulls, then pushes; shown beside the branch.
    let gitSync = NSButton()
    var onGitSyncClick: (() -> Void)?
    /// Error and warning counts of the workspace.
    let problems = StatusBarProblemsButton()
    var onProblemsClick: (() -> Void)?
    /// Opens the Git Graph tab of the bottom panel; shown beside the branch.
    let gitGraph = NSButton()
    var onGitGraphClick: (() -> Void)?
    let workspaceScan = StatusBar.label("workspace-scan")
    private var scanRoot: String?
    private var workspaceIndexText: String?
    private var clearWorkspaceStatus: DispatchWorkItem?
    let cursor = StatusBar.label("status-cursor")
    let language = StatusBar.label("status-language")
    var onLanguageClick: (() -> Void)?
    let indent = StatusBar.label("status-indent")
    var onIndentClick: (() -> Void)?
    let lineEnding = StatusBar.label("status-eol")
    let encoding = StatusBar.label("status-encoding")
    /// Opens the notification list; a dot marks unread notifications.
    let notifications = NSButton()
    var onNotificationsClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Status bar")
        setAccessibilityIdentifier("status-bar")

        message.font = Theme.statusFont
        message.textColor = .secondaryLabelColor
        message.lineBreakMode = .byTruncatingTail
        message.setAccessibilityIdentifier("core-status")
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)

        largeFileBadge.font = Theme.statusFont
        largeFileBadge.textColor = Theme.accent
        largeFileBadge.toolTip = "Over 20 MB: lines over 10,000 characters are shown cut off."
        largeFileBadge.setAccessibilityIdentifier("large-file-banner")
        largeFileBadge.isHidden = true

        git.isBordered = false
        git.bezelStyle = .inline
        git.font = Theme.statusFont
        git.contentTintColor = .secondaryLabelColor
        git.alignment = .left
        git.setAccessibilityIdentifier("status-git")
        git.target = self
        git.action = #selector(gitClicked(_:))

        gitSync.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Sync Changes")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        gitSync.imagePosition = .imageOnly
        gitSync.font = Theme.statusFont
        gitSync.imageHugsTitle = true
        gitSync.alignment = .left
        gitSync.isBordered = false
        gitSync.contentTintColor = .secondaryLabelColor
        gitSync.toolTip = "Sync Changes (pull, then push)"
        gitSync.setAccessibilityLabel("Sync Changes")
        gitSync.setAccessibilityIdentifier("status-git-sync")
        gitSync.target = self
        gitSync.action = #selector(gitSyncClicked(_:))
        gitSync.isHidden = true

        problems.target = self
        problems.action = #selector(problemsClicked(_:))

        gitGraph.image = NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted",
                                 accessibilityDescription: "Git Graph")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        gitGraph.title = "Git Graph"
        gitGraph.font = Theme.statusFont
        gitGraph.imagePosition = .imageLeading
        gitGraph.imageHugsTitle = true
        gitGraph.alignment = .left
        gitGraph.isBordered = false
        gitGraph.contentTintColor = .secondaryLabelColor
        gitGraph.toolTip = "Git Graph"
        gitGraph.setAccessibilityLabel("Git Graph")
        gitGraph.setAccessibilityIdentifier("status-git-graph")
        gitGraph.target = self
        gitGraph.action = #selector(gitGraphClicked(_:))
        gitGraph.isHidden = true

        workspaceScan.setAccessibilityLabel("Workspace scan status")
        workspaceScan.isHidden = true

        language.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(languageClicked(_:))))
        indent.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(indentClicked(_:))))

        let left = NSStackView(views: [git, gitSync, problems, gitGraph, workspaceScan, message, largeFileBadge])
        left.spacing = 8
        left.setCustomSpacing(4, after: git)
        left.setCustomSpacing(8 - StatusBarProblemsButton.inset, after: gitSync)
        left.setCustomSpacing(8 - StatusBarProblemsButton.inset, after: problems)
        notifications.isBordered = false
        notifications.imagePosition = .imageOnly
        notifications.contentTintColor = .secondaryLabelColor
        notifications.setAccessibilityIdentifier("status-notifications")
        notifications.target = self
        notifications.action = #selector(notificationsClicked(_:))
        showNotifications(unread: 0, isOpen: false)

        let right = NSStackView(views: [cursor, language, indent, lineEnding, encoding, notifications])
        right.spacing = 14
        // The spacer takes the slack, so the facts sit on the right edge.
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [left, spacer, right])
        row.distribution = .fill
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        right.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Theme.statusHeight),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Own background, so the bar never shows through to whatever is behind
    // it (a window snapshot, or a transparent title bar later on).
    override func draw(_ dirtyRect: NSRect) {
        Theme.chrome.setFill()
        // Views do not clip to bounds by default since macOS 14, so the
        // dirty rect can reach past the bar and over the editor.
        dirtyRect.intersection(bounds).fill()
    }

    /// Shows the facts of `doc`, or clears them without a document.
    func show(document doc: DocumentHandle?, path: String? = nil) {
        guard let doc else {
            for label in [cursor, language, indent, lineEnding, encoding] { label.stringValue = "" }
            largeFileBadge.isHidden = true
            return
        }
        let settings = doc.indentSettings()
        language.stringValue = doc.syntaxLanguage() ?? Self.language(for: path)
        indent.stringValue = settings.useTabs ? "Tab Size: \(settings.tabSize)" : "Spaces: \(settings.tabSize)"
        lineEnding.stringValue = switch doc.lineEnding() {
        case .lf: "LF"
        case .crLf: "CRLF"
        case .cr: "CR"
        }
        let name = switch doc.encoding() {
        case .utf8: "UTF-8"
        case .utf16Le: "UTF-16 LE"
        case .utf16Be: "UTF-16 BE"
        }
        encoding.stringValue = doc.hasBom() ? "\(name) with BOM" : name
        largeFileBadge.isHidden = !doc.isLarge()
        showCursor(of: doc)
    }

    /// `ahead` commits are waiting to be pushed and `behind` to be pulled, as
    /// of the last fetch. Both show beside the sync icon once either is set.
    func showGit(branch: String?, changedCount: Int, ahead: UInt32 = 0, behind: UInt32 = 0) {
        guard let branch else {
            git.title = ""
            git.stringValue = ""
            git.image = nil
            gitGraph.isHidden = true
            gitSync.isHidden = true
            showGitSyncCounts(ahead: 0, behind: 0)
            return
        }
        gitGraph.isHidden = false
        gitSync.isHidden = false
        showGitSyncCounts(ahead: ahead, behind: behind)
        git.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git branch")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        git.imagePosition = .imageLeading
        git.imageHugsTitle = true
        git.imageScaling = .scaleNone
        git.contentTintColor = .secondaryLabelColor
        let text = changedCount > 0 ? "\(branch)*" : branch
        git.title = text
        git.stringValue = text
        git.toolTip = branch
    }

    func resetWorkspaceScan(root: String) {
        clearWorkspaceStatus?.cancel()
        scanRoot = root
        workspaceIndexText = "Scanning workspace..."
        updateWorkspaceScan()
    }

    func workspaceIndexStarted(root: String, total: UInt64) {
        guard root == scanRoot else { return }
        workspaceIndexText = total == 0
            ? "Scanning workspace files..."
            : "Scanning workspace 0 of \(total) files"
        updateWorkspaceScan()
    }

    func workspaceIndexProgress(root: String, completed: UInt64, total: UInt64) {
        guard root == scanRoot else { return }
        workspaceIndexText = completed >= total && total > 0
            ? "Indexing workspace after scanning \(total) files..."
            : "Scanning workspace \(completed) of \(total) files"
        updateWorkspaceScan()
    }

    func workspaceIndexPhase(root: String, phase: String, completed: UInt64, total: UInt64) {
        guard root == scanRoot else { return }
        workspaceIndexText = total == 0
            ? "\(phase)..."
            : "\(phase) \(completed) of \(total) files"
        updateWorkspaceScan()
    }

    func workspaceIndexFinished(root: String, total: UInt64, changed: UInt64) {
        guard root == scanRoot else { return }
        _ = changed
        workspaceIndexText = nil
        updateWorkspaceScan()
    }

    func phpIndexFinished(root: String, files: UInt64) {
        guard root == scanRoot else { return }
        clearWorkspaceStatus?.cancel()
        let text = "PHP Composer indexed \(files.formatted(.number.grouping(.automatic))) files"
        workspaceIndexText = text
        updateWorkspaceScan()
        let clear = DispatchWorkItem { [weak self] in
            guard self?.workspaceIndexText == text else { return }
            self?.workspaceIndexText = nil
            self?.updateWorkspaceScan()
        }
        clearWorkspaceStatus = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: clear)
    }

    private func updateWorkspaceScan() {
        workspaceScan.stringValue = workspaceIndexText ?? ""
        workspaceScan.isHidden = workspaceScan.stringValue.isEmpty
    }

    @objc private func gitClicked(_ sender: Any?) { onGitClick?() }
    @objc private func gitGraphClicked(_ sender: Any?) { onGitGraphClick?() }
    @objc private func gitSyncClicked(_ sender: Any?) { onGitSyncClick?() }
    @objc private func problemsClicked(_ sender: Any?) { onProblemsClick?() }

    func showProblems(errors: Int, warnings: Int) {
        problems.show(errors: errors, warnings: warnings)
    }

    /// Disabled while a pull or push runs, so a second click cannot start another.
    func setGitBusy(_ busy: Bool) {
        gitSync.isEnabled = !busy
        gitSync.toolTip = busy ? "Syncing…" : gitSyncToolTip
    }

    private var gitSyncToolTip = "Sync Changes (pull, then push)"

    private func showGitSyncCounts(ahead: UInt32, behind: UInt32) {
        guard ahead > 0 || behind > 0 else {
            gitSync.title = ""
            gitSync.imagePosition = .imageOnly
            gitSyncToolTip = "Sync Changes (pull, then push)"
            gitSync.setAccessibilityValue(nil)
            if gitSync.isEnabled { gitSync.toolTip = gitSyncToolTip }
            return
        }
        gitSync.title = "\(behind)↓ \(ahead)↑"
        gitSync.imagePosition = .imageLeading
        gitSyncToolTip = "Sync Changes: \(behind) to pull, \(ahead) to push"
        gitSync.setAccessibilityValue("\(behind) to pull, \(ahead) to push")
        if gitSync.isEnabled { gitSync.toolTip = gitSyncToolTip }
    }
    @objc private func languageClicked(_ sender: Any?) { onLanguageClick?() }
    @objc private func indentClicked(_ sender: Any?) { onIndentClick?() }
    @objc private func notificationsClicked(_ sender: Any?) { onNotificationsClick?() }

    func showNotifications(unread: Int, isOpen: Bool) {
        let symbol = unread > 0 ? "bell.badge" : "bell"
        let text = unread == 0 ? "No new notifications"
            : unread == 1 ? "1 new notification" : "\(unread) new notifications"
        notifications.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Notifications")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        notifications.contentTintColor = isOpen ? .labelColor : .secondaryLabelColor
        notifications.toolTip = text
        notifications.setAccessibilityLabel("Notifications")
        notifications.setAccessibilityValue(text)
    }

    /// Brighter while the Git Graph tab is showing.
    func setGitGraphVisible(_ visible: Bool) {
        gitGraph.contentTintColor = visible ? .labelColor : .secondaryLabelColor
    }

    /// Lightweight path detection for the status bar. Syntax parsers replace
    /// this in M3, but the label is useful before highlighting exists.
    static func language(for path: String?) -> String {
        guard let path, !path.isEmpty else { return "Plain Text" }
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        let extensionMap = [
            "rs": "Rust", "swift": "Swift", "c": "C", "h": "C/C++ Header", "cc": "C++", "cpp": "C++", "cxx": "C++",
            "m": "Objective-C", "mm": "Objective-C++", "go": "Go", "py": "Python", "rb": "Ruby", "java": "Java",
            "kt": "Kotlin", "kts": "Kotlin", "cs": "C#", "php": "PHP", "sh": "Shell Script", "bash": "Shell Script",
            "zsh": "Shell Script", "fish": "Fish", "js": "JavaScript", "mjs": "JavaScript", "cjs": "JavaScript",
            "ts": "TypeScript", "mts": "TypeScript", "cts": "TypeScript", "tsx": "TypeScript React", "jsx": "JavaScript React", "html": "HTML", "htm": "HTML", "vue": "Vue", "svelte": "Svelte",
            "css": "CSS", "scss": "SCSS", "sass": "Sass", "less": "Less", "json": "JSON", "jsonc": "JSON with Comments",
            "toml": "TOML", "yaml": "YAML", "yml": "YAML", "xml": "XML", "md": "Markdown", "markdown": "Markdown",
            "txt": "Plain Text", "csv": "CSV", "sql": "SQL", "graphql": "GraphQL", "gql": "GraphQL", "lua": "Lua",
            "r": "R", "dart": "Dart", "ex": "Elixir", "exs": "Elixir", "erl": "Erlang", "hrl": "Erlang",
            "dockerfile": "Dockerfile", "makefile": "Makefile",
        ]
        if let language = extensionMap[(name as NSString).pathExtension] { return language }
        switch name {
        case "dockerfile": return "Dockerfile"
        case "makefile", "gnumakefile": return "Makefile"
        case "cargo.toml": return "TOML"
        case "package.json": return "JSON"
        case ".gitignore", ".gitattributes": return "Git Config"
        default: return "Plain Text"
        }
    }

    func showCursor(of doc: DocumentHandle) {
        let snap = doc.statusSnapshot()
        showCursor(primary: snap.primary, count: snap.selectionCount)
    }

    /// "Ln 3, Col 7", plus the cursor count when there are several.
    func showCursor(primary: CursorInfo, count: UInt64) {
        var text = "Ln \(primary.line + 1), Col \(primary.col + 1)"
        if count > 1 { text += " (\(count) cursors)" }
        cursor.stringValue = text
    }

    private static func label(_ id: String) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityIdentifier(id)
        return label
    }
}
