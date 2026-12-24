use index {
    define_table, table_alias,
    col_int, col_text, col_bool, col_json, col_timestamp,
    from, select, distinct, where, join, left_join, group_by, having, order_by,
    limit, offset, with_cte, with_deleted, only_deleted, for_update,
    eq, neq, lt, gt, ilike, in_list, between, is_null, is_not_null,
    and_, or_, not_, raw_expr, count_all, as_alias, asc, desc, in_subquery, exists_subquery,
    to_sql, compile_count, compile_insert, compile_insert_many,
    compile_update, compile_upsert, compile_delete_by_pk,
    classify_db_error, ForeignKeyViolation, format_error,
}

let USERS = define_table({
    table: "users",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        role: col_text({ not_null: true }),
        active: col_bool({ not_null: true, default: true }),
        prefs: col_json({ default: {} }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
})

let POSTS = define_table({
    table: "posts",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ not_null: true }),
        title: col_text({ not_null: true }),
        views: col_int({ not_null: true, default: 0 }),
    },
})

test "select compiles SQLite and Postgres placeholders, ilike, and soft delete" {
    let q = from(USERS)
        |> where(and_([eq(USERS.c.active, true), ilike(USERS.c.email, "%@acme.com")]))
        |> order_by([desc(USERS.c.id)])
        |> limit(10)
        |> offset(20)
        |> for_update

    let sq = to_sql(q, "sqlite")
    assert_eq(
        sq.sql,
        "SELECT \"users\".* FROM \"users\" WHERE ((\"users\".\"active\" = ?) AND LOWER(\"users\".\"email\") LIKE LOWER(?)) AND \"users\".\"deleted_at\" IS NULL ORDER BY \"users\".\"id\" DESC LIMIT ? OFFSET ?"
    )
    assert_eq(sq.params, [true, "%@acme.com", 10, 20])

    let pg_q = to_sql(q, "postgres")
    assert_eq(
        pg_q.sql,
        "SELECT \"users\".* FROM \"users\" WHERE ((\"users\".\"active\" = $1) AND (\"users\".\"email\" ILIKE $2)) AND \"users\".\"deleted_at\" IS NULL ORDER BY \"users\".\"id\" DESC LIMIT $3 OFFSET $4 FOR UPDATE"
    )
    assert_eq(pg_q.params, [true, "%@acme.com", 10, 20])
}

test "in_list uses IN on SQLite, ANY on Postgres, and 1 = 0 when empty" {
    let q = from(USERS) |> where(in_list(USERS.c.id, [1, 2, 3])) |> with_deleted
    assert_eq(to_sql(q, "sqlite").sql, "SELECT \"users\".* FROM \"users\" WHERE \"users\".\"id\" IN (?, ?, ?)")
    assert_eq(to_sql(q, "sqlite").params, [1, 2, 3])
    assert_eq(to_sql(q, "postgres").sql, "SELECT \"users\".* FROM \"users\" WHERE \"users\".\"id\" = ANY($1)")
    assert_eq(to_sql(q, "postgres").params, [[1, 2, 3]])

    let empty_q = from(USERS) |> where(in_list(USERS.c.id, [])) |> with_deleted
    assert_eq(to_sql(empty_q, "sqlite").sql, "SELECT \"users\".* FROM \"users\" WHERE 1 = 0")
    assert_eq(to_sql(empty_q, "postgres").sql, "SELECT \"users\".* FROM \"users\" WHERE 1 = 0")
}

test "raw_expr renumbers ? outside quotes for Postgres" {
    let q = from(USERS)
        |> where(raw_expr("coalesce(email, '?') = ? AND role <> ?", ["a@b.com", "guest"]))
        |> with_deleted
    let pg_q = to_sql(q, "postgres")
    assert_eq(pg_q.sql, "SELECT \"users\".* FROM \"users\" WHERE coalesce(email, '?') = $1 AND role <> $2")
    assert_eq(pg_q.params, ["a@b.com", "guest"])
}

