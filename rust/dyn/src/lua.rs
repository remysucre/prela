//! The Lua frontend: Lua values that build query IR.
//!
//! There are two kinds of value, with the same vocabulary meaning
//! different things:
//!
//! - A `Query` is a relation. `db.lineitem` is the relation of lineitem
//!   rows, and field access on a row-valued relation selects a column
//!   (`l.order.date`). `&` is `.and` (product), arithmetic is pointwise,
//!   comparisons (`:eq`, `:lt`, …) are filters, and `:sum()` aggregates
//!   per key. Methods take precedence over columns of the same name.
//!
//! - A `Scalar` is an expression over one row: what a closure passed to
//!   `:map`, `:filter` or `:reduce` receives, one argument per component of
//!   the relation's values. Arithmetic builds arithmetic, comparisons are
//!   booleans, `&`/`|`/`~` are and/or/not, `cond(c, a, b)` chooses, and
//!   `:sum()` is an aggregate call (inside `reduce` only). Closures run
//!   once, when the query is built, never per row.
//!
//! Comparisons are methods rather than `<`/`==` because Lua coerces the
//! results of those operators to booleans.
//!
//! As in the static engine, every hash table is explicit. Lookups into an
//! `inv`, `group_by` or `flat` need an index, built with `:collect()`, and
//! aggregates build theirs as they are called (like static `fold`). Those
//! builds run eagerly, where they are written; everything else is lazy
//! until consumed with `:rows()`, `:value()` or `:collect()`.

use crate::db::{Database, TableSpec};
use crate::expr::Expr;
use crate::interp::Interp;
use crate::rel::{self, AggOp, Operand, Rel};
use crate::value::{ArithOp, CmpOp, Ty, Value};
use mlua::{FromLua, IntoLua, Lua, MetaMethod, UserData, UserDataMethods, Variadic};
use std::collections::HashSet;
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};

type LuaValue = mlua::Value;

/// A relation, as a Lua value.
#[derive(Clone)]
pub struct Query(pub Rc<Rel>);

/// An expression over the rows a closure was given, as a Lua value.
#[derive(Clone)]
pub struct Scalar {
    /// Which closure call the expression belongs to: values from different
    /// closures (or leaked out of one) must not mix.
    closure: u64,
    /// The type of the rows it is an expression over.
    row: Ty,
    expr: Expr,
}

/// The database, as a Lua value: index it by table name.
struct Db;

/// Interned string constants: query text is re-run on every execution, so
/// leaking each constant afresh would grow without bound.
#[derive(Default)]
struct Interner(HashSet<&'static str>);

/// A Lua state with `db` and `cond` bound.
pub fn new_state(database: &'static Database) -> mlua::Result<Lua> {
    let lua = Lua::new();
    lua.set_app_data(database);
    lua.set_app_data(Interner::default());
    lua.globals().set("db", Db)?;
    let cond = lua.create_function(|_, (c, a, b): (Term, Term, Term)| {
        Scalar::build(&[c, a, b], |es, row| {
            let [c, a, b] = <[Expr; 3]>::try_from(es).unwrap();
            Expr::cond(c, a, b, row)
        })
    })?;
    lua.globals().set("cond", cond)?;
    Ok(lua)
}

fn database(lua: &Lua) -> &'static Database {
    *lua.app_data_ref::<&'static Database>()
        .expect("db bound in new_state")
}

fn check<T>(r: rel::Result<T>) -> mlua::Result<T> {
    r.map_err(mlua::Error::runtime)
}

/// Refuses to enumerate a relation that can only be looked up (an `opt`).
fn drivable(a: &Rel) -> mlua::Result<()> {
    if a.modes.drive {
        Ok(())
    } else {
        Err(mlua::Error::runtime(
            "cannot list the pairs of an opt: join it onto something first, as in `rows:select(x:opt())`",
        ))
    }
}

/// Builds `r` now, into an index: `:collect()`, and every aggregate.
fn collect(lua: &Lua, r: rel::Result<Rc<Rel>>) -> mlua::Result<Query> {
    let r = check(r)?;
    drivable(&r)?;
    let index = Interp::new(database(lua)).collect(&r);
    Ok(Query(rel::index(&r, index)))
}

fn query(r: rel::Result<Rc<Rel>>) -> mlua::Result<Query> {
    check(r).map(Query)
}

