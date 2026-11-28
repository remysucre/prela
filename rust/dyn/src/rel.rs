//! The query IR: relations as an immutable tree of typed nodes.
//!
//! A relation is a set of `(domain, value)` pairs — `lineitem.shipdate`
//! pairs each lineitem row with its ship date. Every node knows its
//! domain and value types, which are checked when the node is built; the
//! smart constructors below are the only way to make one.
//!
//! Pointwise computation (`l.price * (1 - l.discount)`) is a `Map` with a
//! scalar `Expr` (see `crate::expr`) over the node's value; selection
//! (`l.shipdate:le(d)`) is a `Filter` with a boolean `Expr`. Everything
//! else is relational.
//!
//! Aggregation is one node, `Agg`, holding any number of aggregate slots
//! that are computed in a single pass. `x:sum()` makes one; `reduce`
//! merges every aggregate its function returns into one.

use crate::db::Database;
use crate::expr::Level;
pub use crate::expr::{AggOp, Expr, Result, Slot};
use crate::index::Index;
use crate::value::{ArithOp, CmpOp, TableId, Ty, Value};
use std::fmt;
use std::rc::Rc;

pub struct Rel {
    pub node: Node,
    pub dom: Ty,
    pub val: Ty,
    pub modes: Modes,
}

/// How a relation can be evaluated, as in static Prela's `Drive` and
/// `Probe` traits. Constructors check them, so evaluation never meets a
/// node in a mode it lacks.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct Modes {
    /// Its pairs can be enumerated. Not so for an `opt`, which has a pair
    /// at every possible domain element.
    pub drive: bool,
    /// Its values at a given domain element can be looked up. Not so for
    /// `inv`, `group_by`, `flat` and aggregates, whose lookups need an
    /// index — built explicitly, with `collect`.
    pub probe: bool,
}

pub enum Node {
    /// The identity relation over a table's live rows.
    Rows(TableId),
    /// A stored column: row → value.
    Col {
        table: TableId,
        col: usize,
        name: String,
    },
    /// `a:select(b)`: `(x, z)` for every `(x, y)` in `a` and `(y, z)` in `b`.
    Compose(Rc<Rel>, Rc<Rel>),
    /// `a & b`: `(x, (y, z))` for every `(x, y)` in `a` and `(x, z)` in
    /// `b`, the value tuple flattened.
    Prod(Rc<Rel>, Rc<Rel>),
    /// `a:with(b)`: the pairs of `a` whose *value* is a key of `b` — as in
    /// static Prela. On a table's rows (value = key) this filters the rows;
    /// on a foreign key it filters by the target (`l.part:with(p.size:eq(15))`).
    Restrict(Rc<Rel>, Rc<Rel>),
    /// `a:minus(b)`: the pairs of `a` whose domain element is not a key of `b`.
    Minus(Rc<Rel>, Rc<Rel>),
    /// `a:union(b)`: all pairs of both, without deduplication.
    Union(Rc<Rel>, Rc<Rel>),
    /// The pairs of the input whose value satisfies the predicate.
    Filter(Rc<Rel>, Expr),
    /// The input with the expression applied to each value.
    Map(Rc<Rel>, Expr),
    /// `set:group_by(key)`: `(k, y)` for every `(_, y)` in `set` and
    /// `(y, k)` in `key`.
    GroupBy { set: Rc<Rel>, key: Rc<Rel> },
    /// `a:flat()`: every value of `a` under the single key `()`.
    Flat(Rc<Rel>),
    /// Per domain element, one result per slot, each aggregating its
    /// argument over that element's values — all in one pass.
    Agg(Rc<Rel>, Vec<Slot>),
    /// `a:opt()`: at every domain element, `a`'s values there, or one
    /// missing value (`Null`) if it has none — an outer join, once joined.
    Opt(Rc<Rel>),
    /// `a:inv()`: `(y, x)` for every `(x, y)` in `a`.
    Inv(Rc<Rel>),
    /// `from:collect()`: `from`'s pairs, materialized. `from` is kept only
    /// to show where the index came from.
    Index { index: Rc<Index>, from: Rc<Rel> },
}