test "only_deleted, joins, aliases, CTEs, subqueries, group_by, and having" {
    let deleted_q = from(USERS) |> only_deleted
    assert_true(str.contains(to_sql(deleted_q, "sqlite").sql, "\"users\".\"deleted_at\" IS NOT NULL"))

    let p_alias = table_alias(POSTS, "p")
    let big_authors = from(POSTS)
        |> select([POSTS.c.author_id])
        |> group_by([POSTS.c.author_id])
        |> having(gt(count_all(), 2))

    let q = from(USERS)
        |> with_cte("big", big_authors)
        |> distinct
        |> select([USERS.c.email, as_alias(p_alias.c.title, "post_title")])
        |> left_join(p_alias, eq(p_alias.c.author_id, USERS.c.id))
        |> where(or_([eq(USERS.c.role, "admin"), in_subquery(USERS.c.id, big_authors)]))
        |> where(not_(is_null(USERS.c.email)))
        |> where(is_not_null(p_alias.c.title))
        |> where(between(p_alias.c.views, 10, 100))
        |> where(neq(USERS.c.role, "banned"))
        |> order_by([asc(USERS.c.email, nulls: "LAST")])

    let pg_sql = to_sql(q, "postgres").sql
    assert_true(str.starts_with(pg_sql, "WITH \"big\" AS ("))
    assert_true(str.contains(pg_sql, "SELECT DISTINCT"))
    assert_true(str.contains(pg_sql, "LEFT JOIN \"posts\" AS \"p\" ON"))
    assert_true(str.contains(pg_sql, "HAVING (COUNT(*) > $1)"))
    assert_true(str.contains(pg_sql, "NULLS LAST"))
    assert_eq(len(to_sql(q, "postgres").params), 6)

    let c = compile_count(from(USERS) |> distinct |> with_deleted, "sqlite")
    assert_true(str.contains(c.sql, "FROM (SELECT DISTINCT"))
}

test "write SQL compilers encode dialect values and optimistic locks" {
    let ins_sq = compile_insert(USERS, #{ "email": "a@b.com", "active": true, "prefs": { theme: "dark" } }, "sqlite")
    assert_true(str.starts_with(ins_sq.sql, "INSERT INTO \"users\""))
    assert_true(str.ends_with(ins_sq.sql, "RETURNING *"))
    assert_true(contains(ins_sq.params, 1))
    assert_true(contains(ins_sq.params, "{\"theme\":\"dark\"}"))

    let upd_pg = compile_update(USERS, #{ "role": "admin" }, 42, 3, "postgres")
    assert_eq(
        upd_pg.sql,
        "UPDATE \"users\" SET \"role\" = $1, \"version\" = \"version\" + 1 WHERE \"id\" = $2 AND \"version\" = $3 RETURNING *"
    )
    assert_eq(upd_pg.params, ["admin", 42, 3])

    let ups = compile_upsert(USERS, #{ "email": "a@b.com", "role": "admin" }, ["email"], ["role"], "postgres")
    assert_true(str.contains(ups.sql, "ON CONFLICT (\"email\") DO UPDATE SET \"role\" = excluded.\"role\", \"version\" = \"users\".\"version\" + 1 RETURNING *"))

    let bulk = compile_insert_many(POSTS, ["author_id", "title"], [#{ "author_id": 1, "title": "A" }, #{ "author_id": 1, "title": "B" }], "postgres")
    assert_eq(bulk.sql, "INSERT INTO \"posts\" (\"author_id\", \"title\") VALUES ($1, $2), ($3, $4)")

    let del = compile_delete_by_pk(USERS, 9, "sqlite")
    assert_eq(del.sql, "DELETE FROM \"users\" WHERE \"id\" = ?")
    assert_eq(del.params, [9])
}

test "error classifier normalizes SQLite and Postgres errors" {
    let u = classify_db_error("sqlite", "UNIQUE constraint failed: users.email")
    assert_true(str.contains(format_error(u), "users.email"))

    let nn = classify_db_error("sqlite", "NOT NULL constraint failed: users.name")
    assert_true(str.contains(format_error(nn), "users.name"))

    let fk = classify_db_error("sqlite", "FOREIGN KEY constraint failed")
    assert_true(str.contains(format_error(fk), "foreign key"))

    let to = classify_db_error("sqlite", "db.query: timed out after 500 ms")
    assert_true(str.contains(format_error(to), "500"))

    match classify_db_error("postgres", "insert or update on table \"pets\" violates foreign key constraint \"pets_person_id_fkey\" [SQLSTATE 23503]") {
        ForeignKeyViolation(target, _) => assert_eq(target, "pets_person_id_fkey"),
        other => assert_eq(other, "a ForeignKeyViolation"),
    }
    let pg_u = classify_db_error("postgres", "duplicate key value violates unique constraint \"users_email_key\" [SQLSTATE 23505]")
    assert_true(str.contains(format_error(pg_u), "users_email_key"))

    let pg_s = classify_db_error("postgres", "could not serialize access [SQLSTATE 40001]")
    assert_true(str.contains(format_error(pg_s), "serialization"))
}

test "lt and exists_subquery compile cleanly" {
    let sub = from(POSTS) |> where(eq(POSTS.c.author_id, USERS.c.id))
    let q = from(USERS) |> where(and_([lt(USERS.c.id, 100), exists_subquery(sub)])) |> with_deleted
    let sq = to_sql(q, "sqlite")
    assert_true(str.contains(sq.sql, "EXISTS (SELECT \"posts\".* FROM \"posts\""))
    assert_eq(sq.params, [100])
}
