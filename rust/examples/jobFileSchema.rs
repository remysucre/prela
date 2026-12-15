// The schema of data/imdb/parquet (the JOB benchmark's IMDB tables) as
// ColumnRefs over the files: what job_queries/queries_loaded.rs is written
// over and `.load()`s. The TPC-H counterpart is fileSchema.rs, whose Catalog
// this file reuses.
//
// The entities and field names are job_schema.rs's, so that queries.rs's 113
// queries read the same over the files.
//
// Every key is a physical row of its file. A field is one of:
//   - a ColumnRef: this file's row -> a value read from one column
//     (`Movie.title` is title.parquet's row -> `title`);
//   - a JumpColumn: a foreign key, this file's row -> rows of another file,
//     joined in memory over two cached RowIndexes (`Movie.company` is
//     title row -> movie_companies rows, through title.id = movie_id);
//   - a Lookup: a JumpColumn to a lookup table, then a ColumnRef there:
//
//     Movie.kind = title row -> kind_type row (kind_id = id)  then  kind_type row -> kind
//
// `Movie.keyword`, `Movie.aka` and `Person.alias` pass through a link file's
// own rows (movie_keyword, aka_title, aka_name), so every loaded pair is one
// file row. `to_memory` (below) rebuilds an in-memory db from the sinks, for
// plans that load first and then query in memory
// (job_queries/queries_loaded_optimized.rs).

use prela::engine::*;
use prela::loader::{Set, SparseKey, Str};

use crate::file_schema::Catalog;
use crate::trial_loader::{ColumnRef, JumpColumn, RowIndex, Sink};

/// A foreign key to a lookup table, then the value there: `E` rows -> `L`
/// rows, then `L` rows -> `T`.
pub type Lookup<E, L, T> = Compose<JumpColumn<E, L>, ColumnRef<L, T>>;

// ===== Lookup tables: entity tags only ==========================================
//
// Their rows are only ever reached through a `Lookup`, so they need no struct
// of columns, just a tag for the ids (`Id<KindType>`).

pub struct KindType; // kind_type.parquet
pub struct Keyword; // keyword.parquet
pub struct RoleType; // role_type.parquet
pub struct CharName; // char_name.parquet
pub struct CompanyName; // company_name.parquet
pub struct CompanyType; // company_type.parquet
pub struct InfoType; // info_type.parquet
pub struct LinkType; // link_type.parquet
pub struct CompCastType; // comp_cast_type.parquet
pub struct MovieKeyword; // movie_keyword.parquet: the rows Movie.keyword passes through
pub struct AkaTitle; // aka_title.parquet
pub struct AkaName; // aka_name.parquet

// ===== Entities ==================================================================

#[derive(IntoQuery)]
pub struct Movie {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub title: ColumnRef<Self, Str>,
    pub kind: Lookup<Self, KindType, Str>,
    pub production_year: ColumnRef<Self, i64>,
    pub episode_nr: ColumnRef<Self, i64>,
    // two foreign keys: title row -> movie_keyword rows -> keyword row, then the keyword
    pub keyword: Compose<Compose<JumpColumn<Self, MovieKeyword>, JumpColumn<MovieKeyword, Keyword>>, ColumnRef<Keyword, Str>>,
    pub company: JumpColumn<Self, Company>, // reverse FK: movie_companies rows
    pub cast: JumpColumn<Self, Cast>, // reverse FK: cast_info rows
    pub info: JumpColumn<Self, Info>, // reverse FK: movie_info rows
    pub data: JumpColumn<Self, Data>, // reverse FK: movie_info_idx rows
    pub complete_cast: JumpColumn<Self, CompleteCast>, // reverse FK: complete_cast rows
    pub link: JumpColumn<Self, MovieLink>, // reverse FK: links from this movie
    pub linked_by: JumpColumn<Self, MovieLink>, // reverse FK: links to this movie
    pub aka: Lookup<Self, AkaTitle, Str>, // aka_title rows, then their title
}

/// A cast_info row: one person in one movie.
#[derive(IntoQuery)]
pub struct Cast {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub person: JumpColumn<Self, Person>,
    pub role: Lookup<Self, RoleType, Str>,
    pub note: ColumnRef<Self, Str>,
    pub character: Lookup<Self, CharName, Str>,
}

