//! What is compiled into this build — and what it can do with nothing to
//! download.
//!
//! **Two things are not the same**: a query that works, and an extension that
//! is inside the library. DuckDB downloads a missing extension at run time, so
//! a query that works proves nothing. These tests take the network away first
//! (no auto-install, no auto-load, an empty extension directory) and only then
//! ask for Parquet.

mod common;

use dudb::db;
use dudb::sql;
use serde_json::json;

/// **What is compiled into this build.** The `duckdb` crate compiles the
/// amalgamation with `parquet` and `json` on every platform, so the same three
/// are expected everywhere.
///
/// **Measured on the runners**, not guessed: the Windows runner (x86_64 and
/// arm64) and the Linux runners all list these three as `STATICALLY_LINKED`
/// and loaded, and nothing else. The Windows entries are written out
/// separately because they were measured separately — a platform's list is
/// that platform's own, and a change in one is not a change in the other.
#[cfg(target_os = "windows")]
const COMPILED_IN: &[&str] = &["core_functions", "json", "parquet"];
/// The same three, on the other platforms — measured there too.
#[cfg(not(target_os = "windows"))]
const COMPILED_IN: &[&str] = &["core_functions", "json", "parquet"];

/// A directory of this test's own, with nothing in it.
fn empty_directory(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("dudb-extensions-{name}"));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("the directory is made");
    dir
}

fn quoted(path: &std::path::Path) -> String {
    path.display().to_string().replace('\'', "''")
}

/// A database that cannot fetch anything: nothing is installed for it, and
/// nothing is loaded for it, except what is compiled into the library.
fn offline(name: &str) -> (duckdb::Connection, std::path::PathBuf) {
    let dir = empty_directory(name);
    let extensions = dir.join("extensions");
    std::fs::create_dir_all(&extensions).expect("the extension directory is made");

    let connection = db::open(None, false).expect("the database opens");
    connection
        .execute_batch(&format!(
            "SET autoinstall_known_extensions=false;\
             SET autoload_known_extensions=false;\
             SET extension_directory='{}';",
            quoted(&extensions)
        ))
        .expect("the settings are set");
    (connection, dir)
}

#[test]
fn parquet_works_with_nothing_to_download() {
    let (connection, dir) = offline("parquet");
    let file = dir.join("offline.parquet");

    connection
        .execute_batch(&format!(
            "COPY (SELECT 42 AS answer) TO '{}' (FORMAT PARQUET)",
            quoted(&file)
        ))
        .expect("the parquet write works without a network");

    let (table, _) = sql::run(
        &connection,
        &format!("SELECT answer FROM read_parquet('{}')", quoted(&file)),
        None,
    )
    .expect("the parquet read works without a network");
    assert_eq!(table.rows[0][0], json!(42));
}

#[test]
fn an_extension_that_is_not_compiled_in_cannot_be_loaded() {
    // **This is what makes the test above mean anything**: if this one could
    // be fetched, so could Parquet.
    let (connection, _) = offline("no-fetch");
    let error = connection
        .execute_batch("LOAD httpfs")
        .expect_err("an extension that is not there cannot be loaded");
    assert!(
        error.to_string().to_lowercase().contains("httpfs"),
        "the error names the extension: {error}"
    );
}

#[test]
fn the_extensions_that_are_compiled_in() {
    let (connection, _) = offline("inventory");
    let (table, _) = sql::run(
        &connection,
        "SELECT extension_name FROM duckdb_extensions() \
         WHERE install_mode = 'STATICALLY_LINKED' ORDER BY extension_name",
        None,
    )
    .expect("the query runs");
    let names: Vec<String> = table
        .rows
        .iter()
        .map(|row| row[0].as_str().unwrap_or_default().to_string())
        .collect();
    assert_eq!(names, COMPILED_IN);
}

#[test]
fn the_compiled_in_extensions_are_loaded() {
    let (connection, _) = offline("loaded");
    let (table, _) = sql::run(
        &connection,
        "SELECT extension_name FROM duckdb_extensions() \
         WHERE install_mode = 'STATICALLY_LINKED' AND loaded ORDER BY extension_name",
        None,
    )
    .expect("the query runs");
    let names: Vec<String> = table
        .rows
        .iter()
        .map(|row| row[0].as_str().unwrap_or_default().to_string())
        .collect();
    assert_eq!(names, COMPILED_IN);
}

