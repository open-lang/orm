# Changelog

## Unreleased

New:

- `upsert_all` inserts or updates many rows, with several rows to a statement.
- Primary keys of more than one column, in the DDL, `find`, `update`, `upsert`, `delete` and `diff_schemas`.
- Rows of a `define_table` schema decode in less than half the time.

Changed:

- `postgres_repo` takes olang's `pg` module as `driver`: `postgres_repo(pool, { driver: pg })`. orm no longer names the module itself, so `olang check` passes on olang 1.1.3, which does not have it.
- Runs on the released olang 1.1.3. The first version used field shorthand and slices, which 1.1.3 does not have, and stopped with a parse error.
- A column with a `default` and no `not_null` can be `()` in the struct.
- A String in a `col_json` column is stored as a JSON string. It was taken for JSON text, and a plain word could not be read back.
- `or_where` is everything before it OR the new condition. It used to turn the ANDs before it into ORs.
- `update_all` and `delete_all` refuse a query with a limit, an offset, a join or a group. They ignored them, and reached rows the query left out.
- Every write checks the names and types of its columns before it runs.
- A condition or an order on a column that a `define_table` schema does not have is an error. It matched nothing.
- `@schema` refuses an option that is not a literal, which it used to skip.

Fixed:

- `eq` and `neq` with `()`, and `in_list` with a `()` in it, find the NULLs.
- `in_list` and preloads take more values than SQLite binds in a statement.
- `count` of a distinct or grouped query, and ordering by an alias.
- `find` and `delete` on an aliased table.
- `change` on a row with a preloaded relation.
- Cursor pages over NULLs and over rows that tie.
- `each_batch` loads the relations its query asks for. On PostgreSQL it keeps to the query's limit.
- An upsert moves the `lock` column on, and a changeset cannot set it.
- Times are written in UTC with a fixed width, so they sort as text.
- A locked SQLite database and a PostgreSQL deadlock are `SerializationFailure`, which `with_retry` tries again.
- An `Err` with a String from the body of a `transaction` keeps its words.
- Migrations: columns that SQLite's `ALTER TABLE` cannot add, NULLs in a column that becomes `not_null`, and defaults for bytes and JSON.
- `check_drift` reports a wrong primary key, unique column, index column, and nullability in both directions.

## 0.1.0

The first release.

- `@schema` writes a struct, a decoder and typed column handles from a table's declaration. `define_table` does the same at run time, with maps for rows.
- Queries are values: conditions, joins, grouping, subqueries and CTEs, compiled for SQLite or PostgreSQL.
- Changesets cast and validate input, and turn unique, foreign key and check violations into field errors.
- Inserts, updates, upserts, bulk inserts, soft deletes, optimistic locking, nested transactions and retries.
- Preloading for `has_many`, `has_one`, `belongs_to` and `many_to_many`, one query for each relation.
- Pages by cursor or offset, batches from a cursor, and `ods` frames in and out.
- DDL, schema diffs, SQLite table rebuilds, a migration runner and a drift check.
