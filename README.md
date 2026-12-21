# orm

A typed, immutable Data Mapper and query builder for [olang](https://github.com/open-lang/olang), targeting SQLite (`db`) and PostgreSQL (`pg`) with one API.

## Quick start

```olang
use orm {
    schema, col_int, col_text, col_bool, col_timestamp, has_many,
    sqlite_memory, from, where, order_by, preload,
    eq, asc, all, new_changeset, cast, validate_required, unique_constraint, insert,
}

@schema
share let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        active: col_bool({ not_null: true, default: true }),
        created_at: col_timestamp({ auto_create: true }),
    },
    relations: {
        posts: has_many("posts", { fk: "author_id" }),
    },
}

let repo = unwrap(sqlite_memory({ schemas: [USERS] }))
let cs = new_changeset(USERS, #{ "email": "ada@acme.com", "name": "Ada" })
    |> cast(["email", "name"])
    |> validate_required(["email", "name"])
    |> unique_constraint("email", "already taken")

let user = unwrap(insert(repo, cs))
let active = unwrap(all(repo, from(USERS) |> where(eq(USERS.c.active, true)) |> order_by([asc(USERS.c.id)])))
```

`@schema` expands into:
- a nominal `struct` (`User`),
- inline `decode_user` / `encode_user` functions (handling SQLite `0/1` booleans, JSON text, and nullables),
- a table descriptor with a fixed `USERS.c` column-handle record checked statically by `olang check`.

## Modules

| Module | Does |
|---|---|
| `lib/error.ol` | Closed `OrmError` enum and SQLite/Postgres error classification |
| `lib/schema.ol` | Column/relation builders, `define_table`, `table_alias`, dynamic codecs |
| `lib/macro.ol` | `@schema` and `@model` compile-time decorators |
| `lib/expr.ol` | Expression AST, predicates, aggregates, raw SQL, order terms |
| `lib/query.ol` | Immutable pipeline query builder |
| `lib/dialect.ol` | SQLite and Postgres SQL compiler (`?` vs `$n`, `IN` vs `ANY`, `ILIKE`, CTEs) |
| `lib/adapter.ol` | `Repo` wrappers (`sqlite_repo`, `postgres_repo`, `recording_repo`) and reads |
| `lib/changeset.ol` | Casting, dirty diffing, validators, and DB constraint mapping |
| `lib/write.ol` | `insert`, `update`, `upsert`, soft/hard delete, chunked `insert_all`, optimistic locking, nested savepoint transactions, `with_retry` |
| `lib/preload.ol` | Batched N+1-free preloading (`has_many`, `has_one`, `belongs_to`, `many_to_many`, nested paths) |
| `lib/stream.ol` | Cursor/offset pagination, `db.cursor` streaming with cancellation, `ods.Frame` bridge |
| `lib/migrate.ol` | DDL generation, `diff_schemas`, SQLite safe table rebuilds, `migrate`, `sqlite_memory` |
| `lib/introspect.ol` | Live schema introspection and `check_drift` |

## Development

```bash
olang check .
olang test
olang examples/blog.ol
tools/verify.sh
```

## License

MIT
