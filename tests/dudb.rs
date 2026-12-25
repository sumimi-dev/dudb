//! End-to-end tests: the six things `dudb` does, and the JSON they answer in.

use dudb::db;
use dudb::gen;
use dudb::lint;
use dudb::sql;
use dudb::validate;

fn connection() -> duckdb::Connection {
    let connection = db::open(None, false).expect("the database opens");
    connection
        .execute_batch("CREATE TABLE a AS SELECT range AS id FROM range(100);")
        .expect("the table is created");
    connection
}

#[test]
fn a_query_keeps_the_types_of_its_values() {
    let connection = connection();
    let (table, _) = sql::run(
        &connection,
        "SELECT 1 AS one, 'two' AS two, 3.5 AS three",
        None,
    )
    .expect("the query runs");

    assert_eq!(table.columns, vec!["one", "two", "three"]);
    assert_eq!(table.rows[0][0], serde_json::json!(1));
    assert_eq!(table.rows[0][1], serde_json::json!("two"));
    assert_eq!(table.rows[0][2], serde_json::json!(3.5));
}

#[test]
fn a_query_can_be_stopped_early() {
    let connection = connection();
    let (table, _) =
        sql::run(&connection, "SELECT range FROM range(100)", Some(3)).expect("the query runs");
    assert_eq!(table.rows.len(), 3);
}

#[test]
fn the_linter_finds_the_cartesian_product() {
    let connection = connection();
    let findings = lint::lint(&connection, "SELECT * FROM a, a AS b").expect("the plan is read");

    let product = findings
        .iter()
        .find(|finding| finding.rule == "cartesian-product")
        .expect("the cartesian product is found");
    assert_eq!(product.severity, "error");
}

#[test]
fn the_linter_finds_the_full_scan() {
    let connection = connection();
    let findings = lint::lint(&connection, "SELECT id FROM a").expect("the plan is read");

    let scan = findings
        .iter()
        .find(|finding| finding.rule == "full-scan")
        .expect("the full scan is found");
    assert_eq!(scan.severity, "warning");
    assert!(
        scan.message.contains('a'),
        "the table is named: {}",
        scan.message
    );
}

#[test]
fn the_linter_is_quiet_about_a_filtered_scan() {
    let connection = connection();
    let findings =
        lint::lint(&connection, "SELECT id FROM a WHERE id > 5").expect("the plan is read");
    assert!(
        !findings.iter().any(|finding| finding.rule == "full-scan"),
        "a scan with a filter is not a full scan: {findings:?}"
    );
}

#[test]
fn the_validator_runs_the_tests_in_a_file() {
    let connection = connection();
    let text = "\
statement ok
CREATE TABLE t (a INT, b TEXT);

statement error
SELECT * FROM nope;

query IT rowsort
SELECT a, b FROM (VALUES (1, 'one'), (2, 'two')) AS v(a, b);

----
1\tone
2\ttwo
";

    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert_eq!(outcomes.len(), 3);
    assert!(outcomes.iter().all(|outcome| outcome.ok), "{outcomes:?}");
}

#[test]
fn the_validator_says_what_went_wrong() {
    let connection = connection();
    let text = "\
query I
SELECT 1;

----
2
";

    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert_eq!(outcomes.len(), 1);
    assert!(!outcomes[0].ok);
    assert!(
        outcomes[0].message.contains("expected 2"),
        "{}",
        outcomes[0].message
    );
}

#[test]
fn the_generator_makes_the_rows_the_script_emits() {
    let connection = connection();
    let script = "\
columns = { id = \"BIGINT\", country = \"VARCHAR\" }

for i = 1, 10 do
  emit { id = i, country = \"US\" }
end
";

    let generated = gen::generate(&connection, script, "made").expect("the script runs");
    assert_eq!(generated.rows, 10);
    assert_eq!(generated.columns.len(), 2);

    let (table, _) =
        sql::run(&connection, "SELECT count(*) AS n FROM made", None).expect("the query runs");
    assert_eq!(table.rows[0][0], serde_json::json!(10));
}

#[test]
fn the_generator_works_out_the_columns_by_itself() {
    let connection = connection();
    let script = "emit { id = 1, score = 1.5, ok = true }";

    let generated = gen::generate(&connection, script, "guessed").expect("the script runs");
    assert_eq!(
        generated.columns,
        vec![
            ("id".to_string(), "BIGINT".to_string()),
            ("ok".to_string(), "BOOLEAN".to_string()),
            ("score".to_string(), "DOUBLE".to_string()),
        ]
    );
}

#[test]
fn the_command_line_answers_in_json() {
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_dudb"))
        .args(["--json", "sql", "SELECT 1 AS one"])
        .output()
        .expect("the command runs");
    assert!(output.status.success(), "the command failed");
    let text = String::from_utf8(output.stdout).expect("utf8");
    let parsed: serde_json::Value = serde_json::from_str(&text).expect("valid JSON");
    assert_eq!(parsed["rows"][0]["one"], 1);
    assert_eq!(parsed["row_count"], 1);
}

#[test]
fn the_command_line_prints_a_table() {
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_dudb"))
        .args(["sql", "SELECT 1 AS one, 'two' AS two"])
        .output()
        .expect("the command runs");
    assert!(output.status.success(), "the command failed");
    let text = String::from_utf8(output.stdout).expect("utf8");
    assert!(text.contains("one"), "the table names the column: {text}");
    assert!(text.contains("two"), "the table names the column: {text}");
}
