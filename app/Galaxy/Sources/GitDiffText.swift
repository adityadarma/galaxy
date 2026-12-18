import AppKit

/// Colors the lines of a unified diff: additions green, removals red, hunk
/// headers in the accent color. Pure so it can be tested.
enum GitDiffText {
    static func attributed(_ diff: String) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var rendered: [NSMutableAttributedString] = []
        var inHunk = false
        // A run of removed lines followed by a run of added lines: the first
        // of each is the same line before and after, and so on.
        var removed: [Int] = []
        var added: [Int] = []

        func markWords() {
            for (old, new) in zip(removed, added) {
                let changed = GitWordDiff.changedRanges(old: String(lines[old].dropFirst()),
                                                        new: String(lines[new].dropFirst()))
                // The "-" and "+" take one character.
                for range in changed.old {
                    rendered[old].addAttribute(.backgroundColor, value: Theme.diffRemovedWord,
                                               range: NSRange(location: range.location + 1, length: range.length))
                }
                for range in changed.new {
                    rendered[new].addAttribute(.backgroundColor, value: Theme.diffAddedWord,
                                               range: NSRange(location: range.location + 1, length: range.length))
                }
            }
            removed = []
            added = []
        }

        for (index, line) in lines.enumerated() {
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            if line.hasPrefix("@@") {
                markWords()
                inHunk = true
                attributes[.foregroundColor] = Theme.accent
            } else if line.hasPrefix("diff ") {
                markWords()
                inHunk = false
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
            } else if !inHunk {
                // File header lines: "---", "+++", "index", "rename"...
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
            } else if line.hasPrefix("-") {
                if !added.isEmpty { markWords() }
                removed.append(index)
                attributes[.backgroundColor] = Theme.diffRemoved
            } else if line.hasPrefix("+") {
                added.append(index)
                attributes[.backgroundColor] = Theme.diffAdded
            } else if line.hasPrefix("\\") {
                // "\ No newline at end of file" belongs to the line above it.
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
            } else {
                markWords()
            }
            rendered.append(NSMutableAttributedString(string: line + "\n", attributes: attributes))
        }
        markWords()
        let result = NSMutableAttributedString()
        for line in rendered { result.append(line) }
        return result
    }

    static func color(forStatus status: String) -> NSColor {
        switch status {
        case "A": .systemGreen
        case "D": .systemRed
        case "R", "C": .systemBlue
        default: .systemOrange
        }
    }
}
