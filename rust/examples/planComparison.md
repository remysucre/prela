### Current Picture
- We have enums, Row, Via(index), Value, which specify how to take care of different kinds of ColumnRefs
- For a Via(index), there is an implicit join being performed by using the index to translate our file's foreign key column into the physical rows of the "home" file which allow us to output the necessary (physical_row_1, physical_row_2) relation. 


### Alternative Approach 
- we want to do less work at load time: build a "trans index" (e.g. physical_row -> foreign-key) and also perform the join in-memory rather than 'physically' through these jumps/filters while loading. 
- conceptually, we want:
    - `movie.select(company.select(company_name))`
    - which translates to `Compose(movie, Compose(company, company_name))`
    - where `company = Compose(movie_index, company_trans_index.inv()) `
    - where `movie_index`: (pk) physical_row(title.parquet)-> movie_id (pk)
    - and `company_trans_index`: physical_row(company.parquet) -> movie_id (fk) 

- In the case of a forward foreign-key, (e.g. if title.parquet stored a company_id foreign key then we would want):
    - `movie_trans_index`: (fk) physical_row(title.parquet) -> company_id (fk)
    - `company_index`: physical_row(company.parquet) -> company_id (pk)
    and thus have Compose()

- the issue is that in the first case, .inv() is bad because the reverse relation is a MultiRel. How many "primitives" should we cache? One for each direction? 

movie.select(company)

(movie_rows, movie_id), (movie_id, company_rows)

### Design Ideas

- Generalize the struct of a RowIndex to be built on foreignkey-physical row mappings as well (but we need a MultiRel for this)
- Separate the idea of traditional loading of a `ColumnRef` from a "jump column": let Load for ColumnRefs correspond to the simple cases of handling simple columns like `movie` or `company_name`, (Row->Row) and (Row->Value).
- Let Loading of the mappings be handled by a designated jump column structure 


    ```rust
    pub struct JumpCol:
        index: RowIndex
        trans_index: RowIndex
        sink 
    
    impl Load for RowIndex:
        type Out = VecRel/MultiRel;
        fn load(self, key_filter: KeyFilter, val_filter: KeyFilter, preds: Vec<Pred<T>>) -> (Self::Out, (KeyFilter, KeyFilter)){
            // 1. Load the full index if not already cached
            // 2. Construct a Rel by filtering the index using the filters onto the physical rows 
            // 3. output this Rel (either a Vec or MultiRel)
        }
    

    impl Load for JumpCol:
        type Out = Compose
        load(self, key_filter1: KeyFilter, key_filter2: KeyFilter, preds: Vec<Pred<T>>) -> (Self::Out, (KeyFilter, KeyFilter)){
            b, (ids_b, phys_rows_b) = b.load(All, key_filter2);
            a, (phys_rows_a, ids_a) = a.load(key_filter1, ids_b);
            
            b = b.into_iter().filter(|(id, _row)| ids_a.contains(id)).collect(); // for selectivity/exactness we need to keep only the foreign keys that are in both files which is why we need a further restriction now that we learn what IDs are in A -- if we didn't then the relation B could be way bigger than we need -- usually a "double pass" is omitted because of re-reading but since its cached then we can apply it?
            rows_b = Exact({ row for (_id, row) in b })  

            return Compose(a, b), (phys_rows_a, phys_rows_b);
        }

    ```

### Example Schema 
The "keyword" hops across title.parquet, movie_keyword, and keyword files, which is why we have to compose multiple jumps. Overall this seems to give quite a flexible schema in how we want to define jumps and what points to what.

```rust 
/*
let title_index          = RowIndex(phys_rows(title.pq)         -> movie_id)
let company_trans_index  = RowIndex(movie_fk                    -> phys_rows(movie_companies.pq))
let mk_movie_trans_index = RowIndex(movie_fk                    -> phys_rows(movie_keyword.pq))
let mk_keyword_index     = RowIndex(phys_rows(movie_keyword.pq) -> keyword_fk)
let keyword_trans_index  = RowIndex(keyword_id                  -> phys_rows(keyword.pq))
*/
    movie: Movie {
        id:      c.key("title", "id"),                                 
        title:   c.col("title", "id", "title"),                        
        company: JumpCol(title_index, company_trans_index),            
        keyword: Compose {
            a: Compose {
                a: JumpCol(title_index, mk_movie_trans_index),          
                b: JumpCol(mk_keyword_index, keyword_trans_index),      
            },
            b: c.col("keyword", "id", "keyword"),                       
        },
    },
```







