//! Prela with run-time queries: Lua scripts build a typed relational IR,
//! which a backend executes against the binary cache.
//!
//! - `value` — runtime values and types
//! - `db`    — tables and columns, loaded from the cache by schema
//! - `expr`  — scalar expressions, including aggregate calls
//! - `rel`   — the relational IR and its type-checking constructors
//! - `index` — materialized relations (`:collect()`, aggregates)
//! - `interp`— the naive tuple-at-a-time backend
//! - `lua`   — the Lua frontend

pub mod db;
pub mod expr;
pub mod index;
pub mod interp;
pub mod lua;
pub mod rel;
pub mod value;