// ===== Lua → Rust ========================================================

fn constant(lua: &Lua, v: LuaValue) -> mlua::Result<Value> {
    Ok(match v {
        LuaValue::Boolean(b) => Value::Bool(b),
        LuaValue::Integer(i) => Value::Int(i),
        LuaValue::Number(x) => Value::Float(x),
        LuaValue::String(s) => {
            let s = s.to_str()?;
            let mut interner = lua
                .app_data_mut::<Interner>()
                .expect("interner bound in new_state");
            let s = match interner.0.get(&*s) {
                Some(&s) => s,
                None => {
                    let s: &'static str = Box::leak(s.to_string().into_boxed_str());
                    interner.0.insert(s);
                    s
                }
            };
            Value::Str(s)
        }
        LuaValue::UserData(ud) if ud.is::<Query>() => {
            return Err(mlua::Error::runtime(
                "expected a constant or a closure's value, got a relation",
            ));
        }
        v => {
            return Err(mlua::Error::runtime(format!(
                "expected a constant, got a {}",
                v.type_name()
            )));
        }
    })
}

impl FromLua for Operand {
    fn from_lua(v: LuaValue, lua: &Lua) -> mlua::Result<Self> {
        match v {
            LuaValue::UserData(ud) if ud.is::<Query>() => {
                Ok(Operand::Rel(ud.borrow::<Query>()?.0.clone()))
            }
            v => Ok(Operand::Const(constant(lua, v)?)),
        }
    }
}

impl FromLua for Query {
    fn from_lua(v: LuaValue, _: &Lua) -> mlua::Result<Self> {
        match v {
            LuaValue::UserData(ud) if ud.is::<Query>() => Ok(ud.borrow::<Query>()?.clone()),
            v => Err(mlua::Error::runtime(format!(
                "expected a query, got a {}",
                v.type_name()
            ))),
        }
    }
}

/// Wraps a constant so it can be passed where `FromLua` is required.
struct Const(Value);
impl FromLua for Const {
    fn from_lua(v: LuaValue, lua: &Lua) -> mlua::Result<Self> {
        constant(lua, v).map(Const)
    }
}

/// An operand in a closure: one of its values, or a constant.
enum Term {
    Scalar(Scalar),
    Const(Value),
}

impl FromLua for Term {
    fn from_lua(v: LuaValue, lua: &Lua) -> mlua::Result<Self> {
        match v {
            LuaValue::UserData(ud) if ud.is::<Scalar>() => {
                Ok(Term::Scalar(ud.borrow::<Scalar>()?.clone()))
            }
            v => Ok(Term::Const(constant(lua, v)?)),
        }
    }
}

impl Term {
    fn expr(&self) -> Expr {
        match self {
            Term::Scalar(s) => s.expr.clone(),
            Term::Const(c) => Expr::Const(c.clone()),
        }
    }
}

/// Reads a schema — a table of table specs keyed by table name:
///
/// ```lua
/// { lineitem = { file = "Lineitem", refs = { order = "order" } },
///   order    = { file = "Order", refs = { customer = "customer" }, holes = "customer" } }
/// ```
///
/// Schemas are evaluated in a bare Lua state of their own: the query state
/// needs the database that the schema describes.
pub fn read_schema(src: &str) -> mlua::Result<Vec<TableSpec>> {
    let lua = Lua::new();
    let t: mlua::Table = lua.load(src).eval()?;
    let mut specs = Vec::new();
    for pair in t.pairs::<String, mlua::Table>() {
        let (name, t) = pair?;
        let refs = match t.get::<Option<mlua::Table>>("refs")? {
            Some(r) => r
                .pairs::<String, String>()
                .collect::<mlua::Result<Vec<_>>>()?,
            None => Vec::new(),
        };
        specs.push(TableSpec {
            name,
            file: t.get("file")?,
            refs,
            holes: t.get("holes")?,
        });
    }
    // Lua's iteration order is unspecified; fix one so table ids are stable.
    specs.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(specs)
}

// ===== Rust → Lua ========================================================

