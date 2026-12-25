//! The commands, each with the way it works and the way it fails.
//!
//! Every command is run the way a program runs it: as a process, with its
//! exit code, its stdout and its stderr.

mod common;

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn dudb(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_dudb"))
        .args(args)
        .output()
        .expect("dudb runs")
}

fn stdout(output: &Output) -> String {
    String::from_utf8(output.stdout.clone()).expect("utf8 on stdout")
}

fn stderr(output: &Output) -> String {
    String::from_utf8(output.stderr.clone()).expect("utf8 on stderr")
}

/// A directory of this test's own, so that two tests never share a file.
fn workspace(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("dudb-command-{name}"));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("the directory is made");
    dir
}

fn text(path: &Path) -> String {
    path.display().to_string()
}

// ---------------------------------------------------------------- sql

#[test]
fn sql_prints_csv() {
    let output = dudb(&["sql", "--format", "csv", "SELECT 1 AS one, 'two' AS two"]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert_eq!(stdout(&output), "one,two\n1,two\n");
}

#[test]
fn sql_prints_one_object_per_line() {
    let output = dudb(&[
        "sql",
        "--format",
        "jsonl",
        "SELECT range AS n FROM range(2)",
    ]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert_eq!(stdout(&output), "{\"n\":0}\n{\"n\":1}\n");
}

#[test]
fn sql_stops_at_the_limit() {
    let output = dudb(&[
        "--json",
        "sql",
        "--limit",
        "2",
        "SELECT range AS n FROM range(10)",
    ]);
    assert!(output.status.success(), "{}", stderr(&output));
    let parsed: serde_json::Value = serde_json::from_str(&stdout(&output)).expect("valid JSON");
    assert_eq!(parsed["row_count"], 2);
    assert_eq!(parsed["rows"][1]["n"], 1);
}

#[test]
fn sql_says_what_is_wrong_with_the_query() {
    let output = dudb(&["sql", "SELECT * FROM nope"]);
    assert!(
        !output.status.success(),
        "a query on a table that is not there fails"
    );
    assert!(
        stderr(&output).contains("nope"),
        "the error names the table: {}",
        stderr(&output)
    );
}

#[test]
fn sql_needs_a_query() {
    let output = dudb(&["sql"]);
    assert!(
        !output.status.success(),
        "a command without its argument fails"
    );
    assert!(
        stderr(&output).contains("Usage"),
        "it says how it is used: {}",
        stderr(&output)
    );
}

// ---------------------------------------------------------------- lint

#[test]
fn lint_is_quiet_about_a_query_that_costs_nothing() {
    let output = dudb(&["lint", "SELECT 1"]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert_eq!(stdout(&output), "nothing to complain about\n");
}

#[test]
fn lint_warns_and_still_succeeds() {
    let dir = workspace("lint-warning");
    let database = dir.join("test.db");
    assert!(dudb(&[
        "--db",
        &text(&database),
        "sql",
        "CREATE TABLE a AS SELECT range AS id FROM range(100)"
    ])
    .status
    .success());

    let output = dudb(&["--db", &text(&database), "lint", "SELECT id FROM a"]);
    assert!(
        output.status.success(),
        "a warning does not fail the command"
    );
    assert!(
        stdout(&output).contains("full-scan"),
        "the scan is named: {}",
        stdout(&output)
    );
}

#[test]
fn lint_fails_on_an_error() {
    let dir = workspace("lint-error");
    let database = dir.join("test.db");
    assert!(dudb(&[
        "--db",
        &text(&database),
        "sql",
        "CREATE TABLE a AS SELECT range AS id FROM range(100)"
    ])
    .status
    .success());

    let output = dudb(&["--db", &text(&database), "lint", "SELECT * FROM a, a AS b"]);
    assert!(
        !output.status.success(),
        "a cartesian product fails the command"
    );
    assert!(
        stdout(&output).contains("cartesian-product"),
        "the rule is named: {}",
        stdout(&output)
    );
}

#[test]
fn lint_answers_in_json() {
    let output = dudb(&["--json", "lint", "SELECT 1"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let parsed: serde_json::Value = serde_json::from_str(&stdout(&output)).expect("valid JSON");
    assert_eq!(parsed["findings"].as_array().map(Vec::len), Some(0));
}

#[test]
fn lint_says_what_is_wrong_with_the_query() {
    let output = dudb(&["lint", "SELECT FROM"]);
    assert!(
        !output.status.success(),
        "a query that cannot be explained fails"
    );
    assert!(
        !stderr(&output).is_empty(),
        "the error is on stderr: {}",
        stderr(&output)
    );
}

// ---------------------------------------------------------------- validate

/// A file in the shape the runner reads: the SQL, a blank line, the `----`,
/// and the rows that are expected.
fn test_file(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, body).expect("the file is written");
    path
}

#[test]
fn validate_passes_a_file_whose_tests_hold() {
    let dir = workspace("validate-ok");
    let file = test_file(
        &dir,
        "ok.test",
        "statement ok\nCREATE TABLE t (a INT);\n\nquery I\nSELECT 1;\n\n----\n1\n",
    );

    let output = dudb(&["validate", &text(&file)]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert!(stdout(&output).contains("ok"), "{}", stdout(&output));
    assert!(!stdout(&output).contains("FAIL"), "{}", stdout(&output));
}

#[test]
fn validate_fails_a_file_whose_test_does_not_hold() {
    let dir = workspace("validate-fail");
    let file = test_file(&dir, "bad.test", "query I\nSELECT 1;\n\n----\n2\n");

    let output = dudb(&["validate", &text(&file)]);
    assert!(!output.status.success(), "a test that does not hold fails");
    assert!(
        stderr(&output).contains("1 test(s) failed"),
        "it counts the failures: {}",
        stderr(&output)
    );
}

#[test]
fn validate_says_which_file_it_cannot_read() {
    let dir = workspace("validate-missing");
    let file = dir.join("not-there.test");

    let output = dudb(&["validate", &text(&file)]);
    assert!(!output.status.success(), "a file that is not there fails");
    assert!(
        stderr(&output).contains("read"),
        "the error says it could not read it: {}",
        stderr(&output)
    );
}

#[test]
fn validate_skips_a_record_it_does_not_support() {
    let dir = workspace("validate-skip");
    let file = test_file(&dir, "skip.test", "skip\n\n");

    let output = dudb(&["validate", &text(&file)]);
    assert!(
        output.status.success(),
        "an unsupported record is not a failure"
    );
    assert!(
        stdout(&output).contains("skipped"),
        "it says the record was skipped: {}",
        stdout(&output)
    );
}

// ---------------------------------------------------------------- gen

const SCRIPT: &str = "\
columns = { id = \"BIGINT\", country = \"VARCHAR\" }

for i = 1, 5 do
  emit { id = i, country = \"US\" }
end
";

#[test]
fn gen_puts_the_rows_in_a_table() {
    let dir = workspace("gen-table");
    let script = dir.join("rows.lua");
    std::fs::write(&script, SCRIPT).expect("the script is written");

    let output = dudb(&["--json", "gen", &text(&script), "--table", "made"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let parsed: serde_json::Value = serde_json::from_str(&stdout(&output)).expect("valid JSON");
    assert_eq!(parsed["table"], "made");
    assert_eq!(parsed["rows"], 5);
    // A map of columns is sorted by name.
    assert_eq!(parsed["columns"][0]["name"], "country");
    assert_eq!(parsed["columns"][1]["name"], "id");
}

#[test]
fn gen_writes_a_file_in_the_format_its_extension_says() {
    let dir = workspace("gen-out");
    let script = dir.join("rows.lua");
    std::fs::write(&script, SCRIPT).expect("the script is written");
    let out = dir.join("rows.csv");

    let output = dudb(&["gen", &text(&script), "--out", &text(&out)]);
    assert!(output.status.success(), "{}", stderr(&output));
    // **DuckDB wrote this file, not dudb** — so the line ending is whatever
    // DuckDB writes on this platform, and the expectation is about the cells.
    let written = std::fs::read_to_string(&out)
        .expect("the file is there")
        .replace("\r\n", "\n");
    assert!(
        written.starts_with("country,id\n"),
        "the header is the sorted columns: {written}"
    );
    assert_eq!(written.lines().count(), 6, "the header and five rows");
}

#[test]
fn gen_says_a_script_that_emits_nothing_is_wrong() {
    let dir = workspace("gen-empty");
    let script = dir.join("nothing.lua");
    std::fs::write(&script, "local x = 1\n").expect("the script is written");

    let output = dudb(&["gen", &text(&script)]);
    assert!(
        !output.status.success(),
        "a script that emits nothing fails"
    );
    assert!(
        stderr(&output).contains("emitted no rows"),
        "the error says what happened: {}",
        stderr(&output)
    );
}

#[test]
fn gen_says_which_script_it_cannot_read() {
    let dir = workspace("gen-missing");
    let script = dir.join("not-there.lua");

    let output = dudb(&["gen", &text(&script)]);
    assert!(!output.status.success(), "a script that is not there fails");
    assert!(
        stderr(&output).contains("read"),
        "the error says it could not read it: {}",
        stderr(&output)
    );
}

#[test]
fn gen_says_where_it_cannot_write() {
    let dir = workspace("gen-unwritable");
    let script = dir.join("rows.lua");
    std::fs::write(&script, SCRIPT).expect("the script is written");
    let out = dir.join("no-such-directory").join("rows.csv");

    let output = dudb(&["gen", &text(&script), "--out", &text(&out)]);
    assert!(
        !output.status.success(),
        "a file in a directory that is not there fails"
    );
    assert!(
        !stderr(&output).is_empty(),
        "the error is on stderr: {}",
        stderr(&output)
    );
}

// ---------------------------------------------------------------- ext

#[test]
fn ext_lists_what_is_there() {
    let output = dudb(&["ext", "list"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let printed = stdout(&output);
    assert!(
        printed.contains("parquet"),
        "the parquet extension is listed: {printed}"
    );
    assert!(
        printed.contains("loaded=") && printed.contains("installed="),
        "every line says what it is: {printed}"
    );
}

#[test]
fn ext_says_an_extension_that_does_not_exist_is_wrong() {
    let output = dudb(&["ext", "install", "there-is-no-such-extension"]);
    assert!(
        !output.status.success(),
        "an extension that does not exist fails"
    );
    assert!(
        !stderr(&output).is_empty(),
        "the error is on stderr: {}",
        stderr(&output)
    );
}

#[test]
fn ext_installs_one_that_is_not_in_the_build() {
    // **The one that is not compiled in** — it comes from DuckDB's
    // repository, so this needs a network. `ext install` is the command
    // whose whole point is that.
    let output = dudb(&["ext", "install", "httpfs"]);
    assert!(output.status.success(), "{}", stderr(&output));
    assert!(
        stdout(&output).contains("httpfs installed and loaded"),
        "it says what it did: {}",
        stdout(&output)
    );
}

// ---------------------------------------------------------------- info

#[test]
fn info_says_what_this_build_is() {
    let output = dudb(&["--json", "info"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let parsed: serde_json::Value = serde_json::from_str(&stdout(&output)).expect("valid JSON");
    assert_eq!(parsed["name"], "dudb");
    assert_eq!(parsed["version"], env!("CARGO_PKG_VERSION"));
    assert!(
        parsed["duckdb"]
            .as_str()
            .unwrap_or_default()
            .starts_with("v"),
        "the DuckDB version is there: {}",
        stdout(&output)
    );
    assert!(parsed["database"].is_null(), "no database was asked for");
}

#[test]
fn info_says_which_database_it_cannot_open() {
    let dir = workspace("info-unopenable");
    let database = dir.join("no-such-directory").join("test.db");

    let output = dudb(&["--db", &text(&database), "info"]);
    assert!(
        !output.status.success(),
        "a database in a directory that is not there fails"
    );
    assert!(
        !stderr(&output).is_empty(),
        "the error is on stderr: {}",
        stderr(&output)
    );
}

// ---------------------------------------------------------------- extensions

/// **The refusal names the way out.**
///
/// DuckDB's own message says that unsigned extensions are disabled by
/// configuration, and it does not say how to turn that on ⇒ ⇒ ⇒ so dudb
/// says it ⇒ ⇒ ⇒ an operator who named a file on their own disk should not
/// have to read the source to find out.
#[test]
fn the_refusal_of_an_unsigned_extension_names_the_way_out() {
    let file = common::unsigned_extension("cli-refusal");
    let path = text(&file);

    let output = dudb(&["sql", &format!("LOAD '{path}'")]);
    assert!(
        !output.status.success(),
        "the extension is refused without the switch"
    );
    let message = stderr(&output);
    assert!(
        message.contains("allow_unsigned_extensions"),
        "the refusal names the setting: {message}"
    );
    assert!(
        message.contains("--allow-unsigned-extensions"),
        "the refusal names the flag: {message}"
    );

    // **And with the switch it loads.**
    let output = dudb(&[
        "--allow-unsigned-extensions",
        "sql",
        &format!("LOAD '{path}'"),
    ]);
    assert!(
        output.status.success(),
        "the extension loads when the operator asks for it: {}",
        stderr(&output)
    );
}
