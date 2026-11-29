//! Reading a query's plan and saying what is wrong with it.
//!
//! DuckDB explains a query as a tree. This walks that tree and looks for the
//! shapes that cost: a table read with no filter, a join with nothing to join
//! on, a sort of every row.

use anyhow::{Context, Result};
use duckdb::Connection;
use serde_json::Value;

/// One thing worth knowing about a query.
#[derive(Clone, Debug)]
pub struct Finding {
    /// The name of the rule.
    pub rule: &'static str,
    /// `error`, `warning`, or `info`.
    pub severity: &'static str,
    /// What is wrong, in one sentence.
    pub message: String,
}

impl Finding {
    pub fn to_json(&self) -> Value {
        serde_json::json!({
            "rule": self.rule,
            "severity": self.severity,
            "message": self.message,
        })
    }
}

/// The plan of a query, as DuckDB explains it.
///
/// DuckDB answers `EXPLAIN (FORMAT JSON)` with two columns: the name of the
/// plan and the plan itself, as JSON.
pub fn plan(connection: &Connection, query: &str) -> Result<Value> {
    let mut statement = connection
        .prepare(&format!("EXPLAIN (FORMAT JSON) {query}"))
        .with_context(|| "the query cannot be explained")?;
    let text: String = statement
        .query_row([], |row| row.get(1))
        .with_context(|| "the plan came back empty")?;
    serde_json::from_str(&text).with_context(|| "the plan is not JSON")
}

/// Look at a query's plan and report what is wrong with it.
pub fn lint(connection: &Connection, query: &str) -> Result<Vec<Finding>> {
    let plan = plan(connection, query)?;
    let mut findings = Vec::new();
    let roots = match &plan {
        Value::Array(nodes) => nodes.clone(),
        other => vec![other.clone()],
    };
    for root in &roots {
        walk(root, &[], &mut findings);
    }
    findings.extend(text_findings(query));
    Ok(findings)
}

/// Walk the plan tree, keeping track of the ancestors.
fn walk(node: &Value, ancestors: &[&str], findings: &mut Vec<Finding>) {
    let name = node["name"].as_str().unwrap_or_default();
    let info = &node["extra_info"];
    let mut path: Vec<&str> = ancestors.to_vec();
    path.push(name);

    match name {
        "SEQ_SCAN" => {
            let table = short_table(info["Table"].as_str().unwrap_or("a table"));
            let filters = info["Filters"].as_str().unwrap_or_default();
            if filters.is_empty() || filters == "[]" {
                findings.push(Finding {
                    rule: "full-scan",
                    severity: "warning",
                    message: format!("reads every row of {table}, with no filter"),
                });
            }
        }
        "TABLE_SCAN" => {
            let filters = info["Filters"].as_str().unwrap_or_default();
            if filters.is_empty() || filters == "[]" {
                findings.push(Finding {
                    rule: "full-file-read",
                    severity: "warning",
                    message: "reads the whole file, with no filter".to_string(),
                });
            }
        }
        "CROSS_PRODUCT" => findings.push(Finding {
            rule: "cartesian-product",
            severity: "error",
            message: "joins two tables without a condition, so every row meets every row"
                .to_string(),
        }),
        "NESTED_LOOP_JOIN" => {
            let condition = condition(info);
            if condition.is_empty() {
                findings.push(Finding {
                    rule: "cartesian-product",
                    severity: "error",
                    message: "joins two tables without a condition".to_string(),
                });
            } else {
                findings.push(Finding {
                    rule: "nested-loop-join",
                    severity: "warning",
                    message: format!(
                        "joins with a nested loop ({condition}); an equality would let it hash instead"
                    ),
                });
            }
        }
        "HASH_JOIN" => {
            let condition = condition(info);
            if !condition.contains('=') {
                findings.push(Finding {
                    rule: "join-without-equality",
                    severity: "warning",
                    message: format!("hash join without an equality ({condition})"),
                });
            }
        }
        "ORDER_BY" if !path.contains(&"LIMIT") => findings.push(Finding {
            rule: "sort-everything",
            severity: "warning",
            message: "sorts every row, and nothing limits how many".to_string(),
        }),
        _ => {}
    }

    if let Some(children) = node["children"].as_array() {
        for child in children {
            walk(child, &path, findings);
        }
    }
}

/// The condition a join is made on, whichever key the plan uses for it.
fn condition(info: &Value) -> &str {
    info["Conditions"]
        .as_str()
        .or_else(|| info["Join Condition"].as_str())
        .unwrap_or_default()
}

/// A table name without its schema.
fn short_table(name: &str) -> &str {
    match name.rsplit_once('.') {
        Some((_, table)) => table,
        None => name,
    }
}

/// Things that only the query text shows.
fn text_findings(query: &str) -> Vec<Finding> {
    let mut findings = Vec::new();
    let lower = query.to_lowercase();
    if lower.contains("count(distinct") {
        findings.push(Finding {
            rule: "exact-distinct",
            severity: "info",
            message: "counts distinct values exactly, which needs a hash of every value"
                .to_string(),
        });
    }
    if lower.contains("select *") {
        findings.push(Finding {
            rule: "select-star",
            severity: "info",
            message: "selects every column, including the ones nobody asked for".to_string(),
        });
    }
    findings
}