/// A name.parquet row.
#[derive(IntoQuery)]
pub struct Person {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub name: ColumnRef<Self, Str>,
    pub gender: ColumnRef<Self, Str>,
    pub alias: Lookup<Self, AkaName, Str>, // aka_name rows, then their name
    pub bio: JumpColumn<Self, PersonInfo>, // reverse FK: person_info rows
    pub name_pcode_cf: ColumnRef<Self, Str>,
}

/// A movie_companies row: one company's part in one movie. Its name and
/// country are the company_name row it points to.
#[derive(IntoQuery)]
pub struct Company {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub name: Lookup<Self, CompanyName, Str>,
    pub country: Lookup<Self, CompanyName, Str>,
    pub note: ColumnRef<Self, Str>,
    pub ty: Lookup<Self, CompanyType, Str>,
}

/// A movie_info row.
#[derive(IntoQuery)]
pub struct Info {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub info: ColumnRef<Self, Str>,
    pub ty: Lookup<Self, InfoType, Str>,
    pub note: ColumnRef<Self, Str>,
}

/// A movie_info_idx row (ratings, votes, top/bottom ranks).
#[derive(IntoQuery)]
pub struct Data {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub text: ColumnRef<Self, Str>,
    pub ty: Lookup<Self, InfoType, Str>,
}

/// A person_info row.
#[derive(IntoQuery)]
pub struct PersonInfo {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub info: ColumnRef<Self, Str>,
    pub ty: Lookup<Self, InfoType, Str>,
    pub note: ColumnRef<Self, Str>,
}

/// A movie_link row: `movie_id` links to `linked_movie_id` (the target).
#[derive(IntoQuery)]
pub struct MovieLink {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub target: JumpColumn<Self, Movie>,
    pub ty: Lookup<Self, LinkType, Str>,
}

/// A complete_cast row.
#[derive(IntoQuery)]
pub struct CompleteCast {
    #[primary_key]
    pub id: ColumnRef<Self, Id<Self>>,
    pub status: Lookup<Self, CompCastType, Str>,
    pub subject: Lookup<Self, CompCastType, Str>,
}

pub struct JobFiles {
    pub movie: Movie,
    pub cast: Cast,
    pub person: Person,
    pub company: Company,
    pub info: Info,
    pub data: Data,
    pub person_info: PersonInfo,
    pub movie_link: MovieLink,
    pub complete_cast: CompleteCast,
}

