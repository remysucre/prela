//! End to end: a tiny cache written on the fly, queried from Lua.

use prela_dyn::db::Database;
use prela_dyn::lua;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

const NO_ROW: u64 = u64::MAX;

fn header(kind: u32, n: usize, m: usize) -> Vec<u8> {
    let mut h = b"prela2\0\0".to_vec();
    h.extend(kind.to_le_bytes());
    h.extend(0u32.to_le_bytes());
    h.extend((n as u64).to_le_bytes());
    h.extend((m as u64).to_le_bytes());
    h
}

fn words(dir: &Path, name: &str, kind: u32, ws: &[u64]) {
    let mut f = header(kind, ws.len(), 0);
    ws.iter().for_each(|w| f.extend(w.to_le_bytes()));
    std::fs::write(dir.join(format!("{name}.bin")), f).unwrap();
}

fn strs(dir: &Path, name: &str, ss: &[&str]) {
    let bytes: String = ss.concat();
    let mut f = header(2, ss.len(), bytes.len());
    let mut off = 0u32;
    f.extend(off.to_le_bytes());
    for s in ss {
        off += s.len() as u32;
        f.extend(off.to_le_bytes());
    }
    f.extend(bytes.as_bytes());
    std::fs::write(dir.join(format!("{name}.bin")), f).unwrap();
}

/// Four movies over two studios; movie 3 has no studio, and studio row 1
/// is a hole (no `city`).
fn db() -> &'static Database {
    static DB: OnceLock<&'static Database> = OnceLock::new();
    DB.get_or_init(|| {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("prela-dyn-test-cache");
        std::fs::create_dir_all(&dir).unwrap();
        strs(&dir, "Movie_title", &["Jaws", "Alien", "Tron", "Brazil"]);
        words(&dir, "Movie_year", 0, &[1975, 1979, 1982, 1985]);
        let ratings = [8.1f64, 8.5, 6.8, 7.9];
        words(&dir, "Movie_rating", 1, &ratings.map(f64::to_bits));
        words(&dir, "Movie_studio", 0, &[0, 2, 0, NO_ROW]);
        strs(&dir, "Studio_name", &["Universal", "(hole)", "Fox"]);
        words(&dir, "Studio_city", 0, &[0, NO_ROW, 0]);
        strs(&dir, "City_name", &["LA"]);
        let specs = lua::read_schema(
            r#"return {
                movie  = { file = "Movie", refs = { studio = "studio" } },
                studio = { file = "Studio", refs = { city = "city" }, holes = "city" },
                city   = { file = "City" },
            }"#,
        )
        .unwrap();
        Database::open(&dir, &specs).unwrap()
    })
}

/// Runs a Lua chunk with `db` bound and returns its string result.
fn run(src: &str) -> String {
    let state = lua::new_state(db()).unwrap();
    state
        .load(src)
        .eval::<String>()
        .unwrap_or_else(|e| format!("error: {e}"))
}

