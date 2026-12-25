//! The parts a command is made of: the linter's rules, the validator's
//! records, the generator, the printers, and the way a value is printed.

use dudb::db;
use dudb::gen;
use dudb::lint;
use dudb::output::{write_table, Format, Table};
use dudb::sql;
use dudb::validate;
use serde_json::json;

fn connection() -> duckdb::Connection {
    let connection = db::open(None, false).expect("the database opens");
    connection
        .execute_batch(
            "CREATE TABLE a AS SELECT range AS id FROM range(100);\
             CREATE TABLE b AS SELECT range AS id FROM range(100);",
        )
        .expect("the tables are created");
    connection
}

fn rules(findings: &[lint::Finding]) -> Vec<&str> {
    findings.iter().map(|finding| finding.rule).collect()
}

// ---------------------------------------------------------------- lint

#[test]
fn the_linter_reports_a_join_without_an_equality() {
    let connection = connection();
    let findings = lint::lint(
        &connection,
        "SELECT * FROM a JOIN b ON a.id IS NOT DISTINCT FROM b.id",
    )
    .expect("the plan is read");
    let join = findings
        .iter()
        .find(|finding| finding.rule == "join-without-equality")
        .expect("the join is reported");
    assert_eq!(join.severity, "warning");
}

#[test]
fn the_linter_is_quiet_about_an_equality_join() {
    let connection = connection();
    let findings = lint::lint(&connection, "SELECT a.id FROM a JOIN b ON a.id = b.id")
        .expect("the plan is read");
    assert!(
        !findings.iter().any(|finding| finding.rule.contains("join")),
        "an equality join is not a finding: {findings:?}"
    );
}

#[test]
fn the_linter_reports_a_sort_that_nothing_limits() {
    let connection = connection();
    let findings =
        lint::lint(&connection, "SELECT id FROM a ORDER BY id").expect("the plan is read");
    assert!(
        rules(&findings).contains(&"sort-everything"),
        "the sort is reported: {findings:?}"
    );
}

#[test]
fn the_linter_is_quiet_about_a_sort_that_has_a_limit() {
    let connection = connection();
    let findings =
        lint::lint(&connection, "SELECT id FROM a ORDER BY id LIMIT 10").expect("the plan is read");
    assert!(
        !rules(&findings).contains(&"sort-everything"),
        "a top-n is not a sort of everything: {findings:?}"
    );
}

#[test]
fn the_linter_reports_an_exact_distinct() {
    let connection = connection();
    let findings =
        lint::lint(&connection, "SELECT count(DISTINCT id) FROM a").expect("the plan is read");
    let distinct = findings
        .iter()
        .find(|finding| finding.rule == "exact-distinct")
        .expect("the distinct is reported");
    assert_eq!(distinct.severity, "info");
}

#[test]
fn the_linter_reports_a_select_star() {
    let connection = connection();
    let findings = lint::lint(&connection, "SELECT * FROM a").expect("the plan is read");
    assert!(
        rules(&findings).contains(&"select-star"),
        "the star is reported: {findings:?}"
    );
}

#[test]
fn the_linter_says_a_query_it_cannot_explain_is_wrong() {
    let connection = connection();
    assert!(
        lint::lint(&connection, "SELECT FROM").is_err(),
        "a query that cannot be explained is an error, not a finding"
    );
}

/// **The rule that does not fire.** `full-file-read` looks for a plan node
/// called `TABLE_SCAN`; DuckDB 2.0.1 calls a file read `READ_PARQUET` (and a
/// CSV one `READ_CSV`), so nothing is reported about reading a whole file.
#[test]
fn today_a_parquet_file_is_not_reported() {
    let connection = connection();
    let dir = std::env::temp_dir().join("dudb-library-parquet");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("the directory is made");
    let file = dir.join("rows.parquet");
    connection
        .execute_batch(&format!(
            "COPY (SELECT range AS id FROM range(10)) TO '{}' (FORMAT PARQUET)",
            file.display().to_string().replace('\'', "''")
        ))
        .expect("the file is written");

    let findings = lint::lint(
        &connection,
        &format!(
            "SELECT id FROM read_parquet('{}')",
            file.display().to_string().replace('\'', "''")
        ),
    )
    .expect("the plan is read");
    assert!(
        !rules(&findings).contains(&"full-file-read"),
        "the rule the linter has for this does not fire: {findings:?}"
    );
}