impl IntoLua for Value {
    fn into_lua(self, lua: &Lua) -> mlua::Result<LuaValue> {
        Ok(match self {
            Value::Unit | Value::Null => LuaValue::Nil,
            Value::Bool(b) => LuaValue::Boolean(b),
            Value::Int(i) => LuaValue::Integer(i),
            Value::Float(x) => LuaValue::Number(x),
            Value::Str(s) => LuaValue::String(lua.create_string(s)?),
            Value::Row(r) => LuaValue::Integer(r as i64),
            Value::Tuple(vs) => LuaValue::Table(lua.create_sequence_from(vs.iter().cloned())?),
        })
    }
}

// ===== closures ==========================================================

/// Calls `f` once with one `Scalar` per component of `a`'s values, and
/// returns what it returned, as expressions over those values.
fn call_closure(lua: &Lua, a: &Rel, f: mlua::Function) -> mlua::Result<Vec<Expr>> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let closure = NEXT.fetch_add(1, Ordering::Relaxed);
    let args: Variadic<Scalar> = (0..a.val.components().len())
        .map(|i| Scalar {
            closure,
            row: a.val.clone(),
            expr: Expr::field(&a.val, i),
        })
        .collect();
    let rets: Variadic<LuaValue> = f.call(args)?;
    rets.into_iter()
        .map(|v| match Term::from_lua(v, lua)? {
            Term::Scalar(s) if s.closure != closure => Err(mlua::Error::runtime(
                "a closure returned a value that belongs to another closure",
            )),
            t => Ok(t.expr()),
        })
        .collect()
}

impl Scalar {
    /// A new expression from `terms`, which must include a value of exactly
    /// one closure; `f` gets their expressions and that closure's row type.
    fn build(
        terms: &[Term],
        f: impl FnOnce(Vec<Expr>, &Ty) -> rel::Result<Expr>,
    ) -> mlua::Result<Scalar> {
        let mut owner: Option<&Scalar> = None;
        for t in terms {
            if let Term::Scalar(s) = t {
                match owner {
                    Some(o) if o.closure != s.closure => {
                        return Err(mlua::Error::runtime(
                            "an expression mixes values from different closures",
                        ));
                    }
                    _ => owner = Some(s),
                }
            }
        }
        let owner = owner.expect("every operator is called with at least one scalar");
        let expr = check(f(terms.iter().map(Term::expr).collect(), &owner.row))?;
        check(expr.level())?;
        check(expr.ty(&owner.row))?;
        Ok(Scalar {
            closure: owner.closure,
            row: owner.row.clone(),
            expr,
        })
    }

    /// `f(a, b)`, for a binary operator.
    fn binary(a: Term, b: Term, f: impl FnOnce(Expr, Expr) -> Expr) -> mlua::Result<Scalar> {
        Scalar::build(&[a, b], |es, _| {
            let [a, b] = <[Expr; 2]>::try_from(es).unwrap();
            Ok(f(a, b))
        })
    }

    /// A new expression computed from this one alone.
    fn then(&self, f: impl FnOnce(Expr) -> rel::Result<Expr>) -> mlua::Result<Scalar> {
        Scalar::build(&[Term::Scalar(self.clone())], |mut es, _| {
            f(es.pop().unwrap())
        })
    }
}

// ===== the bindings ======================================================

const COMPARISONS: [(&str, CmpOp); 6] = [
    ("eq", CmpOp::Eq),
    ("ne", CmpOp::Ne),
    ("lt", CmpOp::Lt),
    ("le", CmpOp::Le),
    ("gt", CmpOp::Gt),
    ("ge", CmpOp::Ge),
];

const ARITHMETIC: [(MetaMethod, ArithOp); 6] = [
    (MetaMethod::Add, ArithOp::Add),
    (MetaMethod::Sub, ArithOp::Sub),
    (MetaMethod::Mul, ArithOp::Mul),
    (MetaMethod::Div, ArithOp::Div),
    (MetaMethod::IDiv, ArithOp::IDiv),
    (MetaMethod::Mod, ArithOp::Mod),
];

const AGGREGATES: [AggOp; 6] = [
    AggOp::Sum,
    AggOp::Count,
    AggOp::Avg,
    AggOp::Min,
    AggOp::Max,
    AggOp::CountDistinct,
];

impl UserData for Db {
    fn add_methods<M: UserDataMethods<Self>>(m: &mut M) {
        m.add_meta_method(MetaMethod::Index, |lua, _, name: String| {
            let t = database(lua)
                .table_named(&name)
                .ok_or_else(|| mlua::Error::runtime(format!("no table `{name}`")))?;
            Ok(Query(rel::rows(t.id)))
        });
    }
}

