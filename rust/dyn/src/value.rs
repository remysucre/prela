//! Runtime values and their types.
//!
//! The interpreter is dynamically typed at the value level (`Value`), but
//! every relation is statically typed when it is built (`Ty`), so a
//! malformed query fails at construction with a readable error rather
//! than mid-execution.

use std::cmp::Ordering;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::rc::Rc;
use std::sync::Arc;

/// A table, as it appears in a type: `Row(lineitem)` is a row id of
/// `lineitem`. The name is carried along so types print without a
/// database in hand.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub struct TableId {
    pub idx: usize,
    pub name: &'static str,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ty {
    Unit,
    Bool,
    Int,
    Float,
    Str,
    Row(TableId),
    /// Always at least two components: `&` flattens, so tuples never nest
    /// and a one-element tuple is just its element.
    Tuple(Arc<[Ty]>),
    /// A value that may be missing (`x:opt()`); never a tuple or optional
    /// itself.
    Opt(Arc<Ty>),
}

impl Ty {
    pub fn is_numeric(&self) -> bool {
        matches!(self, Ty::Int | Ty::Float)
    }

    /// The components of a tuple type, or the type itself as a singleton.
    pub fn components(&self) -> &[Ty] {
        match self {
            Ty::Tuple(ts) => ts,
            t => std::slice::from_ref(t),
        }
    }

    /// Rebuild a type from components: one component is itself, more is a
    /// tuple (the inverse of `components`).
    pub fn from_components(mut ts: Vec<Ty>) -> Ty {
        if ts.len() == 1 {
            ts.pop().unwrap()
        } else {
            Ty::Tuple(ts.into())
        }
    }

    /// The flattened concatenation of `a`'s and `b`'s components.
    pub fn concat(a: &Ty, b: &Ty) -> Ty {
        let ts: Vec<Ty> = a
            .components()
            .iter()
            .chain(b.components())
            .cloned()
            .collect();
        Ty::Tuple(ts.into())
    }
}

impl fmt::Display for Ty {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match self {
            Ty::Unit => write!(f, "()"),
            Ty::Bool => write!(f, "bool"),
            Ty::Int => write!(f, "int"),
            Ty::Float => write!(f, "float"),
            Ty::Str => write!(f, "str"),
            Ty::Row(t) => write!(f, "{}", t.name),
            Ty::Opt(t) => write!(f, "{t}?"),
            Ty::Tuple(ts) => {
                write!(f, "(")?;
                for (i, t) in ts.iter().enumerate() {
                    if i > 0 {
                        write!(f, ", ")?;
                    }
                    write!(f, "{t}")?;
                }
                write!(f, ")")
            }
        }
    }
}

/// A runtime value. Strings borrow from the (leaked) cache mmaps or from
/// interned query constants, so they are `&'static` and cheap to clone.
#[derive(Clone, Debug)]
pub enum Value {
    Unit,
    Bool(bool),
    Int(i64),
    Float(f64),
    Str(&'static str),
    /// A row id; which table it belongs to is in the static type.
    Row(usize),
    Tuple(Rc<[Value]>),
    /// The missing value of an optional type.
    Null,
}

impl Value {
    /// The type of a constant. Row ids never come from constants, so this
    /// is only partial.
    pub fn const_ty(&self) -> Option<Ty> {
        Some(match self {
            Value::Unit => Ty::Unit,
            Value::Bool(_) => Ty::Bool,
            Value::Int(_) => Ty::Int,
            Value::Float(_) => Ty::Float,
            Value::Str(_) => Ty::Str,
            Value::Row(_) | Value::Tuple(_) | Value::Null => return None,
        })
    }

    pub fn components(&self) -> &[Value] {
        match self {
            Value::Tuple(vs) => vs,
            v => std::slice::from_ref(v),
        }
    }

    /// Flattened concatenation, mirroring `Ty::concat`.
    pub fn concat(a: &Value, b: &Value) -> Value {
        let vs: Vec<Value> = a
            .components()
            .iter()
            .chain(b.components())
            .cloned()
            .collect();
        Value::Tuple(vs.into())
    }

    /// Rebuild a value from components: one component is itself, more is
    /// a tuple (the inverse of `components`).
    pub fn from_components(mut vs: Vec<Value>) -> Value {
        if vs.len() == 1 {
            vs.pop().unwrap()
        } else {
            Value::Tuple(vs.into())
        }
    }

    fn as_f64(&self) -> Option<f64> {
        match *self {
            Value::Int(i) => Some(i as f64),
            Value::Float(x) => Some(x),
            _ => None,
        }
    }