pub fn job(c: &mut Catalog) -> JobFiles {
    // ----- RowIndexes: one int column of one file, read once and cached -----
    // JumpColumn::new(index, trans_index): index (phys_row -> id), then
    // trans_index (id -> phys_rows), joined on the id.

    // phys_rows(file) -> id. A home file's own id (where reverse FKs start) ...
    let title_id = RowIndex::row_to_id(c.path("title"), "id"); // phys_rows(title) -> movie id
    let name_id = RowIndex::row_to_id(c.path("name"), "id"); // phys_rows(name) -> person id
    // ... or a foreign-key column (where forward FKs start).
    let title_kind_id = RowIndex::row_to_id(c.path("title"), "kind_id"); // phys_rows(title) -> kind fk
    let mk_keyword_id = RowIndex::row_to_id(c.path("movie_keyword"), "keyword_id");
    let cast_person_id = RowIndex::row_to_id(c.path("cast_info"), "person_id");
    let cast_role_id = RowIndex::row_to_id(c.path("cast_info"), "role_id");
    let cast_char_id = RowIndex::row_to_id(c.path("cast_info"), "person_role_id");
    let mc_company_id = RowIndex::row_to_id(c.path("movie_companies"), "company_id");
    let mc_type_id = RowIndex::row_to_id(c.path("movie_companies"), "company_type_id");
    let mi_type_id = RowIndex::row_to_id(c.path("movie_info"), "info_type_id");
    let midx_type_id = RowIndex::row_to_id(c.path("movie_info_idx"), "info_type_id");
    let pi_type_id = RowIndex::row_to_id(c.path("person_info"), "info_type_id");
    let ml_linked_id = RowIndex::row_to_id(c.path("movie_link"), "linked_movie_id");
    let ml_type_id = RowIndex::row_to_id(c.path("movie_link"), "link_type_id");
    let cc_status_id = RowIndex::row_to_id(c.path("complete_cast"), "status_id");
    let cc_subject_id = RowIndex::row_to_id(c.path("complete_cast"), "subject_id");

    // id -> phys_rows(file). A foreign-key column (where reverse FKs end) ...
    let mc_movie_rows = RowIndex::id_to_rows(c.path("movie_companies"), "movie_id"); // movie fk -> phys_rows(movie_companies)
    let cast_movie_rows = RowIndex::id_to_rows(c.path("cast_info"), "movie_id");
    let mi_movie_rows = RowIndex::id_to_rows(c.path("movie_info"), "movie_id");
    let midx_movie_rows = RowIndex::id_to_rows(c.path("movie_info_idx"), "movie_id");
    let cc_movie_rows = RowIndex::id_to_rows(c.path("complete_cast"), "movie_id");
    let ml_movie_rows = RowIndex::id_to_rows(c.path("movie_link"), "movie_id");
    let ml_linked_rows = RowIndex::id_to_rows(c.path("movie_link"), "linked_movie_id");
    let mk_movie_rows = RowIndex::id_to_rows(c.path("movie_keyword"), "movie_id");
    let aka_title_movie_rows = RowIndex::id_to_rows(c.path("aka_title"), "movie_id");
    let aka_name_person_rows = RowIndex::id_to_rows(c.path("aka_name"), "person_id");
    let pi_person_rows = RowIndex::id_to_rows(c.path("person_info"), "person_id");
    // ... or a home file's own id (where forward FKs end).
    let title_rows = RowIndex::id_to_rows(c.path("title"), "id"); // movie id -> phys_rows(title)
    let name_rows = RowIndex::id_to_rows(c.path("name"), "id");
    let kind_type_rows = RowIndex::id_to_rows(c.path("kind_type"), "id");
    let keyword_rows = RowIndex::id_to_rows(c.path("keyword"), "id");
    let role_type_rows = RowIndex::id_to_rows(c.path("role_type"), "id");
    let char_name_rows = RowIndex::id_to_rows(c.path("char_name"), "id");
    let company_name_rows = RowIndex::id_to_rows(c.path("company_name"), "id");
    let company_type_rows = RowIndex::id_to_rows(c.path("company_type"), "id");
    let info_type_rows = RowIndex::id_to_rows(c.path("info_type"), "id");
    let link_type_rows = RowIndex::id_to_rows(c.path("link_type"), "id");
    let comp_cast_type_rows = RowIndex::id_to_rows(c.path("comp_cast_type"), "id");

    JobFiles {
        movie: Movie {
            id: c.key("title", "id"),
            title: c.col("title", "id", "title"),
            kind: Compose { a: JumpColumn::new(title_kind_id, kind_type_rows), b: c.col("kind_type", "id", "kind") },
            production_year: c.col("title", "id", "production_year"),
            episode_nr: c.col("title", "id", "episode_nr"),
            keyword: Compose {
                a: Compose {
                    a: JumpColumn::new(title_id, mk_movie_rows), // title row -> movie_keyword rows
                    b: JumpColumn::new(mk_keyword_id, keyword_rows), // movie_keyword row -> keyword row
                },
                b: c.col("keyword", "id", "keyword"),
            },
            company: JumpColumn::new(title_id, mc_movie_rows), // reverse FKs
            cast: JumpColumn::new(title_id, cast_movie_rows),
            info: JumpColumn::new(title_id, mi_movie_rows),
            data: JumpColumn::new(title_id, midx_movie_rows),
            complete_cast: JumpColumn::new(title_id, cc_movie_rows),
            link: JumpColumn::new(title_id, ml_movie_rows),
            linked_by: JumpColumn::new(title_id, ml_linked_rows),
            aka: Compose { a: JumpColumn::new(title_id, aka_title_movie_rows), b: c.col("aka_title", "id", "title") },
        },
        cast: Cast {
            id: c.key("cast_info", "id"),
            person: JumpColumn::new(cast_person_id, name_rows),
            role: Compose { a: JumpColumn::new(cast_role_id, role_type_rows), b: c.col("role_type", "id", "role") },
            note: c.col("cast_info", "id", "note"),
            character: Compose { a: JumpColumn::new(cast_char_id, char_name_rows), b: c.col("char_name", "id", "name") },
        },
        person: Person {
            id: c.key("name", "id"),
            name: c.col("name", "id", "name"),
            gender: c.col("name", "id", "gender"),
            alias: Compose { a: JumpColumn::new(name_id, aka_name_person_rows), b: c.col("aka_name", "id", "name") },
            bio: JumpColumn::new(name_id, pi_person_rows),
            name_pcode_cf: c.col("name", "id", "name_pcode_cf"),
        },
        company: Company {
            id: c.key("movie_companies", "id"),
            name: Compose { a: JumpColumn::new(mc_company_id, company_name_rows), b: c.col("company_name", "id", "name") },
            country: Compose { a: JumpColumn::new(mc_company_id, company_name_rows), b: c.col("company_name", "id", "country_code") },
            note: c.col("movie_companies", "id", "note"),
            ty: Compose { a: JumpColumn::new(mc_type_id, company_type_rows), b: c.col("company_type", "id", "kind") },
        },
        info: Info {
            id: c.key("movie_info", "id"),
            info: c.col("movie_info", "id", "info"),
            ty: Compose { a: JumpColumn::new(mi_type_id, info_type_rows), b: c.col("info_type", "id", "info") },
            note: c.col("movie_info", "id", "note"),
        },
        data: Data {
            id: c.key("movie_info_idx", "id"),
            text: c.col("movie_info_idx", "id", "info"),
            ty: Compose { a: JumpColumn::new(midx_type_id, info_type_rows), b: c.col("info_type", "id", "info") },
        },
        person_info: PersonInfo {
            id: c.key("person_info", "id"),
            info: c.col("person_info", "id", "info"),
            ty: Compose { a: JumpColumn::new(pi_type_id, info_type_rows), b: c.col("info_type", "id", "info") },
            note: c.col("person_info", "id", "note"),
        },
        movie_link: MovieLink {
            id: c.key("movie_link", "id"),
            target: JumpColumn::new(ml_linked_id, title_rows),
            ty: Compose { a: JumpColumn::new(ml_type_id, link_type_rows), b: c.col("link_type", "id", "link") },
        },
        complete_cast: CompleteCast {
            id: c.key("complete_cast", "id"),
            status: Compose { a: JumpColumn::new(cc_status_id, comp_cast_type_rows), b: c.col("comp_cast_type", "id", "kind") },
            subject: Compose { a: JumpColumn::new(cc_subject_id, comp_cast_type_rows), b: c.col("comp_cast_type", "id", "kind") },
        },
    }
}

