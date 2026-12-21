//! The link instructions for the package in `DUCKDB_LIB_DIR`.
//!
//! **These are the product's rules** — `prebuilt-duckdb`'s build script in
//! sumimi, which is what a product links a package with. They are copied here
//! so that the probe links the package the way a product does, rustc's
//! bundling and all: a package that only a C program can link is not a
//! package. When the product's rules change, these have to change with them.
//!
//! **One difference, on purpose.** The product's build script is a dependency's
//! build script, and a dependency's `cargo:rustc-link-arg` does not reach the
//! final link — so `--gc-sections` and `/OPT:NOREF` never get there. This one
//! is the binary's own build script, where they would; emitting them here would
//! make the probe link something the product does not.

use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=DUCKDB_LIB_DIR");

    let dir = PathBuf::from(
        std::env::var("DUCKDB_LIB_DIR").expect("DUCKDB_LIB_DIR is not set — the package directory"),
    );
    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();

    println!("cargo:rustc-env=PROBE_PACKAGE_DIR={}", dir.display());
    println!("cargo:rustc-link-search=native={}", dir.display());

    let link_file = dir.join("link.txt");
    println!("cargo:rerun-if-changed={}", link_file.display());

    let mut plain: Vec<String> = Vec::new();
    let mut whole: Vec<String> = Vec::new();
    for line in std::fs::read_to_string(&link_file)
        .unwrap_or_default()
        .lines()
    {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(name) = line.strip_prefix("framework:") {
            plain.push(format!("cargo:rustc-link-lib=framework={name}"));
            continue;
        }
        let (name, kind) = match line.strip_suffix(":whole") {
            Some(name) => (name, "whole"),
            None => match line.strip_suffix(":static") {
                Some(name) => (name, "static"),
                None => (line, "dylib"),
            },
        };
        match kind {
            // The registration of the statically linked extensions: nothing
            // names it, so it goes in whole.
            "whole" => whole.push(format!(
                "cargo:rustc-link-lib=static:+whole-archive,-bundle={name}"
            )),
            // **Windows: the whole library** — MSVC drops a member that nothing
            // asks for by name, and DuckDB's catalog is registered by a
            // constructor nothing names.
            "static" if os == "windows" => plain.push(format!(
                "cargo:rustc-link-lib=static:+whole-archive,-bundle={name}"
            )),
            "static" => plain.push(format!("cargo:rustc-link-lib=static:-bundle={name}")),
            _ => plain.push(format!("cargo:rustc-link-lib=dylib={name}")),
        }
    }
    // **The order** — the registration's initializer has to run after the
    // library's own globals.
    for line in plain.iter().chain(whole.iter()) {
        println!("{line}");
    }

    let search_file = dir.join("link-search.txt");
    if search_file.is_file() {
        println!("cargo:rerun-if-changed={}", search_file.display());
        for line in std::fs::read_to_string(&search_file)
            .unwrap_or_default()
            .lines()
        {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            // A path inside the package, or the platform's own.
            let path = if line.starts_with('/') || line.contains(':') {
                PathBuf::from(line)
            } else {
                dir.join(line)
            };
            if path.is_dir() {
                println!("cargo:rustc-link-search=native={}", path.display());
            }
        }
    }

    match (os.as_str(), target_env.as_str()) {
        ("macos", _) => println!("cargo:rustc-link-lib=dylib=c++"),
        ("linux", "gnu") => println!("cargo:rustc-link-lib=dylib=stdc++"),
        ("linux", "musl") => println!("cargo:rustc-link-lib=dylib=c++"),
        _ => {}
    }
}