/// **The rule that does not fire.** `nested-loop-join` looks for a plan node
/// called `NESTED_LOOP_JOIN`; DuckDB 2.0.1 writes `PIECEWISE_MERGE_JOIN` for a
/// range condition and `BLOCKWISE_NL_JOIN` for any other one, so neither the
/// warning nor the cartesian-product fallback is ever reached.
#[test]
fn today_an_inequality_join_is_not_reported() {
    let connection = connection();

    let range = lint::lint(&connection, "SELECT a.id FROM a JOIN b ON a.id < b.id")
        .expect("the plan is read");
    assert!(
        !rules(&range).contains(&"nested-loop-join"),
        "a range join is not reported: {range:?}"
    );

    let arbitrary = lint::lint(
        &connection,
        "SELECT a.id FROM a JOIN b ON (a.id + b.id) % 7 = 0",
    )
    .expect("the plan is read");
    assert!(
        !rules(&arbitrary).contains(&"nested-loop-join"),
        "a join on an expression is not reported: {arbitrary:?}"
    );
}

/// **The scan that is not reported.** A `LIMIT` over a sort pushes a dynamic
/// filter into the scan (`Filters: optional: Dynamic Filter (id)`), and the
/// linter takes any non-empty `Filters` for a real one — so a query that reads
/// every row reports nothing at all.
#[test]
fn today_a_dynamic_filter_hides_a_full_scan() {
    let connection = connection();
    let findings =
        lint::lint(&connection, "SELECT id FROM a ORDER BY id LIMIT 10").expect("the plan is read");
    assert!(
        !rules(&findings).contains(&"full-scan"),
        "the scan is not reported: {findings:?}"
    );
}

// ---------------------------------------------------------------- validate

#[test]
fn a_query_needs_a_blank_line_before_its_rows() {
    let connection = connection();

    let with = "query I\nSELECT 1;\n\n----\n1\n";
    let outcomes = validate::run_text(&connection, with).expect("the tests run");
    assert_eq!(outcomes.len(), 1);
    assert!(outcomes[0].ok, "{outcomes:?}");

    // **Without the blank line** the SQL block runs on into the `----` and
    // the rows, and DuckDB is asked to parse them as SQL.
    let without = "query I\nSELECT 1;\n----\n1\n";
    let outcomes = validate::run_text(&connection, without).expect("the tests run");
    assert_eq!(outcomes.len(), 1);
    assert!(!outcomes[0].ok, "the shape without the blank line fails");
}

#[test]
fn the_validator_sorts_the_rows_when_it_is_told_to() {
    let connection = connection();
    let text = "\
query IT rowsort
SELECT a, b FROM (VALUES (2, 'two'), (1, 'one')) AS v(a, b);

----
1\tone
2\ttwo
";
    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert!(outcomes.iter().all(|outcome| outcome.ok), "{outcomes:?}");
}

#[test]
fn the_validator_sorts_the_values_in_a_row_when_it_is_told_to() {
    let connection = connection();
    let text = "\
query II valuesort
SELECT 2, 1;

----
1\t2
";
    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert!(outcomes.iter().all(|outcome| outcome.ok), "{outcomes:?}");
}

#[test]
fn the_validator_checks_the_text_of_an_error() {
    let connection = connection();

    let matching = "statement error Table with name nope does not exist\nSELECT * FROM nope;\n";
    let outcomes = validate::run_text(&connection, matching).expect("the tests run");
    assert!(outcomes[0].ok, "{outcomes:?}");

    let other = "statement error something else entirely\nSELECT * FROM nope;\n";
    let outcomes = validate::run_text(&connection, other).expect("the tests run");
    assert!(!outcomes[0].ok, "{outcomes:?}");
    assert!(
        outcomes[0]
            .message
            .contains("not the one that was expected"),
        "{}",
        outcomes[0].message
    );
}

#[test]
fn the_validator_counts_the_rows_it_did_not_get() {
    let connection = connection();
    let text = "query I\nSELECT 1;\n\n----\n1\n2\n";
    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert!(!outcomes[0].ok);
    assert!(
        outcomes[0]
            .message
            .contains("returned 1 rows, but 2 were expected"),
        "{}",
        outcomes[0].message
    );
}

