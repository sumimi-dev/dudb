//! **A program that uses DuckDB through the crate this package depends on.**
//!
//! ```sh
//! cargo run --example duckdb
//! ```
//!
//! **Why it is here.** An example is **its own crate**: it does not use the
//! package's library unless it says so, so it is the shape that does not get
//! the link instructions ⇒ ⇒ ⇒ and the shape that broke downstream
//! (`sumimi`, mneme#450) ⇒ ⇒ ⇒.
//!
//! ⇒ ⇒ ⇒ **⇒ an example in this package is the check that the shape still
//! works** ⇒ ⇒ ⇒ and `cargo test --all` builds it on every platform this
//! package is tested on ⇒ ⇒ ⇒.

use duckdb::Connection;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let connection = Connection::open_in_memory()?;

    connection.execute_batch("CREATE TABLE t (id INTEGER, name TEXT)")?;
    connection.execute("INSERT INTO t VALUES (1, 'one'), (2, 'two')", [])?;

    let count: i64 = connection.query_row("SELECT count(*) FROM t", [], |row| row.get(0))?;
    println!("the table has {count} rows");

    let name: String =
        connection.query_row("SELECT name FROM t WHERE id = 2", [], |row| row.get(0))?;
    println!("the second row is {name}");

    Ok(())
}