/// Lua helper that renders `q:rows()` as `k=v` lines, sorted.
const SHOW: &str = r#"
local function show(q)
  local out = {}
  for _, r in ipairs(q:rows()) do
    local function s(x) return type(x) == "table" and table.concat(x, ",") or tostring(x) end
    out[#out + 1] = s(r[1]) .. "=" .. s(r[2])
  end
  table.sort(out)
  return table.concat(out, " ")
end
"#;

fn show(q: &str) -> String {
    run(&format!(
        "{SHOW}\nlocal m, s = db.movie, db.studio\nreturn show({q})"
    ))
}

#[test]
fn filter_and_select() {
    assert_eq!(
        show("m:with(m.year:gt(1978)):select(m.title)"),
        "1=Alien 2=Tron 3=Brazil"
    );
    assert_eq!(show("m.year:between(1979, 1982)"), "1=1979 2=1982");
    assert_eq!(show("m.year:during(1979, 1982)"), "1=1979");
}

#[test]
fn navigation_skips_missing_references() {
    assert_eq!(show("m.studio.name"), "0=Universal 1=Fox 2=Universal");
}

#[test]
fn holes_are_not_rows() {
    assert_eq!(show("s.name"), "0=Universal 2=Fox");
    assert_eq!(
        show("m:with(m.studio.city.name:eq('LA')):select(m.title)"),
        "0=Jaws 1=Alien 2=Tron"
    );
}

#[test]
fn product_flattens() {
    assert_eq!(
        show("m.title & m.year & m.studio.name"),
        "0=Jaws,1975,Universal 1=Alien,1979,Fox 2=Tron,1982,Universal"
    );
}

#[test]
fn pointwise_arithmetic() {
    assert_eq!(show("m.year - 1900"), "0=75 1=79 2=82 3=85");
    assert_eq!(show("-m.year / 5"), "0=-395.0 1=-395.8 2=-396.4 3=-397.0");
    assert_eq!(
        run("local m = db.movie; return tostring((m.year * 2 - 1):flat():sum():value())"),
        "15838"
    );
}

#[test]
fn group_and_aggregate() {
    assert_eq!(
        show("m:group_by(m.studio.name):count()"),
        "Fox=1 Universal=2"
    );
    assert_eq!(
        show("m:group_by(m.studio.name):select(m.year & m.rating):max()"),
        "Fox=1979,8.5 Universal=1982,8.1"
    );
    assert_eq!(
        show("m:group_by(m.studio.name):select(m.year):avg()"),
        "Fox=1979.0 Universal=1978.5"
    );
    assert_eq!(
        run("local m = db.movie; return tostring(m.year:flat():sum():value())"),
        "7921"
    );
}

#[test]
fn set_operations() {
    // `minus` removes by key; `with` keeps by value (as in static Prela).
    assert_eq!(show("m.title:minus(m.studio)"), "3=Brazil");
    assert_eq!(
        show("m:with(m.studio):select(m.title):union(m.title:minus(m.studio))"),
        "0=Jaws 1=Alien 2=Tron 3=Brazil"
    );
}

#[test]
fn with_filters_by_value() {
    // On a foreign key, `with` filters by the row it points to.
    assert_eq!(show("m.studio:with(s.name:eq('Fox'))"), "1=2");
    assert_eq!(
        show("m.studio:with(s.name:eq('Fox')):select(s.name)"),
        "1=Fox"
    );
    // On a table's rows, value and key coincide.
    assert_eq!(
        show("m:with(m.year:gt(1980)):select(m.title)"),
        "2=Tron 3=Brazil"
    );
    let err = run("local m = db.movie; local _ = m.title:with(m.studio); return 'built'");
    assert!(
        err.contains("with: str-valued relation restricted by a movie-keyed one"),
        "{err}"
    );
}

#[test]
fn type_errors_are_reported_at_construction() {
    let err = |q: &str| {
        run(&format!(
            "local m, s = db.movie, db.studio; local _ = {q}; return 'built'"
        ))
    };
    assert!(err("m.nope").contains("table `movie` has no column `nope`"));
    assert!(err("m.year + m.title").contains("int + str"));
    assert!(err("m.year:lt('x')").contains("cannot compare int < str"));
    assert!(
        err("m:select(s.name)").contains("movie-valued relation composed with a studio-keyed one")
    );
    assert!(err("m.title:sum()").contains("sum of str"));
}

#[test]
fn reduce_mixes_aggregates_in_one_node() {
    let by_studio = "m:group_by(m.studio.name):select(m.year & m.rating)";
    assert_eq!(
        show(&format!(
            "{by_studio}:reduce(function(y, r) return y:min(), r:max(), y:count() end)"
        )),
        "Fox=1979,8.5,1 Universal=1975,8.1,2"
    );
    // Arithmetic before and after aggregating.
    assert_eq!(
        show(&format!(
            "{by_studio}:reduce(function(y, r) return (y - 1900):sum() / y:count(), (y * 0 + 1):sum() end)"
        )),
        "Fox=79.0,1 Universal=78.5,2"
    );
    // A single-component relation reduces too.
    assert_eq!(
        show("m.year:flat():reduce(function(y) return y:max() - y:min() end)"),
        "nil=10"
    );
}

#[test]
fn reduce_shares_identical_aggregates() {
    let plan = run(
        "local m = db.movie
         return tostring(m.year:flat():reduce(function(y) return y:sum(), y:sum() / y:count(), y:count() end))",
    );
    assert_eq!(
        plan.lines().find(|l| l.contains("agg")).unwrap().trim(),
        "agg sum(v), count() : () -> (int, int)"
    );
}

#[test]
fn conditional_aggregates_are_cond() {
    let by_studio = "m:group_by(m.studio.name):select(m.year & m.rating)";
    assert_eq!(
        show(&format!(
            "{by_studio}:reduce(function(y, r)
               local good = r:gt(8)
               return cond(good, 1, 0):sum(), cond(good, 0, 1):sum(), cond(r:ge(8), r, 0):sum(),
                      cond(good, y, 9999):min()
             end)"
        )),
        "Fox=1,0,8.5,1979 Universal=1,1,8.1,1975"
    );
    // A group with no qualifying values still reports zero.
    assert_eq!(
        show(&format!(
            "{by_studio}:reduce(function(y, r) return cond(y:gt(1980), 1, 0):sum() end)"
        )),
        "Fox=0 Universal=1"
    );
    // `&`, `|` and `~` are and, or and not on booleans.
    assert_eq!(
        show(&format!(
            "{by_studio}:reduce(function(y, r)
               return cond(y:gt(1976) & ~r:lt(7), 1, 0):sum(), cond(y:lt(1976) | r:lt(7), 1, 0):sum()
             end)"
        )),
        "Fox=1,0 Universal=0,2"
    );
}

