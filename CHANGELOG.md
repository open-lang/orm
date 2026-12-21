# Changelog

## 0.1.0

The first release.

- `@schema` writes a struct, a decoder and typed column handles from a table's declaration. `define_table` does the same at run time, with maps for rows.
- Queries are values: conditions, joins, grouping, subqueries and CTEs, compiled for SQLite or PostgreSQL.
- Changesets cast and validate input, and turn unique, foreign key and check violations into field errors.
- Inserts, updates, upserts, bulk inserts, soft deletes, optimistic locking, nested transactions and retries.
- Preloading for `has_many`, `has_one`, `belongs_to` and `many_to_many`, one query for each relation.
- Pages by cursor or offset, batches from a cursor, and `ods` frames in and out.
- DDL, schema diffs, SQLite table rebuilds, a migration runner and a drift check.
