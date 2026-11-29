//! Running sqllogictest files.
//!
//! The subset that matters: `statement ok`, `statement error`, and `query`
//! with the expected rows after a `----` line. Sort modes `rowsort` and
//! `valuesort` are understood.

use std::path::Path;

use anyhow::{Context, Result};
use duckdb::Connection;
use serde_json::Value;

/// One test and what it found.
#[derive(Clone, Debug)]
pub struct Outcome {
    /// The line the test started on.
    pub line: usize,
    /// What kind of test it was.
    pub kind: String,
    /// Whether it passed.
    pub ok: bool,
    /// What went wrong, when something did.
    pub message: String,
}

impl Outcome {
    pub fn to_json(&self) -> Value {
        serde_json::json!({
            "line": self.line,
            "kind": self.kind,
            "ok": self.ok,
            "message": self.message,
        })
    }
}

/// Run every test in a file.
pub fn run_file(connection: &Connection, path: &Path) -> Result<Vec<Outcome>> {
    let text = std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    run_text(connection, &text)
}

/// Run every test in a piece of text.
pub fn run_text(connection: &Connection, text: &str) -> Result<Vec<Outcome>> {
    let lines: Vec<&str> = text.lines().collect();
    let mut outcomes = Vec::new();
    let mut index = 0;

    while index < lines.len() {
        let line = lines[index].trim();
        let start = index;

        if line.is_empty() || line.starts_with('#') {
            index += 1;
            continue;
        }

        if let Some(rest) = line.strip_prefix("statement ") {
            let (expect_error, expected_text) = parse_statement(rest);
            let sql = take_until_blank(&lines, index + 1);
            index = sql.next_index;
            outcomes.push(run_statement(
                connection,
                start + 1,
                expect_error,
                expected_text,
                &sql.text,
            ));
            continue;
        }

        if let Some(rest) = line.strip_prefix("query ") {
            let (types, mode) = parse_query(rest);
            let sql = take_until_blank(&lines, index + 1);
            index = sql.next_index;
            let expected = take_expected(&lines, index);
            index = expected.next_index;
            outcomes.push(run_query(
                connection,
                start + 1,
                &types,
                &mode,
                &sql.text,
                &expected.text,
            ));
            continue;
        }

        // Anything else (skip, mode, require, hash-threshold) is not supported.
        let _ = take_until_blank(&lines, index + 1);
        index += 1;
        outcomes.push(Outcome {
            line: start + 1,
            kind: line.to_string(),
            ok: true,
            message: "skipped: this record is not supported".to_string(),
        });
    }

    Ok(outcomes)
}

/// Parse the rest of a `statement` line.
fn parse_statement(rest: &str) -> (bool, String) {
    let rest = rest.trim();
    if let Some(text) = rest.strip_prefix("ok") {
        return (false, text.trim().to_string());
    }
    if let Some(text) = rest.strip_prefix("error") {
        return (true, text.trim().to_string());
    }
    (false, String::new())
}

/// Parse the rest of a `query` line: the types and the sort mode.
fn parse_query(rest: &str) -> (String, String) {
    let mut parts = rest.split_whitespace();
    let types = parts.next().unwrap_or_default().to_string();
    let mode = parts.next().unwrap_or_default().to_string();
    (types, mode)
}

struct Block {
    text: String,
    next_index: usize,
}

/// Collect the lines up to the next blank line.
fn take_until_blank(lines: &[&str], mut index: usize) -> Block {
    let mut text = String::new();
    while index < lines.len() {
        let line = lines[index].trim();
        if line.is_empty() {
            index += 1;
            break;
        }
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(line);
        index += 1;
    }
    Block {
        text,
        next_index: index,
    }
}

/// Collect the expected rows: the lines after a `----` line.
fn take_expected(lines: &[&str], mut index: usize) -> Block {
    // Skip to the separator.
    while index < lines.len() && !lines[index].trim().starts_with("----") {
        index += 1;
    }
    if index < lines.len() {
        index += 1;
    }
    let mut text = String::new();
    while index < lines.len() {
        let line = lines[index].trim_end();
        if line.trim().is_empty() {
            index += 1;
            break;
        }
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(line);
        index += 1;
    }
    Block {
        text,
        next_index: index,
    }
}

