//! Opening DuckDB and asking it what is in the database.

use std::path::Path;

use anyhow::{Context, Result};
use duckdb::types::{TimeUnit, Value};
use duckdb::{Config, Connection};
use serde_json::{Map, Value as Json};

/// Open a database file, or an in-memory one when there is no path.
///
/// **The unsigned extensions** — DuckDB takes `allow_unsigned_extensions`
/// when the database is *opened* (a later `SET` is refused: "Cannot change
/// allow_unsigned_extensions setting while database is running") ⇒ ⇒ ⇒ so it
/// has to reach the open call, not a query afterwards ⇒ ⇒ ⇒ and every
/// command goes through here ⇒ ⇒ ⇒ so the switch is in one place ⇒ ⇒ ⇒.
pub fn open(path: Option<&Path>, allow_unsigned: bool) -> Result<Connection> {
    let mut config = Config::default();
    if allow_unsigned {
        config = config.allow_unsigned_extensions()?;
    }
    match path {
        Some(path) => Connection::open_with_flags(path, config)
            .with_context(|| format!("open the database {}", path.display())),
        None => Ok(Connection::open_in_memory_with_flags(config)?),
    }
}

/// The tables of a database, with their row counts.
pub fn tables(connection: &Connection) -> Result<Vec<Json>> {
    let mut statement = connection.prepare(
        "SELECT table_schema, table_name FROM information_schema.tables \
         WHERE table_schema NOT IN ('information_schema', 'pg_catalog') \
         ORDER BY table_schema, table_name",
    )?;
    let mut rows = statement.query([])?;
    let mut tables = Vec::new();
    while let Some(row) = rows.next()? {
        let schema: String = row.get(0)?;
        let name: String = row.get(1)?;
        let count = connection
            .query_row(
                &format!("SELECT count(*) FROM \"{}\".\"{}\"", schema, name),
                [],
                |row| row.get::<_, i64>(0),
            )
            .unwrap_or(-1);
        tables.push(Json::Object(Map::from_iter([
            ("schema".to_string(), Json::String(schema)),
            ("name".to_string(), Json::String(name)),
            ("rows".to_string(), Json::from(count)),
        ])));
    }
    Ok(tables)
}

/// The columns of a database: table, column, type, and whether it can be null.
pub fn columns(connection: &Connection) -> Result<Vec<Json>> {
    let mut statement = connection.prepare(
        "SELECT table_schema, table_name, column_name, data_type, is_nullable \
         FROM information_schema.columns \
         WHERE table_schema NOT IN ('information_schema', 'pg_catalog') \
         ORDER BY table_schema, table_name, ordinal_position",
    )?;
    let mut rows = statement.query([])?;
    let mut columns = Vec::new();
    while let Some(row) = rows.next()? {
        columns.push(Json::Object(Map::from_iter([
            ("schema".to_string(), Json::String(row.get(0)?)),
            ("table".to_string(), Json::String(row.get(1)?)),
            ("column".to_string(), Json::String(row.get(2)?)),
            ("type".to_string(), Json::String(row.get(3)?)),
            ("nullable".to_string(), Json::String(row.get(4)?)),
        ])));
    }
    Ok(columns)
}