#[test]
fn the_validator_counts_the_values_in_a_row() {
    let connection = connection();
    let text = "query I\nSELECT 1, 2;\n\n----\n1\n";
    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert!(!outcomes[0].ok);
    assert!(
        outcomes[0]
            .message
            .contains("row 0 has 2 values, but 1 were expected"),
        "{}",
        outcomes[0].message
    );
}

#[test]
fn the_validator_skips_what_it_does_not_support() {
    let connection = connection();
    let text = "# a comment\n\nskip\n\n";
    let outcomes = validate::run_text(&connection, text).expect("the tests run");
    assert_eq!(outcomes.len(), 1, "the comment is not a test: {outcomes:?}");
    assert!(outcomes[0].ok);
    assert!(outcomes[0].message.contains("skipped"));
}

// ---------------------------------------------------------------- gen

const SCRIPT: &str = "\
columns = { id = \"BIGINT\", country = \"VARCHAR\" }

for i = 1, 3 do
  emit { id = i, country = \"US\" }
end
";

#[test]
fn the_generator_makes_the_same_rows_every_time() {
    // **A fixture** — the generator's output is what other tools read, so the
    // same script has to make the same table.
    let first = db::open(None, false).expect("the database opens");
    let second = db::open(None, false).expect("the database opens");
    gen::generate(&first, SCRIPT, "made").expect("the script runs");
    gen::generate(&second, SCRIPT, "made").expect("the script runs");

    let (left, _) =
        sql::run(&first, "SELECT * FROM made ORDER BY id", None).expect("the query runs");
    let (right, _) =
        sql::run(&second, "SELECT * FROM made ORDER BY id", None).expect("the query runs");
    assert_eq!(left.rows, right.rows);
}

#[test]
fn the_generator_keeps_the_order_of_a_list_of_columns() {
    let connection = connection();
    let script = "\
columns = { { name = \"id\", type = \"BIGINT\" }, { name = \"country\", type = \"VARCHAR\" } }
emit { id = 1, country = \"US\" }
";
    let generated = gen::generate(&connection, script, "listed").expect("the script runs");
    assert_eq!(
        generated.columns,
        vec![
            ("id".to_string(), "BIGINT".to_string()),
            ("country".to_string(), "VARCHAR".to_string()),
        ]
    );
}

#[test]
fn the_generator_sorts_the_columns_of_a_map() {
    let connection = connection();
    let generated = gen::generate(&connection, SCRIPT, "mapped").expect("the script runs");
    assert_eq!(
        generated.columns,
        vec![
            ("country".to_string(), "VARCHAR".to_string()),
            ("id".to_string(), "BIGINT".to_string()),
        ]
    );
}

#[test]
fn the_generator_writes_null_where_a_row_has_no_value() {
    let connection = connection();
    let script = "\
columns = { id = \"BIGINT\", country = \"VARCHAR\" }
emit { id = 1, country = \"US\" }
emit { id = 2 }
";
    gen::generate(&connection, script, "holes").expect("the script runs");
    let (table, _) = sql::run(&connection, "SELECT country FROM holes ORDER BY id", None)
        .expect("the query runs");
    assert_eq!(table.rows[0][0], json!("US"));
    assert_eq!(table.rows[1][0], json!(null));
}

#[test]
fn the_generator_writes_an_object_as_its_text() {
    let connection = connection();
    let script = "emit { id = 1, meta = { a = 1 } }";
    let generated = gen::generate(&connection, script, "nested").expect("the script runs");
    assert_eq!(
        generated.columns,
        vec![
            ("id".to_string(), "BIGINT".to_string()),
            ("meta".to_string(), "VARCHAR".to_string()),
        ]
    );
    let (table, _) =
        sql::run(&connection, "SELECT meta FROM nested", None).expect("the query runs");
    assert_eq!(table.rows[0][0], json!("{\"a\":1}"));
}

#[test]
fn the_generator_says_a_script_that_fails_is_wrong() {
    let connection = connection();
    assert!(
        gen::generate(&connection, "error('the script gives up')", "failed").is_err(),
        "a script that fails is an error"
    );
}

#[test]
fn the_generator_says_a_script_that_emits_nothing_is_wrong() {
    let connection = connection();
    let error = gen::generate(&connection, "local x = 1", "empty")
        .expect_err("a script that emits nothing is an error");
    assert!(error.to_string().contains("emitted no rows"), "{error}");
}

// ---------------------------------------------------------------- output

fn table(columns: &[&str], rows: Vec<Vec<serde_json::Value>>) -> Table {
    let mut table = Table::new(columns.iter().map(|name| name.to_string()).collect());
    for row in rows {
        table.push(row);
    }
    table
}

fn printed(table: &Table, format: Format) -> String {
    let mut out = Vec::new();
    write_table(&mut out, table, format).expect("the table is written");
    String::from_utf8(out).expect("utf8")
}

#[test]
fn csv_quotes_a_cell_that_has_a_comma_a_quote_or_a_newline() {
    let table = table(
        &["a", "b", "c"],
        vec![vec![
            json!("x,y"),
            json!("he said \"hi\""),
            json!("two\nlines"),
        ]],
    );
    assert_eq!(
        printed(&table, Format::Csv),
        "a,b,c\n\"x,y\",\"he said \"\"hi\"\"\",\"two\nlines\"\n"
    );
}

#[test]
fn jsonl_prints_one_object_per_line() {
    let table = table(&["a"], vec![vec![json!(1)], vec![json!(2)]]);
    assert_eq!(printed(&table, Format::Jsonl), "{\"a\":1}\n{\"a\":2}\n");
}

#[test]
fn the_aligned_table_lines_the_columns_up() {
    let table = table(
        &["one", "two"],
        vec![vec![json!(1), json!("a")], vec![json!(null), json!("bb")]],
    );
    // **The widest cell sets the width** — `NULL` is wider than the column's
    // name, so every row is padded to four.
    assert_eq!(
        printed(&table, Format::Table),
        "one   two\n1     a\nNULL  bb\n"
    );
}

#[test]
fn json_prints_the_rows_as_objects() {
    let table = table(&["a", "b"], vec![vec![json!(1), json!("x")]]);
    let text = printed(&table, Format::Json);
    let parsed: serde_json::Value = serde_json::from_str(&text).expect("valid JSON");
    assert_eq!(parsed[0]["a"], 1);
    assert_eq!(parsed[0]["b"], "x");
}

// ---------------------------------------------------------------- values

/// The value the query answers with, as dudb prints it.
fn value(query: &str) -> serde_json::Value {
    let connection = db::open(None, false).expect("the database opens");
    let (table, _) = sql::run(&connection, query, None).expect("the query runs");
    table.rows[0][0].clone()
}

#[test]
fn a_date_is_printed_as_a_date() {
    assert_eq!(value("SELECT DATE '1970-01-01'"), json!("1970-01-01"));
    assert_eq!(value("SELECT DATE '2017-07-14'"), json!("2017-07-14"));
}

#[test]
fn a_timestamp_is_printed_in_utc() {
    assert_eq!(
        value("SELECT TIMESTAMP '2017-07-14 02:40:00'"),
        json!("2017-07-14T02:40:00.000000Z")
    );
}

#[test]
fn a_time_is_printed_as_a_time() {
    assert_eq!(value("SELECT TIME '01:02:03'"), json!("01:02:03.000000"));
}

#[test]
fn a_decimal_that_fits_a_double_is_a_number() {
    assert_eq!(value("SELECT 1.5::DECIMAL(10, 2)"), json!(1.5));
}

#[test]
fn a_blob_is_printed_as_hex() {
    assert_eq!(value("SELECT '\\x01\\x02'::BLOB"), json!("0102"));
}

#[test]
fn a_list_a_struct_and_a_map_are_printed_as_json() {
    assert_eq!(value("SELECT [1, 2]"), json!([1, 2]));
    assert_eq!(value("SELECT {'a': 1}"), json!({"a": 1}));
    assert_eq!(value("SELECT MAP{'a': 1}"), json!({"a": 1}));
}

#[test]
fn an_interval_is_printed_as_its_three_parts() {
    assert_eq!(
        value("SELECT INTERVAL 1 MONTH"),
        json!("1 months 0 days 0 nanos")
    );
}

#[test]
fn a_huge_integer_that_does_not_fit_stays_text() {
    assert_eq!(
        value("SELECT 170141183460469231731687303715884105727::HUGEINT"),
        json!("170141183460469231731687303715884105727")
    );
}

#[test]
fn null_stays_null() {
    assert_eq!(value("SELECT NULL"), json!(null));
}