#[test]
fn map_and_filter_closures() {
    let both = "(m.year & m.rating)";
    assert_eq!(
        show(&format!(
            "{both}:map(function(y, r) return y - 1900, r * 2 end)"
        )),
        "0=75,16.2 1=79,17.0 2=82,13.6 3=85,15.8"
    );
    assert_eq!(
        show(&format!(
            "{both}:filter(function(y, r) return r:gt(y / 250) end):map(function(y, r) return y end)"
        )),
        "0=1975 1=1979"
    );
    assert_eq!(
        show("m.title:filter(function(t) return t:is_in{'Tron', 'Jaws'} | t:rx('^B') end)"),
        "0=Jaws 2=Tron 3=Brazil"
    );
}

#[test]
fn closures_are_checked_when_built() {
    let err = |q: &str| {
        run(&format!(
            "local m = db.movie; local both = m.year & m.rating; local _ = {q}; return 'built'"
        ))
    };
    let cases = [
        (
            "both:flat():reduce(function(y, r) return y:sum(), r end)",
            "reduce: result 2 is not aggregated",
        ),
        (
            "both:flat():reduce(function(y, r) return y:sum():sum() end)",
            "an aggregate inside sum()",
        ),
        (
            "both:flat():reduce(function(y, r) return y + y:sum() end)",
            "mixes a per-row value with an aggregate",
        ),
        (
            "both:flat():reduce(function(y, r) end)",
            "the function returned nothing",
        ),
        (
            "both:flat():reduce(function(y, r) return (y + m.year):sum() end)",
            "got a relation",
        ),
        (
            "m.year:map(function(y) return y:sum() end)",
            "an aggregate outside reduce",
        ),
        (
            "m.year:filter(function(y) return y, y end)",
            "must return one condition, not 2",
        ),
        (
            "m.year:filter(function(y) return y end)",
            "filter predicate is int, not bool",
        ),
        (
            "both:map(function(y, r) return cond(y, 1, 0) end)",
            "cond on int, not bool",
        ),
        (
            "both:map(function(y, r) return cond(r:gt(8), y, 'x') end)",
            "cond branches differ (int vs str)",
        ),
        ("both:map(function(y, r) return y + 'x' end)", "int + str"),
    ];
    for (q, want) in cases {
        let got = err(q);
        assert!(got.contains(want), "{q}: wanted {want:?}, got {got}");
    }
    // A closure's values cannot escape into another closure.
    let escaped = run(
        "local m, kept = db.movie
         local _ = m.year:map(function(y) kept = y; return y end)
         local ok1, e1 = pcall(function() return m.year:map(function(y) return y + kept end) end)
         local ok2, e2 = pcall(function() return m.year:map(function(y) return kept end) end)
         return tostring(ok1) .. ' ' .. tostring(e1) .. ' ' .. tostring(ok2) .. ' ' .. tostring(e2)",
    );
    assert!(
        escaped.contains("false") && escaped.contains("mixes values from different closures"),
        "{escaped}"
    );
    assert!(escaped.contains("belongs to another closure"), "{escaped}");
}

#[test]
fn comparisons_between_relations() {
    assert_eq!(show("m.rating:gt(m.year / 250)"), "0=8.1 1=8.5");
    assert_eq!(
        show("m:with(m.year:lt(m.year + 1)):select(m.title)"),
        "0=Jaws 1=Alien 2=Tron 3=Brazil"
    );
}

