//! What goes into a table and into a condition: types, NULLs, JSON, keys.
use index {
    schema, define_table, table_alias, pk_columns,
    col_int, col_text, col_bool, col_json, col_float, col_date, col_timestamp, has_many,
    sqlite_memory, recording_repo, query_count, from, where, or_where, order_by, group_by, select, distinct, limit, offset, join, preload,
    eq, neq, gt, in_list, not_, asc, desc, count_all, as_alias, param,
    all, one, find, count, raw_query, raw_execute, to_sql, compile_count, create_table_sql,
    new_changeset, change, cast, put_change,
    insert, update, upsert, delete, hard_delete, insert_all, upsert_all, update_all, delete_all, transaction,
    paginate_cursor, paginate_offset, each_batch, all_frame, classify_db_error,
    ValidationFailed, StaleRecord, NotFound, SerializationFailure, SqlError,
}

@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({ not_null: true }),
        age: col_int({}),
        score: col_float({}),
        born: col_date({}),
        prefs: col_json({ default: {} }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        updated_at: col_timestamp({ auto_update: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
    relations: { posts: has_many("posts", { fk: "user_id" }) },
}

@schema
let POSTS = {
    table: "posts",
    model: "Post",
    columns: {
        id: col_int({ pk: true, auto: true }),
        user_id: col_int({}),
        title: col_text({}),
    },
}

let READINGS = define_table({
    table: "readings",
    columns: {
        id: col_text({ pk: true }),
        kind: col_text({ pk: true }),
        data: col_text({ not_null: true }),
    },
})

fn fresh() = unwrap(sqlite_memory({ schemas: [USERS, POSTS, READINGS] }))
fn add(repo, fields) = unwrap(insert(repo, new_changeset(USERS, fields) |> cast(["name", "age", "score", "born", "prefs"])))
fn names(rows) = map(rows, (row) => row.name)

test "a value of the wrong type is a field error, and nothing is written" {
    let repo = fresh()
    let ada = add(repo, #{ "name": "Ada" })
    let wrong = new_changeset(USERS, #{ "name": "Bob", "age": "old" }) |> cast(["name", "age"])
    let expected = Err(ValidationFailed(#{ "age": ["must be an Int"] }))
    assert_eq(insert(repo, wrong), expected)
    assert_eq(upsert(repo, wrong), expected)
    assert_eq(update(repo, change(ada, USERS, #{ "age": "old" })), expected)
    assert_eq(insert_all(repo, USERS, [#{ "name": "Bob", "age": "old" }]), expected)
    assert_eq(update_all(repo, from(USERS), #{ "age": "old" }), expected)
    assert_eq(insert(repo, new_changeset(USERS, #{}) |> put_change("nmae", "x")), Err(ValidationFailed(#{ "nmae": ["is not a column"] })))
    assert_eq(unwrap(count(repo, from(USERS))), 1)
}

test "JSON columns give back what was put in, strings and null too" {
    let repo = fresh()
    for value in ["plain", "{\"a\": 1}", [1, "two"], 3, true] {
        assert_eq(add(repo, #{ "name": "j", "prefs": value }).prefs, value)
    }
    assert_eq(add(repo, #{ "name": "j", "prefs": () }).prefs, ())
    assert_eq(add(repo, #{ "name": "j" }).prefs, {})
}

test "an Int in a float column and a Date in a date column" {
    let repo = fresh()
    let row = add(repo, #{ "name": "x", "score": 3, "born": unwrap(dates.date(1815, 12, 10)) })
    assert_eq((row.score, row.born), (3.0, "1815-12-10"))
}

test "times are written in UTC, so they sort" {
    assert_true(str.ends_with(add(fresh(), #{ "name": "x" }).updated_at, "Z"))
}

test "conditions on () are IS NULL" {
    let repo = fresh()
    add(repo, #{ "name": "a", "age": 1 })
    add(repo, #{ "name": "b" })
    add(repo, #{ "name": "c", "age": 3 })
    let of = (condition) => names(unwrap(all(repo, from(USERS) |> where(condition) |> order_by([asc(USERS.c.id)]))))
    assert_eq(of(eq(USERS.c.age, ())), ["b"])
    assert_eq(of(neq(USERS.c.age, ())), ["a", "c"])
    assert_eq(of(in_list(USERS.c.age, [1, ()])), ["a", "b"])
    assert_eq(of(not_(in_list(USERS.c.age, [1]))), ["c"])
}

test "a column that is not there is an error, not an empty answer" {
    assert_true(is_err(attempt(() => eq(READINGS.c.knid, "a"))))
    assert_true(is_err(attempt(() => order_by(from(READINGS), [asc(READINGS.c.knid)]))))
    assert_true(is_err(attempt(() => gt(READINGS.c.id, ()))))
    assert_true(is_ok(all(fresh(), from(USERS) |> where(gt(USERS.c.id, param(()))))))
}

test "or_where is everything before it, or the new condition" {
    let repo = fresh()
    for (name, age) in [("a", 1), ("a", 2), ("b", 3)] { add(repo, #{ "name": name, "age": age }) }
    let q = from(USERS) |> where(eq(USERS.c.name, "a")) |> where(eq(USERS.c.age, 1)) |> or_where(eq(USERS.c.age, 3))
    assert_eq(map(unwrap(all(repo, q)), (row) => row.age), [1, 3])
}

test "in_list takes more values than SQLite binds" {
    let repo = fresh()
    for name in ["a", "b", "c"] { add(repo, #{ "name": name }) }
    assert_eq(unwrap(count(repo, from(USERS) |> where(in_list(USERS.c.id, range(2, 50000))))), 2)
    assert_eq(unwrap(count(repo, from(USERS) |> where(in_list(USERS.c.name, ["a"] + map(range(0, 40000), (i) => `n${i}`))))), 1)
}

test "count counts what the query selects" {
    let repo = fresh()
    unwrap(insert_all(repo, POSTS, map(["x", "x", "y"], (title) => #{ "title": title })))
    assert_eq(unwrap(count(repo, from(POSTS) |> select([POSTS.c.title]) |> distinct)), 2)
    assert_eq(unwrap(count(repo, from(POSTS) |> group_by([POSTS.c.title]))), 2)
    assert_false(str.contains(compile_count(from(POSTS) |> group_by([POSTS.c.title]), "postgres").sql, ".*"))
}

test "order_by takes an alias" {
    let repo = fresh()
    unwrap(insert_all(repo, POSTS, map(["y", "x", "x"], (title) => #{ "title": title })))
    let how_many = as_alias(count_all(), "how_many")
    let q = from(POSTS) |> select([POSTS.c.title, how_many]) |> group_by([POSTS.c.title]) |> order_by([desc(how_many)])
    assert_eq(map(unwrap(all(repo, q)), (row) => (row.title, row.how_many)), [("x", 2), ("y", 1)])
}

test "keys of two columns: DDL, find, update, upsert and delete" {
    let repo = fresh()
    assert_eq(pk_columns(READINGS), ["id", "kind"])
    assert_true(str.ends_with(create_table_sql(READINGS, "postgres"), "PRIMARY KEY (\"id\", \"kind\"))"))
    let put = (id, kind, data) => unwrap(upsert(repo, new_changeset(READINGS, #{ "id": id, "kind": kind, "data": data }) |> cast(["id", "kind", "data"])))
    put("1", "article", "a")
    put("1", "talk", "b")
    let article = put("1", "article", "c")
    assert_eq(unwrap(count(repo, from(READINGS))), 2)
    assert_eq(unwrap(find(repo, READINGS, { id: "1", kind: "article" })).data, "c")
    assert_true(is_err(find(repo, READINGS, "1")))
    assert_true(is_err(find(repo, READINGS, { id: "1" })))
    unwrap(update(repo, change(article, READINGS, #{ "data": "d" })))
    assert_eq(unwrap(find(repo, READINGS, { id: "1", kind: "talk" })).data, "b")
    assert_eq(unwrap(delete(repo, READINGS, article)), 1)
    assert_eq(unwrap(count(repo, from(READINGS))), 1)
}

test "find and delete take an aliased table" {
    let repo = fresh()
    add(repo, #{ "name": "a" })
    let u = table_alias(USERS, "u")
    assert_eq(unwrap(find(repo, u, 1)).name, "a")
    assert_eq(unwrap(delete(repo, u, 1)), 1)
    assert_eq(unwrap(hard_delete(repo, u, 1)), 1)
}

test "update_all and delete_all refuse a query they cannot honour" {
    let repo = fresh()
    unwrap(insert_all(repo, POSTS, [#{ "title": "x" }, #{ "title": "y" }]))
    assert_true(is_err(delete_all(repo, from(POSTS) |> order_by([asc(POSTS.c.id)]) |> limit(1))))
    assert_true(is_err(update_all(repo, from(POSTS) |> offset(1), #{ "title": "z" })))
    assert_true(is_err(delete_all(repo, from(POSTS) |> join(USERS, eq(POSTS.c.user_id, USERS.c.id)))))
    assert_eq(unwrap(count(repo, from(POSTS))), 2)
}

test "the lock column is orm's: a change to it is dropped, and an upsert moves it on" {
    let repo = fresh()
    let ada = add(repo, #{ "name": "Ada" })
    assert_eq(unwrap(update(repo, change(ada, USERS, #{ "name": "A", "version": 9 }))).version, 2)
    let again = unwrap(upsert(repo, new_changeset(USERS, #{ "id": 1, "name": "B" }) |> cast(["id", "name"])))
    assert_eq((again.name, again.version), ("B", 3))
    assert_eq(update(repo, change(ada, USERS, #{ "name": "C" })), Err(StaleRecord("users", 1)))
}

test "upsert with an empty set leaves the row and answers it" {
    let repo = fresh()
    add(repo, #{ "name": "Ada" })
    let row = unwrap(upsert(repo, new_changeset(USERS, #{ "id": 1, "name": "B" }) |> cast(["id", "name"]), { set: [] }))
    assert_eq((row.name, row.version), ("Ada", 1))
}

test "change takes a row that has its relations loaded" {
    let repo = fresh()
    add(repo, #{ "name": "Ada" })
    let row = unwrap(one(repo, from(USERS) |> preload("posts")))
    assert_eq(unwrap(update(repo, change(row, USERS, #{ "name": "B" }))).name, "B")
}

test "upsert_all inserts, updates, and keeps what the rows do not have" {
    let repo = fresh()
    add(repo, #{ "name": "old", "age": 40 })
    let rows = map(range(1, 1001), (i) => #{ "id": i, "name": `n${i}` })
    assert_eq(unwrap(upsert_all(repo, USERS, rows)), 1000)
    let first_row = unwrap(find(repo, USERS, 1))
    assert_eq((first_row.name, first_row.age, first_row.version), ("n1", 40, 2))
    assert_eq(unwrap(upsert_all(repo, USERS, [#{ "id": 1, "name": "x" }, #{ "id": 1, "name": "y" }])), 1)
    assert_eq(unwrap(find(repo, USERS, 1)).name, "y")
    unwrap(upsert_all(repo, USERS, [#{ "id": 1, "name": "z", "age": 5 }], { set: ["age"] }))
    let kept = unwrap(find(repo, USERS, 1))
    assert_eq((kept.name, kept.age), ("y", 5))
    // rows with different columns: neither loses what it does not name
    unwrap(upsert_all(repo, USERS, [#{ "id": 1, "name": "w" }, #{ "id": 2, "name": "n2", "age": 7 }]))
    assert_eq(unwrap(find(repo, USERS, 1)).age, 5)
    assert_eq(unwrap(find(repo, USERS, 2)).age, 7)
    // with no key given, each row is new
    assert_eq(unwrap(upsert_all(repo, USERS, [#{ "name": "p" }, #{ "name": "q" }])), 2)
    assert_eq(unwrap(count(repo, from(USERS))), 1002)
}

test "cursor pages have every row once, over NULLs, ties and either order" {
    let repo = fresh()
    unwrap(insert_all(repo, POSTS, map(range(0, 23), (i) => #{ "title": if i % 4 == 0 => () else => `t${i % 3}`, "user_id": if i % 5 == 0 => () else => i % 2 })))
    let title = POSTS.c.title
    let user = POSTS.c.user_id
    for terms in [[], [asc(title)], [desc(title)], [asc(title, "LAST")], [desc(title, "FIRST"), asc(user)], [asc(user), desc(title)], [desc(POSTS.c.id)]] {
        let q = from(POSTS) |> order_by(terms)
        let whole = map(unwrap(all(repo, q |> order_by([asc(POSTS.c.id)]))), (row) => row.id)
        let mut ids = []
        let mut after = ()
        let mut goes_on = true
        while goes_on {
            let page = unwrap(paginate_cursor(repo, q, { size: 4, after: after }))
            ids = ids + map(page.items, (row) => row.id)
            after = page.next_cursor
            goes_on = page.has_more
        }
        assert_eq(ids, whole)
    }
    assert_true(is_err(paginate_cursor(repo, from(POSTS) |> select([POSTS.c.title]) |> order_by([asc(POSTS.c.id)]), { size: 2 })))
}

test "each_batch loads relations, and the recorder sees cursors and frames" {
    let repo = recording_repo(fresh())
    add(repo, #{ "name": "Ada" })
    unwrap(insert_all(repo, POSTS, [#{ "user_id": 1, "title": "x" }]))
    let seen = cell([])
    unwrap(each_batch(repo, from(USERS) |> preload("posts"), 10, (batch) => { cell.set(seen, batch); true }))
    assert_eq(len(cell.get(seen)[0].posts), 1)
    let before = query_count(repo)
    unwrap(all_frame(repo, from(USERS)))
    assert_eq(query_count(repo), before + 1)
}

test "an error the body made up is not called the database's" {
    assert_eq(transaction(fresh(), (_tx) => Err("changed my mind")), Err(SqlError("", "changed my mind")))
}

test "a locked database and a deadlock can be tried again" {
    match classify_db_error("sqlite", "db.execute: database is locked") { SerializationFailure(_) => (), other => assert_eq(other, "a SerializationFailure") }
    match classify_db_error("postgres", "pg.execute: deadlock detected [SQLSTATE 40P01]") { SerializationFailure(_) => (), other => assert_eq(other, "a SerializationFailure") }
}