// ===== In memory: what the sinks become (to_memory) ==============================
//
// As fileSchema.rs's Mem structs: one struct per entity, the same field names,
// so a query over the loaded data reads the same. Entity tags are written out
// (`Movie`, not `Self`), so the ids are the `Id<Movie>` the ColumnRefs load.
// A Lookup stays two relations composed.

pub type MemLookup<E, L, T> = Compose<Set<E, Id<L>>, Set<L, T>>;

#[derive(IntoQuery)]
pub struct MemMovie {
    #[primary_key]
    pub id: SparseKey<Movie>,
    pub title: Set<Movie, Str>,
    pub kind: MemLookup<Movie, KindType, Str>,
    pub production_year: Set<Movie, i64>,
    pub episode_nr: Set<Movie, i64>,
    pub keyword: Compose<Compose<Set<Movie, Id<MovieKeyword>>, Set<MovieKeyword, Id<Keyword>>>, Set<Keyword, Str>>,
    pub company: Set<Movie, Id<Company>>,
    pub cast: Set<Movie, Id<Cast>>,
    pub info: Set<Movie, Id<Info>>,
    pub data: Set<Movie, Id<Data>>,
    pub complete_cast: Set<Movie, Id<CompleteCast>>,
    pub link: Set<Movie, Id<MovieLink>>,
    pub linked_by: Set<Movie, Id<MovieLink>>,
    pub aka: MemLookup<Movie, AkaTitle, Str>,
}

#[derive(IntoQuery)]
pub struct MemCast {
    #[primary_key]
    pub id: SparseKey<Cast>,
    pub person: Set<Cast, Id<Person>>,
    pub role: MemLookup<Cast, RoleType, Str>,
    pub note: Set<Cast, Str>,
    pub character: MemLookup<Cast, CharName, Str>,
}

#[derive(IntoQuery)]
pub struct MemPerson {
    #[primary_key]
    pub id: SparseKey<Person>,
    pub name: Set<Person, Str>,
    pub gender: Set<Person, Str>,
    pub alias: MemLookup<Person, AkaName, Str>,
    pub bio: Set<Person, Id<PersonInfo>>,
    pub name_pcode_cf: Set<Person, Str>,
}