// ===== construction ======================================================

fn mk(node: Node, dom: Ty, val: Ty) -> Rc<Rel> {
    let both = Modes {
        drive: true,
        probe: true,
    };
    let drive_only = Modes {
        drive: true,
        probe: false,
    };
    let modes = match &node {
        Node::Rows(_) | Node::Col { .. } | Node::Index { .. } => both,
        Node::Compose(a, _)
        | Node::Prod(a, _)
        | Node::Restrict(a, _)
        | Node::Minus(a, _)
        | Node::Filter(a, _)
        | Node::Map(a, _) => a.modes,
        Node::Union(a, b) => Modes {
            drive: a.modes.drive && b.modes.drive,
            probe: a.modes.probe && b.modes.probe,
        },
        Node::GroupBy { .. } | Node::Flat(_) | Node::Agg(..) | Node::Inv(_) => drive_only,
        Node::Opt(_) => Modes {
            drive: false,
            probe: true,
        },
    };
    Rc::new(Rel {
        node,
        dom,
        val,
        modes,
    })
}

/// Rejects building `what` over a relation that cannot be enumerated.
fn must_drive(what: &str, a: &Rel) -> Result<()> {
    if a.modes.drive {
        Ok(())
    } else {
        Err(format!(
            "{what} of an opt, which can only be looked up: join it onto something first, \
             as in `rows:select(x:opt())`"
        ))
    }
}

/// Rejects building `what`, which looks values up in `b`, if `b` cannot be.
fn must_probe(what: &str, b: &Rel) -> Result<()> {
    if b.modes.probe {
        Ok(())
    } else {
        Err(format!(
            "{what}: the relation looked up in can only be enumerated; \
             build an index of it with `:collect()`"
        ))
    }
}

impl Node {
    pub fn children(&self) -> Vec<&Rc<Rel>> {
        match self {
            Node::Rows(_) | Node::Col { .. } => vec![],
            Node::Compose(a, b)
            | Node::Prod(a, b)
            | Node::Restrict(a, b)
            | Node::Minus(a, b)
            | Node::Union(a, b)
            | Node::GroupBy { set: a, key: b } => vec![a, b],
            Node::Filter(a, _)
            | Node::Map(a, _)
            | Node::Flat(a)
            | Node::Agg(a, _)
            | Node::Opt(a)
            | Node::Inv(a)
            | Node::Index { from: a, .. } => vec![a],
        }
    }
}

fn same_dom(op: &str, a: &Rel, b: &Rel) -> Result<()> {
    if a.dom == b.dom {
        Ok(())
    } else {
        Err(format!("{op}: domains differ ({} vs {})", a.dom, b.dom))
    }
}

pub fn rows(t: TableId) -> Rc<Rel> {
    mk(Node::Rows(t), Ty::Row(t), Ty::Row(t))
}

/// `a.name`: compose `a` with column `name` of the table `a`'s values are
/// rows of.
pub fn field(db: &Database, a: &Rc<Rel>, name: &str) -> Result<Rc<Rel>> {
    let Ty::Row(t) = a.val else {
        return Err(format!(
            "cannot access field `{name}` of a {}-valued relation",
            a.val
        ));
    };
    let (col, c) = db
        .table(t)
        .column(name)
        .ok_or_else(|| format!("table `{}` has no column `{name}`", t.name))?;
    let col = mk(
        Node::Col {
            table: t,
            col,
            name: name.to_string(),
        },
        Ty::Row(t),
        c.ty.clone(),
    );
    compose(a, &col)
}

pub fn compose(a: &Rc<Rel>, b: &Rc<Rel>) -> Result<Rc<Rel>> {
    if a.val != b.dom {
        return Err(format!(
            "select: {}-valued relation composed with a {}-keyed one",
            a.val, b.dom
        ));
    }
    // Rows is the identity: `rows:select(b)` is `b` (on `b`'s live rows,
    // which are exactly the ones `b` has) — unless `b` is not drivable, and
    // `rows` is what enumerates the domain.
    must_probe("select", b)?;
    if matches!(a.node, Node::Rows(_)) && b.modes.drive {
        return Ok(b.clone());
    }
    Ok(mk(
        Node::Compose(a.clone(), b.clone()),
        a.dom.clone(),
        b.val.clone(),
    ))
}

