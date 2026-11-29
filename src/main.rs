//! dudb — the DuckDB distribution for AI agents.

use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};

use dudb::db;
use dudb::gen;
use dudb::lint;
use dudb::mcp;
use dudb::output::{write_table, Format};
use dudb::serve;
use dudb::sql;
use dudb::validate;

#[derive(Parser, Debug)]
#[command(
    name = "dudb",
    version,
    about = "A DuckDB distribution for AI agents",
    long_about = "DuckDB, with the parts an agent needs: a query linter, a \
sqllogictest runner, a Lua data generator, an HTTP door, and an MCP server.\n\n\
Every command is non-interactive, and every command has a JSON form: pass \
--json and the result is one object on stdout, ready to be read by a program."
)]
struct Cli {
    /// The database file. Without it, the database lives in memory.
    #[arg(long, global = true)]
    db: Option<PathBuf>,

    /// Print JSON instead of a human table.
    #[arg(long, global = true)]
    json: bool,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Run a query and print the rows.
    Sql {
        /// The SQL to run.
        query: String,
        /// How to print the rows.
        #[arg(long, value_enum, default_value_t = Format::Table)]
        format: Format,
        /// Stop after this many rows.
        #[arg(long)]
        limit: Option<usize>,
    },

    /// Look at a query's plan and report what is expensive about it.
    Lint {
        /// The SQL to look at.
        query: String,
    },

    /// Run sqllogictest files.
    Validate {
        /// The test files.
        files: Vec<PathBuf>,
    },

    /// Generate data with a Lua script.
    Gen {
        /// The Lua script.
        script: PathBuf,
        /// Where to write the rows. The format follows the extension.
        #[arg(long)]
        out: Option<PathBuf>,
        /// The table to put the rows in.
        #[arg(long, default_value = "generated")]
        table: String,
    },

    /// Serve the database over HTTP, as JSON.
    Serve {
        /// The address to listen on.
        #[arg(long, default_value = "127.0.0.1")]
        host: String,
        /// The port to listen on.
        #[arg(long, default_value_t = 8787)]
        port: u16,
    },

    /// Speak MCP over stdin and stdout.
    Mcp,

    /// Manage DuckDB extensions.
    Ext {
        #[command(subcommand)]
        action: ExtAction,
    },

    /// What this build is.
    Info,
}

#[derive(Subcommand, Debug)]
enum ExtAction {
    /// Install an extension and load it.
    Install {
        /// The extension's name, for example `httpfs`.
        name: String,
    },
    /// List the extensions that are installed.
    List,
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let mut out = std::io::stdout().lock();