impl UserData for Query {
    fn add_methods<M: UserDataMethods<Self>>(m: &mut M) {
        // ----- relational -----
        m.add_method("select", |_, Query(a), Query(b)| query(rel::compose(a, &b)));
        m.add_method("with", |_, Query(a), Query(b)| query(rel::restrict(a, &b)));
        m.add_method("minus", |_, Query(a), Query(b)| query(rel::minus(a, &b)));
        m.add_method("union", |_, Query(a), Query(b)| query(rel::union(a, &b)));
        m.add_method("group_by", |_, Query(a), Query(k)| {
            query(rel::group_by(a, &k))
        });
        m.add_method("flat", |_, Query(a), ()| query(rel::flat(a)));
        m.add_method("inv", |_, Query(a), ()| query(rel::inv(a)));
        // Build an index now, so the relation can be looked up.
        m.add_method("collect", |lua, Query(a), ()| collect(lua, Ok(a.clone())));
        // An outer join, once joined: `c:select(per_customer:opt())` has a
        // value for every customer, missing (nil) where `per_customer` has none.
        m.add_method("opt", |_, Query(a), ()| query(rel::opt(a)));
        m.add_method("or_else", |_, Query(a), Const(d)| query(rel::or_else(a, d)));
        m.add_method("sub", |_, Query(a), (i, j): (i64, Option<i64>)| {
            query(rel::sub(a, i, j.unwrap_or(-1)))
        });
        m.add_meta_function(MetaMethod::BAnd, |_, (Query(a), Query(b))| {
            query(rel::prod(&a, &b))
        });

        // ----- selection -----
        for (name, op) in COMPARISONS {
            // The other side is a constant or a relation (`l.shipdate:lt(l.commitdate)`).
            m.add_method(name, move |_, Query(a), b: Operand| {
                query(rel::compare(a, op, b))
            });
        }
        m.add_method("is_in", |_, Query(a), cs: Vec<Const>| {
            query(rel::is_in(a, cs.into_iter().map(|Const(c)| c).collect()))
        });
        m.add_method("rx", |_, Query(a), pattern: String| {
            query(rel::rx(a, &pattern))
        });
        m.add_method("between", |_, Query(a), (Const(lo), Const(hi))| {
            query(rel::range(a, lo, hi, true))
        });
        m.add_method("during", |_, Query(a), (Const(lo), Const(hi))| {
            query(rel::range(a, lo, hi, false))
        });

        // ----- pointwise arithmetic -----
        for (mm, op) in ARITHMETIC {
            m.add_meta_function(mm, move |_, (a, b): (Operand, Operand)| {
                query(rel::arith(op, a, b))
            });
        }
        m.add_meta_method(MetaMethod::Unm, |_, Query(a), ()| query(rel::neg(a)));

        // ----- closures -----
        // `q:map(function(a, b, ...) return a * b, ... end)`: the results,
        // per pair (several make a tuple).
        m.add_method("map", |lua, Query(a), f: mlua::Function| {
            let es = call_closure(lua, a, f)?;
            if es.is_empty() {
                return Err(mlua::Error::runtime("map: the function returned nothing"));
            }
            query(rel::map(a, Expr::tuple(es)))
        });
        // `q:filter(function(a, b, ...) return a:lt(b) end)`: the pairs for
        // which the condition holds.
        m.add_method(
            "filter",
            |lua, Query(a), f: mlua::Function| match <[Expr; 1]>::try_from(call_closure(lua, a, f)?)
            {
                Ok([e]) => query(rel::filter(a, e)),
                Err(es) => Err(mlua::Error::runtime(format!(
                    "filter: the function must return one condition, not {}",
                    es.len()
                ))),
            },
        );
        // `q:reduce(function(a, b, ...) return a:sum(), (a * b):max(), ... end)`:
        // aggregates per key, all computed in one pass.
        m.add_method("reduce", |lua, Query(a), f: mlua::Function| {
            collect(lua, rel::reduce(a, call_closure(lua, a, f)?))
        });

        // ----- aggregation -----
        for op in AGGREGATES {
            m.add_method(op.name(), move |lua, Query(a), ()| {
                collect(lua, rel::agg(a, op))
            });
        }

        // ----- running -----
        // Every pair, as `{ key, value }`.
        m.add_method("rows", |lua, Query(a), ()| {
            drivable(a)?;
            let out = lua.create_table()?;
            let mut err = None;
            Interp::new(database(lua)).drive(a, &mut |k, v| {
                if err.is_none() {
                    let row = (|| lua.create_sequence_from([k.into_lua(lua)?, v.into_lua(lua)?]))();
                    if let Err(e) = row.and_then(|row| out.raw_push(row)) {
                        err = Some(e);
                    }
                }
            });
            err.map_or(Ok(out), Err)
        });
        // The single value of a relation with exactly one pair.
        m.add_method("value", |lua, Query(a), ()| {
            drivable(a)?;
            let mut vals = Vec::new();
            Interp::new(database(lua)).drive(a, &mut |_, v| vals.push(v));
            match <[Value; 1]>::try_from(vals) {
                Ok([v]) => Ok(v),
                Err(vs) => Err(mlua::Error::runtime(format!(
                    ":value() of a relation with {} pairs",
                    vs.len()
                ))),
            }
        });

        // ----- columns and printing -----
        m.add_meta_method(MetaMethod::Index, |lua, Query(a), name: String| {
            query(rel::field(database(lua), a, &name))
        });
        m.add_meta_method(MetaMethod::ToString, |_, Query(a), ()| Ok(a.to_string()));
    }
}

