# orm

Typed records, queries, checked writes and migrations for
[olang](https://github.com/open-lang/olang), on SQLite and PostgreSQL. You
declare a table once. From that you get a struct for its rows, columns that
`olang check` knows by name, and SQL for either database.

```olang
use orm {
    schema, col_int, col_text, col_bool, col_timestamp,
    sqlite_memory, from, where, order_by, eq, asc, all,
    new_changeset, cast, validate_required, unique_constraint, insert,
}

@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        active: col_bool({ not_null: true, default: true }),
        created_at: col_timestamp({ auto_create: true }),
    },
}

let repo = unwrap(sqlite_memory({ schemas: [USERS] }))

let ada = new_changeset(USERS, #{ "email": "ada@example.com", "name": "Ada" })
    |> cast(["email", "name"])
    |> validate_required(["email", "name"])
    |> unique_constraint("email", "already taken")
println(unwrap(insert(repo, ada)).id)

let active = from(USERS) |> where(eq(USERS.c.active, true)) |> order_by([asc(USERS.c.name)])
for user in unwrap(all(repo, active)) { println(user.name) }
```

## Install

```bash
otc add open-lang/orm
```

It needs olang 1.2.2 or newer and has no dependencies. PostgreSQL goes through
olang's `pg` module, which is experimental in 1.2.2.

## What it has

| module | does |
|---|---|
| `lib/macro.ol` | `@schema` and `@model`, which write the struct and its decoder |
| `lib/schema.ol` | columns, relations, `define_table` for a table without a struct |
| `lib/expr.ol`, `lib/query.ol` | conditions and queries, as values |
| `lib/dialect.ol` | the SQL for each database |
| `lib/adapter.ol` | repos, reads, raw SQL, and a repo that records its queries for tests |
| `lib/changeset.ol` | casting, validation, database errors as field errors |
| `lib/write.ol` | insert, update, upsert, soft delete, optimistic locking, transactions |
| `lib/preload.ol` | relations loaded in one query each |
| `lib/stream.ol` | pages, batches, `ods` frames |
| `lib/migrate.ol` | DDL, the difference between two schemas, the migration runner |
| `lib/introspect.ol` | what the database has, and where it differs from the schemas |

The [guide](docs/guide.md) goes through each of them, and
[examples/blog.ol](examples/blog.ol) uses most of them in one file.

## Status

Version 0.2. The API can change before 1.0. The tests run against a real
SQLite database. For PostgreSQL they check the SQL text only: nothing here has
run against a live server yet. That is first on the [roadmap](docs/roadmap.md).

`@schema` does not work yet in a program packaged with `olang build --app` when
it is used in a module the main file imports. olang 1.2.2 does not find the
macro there, and the program stops when it starts. In the main file it works.
Elsewhere, use `define_table`.

## Development

```bash
tools/verify.sh
```

It checks the types, runs the tests and runs the example.

The PostgreSQL tests need a server, and do nothing without one. They make
databases of their own on it and drop them:

```bash
ORM_POSTGRES_URL=postgres://postgres:secret@127.0.0.1:5432/postgres olang test
```

## License

MIT. See [LICENSE](LICENSE).