    match cli.command {
        Command::Sql {
            query,
            format,
            limit,
        } => {
            let connection = db::open(cli.db.as_deref())?;
            let (table, elapsed) = sql::run(&connection, &query, limit)?;
            if cli.json {
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "columns": table.columns,
                        "rows": table.objects(),
                        "row_count": table.rows.len(),
                        "elapsed_ms": elapsed,
                    }))?
                )?;
            } else {
                write_table(&mut out, &table, format)?;
                eprintln!("{elapsed:.1} ms · {} rows", table.rows.len());
            }
        }
        Command::Lint { query } => {
            let connection = db::open(cli.db.as_deref())?;
            let findings = lint::lint(&connection, &query)?;
            if cli.json {
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "findings": findings
                            .iter()
                            .map(|finding| finding.to_json())
                            .collect::<Vec<_>>(),
                    }))?
                )?;
            } else if findings.is_empty() {
                writeln!(out, "nothing to complain about")?;
            } else {
                for finding in &findings {
                    writeln!(
                        out,
                        "{:>7}  {:<22} {}",
                        finding.severity, finding.rule, finding.message
                    )?;
                }
            }
            if findings.iter().any(|finding| finding.severity == "error") {
                std::process::exit(1);
            }
        }
        Command::Validate { files } => {
            let connection = db::open(cli.db.as_deref())?;
            let mut outcomes = Vec::new();
            for file in &files {
                outcomes.push((file.clone(), validate::run_file(&connection, file)?));
            }
            if cli.json {
                let value: Vec<_> = outcomes
                    .iter()
                    .map(|(file, results)| {
                        serde_json::json!({
                            "file": file.display().to_string(),
                            "ok": results.iter().all(|outcome| outcome.ok),
                            "tests": results
                                .iter()
                                .map(|outcome| outcome.to_json())
                                .collect::<Vec<_>>(),
                        })
                    })
                    .collect();
                writeln!(out, "{}", serde_json::to_string_pretty(&value)?)?;
            } else {
                for (file, results) in &outcomes {
                    writeln!(out, "{}", file.display())?;
                    for outcome in results {
                        let mark = if outcome.ok { "ok" } else { "FAIL" };
                        writeln!(
                            out,
                            "  {mark:>4}  line {:<5} {:<16} {}",
                            outcome.line, outcome.kind, outcome.message
                        )?;
                    }
                }
            }
            let failed = outcomes
                .iter()
                .flat_map(|(_, results)| results.iter())
                .filter(|outcome| !outcome.ok)
                .count();
            if failed > 0 {
                eprintln!("{failed} test(s) failed");
                std::process::exit(1);
            }
        }
        Command::Gen {
            script,
            out: target,
            table,
        } => {
            let connection = db::open(cli.db.as_deref())?;
            let source = std::fs::read_to_string(&script)
                .with_context(|| format!("read {}", script.display()))?;
            let generated = gen::generate(&connection, &source, &table)?;
            if let Some(target) = target.as_ref() {
                let format = match target.extension().and_then(|e| e.to_str()) {
                    Some("csv") => "CSV",
                    Some("json") | Some("jsonl") => "JSON",
                    _ => "PARQUET",
                };
                let copy = format!(
                    "COPY (SELECT * FROM \"{table}\") TO '{}' (FORMAT {format})",
                    target.display().to_string().replace('\'', "''")
                );
                connection.execute_batch(&copy)?;
            }
            if cli.json {
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "table": table,
                        "rows": generated.rows,
                        "columns": generated.columns
                            .iter()
                            .map(|(name, data_type)| serde_json::json!({
                                "name": name,
                                "type": data_type,
                            }))
                            .collect::<Vec<_>>(),
                        "out": target.map(|path| path.display().to_string()),
                    }))?
                )?;
            } else {
                writeln!(
                    out,
                    "{} rows in {table}: {}",
                    generated.rows,
                    generated
                        .columns
                        .iter()
                        .map(|(name, data_type)| format!("{name} {data_type}"))
                        .collect::<Vec<_>>()
                        .join(", ")
                )?;
                if let Some(target) = target {
                    writeln!(out, "written to {}", target.display())?;
                }
            }
        }
        Command::Serve { host, port } => {
            let connection = Arc::new(Mutex::new(db::open(cli.db.as_deref())?));
            serve::serve(connection, &host, port)?;
        }
        Command::Mcp => {
            let connection = Arc::new(Mutex::new(db::open(cli.db.as_deref())?));
            mcp::serve(connection)?;
        }
        Command::Ext { action } => {
            let connection = db::open(cli.db.as_deref())?;
            match action {
                ExtAction::Install { name } => {
                    connection.execute_batch(&format!("INSTALL {name}"))?;
                    connection.execute_batch(&format!("LOAD {name}"))?;
                    writeln!(out, "{name} installed and loaded")?;
                }
                ExtAction::List => {
                    let mut statement = connection.prepare("SELECT extension_name, loaded, installed FROM duckdb_extensions() ORDER BY extension_name")?;
                    let mut rows = statement.query([])?;
                    while let Some(row) = rows.next()? {
                        let name: String = row.get(0)?;
                        let loaded: bool = row.get(1)?;
                        let installed: bool = row.get(2)?;
                        writeln!(out, "{name:<24} loaded={loaded} installed={installed}")?;
                    }
                }
            }
        }
        Command::Info => {
            let connection = db::open(cli.db.as_deref())?;
            let version =
                connection.query_row("SELECT version()", [], |row| row.get::<_, String>(0))?;
            if cli.json {
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "name": "dudb",
                        "version": env!("CARGO_PKG_VERSION"),
                        "duckdb": version,
                        "database": cli.db.map(|path| path.display().to_string()),
                    }))?
                )?;
            } else {
                writeln!(out, "dudb {}", env!("CARGO_PKG_VERSION"))?;
                writeln!(out, "duckdb {version}")?;
                match cli.db {
                    Some(path) => writeln!(out, "database {}", path.display())?,
                    None => writeln!(out, "database in memory")?,
                }
            }
        }
    }
    Ok(())
}
