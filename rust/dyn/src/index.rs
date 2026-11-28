//! A materialized relation: what `:collect()` builds, and what aggregates
//! build eagerly. It is the only structure a query looks values up in
//! that it did not read from the cache.

use crate::value::Value;
use ahash::AHashMap as HashMap;

/// A relation's pairs grouped by domain element, keys in first-seen order.
#[derive(Default)]
pub struct Index {
    pos: HashMap<Value, usize>,
    groups: Vec<(Value, Vec<Value>)>,
}

impl Index {
    pub fn insert(&mut self, k: Value, v: Value) {
        let i = self.slot(k);
        self.groups[i].1.push(v);
    }

    /// The position of `k`'s group, creating an empty one if needed.
    pub fn slot(&mut self, k: Value) -> usize {
        let n = self.groups.len();
        let i = *self.pos.entry(k.clone()).or_insert(n);
        if i == n {
            self.groups.push((k, Vec::new()));
        }
        i
    }

    /// The values at `k`.
    pub fn get(&self, k: &Value) -> &[Value] {
        self.pos.get(k).map_or(&[], |&i| &self.groups[i].1)
    }

    pub fn groups(&self) -> &[(Value, Vec<Value>)] {
        &self.groups
    }

    pub fn keys(&self) -> usize {
        self.groups.len()
    }
}