pub fn prod(a: &Rc<Rel>, b: &Rc<Rel>) -> Result<Rc<Rel>> {
    same_dom("&", a, b)?;
    must_probe("&", b)?;
    Ok(mk(
        Node::Prod(a.clone(), b.clone()),
        a.dom.clone(),
        Ty::concat(&a.val, &b.val),
    ))
}

pub fn restrict(a: &Rc<Rel>, b: &Rc<Rel>) -> Result<Rc<Rel>> {
    must_probe("with", b)?;
    if a.val != b.dom {
        return Err(format!(
            "with: {}-valued relation restricted by a {}-keyed one",
            a.val, b.dom
        ));
    }
    Ok(mk(
        Node::Restrict(a.clone(), b.clone()),
        a.dom.clone(),
        a.val.clone(),
    ))
}

pub fn minus(a: &Rc<Rel>, b: &Rc<Rel>) -> Result<Rc<Rel>> {
    same_dom("minus", a, b)?;
    must_probe("minus", b)?;
    Ok(mk(
        Node::Minus(a.clone(), b.clone()),
        a.dom.clone(),
        a.val.clone(),
    ))
}

pub fn union(a: &Rc<Rel>, b: &Rc<Rel>) -> Result<Rc<Rel>> {
    same_dom("union", a, b)?;
    if a.val != b.val {
        return Err(format!("union: values differ ({} vs {})", a.val, b.val));
    }
    Ok(mk(
        Node::Union(a.clone(), b.clone()),
        a.dom.clone(),
        a.val.clone(),
    ))
}

/// An expression a node can hold: row-level only.
fn row_level(e: &Expr) -> Result<()> {
    match e.level()? {
        Level::Agg => Err("an aggregate outside reduce".into()),
        _ => Ok(()),
    }
}

pub fn filter(a: &Rc<Rel>, pred: Expr) -> Result<Rc<Rel>> {
    row_level(&pred)?;
    match pred.ty(&a.val)? {
        Ty::Bool => Ok(mk(
            Node::Filter(a.clone(), pred),
            a.dom.clone(),
            a.val.clone(),
        )),
        t => Err(format!("filter predicate is {t}, not bool")),
    }
}

/// `a:<op>(b)`: keep the pairs of `a` whose value `v` satisfies `v <op> b`,
/// where `b` is a constant or a relation compared pointwise
/// (`l.shipdate:lt(l.commitdate)`).
pub fn compare(a: &Rc<Rel>, op: CmpOp, b: Operand) -> Result<Rc<Rel>> {
    match b {
        Operand::Const(c) => filter(a, Expr::cmp(op, Expr::Input, Expr::Const(c))),
        Operand::Rel(b) => {
            if matches!(a.val, Ty::Tuple(_)) || matches!(b.val, Ty::Tuple(_)) {
                return Err(format!("`{}` on tuple values", op.symbol()));
            }
            let both = filter(&prod(a, &b)?, Expr::cmp(op, Expr::Field(0), Expr::Field(1)))?;
            map(&both, Expr::Field(0))
        }
    }
}

/// `a:is_in{c1, c2, …}`: keep the pairs whose value is one of the constants.
pub fn is_in(a: &Rc<Rel>, cs: Vec<Value>) -> Result<Rc<Rel>> {
    filter(a, Expr::is_in(Expr::Input, cs))
}

/// `a:rx(pattern)`: keep the pairs whose string value matches the regex.
pub fn rx(a: &Rc<Rel>, pattern: &str) -> Result<Rc<Rel>> {
    filter(a, Expr::rx(Expr::Input, pattern)?)
}

/// `a:between(lo, hi)` (`lo ≤ v ≤ hi`) when `inclusive`, else
/// `a:during(lo, hi)` (`lo ≤ v < hi`).
pub fn range(a: &Rc<Rel>, lo: Value, hi: Value, inclusive: bool) -> Result<Rc<Rel>> {
    filter(a, Expr::range(Expr::Input, lo, hi, inclusive))
}

