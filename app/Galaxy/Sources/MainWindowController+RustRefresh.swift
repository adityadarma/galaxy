import AppKit

extension MainWindowController {
    @objc func refreshRustGeneratedSources(_ sender: Any?) {
        guard let workspace else {
            statusLabel.stringValue = "Open a workspace to refresh Rust generated sources."
            return
        }
        let root = workspace.root()
        if rustGeneratedSourceRefresh?.root == root || rustCompilerRefreshWorkItem != nil {
            rustCompilerRefreshGeneration += 1
            rustCompilerRefreshWorkItem?.cancel()
            rustCompilerRefreshWorkItem = nil
            statusLabel.stringValue = bridge.cancelGeneratedRustSourceRefresh(root: root)
                ? "Canceling Rust generated source refresh..."
                : "Rust generated source refresh is no longer running."
            return
        }
        let settingsURL = GalaxySettings.workspaceURL(root: workspace.root())
        let enabled = (try? GalaxySettings.load(from: settingsURL).rustCompilerRefreshEnabled) ?? false
        if !enabled {
            let alert = NSAlert()
            alert.messageText = "Enable Rust Generated Source Refresh?"
            alert.informativeText = "This runs Cargo in this workspace. Cargo build scripts and procedural macros may execute arbitrary workspace or dependency code."
            alert.addButton(withTitle: "Enable & Refresh")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                try GalaxySettings.write(true, key: "compilerRefreshEnabled", section: "rust", to: settingsURL)
            } catch {
                report(error, while: "enable Rust generated source refresh")
                return
            }
        }
        let requestID = UUID()
        rustGeneratedSourceRefresh = (root, requestID, false)
        statusLabel.stringValue = "Refreshing Rust generated sources... Run Refresh Generated Rust Sources again to cancel."
        bridge.refreshGeneratedRustSources(root: root) { [weak self, weak workspace] result in
            guard let self, self.rustGeneratedSourceRefresh?.id == requestID else { return }
            // Release the slot even when the workspace changed meanwhile, or no
            // later refresh can start.
            self.rustGeneratedSourceRefresh = nil
            guard let workspace, self.workspace === workspace else { return }
            self.statusLabel.stringValue = result.message
            self.bridge.pollAnalysis()
            self.scheduleParameterHints(after: 0)
        }
    }

    func scheduleRustCompilerRefresh(afterSaving doc: DocumentHandle) {
        guard let workspace, URL(fileURLWithPath: doc.path()).pathExtension == "rs",
              (try? GalaxySettings.load(from: GalaxySettings.workspaceURL(root: workspace.root())).rustCompilerRefreshEnabled) == true,
              rustGeneratedSourceRefresh?.automatic != false else { return }
        rustCompilerRefreshGeneration += 1
        let generation = rustCompilerRefreshGeneration
        let root = workspace.root()
        rustCompilerRefreshWorkItem?.cancel()
        if rustGeneratedSourceRefresh?.automatic == true {
            _ = bridge.cancelGeneratedRustSourceRefresh(root: root)
        }
        let item = DispatchWorkItem { [weak self, weak workspace] in
            guard let self, let workspace, self.workspace === workspace,
                  self.rustCompilerRefreshGeneration == generation else { return }
            self.rustCompilerRefreshWorkItem = nil
            guard self.rustGeneratedSourceRefresh == nil else {
                // The run canceled by this save is still stopping. Try again
                // once it has released the slot, instead of skipping the check.
                self.scheduleRustCompilerRefresh(afterSaving: doc)
                return
            }
            let requestID = UUID()
            self.rustGeneratedSourceRefresh = (root, requestID, true)
            self.statusLabel.stringValue = "Rust: checking after save..."
            self.bridge.refreshGeneratedRustSources(root: root, source: doc.path()) { [weak self, weak workspace] result in
                guard let self, self.rustGeneratedSourceRefresh?.id == requestID else { return }
                // A newer save bumps the generation while this run is canceled.
                // The slot must still be released, or every later check is skipped.
                self.rustGeneratedSourceRefresh = nil
                guard let workspace, self.workspace === workspace,
                      self.rustCompilerRefreshGeneration == generation else { return }
                self.statusLabel.stringValue = result.message
                self.bridge.pollAnalysis()
                self.scheduleParameterHints(after: 0)
            }
        }
        rustCompilerRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }
}