#[derive(IntoQuery)]
pub struct MemCompany {
    #[primary_key]
    pub id: SparseKey<Company>,
    pub name: MemLookup<Company, CompanyName, Str>,
    pub country: MemLookup<Company, CompanyName, Str>,
    pub note: Set<Company, Str>,
    pub ty: MemLookup<Company, CompanyType, Str>,
}

#[derive(IntoQuery)]
pub struct MemInfo {
    #[primary_key]
    pub id: SparseKey<Info>,
    pub info: Set<Info, Str>,
    pub ty: MemLookup<Info, InfoType, Str>,
    pub note: Set<Info, Str>,
}

#[derive(IntoQuery)]
pub struct MemData {
    #[primary_key]
    pub id: SparseKey<Data>,
    pub text: Set<Data, Str>,
    pub ty: MemLookup<Data, InfoType, Str>,
}

#[derive(IntoQuery)]
pub struct MemPersonInfo {
    #[primary_key]
    pub id: SparseKey<PersonInfo>,
    pub info: Set<PersonInfo, Str>,
    pub ty: MemLookup<PersonInfo, InfoType, Str>,
    pub note: Set<PersonInfo, Str>,
}

#[derive(IntoQuery)]
pub struct MemMovieLink {
    #[primary_key]
    pub id: SparseKey<MovieLink>,
    pub target: Set<MovieLink, Id<Movie>>,
    pub ty: MemLookup<MovieLink, LinkType, Str>,
}

#[derive(IntoQuery)]
pub struct MemCompleteCast {
    #[primary_key]
    pub id: SparseKey<CompleteCast>,
    pub status: MemLookup<CompleteCast, CompCastType, Str>,
    pub subject: MemLookup<CompleteCast, CompCastType, Str>,
}

pub struct MemJob {
    pub movie: MemMovie,
    pub cast: MemCast,
    pub person: MemPerson,
    pub company: MemCompany,
    pub info: MemInfo,
    pub data: MemData,
    pub person_info: MemPersonInfo,
    pub movie_link: MemMovieLink,
    pub complete_cast: MemCompleteCast,
}

impl JobFiles {
    /// The loaded columns as an in-memory db. An entity's `id` is exactly its
    /// id column's loaded keys (not the union of every column's keys), so a
    /// plan driving `mem.movie` drives only the movies the load kept.
    /// Unloaded columns come back empty (quietly: a JOB plan loads a handful
    /// of the ~60 columns). The sinks are left as they are; `clear()` resets them.
    pub fn to_memory(&self) -> MemJob {
        let (m, c, p) = (&self.movie, &self.cast, &self.person);
        let (co, i, d) = (&self.company, &self.info, &self.data);
        let (pi, ml, cc) = (&self.person_info, &self.movie_link, &self.complete_cast);
        MemJob {
            movie: MemMovie {
                id: mem_key(&m.id.keys()),
                title: mem(m.title.sink),
                kind: mem_lookup(&m.kind),
                production_year: mem(m.production_year.sink),
                episode_nr: mem(m.episode_nr.sink),
                keyword: Compose {
                    a: Compose { a: mem(m.keyword.a.a.sink), b: mem(m.keyword.a.b.sink) },
                    b: mem(m.keyword.b.sink),
                },
                company: mem(m.company.sink),
                cast: mem(m.cast.sink),
                info: mem(m.info.sink),
                data: mem(m.data.sink),
                complete_cast: mem(m.complete_cast.sink),
                link: mem(m.link.sink),
                linked_by: mem(m.linked_by.sink),
                aka: mem_lookup(&m.aka),
            },
            cast: MemCast {
                id: mem_key(&c.id.keys()),
                person: mem(c.person.sink),
                role: mem_lookup(&c.role),
                note: mem(c.note.sink),
                character: mem_lookup(&c.character),
            },
            person: MemPerson {
                id: mem_key(&p.id.keys()),
                name: mem(p.name.sink),
                gender: mem(p.gender.sink),
                alias: mem_lookup(&p.alias),
                bio: mem(p.bio.sink),
                name_pcode_cf: mem(p.name_pcode_cf.sink),
            },
            company: MemCompany {
                id: mem_key(&co.id.keys()),
                name: mem_lookup(&co.name),
                country: mem_lookup(&co.country),
                note: mem(co.note.sink),
                ty: mem_lookup(&co.ty),
            },
            info: MemInfo {
                id: mem_key(&i.id.keys()),
                info: mem(i.info.sink),
                ty: mem_lookup(&i.ty),
                note: mem(i.note.sink),
            },
            data: MemData { id: mem_key(&d.id.keys()), text: mem(d.text.sink), ty: mem_lookup(&d.ty) },
            person_info: MemPersonInfo {
                id: mem_key(&pi.id.keys()),
                info: mem(pi.info.sink),
                ty: mem_lookup(&pi.ty),
                note: mem(pi.note.sink),
            },
            movie_link: MemMovieLink {
                id: mem_key(&ml.id.keys()),
                target: mem(ml.target.sink),
                ty: mem_lookup(&ml.ty),
            },
            complete_cast: MemCompleteCast {
                id: mem_key(&cc.id.keys()),
                status: mem_lookup(&cc.status),
                subject: mem_lookup(&cc.subject),
            },
        }
    }
}