pub fn map(a: &Rc<Rel>, e: Expr) -> Result<Rc<Rel>> {
    row_level(&e)?;
    let val = e.ty(&a.val)?;
    Ok(mk(Node::Map(a.clone(), e), a.dom.clone(), val))
}

/// One side of a pointwise operator: a relation, or a constant that is
/// lifted to every domain element.
pub enum Operand {
    Rel(Rc<Rel>),
    Const(Value),
}

/// `a <op> b`, pointwise over the shared domain.
pub fn arith(op: ArithOp, a: Operand, b: Operand) -> Result<Rc<Rel>> {
    let bin = |x, y| Expr::arith(op, x, y);
    match (a, b) {
        (Operand::Rel(a), Operand::Rel(b)) => {
            if matches!(a.val, Ty::Tuple(_)) || matches!(b.val, Ty::Tuple(_)) {
                return Err(format!("`{}` on tuple values", op.symbol()));
            }
            map(&prod(&a, &b)?, bin(Expr::Field(0), Expr::Field(1)))
        }
        (Operand::Rel(a), Operand::Const(c)) => map(&a, bin(Expr::Input, Expr::Const(c))),
        (Operand::Const(c), Operand::Rel(b)) => map(&b, bin(Expr::Const(c), Expr::Input)),
        (Operand::Const(_), Operand::Const(_)) => {
            unreachable!("Lua folds constant arithmetic itself")
        }
    }
}

pub fn neg(a: &Rc<Rel>) -> Result<Rc<Rel>> {
    map(a, Expr::Neg(Box::new(Expr::Input)))
}

pub fn group_by(set: &Rc<Rel>, key: &Rc<Rel>) -> Result<Rc<Rel>> {
    must_drive("group_by", set)?;
    must_probe("group_by", key)?;
    if key.dom != set.val {
        return Err(format!(
            "group_by: {}-valued relation grouped by a {}-keyed one",
            set.val, key.dom
        ));
    }
    Ok(mk(
        Node::GroupBy {
            set: set.clone(),
            key: key.clone(),
        },
        key.val.clone(),
        set.val.clone(),
    ))
}

pub fn flat(a: &Rc<Rel>) -> Result<Rc<Rel>> {
    must_drive("flat", a)?;
    Ok(mk(Node::Flat(a.clone()), Ty::Unit, a.val.clone()))
}

pub fn opt(a: &Rc<Rel>) -> Result<Rc<Rel>> {
    must_probe("opt", a)?;
    match &a.val {
        Ty::Opt(_) => Ok(a.clone()),
        Ty::Tuple(_) => Err("opt of a tuple-valued relation: apply it to each component".into()),
        t => Ok(mk(
            Node::Opt(a.clone()),
            a.dom.clone(),
            Ty::Opt(t.clone().into()),
        )),
    }
}

pub fn inv(a: &Rc<Rel>) -> Result<Rc<Rel>> {
    must_drive("inv", a)?;
    Ok(mk(Node::Inv(a.clone()), a.val.clone(), a.dom.clone()))
}

/// The relation `from`, materialized as `index` (built by the backend).
pub fn index(from: &Rc<Rel>, index: Index) -> Rc<Rel> {
    let node = Node::Index {
        index: Rc::new(index),
        from: from.clone(),
    };
    mk(node, from.dom.clone(), from.val.clone())
}

/// `a:or_else(d)`: `a`'s optional values, with `d` where one is missing.
pub fn or_else(a: &Rc<Rel>, d: Value) -> Result<Rc<Rel>> {
    map(a, Expr::or_else(Expr::Input, Expr::Const(d), &a.val)?)
}

/// `a:sub(i, j)`: a substring of each string value.
pub fn sub(a: &Rc<Rel>, i: i64, j: i64) -> Result<Rc<Rel>> {
    map(a, Expr::sub(Expr::Input, i, j))
}

