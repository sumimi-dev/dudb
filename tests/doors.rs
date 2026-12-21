//! The two doors — HTTP and MCP — each with the way it works and the way it
//! fails.
//!
//! Both are processes that never stop on their own, so every test starts one,
//! talks to it, and stops it.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use serde_json::{json, Value};

fn workspace(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("dudb-door-{name}"));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("the directory is made");
    dir
}

fn text(path: &Path) -> String {
    path.display().to_string()
}

// ---------------------------------------------------------------- HTTP

struct Server {
    child: Child,
    port: u16,
    /// Held so that the pipe stays open: the server logs a line per failed
    /// request, and a closed pipe would take the process down with it.
    _stderr: BufReader<std::process::ChildStderr>,
}

impl Server {
    fn start(database: Option<&Path>) -> Self {
        let mut command = Command::new(env!("CARGO_BIN_EXE_dudb"));
        if let Some(database) = database {
            command.arg("--db").arg(database);
        }
        command.args(["serve", "--port", "0"]);
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("dudb serve starts");

        let mut stderr = BufReader::new(child.stderr.take().expect("stderr is piped"));
        let mut line = String::new();
        stderr
            .read_line(&mut line)
            .expect("the line that says where it listens");
        let port = line
            .rsplit(':')
            .next()
            .and_then(|port| port.trim().parse::<u16>().ok())
            .unwrap_or_else(|| panic!("no port in {line:?}"));

        Self {
            child,
            port,
            _stderr: stderr,
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn ask(port: u16, method: &str, path: &str, body: Option<&str>) -> Value {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("the door answers");
    let body = body.unwrap_or_default();
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream
        .write_all(request.as_bytes())
        .expect("the request is written");
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .expect("the response is read");
    let (_, body) = response
        .split_once("\r\n\r\n")
        .unwrap_or_else(|| panic!("no body in {response:?}"));
    serde_json::from_str(body).unwrap_or_else(|_| panic!("not JSON: {body:?}"))
}

#[test]
fn the_http_door_says_it_is_healthy() {
    let server = Server::start(None);
    let answer = ask(server.port, "GET", "/health", None);
    assert_eq!(answer["status"], "ok");
    assert!(
        answer["duckdb"]
            .as_str()
            .unwrap_or_default()
            .starts_with('v'),
        "the DuckDB version is there: {answer}"
    );
}

#[test]
fn the_http_door_lists_the_tables_and_their_columns() {
    let dir = workspace("http-tables");
    let database = dir.join("test.db");
    let made = Command::new(env!("CARGO_BIN_EXE_dudb"))
        .args([
            "--db",
            &text(&database),
            "sql",
            "CREATE TABLE a AS SELECT range AS id FROM range(100)",
        ])
        .output()
        .expect("the table is made");
    assert!(
        made.status.success(),
        "{}",
        String::from_utf8_lossy(&made.stderr)
    );

    let server = Server::start(Some(&database));

    let tables = ask(server.port, "GET", "/tables", None);
    assert_eq!(tables["tables"][0]["name"], "a");
    assert_eq!(tables["tables"][0]["rows"], 100);

    let schema = ask(server.port, "GET", "/schema", None);
    assert_eq!(schema["columns"][0]["table"], "a");
    assert_eq!(schema["columns"][0]["column"], "id");
}

#[test]
fn the_http_door_runs_a_query() {
    let server = Server::start(None);
    let answer = ask(
        server.port,
        "POST",
        "/query",
        Some(r#"{"sql":"SELECT 1 AS one"}"#),
    );
    assert_eq!(answer["columns"][0], "one");
    assert_eq!(answer["rows"][0][0], 1);
    assert_eq!(answer["row_count"], 1);
}

#[test]
fn the_http_door_says_what_is_wrong_with_a_query() {
    let server = Server::start(None);
    let answer = ask(
        server.port,
        "POST",
        "/query",
        Some(r#"{"sql":"SELECT * FROM nope"}"#),
    );
    assert!(
        answer["error"]
            .as_str()
            .unwrap_or_default()
            .contains("nope"),
        "the error names the table: {answer}"
    );
}

#[test]
fn the_http_door_lints_a_query() {
    let server = Server::start(None);
    let answer = ask(server.port, "POST", "/lint", Some(r#"{"sql":"SELECT 1"}"#));
    assert_eq!(answer["findings"].as_array().map(Vec::len), Some(0));
}

#[test]
fn the_http_door_says_there_is_no_such_route() {
    let server = Server::start(None);
    let answer = ask(server.port, "GET", "/nope", None);
    assert!(
        answer["error"]
            .as_str()
            .unwrap_or_default()
            .contains("no route for GET /nope"),
        "the error names the route: {answer}"
    );
}

#[test]
fn the_http_door_says_a_port_it_cannot_take_is_wrong() {
    // **A port that is taken** — this listener holds it for the length of the
    // test, so the server cannot have it.
    let taken = TcpListener::bind(("127.0.0.1", 0)).expect("a port is taken");
    let port = taken.local_addr().expect("the address").port();

    let output = Command::new(env!("CARGO_BIN_EXE_dudb"))
        .args(["serve", "--port", &port.to_string()])
        .output()
        .expect("dudb serve runs");
    assert!(!output.status.success(), "a port that is taken fails");
    assert!(
        !output.stderr.is_empty(),
        "the error is on stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

// ---------------------------------------------------------------- MCP

struct Mcp {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl Mcp {
    fn start() -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_dudb"))
            .arg("mcp")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("dudb mcp starts");
        let stdin = child.stdin.take().expect("stdin is piped");
        let stdout = BufReader::new(child.stdout.take().expect("stdout is piped"));
        Self {
            child,
            stdin,
            stdout,
        }
    }

    fn send(&mut self, message: &Value) {
        writeln!(self.stdin, "{message}").expect("the message is written");
        self.stdin.flush().expect("the message is flushed");
    }

    fn answer(&mut self) -> Value {
        let mut line = String::new();
        let read = self.stdout.read_line(&mut line).expect("an answer is read");
        assert!(read > 0, "the server stopped answering");
        serde_json::from_str(&line).unwrap_or_else(|_| panic!("not JSON: {line:?}"))
    }

    fn ask(&mut self, message: Value) -> Value {
        self.send(&message);
        self.answer()
    }
}

impl Drop for Mcp {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn request(id: u32, method: &str, params: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params })
}

fn call(id: u32, name: &str, arguments: Value) -> Value {
    request(
        id,
        "tools/call",
        json!({ "name": name, "arguments": arguments }),
    )
}

#[test]
fn mcp_says_which_protocol_it_speaks() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(request(1, "initialize", json!({})));
    assert_eq!(answer["id"], 1);
    assert_eq!(answer["result"]["protocolVersion"], "2024-11-05");
    assert_eq!(answer["result"]["serverInfo"]["name"], "dudb");
}

#[test]
fn mcp_answers_with_the_version_the_client_names() {
    // **It echoes what it is told** — the client says which version it speaks
    // and the server answers with that one. A client that speaks another
    // version is not told that this server does not.
    let mut mcp = Mcp::start();
    let answer = mcp.ask(request(
        1,
        "initialize",
        json!({ "protocolVersion": "1999-01-01" }),
    ));
    assert_eq!(answer["result"]["protocolVersion"], "1999-01-01");
}

#[test]
fn mcp_lists_its_three_tools() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(request(1, "tools/list", json!({})));
    let names: Vec<&str> = answer["result"]["tools"]
        .as_array()
        .expect("the tools are a list")
        .iter()
        .map(|tool| tool["name"].as_str().unwrap_or_default())
        .collect();
    assert_eq!(names, vec!["sql", "lint", "tables"]);
}

#[test]
fn mcp_runs_a_query() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(call(1, "sql", json!({ "sql": "SELECT 1 AS one" })));
    assert_eq!(answer["result"]["isError"], false);
    let text = answer["result"]["content"][0]["text"]
        .as_str()
        .expect("the answer is text");
    let parsed: Value = serde_json::from_str(text).expect("the text is JSON");
    assert_eq!(parsed["row_count"], 1);
    assert_eq!(parsed["rows"][0]["one"], 1);
}

#[test]
fn mcp_says_what_is_wrong_with_a_query() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(call(1, "sql", json!({ "sql": "SELECT * FROM nope" })));
    assert_eq!(answer["result"]["isError"], true);
    assert!(
        answer["result"]["content"][0]["text"]
            .as_str()
            .unwrap_or_default()
            .contains("nope"),
        "the error names the table: {answer}"
    );
}

#[test]
fn mcp_lints_a_query() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(call(1, "lint", json!({ "sql": "SELECT 1" })));
    let text = answer["result"]["content"][0]["text"]
        .as_str()
        .expect("the answer is text");
    let parsed: Value = serde_json::from_str(text).expect("the text is JSON");
    assert_eq!(parsed["findings"].as_array().map(Vec::len), Some(0));
}

#[test]
fn mcp_lists_the_tables() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(call(1, "tables", json!({})));
    let text = answer["result"]["content"][0]["text"]
        .as_str()
        .expect("the answer is text");
    let parsed: Value = serde_json::from_str(text).expect("the text is JSON");
    assert_eq!(parsed["tables"].as_array().map(Vec::len), Some(0));
}

#[test]
fn mcp_says_there_is_no_such_tool() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(call(1, "nope", json!({})));
    assert_eq!(answer["result"]["isError"], true);
    assert!(
        answer["result"]["content"][0]["text"]
            .as_str()
            .unwrap_or_default()
            .contains("no such tool"),
        "the error says what is wrong: {answer}"
    );
}

#[test]
fn mcp_says_there_is_no_such_method() {
    let mut mcp = Mcp::start();
    let answer = mcp.ask(request(1, "nope", json!({})));
    assert_eq!(answer["error"]["code"], -32601);
    assert!(
        answer["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .contains("nope"),
        "the error names the method: {answer}"
    );
}

#[test]
fn mcp_says_a_message_it_cannot_read_is_wrong() {
    let mut mcp = Mcp::start();
    writeln!(mcp.stdin, "this is not JSON").expect("the line is written");
    mcp.stdin.flush().expect("the line is flushed");
    let answer = mcp.answer();
    assert_eq!(answer["error"]["code"], -32700);
    assert!(answer["id"].is_null(), "there is no id to answer with");
}

#[test]
fn mcp_does_not_answer_a_notification() {
    let mut mcp = Mcp::start();
    // A notification has no id, and gets no answer: the next thing that comes
    // back has to be the answer to the ping that follows it.
    mcp.send(&json!({ "jsonrpc": "2.0", "method": "notifications/initialized" }));
    let answer = mcp.ask(request(2, "ping", json!({})));
    assert_eq!(answer["id"], 2, "the notification was not answered");
    assert!(answer["result"].is_object());
}
