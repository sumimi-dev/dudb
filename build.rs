//! **The two DuckDB builds are exclusive**, and the Windows link needs one
//! flag.
//!
//! `duckdb-static` compiles the amalgamation here; `duckdb-prebuilt` links
//! the one that duckdbx published. Both at once would put two DuckDB
//! libraries on the link line.

fn main() {
    if cfg!(feature = "duckdb-static") && cfg!(feature = "duckdb-prebuilt") {
        panic!(
            "the two DuckDB builds are exclusive: `duckdb-static` compiles the \
             library, `duckdb-prebuilt` links one that was compiled elsewhere"
        );
    }

    // **The final link on Windows** — `/OPT:NOICF`.
    //
    // MSVC folds identical code (`/OPT:ICF`, on by default in a release
    // link). With the prebuilt DuckDB two functions end up at one address,
    // and the process dies in `DBConfig`'s constructor with an access
    // violation. `/OPT:NOREF` does not help; turning the folding off does.
    //
    // **It has to be said here** — this package owns the binary, and a
    // `cargo:rustc-link-arg` from a dependency never reaches the final link
    // (measured on the product's link line: `/OPT:REF` appeared 53 times
    // and `/OPT:NOREF` not once).
    if std::env::var("CARGO_FEATURE_DUCKDB_PREBUILT").is_ok()
        && std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows")
    {
        println!("cargo:rustc-link-arg=/OPT:NOICF");
    }
}
