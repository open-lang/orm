# Roadmap

What orm still has to do. An item leaves this file in the change that lands
it, and the [changelog](../CHANGELOG.md) says what landed.

## 0.2

- Run the test suite against a live PostgreSQL server. Today the tests only compare the SQL text for it.
- `timeout_ms` on PostgreSQL. A repo takes the option, and only SQLite reads it.
- Primary keys of more than one column. `find`, `update` and `delete` need a single key column, so such a table has to use `upsert` with `conflict`, `update_all` and `delete_all`.
- Cursor pages over a column that can be null. A row with a null in an ordered column can be left out of the pages after the first.

- `@schema` in a program packaged with `olang build --app`. The fix belongs in olang, which does not find imported macros in the binary.
- An error for a column that a `define_table` schema does not have. It is `()` now, and a condition on it matches nothing.
- Upserts of many rows in one statement. One at a time, 5,000 rows took 388 ms, against 105 ms for the same SQL written by hand.
- A String in a `col_json` column. It is taken for JSON text already, so a plain word is written as it is and cannot be read back.

## Later

- `in_list` and preloads with more values than SQLite binds in one statement (32,766), split into several queries.
- The unique flag, columns and primary key of PostgreSQL tables in `introspect`, which answers only names and types for them now.
- Index columns and uniqueness in `check_drift`. It compares indexes by name.
- Renamed tables and columns in `diff_schemas`. A rename is a drop and an add now, which loses the data.
