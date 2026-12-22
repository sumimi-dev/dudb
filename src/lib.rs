//! dudb — a DuckDB distribution for AI agents.
//!
//! DuckDB is the engine; this is the part that makes it usable by a program
//! rather than by a person: a linter that reads a query's plan, a validator
//! that runs sqllogictest files, a data generator driven by Lua, an HTTP door
//! for the web app, and an MCP server.

pub mod db;
pub mod gen;
pub mod lint;
pub mod mcp;
pub mod output;
pub mod serve;
pub mod sql;
pub mod validate;

/// **The link instructions for the DuckDB that duckdbx compiled.**
///
/// The crate holds no code — what it holds is the instructions that say
/// which library to link and in what order. They travel with the rlib, and
/// a library that is not linked carries nothing ⇒ ⇒ ⇒ so the crate has to be
/// **used** for its instructions to reach the binary ⇒ ⇒ ⇒.
#[cfg(feature = "duckdb-prebuilt")]
use duckdbx as _;
