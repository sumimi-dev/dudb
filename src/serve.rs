//! Serving the database over HTTP, as JSON.
//!
//! The web app that draws the charts is a separate project; this is only the
//! door it knocks on.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};

use anyhow::Result;
use duckdb::Connection;
use serde_json::{json, Value};

use crate::db;
use crate::lint;
use crate::sql;

/// Serve until the process is stopped.
pub fn serve(connection: Arc<Mutex<Connection>>, host: &str, port: u16) -> Result<()> {
    let listener = TcpListener::bind((host, port))?;
    let address = listener.local_addr()?;
    eprintln!("dudb serve: listening on http://{address}");

    for stream in listener.incoming() {
        let stream = match stream {
            Ok(stream) => stream,
            Err(error) => {
                eprintln!("dudb serve: {error}");
                continue;
            }
        };
        let connection = Arc::clone(&connection);
        std::thread::spawn(move || {
            if let Err(error) = handle(stream, connection) {
                eprintln!("dudb serve: {error}");
            }
        });
    }
    Ok(())
}

/// Answer one request.
fn handle(mut stream: TcpStream, connection: Arc<Mutex<Connection>>) -> Result<()> {
    let (method, path, body) = read_request(&mut stream)?;

    let response = match (method.as_str(), path.as_str()) {
        ("GET", "/health") => json!({
            "status": "ok",
            "duckdb": duckdb_version(),
        }),
        ("GET", "/tables") => {
            let connection = connection.lock().expect("the database lock");
            json!({ "tables": db::tables(&connection)? })
        }
        ("GET", "/schema") => {
            let connection = connection.lock().expect("the database lock");
            json!({ "columns": db::columns(&connection)? })
        }
        ("POST", "/query") => {
            let sql = body.get("sql").and_then(Value::as_str).unwrap_or_default();
            let connection = connection.lock().expect("the database lock");
            match sql::run(&connection, sql, None) {
                Ok((table, elapsed)) => json!({
                    "columns": table.columns,
                    "rows": table.rows,
                    "row_count": table.rows.len(),
                    "elapsed_ms": elapsed,
                }),
                Err(error) => json!({ "error": error.to_string() }),
            }
        }
        ("POST", "/lint") => {
            let sql = body.get("sql").and_then(Value::as_str).unwrap_or_default();
            let connection = connection.lock().expect("the database lock");
            match lint::lint(&connection, sql) {
                Ok(findings) => json!({
                    "findings": findings.iter().map(|finding| finding.to_json()).collect::<Vec<_>>(),
                }),
                Err(error) => json!({ "error": error.to_string() }),
            }
        }
        _ => json!({ "error": format!("no route for {method} {path}") }),
    };

    write_response(&mut stream, &response)
}

/// Read the request line, the headers, and the body.
fn read_request(stream: &mut TcpStream) -> Result<(String, String, Value)> {
    let mut reader = BufReader::new(stream.try_clone()?);

    let mut request_line = String::new();
    reader.read_line(&mut request_line)?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_string();
    let path = parts.next().unwrap_or_default().to_string();

    let mut length = 0usize;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header)? == 0 {
            break;
        }
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some(value) = header
            .split_once(':')
            .filter(|(name, _)| name.eq_ignore_ascii_case("content-length"))
            .map(|(_, value)| value.trim())
        {
            length = value.parse().unwrap_or(0);
        }
    }

    let mut body = vec![0u8; length];
    if length > 0 {
        reader.read_exact(&mut body)?;
    }
    let body = if body.is_empty() {
        Value::Object(Default::default())
    } else {
        serde_json::from_slice(&body).unwrap_or(Value::Object(Default::default()))
    };

    Ok((method, path, body))
}

/// Write a JSON response.
fn write_response(stream: &mut TcpStream, body: &Value) -> Result<()> {
    let body = serde_json::to_vec(body)?;
    write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    stream.write_all(&body)?;
    stream.flush()?;
    Ok(())
}

/// The version of DuckDB inside this binary.
pub fn duckdb_version() -> String {
    Connection::open_in_memory()
        .ok()
        .and_then(|connection| {
            connection
                .query_row("SELECT version()", [], |row| row.get::<_, String>(0))
                .ok()
        })
        .unwrap_or_else(|| "unknown".to_string())
}