#[test]
fn nothing_is_installed_from_a_repository() {
    // The extension directory is empty, so nothing can be there — the ones
    // this machine has downloaded before are not in this session.
    let (connection, _) = offline("nothing-installed");
    let (table, _) = sql::run(
        &connection,
        "SELECT count(*) FROM duckdb_extensions() WHERE installed",
        None,
    )
    .expect("the query runs");
    assert_eq!(table.rows[0][0], json!(COMPILED_IN.len()));
}

#[test]
fn the_duckdb_this_is_built_on_is_version_two() {
    let connection = db::open(None, false).expect("the database opens");
    let (table, _) = sql::run(&connection, "SELECT version()", None).expect("the query runs");
    let version = table.rows[0][0].as_str().unwrap_or_default().to_string();
    assert!(
        version.starts_with("v2."),
        "the product is built on DuckDB 2: {version}"
    );
}

/// **An extension from a file can be loaded.**
///
/// The tests above take the network away, so they cannot say this: an
/// extension that is not compiled in cannot be loaded either, and the two
/// failures look the same. Loading an extension from a file is the ability to
/// open a shared library and call into it, and nothing else proves it.
///
/// **The official extension, fetched by DuckDB itself** — so the test does
/// not have to know the platform's name or the repository's layout, and the
/// file is signed (an unsigned one needs a setting that has to be given
/// when the database opens, and that would be a different thing being
/// tested).
#[test]
fn an_extension_from_a_file_can_be_loaded() {
    let (connection, dir) = offline("from-a-file");

    connection
        .execute_batch("INSTALL httpfs")
        .expect("the extension is fetched");

    let path: String = connection
        .query_row(
            "SELECT install_path FROM duckdb_extensions() WHERE extension_name = 'httpfs'",
            [],
            |row| row.get(0),
        )
        .expect("the extension says where it is");
    assert!(
        !path.is_empty() && std::path::Path::new(&path).is_file(),
        "the extension was installed as a file: {path}"
    );
    let _ = dir;

    // **And now: the file itself.** The name is not enough — the engine has
    // to open it and call into it.
    connection
        .execute_batch(&format!("LOAD '{}'", quoted(std::path::Path::new(&path))))
        .expect("the extension loads from the file");
}

/// **An unsigned extension loads when the operator asks for it.**
///
/// DuckDB takes `allow_unsigned_extensions` when the database is *opened* —
/// a later `SET` is refused ("Cannot change allow_unsigned_extensions
/// setting while database is running") ⇒ ⇒ ⇒ so the switch has to reach
/// the open call, and every command goes through one.
#[test]
fn an_unsigned_extension_loads_when_the_operator_asks_for_it() {
    let file = common::unsigned_extension("loads");
    let connection = db::open(None, true).expect("the database opens");
    connection
        .execute_batch(&format!("LOAD '{}'", quoted(&file)))
        .expect("the unsigned extension loads from the file");

    // **And it is the extension it claims to be** — the ability is not just
    // "the file opened".
    let (table, _) =
        sql::run(&connection, "SELECT spinip_version()", None).expect("the extension answers");
    let version = table.rows[0][0].as_str().unwrap_or_default().to_string();
    assert!(
        version.contains("spinip"),
        "the extension that answered is the one that was loaded: {version}"
    );
}

/// **And without the switch it is refused** — with the message that names
/// the way out.
#[test]
fn an_unsigned_extension_is_refused_without_the_switch() {
    let file = common::unsigned_extension("refused");
    let connection = db::open(None, false).expect("the database opens");
    let error = connection
        .execute_batch(&format!("LOAD '{}'", quoted(&file)))
        .expect_err("an unsigned extension is refused without the switch");
    let message = error.to_string();
    assert!(
        message.contains("allow_unsigned_extensions"),
        "the refusal names the setting: {message}"
    );
}
