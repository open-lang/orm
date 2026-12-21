use index {
    schema, col_int, col_text, col_bool, col_json, col_timestamp, table_alias,
    sqlite_repo, recording_repo, recorded_queries, query_count, clear_recorded,
    from, select, where, join, group_by, having, order_by, limit,
    eq, gt, ilike, in_list, and_, count_all, as_alias, asc, desc,
    all, all_maps, one, one_or_err, find, count, exists, raw_query, raw_execute,
    format_error,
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
        prefs: col_json({ default: {} }),
        manager_id: col_int({}),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
}

@schema
let POSTS = {
    table: "posts",
    model: "Post",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ not_null: true }),
        title: col_text({ not_null: true }),
    },
}

fn seed_repo() = {
    let conn = unwrap(db.open(":memory:"))
    unwrap(db.execute(conn, "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL UNIQUE, name TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1, prefs TEXT NOT NULL DEFAULT '{}', manager_id INTEGER, deleted_at TEXT)"))
    unwrap(db.execute(conn, "CREATE TABLE posts (id INTEGER PRIMARY KEY AUTOINCREMENT, author_id INTEGER NOT NULL, title TEXT NOT NULL)"))
    unwrap(db.execute(conn, "INSERT INTO users (email, name, active, prefs, manager_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?)", ["ada@acme.com", "Ada", 1, "{\"role\":\"lead\"}", (), ()]))
    unwrap(db.execute(conn, "INSERT INTO users (email, name, active, prefs, manager_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?)", ["bob@acme.com", "Bob", 1, "{\"role\":\"dev\"}", 1, ()]))
    unwrap(db.execute(conn, "INSERT INTO users (email, name, active, prefs, manager_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?)", ["gone@acme.com", "Gone", 0, "{}", 1, "2026-01-01T00:00:00Z"]))
    unwrap(db.execute(conn, "INSERT INTO posts (author_id, title) VALUES (?, ?)", [1, "First"]))
    unwrap(db.execute(conn, "INSERT INTO posts (author_id, title) VALUES (?, ?)", [1, "Second"]))
    unwrap(db.execute(conn, "INSERT INTO posts (author_id, title) VALUES (?, ?)", [2, "Hello"]))
    recording_repo(sqlite_repo(conn))
}

test "all, one, one_or_err, find, count, and exists run against SQLite" {
    let repo = seed_repo()
    let active_users = unwrap(all(repo, from(USERS) |> order_by([asc(USERS.c.id)])))
    assert_eq(len(active_users), 2)
    assert_eq(typeof(active_users[0]), "User")
    assert_eq(active_users[0].name, "Ada")
    assert_eq(active_users[0].active, true)
    assert_eq(active_users[0].prefs.role, "lead")

    let found = unwrap(find(repo, USERS, 2))
    assert_eq(found.email, "bob@acme.com")

    let missing = find(repo, USERS, 999)
    assert_true(is_err(missing))
    match missing {
        Err(err) => assert_true(str.contains(format_error(err), "users/999")),
        Ok(_) => assert_true(false),
    }

    assert_eq(unwrap(one(repo, from(USERS) |> where(eq(USERS.c.email, "nobody@acme.com")))), ())
    assert_true(is_err(one_or_err(repo, from(USERS) |> where(eq(USERS.c.email, "nobody@acme.com")))))
    assert_true(is_err(one(repo, from(USERS))))

    assert_eq(unwrap(count(repo, from(USERS))), 2)
    assert_eq(unwrap(exists(repo, from(USERS) |> where(ilike(USERS.c.email, "ADA@%")))), true)
    assert_eq(unwrap(exists(repo, from(USERS) |> where(in_list(USERS.c.id, [])))), false)

    assert_eq(query_count(repo), 9)
    assert_true(len(recorded_queries(repo)[0].sql) > 0)
    clear_recorded(repo)
    assert_eq(query_count(repo), 0)
}

test "joins, aggregates, self-joins, and raw helpers" {
    let repo = seed_repo()
    let prolific = unwrap(all_maps(
        repo,
        from(USERS)
            |> select([USERS.c.name, as_alias(count_all(), "post_count")])
            |> join(POSTS, eq(POSTS.c.author_id, USERS.c.id))
            |> group_by([USERS.c.id, USERS.c.name])
            |> having(gt(count_all(), 1))
            |> order_by([desc(USERS.c.id)])
    ))
    assert_eq(len(prolific), 1)
    assert_eq(prolific[0].name, "Ada")
    assert_eq(prolific[0].post_count, 2)

    let mgr = table_alias(USERS, "m")
    let reports = unwrap(all(
        repo,
        from(USERS)
            |> select([as_alias(USERS.c.name, "employee"), as_alias(mgr.c.name, "manager")])
            |> join(mgr, eq(USERS.c.manager_id, mgr.c.id))
            |> where(and_([eq(USERS.c.active, true)]))
            |> limit(5)
    ))
    assert_eq(len(reports), 1)
    assert_eq(reports[0].employee, "Bob")
    assert_eq(reports[0].manager, "Ada")

    assert_eq(unwrap(raw_execute(repo, "INSERT INTO posts (author_id, title) VALUES (?, ?)", [2, "Raw"])), 1)
    let raw_rows = unwrap(raw_query(repo, "SELECT title FROM posts WHERE author_id = ?", [2]))
    assert_eq(len(raw_rows), 2)
}
