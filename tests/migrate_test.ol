use index {
    schema, define_table,
    col_int, col_text, col_bool, col_json, col_timestamp,
    sqlite_memory, create_table_sql, create_indexes_sql, create_all,
    diff_schemas, has_destructive_ops, plan_to_step, migrate,
    introspect, check_drift,
    raw_execute, raw_query, count, from,
}

@schema
let USERS_V1 = {
    table: "users",
    model: "UserV1",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        legacy: col_text({}),
    },
    indexes: [
        { name: "idx_users_name", cols: ["name"], unique: false, where: () },
    ],
}

@schema
let USERS_V2 = {
    table: "users",
    model: "UserV2",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        active: col_bool({ not_null: true, default: true }),
        prefs: col_json({ default: {} }),
    },
    indexes: [
        { name: "idx_users_name", cols: ["name"], unique: false, where: () },
        { name: "idx_users_active", cols: ["active"], unique: false, where: () },
    ],
}

let AUDIT = define_table({
    table: "audit_logs",
    columns: {
        id: col_int({ pk: true, auto: true }),
        message: col_text({ not_null: true }),
        created_at: col_timestamp({ not_null: true }),
    },
})

test "DDL generation matches SQLite and Postgres types" {
    let sq = create_table_sql(USERS_V2, "sqlite")
    assert_true(str.contains(sq, "\"id\" INTEGER PRIMARY KEY AUTOINCREMENT"))
    assert_true(str.contains(sq, "\"active\" INTEGER NOT NULL DEFAULT 1"))
    assert_true(str.contains(sq, "\"prefs\" TEXT DEFAULT '{}'"))

    let pg_ddl = create_table_sql(USERS_V2, "postgres")
    assert_true(str.contains(pg_ddl, "\"id\" BIGSERIAL PRIMARY KEY"))
    assert_true(str.contains(pg_ddl, "\"active\" BOOLEAN NOT NULL DEFAULT TRUE"))
    assert_true(str.contains(pg_ddl, "\"prefs\" JSONB DEFAULT '{}'"))

    let idxs = create_indexes_sql(USERS_V2, "sqlite")
    assert_eq(len(idxs), 2)
    assert_true(str.contains(idxs[0], "idx_users_name"))
}

test "diff_schemas emits safe SQLite rebuild preserving existing rows" {
    let repo = unwrap(sqlite_memory({ schemas: [USERS_V1] }))
    assert_eq(unwrap(raw_execute(repo, "INSERT INTO users (email, name, legacy) VALUES (?, ?, ?)", ["ada@acme.com", "Ada", "old"])), 1)

    let plan = diff_schemas([USERS_V1], [USERS_V2, AUDIT], "sqlite")
    assert_true(has_destructive_ops(plan))
    assert_true(contains(plan.destructive, "drop column users.legacy"))

    let version = unwrap(migrate(repo, [plan_to_step(plan)]))
    assert_eq(version, 1)

    let rows = unwrap(raw_query(repo, "SELECT id, email, name, active FROM users"))
    assert_eq(len(rows), 1)
    assert_eq(rows[0].email, "ada@acme.com")
    assert_eq(rows[0].active, 1)

    assert_eq(unwrap(count(repo, from(AUDIT))), 0)
    assert_eq(unwrap(check_drift(repo, [USERS_V2, AUDIT])), [])
}

test "diff_schemas emits Postgres ALTER TABLE and DROP TABLE statements" {
    let plan = diff_schemas([USERS_V1, AUDIT], [USERS_V2], "postgres")
    assert_true(has_destructive_ops(plan))
    let joined = join(plan.statements, "\n")
    assert_true(str.contains(joined, "ADD COLUMN \"active\" BOOLEAN"))
    assert_true(str.contains(joined, "DROP COLUMN \"legacy\""))
    assert_true(str.contains(joined, "DROP TABLE IF EXISTS \"audit_logs\""))
    assert_true(str.contains(joined, "idx_users_active"))
}

test "introspect and check_drift catch missing columns, extra tables, and missing indexes" {
    let repo = unwrap(sqlite_memory())
    unwrap(create_all(repo, [USERS_V1]))
    assert_eq(unwrap(check_drift(repo, [USERS_V1])), [])

    let live = unwrap(introspect(repo))
    assert_eq(len(live), 1)
    assert_eq(live[0].table, "users")

    unwrap(raw_execute(repo, "CREATE TABLE stray (id INTEGER PRIMARY KEY)"))
    let drift = unwrap(check_drift(repo, [USERS_V2]))
    let kinds = map(drift, (d) => d.kind)
    assert_true(contains(kinds, "missing_column"))
    assert_true(contains(kinds, "extra_column"))
    assert_true(contains(kinds, "missing_index"))
    assert_true(contains(kinds, "extra_table"))
}