/// Run a `statement` test.
fn run_statement(
    connection: &Connection,
    line: usize,
    expect_error: bool,
    expected_text: String,
    sql: &str,
) -> Outcome {
    let result = connection.execute_batch(sql);
    match (result, expect_error) {
        (Ok(_), false) => Outcome {
            line,
            kind: "statement ok".into(),
            ok: true,
            message: String::new(),
        },
        (Ok(_), true) => Outcome {
            line,
            kind: "statement error".into(),
            ok: false,
            message: "the statement succeeded, but it was supposed to fail".into(),
        },
        (Err(error), true) => {
            let message = error.to_string();
            let ok = expected_text.is_empty() || message.contains(&expected_text);
            Outcome {
                line,
                kind: "statement error".into(),
                ok,
                message: if ok {
                    message
                } else {
                    format!("the error is not the one that was expected: {message}")
                },
            }
        }
        (Err(error), false) => Outcome {
            line,
            kind: "statement ok".into(),
            ok: false,
            message: error.to_string(),
        },
    }
}

/// Run a `query` test.
fn run_query(
    connection: &Connection,
    line: usize,
    types: &str,
    mode: &str,
    sql: &str,
    expected: &str,
) -> Outcome {
    let mut statement = match connection.prepare(sql) {
        Ok(statement) => statement,
        Err(error) => {
            return Outcome {
                line,
                kind: "query".into(),
                ok: false,
                message: error.to_string(),
            }
        }
    };
    let column_count = statement.column_count();
    let mut rows = match statement.query([]) {
        Ok(rows) => rows,
        Err(error) => {
            return Outcome {
                line,
                kind: "query".into(),
                ok: false,
                message: error.to_string(),
            }
        }
    };

    let mut actual: Vec<Vec<String>> = Vec::new();
    while let Some(row) = match rows.next() {
        Ok(row) => row,
        Err(error) => {
            return Outcome {
                line,
                kind: "query".into(),
                ok: false,
                message: error.to_string(),
            }
        }
    } {
        let mut cells = Vec::new();
        for index in 0..column_count {
            let value: duckdb::types::Value = match row.get(index) {
                Ok(value) => value,
                Err(error) => {
                    return Outcome {
                        line,
                        kind: "query".into(),
                        ok: false,
                        message: error.to_string(),
                    }
                }
            };
            cells.push(crate::db::value_to_text(&value));
        }
        actual.push(cells);
    }

    let mut wanted: Vec<Vec<String>> = expected
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(split_expected)
        .collect();

    if mode == "rowsort" {
        actual.sort();
        wanted.sort();
    } else if mode == "valuesort" {
        for row in actual.iter_mut().chain(wanted.iter_mut()) {
            row.sort();
        }
    }

    if actual.len() != wanted.len() {
        return Outcome {
            line,
            kind: "query".into(),
            ok: false,
            message: format!(
                "the query returned {} rows, but {} were expected",
                actual.len(),
                wanted.len()
            ),
        };
    }

    for (row_index, (got, want)) in actual.iter().zip(wanted.iter()).enumerate() {
        if got.len() != want.len() {
            return Outcome {
                line,
                kind: "query".into(),
                ok: false,
                message: format!(
                    "row {row_index} has {} values, but {} were expected",
                    got.len(),
                    want.len()
                ),
            };
        }
        for (cell_index, (got, want)) in got.iter().zip(want.iter()).enumerate() {
            let kind = types.chars().nth(cell_index).unwrap_or('T');
            if !same(kind, got, want) {
                return Outcome {
                    line,
                    kind: "query".into(),
                    ok: false,
                    message: format!(
                        "row {row_index}, value {cell_index}: got {got}, expected {want}"
                    ),
                };
            }
        }
    }

    Outcome {
        line,
        kind: "query".into(),
        ok: true,
        message: String::new(),
    }
}

/// Split one line of expected results into its cells.
///
/// The format separates the cells with tabs. Files that use spaces instead
/// are read as well, because a cell with a space in it needs the tabs to be
/// told apart from its neighbour.
fn split_expected(line: &str) -> Vec<String> {
    if line.contains('\t') {
        line.split('\t').map(|cell| cell.to_string()).collect()
    } else {
        line.split_whitespace()
            .map(|cell| cell.to_string())
            .collect()
    }
}

/// Compare one value, following the type letter of the test.
fn same(kind: char, got: &str, want: &str) -> bool {
    if want.eq_ignore_ascii_case("null") {
        return got == "null";
    }
    match kind {
        'I' => match (got.parse::<i64>(), want.parse::<i64>()) {
            (Ok(got), Ok(want)) => got == want,
            _ => got == want,
        },
        'R' => match (got.parse::<f64>(), want.parse::<f64>()) {
            (Ok(got), Ok(want)) => (got - want).abs() < 1e-6,
            _ => got == want,
        },
        _ => got == want,
    }
}
