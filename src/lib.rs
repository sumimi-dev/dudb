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
