use index {
    define_table, table_alias,
    col_int, col_text, col_timestamp,
    sqlite_memory, from, where, order_by, offset,
    eq, asc, desc, sql_func, all, count, to_sql,
    raw_execute, raw_query,
    diff_schemas, plan_to_step, migrate, transaction,
    new_changeset, cast, unique_constraint, insert, upsert, update_all, delete_all,
    paginate_cursor,
    ForeignKeyViolation, ValidationFailed,
}

let AUTHORS = define_table({
    table: "authors",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({}),
        legacy: col_text({}),
    },
})

let AUTHORS_WITHOUT_LEGACY = define_table({
    table: "authors",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({}),
    },
})

let BOOKS = define_table({
    table: "books",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ references: { table: "authors", column: "id", on_delete: "CASCADE" } }),
    },
})

let ACCOUNTS = define_table({
    table: "accounts",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ unique: true }),
        email_alt: col_text({ unique: true }),
        credits: col_int({ not_null: true, default: 7 }),
        created_at: col_timestamp({ auto_create: true }),
    },
})

fn library_with_a_book() = {
    let repo = unwrap(sqlite_memory({ schemas: [AUTHORS, BOOKS] }))
    unwrap(raw_execute(repo, "INSERT INTO authors (name) VALUES ('Ada')"))
    unwrap(raw_execute(repo, "INSERT INTO books (author_id) VALUES (1)"))
    repo
}

test "rebuilding a SQLite table keeps the rows that refer to it" {
    let repo = library_with_a_book()
    let plan = diff_schemas([AUTHORS, BOOKS], [AUTHORS_WITHOUT_LEGACY, BOOKS], "sqlite")
    assert_eq(unwrap(migrate(repo, [plan_to_step(plan)])), 1)
    assert_eq(unwrap(count(repo, from(BOOKS))), 1)
    assert_eq(unwrap(raw_query(repo, "PRAGMA foreign_keys"))[0].foreign_keys, 1)
}

test "migrate reports references a step broke, and refuses a transaction" {
    let repo = library_with_a_book()
    match migrate(repo, [["DELETE FROM authors"]]) {
        Err(ForeignKeyViolation(_, _)) => assert_true(true),
        other => assert_eq(other, "a ForeignKeyViolation"),
    }
    assert_eq(unwrap(raw_query(repo, "PRAGMA foreign_keys"))[0].foreign_keys, 1)
    assert_true(is_err(transaction(repo, (tx) => migrate(tx, [["SELECT 1"]]))))
}

test "an index changed under the same name is made again" {
    let before = define_table({ table: "authors", columns: AUTHORS.columns, indexes: [{ name: "by_name", cols: ["name"] }] })
    let after = define_table({ table: "authors", columns: AUTHORS.columns, indexes: [{ name: "by_name", cols: ["name"], unique: true }] })
    assert_eq(diff_schemas([before], [before], "sqlite").statements, [])
    assert_eq(diff_schemas([before], [after], "sqlite").statements, [
        "DROP INDEX IF EXISTS \"by_name\"",
        "CREATE UNIQUE INDEX IF NOT EXISTS \"by_name\" ON \"authors\" (\"name\")",
    ])
}

test "a changed Postgres column gets a statement for each thing that changed" {
    let before = define_table({ table: "t", columns: { n: col_text({ unique: true, default: "0" }) } })
    let after = define_table({ table: "t", columns: { n: col_int({ not_null: true, default: 1, check: "n > 0", references: { table: "authors" } }) } })
    assert_eq(diff_schemas([before], [after], "postgres").statements, [
        "ALTER TABLE \"t\" ALTER COLUMN \"n\" DROP DEFAULT",
        "ALTER TABLE \"t\" ALTER COLUMN \"n\" TYPE BIGINT USING \"n\"::BIGINT",
        "ALTER TABLE \"t\" ALTER COLUMN \"n\" SET DEFAULT 1",
        "UPDATE \"t\" SET \"n\" = 1 WHERE \"n\" IS NULL",
        "ALTER TABLE \"t\" ALTER COLUMN \"n\" SET NOT NULL",
        "ALTER TABLE \"t\" DROP CONSTRAINT \"t_n_key\"",
        "ALTER TABLE \"t\" ADD CONSTRAINT \"t_n_check\" CHECK (n > 0)",
        "ALTER TABLE \"t\" ADD CONSTRAINT \"t_n_fkey\" FOREIGN KEY (\"n\") REFERENCES \"authors\" (\"id\")",
    ])
}

test "offset works without limit" {
    let repo = library_with_a_book()
    assert_eq(unwrap(all(repo, from(AUTHORS) |> offset(1))), [])
    assert_true(str.ends_with(to_sql(from(AUTHORS) |> offset(1), "postgres").sql, " OFFSET $1"))
}

test "upsert leaves columns the changeset does not have" {
    let repo = unwrap(sqlite_memory({ schemas: [ACCOUNTS] }))
    unwrap(raw_execute(repo, "INSERT INTO accounts (email, email_alt, credits, created_at) VALUES ('a', 'old', 42, 'then')"))
    let same = new_changeset(ACCOUNTS, #{ "email": "a" }) |> cast(["email"])
    let kept = unwrap(upsert(repo, same, { conflict: ["email"] }))
    assert_eq((kept.credits, kept.created_at), (42, "then"))
    let changed = new_changeset(ACCOUNTS, #{ "email": "a", "email_alt": "new" }) |> cast(["email", "email_alt"])
    let updated = unwrap(upsert(repo, changed, { conflict: ["email"] }))
    assert_eq((updated.email_alt, updated.credits, updated.created_at), ("new", 42, "then"))
}

test "update_all and delete_all take an aliased table" {
    let repo = library_with_a_book()
    let a = table_alias(AUTHORS, "a")
    assert_eq(unwrap(update_all(repo, from(a) |> where(eq(a.c.name, "Ada")), #{ "name": "Ada L" })), 1)
    assert_eq(unwrap(delete_all(repo, from(a) |> where(eq(a.c.name, "Ada L")))), 1)
}

test "cursor pagination refuses what a cursor cannot hold" {
    let repo = library_with_a_book()
    let by_expression = from(AUTHORS) |> order_by([asc(sql_func("LOWER", [AUTHORS.c.name])), desc(AUTHORS.c.id)])
    assert_true(is_err(paginate_cursor(repo, by_expression, { size: 1 })))
    let by_two = from(AUTHORS) |> order_by([asc(AUTHORS.c.name), desc(AUTHORS.c.id)])
    assert_true(is_err(paginate_cursor(repo, by_two, { size: 1, after: ["Ada"] })))
}

test "a unique violation goes to its own column's constraint" {
    let repo = unwrap(sqlite_memory({ schemas: [ACCOUNTS] }))
    let account = (email, alt) => new_changeset(ACCOUNTS, #{ "email": email, "email_alt": alt })
        |> cast(["email", "email_alt"])
        |> unique_constraint("email", "taken")
        |> unique_constraint("email_alt", "alt taken")
    unwrap(insert(repo, account("a", "x")))
    match insert(repo, account("b", "x")) {
        Err(ValidationFailed(errors)) => assert_eq(errors, #{ "email_alt": ["alt taken"] }),
        other => assert_eq(other, "a ValidationFailed"),
    }
}
