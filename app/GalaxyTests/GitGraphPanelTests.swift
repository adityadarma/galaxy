import XCTest
@testable import Galaxy

@MainActor
final class GitGraphPanelTests: XCTestCase {
    private func commit(_ hash: String, lane: UInt32 = 0, incoming: [UInt32] = [], outgoing: [UInt32] = [0],
                        passing: [UInt32] = []) -> GitCommitInfo {
        GitCommitInfo(hash: hash, author: "A", timestamp: 0, subject: hash, refs: [],
                      lane: lane, passing: passing, incoming: incoming, outgoing: outgoing)
    }

    func testUncommittedRowComesFirstOnTheNewestCommitsLane() {
        let rows = GitGraphRows.make(commits: [commit("a", lane: 2), commit("b")], uncommitted: 3)
        XCTAssertEqual(rows.count, 3)
        XCTAssertNil(rows[0].commit)
        XCTAssertEqual(rows[0].uncommittedCount, 3)
        XCTAssertEqual(rows[0].lane, 2)
        XCTAssertEqual(rows[0].outgoing, [2])
        XCTAssertEqual(rows[1].commit?.hash, "a")
    }

    func testNoUncommittedRowWhenTreeIsClean() {
        let rows = GitGraphRows.make(commits: [commit("a")], uncommitted: 0)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNotNil(rows[0].commit)
    }

    func testLaneCountCoversTheWidestRow() {
        let rows = GitGraphRows.make(
            commits: [commit("a", outgoing: [0, 1]), commit("b", passing: [3])], uncommitted: 0)
        XCTAssertEqual(GitGraphRows.laneCount(rows), 4)
        XCTAssertEqual(GitGraphRows.laneCount([]), 1)
    }

    func testTableColumnsMatchTheRows() {
        let panel = GitGraphPanel()
        let rows = GitGraphRows.make(commits: [GitCommitInfo(
            hash: "0123456789abcdef", author: "Aditya", timestamp: 0, subject: "feat: x", refs: [],
            lane: 0, passing: [], incoming: [], outgoing: [])], uncommitted: 1)
        panel.apply(rows)
        XCTAssertEqual(panel.rows.count, 2)
        XCTAssertEqual(GitGraphPanel.text(for: "Commit", item: rows[1]), "01234567")
        XCTAssertEqual(GitGraphPanel.text(for: "Author", item: rows[1]), "Aditya")
        XCTAssertEqual(GitGraphPanel.text(for: "Author", item: rows[0]), "*")
    }

    func testToggleOpensTheGitGraphAsAnEditorTabAndClosesIt() {
        let c = MainWindowController(bridge: CoreBridge())
        c.showWindow(nil)
        defer { c.window?.orderOut(nil) }
        let before = c.tabs.count
        c.toggleGitGraph(nil)
        XCTAssertEqual(c.tabs.count, before + 1)
        XCTAssertTrue(c.isGitGraphTabShown)
        XCTAssertEqual(c.activeTab?.title, "Git Graph")
        XCTAssertFalse(c.isBottomPanelVisible, "not in the bottom panel")
        XCTAssertEqual(c.statusLabel.stringValue, "", "the status bar button already names the tab")
        XCTAssertEqual(c.statusBar.gitGraph.contentTintColor, .labelColor)
        c.toggleGitGraph(nil)
        XCTAssertEqual(c.tabs.count, before)
        XCTAssertFalse(c.isGitGraphTabShown)
        XCTAssertEqual(c.statusBar.gitGraph.contentTintColor, .secondaryLabelColor)
    }

    func testToggleSwitchesBackToTheOpenGraphTabInsteadOfOpeningASecond() {
        let c = MainWindowController(bridge: CoreBridge())
        c.showWindow(nil)
        defer { c.window?.orderOut(nil) }
        c.toggleGitGraph(nil)
        let graphIndex = c.activeIndex
        c.newDocument(nil)
        XCTAssertFalse(c.isGitGraphTabShown)
        let count = c.tabs.count
        c.toggleGitGraph(nil)
        XCTAssertTrue(c.isGitGraphTabShown)
        XCTAssertEqual(c.activeIndex, graphIndex)
        XCTAssertEqual(c.tabs.count, count, "one graph tab at a time")
    }

    func testPanelIsOpaqueSoTheBreadcrumbBehindItDoesNotShowThrough() {
        // The table header is translucent; without its own background the
        // path bar under the tab ("Git Graph") showed blurred through it.
        XCTAssertTrue(GitGraphPanel().isOpaque)
    }

    func testBottomPanelHasNoGitGraphTab() {
        XCTAssertEqual(BottomPanelHeader.Tab.allCases.map(\.title),
                       ["PROBLEMS", "OUTPUT", "DEBUG CONSOLE", "TEST RESULTS", "TERMINAL"])
    }