#[test]
fn membership_and_patterns() {
    assert_eq!(show("m.title:is_in{'Tron', 'Jaws', 'Up'}"), "0=Jaws 2=Tron");
    assert_eq!(show("m.title:rx('^[AB]')"), "1=Alien 3=Brazil");
    assert!(run("local _ = db.movie.title:rx('(')").contains("regex parse error"));
    assert!(run("local _ = db.movie.year:rx('1')").contains("regex match on int"));
}

#[test]
fn integer_division_and_substrings() {
    assert_eq!(show("m.year // 100"), "0=19 1=19 2=19 3=19");
    assert_eq!(
        show("(m.year % 10):map(function(y) return -y // 4, -y % 4 end)"),
        "0=-2,3 1=-3,3 2=-1,2 3=-2,3"
    );
    assert_eq!(show("m.title:sub(1, 2)"), "0=Ja 1=Al 2=Tr 3=Br");
    assert_eq!(
        show("m.title:map(function(t) return t:sub(-3) end)"),
        "0=aws 1=ien 2=ron 3=zil"
    );
}

#[test]
fn count_distinct() {
    assert_eq!(
        show("m:group_by(m.studio.name):select(m.year // 10):count_distinct()"),
        "Fox=1 Universal=2"
    );
    assert_eq!(
        show(
            "(m.studio.name & m.year):flat():reduce(function(s, y) return s:count_distinct(), (y // 10):count_distinct() end)"
        ),
        "nil=2,2"
    );
}

#[test]
fn opt_is_an_outer_join() {
    // Every studio row, with its movie count where it has movies.
    let per_studio = "m:group_by(m.studio):count()";
    assert_eq!(show(&format!("s:select(({per_studio}):opt())")), "0=2 2=1");
    assert_eq!(
        show("db.city:select(s:group_by(s.city):count():opt())"),
        "0=2"
    );
    // A missing value is nil in Lua and must be given a default to compute with.
    let counts = "db.movie:select(m.studio.name:opt())";
    assert_eq!(show(counts), "0=Universal 1=Fox 2=Universal 3=nil");
    assert_eq!(
        show(&format!("({counts}):or_else('none')")),
        "0=Universal 1=Fox 2=Universal 3=none"
    );
    assert_eq!(
        show(&format!(
            "({counts}):map(function(n) return n:or_else('?'):sub(1, 1) end)"
        )),
        "0=U 1=F 2=U 3=?"
    );
    let err = |q: &str| {
        run(&format!(
            "local m, s = db.movie, db.studio; local _ = {q}; return 'built'"
        ))
    };
    assert!(err("m.studio.name:opt():rows()").contains("cannot list the pairs of an opt"));
    assert!(err("m.studio.name:opt():count()").contains("an aggregate of an opt"));
    assert!(err("m:select(m.year:opt()):map(function(y) return y + 1 end)").contains("int? + int"));
    assert!(err("m.year:or_else(0)").contains("never missing"));
}

#[test]
fn inv_and_explicit_indexes() {
    // `inv` swaps each pair; enumerating needs no index.
    assert_eq!(show("m.studio:inv()"), "0=0 0=2 2=1");
    // Looking up into it does: EXISTS is `with` an index of the inverse.
    let late = "m.studio:inv():with(m.year:gt(1980))";
    assert_eq!(
        show(&format!("s:with({late}:collect()):select(s.name)")),
        "0=Universal"
    );
    assert_eq!(
        show(&format!("s:minus({late}:collect()):select(s.name)")),
        "2=Fox"
    );
    let err = |q: &str| {
        run(&format!(
            "local m, s = db.movie, db.studio; local _ = {q}; return 'built'"
        ))
    };
    for q in [
        format!("s:with({late})"),
        "s:select(m:group_by(m.studio))".to_string(),
        "s:select(m.studio:inv())".to_string(),
    ] {
        assert!(
            err(&q).contains("build an index of it with `:collect()`"),
            "{q}"
        );
    }
}

#[test]
fn builds_are_eager_and_visible() {
    // An aggregate is built where it is written, and shows as an index
    // over the plan that built it.
    let plan = run("local m = db.movie; return tostring(m:group_by(m.studio.name):count())");
    assert!(
        plan.starts_with("collect (2 keys) : str -> int\n  agg count()"),
        "{plan}"
    );
    let plan = run("local m = db.movie; return tostring(m.studio:inv():collect())");
    assert!(
        plan.starts_with("collect (2 keys) : studio -> movie\n  inv"),
        "{plan}"
    );
}
