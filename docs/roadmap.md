# Roadmap

What orm still has to do. An item leaves this file in the change that lands
it, and the [changelog](../CHANGELOG.md) says what landed.

## 0.2

- Run the test suite against a live PostgreSQL server. Today the tests only compare the SQL text for it.
- `timeout_ms` on PostgreSQL. A repo takes the option, and only SQLite reads it.
- `@schema` in a program packaged with `olang build --app`. The fix belongs in olang, which does not find imported macros in the binary.

## Later

- The unique flag, columns and primary key of PostgreSQL tables in `introspect`, which answers only names and types for them now.
- Index columns, unique columns and primary keys of PostgreSQL tables in `check_drift`. It compares them on SQLite only.
- Triggers of a SQLite table that a migration rebuilds. They are dropped with the old table.
- Renamed tables and columns in `diff_schemas`. A rename is a drop and an add now, which loses the data.