    func testBranchPickerIsCenteredInTheWholeWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("branch-picker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = MainWindowController(bridge: CoreBridge())
        controller.window?.setContentSize(NSSize(width: 1_200, height: 800))
        controller.showWindow(nil)
        defer { controller.window?.orderOut(nil) }
        try controller.openWorkspace(at: root)

        controller.showGitBranchPicker()
        controller.window?.contentView?.layoutSubtreeIfNeeded()

        let content = try XCTUnwrap(controller.window?.contentView)
        let picker = try XCTUnwrap(controller.loadedGitPicker)
        XCTAssertEqual(picker.frame.midX, content.bounds.midX, accuracy: 1)
        XCTAssertNotEqual(picker.frame.midX, controller.detailView.frame.midX, accuracy: 1)
        XCTAssertGreaterThan(picker.frame.height, 150, "the picker includes all branch actions")
        XCTAssertLessThan(picker.frame.height, 300, "the picker hugs its short result list")

        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 300),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: controller.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        NSApp.sendEvent(click)
        XCTAssertTrue(picker.isHidden, "clicking outside dismisses the branch picker")
    }

    func testContextMenuOffersCommitActionsAndBranchCheckout() {
        let panel = GitGraphPanel()
        let tagged = GitCommitInfo(
            hash: "0123456789abcdef", author: "A", timestamp: 0, subject: "s",
            refs: [GitRefInfo(name: "feature", kind: .branch), GitRefInfo(name: "origin/x", kind: .remote)],
            lane: 0, passing: [], incoming: [], outgoing: [])
        panel.apply(GitGraphRows.make(commits: [tagged], uncommitted: 1))
        XCTAssertTrue(panel.contextItems(forRow: 0).isEmpty, "uncommitted row is not a commit")
        let titles = panel.contextItems(forRow: 1).map(\.title)
        XCTAssertEqual(titles.filter { !$0.isEmpty }, [
            "View Changes", "Add Tag…", "Create Branch…",
            "Checkout Branch \"feature\"", "Checkout Commit (Detached)",
            "Cherry Pick…", "Create Fixup Commit", "Create Squash Commit", "Revert…", "Drop…",
            "Merge into current branch…", "Rebase current branch on this Commit…",
            "Reset current branch to this Commit…",
            "Copy Commit Hash to Clipboard", "Copy Commit Subject to Clipboard",
            "Select for Compare", "Pin Commit",
        ])
        XCTAssertTrue(panel.contextItems(forRow: 9).isEmpty)
    }

    func testCopyHashPutsTheFullHashOnThePasteboard() throws {
        let panel = GitGraphPanel()
        panel.apply(GitGraphRows.make(commits: [commit("0123456789abcdef")], uncommitted: 0))
        let copy = try XCTUnwrap(panel.contextItems(forRow: 0).first { $0.title == "Copy Commit Hash to Clipboard" })
        _ = copy.target?.perform(copy.action, with: copy)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "0123456789abcdef")
    }

    func testTagMenuOffersDeleteAndOnlyPushesTagsMissingFromOrigin() {
        let tagged = GitCommitInfo(
            hash: "0123456789abcdef", author: "A", timestamp: 0, subject: "s",
            refs: [GitRefInfo(name: "v1", kind: .tag), GitRefInfo(name: "v2", kind: .tag)],
            lane: 0, passing: [], incoming: [], outgoing: [])
        let panel = GitGraphPanel()
        // Origin unknown: only the local delete, nothing guessed.
        panel.apply(GitGraphRows.make(commits: [tagged], uncommitted: 0))
        let unknown = panel.contextItems(forRow: 0).map(\.title)
        XCTAssertTrue(unknown.contains("Delete Tag \"v1\" (Local)"))
        XCTAssertFalse(unknown.contains { $0.contains("origin") })

        // The rows carry origin's tags, which the description pills use.
        let rows = GitGraphRows.make(commits: [tagged], uncommitted: 0, originTags: ["v1"])
        XCTAssertEqual(rows[0].originTags, ["v1"])
    }

    func testDeletingATagAsksFirstAndCancelDoesNothing() throws {
        let tagged = GitCommitInfo(
            hash: "0123456789abcdef", author: "A", timestamp: 0, subject: "s",
            refs: [GitRefInfo(name: "v1", kind: .tag)],
            lane: 0, passing: [], incoming: [], outgoing: [])
        let panel = GitGraphPanel()
        var asked: [String] = []
        panel.confirm = { title, _, _ in asked.append(title); return false }
        var messages: [String] = []
        panel.onMessage = { messages.append($0) }
        panel.apply(GitGraphRows.make(commits: [tagged], uncommitted: 0))
        let delete = try XCTUnwrap(panel.contextItems(forRow: 0).first { $0.title.hasPrefix("Delete Tag") })
        _ = delete.target?.perform(delete.action, with: delete)
        XCTAssertEqual(asked, ["Delete tag \"v1\"?"])
        XCTAssertTrue(messages.isEmpty, "declined: nothing ran")
    }

    // MARK: Menu rules

    private func titles(_ panel: GitGraphPanel, row: Int) -> [String] {
        panel.contextItems(forRow: row).map(\.title).filter { !$0.isEmpty }
    }

    func testPinTogglesAndShowsOnTheRow() throws {
        let panel = GitGraphPanel()
        let rows = GitGraphRows.make(commits: [commit("aaaaaaaa1111")], uncommitted: 0, pinned: ["aaaaaaaa1111"])
        XCTAssertTrue(rows[0].pinned)
        XCTAssertFalse(GitGraphRows.make(commits: [commit("aaaaaaaa1111")], uncommitted: 0)[0].pinned)

        panel.apply(GitGraphRows.make(commits: [commit("aaaaaaaa1111")], uncommitted: 0))
        let pin = try XCTUnwrap(panel.contextItems(forRow: 0).first { $0.title == "Pin Commit" })
        _ = pin.target?.perform(pin.action, with: pin)
        XCTAssertEqual(panel.pinned, ["aaaaaaaa1111"])
        panel.togglePin("aaaaaaaa1111")
        XCTAssertTrue(panel.pinned.isEmpty)
    }

    func testSelectForCompareThenOffersCompareOnAnotherCommit() throws {
        let panel = GitGraphPanel()
        var messages: [String] = []
        panel.onMessage = { messages.append($0) }
        panel.apply(GitGraphRows.make(commits: [commit("aaaaaaaa1111"), commit("bbbbbbbb2222")], uncommitted: 0))
        XCTAssertFalse(titles(panel, row: 1).contains { $0.hasPrefix("Compare with") })

        let select = try XCTUnwrap(panel.contextItems(forRow: 0).first { $0.title == "Select for Compare" })
        _ = select.target?.perform(select.action, with: select)
        XCTAssertEqual(panel.compareBase, "aaaaaaaa1111")
        XCTAssertEqual(messages.count, 1)

        XCTAssertTrue(titles(panel, row: 1).contains("Compare with Selected (aaaaaaaa)"))
        XCTAssertTrue(titles(panel, row: 0).contains("Unselect for Compare"))
        XCTAssertFalse(titles(panel, row: 0).contains { $0.hasPrefix("Compare with") }, "not against itself")
    }

    func testDiffTextColorsAddedRemovedAndHunkLines() {
        let text = GitDiffText.attributed("@@ -1 +1 @@\n-old\n+new\n same\n")
        let line = { (offset: Int, key: NSAttributedString.Key) in text.attribute(key, at: offset, effectiveRange: nil) }
        XCTAssertNotNil(line(12, .backgroundColor), "removed line")
        XCTAssertNotNil(line(17, .backgroundColor), "added line")
        XCTAssertNil(line(22, .backgroundColor), "context line")
        XCTAssertEqual(GitDiffText.color(forStatus: "A"), .systemGreen)
        XCTAssertEqual(GitDiffText.color(forStatus: "D"), .systemRed)
    }

    // MARK: Real repository

    private func git(_ dir: URL, _ args: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", dir.path] + args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(args.joined(separator: " "))")
    }

    private func makeRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("git-graph-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try git(dir, "init", "-b", "main")
        try git(dir, "config", "user.name", "T")
        try git(dir, "config", "user.email", "t@example.com")
        return dir
    }

    private func commitFile(_ dir: URL, _ name: String, _ text: String, _ message: String) throws {
        try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try git(dir, "add", "-A")
        try git(dir, "commit", "-m", message)
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }

    private func panel(for dir: URL) throws -> GitGraphPanel {
        let panel = GitGraphPanel()
        panel.workspace = try CoreBridge().core.openWorkspace(path: dir.path)
        panel.refresh()
        XCTAssertTrue(waitUntil { !panel.rows.isEmpty })
        return panel
    }

    private func run(_ panel: GitGraphPanel, row: Int, _ title: String,
                      file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let item = try XCTUnwrap(panel.contextItems(forRow: row).first { $0.title == title },
                                 "missing \(title)", file: file, line: line)
        var message: String?
        panel.onMessage = { message = $0 }
        _ = item.target?.perform(item.action, with: item)
        XCTAssertTrue(waitUntil { message != nil }, file: file, line: line)
        return message ?? ""
    }

    func testTagMenuTracksPushDeleteAndLocalDeletion() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = FileManager.default.temporaryDirectory.appendingPathComponent("git-graph-origin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: remote) }
        try git(dir, "init", "--bare", remote.path)
        try git(dir, "remote", "add", "origin", remote.path)
        try commitFile(dir, "a.txt", "a\n", "base")
        try git(dir, "tag", "v1")

        let panel = try panel(for: dir)
        panel.confirm = { _, _, _ in true }
        panel.refresh(includeOrigin: true)
        XCTAssertTrue(waitUntil { panel.originTags == [] })
        XCTAssertTrue(titles(panel, row: 0).contains("Push Tag \"v1\" to origin"))
        XCTAssertFalse(titles(panel, row: 0).contains("Delete Tag \"v1\" on origin"))

        XCTAssertEqual(try run(panel, row: 0, "Push Tag \"v1\" to origin"), "Pushed tag v1 to origin")
        XCTAssertTrue(waitUntil { panel.originTags == ["v1"] })
        XCTAssertTrue(titles(panel, row: 0).contains("Delete Tag \"v1\" on origin"))
        XCTAssertFalse(titles(panel, row: 0).contains("Push Tag \"v1\" to origin"))

        XCTAssertEqual(try run(panel, row: 0, "Delete Tag \"v1\" on origin"), "Deleted tag v1 on origin")
        XCTAssertTrue(waitUntil { panel.originTags == [] })
        XCTAssertFalse(titles(panel, row: 0).contains("Delete Tag \"v1\" on origin"))
        XCTAssertTrue(titles(panel, row: 0).contains("Push Tag \"v1\" to origin"))

        XCTAssertEqual(try run(panel, row: 0, "Delete Tag \"v1\" (Local)"), "Deleted local tag v1")
        XCTAssertTrue(waitUntil { panel.rows.first?.commit?.refs.contains { $0.kind == .tag } == false })
        XCTAssertFalse(titles(panel, row: 0).contains { $0.contains("Tag \"v1\"") })
    }

    func testContextMenuDisablesActionsThatDoNotApplyToHead() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "base")
        let panel = try panel(for: dir)
        let menu = panel.contextItems(forRow: 0)
        XCTAssertFalse(menu.contains { $0.title == "Checkout Branch \"main\"" }, "HEAD is not a separate local branch ref")
        XCTAssertEqual(menu.first { $0.title == "Cherry Pick…" }?.isEnabled, false)
        XCTAssertEqual(menu.first { $0.title == "Checkout Commit (Detached)" }?.isEnabled, true)
    }

    func testHistoryBeyondOnePageIsLoadedWhenScrolledToTheEnd() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 1...7 { try commitFile(dir, "f.txt", "\(i)\n", "commit \(i)") }
        let panel = GitGraphPanel()
        panel.pageSize = 3
        panel.workspace = try CoreBridge().core.openWorkspace(path: dir.path)
        panel.refresh()
        XCTAssertTrue(waitUntil { !panel.rows.isEmpty })
        // Nothing lays the panel out here, so every page counts as "near the
        // end" and loading continues until the history runs out.
        XCTAssertTrue(waitUntil { panel.rows.count == 7 }, "all 7 commits, not just the first page of 3")
        XCTAssertTrue(waitUntil { !panel.hasMore })
        XCTAssertEqual(panel.rows.last?.commit?.subject, "commit 1", "the oldest commit is reached")
    }

    func testMenuActionsRunAgainstARealRepository() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "a\n", "first")
        try git(dir, "switch", "-c", "feature")
        try commitFile(dir, "f.txt", "f\n", "on feature")
        try git(dir, "switch", "main")
        try commitFile(dir, "m.txt", "m\n", "on main")

        let panel = try panel(for: dir)
        panel.confirm = { _, _, _ in true }
        let rows = panel.rows.compactMap(\.commit)
        let featureRow = try XCTUnwrap(panel.rows.firstIndex { $0.commit?.subject == "on feature" })
        let headRow = try XCTUnwrap(panel.rows.firstIndex { $0.commit?.subject == "on main" })
        XCTAssertEqual(rows.count, 3)

        // HEAD offers Reset Last Commit; others do not. Merge/Rebase only off HEAD.
        XCTAssertTrue(titles(panel, row: headRow).contains("Reset Last Commit (Soft)…"))
        XCTAssertFalse(titles(panel, row: headRow).contains("Merge into current branch…"))
        XCTAssertFalse(titles(panel, row: featureRow).contains("Reset Last Commit (Soft)…"))
        XCTAssertTrue(titles(panel, row: featureRow).contains("Merge into current branch…"))

        XCTAssertEqual(try run(panel, row: featureRow, "Cherry Pick…").prefix(6), "Cherry")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("f.txt").path))
    }

    func testDeclinedConfirmationRunsNothing() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "a\n", "first")
        try commitFile(dir, "b.txt", "b\n", "second")
        let panel = try panel(for: dir)
        var asked: [String] = []
        panel.confirm = { title, _, _ in asked.append(title); return false }
        var messages: [String] = []
        panel.onMessage = { messages.append($0) }
        for title in ["Revert…", "Drop…", "Reset Last Commit (Soft)…"] {
            let item = try XCTUnwrap(panel.contextItems(forRow: 0).first { $0.title == title })
            _ = item.target?.perform(item.action, with: item)
        }
        XCTAssertEqual(asked.count, 3)
        XCTAssertTrue(messages.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("b.txt").path))
    }

    func testConflictingCherryPickReportsAbortAndKeepsTheTree() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "base\n", "base")
        try git(dir, "switch", "-c", "feature")
        try commitFile(dir, "a.txt", "theirs\n", "theirs")
        try git(dir, "switch", "main")
        try commitFile(dir, "a.txt", "ours\n", "ours")

        let panel = try panel(for: dir)
        panel.confirm = { _, _, _ in true }
        let row = try XCTUnwrap(panel.rows.firstIndex { $0.commit?.subject == "theirs" })
        let message = try run(panel, row: row, "Cherry Pick…")
        XCTAssertTrue(message.contains("aborted"), message)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "ours\n")
    }

    func testHardResetNeedsASecondConfirmationAndCancelKeepsChanges() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "one")
        try commitFile(dir, "a.txt", "two\n", "two")
        try "dirty\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let panel = try panel(for: dir)
        XCTAssertTrue(waitUntil { panel.rows.first?.commit == nil })
        let target = try XCTUnwrap(panel.rows.firstIndex { $0.commit?.subject == "one" })
        panel.chooseResetMode = { _ in .hard }
        var asked: [(String, String)] = []
        panel.confirm = { title, detail, _ in asked.append((title, detail)); return false }
        let item = try XCTUnwrap(panel.contextItems(forRow: target).first { $0.title.hasPrefix("Reset current branch") })
        _ = item.target?.perform(item.action, with: item)
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked[0].1.contains("1 uncommitted change"), asked[0].1)
        XCTAssertTrue(asked[0].1.contains("cannot be undone"))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "dirty\n")
    }

    func testCompareSourceListsTheFilesThatDifferBetweenTwoCommits() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "one")
        try commitFile(dir, "a.txt", "two\n", "two")
        let ws = try CoreBridge().core.openWorkspace(path: dir.path)
        let log = try ws.gitLogGraph(limit: 10)
        let view = GitChangesView(workspace: ws, source: .compare(from: log[1].hash, to: log[0].hash))
        XCTAssertTrue(waitUntil { !view.files.isEmpty })
        XCTAssertEqual(view.files.map(\.path), ["a.txt"])
        XCTAssertEqual(view.files.first?.status, "M")
        XCTAssertTrue(waitUntil { view.shownText.contains("+two") }, view.shownText)
        XCTAssertTrue(view.source.title.hasPrefix("Compare "))
    }

    func testChangesWindowShowsACommitsFilesAndMessage() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        try commitFile(dir, "b.txt", "bee\n", "second commit")
        let ws = try CoreBridge().core.openWorkspace(path: dir.path)
        let log = try ws.gitLogGraph(limit: 10)
        let view = GitChangesView(workspace: ws, source: .commit(log[0].hash))
        XCTAssertTrue(waitUntil { !view.files.isEmpty })
        XCTAssertEqual(view.files.map(\.path), ["b.txt"])
        XCTAssertEqual(view.files.first?.status, "A")
        XCTAssertEqual(view.detail?.message, "second commit")
        XCTAssertEqual(view.detail?.author, "T")
    }

    func testChangesWindowShowsWorkingTreeIncludingUntrackedFiles() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        try "two\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: dir.appendingPathComponent("n.txt"), atomically: true, encoding: .utf8)
        let ws = try CoreBridge().core.openWorkspace(path: dir.path)
        let view = GitChangesView(workspace: ws, source: .workingTree)
        XCTAssertTrue(waitUntil { !view.files.isEmpty })
        XCTAssertEqual(view.files.map { "\($0.status) \($0.path)" }, ["M a.txt", "U n.txt"])
        XCTAssertNil(view.detail)
    }

    func testSideBySidePairsRemovedAndAddedLinesAndNumbersThem() {
        let diff = """
        diff --git a/a.txt b/a.txt
        index 111..222 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -3,4 +3,5 @@
         keep
        -old one
        -old two
        +new one
        +new two
        +new three
         tail
        """
        let rows = GitSideBySide.rows(from: diff)
        let start = GitSideBySide.hunkStart("@@ -3,4 +3,5 @@")
        XCTAssertEqual(start.0, 3)
        XCTAssertEqual(start.1, 3)
        XCTAssertEqual(rows.count, 6, "header, keep, three pairs, tail")
        XCTAssertEqual(rows[0].left.kind, .header)
        XCTAssertEqual(rows[1].left, GitSideBySideLine(number: 3, text: "keep", kind: .context))
        XCTAssertEqual(rows[2].left, GitSideBySideLine(number: 4, text: "old one", kind: .removed))
        XCTAssertEqual(rows[2].right, GitSideBySideLine(number: 4, text: "new one", kind: .added))
        XCTAssertEqual(rows[4].left, .blank, "more added than removed leaves the old side empty")
        XCTAssertEqual(rows[4].right.number, 6)
        XCTAssertEqual(rows[5].left.number, 6)
        XCTAssertEqual(rows[5].right.number, 7)
        let sides = GitSideBySide.attributed(rows)
        XCTAssertEqual(sides.left.string.split(separator: "\n", omittingEmptySubsequences: false).count,
                       sides.right.string.split(separator: "\n", omittingEmptySubsequences: false).count)
    }

    func testSideBySideKeepsRenameHeaderAndIgnoresNoNewlineMarker() {
        let rows = GitSideBySide.rows(from: "diff --git a/x b/y\nsimilarity index 90%\nrename from x\nrename to y\n@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n")
        XCTAssertEqual(rows.filter { $0.left.kind == .header }.count, 4)
        XCTAssertEqual(rows.last?.left.text, "a")
        XCTAssertEqual(rows.last?.right.text, "b")
        XCTAssertTrue(GitSideBySide.rows(from: "").isEmpty)
    }

    func testWorkspaceRelativePathIsNilOutsideTheWorkspace() {
        XCTAssertEqual(GitChangesView.workspaceRelativePath(of: "/r/sub/a.txt", root: "/r/sub"), "a.txt")
        XCTAssertEqual(GitChangesView.workspaceRelativePath(of: "/r/sub/d/a.txt", root: "/r/sub/"), "d/a.txt")
        XCTAssertNil(GitChangesView.workspaceRelativePath(of: "/r/top.txt", root: "/r/sub"))
        XCTAssertNil(GitChangesView.workspaceRelativePath(of: "/r/subway/a.txt", root: "/r/sub"))
    }

    func testChangesWindowModesAndFileMenu() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        try commitFile(dir, "a.txt", "two\n", "second")
        let ws = try CoreBridge().core.openWorkspace(path: dir.path)
        let log = try ws.gitLogGraph(limit: 10)
        let view = GitChangesView(workspace: ws, source: .commit(log[0].hash))
        XCTAssertTrue(waitUntil { !view.files.isEmpty })
        XCTAssertTrue(waitUntil { view.shownText.contains("+two") }, view.shownText)

        view.setMode(.sideBySide)
        XCTAssertTrue(waitUntil { view.sideTexts.right.contains("two") }, "\(view.sideTexts)")
        XCTAssertTrue(view.sideTexts.left.contains("one"))

        view.setMode(.file)
        XCTAssertTrue(waitUntil { view.shownText == "two\n" }, view.shownText)

        var opened: [String] = []
        view.onOpenFile = { opened.append($0) }
        let items = view.contextItems(forRow: 0)
        XCTAssertEqual(items.map(\.title).filter { !$0.isEmpty }, ["Open File", "Reveal in Finder", "Copy Path"])
        XCTAssertTrue(waitUntil { view.contextItems(forRow: 0).first?.isEnabled == true })
        let open = try XCTUnwrap(view.contextItems(forRow: 0).first)
        _ = open.target?.perform(open.action, with: open)
        XCTAssertEqual(opened, ["a.txt"])
        XCTAssertTrue(view.contextItems(forRow: 5).isEmpty)
    }

    func testWordDiffMarksOnlyTheWordsThatChanged() {
        let changed = GitWordDiff.changedRanges(old: "let total = price * 2", new: "let total = cost * 2")
        let old = "let total = price * 2" as NSString
        let new = "let total = cost * 2" as NSString
        XCTAssertEqual(changed.old.map { old.substring(with: $0) }, ["price"])
        XCTAssertEqual(changed.new.map { new.substring(with: $0) }, ["cost"])
        XCTAssertTrue(GitWordDiff.changedRanges(old: "same", new: "same").old.isEmpty)
    }

    func testWordDiffSkipsLinesThatShareNoWordAndHandlesInsertions() {
        let unrelated = GitWordDiff.changedRanges(old: "alpha beta", new: "gamma delta")
        XCTAssertTrue(unrelated.old.isEmpty && unrelated.new.isEmpty, "a fully rewritten line is not marked word by word")
        let added = GitWordDiff.changedRanges(old: "call(a)", new: "call(a, b)")
        let new = "call(a, b)" as NSString
        XCTAssertTrue(added.old.isEmpty)
        XCTAssertEqual(added.new.map { new.substring(with: $0) }.joined(), ", b")
        let tooLong = String(repeating: "x ", count: 500)
        XCTAssertTrue(GitWordDiff.changedRanges(old: tooLong, new: tooLong + "y").new.isEmpty, "long lines are skipped")
    }

    func testWordDiffUsesUTF16RangesForNonLatinText() {
        let old = "kopi 😀 panas" as NSString
        let new = "kopi 😀 dingin" as NSString
        let changed = GitWordDiff.changedRanges(old: old as String, new: new as String)
        XCTAssertEqual(changed.old.map { old.substring(with: $0) }, ["panas"])
        XCTAssertEqual(changed.new.map { new.substring(with: $0) }, ["dingin"])
    }

    func testUnifiedDiffHighlightsChangedWordsButNotContextOrHeaders() {
        let diff = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,2 +1,2 @@\n-let x = price\n+let x = cost\n same\n"
        let text = GitDiffText.attributed(diff)
        let string = text.string as NSString
        let oldWord = string.range(of: "price")
        let newWord = string.range(of: "cost")
        XCTAssertEqual(text.attribute(.backgroundColor, at: oldWord.location, effectiveRange: nil) as? NSColor,
                       Theme.diffRemovedWord)
        XCTAssertEqual(text.attribute(.backgroundColor, at: newWord.location, effectiveRange: nil) as? NSColor,
                       Theme.diffAddedWord)
        let shared = string.range(of: "let x =", options: [], range: NSRange(location: oldWord.location - 8, length: 8))
        XCTAssertEqual(text.attribute(.backgroundColor, at: shared.location, effectiveRange: nil) as? NSColor,
                       Theme.diffRemoved, "unchanged words keep the plain line color")
        let header = string.range(of: "--- a/a")
        XCTAssertNil(text.attribute(.backgroundColor, at: header.location, effectiveRange: nil), "a --- header is not a removed line")
    }

    func testSideBySideMarksChangedWordsOnBothSides() {
        let rows = GitSideBySide.rows(from: "@@ -1 +1 @@\n-let x = price\n+let x = cost\n")
        let sides = GitSideBySide.attributed(rows)
        let left = sides.left.string as NSString
        let right = sides.right.string as NSString
        XCTAssertEqual(sides.left.attribute(.backgroundColor, at: left.range(of: "price").location, effectiveRange: nil) as? NSColor,
                       Theme.diffRemovedWord)
        XCTAssertEqual(sides.right.attribute(.backgroundColor, at: right.range(of: "cost").location, effectiveRange: nil) as? NSColor,
                       Theme.diffAddedWord)
    }

    // MARK: Changes as an editor tab

    private func makeController(opening dir: URL) throws -> MainWindowController {
        let c = MainWindowController(bridge: CoreBridge())
        c.showWindow(nil)
        c.askSaveChoice = { _ in .discard }
        try c.openWorkspace(at: dir)
        return c
    }

    func testChangesOpenAsAnEditorTabAndTheSameChangesReuseIt() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        try commitFile(dir, "a.txt", "two\n", "second")
        let c = try makeController(opening: dir)
        defer { c.window?.orderOut(nil) }
        let log = try XCTUnwrap(c.workspace).gitLogGraph(limit: 5)
        let before = c.tabs.count

        c.openGitChanges(.commit(log[0].hash))
        XCTAssertEqual(c.tabs.count, before + 1)
        XCTAssertEqual(c.activeTab?.changesSource, .commit(log[0].hash))
        XCTAssertFalse(c.activeTab?.isDocument ?? true)
        let view = try XCTUnwrap(c.shownChangesView)
        XCTAssertTrue(view.isDescendant(of: c.groupChrome), "shown in the editor area, not a separate window")
        XCTAssertTrue(waitUntil { view.shownText.contains("+two") }, view.shownText)

        c.openGitChanges(.commit(log[1].hash))
        XCTAssertEqual(c.tabs.count, before + 2, "another commit gets its own tab")
        XCTAssertFalse(view.isDescendant(of: c.groupChrome), "only the active tab's view is shown")

        c.openGitChanges(.commit(log[0].hash))
        XCTAssertEqual(c.tabs.count, before + 2, "the same commit shows its tab again")
        XCTAssertTrue(c.shownChangesView === view)
        XCTAssertEqual(view.mode, .unified)
    }

    func testClosingAChangesTabRemovesItsViewAndNeverPromptsToSave() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        let c = try makeController(opening: dir)
        defer { c.window?.orderOut(nil) }
        let log = try XCTUnwrap(c.workspace).gitLogGraph(limit: 5)
        var asked = false
        c.askSaveChoice = { _ in asked = true; return .cancel }
        c.openGitChanges(.commit(log[0].hash))
        let index = try XCTUnwrap(c.activeIndex)
        XCTAssertTrue(c.closeTab(at: index))
        XCTAssertFalse(asked)
        XCTAssertNil(c.shownChangesView)
        XCTAssertFalse(c.tabs.contains { $0.changesSource != nil })
    }

    func testGraphDoubleClickAndCompareOpenTabs() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "one\n", "first")
        try commitFile(dir, "a.txt", "two\n", "second")
        let c = try makeController(opening: dir)
        defer { c.window?.orderOut(nil) }
        let log = try XCTUnwrap(c.workspace).gitLogGraph(limit: 5)
        c.gitGraphPanel.workspace = c.workspace
        c.gitGraphPanel.openCompare(from: log[1].hash, to: log[0].hash)
        XCTAssertEqual(c.activeTab?.changesSource, .compare(from: log[1].hash, to: log[0].hash))
        c.gitGraphPanel.openChanges(.workingTree)
        XCTAssertEqual(c.activeTab?.changesSource, .workingTree)
        XCTAssertEqual(c.activeTab?.title, "Uncommitted Changes")
    }

    func testChangesHeaderNamesAuthorDateAndFileCount() {
        let detail = GitCommitDetailInfo(hash: "0123456789abcdef", parents: ["aaaaaaaa11112222"],
                                         author: "Ann", email: "ann@example.com", timestamp: 0,
                                         message: "subject\n\nbody")
        let text = GitChangesView.headerText(detail: detail, fileCount: 2)
        XCTAssertTrue(text.hasPrefix("subject\n\nbody"), text)
        XCTAssertTrue(text.contains("Ann <ann@example.com>"))
        XCTAssertTrue(text.contains("Parent: aaaaaaaa"))
        XCTAssertTrue(text.hasSuffix("2 changed files"))
        XCTAssertEqual(GitChangesView.headerText(detail: nil, fileCount: 0), "No changes")
    }

    // MARK: Toolbar filters

    private func subjects(_ panel: GitGraphPanel) -> [String] { panel.rows.compactMap { $0.commit?.subject } }

    func testAuthorFilterKeepsOnlyThatAuthorsCommits() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "1", "by T")
        try git(dir, "config", "user.name", "Zed")
        try commitFile(dir, "b.txt", "2", "by Zed")
        let panel = try panel(for: dir)
        XCTAssertEqual(subjects(panel).count, 2)

        panel.setAuthorFilter("Zed")
        XCTAssertTrue(waitUntil { self.subjects(panel) == ["by Zed"] }, "\(subjects(panel))")
        XCTAssertEqual(panel.authorFilter, "Zed")

        panel.setAuthorFilter(nil)
        XCTAssertTrue(waitUntil { self.subjects(panel).count == 2 })
    }

    func testBranchFilterStartsFromThatBranch() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "1", "base")
        try git(dir, "switch", "-c", "feature/x")
        try commitFile(dir, "b.txt", "2", "on feature")
        try git(dir, "switch", "main")
        let panel = try panel(for: dir)
        XCTAssertEqual(subjects(panel).count, 2)

        panel.setBranchFilter("main")
        XCTAssertTrue(waitUntil { self.subjects(panel) == ["base"] }, "\(subjects(panel))")

        panel.setBranchFilter("feature/x")
        XCTAssertTrue(waitUntil { self.subjects(panel) == ["on feature", "base"] }, "\(subjects(panel))")
    }

    func testRemoteCheckboxHidesRemoteBranches() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "1", "base")
        try git(dir, "update-ref", "refs/remotes/origin/main", "main")
        let panel = try panel(for: dir)
        let hasRemote = { panel.rows.contains { $0.commit?.refs.contains { $0.kind == .remote } == true } }
        XCTAssertTrue(waitUntil { hasRemote() })

        panel.setShowRemotes(false)
        XCTAssertTrue(waitUntil { !hasRemote() })
        XCTAssertFalse(panel.showRemotes)

        panel.setShowRemotes(true)
        XCTAssertTrue(waitUntil { hasRemote() })
    }

    func testWorkingTreeRowHiddenWhenFilteringByAuthor() throws {
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try commitFile(dir, "a.txt", "1", "one")
        try "dirty".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let panel = try panel(for: dir)
        XCTAssertTrue(waitUntil { panel.rows.first?.commit == nil })

        panel.setAuthorFilter("T")
        XCTAssertTrue(waitUntil { panel.rows.first?.commit != nil })
    }

    // MARK: Find and HEAD

    func testFindNextWrapsAndMatchesSubjectAuthorHashAndRef() throws {
        let panel = GitGraphPanel()
        var tagged = commit("abcdef0123456789")
        tagged.refs = [GitRefInfo(name: "v2.0", kind: .tag)]
        panel.apply(GitGraphRows.make(commits: [commit("1111111100"), tagged, commit("2222222200")], uncommitted: 0))

        XCTAssertTrue(panel.findNext("v2"))
        XCTAssertTrue(panel.findNext("abcdef"), "hash prefix")
        XCTAssertTrue(panel.findNext("1111"), "wraps to the first row")
        XCTAssertTrue(panel.findNext("A"), "author is 'A'")
        XCTAssertFalse(panel.findNext("nothing like this"))
        XCTAssertFalse(panel.findNext("   "), "blank query never matches")
    }

    func testScrollToHeadReportsWhenHeadIsNotLoaded() throws {
        let panel = GitGraphPanel()
        var messages: [String] = []
        panel.onMessage = { messages.append($0) }
        panel.apply(GitGraphRows.make(commits: [commit("aaaaaaaa1111")], uncommitted: 0))
        panel.scrollToHead()
        XCTAssertEqual(messages.count, 1)

        var head = commit("bbbbbbbb2222")
        head.refs = [GitRefInfo(name: "main", kind: .head)]
        panel.apply(GitGraphRows.make(commits: [commit("aaaaaaaa1111"), head], uncommitted: 0))
        panel.scrollToHead()
        XCTAssertEqual(messages.count, 1, "found: no message")
    }

    /// Draws `row` and returns the alpha at a point, in view coordinates.
    private func laneAlpha(_ row: GitGraphRow, at points: [NSPoint]) throws -> [CGFloat] {
        let view = GitGraphLaneView(frame: NSRect(x: 0, y: 0, width: 60, height: GitGraphPanel.rowHeight))
        view.row = row
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        return points.map { rep.colorAt(x: Int($0.x * scale), y: Int($0.y * scale))?.alphaComponent ?? 0 }
    }

    func testBranchLinesCurveSmoothlyBetweenLanes() throws {
        // Lane 0 at x = 15, lane 1 at x = 29; the node sits at mid height (12).
        let fork = GitGraphRow(commit: nil, lane: 0, passing: [], incoming: [], outgoing: [1])
        let halfway = NSPoint(x: 22, y: 18)
        XCTAssertGreaterThan(try laneAlpha(fork, at: [halfway])[0], 0.5,
                             "the curve crosses the middle of the gap, not a corner at the end")
        // A corner at the far end would leave the line straight under the node.
        XCTAssertEqual(try laneAlpha(fork, at: [NSPoint(x: 15, y: 20)])[0], 0, accuracy: 0.05)

        let join = GitGraphRow(commit: nil, lane: 0, passing: [], incoming: [1], outgoing: [])
        XCTAssertGreaterThan(try laneAlpha(join, at: [NSPoint(x: 22, y: 6)])[0], 0.5)
    }

    func testLanesReachBothEdgesOfTheRow() throws {
        let row = GitGraphRow(commit: nil, lane: 0, passing: [2], incoming: [], outgoing: [])
        let x: CGFloat = 8 + 2 * GitGraphPanel.laneWidth + GitGraphPanel.laneWidth / 2
        let alpha = try laneAlpha(row, at: [NSPoint(x: x, y: 0.5), NSPoint(x: x, y: GitGraphPanel.rowHeight - 0.5)])
        XCTAssertGreaterThan(alpha[0], 0.5, "top edge")
        XCTAssertGreaterThan(alpha[1], 0.5, "bottom edge")
    }

    func testLineBetweenUncommittedDotAndNewestCommitHasNoGap() throws {
        let h = GitGraphPanel.rowHeight
        let rows = GitGraphRows.make(commits: [commit("a"), commit("b")], uncommitted: 2)
        let x: CGFloat = 8 + GitGraphPanel.laneWidth / 2
        // Below the hollow dot (radius 4 around mid) to the row's bottom edge,
        // then from the next row's top edge to just above its dot.
        let below = stride(from: h / 2 + 5, to: h, by: 1).map { NSPoint(x: x, y: $0) }
        let above = stride(from: CGFloat(0), to: h / 2 - 5, by: 1).map { NSPoint(x: x, y: $0) }
        for alpha in try laneAlpha(rows[0], at: below) { XCTAssertGreaterThan(alpha, 0.5) }
        for alpha in try laneAlpha(rows[1], at: above) { XCTAssertGreaterThan(alpha, 0.5) }
        // Nothing is drawn above the Uncommitted dot.
        for alpha in try laneAlpha(rows[0], at: [NSPoint(x: x, y: 1), NSPoint(x: x, y: h / 2 - 6)]) {
            XCTAssertEqual(alpha, 0, accuracy: 0.05)
        }
    }
}
