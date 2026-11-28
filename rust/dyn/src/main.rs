//! `prela-dyn <schema.lua> <query.lua>...`
//!
//! Opens the cache described by the schema, then runs each query script
//! and times it. A query script is a Lua chunk with `db` in scope that
//! returns its result as a string; if `<query>.out` exists next to it, the
//! result is checked against it.
//!
//! Environment: `PRELA_CACHE` (cache directory, default `../../cache`
//! relative to this crate) and `ITERS` (runs per query, default 3; the
//! reported time is the fastest).

use prela_dyn::db::Database;
use prela_dyn::lua;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant};

fn main() -> ExitCode {
    match run() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<bool, String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [schema, queries @ ..] = args.as_slice() else {
        return Err("usage: prela-dyn <schema.lua> <query.lua>...".into());
    };
    let dir = std::env::var_os("PRELA_CACHE")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../cache"));
    let iters: usize = std::env::var("ITERS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(3);

    let t = Instant::now();
    let specs = lua::read_schema(&read(schema)?).map_err(|e| format!("{schema}: {e}"))?;
    let db = Database::open(&dir, &specs)?;
    eprintln!("open: {:.2}s", t.elapsed().as_secs_f64());

    let state = lua::new_state(db).map_err(|e| e.to_string())?;
    let mut all_ok = true;
    for path in queries {
        let src = read(path)?;
        let chunk = state
            .load(&src)
            .set_name(format!("@{path}"))
            .into_function()
            .map_err(|e| e.to_string())?;
        let mut best = Duration::MAX;
        let mut out = String::new();
        for _ in 0..iters {
            let t = Instant::now();
            out = chunk.call::<String>(()).map_err(|e| e.to_string())?;
            best = best.min(t.elapsed());
        }
        let expected = Path::new(path).with_extension("out");
        let status = match std::fs::read_to_string(&expected) {
            Ok(want) if want.trim_end() == out.trim_end() => "ok",
            Ok(_) => {
                all_ok = false;
                "DIFF"
            }
            Err(_) => "--",
        };
        println!("{path:<28} {status:<4} {:>9.4}s", best.as_secs_f64());
        if status == "DIFF" {
            println!("{out}");
        }
    }
    Ok(all_ok)
}

fn read(path: &str) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))
}
