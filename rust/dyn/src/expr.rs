//! Scalar expressions: functions of one value, the value of a relation at
//! one pair (or, in a closure, one row of the relation it was given).
//!
//! Expressions come at two levels. A row-level expression computes from a
//! single value (`price * (1 - disc)`). An aggregate call (`x:sum()`) turns
//! a row-level expression into an aggregate-level one, which stands for one
//! result per group and can be computed with further (`x:sum() / x:count()`).
//! Constants fit either level; mixing the two levels is an error, as is an
//! aggregate inside an aggregate. Aggregate calls only appear while a
//! `reduce` body is being built: `rel::reduce` lifts them out into the
//! slots of an `Agg` node, so the IR itself only ever holds row-level
//! expressions.

use crate::value::{ArithOp, CmpOp, Ty, Value};
use std::fmt;

pub type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Debug, PartialEq)]
pub enum Expr {
    Input,
    /// Component `i` of a tuple-valued input.
    Field(usize),
    Const(Value),
    Arith(ArithOp, Box<Expr>, Box<Expr>),
    Neg(Box<Expr>),
    /// An int converted to a float, so the two branches of an `If` agree.
    ToFloat(Box<Expr>),
    Cmp(CmpOp, Box<Expr>, Box<Expr>),
    And(Box<Expr>, Box<Expr>),
    Or(Box<Expr>, Box<Expr>),
    Not(Box<Expr>),
    /// Whether a string matches the pattern (anywhere, as in `Regex::is_match`).
    Rx(Box<Expr>, Pattern),
    /// `s:sub(i, j)`: bytes `i..=j` of a string, as Lua's `string.sub`.
    Sub(Box<Expr>, i64, i64),
    /// `cond(c, a, b)`: `a` if `c` holds, else `b`.
    If(Box<Expr>, Box<Expr>, Box<Expr>),
    /// `x:or_else(d)`: an optional value, or `d` where it is missing.
    OrElse(Box<Expr>, Box<Expr>),
    /// An aggregate call; only while a `reduce` body is being built.
    Agg(AggOp, Box<Expr>),
    /// At least two components; see `Expr::tuple`.
    Tuple(Vec<Expr>),
}

/// A compiled regex, compared by its source.
#[derive(Clone, Debug)]
pub struct Pattern(pub regex::Regex);

