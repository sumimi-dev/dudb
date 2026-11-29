//! Generating data with a Lua script.
//!
//! The script calls `emit{...}` once per row. The columns are either declared
//! by the script (`columns = { id = "BIGINT" }`) or worked out from the first
//! row that is emitted.

use std::sync::{Arc, Mutex};

use anyhow::{anyhow, Context, Result};
use duckdb::types::{ToSql, Value};
use duckdb::Connection;
use mlua::LuaSerdeExt;
use serde_json::Value as Json;

/// What the script produced.
#[derive(Clone, Debug)]
pub struct Generated {
    /// The columns, with their DuckDB types.
    pub columns: Vec<(String, String)>,
    /// How many rows were emitted.
    pub rows: usize,
}

/// Run a Lua script and put the rows it emits into a table.
pub fn generate(connection: &Connection, script: &str, table: &str) -> Result<Generated> {
    let lua = mlua::Lua::new();
    let rows: Arc<Mutex<Vec<Json>>> = Arc::new(Mutex::new(Vec::new()));

    let sink = Arc::clone(&rows);
    let emit = lua
        .create_function(move |lua, value: mlua::Value| {
            let row: Json = lua.from_value(value)?;
            sink.lock().expect("the row sink").push(row);
            Ok(())
        })
        .map_err(lua_error)?;
    lua.globals().set("emit", emit).map_err(lua_error)?;

    lua.load(script)
        .exec()
        .map_err(lua_error)
        .context("the script failed")?;

    let emitted = rows.lock().expect("the row sink").clone();
    if emitted.is_empty() {
        anyhow::bail!("the script emitted no rows");
    }

    let declared = declared_columns(&lua);
    let columns = match declared {
        Some(columns) => columns,
        None => infer_columns(&emitted[0]),
    };

    let create = format!(
        "CREATE TABLE \"{table}\" ({})",
        columns
            .iter()
            .map(|(name, data_type)| format!("\"{name}\" {data_type}"))
            .collect::<Vec<_>>()
            .join(", ")
    );
    connection.execute_batch(&create)?;

    let mut appender = connection.appender(table)?;
    for row in &emitted {
        let values: Vec<Value> = columns
            .iter()
            .map(|(name, _)| match row.get(name) {
                Some(Json::Object(_)) => Value::Text(row.get(name).unwrap().to_string()),
                Some(value) => to_duckdb(value),
                None => Value::Null,
            })
            .collect();
        let params: Vec<&dyn ToSql> = values.iter().map(|value| value as &dyn ToSql).collect();
        appender
            .append_row(params.as_slice())
            .context("write the row")?;
    }
    appender.flush()?;

    Ok(Generated {
        columns,
        rows: emitted.len(),
    })
}

/// A Lua error, as an error that can travel.
fn lua_error(error: mlua::Error) -> anyhow::Error {
    anyhow!("{error}")
}

/// The columns the script declared, if it declared any.
///
/// The declaration is either a list of `{ name = ..., type = ... }` tables,
/// which keeps its order, or a map of name to type, whose order is the
/// alphabetical one.
fn declared_columns(lua: &mlua::Lua) -> Option<Vec<(String, String)>> {
    let table: mlua::Table = lua.globals().get("columns").ok()?;

    let listed: Vec<mlua::Table> = table
        .sequence_values::<mlua::Table>()
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    if !listed.is_empty() {
        let mut columns = Vec::new();
        for entry in listed {
            let name: String = entry.get("name").ok()?;
            let data_type: String = entry.get("type").ok()?;
            columns.push((name, data_type));
        }
        return Some(columns);
    }

    let mut columns = Vec::new();
    for pair in table.pairs::<String, String>() {
        let (name, data_type) = pair.ok()?;
        columns.push((name, data_type));
    }
    if columns.is_empty() {
        None
    } else {
        columns.sort_by(|left, right| left.0.cmp(&right.0));
        Some(columns)
    }
}

/// Work the columns out from the first row.
fn infer_columns(row: &Json) -> Vec<(String, String)> {
    let object = match row.as_object() {
        Some(object) => object,
        None => return Vec::new(),
    };
    let mut columns: Vec<(String, String)> = object
        .iter()
        .map(|(name, value)| (name.clone(), data_type(value)))
        .collect();
    columns.sort_by(|left, right| left.0.cmp(&right.0));
    columns
}

/// The DuckDB type of a JSON value.
fn data_type(value: &Json) -> String {
    match value {
        Json::Null => "VARCHAR".into(),
        Json::Bool(_) => "BOOLEAN".into(),
        Json::Number(number) => {
            if number.is_i64() || number.is_u64() {
                "BIGINT".into()
            } else {
                "DOUBLE".into()
            }
        }
        Json::String(_) => "VARCHAR".into(),
        Json::Array(_) => "VARCHAR".into(),
        Json::Object(_) => "VARCHAR".into(),
    }
}

/// A JSON value, as a DuckDB value.
fn to_duckdb(value: &Json) -> Value {
    match value {
        Json::Null => Value::Null,
        Json::Bool(b) => Value::Boolean(*b),
        Json::Number(number) => {
            if let Some(v) = number.as_i64() {
                Value::BigInt(v)
            } else if let Some(v) = number.as_u64() {
                Value::UBigInt(v)
            } else {
                Value::Double(number.as_f64().unwrap_or_default())
            }
        }
        Json::String(text) => Value::Text(text.clone()),
        Json::Array(items) => Value::List(items.iter().map(to_duckdb).collect()),
        Json::Object(_) => Value::Text(value.to_string()),
    }
}
