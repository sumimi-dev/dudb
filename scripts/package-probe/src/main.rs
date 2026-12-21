//! Links a published DuckDB package the way a product does, and checks what
//! is inside it.
//!
//! **Nothing can be downloaded here**: no auto-install, no auto-load, and an
//! empty extension directory. A query that works on a machine with a network
//! says nothing about the library — DuckDB fetches the extension it is
//! missing, and then the query works.

use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use duckdb::Connection;

fn main() -> Result<()> {
    let dir = PathBuf::from(
        std::env::var("PROBE_PACKAGE_DIR")
            .context("the build script did not say where the package is")?,
    );
    println!("the package: {}", dir.display());

    // **Two directories, both empty** — one for extensions (so that nothing
    // can be loaded from it) and one for the files this writes.
    let root = std::env::temp_dir().join(format!("dudb-package-probe-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let extensions = root.join("extensions");
    let files = root.join("files");
    std::fs::create_dir_all(&extensions)?;
    std::fs::create_dir_all(&files)?;

    let connection = Connection::open_in_memory()?;
    connection.execute_batch(&format!(
        "SET autoinstall_known_extensions=false;\
         SET autoload_known_extensions=false;\
         SET extension_directory='{}';",
        quoted(&extensions)
    ))?;

    // **The version** — the package says which DuckDB it was compiled from,
    // and the library has to be that one.
    let running: String = connection.query_row("SELECT version()", [], |row| row.get(0))?;
    let claimed = read_lines(&dir.join("version.txt"))
        .first()
        .cloned()
        .unwrap_or_default();
    if running.trim_start_matches('v') != claimed {
        bail!("the package says {claimed}, the library says {running}");
    }

    // **What is inside** — the package's own list against what the library
    // says is compiled into it. The list is the package's claim; this is the
    // library answering for itself.
    let mut claimed = read_lines(&dir.join("features.txt"));
    claimed.sort();

    let mut statement = connection.prepare(
        "SELECT extension_name, loaded FROM duckdb_extensions() \
         WHERE install_mode = 'STATICALLY_LINKED' ORDER BY extension_name",
    )?;
    let mut rows = statement.query([])?;
    let mut inside: Vec<String> = Vec::new();
    while let Some(row) = rows.next()? {
        let name: String = row.get(0)?;
        let loaded: bool = row.get(1)?;
        if !loaded {
            bail!("{name} is compiled in, but it is not loaded");
        }
        inside.push(name);
    }
    if inside != claimed {
        bail!("the package says it has {claimed:?}, the library has {inside:?}");
    }

    // **Parquet, with nothing to download** — the product's cold tier is
    // written in it, so a package without it is not one the product can use.
    if !inside.iter().any(|name| name == "parquet") {
        bail!("the package has no parquet in it — the product's cold tier needs it");
    }
    let file = files.join("probe.parquet");
    connection.execute_batch(&format!(
        "COPY (SELECT 42 AS answer) TO '{}' (FORMAT PARQUET)",
        quoted(&file)
    ))?;
    let answer: i64 = connection.query_row(
        &format!("SELECT answer FROM read_parquet('{}')", quoted(&file)),
        [],
        |row| row.get(0),
    )?;
    if answer != 42 {
        bail!("the file says {answer}, not 42");
    }

    // **What makes the test above mean anything** — an extension that is not
    // in the package cannot be loaded either, so nothing was fetched.
    if !inside.iter().any(|name| name == "httpfs") {
        let error = connection
            .execute_batch("LOAD httpfs")
            .expect_err("httpfs is not in the package, and nothing can be downloaded");
        println!("httpfs cannot be loaded, as it should be: {error}");
    }

    let _ = std::fs::remove_dir_all(&root);
    println!(
        "the package works from Rust: duckdb {running}, compiled in: {}",
        inside.join(", ")
    );
    Ok(())
}

/// The lines of a file that is not there, or that is empty.
fn read_lines(path: &Path) -> Vec<String> {
    std::fs::read_to_string(path)
        .unwrap_or_default()
        .lines()
        .map(|line| line.trim().to_string())
        .filter(|line| !line.is_empty())
        .collect()
}

/// A path as SQL wants it.
fn quoted(path: &Path) -> String {
    path.display().to_string().replace('\'', "''")
}