impl UserData for Scalar {
    fn add_methods<M: UserDataMethods<Self>>(m: &mut M) {
        // ----- comparisons: booleans, not filters -----
        for (name, op) in COMPARISONS {
            m.add_method(name, move |_, a, b: Term| {
                Scalar::binary(Term::Scalar(a.clone()), b, |a, b| Expr::cmp(op, a, b))
            });
        }
        m.add_method("is_in", |_, a, cs: Vec<Const>| {
            a.then(|e| Ok(Expr::is_in(e, cs.into_iter().map(|Const(c)| c).collect())))
        });
        m.add_method("rx", |_, a, pattern: String| {
            a.then(|e| Expr::rx(e, &pattern))
        });
        m.add_method("sub", |_, a, (i, j): (i64, Option<i64>)| {
            a.then(|e| Ok(Expr::sub(e, i, j.unwrap_or(-1))))
        });
        m.add_method("or_else", |_, a, d: Term| {
            Scalar::build(&[Term::Scalar(a.clone()), d], |es, row| {
                let [x, d] = <[Expr; 2]>::try_from(es).unwrap();
                Expr::or_else(x, d, row)
            })
        });
        m.add_method("between", |_, a, (Const(lo), Const(hi))| {
            a.then(|e| Ok(Expr::range(e, lo, hi, true)))
        });
        m.add_method("during", |_, a, (Const(lo), Const(hi))| {
            a.then(|e| Ok(Expr::range(e, lo, hi, false)))
        });

        // ----- logic: `&`, `|` and `~` on booleans -----
        m.add_meta_function(MetaMethod::BAnd, |_, (a, b): (Term, Term)| {
            Scalar::binary(a, b, Expr::and)
        });
        m.add_meta_function(MetaMethod::BOr, |_, (a, b): (Term, Term)| {
            Scalar::binary(a, b, Expr::or)
        });
        m.add_meta_method(MetaMethod::BNot, |_, a, ()| {
            a.then(|e| Ok(Expr::Not(Box::new(e))))
        });

        // ----- arithmetic -----
        for (mm, op) in ARITHMETIC {
            m.add_meta_function(mm, move |_, (a, b): (Term, Term)| {
                Scalar::binary(a, b, |a, b| Expr::arith(op, a, b))
            });
        }
        m.add_meta_method(MetaMethod::Unm, |_, a, ()| {
            a.then(|e| Ok(Expr::Neg(Box::new(e))))
        });

        // ----- aggregate calls (inside `reduce`) -----
        for op in AGGREGATES {
            m.add_method(op.name(), move |_, a, ()| {
                a.then(|e| {
                    // Every count is the same count: share one slot.
                    let arg = if op == AggOp::Count {
                        Expr::Const(Value::Unit)
                    } else {
                        e
                    };
                    Ok(Expr::Agg(op, Box::new(arg)))
                })
            });
        }

        m.add_meta_method(MetaMethod::ToString, |_, a, ()| Ok(a.expr.to_string()));
    }
}
