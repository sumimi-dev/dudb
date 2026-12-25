//! What the tests share: the extension that is not signed, and where it
//! comes from.

/// **The platform an extension file is named for** — DuckDB's own names,
/// which are not the target triples.
pub fn extension_platform() -> &'static str {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("macos", "aarch64") => "aarch64-macos",
        ("macos", "x86_64") => "x86_64-macos",
        ("linux", "aarch64") => "aarch64-linux-gnu",
        ("linux", "x86_64") => "x86_64-linux-gnu",
        ("windows", "aarch64") => "aarch64-windows",
        ("windows", "x86_64") => "x86_64-windows",
        (os, arch) => panic!("no extension is published for {os}-{arch}"),
    }
}

/// **An extension that is not signed**, fetched to the disk.
///
/// The official extensions are signed, so they cannot say anything about the
/// other half: an extension an operator built themselves arrives as a file,
/// and it is not signed.
///
/// **The file is [spinip](https://github.com/spinip/spinip)'s** — a project
/// that publishes one for every platform we build for, and it is unsigned
/// (which is the point).
pub fn unsigned_extension(name: &str) -> std::path::PathBuf {
    // **A directory of its own for every call** — the tests run in parallel,
    // and two of them fetch the same extension at the same time ⇒ ⇒ ⇒ one
    // would delete the file the other is downloading.
    static COUNTER: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let serial = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "dudb-unsigned-{name}-{}-{serial}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("the directory is made");
    let file = dir.join("spinip.duckdb_extension");
    let platform = extension_platform();
    let url = format!(
        "https://github.com/spinip/spinip/releases/download/v0.5.1/spinip-0.5.1-{platform}.duckdb_extension"
    );
    let output = std::process::Command::new("curl")
        .args([
            "-fsSL",
            "--retry",
            "3",
            "--retry-all-errors",
            "--max-time",
            "300",
        ])
        .arg(&url)
        .arg("-o")
        .arg(&file)
        .output()
        .expect("curl runs");
    assert!(
        output.status.success() && file.is_file(),
        "the extension could not be fetched from {url} — this test needs the network"
    );
    file
}
