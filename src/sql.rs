//! Running a query and collecting its rows.

use std::time::Instant;

use anyhow::Result;
use duckdb::Connection;

use crate::db::value_to_json;
use crate::output::Table;

/// Run a query. The second value is how long it took, in milliseconds.
pub fn run(connection: &Connection, query: &str, limit: Option<usize>) -> Result<(Table, f64)> {
    let started = Instant::now();
    let mut statement = connection.prepare(query)?;
    // The column names are only known once the statement has run, so the rows
    // are fetched first and the names are read off the running statement.
    let mut rows = statement.query([])?;
    let columns: Vec<String> = match rows.as_ref() {
        Some(statement) => (0..statement.column_count())
            .map(|index| match statement.column_name(index) {
                Ok(name) => name.clone(),
                Err(_) => format!("column{index}"),
            })
            .collect(),
        None => Vec::new(),
    };

    let mut table = Table::new(columns);
    while let Some(row) = rows.next()? {
        let mut values = Vec::with_capacity(table.columns.len());
        for index in 0..table.columns.len() {
            let value: duckdb::types::Value = row.get(index)?;
            values.push(value_to_json(&value));
        }
        table.push(values);
        if let Some(limit) = limit {
            if table.rows.len() >= limit {
                break;
            }
        }
    }
    Ok((table, started.elapsed().as_secs_f64() * 1000.0))
}

/// Run a statement that returns no rows.
pub fn execute(connection: &Connection, sql: &str) -> Result<usize> {
    Ok(connection.execute(sql, [])?)
}