impl PartialEq for Pattern {
    fn eq(&self, other: &Pattern) -> bool {
        self.0.as_str() == other.0.as_str()
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum AggOp {
    Sum,
    Count,
    Avg,
    Min,
    Max,
    CountDistinct,
}

impl AggOp {
    /// The type of this aggregate over values of type `t`.
    pub fn result_ty(self, t: &Ty) -> Result<Ty> {
        match self {
            AggOp::Count | AggOp::CountDistinct => Ok(Ty::Int),
            AggOp::Sum if t.is_numeric() => Ok(t.clone()),
            AggOp::Avg if t.is_numeric() => Ok(Ty::Float),
            AggOp::Min | AggOp::Max if CmpOp::comparable(t, t) => Ok(t.clone()),
            op => Err(format!("{} of {t}", op.name())),
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            AggOp::Sum => "sum",
            AggOp::Count => "count",
            AggOp::Avg => "avg",
            AggOp::Min => "min",
            AggOp::Max => "max",
            AggOp::CountDistinct => "count_distinct",
        }
    }
}

/// One aggregate of an `Agg` node: `op` over the row-level `arg`.
#[derive(Clone, PartialEq)]
pub struct Slot {
    pub op: AggOp,
    pub arg: Expr,
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum Level {
    /// No input at all: fits either level.
    Const,
    Row,
    Agg,
}

// ===== construction ======================================================

impl Expr {
    pub fn arith(op: ArithOp, a: Expr, b: Expr) -> Expr {
        Expr::Arith(op, Box::new(a), Box::new(b))
    }

    pub fn cmp(op: CmpOp, a: Expr, b: Expr) -> Expr {
        Expr::Cmp(op, Box::new(a), Box::new(b))
    }

    pub fn and(a: Expr, b: Expr) -> Expr {
        Expr::And(Box::new(a), Box::new(b))
    }

    pub fn or(a: Expr, b: Expr) -> Expr {
        Expr::Or(Box::new(a), Box::new(b))
    }

    /// Component `i` of a value of type `t`: the value itself if `t` is
    /// not a tuple.
    pub fn field(t: &Ty, i: usize) -> Expr {
        if matches!(t, Ty::Tuple(_)) {
            Expr::Field(i)
        } else {
            Expr::Input
        }
    }

    /// A tuple of the expressions; one expression is just itself.
    pub fn tuple(mut es: Vec<Expr>) -> Expr {
        if es.len() == 1 {
            es.pop().unwrap()
        } else {
            Expr::Tuple(es)
        }
    }

    /// `e` is one of the constants.
    pub fn is_in(e: Expr, cs: Vec<Value>) -> Expr {
        let eq = |c| Expr::cmp(CmpOp::Eq, e.clone(), Expr::Const(c));
        cs.into_iter()
            .map(eq)
            .reduce(Expr::or)
            .unwrap_or(Expr::Const(Value::Bool(false)))
    }

    /// `e` matches the regex `pattern`.
    pub fn rx(e: Expr, pattern: &str) -> Result<Expr> {
        let re = regex::Regex::new(pattern).map_err(|e| e.to_string())?;
        Ok(Expr::Rx(Box::new(e), Pattern(re)))
    }

    /// `lo ≤ e ≤ hi` when `inclusive` (`between`), else `lo ≤ e < hi`
    /// (`during`).
    pub fn range(e: Expr, lo: Value, hi: Value, inclusive: bool) -> Expr {
        let upper = if inclusive { CmpOp::Le } else { CmpOp::Lt };
        Expr::and(
            Expr::cmp(CmpOp::Ge, e.clone(), Expr::Const(lo)),
            Expr::cmp(upper, e, Expr::Const(hi)),
        )
    }

    /// `cond(c, a, b)` over values of type `input`. The branches must have
    /// the same type, except that an int branch is converted to match a
    /// float one (`cond(c, revenue, 0)`).
    pub fn cond(c: Expr, a: Expr, b: Expr, input: &Ty) -> Result<Expr> {
        match c.ty(input)? {
            Ty::Bool => {}
            t => return Err(format!("cond on {t}, not bool")),
        }
        let (a, b) = unify("cond branches", a, b, input)?;
        Ok(Expr::If(Box::new(c), Box::new(a), Box::new(b)))
    }

    /// `x:or_else(d)` over values of type `input`: `x` must be optional,
    /// and `d` of the type it holds (an int converted to match a float).
    pub fn or_else(x: Expr, d: Expr, input: &Ty) -> Result<Expr> {
        let Ty::Opt(t) = x.ty(input)? else {
            return Err(format!(
                "or_else on a {}, which is never missing",
                x.ty(input)?
            ));
        };
        // Unify `d` with the held type by unifying it with a stand-in of it.
        let held = Expr::Const(zero(&t).ok_or_else(|| format!("or_else on a {t}?"))?);
        let (_, d) = unify("or_else default", held, d, input)?;
        Ok(Expr::OrElse(Box::new(x), Box::new(d)))
    }

    /// `s:sub(i, j)`.
    pub fn sub(s: Expr, i: i64, j: i64) -> Expr {
        Expr::Sub(Box::new(s), i, j)
    }

    /// Rebuild this node with `f` applied to each child.
    fn map_children(&self, mut f: impl FnMut(&Expr) -> Expr) -> Expr {
        let mut g = |e: &Expr| Box::new(f(e));
        match self {
            Expr::Input | Expr::Field(_) | Expr::Const(_) => self.clone(),
            Expr::Arith(op, a, b) => Expr::Arith(*op, g(a), g(b)),
            Expr::Neg(a) => Expr::Neg(g(a)),
            Expr::ToFloat(a) => Expr::ToFloat(g(a)),
            Expr::Cmp(op, a, b) => Expr::Cmp(*op, g(a), g(b)),
            Expr::And(a, b) => Expr::And(g(a), g(b)),
            Expr::Or(a, b) => Expr::Or(g(a), g(b)),
            Expr::Not(a) => Expr::Not(g(a)),
            Expr::Rx(a, p) => Expr::Rx(g(a), p.clone()),
            Expr::Sub(a, i, j) => Expr::Sub(g(a), *i, *j),
            Expr::If(c, a, b) => Expr::If(g(c), g(a), g(b)),
            Expr::OrElse(a, b) => Expr::OrElse(g(a), g(b)),
            Expr::Agg(op, a) => Expr::Agg(*op, g(a)),
            Expr::Tuple(es) => Expr::Tuple(es.iter().map(f).collect()),
        }
    }

    fn children(&self) -> Vec<&Expr> {
        match self {
            Expr::Input | Expr::Field(_) | Expr::Const(_) => vec![],
            Expr::Neg(a)
            | Expr::ToFloat(a)
            | Expr::Not(a)
            | Expr::Rx(a, _)
            | Expr::Sub(a, ..)
            | Expr::Agg(_, a) => vec![a],
            Expr::Arith(_, a, b)
            | Expr::Cmp(_, a, b)
            | Expr::And(a, b)
            | Expr::Or(a, b)
            | Expr::OrElse(a, b) => vec![a, b],
            Expr::If(c, a, b) => vec![c, a, b],
            Expr::Tuple(es) => es.iter().collect(),
        }
    }

    /// This expression with its input replaced: `Field(i)` by `comps[i]`
    /// and `Input` by all of them.
    pub fn subst(&self, comps: &[Expr]) -> Expr {
        match self {
            Expr::Input => Expr::tuple(comps.to_vec()),
            Expr::Field(i) => comps[*i].clone(),
            e => e.map_children(|c| c.subst(comps)),
        }
    }

    /// This aggregate-level expression with each aggregate call replaced
    /// by `Field(i)`, slot `i` of `slots` — appended to, and shared by
    /// identical calls.
    pub fn lift_aggs(&self, slots: &mut Vec<Slot>) -> Expr {
        match self {
            Expr::Agg(op, arg) => {
                let slot = Slot {
                    op: *op,
                    arg: (**arg).clone(),
                };
                let i = slots.iter().position(|s| *s == slot).unwrap_or_else(|| {
                    slots.push(slot);
                    slots.len() - 1
                });
                Expr::Field(i)
            }
            e => e.map_children(|c| c.lift_aggs(slots)),
        }
    }

    // ===== checking ======================================================

    pub fn level(&self) -> Result<Level> {
        match self {
            Expr::Input | Expr::Field(_) => Ok(Level::Row),
            Expr::Const(_) => Ok(Level::Const),
            Expr::Agg(op, a) => match a.level()? {
                Level::Agg => Err(format!("an aggregate inside {}()", op.name())),
                _ => Ok(Level::Agg),
            },
            e => {
                e.children()
                    .into_iter()
                    .try_fold(Level::Const, |acc, c| match (acc, c.level()?) {
                        (Level::Const, l) | (l, Level::Const) => Ok(l),
                        (a, b) if a == b => Ok(a),
                        _ => {
                            Err("an expression mixes a per-row value with an aggregate".to_string())
                        }
                    })
            }
        }
    }

    /// The type of this expression applied to a value of type `input`.
    pub fn ty(&self, input: &Ty) -> Result<Ty> {
        Ok(match self {
            Expr::Input => input.clone(),
            Expr::Field(i) => match input {
                Ty::Tuple(ts) if *i < ts.len() => ts[*i].clone(),
                t => return Err(format!("no field {i} in {t}")),
            },
            Expr::Const(v) => v.const_ty().ok_or("non-scalar constant")?,
            Expr::Arith(op, a, b) => {
                let (ta, tb) = (a.ty(input)?, b.ty(input)?);
                if !ta.is_numeric() || !tb.is_numeric() {
                    return Err(format!("{ta} {} {tb}", op.symbol()));
                }
                op.result_ty(&ta, &tb)
            }
            Expr::Neg(a) => match a.ty(input)? {
                t if t.is_numeric() => t,
                t => return Err(format!("-{t}")),
            },
            Expr::ToFloat(a) => match a.ty(input)? {
                Ty::Int => Ty::Float,
                t => return Err(format!("float of {t}")),
            },
            Expr::Cmp(op, a, b) => {
                let (ta, tb) = (a.ty(input)?, b.ty(input)?);
                if !CmpOp::comparable(&ta, &tb) {
                    return Err(format!("cannot compare {ta} {} {tb}", op.symbol()));
                }
                Ty::Bool
            }
            Expr::And(a, b) | Expr::Or(a, b) => match (a.ty(input)?, b.ty(input)?) {
                (Ty::Bool, Ty::Bool) => Ty::Bool,
                (ta, tb) => return Err(format!("{ta} and/or {tb}")),
            },
            Expr::Not(a) => match a.ty(input)? {
                Ty::Bool => Ty::Bool,
                t => return Err(format!("not {t}")),
            },
            Expr::Rx(a, _) => match a.ty(input)? {
                Ty::Str => Ty::Bool,
                t => return Err(format!("regex match on {t}")),
            },
            Expr::Sub(a, ..) => match a.ty(input)? {
                Ty::Str => Ty::Str,
                t => return Err(format!("sub of {t}")),
            },
            // `Expr::cond` and `Expr::or_else` checked their operands.
            Expr::If(_, a, _) => a.ty(input)?,
            Expr::OrElse(_, d) => d.ty(input)?,
            Expr::Agg(op, a) => op.result_ty(&a.ty(input)?)?,
            Expr::Tuple(es) => {
                Ty::from_components(es.iter().map(|e| e.ty(input)).collect::<Result<_>>()?)
            }
        })
    }

    // ===== evaluation ====================================================

    pub fn eval(&self, input: &Value) -> Value {
        match self {
            Expr::Input => input.clone(),
            Expr::Field(i) => input.components()[*i].clone(),
            Expr::Const(v) => v.clone(),
            Expr::Arith(op, a, b) => op.apply(&a.eval(input), &b.eval(input)),
            Expr::Neg(a) => match a.eval(input) {
                Value::Int(i) => Value::Int(i.wrapping_neg()),
                Value::Float(x) => Value::Float(-x),
                v => unreachable!("type-checked: -{v:?}"),
            },
            Expr::ToFloat(a) => match a.eval(input) {
                Value::Int(i) => Value::Float(i as f64),
                v => unreachable!("type-checked: float of {v:?}"),
            },
            Expr::Cmp(op, a, b) => Value::Bool(op.holds(&a.eval(input), &b.eval(input))),
            Expr::And(a, b) => Value::Bool(a.holds(input) && b.holds(input)),
            Expr::Or(a, b) => Value::Bool(a.holds(input) || b.holds(input)),
            Expr::Not(a) => Value::Bool(!a.holds(input)),
            Expr::Rx(a, p) => match a.eval(input) {
                Value::Str(s) => Value::Bool(p.0.is_match(s)),
                v => unreachable!("type-checked: regex match on {v:?}"),
            },
            Expr::Sub(a, i, j) => match a.eval(input) {
                Value::Str(s) => Value::Str(substring(s, *i, *j)),
                v => unreachable!("type-checked: sub of {v:?}"),
            },
            Expr::If(c, a, b) => {
                if c.holds(input) {
                    a.eval(input)
                } else {
                    b.eval(input)
                }
            }
            Expr::OrElse(a, d) => match a.eval(input) {
                Value::Null => d.eval(input),
                v => v,
            },
            Expr::Agg(..) => unreachable!("aggregate calls are lifted out by reduce"),
            Expr::Tuple(es) => Value::Tuple(es.iter().map(|e| e.eval(input)).collect()),
        }
    }

    pub fn holds(&self, input: &Value) -> bool {
        matches!(self.eval(input), Value::Bool(true))
    }
}

/// Makes `a` and `b` the same type, converting an int to match a float;
/// `what` names them for the error.
fn unify(what: &str, a: Expr, b: Expr, input: &Ty) -> Result<(Expr, Expr)> {
    let (ta, tb) = (a.ty(input)?, b.ty(input)?);
    let float = |e: Expr, t: &Ty| match e {
        Expr::Const(Value::Int(i)) => Expr::Const(Value::Float(i as f64)),
        e if *t == Ty::Int => Expr::ToFloat(Box::new(e)),
        e => e,
    };
    match (&ta, &tb) {
        _ if ta == tb => Ok((a, b)),
        (Ty::Int | Ty::Float, Ty::Int | Ty::Float) => Ok((float(a, &ta), float(b, &tb))),
        _ => Err(format!("{what} differ ({ta} vs {tb})")),
    }
}

/// A constant of type `t`, to type-check against; `None` for types with no
/// constants.
fn zero(t: &Ty) -> Option<Value> {
    Some(match t {
        Ty::Bool => Value::Bool(false),
        Ty::Int => Value::Int(0),
        Ty::Float => Value::Float(0.0),
        Ty::Str => Value::Str(""),
        _ => return None,
    })
}

/// Lua's `string.sub(s, i, j)`: 1-based, inclusive, negative positions
/// counting from the end. Byte positions that split a UTF-8 character give
/// the empty string.
fn substring(s: &'static str, i: i64, j: i64) -> &'static str {
    let n = s.len() as i64;
    let i = if i < 0 { (n + i + 1).max(1) } else { i.max(1) };
    let j = if j < 0 { n + j + 1 } else { j.min(n) };
    if i > j {
        return "";
    }
    s.get(i as usize - 1..j as usize).unwrap_or("")
}

// ===== printing ==========================================================

impl fmt::Display for Expr {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match self {
            Expr::Input => write!(f, "v"),
            Expr::Field(i) => write!(f, "v.{i}"),
            Expr::Const(Value::Str(s)) => write!(f, "{s:?}"),
            Expr::Const(Value::Int(i)) => write!(f, "{i}"),
            Expr::Const(Value::Float(x)) => write!(f, "{x:?}"),
            Expr::Const(v) => write!(f, "{v:?}"),
            Expr::Arith(op, a, b) => write!(f, "({a} {} {b})", op.symbol()),
            Expr::Neg(a) => write!(f, "-{a}"),
            Expr::ToFloat(a) => write!(f, "float({a})"),
            Expr::Cmp(op, a, b) => write!(f, "{a} {} {b}", op.symbol()),
            Expr::And(a, b) => write!(f, "({a} and {b})"),
            Expr::Or(a, b) => write!(f, "({a} or {b})"),
            Expr::Not(a) => write!(f, "not {a}"),
            Expr::Rx(a, p) => write!(f, "{a} ~ /{}/", p.0.as_str()),
            Expr::Sub(a, i, j) => write!(f, "{a}:sub({i}, {j})"),
            Expr::If(c, a, b) => write!(f, "cond({c}, {a}, {b})"),
            Expr::OrElse(a, d) => write!(f, "{a}:or_else({d})"),
            Expr::Agg(AggOp::Count, _) => write!(f, "count()"),
            Expr::Agg(op, a) => write!(f, "{}({a})", op.name()),
            Expr::Tuple(es) => {
                let es: Vec<String> = es.iter().map(|e| e.to_string()).collect();
                write!(f, "({})", es.join(", "))
            }
        }
    }
}
