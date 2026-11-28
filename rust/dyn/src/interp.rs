//! The naive interpreter: tuple-at-a-time, one dynamic dispatch per node
//! per tuple, `Value`s everywhere.
//!
//! It mirrors the static engine's evaluation modes. `drive` enumerates a
//! relation's pairs; `probe` enumerates the values at one domain element
//! (and can stop early, which is how `member` short-circuits). Which nodes
//! support which mode is fixed when they are built (`rel::Modes`), so
//! neither ever meets a node it cannot evaluate. Nothing is materialized
//! behind the query's back: the only hash tables are the ones `collect`
//! builds, and the one an aggregate accumulates into while it is driven.
//!
//! This is a correctness baseline and a performance floor, not the end
//! state: its cost relative to the static engine is the budget a better
//! dynamic backend has to win back.

use crate::db::Database;
use crate::index::Index;
use crate::rel::{AggOp, Node, Rel, Slot};
use crate::value::{ArithOp, Ty, Value};
use ahash::AHashSet as HashSet;
use std::cmp::Ordering;
use std::ops::ControlFlow;
use std::rc::Rc;

type Flow = ControlFlow<()>;

pub struct Interp {
    db: &'static Database,
}

impl Interp {
    pub fn new(db: &'static Database) -> Self {
        Interp { db }
    }

    /// Drives `r` into an index: `:collect()`.
    pub fn collect(&self, r: &Rc<Rel>) -> Index {
        let mut idx = Index::default();
        self.drive(r, &mut |k, v| idx.insert(k, v));
        idx
    }

    /// Every `(domain, value)` pair of `r`.
    pub fn drive(&self, r: &Rc<Rel>, f: &mut dyn FnMut(Value, Value)) {
        match &r.node {
            Node::Rows(t) => {
                for i in self.db.table(*t).rows() {
                    f(Value::Row(i), Value::Row(i));
                }
            }
            Node::Col { table, col, .. } => {
                let t = self.db.table(*table);
                let c = &t.columns[*col];
                for i in t.rows() {
                    if let Some(v) = c.get(i) {
                        f(Value::Row(i), v);
                    }
                }
            }
            Node::Index { index, .. } => {
                for (k, vs) in index.groups() {
                    for v in vs {
                        f(k.clone(), v.clone());
                    }
                }
            }
            Node::Compose(a, b) => self.drive(a, &mut |x, y| {
                let _ = self.probe(b, &y, &mut |z| {
                    f(x.clone(), z);
                    Flow::Continue(())
                });
            }),
            Node::Prod(a, b) => self.drive(a, &mut |x, y| {
                let _ = self.probe(b, &x, &mut |z| {
                    f(x.clone(), Value::concat(&y, &z));
                    Flow::Continue(())
                });
            }),
            Node::Restrict(a, b) => self.drive(a, &mut |x, y| {
                if self.member(b, &y) {
                    f(x, y)
                }
            }),
            Node::Minus(a, b) => self.drive(a, &mut |x, y| {
                if !self.member(b, &x) {
                    f(x, y)
                }
            }),
            Node::Union(a, b) => {
                self.drive(a, f);
                self.drive(b, f);
            }
            Node::Filter(a, p) => self.drive(a, &mut |x, y| {
                if p.holds(&y) {
                    f(x, y)
                }
            }),
            Node::Map(a, e) => self.drive(a, &mut |x, y| f(x, e.eval(&y))),
            Node::Inv(a) => self.drive(a, &mut |x, y| f(y, x)),
            Node::GroupBy { set, key } => self.drive(set, &mut |_, y| {
                let _ = self.probe(key, &y, &mut |k| {
                    f(k, y.clone());
                    Flow::Continue(())
                });
            }),
            Node::Flat(a) => self.drive(a, &mut |_, y| f(Value::Unit, y)),
            Node::Agg(a, slots) => {
                for (k, v) in self.aggregate(a, slots) {
                    f(k, v);
                }
            }
            Node::Opt(_) => unreachable!("rel only drives nodes that can be driven"),
        }
    }