/// A DuckDB value, as JSON.
pub fn value_to_json(value: &Value) -> Json {
    match value {
        Value::Null => Json::Null,
        Value::Boolean(b) => Json::Bool(*b),
        Value::TinyInt(v) => Json::from(*v as i64),
        Value::SmallInt(v) => Json::from(*v as i64),
        Value::Int(v) => Json::from(*v as i64),
        Value::BigInt(v) => Json::from(*v),
        Value::HugeInt(v) => match i64::try_from(*v) {
            Ok(v) => Json::from(v),
            Err(_) => Json::String(v.to_string()),
        },
        Value::UHugeInt(v) => match u64::try_from(*v) {
            Ok(v) => Json::from(v),
            Err(_) => Json::String(v.to_string()),
        },
        Value::UTinyInt(v) => Json::from(*v as u64),
        Value::USmallInt(v) => Json::from(*v as u64),
        Value::UInt(v) => Json::from(*v as u64),
        Value::UBigInt(v) => Json::from(*v),
        Value::Float(v) => Json::from(*v as f64),
        Value::Double(v) => Json::from(*v),
        Value::Decimal(v) => {
            let text = v.to_string();
            // A decimal that fits in a double is a number; one that does not
            // stays text, because a number would lose the digits.
            match text.parse::<f64>() {
                Ok(number) if number.is_finite() => Json::from(number),
                _ => Json::String(text),
            }
        }
        Value::Timestamp(unit, v) => Json::String(timestamp(*v, *unit)),
        Value::Text(v) => Json::String(v.clone()),
        Value::Blob(v) => Json::String(hex(v)),
        Value::Geometry(v) => Json::String(hex(v)),
        Value::Date32(days) => Json::String(date(*days as i64)),
        Value::Time64(unit, v) => Json::String(time(*v, *unit)),
        Value::Interval {
            months,
            days,
            nanos,
        } => Json::String(format!("{months} months {days} days {nanos} nanos")),
        Value::List(values) | Value::Array(values) => {
            Json::Array(values.iter().map(value_to_json).collect())
        }
        Value::Enum(v) => Json::String(v.clone()),
        Value::Struct(fields) => Json::Object(
            fields
                .iter()
                .map(|(name, value)| (name.clone(), value_to_json(value)))
                .collect(),
        ),
        Value::Map(entries) => Json::Object(
            entries
                .iter()
                .map(|(key, value)| {
                    let key = match value_to_json(key) {
                        Json::String(s) => s,
                        other => other.to_string(),
                    };
                    (key, value_to_json(value))
                })
                .collect(),
        ),
        Value::Union(inner) => value_to_json(inner),
        _ => Json::String(format!("{value:?}")),
    }
}

/// A DuckDB value, as the text a test would write down.
pub fn value_to_text(value: &Value) -> String {
    match value {
        Value::Null => "null".to_string(),
        Value::Text(text) => text.clone(),
        other => value_to_json(other).to_string(),
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Days since the epoch as `YYYY-MM-DD`.
pub fn date(days: i64) -> String {
    let (year, month, day) = civil_from_days(days);
    format!("{year:04}-{month:02}-{day:02}")
}

/// A timestamp as `YYYY-MM-DDTHH:MM:SS[.fff]Z`.
pub fn timestamp(raw: i64, unit: TimeUnit) -> String {
    let (seconds, fraction) = match unit {
        TimeUnit::Second => (raw, String::new()),
        TimeUnit::Millisecond => (
            raw.div_euclid(1_000),
            format!(".{:03}", raw.rem_euclid(1_000)),
        ),
        TimeUnit::Microsecond => (
            raw.div_euclid(1_000_000),
            format!(".{:06}", raw.rem_euclid(1_000_000)),
        ),
        TimeUnit::Nanosecond => (
            raw.div_euclid(1_000_000_000),
            format!(".{:09}", raw.rem_euclid(1_000_000_000)),
        ),
    };
    let days = seconds.div_euclid(86_400);
    let rest = seconds.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}{fraction}Z",
        rest / 3600,
        (rest % 3600) / 60,
        rest % 60
    )
}

/// A time of day as `HH:MM:SS[.fff]`.
pub fn time(raw: i64, unit: TimeUnit) -> String {
    let (seconds, fraction) = match unit {
        TimeUnit::Second => (raw, String::new()),
        TimeUnit::Millisecond => (
            raw.div_euclid(1_000),
            format!(".{:03}", raw.rem_euclid(1_000)),
        ),
        TimeUnit::Microsecond => (
            raw.div_euclid(1_000_000),
            format!(".{:06}", raw.rem_euclid(1_000_000)),
        ),
        TimeUnit::Nanosecond => (
            raw.div_euclid(1_000_000_000),
            format!(".{:09}", raw.rem_euclid(1_000_000_000)),
        ),
    };
    format!(
        "{:02}:{:02}:{:02}{fraction}",
        seconds / 3600,
        (seconds % 3600) / 60,
        seconds % 60
    )
}

/// Days since the epoch as a civil date.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let day_of_era = (z - era * 146_097) as u64;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let year = year_of_era as i64 + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let mp = (5 * day_of_year + 2) / 153;
    let day = (day_of_year - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if month <= 2 { year + 1 } else { year }, month, day)
}
