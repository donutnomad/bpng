//! Links the library: a prebuilt one from `prebuilt/`, or for other platforms one made with Zig from the
//! sources around this crate.
use std::{env, path::PathBuf, process::Command};

fn main() {
    let var = |n: &str| env::var(n).unwrap_or_default();
    let here = PathBuf::from(var("CARGO_MANIFEST_DIR"));
    let (os, arch) = (var("CARGO_CFG_TARGET_OS"), var("CARGO_CFG_TARGET_ARCH"));
    println!("cargo:rerun-if-changed=prebuilt");
    println!("cargo:rerun-if-changed=build.rs");

    let mut dir = here.join("prebuilt");
    let mut name = format!("bpng_{os}_{arch}");
    if !dir.join(format!("lib{name}.a")).exists() {
        let out = PathBuf::from(var("OUT_DIR"));
        let abi = match (os.as_str(), var("CARGO_CFG_TARGET_ENV").as_str()) {
            ("linux", "musl") => "-musl",
            ("linux" | "windows", _) => "-gnu",
            _ => "",
        };
        let done = Command::new("zig")
            .args(["build", "lib", &format!("-Dtarget={arch}-{os}{abi}"), "--prefix"])
            .arg(&out)
            .arg("--cache-dir")
            .arg(out.join("zig-cache"))
            .current_dir(here.join("../.."))
            .status();
        match done {
            Ok(s) if s.success() => {}
            Ok(s) => panic!("bpng: building the library with Zig failed ({s})"),
            Err(e) => panic!("bpng: no prebuilt library for {os} on {arch}, and Zig 0.17.1 to build one did not start: {e}"),
        }
        dir = out.join("lib");
        name = "bpng".to_string();
    }
    println!("cargo:rustc-link-search=native={}", dir.display());
    if os == "windows" {
        // The linker of Visual Studio does not look for names like libbpng.a by itself.
        println!("cargo:rustc-link-lib=static:+verbatim=lib{name}.a");
        println!("cargo:rustc-link-lib=dylib=ntdll");
    } else {
        println!("cargo:rustc-link-lib=static={name}");
    }
}