/// `a:<op>()`. Aggregates work componentwise on tuples: `(a & b):sum()`
/// is the pair of sums.
pub fn agg(a: &Rc<Rel>, op: AggOp) -> Result<Rc<Rel>> {
    let slots = match op {
        AggOp::Count => vec![Slot {
            op,
            arg: Expr::Const(Value::Unit),
        }],
        // Distinct whole values, tuples included.
        AggOp::CountDistinct => vec![Slot {
            op,
            arg: Expr::Input,
        }],
        _ => (0..a.val.components().len())
            .map(|i| Slot {
                op,
                arg: Expr::field(&a.val, i),
            })
            .collect(),
    };
    agg_slots(a, slots)
}

fn agg_slots(a: &Rc<Rel>, slots: Vec<Slot>) -> Result<Rc<Rel>> {
    must_drive("an aggregate", a)?;
    let ty = |s: &Slot| s.op.result_ty(&s.arg.ty(&a.val)?);
    let tys = slots.iter().map(ty).collect::<Result<Vec<_>>>()?;
    let val = Ty::from_components(tys);
    Ok(mk(Node::Agg(a.clone(), slots), a.dom.clone(), val))
}

// ===== reduce ============================================================

/// `input:reduce(f)`, where `outs` are the aggregate-level expressions `f`
/// returned over `input`'s values (see `crate::expr`).
///
/// Every aggregate call becomes a slot of one `Agg` over `input`, so they
/// all run in a single pass; identical calls share a slot. What the
/// results compute from the aggregates becomes a `Map` on top.
pub fn reduce(input: &Rc<Rel>, outs: Vec<Expr>) -> Result<Rc<Rel>> {
    if outs.is_empty() {
        return Err("reduce: the function returned nothing".into());
    }
    for (i, e) in outs.iter().enumerate() {
        e.ty(&input.val)?;
        if e.level()? == Level::Row {
            return Err(format!("reduce: result {} is not aggregated", i + 1));
        }
    }
    let mut slots = Vec::new();
    let outs: Vec<Expr> = outs.iter().map(|e| e.lift_aggs(&mut slots)).collect();
    let n = slots.len();
    let agg = agg_slots(input, slots)?;
    if outs.len() == n && outs.iter().enumerate().all(|(i, e)| *e == Expr::Field(i)) {
        return Ok(agg);
    }
    // `outs` index the slots as `Field`s; with one slot it is a bare value.
    let comps: Vec<Expr> = (0..n).map(|i| Expr::field(&agg.val, i)).collect();
    map(
        &agg,
        Expr::tuple(outs.iter().map(|e| e.subst(&comps)).collect()),
    )
}

// ===== printing ==========================================================

/// An indented plan tree, one node per line with its type.
impl fmt::Display for Rel {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        self.show(f, 0)
    }
}

impl Rel {
    fn show(&self, f: &mut fmt::Formatter, depth: usize) -> fmt::Result {
        let pad = "  ".repeat(depth);
        let label = match &self.node {
            Node::Rows(t) => format!("rows {}", t.name),
            Node::Col { table, name, .. } => format!("col {}.{name}", table.name),
            Node::Compose(..) => "select".into(),
            Node::Prod(..) => "and".into(),
            Node::Restrict(..) => "with".into(),
            Node::Minus(..) => "minus".into(),
            Node::Union(..) => "union".into(),
            Node::Filter(_, e) => format!("filter {e}"),
            Node::Map(_, e) => format!("map {e}"),
            Node::GroupBy { .. } => "group_by".into(),
            Node::Flat(_) => "flat".into(),
            Node::Opt(_) => "opt".into(),
            Node::Inv(_) => "inv".into(),
            Node::Index { index, .. } => format!("collect ({} keys)", index.keys()),
            Node::Agg(_, slots) => {
                let show = |s: &Slot| Expr::Agg(s.op, Box::new(s.arg.clone())).to_string();
                let slots: Vec<String> = slots.iter().map(show).collect();
                format!("agg {}", slots.join(", "))
            }
        };
        writeln!(f, "{pad}{label} : {} -> {}", self.dom, self.val)?;
        for k in self.node.children() {
            k.show(f, depth + 1)?;
        }
        Ok(())
    }
}
