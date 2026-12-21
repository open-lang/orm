//! Migrations that SQLite's ALTER TABLE cannot make, and the drift check.
use index { define_table, col_int, col_text, col_bytes, sqlite_memory, insert_all, all, from, raw_execute, diff_schemas, has_destructive_ops, plan_to_step, migrate, check_drift, create_table_sql }

fn table_t(columns, indexes = []) = define_table({ table: "t", columns: { id: col_int({ pk: true, auto: true }), ...columns }, indexes: indexes })

fn migrated(before, after) = {
    let repo = unwrap(sqlite_memory({ schemas: [before] }))
    unwrap(insert_all(repo, before, [#{ "a": () }, #{ "a": "kept" }]))
    unwrap(migrate(repo, [plan_to_step(diff_schemas([before], [after], "sqlite"))]))
    assert_eq(unwrap(check_drift(repo, [after])), [])
    unwrap(all(repo, from(after)))
}

test "a column SQLite cannot add is added by a rebuild, which destroys nothing" {
    let before = table_t({ a: col_text({}) })
    for column in [col_text({ unique: true }), col_int({ default: 1, references: { table: "t" } })] {
        let after = table_t({ a: col_text({}), b: column })
        assert_false(has_destructive_ops(diff_schemas([before], [after], "sqlite")))
        assert_eq(map(migrated(before, after), (row) => row.a), [(), "kept"])
    }
}

test "a column that takes no NULLs from now on gets its default" {
    let rows = migrated(table_t({ a: col_text({}) }), table_t({ a: col_text({ not_null: true, default: "none" }) }))
    assert_eq(map(rows, (row) => row.a), ["none", "kept"])
}

test "drift: nullability both ways, keys, unique columns and index columns" {
    let repo = unwrap(sqlite_memory())
    unwrap(raw_execute(repo, "CREATE TABLE t (id INTEGER, a TEXT NOT NULL, b TEXT UNIQUE)"))
    unwrap(raw_execute(repo, "CREATE INDEX i ON t (a)"))
    let declared = table_t({ a: col_text({}), b: col_text({}) }, [{ name: "i", cols: ["b"] }])
    assert_eq(map(unwrap(check_drift(repo, [declared])), (each) => each.kind), ["key_mismatch", "nullability_mismatch", "unique_mismatch", "index_mismatch"])
}

test "a bytes default is a bytes literal" {
    let t = table_t({ a: col_bytes({ default: bytes.from_string("hi") }) })
    assert_true(str.contains(create_table_sql(t, "sqlite"), "DEFAULT X'6869'"))
    assert_true(str.contains(create_table_sql(t, "postgres"), "DEFAULT '\\x6869'"))
}