    /// Ordering for comparisons in queries. Ints and floats compare
    /// numerically with each other; anything else only with its own kind.
    pub fn compare(&self, other: &Value) -> Option<Ordering> {
        match (self, other) {
            (Value::Int(a), Value::Int(b)) => Some(a.cmp(b)),
            (Value::Str(a), Value::Str(b)) => Some(a.cmp(b)),
            (Value::Bool(a), Value::Bool(b)) => Some(a.cmp(b)),
            (Value::Row(a), Value::Row(b)) => Some(a.cmp(b)),
            (a, b) => a.as_f64()?.partial_cmp(&b.as_f64()?),
        }
    }
}

/// Structural equality, floats by bit pattern — the equivalence that
/// grouping uses, consistent with `Hash`. Query comparisons go through
/// `compare` instead.
impl PartialEq for Value {
    fn eq(&self, other: &Value) -> bool {
        match (self, other) {
            (Value::Unit, Value::Unit) | (Value::Null, Value::Null) => true,
            (Value::Bool(a), Value::Bool(b)) => a == b,
            (Value::Int(a), Value::Int(b)) => a == b,
            (Value::Float(a), Value::Float(b)) => a.to_bits() == b.to_bits(),
            (Value::Str(a), Value::Str(b)) => a == b,
            (Value::Row(a), Value::Row(b)) => a == b,
            (Value::Tuple(a), Value::Tuple(b)) => a == b,
            _ => false,
        }
    }
}
impl Eq for Value {}

impl Hash for Value {
    fn hash<H: Hasher>(&self, h: &mut H) {
        std::mem::discriminant(self).hash(h);
        match self {
            Value::Unit | Value::Null => {}
            Value::Bool(b) => b.hash(h),
            Value::Int(i) => i.hash(h),
            Value::Float(x) => x.to_bits().hash(h),
            Value::Str(s) => s.hash(h),
            Value::Row(r) => r.hash(h),
            Value::Tuple(vs) => vs.hash(h),
        }
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum ArithOp {
    Add,
    Sub,
    Mul,
    Div,
    /// Floor division, as Lua's `//`.
    IDiv,
    /// The remainder of floor division, as Lua's `%`.
    Mod,
}

impl ArithOp {
    /// Result type: int op int stays int, except `/`, which (as in Lua)
    /// always produces a float.
    ///
    /// Evaluation is total: an int `//` or `%` by zero gives 0 (Lua would
    /// raise an error, but a query has no way to report one per row).
    pub fn result_ty(self, a: &Ty, b: &Ty) -> Ty {
        if *a == Ty::Int && *b == Ty::Int && self != ArithOp::Div {
            Ty::Int
        } else {
            Ty::Float
        }
    }

    pub fn apply(self, a: &Value, b: &Value) -> Value {
        if let (Value::Int(x), Value::Int(y)) = (a, b) {
            match self {
                ArithOp::Add => return Value::Int(x.wrapping_add(*y)),
                ArithOp::Sub => return Value::Int(x.wrapping_sub(*y)),
                ArithOp::Mul => return Value::Int(x.wrapping_mul(*y)),
                ArithOp::IDiv | ArithOp::Mod if *y == 0 => return Value::Int(0),
                ArithOp::IDiv => return Value::Int(floor_div(*x, *y)),
                ArithOp::Mod => {
                    return Value::Int(x.wrapping_sub(y.wrapping_mul(floor_div(*x, *y))));
                }
                ArithOp::Div => {}
            }
        }
        let (x, y) = (a.as_f64().expect("numeric"), b.as_f64().expect("numeric"));
        Value::Float(match self {
            ArithOp::Add => x + y,
            ArithOp::Sub => x - y,
            ArithOp::Mul => x * y,
            ArithOp::Div => x / y,
            ArithOp::IDiv => (x / y).floor(),
            ArithOp::Mod => x - y * (x / y).floor(),
        })
    }

    pub fn symbol(self) -> &'static str {
        match self {
            ArithOp::Add => "+",
            ArithOp::Sub => "-",
            ArithOp::Mul => "*",
            ArithOp::Div => "/",
            ArithOp::IDiv => "//",
            ArithOp::Mod => "%",
        }
    }
}

/// Integer division rounding toward negative infinity; `y` is nonzero.
fn floor_div(x: i64, y: i64) -> i64 {
    let q = x.wrapping_div(y);
    if x.wrapping_rem(y) != 0 && (x < 0) != (y < 0) {
        q - 1
    } else {
        q
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum CmpOp {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

impl CmpOp {
    pub fn holds(self, a: &Value, b: &Value) -> bool {
        let Some(o) = a.compare(b) else { return false };
        match self {
            CmpOp::Eq => o.is_eq(),
            CmpOp::Ne => o.is_ne(),
            CmpOp::Lt => o.is_lt(),
            CmpOp::Le => o.is_le(),
            CmpOp::Gt => o.is_gt(),
            CmpOp::Ge => o.is_ge(),
        }
    }

    /// Two types can be compared if they are both numeric or the same.
    pub fn comparable(a: &Ty, b: &Ty) -> bool {
        // Optional values must be given a default (`:or_else`) first.
        (a.is_numeric() && b.is_numeric()) || (a == b && !matches!(a, Ty::Tuple(_) | Ty::Opt(_)))
    }

    pub fn symbol(self) -> &'static str {
        match self {
            CmpOp::Eq => "==",
            CmpOp::Ne => "~=",
            CmpOp::Lt => "<",
            CmpOp::Le => "<=",
            CmpOp::Gt => ">",
            CmpOp::Ge => ">=",
        }
    }
}
