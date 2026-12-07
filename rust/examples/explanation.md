## New Structures

### Index on the primary keys
- every primary key column for a file now has a `RowIndex` which is a cached map: `table_id->physical_id`. It is cached so that if we encounter/need it then it will be loaded if not already. (it's loaded on the first time when we have a column/file that references that file as a foreign key.)

### Enums: Row, Via(Index), Value



## Example 

```rust
movie.select(company.select(company_note))
```

### File Layout

#### Movie 
- movie_id : Row->Row
- company_fk: Row -> Via(Company.parquet)
- title: Row -> Value

#### Company
- company_id: Row -> Row
- company_note: Row -> Value

### Step 1: company_note
- First, `company_note` is loaded, which produces the `MultiRel(physical row_id's of Company.parquet, company_note value)`. This push ups a KeyFilter on the physical row_ids Company.parquet
### Step 2: company.select(company_note)
The end goal is to have a Relation physical_movie_id - > physical_company_id 
and also to push up a KeyFilter on which physical movie ids and values survived this. 
1. Read the `company` column and record the surviving values -- those take care of it. 

Alternative approach: the `company` column is a Row->Via(Company.parquet). This tells us to retrieve CompanyIndex (comp_ids -> physical_ids). We read our own Company column and so rather than performing the filtering and asking Load to do it, we will produce a Compse( MultiRel(phys_ids, comp_ids), CompanyIndex) # 



Next, the `company` column is loaded from Movie.parquet: we are given the KeyFilter built on the physical rows of Company.parquet; we convert this Keyfilter into a predicate on our `company` column by using the index/mapping for Company which maps `table_id -> physical_row_id`. We do not read our movie_id column, we instead just keep track of the physical row_ids pushed up to us as we read the `company` column. We produce `MultiRel(physical row ids of Movie, physical row_ids of company_fk)`. We again use the index to map the foreign keys we read/keep into the physical row_ids of the Company table. 
- in-memory, the result will then be `MultiRel(physical row_ids of Movie, company_note value)`

### Step 3: movie.select(company.select(company_note))
- We don't need to read the table's id columns, just need to produce the identity map `MultiRel(physical id, physical id )`, which will then match the product of the inner brackets, because its value matches the key.




movie.select(company.select(company_note))
547, 682, 828,

Movie: VecRel(physical_movie_row, movie_id)

Compose: 
a: movie.company: what it is raw: (Physical_movie_row, company_id
what we actually want: (Physical_movie_row, physical_company_row)
How to achieve: Compose( movie.company, Index(company) ) which will join on company_id
Then the Key and Vlue filter are just its keys and values like we want
The key is that we want the RHS to not just be a Via but another enum which should be like a Via(row idnex on column name)

b: company_note: (physical_company_row, company_note)




Compose ( MultiRel(physical_ids, physical_id movies), Compose(MultiRel(physical_ids_movie, physical_ids_company, MultiRel(physical_company, company_note value))))

Compose ( MultiRel(physical_ids, physical_id movies), Compose(MultiRel(physical_ids_movie, physical_ids_company, MultiRel(physical_company, company_note value))))


Compose ( MultiRel(physical_ids, physical_id movies), Compose( COmpose(MultRel(Physical_id_movie, pk_company), HashMap(pk_company, physical_id_company)),, VecRel(physical_company, company_note value))))



The difference between using the implicit mapping (Converting KeyFilter into a ColumnFilter for Parquet/testing membership in physical table) and composing is actually just when you apply the filter -- at load time (could be useful if u had kept track of row values, and which rows to skip). Or if you just load the full `company` column but then you return it after you compose -- (you would actually drive that relation and get the surviving keys and values that way).


### Via(file) -> Value
Currently, in our schema, Movie points to Company
but actually in SQL, its 

Movie 
movie_id ... 


Company
company_id 
movie_fk

-- could the same query work? movie.select(company.select(company_note))

movie: (row, row)
company: (row, row)  # just a plan is bad, we actually want Via(file) -> row// i think the mechanism is the same would just depend which side uou put it on -- the mechanism works, and it should be the same -- it's just rather than performing the direct hashmap you could just drive a compose between the two? The one difference is when you define 
company_note: (row, company_note_value)
