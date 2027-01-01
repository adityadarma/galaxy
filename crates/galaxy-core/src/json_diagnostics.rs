//! Diagnostics for JSON and JSONC documents: repeated keys in one object.
//!
//! JSON parsers keep only the last of several equal keys, so an earlier value
//! is silently lost. Every occurrence is reported, as VS Code does.

use std::collections::HashMap;

use tree_sitter::{Node, Parser};

use crate::lang::{Problem, Severity};

pub fn diagnostics(text: &str) -> Vec<Problem> {
    let mut parser = Parser::new();
    if parser
        .set_language(&tree_sitter_json::LANGUAGE.into())
        .is_err()
    {
        return Vec::new();
    }
    let Some(tree) = parser.parse(text, None) else {
        return Vec::new();
    };
    let mut problems = Vec::new();
    // An explicit stack keeps deeply nested input from overflowing ours.
    let mut stack = vec![tree.root_node()];
    while let Some(node) = stack.pop() {
        if node.kind() == "object" {
            duplicate_keys(node, text, &mut problems);
        }
        let mut cursor = node.walk();
        stack.extend(node.named_children(&mut cursor));
    }
    problems.sort_by_key(|problem| (problem.start_line, problem.start_column));
    problems
}

fn duplicate_keys(object: Node, text: &str, problems: &mut Vec<Problem>) {
    let mut cursor = object.walk();
    let keys: Vec<(String, Node)> = object
        .named_children(&mut cursor)
        .filter(|child| child.kind() == "pair")
        .filter_map(|pair| {
            let key = pair.child_by_field_name("key")?;
            Some((key_name(key, text)?, key))
        })
        .collect();
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for (name, _) in &keys {
        *counts.entry(name).or_default() += 1;
    }
    for (name, key) in &keys {
        if counts[name.as_str()] < 2 {
            continue;
        }
        problems.push(Problem {
            start_line: key.start_position().row as u32,
            start_column: utf16_column(text, key.start_byte(), key.start_position().column),
            end_line: key.end_position().row as u32,
            end_column: utf16_column(text, key.end_byte(), key.end_position().column),
            severity: Severity::Error,
            message: format!("Duplicate object key '{name}'"),
            unnecessary: false,
        });
    }
}

/// The key with escapes resolved, so `"a"` and `"\u0061"` compare equal.
fn key_name(key: Node, text: &str) -> Option<String> {
    let raw = text.get(key.start_byte()..key.end_byte())?;
    Some(serde_json::from_str::<String>(raw).unwrap_or_else(|_| raw.trim_matches('"').to_string()))
}

/// `byte_column` is Tree-sitter's byte offset from the start of the line.
fn utf16_column(text: &str, byte: usize, byte_column: usize) -> u32 {
    text.get(byte.saturating_sub(byte_column)..byte)
        .map_or(byte_column, |line| line.encode_utf16().count()) as u32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spans(text: &str) -> Vec<(u32, u32, u32, u32)> {
        diagnostics(text)
            .iter()
            .map(|p| (p.start_line, p.start_column, p.end_line, p.end_column))
            .collect()
    }

    #[test]
    fn reports_every_occurrence_of_a_repeated_key() {
        let text = "{\n  \"name\": 1,\n  \"other\": 2,\n  \"name\": 3\n}\n";
        let problems = diagnostics(text);
        assert_eq!(spans(text), vec![(1, 2, 1, 8), (3, 2, 3, 8)]);
        assert_eq!(problems[0].message, "Duplicate object key 'name'");
        assert_eq!(problems[0].severity, Severity::Error);
    }

    #[test]
    fn same_key_in_different_objects_is_fine() {
        let text = "{\"a\": {\"x\": 1}, \"b\": {\"x\": 2}, \"c\": [{\"x\": 1}, {\"x\": 2}]}";
        assert!(diagnostics(text).is_empty());
    }

    #[test]
    fn finds_duplicates_in_nested_objects() {
        let text = "{\"a\": [{\"x\": 1, \"x\": 2}]}";
        assert_eq!(spans(text).len(), 2);
    }

    #[test]
    fn escaped_spelling_of_a_key_counts_as_the_same_key() {
        assert_eq!(spans("{\"a\": 1, \"\\u0061\": 2}").len(), 2);
    }

    #[test]
    fn columns_are_utf16_after_wide_characters() {
        let text = "{\"😀\": 1, \"😀\": 2}";
        assert_eq!(spans(text), vec![(0, 1, 0, 5), (0, 10, 0, 14)]);
    }

    #[test]
    fn comments_and_trailing_commas_do_not_hide_duplicates() {
        let text = "{\n  // note\n  \"a\": 1,\n  /* x */ \"a\": 2,\n}\n";
        assert_eq!(spans(text).len(), 2);
    }

    #[test]
    fn empty_and_invalid_input_do_not_panic() {
        assert!(diagnostics("").is_empty());
        assert!(diagnostics("{\"a\": ").is_empty());
        assert!(diagnostics("[1, 2").is_empty());
    }
}
