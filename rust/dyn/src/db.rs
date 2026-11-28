//! The database: tables of columns, read straight from the binary cache
//! (see `../src/format.rs` for the file format).
//!
//! Nothing here is specific to a benchmark. A table is described by a
//! `TableSpec` — its cache-file prefix, which of its columns reference
//! other tables, and optionally which column marks holes in its row-id
//! space — and its columns are discovered by listing `<prefix>_*.bin`.
//! Each column's physical type comes from its file header.
//!
//! The mmaps are leaked: a database lives for the whole process, and this
//! lets string values be `&'static str` slices of the cache.

use crate::value::{TableId, Ty, Value};
use std::fs::File;
use std::path::Path;

const MAGIC: [u8; 8] = *b"prela2\0\0";
const HEADER_LEN: usize = 32;
const KIND_DENSE_I64: u32 = 0;
const KIND_DENSE_F64: u32 = 1;
const KIND_DENSE_STR: u32 = 2;
/// The missing-row word in a reference column.
const NO_ROW: u64 = u64::MAX;

/// How to find one table in the cache.
pub struct TableSpec {
    /// The name queries use (`lineitem`).
    pub name: String,
    /// The cache-file prefix (`Lineitem`, for `Lineitem_*.bin`).
    pub file: String,
    /// `(column, target table)`: these columns hold row ids of the target.
    pub refs: Vec<(String, String)>,
    /// A reference column whose `NO_ROW` entries mark row ids that do not
    /// exist (TPC-H's gappy orderkey range).
    pub holes: Option<String>,
}

pub struct Database {
    pub tables: Vec<Table>,
}

pub struct Table {
    pub id: TableId,
    /// Number of row-id slots, including holes.
    pub len: usize,
    /// `Some` iff the table has holes: `live[i]` says whether row `i` exists.
    pub live: Option<Vec<bool>>,
    pub columns: Vec<Column>,
}

pub struct Column {
    pub name: String,
    pub ty: Ty,
    pub data: ColumnData,
}