// A column's sink as a relation: a view of the loaded rows (no copy), or
// empty if the column wasn't loaded. Takes the sink, so a ColumnRef's and a
// JumpColumn's both work.
fn mem<E: 'static, T: Copy + 'static>(sink: &Sink<E, T>) -> Set<E, T> {
    match &*sink.borrow() {
        Some(rel) => MultiRel::from_csr(rel.offsets, rel.v),
        None => MultiRel::from_pairs(0, []),
    }
}

fn mem_lookup<E: 'static, L: 'static, T: Copy + 'static>(l: &Lookup<E, L, T>) -> MemLookup<E, L, T> {
    Compose { a: mem(l.a.sink), b: mem(l.b.sink) }
}

// The ids of E present in memory, as a SparseKey over 0..=max id with only
// these ids valid (as fileSchema.rs's `mem_key`). The Bitset is leaked because
// SparseUniverse holds a `&'static`.
fn mem_key<E: 'static>(ids: &[usize]) -> SparseKey<E> {
    let n = ids.iter().max().map_or(0, |&m| m + 1);
    let mut valid: Bitset<Id<E>> = Bitset::empty(Universe::<Id<E>>::new(n));
    for &i in ids {
        valid.set(Id::new(i));
    }
    SparseUniverse::new(n, Box::leak(Box::new(valid)))
}

// ===== clear =====================================================================

impl JobFiles {
    /// Forget every column's loaded rows. The JOB runner calls this after each
    /// query, so one query's sinks don't carry over into the next.
    pub fn clear(&self) {
        let Movie { id, title, kind, production_year, episode_nr, keyword, company, cast,
                    info, data, complete_cast, link, linked_by, aka } = &self.movie;
        id.clear();
        title.clear();
        kind.a.clear();
        kind.b.clear();
        production_year.clear();
        episode_nr.clear();
        keyword.a.a.clear();
        keyword.a.b.clear();
        keyword.b.clear();
        company.clear();
        cast.clear();
        info.clear();
        data.clear();
        complete_cast.clear();
        link.clear();
        linked_by.clear();
        aka.a.clear();
        aka.b.clear();

        let Cast { id, person, role, note, character } = &self.cast;
        id.clear();
        person.clear();
        role.a.clear();
        role.b.clear();
        note.clear();
        character.a.clear();
        character.b.clear();

        let Person { id, name, gender, alias, bio, name_pcode_cf } = &self.person;
        id.clear();
        name.clear();
        gender.clear();
        alias.a.clear();
        alias.b.clear();
        bio.clear();
        name_pcode_cf.clear();

        let Company { id, name, country, note, ty } = &self.company;
        id.clear();
        name.a.clear();
        name.b.clear();
        country.a.clear();
        country.b.clear();
        note.clear();
        ty.a.clear();
        ty.b.clear();

        let Info { id, info, ty, note } = &self.info;
        id.clear();
        info.clear();
        ty.a.clear();
        ty.b.clear();
        note.clear();

        let Data { id, text, ty } = &self.data;
        id.clear();
        text.clear();
        ty.a.clear();
        ty.b.clear();

        let PersonInfo { id, info, ty, note } = &self.person_info;
        id.clear();
        info.clear();
        ty.a.clear();
        ty.b.clear();
        note.clear();

        let MovieLink { id, target, ty } = &self.movie_link;
        id.clear();
        target.clear();
        ty.a.clear();
        ty.b.clear();

        let CompleteCast { id, status, subject } = &self.complete_cast;
        id.clear();
        status.a.clear();
        status.b.clear();
        subject.a.clear();
        subject.b.clear();
    }
}
