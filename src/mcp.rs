//! Speaking MCP over stdio.
//!
//! One JSON-RPC message per line, in and out. The tools are the same three
//! the CLI has: run a query, look at a plan, list the tables.

use std::io::{BufRead, Write};
use std::sync::{Arc, Mutex};

use anyhow::Result;
use duckdb::Connection;
use serde_json::{json, Value};

use crate::db;
use crate::lint;
use crate::sql;

/// The protocol version this server speaks when the client does not say.
const PROTOCOL_VERSION: &str = "2024-11-05";

/// Serve MCP on stdin and stdout until the input ends.
pub fn serve(connection: Arc<Mutex<Connection>>) -> Result<()> {
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let request: Value = match serde_json::from_str(&line) {
            Ok(request) => request,
            Err(error) => {
                let response = error_response(Value::Null, -32700, &error.to_string());
                writeln!(stdout, "{}", serde_json::to_string(&response)?)?;
                stdout.flush()?;
                continue;
            }
        };

        if let Some(response) = handle(&request, &connection) {
            writeln!(stdout, "{}", serde_json::to_string(&response)?)?;
            stdout.flush()?;
        }
    }
    Ok(())
}

/// Answer one message. Notifications get no answer.
fn handle(request: &Value, connection: &Arc<Mutex<Connection>>) -> Option<Value> {
    let method = request["method"].as_str().unwrap_or_default().to_string();
    let id = request.get("id").cloned();
    let params = &request["params"];

    // A notification has no id, and a notification gets no answer.
    let id = id?;

    let result = match method.as_str() {
        "initialize" => {
            let version = params["protocolVersion"]
                .as_str()
                .unwrap_or(PROTOCOL_VERSION)
                .to_string();
            json!({
                "protocolVersion": version,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": { "name": "dudb", "version": env!("CARGO_PKG_VERSION") },
            })
        }
        "ping" => json!({}),
        "tools/list" => json!({ "tools": tools() }),
        "tools/call" => {
            let name = params["name"].as_str().unwrap_or_default();
            let arguments = &params["arguments"];
            match call(name, arguments, connection) {
                Ok(text) => json!({
                    "content": [{ "type": "text", "text": text }],
                    "isError": false,
                }),
                Err(error) => json!({
                    "content": [{ "type": "text", "text": error.to_string() }],
                    "isError": true,
                }),
            }
        }
        other => {
            return Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("no such method: {other}") },
            }))
        }
    };

    Some(json!({ "jsonrpc": "2.0", "id": id, "result": result }))
}

/// The tools this server offers.
fn tools() -> Vec<Value> {
    vec![
        json!({
            "name": "sql",
            "description": "Run a SQL query against the database and return the rows.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "sql": { "type": "string", "description": "The SQL to run." }
                },
                "required": ["sql"],
            },
        }),
        json!({
            "name": "lint",
            "description": "Look at the plan of a query and report what is expensive about it.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "sql": { "type": "string", "description": "The SQL to look at." }
                },
                "required": ["sql"],
            },
        }),
        json!({
            "name": "tables",
            "description": "List the tables of the database, with their row counts.",
            "inputSchema": { "type": "object", "properties": {} },
        }),
    ]
}

/// Run one tool.
fn call(name: &str, arguments: &Value, connection: &Arc<Mutex<Connection>>) -> Result<String> {
    let connection = connection.lock().expect("the database lock");
    match name {
        "sql" => {
            let query = arguments["sql"].as_str().unwrap_or_default();
            let (table, elapsed) = sql::run(&connection, query, None)?;
            Ok(serde_json::to_string_pretty(&json!({
                "columns": table.columns,
                "rows": table.objects(),
                "row_count": table.rows.len(),
                "elapsed_ms": elapsed,
            }))?)
        }
        "lint" => {
            let query = arguments["sql"].as_str().unwrap_or_default();
            let findings = lint::lint(&connection, query)?;
            Ok(serde_json::to_string_pretty(&json!({
                "findings": findings.iter().map(|finding| finding.to_json()).collect::<Vec<_>>(),
            }))?)
        }
        "tables" => Ok(serde_json::to_string_pretty(&json!({
            "tables": db::tables(&connection)?,
        }))?),
        other => anyhow::bail!("no such tool: {other}"),
    }
}

/// A JSON-RPC error, for a message that could not be read.
fn error_response(id: Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message },
    })
}