pub enum ColumnData {
    Int(&'static [i64]),
    Float(&'static [f64]),
    Str {
        offsets: &'static [u32],
        bytes: &'static [u8],
    },
    Ref(&'static [u64]),
}

impl Database {
    pub fn open(dir: &Path, specs: &[TableSpec]) -> Result<&'static Database, String> {
        let ids: Vec<TableId> = specs
            .iter()
            .enumerate()
            .map(|(idx, s)| TableId {
                idx,
                name: leak(&s.name),
            })
            .collect();
        let lookup = |name: &str| {
            ids.iter()
                .copied()
                .find(|t| t.name == name)
                .ok_or_else(|| format!("unknown table `{name}`"))
        };
        let mut tables = Vec::new();
        for (spec, &id) in specs.iter().zip(&ids) {
            tables.push(Table::open(dir, spec, id, &lookup)?);
        }
        Ok(Box::leak(Box::new(Database { tables })))
    }

    pub fn table(&self, id: TableId) -> &Table {
        &self.tables[id.idx]
    }

    pub fn table_named(&self, name: &str) -> Option<&Table> {
        self.tables.iter().find(|t| t.id.name == name)
    }
}

impl Table {
    fn open(
        dir: &Path,
        spec: &TableSpec,
        id: TableId,
        lookup: &dyn Fn(&str) -> Result<TableId, String>,
    ) -> Result<Table, String> {
        let prefix = format!("{}_", spec.file);
        let mut names: Vec<String> = std::fs::read_dir(dir)
            .map_err(|e| format!("{}: {e}", dir.display()))?
            .filter_map(|e| e.ok()?.file_name().into_string().ok())
            .filter_map(|f| Some(f.strip_prefix(&prefix)?.strip_suffix(".bin")?.to_string()))
            .collect();
        names.sort();
        if names.is_empty() {
            return Err(format!(
                "table `{}`: no {prefix}*.bin files in {}",
                spec.name,
                dir.display()
            ));
        }

        let mut columns = Vec::new();
        let mut len = None;
        for name in names {
            let path = dir.join(format!("{prefix}{name}.bin"));
            let target = spec
                .refs
                .iter()
                .find(|(c, _)| *c == name)
                .map(|(_, t)| lookup(t))
                .transpose()?;
            let Some((col, n)) = Column::open(&path, name, target)? else {
                eprintln!(
                    "warning: skipping {}: not a prela cache file",
                    path.display()
                );
                continue;
            };
            match len {
                None => len = Some(n),
                Some(m) if m != n => {
                    return Err(format!(
                        "{}: {n} rows, but other columns of `{}` have {m}",
                        path.display(),
                        spec.name
                    ));
                }
                Some(_) => {}
            }
            columns.push(col);
        }
        for (c, _) in &spec.refs {
            if !columns.iter().any(|col| col.name == *c) {
                return Err(format!(
                    "table `{}`: no column `{c}` to reference from",
                    spec.name
                ));
            }
        }

        let live = match &spec.holes {
            None => None,
            Some(h) => match columns.iter().find(|c| c.name == *h).map(|c| &c.data) {
                Some(ColumnData::Ref(words)) => Some(words.iter().map(|&w| w != NO_ROW).collect()),
                _ => {
                    return Err(format!(
                        "table `{}`: holes column `{h}` must be a reference",
                        spec.name
                    ));
                }
            },
        };
        Ok(Table {
            id,
            len: len.unwrap(),
            live,
            columns,
        })
    }

    pub fn column(&self, name: &str) -> Option<(usize, &Column)> {
        self.columns
            .iter()
            .enumerate()
            .find(|(_, c)| c.name == name)
    }

    pub fn is_live(&self, row: usize) -> bool {
        row < self.len && self.live.as_ref().is_none_or(|l| l[row])
    }

    /// The live row ids, in order.
    pub fn rows(&self) -> impl Iterator<Item = usize> + '_ {
        (0..self.len).filter(|&r| self.live.as_ref().is_none_or(|l| l[r]))
    }
}

impl Column {
    /// `None` if the file is not a cache file at all (a stale leftover from
    /// an older format, say), so discovery can pass over it.
    fn open(
        path: &Path,
        name: String,
        target: Option<TableId>,
    ) -> Result<Option<(Column, usize)>, String> {
        let what = path.display();
        let file = File::open(path).map_err(|e| format!("{what}: {e}"))?;
        // SAFETY: the cache is written once by `regen` and treated as
        // read-only for the life of the process.
        let mmap = unsafe { memmap2::Mmap::map(&file) }.map_err(|e| format!("{what}: {e}"))?;
        let bytes: &'static [u8] = Box::leak(Box::new(mmap));

        if bytes.len() < HEADER_LEN || bytes[..8] != MAGIC {
            return Ok(None);
        }
        let u32_at = |i: usize| u32::from_le_bytes(bytes[i..i + 4].try_into().unwrap());
        let u64_at = |i: usize| u64::from_le_bytes(bytes[i..i + 8].try_into().unwrap()) as usize;
        let (kind, n, m) = (u32_at(8), u64_at(16), u64_at(24));
        let payload = &bytes[HEADER_LEN..];

        let (ty, data) = match (kind, target) {
            (KIND_DENSE_I64, Some(t)) => (Ty::Row(t), ColumnData::Ref(cast(payload, n))),
            (KIND_DENSE_I64, None) => (Ty::Int, ColumnData::Int(cast(payload, n))),
            (KIND_DENSE_F64, None) => (Ty::Float, ColumnData::Float(cast(payload, n))),
            (KIND_DENSE_STR, None) => {
                let offsets: &[u32] = cast(payload, n + 1);
                let bytes = &payload[4 * (n + 1)..][..m];
                (Ty::Str, ColumnData::Str { offsets, bytes })
            }
            (_, Some(_)) => return Err(format!("{what}: a reference column must hold integers")),
            (k, None) => return Err(format!("{what}: unsupported column kind {k}")),
        };
        Ok(Some((Column { name, ty, data }, n)))
    }

    /// The value at `row`, or `None` for a reference hole.
    #[inline]
    pub fn get(&self, row: usize) -> Option<Value> {
        Some(match &self.data {
            ColumnData::Int(v) => Value::Int(v[row]),
            ColumnData::Float(v) => Value::Float(v[row]),
            ColumnData::Str { offsets, bytes } => {
                let s = &bytes[offsets[row] as usize..offsets[row + 1] as usize];
                // SAFETY: `regen` writes the string payload from Rust `String`s.
                Value::Str(unsafe { std::str::from_utf8_unchecked(s) })
            }
            ColumnData::Ref(v) => match v[row] {
                NO_ROW => return None,
                w => Value::Row(w as usize),
            },
        })
    }
}

/// View the start of an 8-byte-aligned payload as `n` plain-old-data words.
fn cast<T: Copy>(payload: &'static [u8], n: usize) -> &'static [T] {
    let size = n * size_of::<T>();
    assert!(payload.len() >= size, "cache file truncated");
    assert_eq!(
        payload.as_ptr() as usize % align_of::<T>(),
        0,
        "cache payload misaligned"
    );
    // SAFETY: length and alignment checked above; `T` is i64/f64/u64/u32,
    // for which every bit pattern is valid.
    unsafe { std::slice::from_raw_parts(payload.as_ptr().cast(), n) }
}

pub fn leak(s: &str) -> &'static str {
    Box::leak(s.to_string().into_boxed_str())
}