    /// The values of `r` at domain element `x`, until `f` breaks.
    pub fn probe(&self, r: &Rc<Rel>, x: &Value, f: &mut dyn FnMut(Value) -> Flow) -> Flow {
        match &r.node {
            Node::Rows(t) => match *x {
                Value::Row(i) if self.db.table(*t).is_live(i) => f(x.clone()),
                _ => Flow::Continue(()),
            },
            Node::Col { table, col, .. } => match *x {
                Value::Row(i) if self.db.table(*table).is_live(i) => {
                    match self.db.table(*table).columns[*col].get(i) {
                        Some(v) => f(v),
                        None => Flow::Continue(()),
                    }
                }
                _ => Flow::Continue(()),
            },
            Node::Index { index, .. } => {
                for v in index.get(x) {
                    f(v.clone())?;
                }
                Flow::Continue(())
            }
            Node::Compose(a, b) => self.probe(a, x, &mut |y| self.probe(b, &y, f)),
            Node::Prod(a, b) => self.probe(a, x, &mut |y| {
                self.probe(b, x, &mut |z| f(Value::concat(&y, &z)))
            }),
            Node::Restrict(a, b) => self.probe(a, x, &mut |y| {
                if self.member(b, &y) {
                    f(y)
                } else {
                    Flow::Continue(())
                }
            }),
            Node::Minus(a, b) => {
                if self.member(b, x) {
                    Flow::Continue(())
                } else {
                    self.probe(a, x, f)
                }
            }
            Node::Union(a, b) => {
                self.probe(a, x, f)?;
                self.probe(b, x, f)
            }
            Node::Filter(a, p) => self.probe(a, x, &mut |y| {
                if p.holds(&y) {
                    f(y)
                } else {
                    Flow::Continue(())
                }
            }),
            Node::Map(a, e) => self.probe(a, x, &mut |y| f(e.eval(&y))),
            // The values of `a` at `x`, or one missing value if it has none.
            Node::Opt(a) => {
                let mut found = false;
                self.probe(a, x, &mut |y| {
                    found = true;
                    f(y)
                })?;
                if found {
                    Flow::Continue(())
                } else {
                    f(Value::Null)
                }
            }
            Node::Inv(_) | Node::GroupBy { .. } | Node::Flat(_) | Node::Agg(..) => {
                unreachable!("rel only probes nodes that can be probed")
            }
        }
    }

    /// Whether `x` is a key of `r`.
    pub fn member(&self, r: &Rc<Rel>, x: &Value) -> bool {
        self.probe(r, x, &mut |_| Flow::Break(())).is_break()
    }

    /// One `(key, results)` pair per key of `a`, each result the slots'
    /// aggregates over that key's values, in one pass over `a`.
    fn aggregate(&self, a: &Rc<Rel>, slots: &[Slot]) -> Vec<(Value, Value)> {
        let tys: Vec<Ty> = slots
            .iter()
            .map(|s| s.arg.ty(&a.val).expect("type-checked"))
            .collect();
        let mut keys = Index::default();
        let mut groups: Vec<Vec<Accum>> = Vec::new();
        self.drive(a, &mut |k, v| {
            let i = keys.slot(k);
            if i == groups.len() {
                groups.push(
                    slots
                        .iter()
                        .zip(&tys)
                        .map(|(s, t)| Accum::new(s.op, t))
                        .collect(),
                );
            }
            for (acc, s) in groups[i].iter_mut().zip(slots) {
                acc.add(s.arg.eval(&v));
            }
        });
        let finish = |accs: Vec<Accum>| {
            Value::from_components(accs.into_iter().map(Accum::finish).collect())
        };
        keys.groups()
            .iter()
            .map(|(k, _)| k.clone())
            .zip(groups.into_iter().map(finish))
            .collect()
    }
}

/// The running state of one aggregate slot over one group.
enum Accum {
    Sum(Value),
    Avg(Value, i64),
    Count(i64),
    Min(Option<Value>),
    Max(Option<Value>),
    CountDistinct(HashSet<Value>),
}

impl Accum {
    /// `ty` is the slot argument's type; sums start from its zero.
    fn new(op: AggOp, ty: &Ty) -> Self {
        let zero = || {
            if *ty == Ty::Int {
                Value::Int(0)
            } else {
                Value::Float(0.0)
            }
        };
        match op {
            AggOp::Sum => Accum::Sum(zero()),
            AggOp::Avg => Accum::Avg(zero(), 0),
            AggOp::Count => Accum::Count(0),
            AggOp::Min => Accum::Min(None),
            AggOp::Max => Accum::Max(None),
            AggOp::CountDistinct => Accum::CountDistinct(HashSet::new()),
        }
    }

    fn add(&mut self, x: Value) {
        let better = |cur: &Option<Value>, want| match cur {
            None => true,
            Some(c) => x.compare(c) == Some(want),
        };
        match self {
            Accum::Sum(s) => *s = ArithOp::Add.apply(s, &x),
            Accum::Avg(s, n) => {
                *s = ArithOp::Add.apply(s, &x);
                *n += 1;
            }
            Accum::Count(n) => *n += 1,
            Accum::Min(m) => {
                if better(m, Ordering::Less) {
                    *m = Some(x)
                }
            }
            Accum::Max(m) => {
                if better(m, Ordering::Greater) {
                    *m = Some(x)
                }
            }
            Accum::CountDistinct(seen) => {
                seen.insert(x);
            }
        }
    }

    fn finish(self) -> Value {
        match self {
            Accum::Sum(s) => s,
            Accum::Avg(s, n) => ArithOp::Div.apply(&s, &Value::Int(n)),
            Accum::Count(n) => Value::Int(n),
            Accum::CountDistinct(seen) => Value::Int(seen.len() as i64),
            // A group exists only once it has a value, so these are set.
            Accum::Min(m) | Accum::Max(m) => m.expect("non-empty group"),
        }
    }
}
