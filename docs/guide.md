# Guide

- [Tables](#tables)
- [Repos](#repos)
- [Queries](#queries)
- [Changesets and writes](#changesets-and-writes)
- [Transactions](#transactions)
- [Relations](#relations)
- [Pages, batches and frames](#pages-batches-and-frames)
- [Migrations](#migrations)
- [Errors](#errors)
- [Testing](#testing)

The examples build on each other and use these imports:

```olang
use orm {
    schema, define_table, table_alias,
    col_int, col_text, col_bool, col_timestamp, has_many, belongs_to,
    sqlite_repo, sqlite_memory, recording_repo, query_count,
    from, where, order_by, group_by, select, limit, join, left_join, preload_with, preload,
    eq, gt, ilike, in_list, and_, or_, asc, desc, count_all, as_alias, raw_expr,
    all, one, find, count, raw_query, to_sql,
    new_changeset, change, cast, validate_required, validate_length, validate_format, unique_constraint,
    insert, update, upsert, delete, hard_delete, restore, insert_all, upsert_all, update_all, delete_all, transaction,
    paginate_cursor, paginate_offset, each_batch, all_frame,
    diff_schemas, has_destructive_ops, plan_to_step, migrate, check_drift,
    format_error, ValidationFailed, StaleRecord,
}
```

## Tables

`@schema` goes on a `let` whose value is a record literal. It reads the
literal while compiling, so the columns have to be written there, each with a
`col_*` call.

```olang
@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        created_at: col_timestamp({ auto_create: true }),
        updated_at: col_timestamp({ auto_update: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
    relations: {
        posts: has_many("posts", { fk: "author_id" }),
    },
}

@schema
let POSTS = {
    table: "posts",
    model: "Post",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ not_null: true, references: { table: "users", column: "id", on_delete: "CASCADE" } }),
        title: col_text({ not_null: true }),
        views: col_int({ not_null: true, default: 0 }),
        published: col_bool({ not_null: true, default: false }),
    },
    indexes: [
        { name: "posts_by_author", cols: ["author_id"], unique: false, where: () },
    ],
    relations: {
        author: belongs_to("users", { fk: "author_id" }),
    },
}
```

This declares a struct `User`, the functions `decode_user` and `encode_user`,
and `USERS` itself. `USERS.c.email` is the column, and `olang check` reports a
name that is not there. Without `model` the struct is named after the table:
`users` gives `User`.

The column types are `col_int`, `col_float`, `col_text`, `col_bool`,
`col_bytes`, `col_json`, `col_timestamp`, `col_date` and `col_uuid`. Their
options:

| option | means |
|---|---|
| `pk`, `auto` | the primary key, and that the database numbers it |
| `not_null`, `unique`, `default`, `check` | as in SQL; `check` is the SQL condition |
| `references` | `{ table, column, on_delete }` |
| `lock` | an integer that goes up with each update, for optimistic locking |
| `auto_create`, `auto_update` | the time of the insert, and of the last write |
| `soft_delete` | the time of the delete; `delete` sets it, and queries leave those rows out |

A column with none of `pk`, `not_null`, `auto_create` and `auto_update` can
be `()` in the struct. A `default` alone does not change that: the database
still takes a NULL there.

Give `pk` to more than one column and they are the key together. `find`,
`delete` and `hard_delete` then take a record with those columns, such as
`find(repo, READINGS, { id: "a1", kind: "article" })`.

A `col_json` column keeps any value JSON can hold. A String goes in as a JSON
string, so pass the value itself and not JSON text.

`define_table` takes the same record when the program runs. Its rows are maps,
and `olang check` does not know its columns. A condition or an order on a
misspelled `USERS.c.emial` stops the program with an error when it runs.

A program packaged with `olang build --app` can use `@schema` in its main file
only. In a module the main file imports it has to use `define_table`, because
olang 1.2.2 does not find imported macros there.

`@model` goes on a struct you wrote yourself and adds only `decode_…` and
`encode_…`, for rows that come from raw SQL.

## Repos

A repo is a connection with the schemas it knows. `sqlite_repo` takes what
`db.open` answers. `postgres_repo` takes what `pg.connect` answers:
`postgres_repo(pool, { schemas: [USERS] })`.
`sqlite_memory` opens a database in memory, turns foreign keys on and creates
the tables.

```olang
let repo = unwrap(sqlite_memory({ schemas: [USERS, POSTS] }))
```

`sqlite_repo` leaves the connection as it is, so turn foreign keys on
yourself if you want them:

```olang
let file = unwrap(db.open(":memory:"))
unwrap(db.execute(file, "PRAGMA foreign_keys = ON"))
let on_file = sqlite_repo(file, { schemas: [USERS, POSTS], timeout_ms: 2000 })
```

The options are `schemas`, `timeout_ms` (SQLite only), and `log` with
`slow_ms`: a function called with every query that took at least that long.

## Queries

A query is a value. Each step answers a new one, so you can keep a query and
build others from it. Nothing runs until `all`, `one`, `count` or another
read gets it.

```olang
let popular = from(POSTS) |> where(gt(POSTS.c.views, 100))
let newest = popular |> order_by([desc(POSTS.c.id)]) |> limit(10)

let posts = unwrap(all(repo, newest))        // a list of Post
let how_many = unwrap(count(repo, popular))
println(to_sql(newest, "postgres").sql)
```

Several `where` steps are joined with AND. `and_` and `or_` take lists.
`or_where` puts OR between everything before it and its own condition.
`eq(column, ())` is `IS NULL` and `neq(column, ())` is `IS NOT NULL`. The
other comparisons raise an error on `()`.

`one` answers `()` when nothing matches and an error when more than one row
does. `find` takes a primary key and answers `NotFound` when there is no such
row.

With `select` the rows are maps, because they no longer fit the struct:

```olang
let per_author = from(POSTS)
    |> select([POSTS.c.author_id, as_alias(count_all(), "posts")])
    |> group_by([POSTS.c.author_id])
for row in unwrap(all(repo, per_author)) { println(`${row.author_id}: ${row.posts}`) }
```

A join takes a table and a condition. `table_alias` gives a table a second
name, for joining it to itself.

```olang
let by_ada = from(POSTS)
    |> join(USERS, eq(POSTS.c.author_id, USERS.c.id))
    |> where(ilike(USERS.c.name, "ada%"))
println(len(unwrap(all(repo, by_ada))))
```

`raw_expr` puts SQL inside a query, and `raw_query` and `raw_execute` run a
whole statement. `raw_expr` takes `?` for its values on both databases.
`raw_query` sends your text as it is, so there PostgreSQL needs `$1`.

```olang
let long_titles = from(POSTS) |> where(raw_expr("LENGTH(title) > ?", [40]))
println(len(unwrap(all(repo, long_titles))))
```

Never build SQL text from input. Values given to `eq`, `raw_expr` and the
others are bound as parameters. The name in `sql_func` and the text of
`raw_expr` are not.

## Changesets and writes

A changeset holds the input for one row and what is wrong with it. `cast`
names the fields the input may set and ignores the rest.

```olang
fn user_changeset(params) =
    new_changeset(USERS, params)
        |> cast(["email", "name"])
        |> validate_required(["email", "name"])
        |> validate_format("email", "@", "must contain @")
        |> validate_length("name", { max: 80 })
        |> unique_constraint("email", "already taken")

let ada = unwrap(insert(repo, user_changeset(#{ "email": "ada@example.com", "name": "Ada" })))

match insert(repo, user_changeset(#{ "email": "ada@example.com", "name": "" })) {
    Err(ValidationFailed(errors)) => println(errors),    // #{"name": ["is required"]}
    _ => (),
}
```

The database finds a taken email, and `unique_constraint` says which field to
put that on and with what message. `foreign_key_constraint` and
`check_constraint` do the same for theirs.

`change` starts from a row and keeps the fields that differ. It takes any
column of the table, so give it only fields you chose, or go through
`new_changeset` and `cast` for input from outside.

```olang
let renamed = unwrap(update(repo, change(ada, USERS, #{ "name": "Ada Lovelace" })))
println(renamed.version)    // 2

match update(repo, change(ada, USERS, #{ "name": "Someone else" })) {
    Err(StaleRecord(_, id)) => println(`${id} changed since it was read`),
    _ => (),
}
```

The second update fails because `ada` still has version 1. That check needs a
`lock` column.

`upsert` inserts, or updates the row that has the same `conflict` columns. It
overwrites the columns the changeset has. `set` names them instead. Defaults
and `auto_create` columns are written only when the row is new.

```olang
let again = user_changeset(#{ "email": "ada@example.com", "name": "Ada K." })
println(unwrap(upsert(repo, again, { conflict: ["email"] })).id)    // 1
```

`delete` sets the `soft_delete` column when the table has one and deletes the
row when it does not. `restore` undoes the first, `hard_delete` always deletes,
and `with_deleted` and `only_deleted` put deleted rows back in a query.

`insert_all`, `upsert_all`, `update_all` and `delete_all` work on many rows
with no changeset. Only the column names and types are checked, as they are
in every write: a wrong one is a `ValidationFailed`, and nothing is written.

```olang
unwrap(insert_all(repo, POSTS, [
    #{ "author_id": ada.id, "title": "Notes on the engine", "views": 120, "published": true },
    #{ "author_id": ada.id, "title": "A draft", "views": 3 },
]))
unwrap(update_all(repo, from(POSTS) |> where(eq(POSTS.c.title, "A draft")), #{ "views": 0 }))
```

`upsert_all` takes the options of `upsert`. When two of its rows have the same
key, the last one is written.

`update_all` and `delete_all` take a query with conditions only. With a
`limit`, an `offset`, a join or a group they answer an error, since the
statement would reach rows the query leaves out. `delete_all` removes the rows
for good, also from a table with a `soft_delete` column.

## Transactions

`transaction` commits when the function answers `Ok` and rolls back when it
answers `Err`. Use the repo it passes in. One inside another is a savepoint.

```olang
let moved = transaction(repo, (tx) => {
    let bob = insert(tx, user_changeset(#{ "email": "bob@example.com", "name": "Bob" }))?
    update_all(tx, from(POSTS) |> where(eq(POSTS.c.title, "A draft")), #{ "author_id": bob.id })
})
println(moved)    // Ok(1)
```

`with_retry` runs a transaction again, three times unless told otherwise,
after a `SerializationFailure`. That is a serialization failure or a deadlock
on PostgreSQL, and a locked database on SQLite.

## Relations

`preload` loads a relation with one query, however many rows ask for it.
`preload_with` also changes that query. A path such as `"posts.author"`
goes on to the next table. The repo has to know the schemas involved.

```olang
let authors = unwrap(all(repo, from(USERS)
    |> order_by([asc(USERS.c.id)])
    |> preload_with("posts", (q) => q |> where(eq(POSTS.c.published, true)))))
for author in authors { println(`${author.name}: ${len(author.posts)}`) }
```

Rows with a preloaded relation are maps, since the struct has no field for it.
A `limit` in `preload_with` counts all the loaded rows together, and is not a
limit for each parent.

`many_to_many` needs the table between, and its two columns:
`many_to_many("tags", { through: "post_tags", fk: "post_id", other_fk: "tag_id" })`.

## Pages, batches and frames

`paginate_cursor` continues after the last row of the page before, so a row
added meanwhile does not shift the pages. The primary key is added to the
order when it is not in it, so rows that tie are not skipped. With `select`,
the ordered columns and the key have to be among the selected ones.

```olang
let ordered = from(POSTS) |> order_by([desc(POSTS.c.views), desc(POSTS.c.id)])
let first_page = unwrap(paginate_cursor(repo, ordered, { size: 1 }))
let second_page = unwrap(paginate_cursor(repo, ordered, { size: 1, after: first_page.next_cursor }))
println(second_page.items[0].title)
```

`paginate_offset` takes `page` and `page_size` and also counts the rows.

`each_batch` calls a function with a list of rows at a time and stops when it
answers `false`. `all_frame` gives the result as an `ods` frame, and
`insert_frame` writes one to a table.

```olang
unwrap(each_batch(repo, from(POSTS), 500, (batch) => { println(len(batch)); true }))
println(unwrap(all_frame(repo, from(POSTS)))["views"].sum())
```

## Migrations

`migrate` takes a list of steps, each a list of SQL statements. It records in
the database how many have run and runs only the new ones. Add steps at the
end, and don't change one that has shipped.

`diff_schemas` writes the statements between two versions of the schemas. Run
it while developing and read what it says, then keep the statements in your
program as the next step.

```olang
let POSTS_WITH_SLUG = define_table({
    table: "posts",
    columns: { ...POSTS.columns, slug: col_text({}) },
    indexes: POSTS.indexes,
})
let plan = diff_schemas([USERS, POSTS], [USERS, POSTS_WITH_SLUG], "sqlite")
println(plan.statements)
assert_eq(has_destructive_ops(plan), false)
println(migrate(repo, [plan_to_step(plan)]))    // Ok(1)
println(check_drift(repo, [USERS, POSTS_WITH_SLUG]))    // Ok([])
```

A renamed column is a drop and an add to `diff_schemas`, and the data in it is
lost, so write that statement by hand. `plan.destructive` lists what drops or
alters something.

SQLite cannot alter a column, so a change to one copies the table into a new
one. Dropping the old table with foreign keys on would delete the rows that
refer to it. `migrate` turns them off for the steps and on again after, and
answers a `ForeignKeyViolation` if the steps left rows that refer to nothing.
Run these statements with `migrate`: `db.migrate` alone does not do this.
The copy does not take the table's triggers along, so create those again in
the same step.

`check_drift` compares the database with the schemas and lists the tables,
columns, types, nullability and indexes that differ. On SQLite it also compares
the primary key, the unique columns and the columns of each index.

## Errors

Every call answers `Result` with an `OrmError`: `NotFound`, `MultipleRows`,
`ValidationFailed`, `UniqueViolation`, `ForeignKeyViolation`,
`NotNullViolation`, `CheckViolation`, `StaleRecord`, `SerializationFailure`,
`DecodeFailed`, `Timeout` or `SqlError`. `format_error` makes one line of it.

```olang
match find(repo, USERS, 999) {
    Ok(user) => println(user.name),
    Err(why) => println(format_error(why)),    // not found: users/999
}
```

## Testing

`sqlite_memory` gives each test its own database. `recording_repo` keeps the
queries that ran, so a test can hold their number:

```olang
let watched = recording_repo(repo)
unwrap(all(watched, from(USERS) |> preload("posts")))
assert_eq(query_count(watched), 2)
```
