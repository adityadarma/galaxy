import Foundation

/// Finds the words that differ between the old and the new version of one
/// line. Pure, so it can be tested.
enum GitWordDiff {
    /// A line with more pieces than this is not compared word by word.
    static let maxTokens = 400

    struct Token: Equatable {
        var text: String
        /// UTF-16 range in the line.
        var range: NSRange
        var isSpace: Bool
    }

    /// Words, runs of spaces, and single punctuation marks.
    static func tokens(_ line: String) -> [Token] {
        var result: [Token] = []
        var offset = 0
        var run: (isSpace: Bool, text: String, start: Int)?

        func close() {
            guard let open = run else { return }
            result.append(Token(text: open.text, range: NSRange(location: open.start, length: offset - open.start),
                                isSpace: open.isSpace))
            run = nil
        }

        for character in line {
            let length = character.utf16.count
            if character.isWhitespace {
                if run?.isSpace == true { run?.text.append(character) } else { close(); run = (true, String(character), offset) }
            } else if character.isLetter || character.isNumber || character == "_" {
                if run?.isSpace == false { run?.text.append(character) } else { close(); run = (false, String(character), offset) }
            } else {
                close()
                result.append(Token(text: String(character), range: NSRange(location: offset, length: length),
                                    isSpace: false))
            }
            offset += length
        }
        close()
        return result
    }

    /// The parts of `old` and `new` that are not shared, as UTF-16 ranges.
    /// Empty when the lines are equal, when they share no word (the whole
    /// line changed, so marking all of it says nothing), or when a line is
    /// too long to compare.
    static func changedRanges(old: String, new: String) -> (old: [NSRange], new: [NSRange]) {
        guard old != new else { return ([], []) }
        let before = tokens(old)
        let after = tokens(new)
        guard before.count <= maxTokens, after.count <= maxTokens else { return ([], []) }

        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in after.map(\.text).difference(from: before.map(\.text)) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        let sharesAWord = before.indices.contains { !removed.contains($0) && !before[$0].isSpace }
        guard sharesAWord else { return ([], []) }
        return (ranges(before, changed: removed), ranges(after, changed: inserted))
    }

    /// Changed tokens as ranges. Neighbours join, also across one unchanged
    /// space, so "old name" becoming "new title" is marked as one piece.
    private static func ranges(_ tokens: [Token], changed: Set<Int>) -> [NSRange] {
        var result: [NSRange] = []
        for index in tokens.indices where changed.contains(index) {
            let range = tokens[index].range
            if let last = result.last, last.location + last.length == range.location {
                result[result.count - 1].length += range.length
            } else if let last = result.last, !changed.contains(index - 1), tokens[index - 1].isSpace,
                      last.location + last.length == tokens[index - 1].range.location {
                result[result.count - 1].length = range.location + range.length - last.location
            } else {
                result.append(range)
            }
        }
        return result
    }
}
