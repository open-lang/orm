# Roadmap

What orm still has to do. An item leaves this file in the change that lands
it, and the [changelog](../CHANGELOG.md) says what landed.

## 0.2

- Run the test suite against a live PostgreSQL server. Today the tests only compare the SQL text for it.
- `timeout_ms` on PostgreSQL. A repo takes the option, and only SQLite reads it.
- Primary keys of more than one column. `find`, `update` and `delete` need a single key column, so such a table has to use `upsert` with `conflict`, `update_all` and `delete_all`.
- Cursor pages over a column that can be null. A row with a null in an ordered column can be left out of the pages after the first.

## Later

- `in_list` and preloads with more values than SQLite binds in one statement (32,766), split into several queries.
- The unique flag, columns and primary key of PostgreSQL tables in `introspect`, which answers only names and types for them now.
- Index columns and uniqueness in `check_drift`. It compares indexes by name.
- Renamed tables and columns in `diff_schemas`. A rename is a drop and an add now, which loses the data.
