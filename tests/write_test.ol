use index {
    schema, col_int, col_text, col_bool, col_timestamp,
    sqlite_repo, from, where, with_deleted, only_deleted,
    eq, all, find, count,
    new_changeset, change, cast, validate_required, unique_constraint,
    insert, update, upsert, delete, hard_delete, restore,
    insert_all, update_all, delete_all, transaction, with_retry,
    ValidationFailed, StaleRecord, NotFound, SerializationFailure,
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
        version: col_int({ not_null: true, default: 1, lock: true }),
        created_at: col_timestamp({ auto_create: true }),
        updated_at: col_timestamp({ auto_update: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
}

@schema
let ITEMS = {
    table: "items",
    model: "Item",
    columns: {
        id: col_int({ pk: true, auto: true }),
        label: col_text({ not_null: true }),
        a: col_int({ not_null: true }),
        b: col_int({ not_null: true }),
        c: col_int({ not_null: true }),
        d: col_int({ not_null: true }),
    },
}

fn setup_repo() = {
    let conn = unwrap(db.open(":memory:"))
    unwrap(db.execute(conn, "PRAGMA foreign_keys = ON"))
    unwrap(db.execute(conn, "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL UNIQUE, name TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1, version INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, deleted_at TEXT)"))
    unwrap(db.execute(conn, "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL, c INTEGER NOT NULL, d INTEGER NOT NULL)"))
    sqlite_repo(conn)
}

fn user_cs(params) =
    new_changeset(USERS, params)
        |> cast(["email", "name", "active"])
        |> validate_required(["email", "name"])
        |> unique_constraint("email", "already taken")

test "insert, unique constraint mapping, update, and optimistic locking" {
    let repo = setup_repo()
    let ada = unwrap(insert(repo, user_cs(#{ "email": "ada@acme.com", "name": "Ada" })))
    assert_eq(ada.id, 1)
    assert_eq(ada.version, 1)
    assert_true(str.length(ada.created_at) > 0)

    match insert(repo, user_cs(#{ "email": "ada@acme.com", "name": "Ada 2" })) {
        Err(ValidationFailed(errs)) => assert_eq(errs.email, ["already taken"]),
        _ => assert_true(false),
    }

    let noop = unwrap(update(repo, change(ada, USERS, #{ "name": "Ada" })))
    assert_eq(noop.version, 1)

    let updated = unwrap(update(repo, change(ada, USERS, #{ "name": "Ada Lovelace" })))
    assert_eq(updated.name, "Ada Lovelace")
    assert_eq(updated.version, 2)

    match update(repo, change(ada, USERS, #{ "name": "Stale Write" })) {
        Err(StaleRecord(tbl, id)) => {
            assert_eq(tbl, "users")
            assert_eq(id, 1)
        },
        _ => assert_true(false),
    }
}

test "upsert, soft delete, restore, and hard delete" {
    let repo = setup_repo()
    let first_u = unwrap(upsert(repo, user_cs(#{ "email": "bob@acme.com", "name": "Bob" }), { conflict: ["email"], set: ["name"] }))
    let second_u = unwrap(upsert(repo, user_cs(#{ "email": "bob@acme.com", "name": "Robert" }), { conflict: ["email"], set: ["name"] }))
    assert_eq(first_u.id, second_u.id)
    assert_eq(second_u.name, "Robert")

    assert_eq(unwrap(delete(repo, USERS, second_u)), 1)
    assert_eq(unwrap(count(repo, from(USERS))), 0)
    assert_eq(unwrap(count(repo, from(USERS) |> only_deleted)), 1)
    assert_eq(unwrap(count(repo, from(USERS) |> with_deleted)), 1)

    assert_eq(unwrap(restore(repo, USERS, second_u.id)), 1)
    assert_eq(unwrap(find(repo, USERS, second_u.id)).name, "Robert")

    assert_eq(unwrap(hard_delete(repo, USERS, second_u.id)), 1)
    match find(repo, USERS, second_u.id) {
        Err(NotFound(_)) => assert_true(true),
        _ => assert_true(false),
    }
}

test "insert_all chunks past SQLite bind limit; update_all and delete_all work" {
    let repo = setup_repo()
    let rows = range(0, 260) |> map((i) => #{
        "label": `item-${i}`,
        "a": i,
        "b": i + 1,
        "c": i + 2,
        "d": i + 3,
    })
    assert_eq(unwrap(insert_all(repo, ITEMS, rows)), 260)
    assert_eq(unwrap(count(repo, from(ITEMS))), 260)

    let changed = unwrap(update_all(repo, from(ITEMS) |> where(eq(ITEMS.c.a, 5)), #{ "label": "five" }))
    assert_eq(changed, 1)

    let removed = unwrap(delete_all(repo, from(ITEMS) |> where(eq(ITEMS.c.label, "five"))))
    assert_eq(removed, 1)
    assert_eq(unwrap(count(repo, from(ITEMS))), 259)
}

test "nested transactions roll back inner savepoint without losing outer work" {
    let repo = setup_repo()
    let res = transaction(repo, (tx) => {
        let u1 = insert(tx, user_cs(#{ "email": "outer@acme.com", "name": "Outer" }))?
        let inner = transaction(tx, (tx2) => {
            let _ = insert(tx2, user_cs(#{ "email": "inner@acme.com", "name": "Inner" }))?
            Err(NotFound("rollback inner"))
        })
        assert_true(is_err(inner))
        Ok(u1)
    })
    assert_true(is_ok(res))
    let all_u = unwrap(all(repo, from(USERS)))
    assert_eq(len(all_u), 1)
    assert_eq(all_u[0].email, "outer@acme.com")
}

test "with_retry retries SerializationFailure up to configured limit" {
    let repo = setup_repo()
    let tries = cell(0)
    let res = with_retry(repo, { retries: 3 }, (tx) => {
        let n = cell.get(tries) + 1
        cell.set(tries, n)
        if n < 3 => Err(SerializationFailure("conflict"))
        else => insert(tx, user_cs(#{ "email": "retry@acme.com", "name": "Retry" }))
    })
    assert_true(is_ok(res))
    assert_eq(cell.get(tries), 3)
}
