//! orm on a real PostgreSQL server. It runs when ORM_POSTGRES_URL names one,
//! such as postgres://postgres:secret@127.0.0.1:5432/postgres, and does nothing
//! when it does not. Each block makes a database of its own and drops it.
use index {
    schema, define_table, col_int, col_text, col_bool, col_json, col_float, col_timestamp, has_many,
    postgres_repo, create_all, migrate, diff_schemas, plan_to_step, check_drift,
    from, where, order_by, preload, eq, gt, asc, ilike, in_list,
    all, find, count, raw_execute, raw_query_one,
    new_changeset, change, cast, unique_constraint, foreign_key_constraint,
    insert, update, upsert, delete, insert_all, upsert_all, transaction, with_retry,
    paginate_cursor, each_batch, all_frame,
    ValidationFailed, StaleRecord, UniqueViolation, Timeout, SqlError,
}

@schema
let PEOPLE = {
    table: "people",
    model: "Person",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ unique: true }),
        email_alt: col_text({ unique: true }),
        score: col_float({}),
        active: col_bool({ not_null: true, default: true }),
        prefs: col_json({ default: {} }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        created_at: col_timestamp({ auto_create: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
    relations: { pets: has_many("pets", { fk: "person_id" }) },
}

@schema
let PETS = {
    table: "pets",
    model: "Pet",
    columns: {
        id: col_int({ pk: true, auto: true }),
        person_id: col_int({ references: { table: "people", column: "id", on_delete: "CASCADE" } }),
        name: col_text({ not_null: true }),
    },
}

let made = cell.new(0)

// Run `body` on a repo in a new database, when there is a server.
fn on_postgres(body, connect_options = {}) = {
    let url = unwrap_or(os.get_env("ORM_POSTGRES_URL"), "")
    if url == "" => return ()
    cell.update(made, (n) => n + 1)
    let name = `orm_test_${os.pid()}_${cell.get(made)}`
    let server = unwrap(pg.connect(url, { max_connections: 1 }))
    unwrap(pg.execute(server, `CREATE DATABASE ${name}`))
    let own_url = str.substring(url, 0, str.last_index_of(url, "/") + 1) + name
    let pool = unwrap(pg.connect(own_url, connect_options))
    let repo = postgres_repo(pool, { schemas: [PEOPLE, PETS] })
    let outcome = attempt(() => { unwrap(create_all(repo, [PEOPLE, PETS])); body(repo) })
    let _ = pg.close(pool)
    unwrap(pg.execute(server, `DROP DATABASE ${name} WITH (FORCE)`))
    let _ = pg.close(server)
    unwrap(outcome)
}

fn person(fields) = new_changeset(PEOPLE, fields)
    |> cast(["email", "email_alt", "score", "active", "prefs"])
    |> unique_constraint("email", "taken")
    |> unique_constraint("email_alt", "alt taken")

test "postgres: JSON columns give back what was put in, strings and null too" {
    on_postgres((repo) => {
        for value in ["plain", "{\"a\": 1}", [1, "two"], 3, true, ()] {
            let row = unwrap(insert(repo, person(#{ "prefs": value })))
            assert_eq(row.prefs, value)
            assert_eq(unwrap(find(repo, PEOPLE, row.id)).prefs, value)
        }
        assert_eq(unwrap(insert(repo, person(#{ "prefs": { theme: "dark" } }))).prefs.theme, "dark")
        assert_eq(len(unwrap(all_frame(repo, from(PEOPLE)))), 7)
    })
}

test "postgres: a unique violation goes to its own column's constraint" {
    on_postgres((repo) => {
        unwrap(insert(repo, person(#{ "email": "a", "email_alt": "x" })))
        assert_eq(insert(repo, person(#{ "email": "b", "email_alt": "x" })), Err(ValidationFailed(#{ "email_alt": ["alt taken"] })))
        assert_eq(insert(repo, person(#{ "email": "a", "email_alt": "y" })), Err(ValidationFailed(#{ "email": ["taken"] })))
        let stray = new_changeset(PETS, #{ "person_id": 99, "name": "Rex" }) |> cast(["person_id", "name"]) |> foreign_key_constraint("person_id", "nobody")
        assert_eq(insert(repo, stray), Err(ValidationFailed(#{ "person_id": ["nobody"] })))
    })
}

test "postgres: an upsert with no id never overwrites a row" {
    on_postgres((repo) => {
        unwrap(upsert_all(repo, PETS, [#{ "id": 1, "name": "one" }, #{ "id": 2, "name": "two" }]))
        // the sequence still stands at 1, which is taken
        assert_true(is_err(upsert_all(repo, PETS, [#{ "name": "new" }])))
        assert_true(is_err(upsert(repo, new_changeset(PETS, #{ "name": "new" }) |> cast(["name"]))))
        assert_eq(map(unwrap(all(repo, from(PETS) |> order_by([asc(PETS.c.id)]))), (pet) => pet.name), ["one", "two"])
        assert_eq(unwrap(upsert_all(repo, PETS, [#{ "id": 2, "name": "deux" }, #{ "id": 3, "name": "three" }])), 2)
        assert_eq(unwrap(find(repo, PETS, 2)).name, "deux")
    })
}

test "postgres: write, lock, soft delete, preload, page and batch" {
    on_postgres((repo) => {
        let ada = unwrap(insert(repo, person(#{ "email": "ada", "score": 3 })))
        assert_eq((ada.id, ada.version, ada.score, ada.active), (1, 1, 3.0, true))
        let second = unwrap(update(repo, change(ada, PEOPLE, #{ "score": 4.5 })))
        assert_eq((second.version, second.score), (2, 4.5))
        assert_true(match update(repo, change(ada, PEOPLE, #{ "score": 1.0 })) { Err(StaleRecord(_, _)) => true, _ => false })
        unwrap(insert_all(repo, PETS, map(range(0, 2500), (i) => #{ "person_id": ada.id, "name": `pet ${i}` })))
        assert_eq(len(unwrap(all(repo, from(PEOPLE) |> preload("pets")))[0].pets), 2500)
        assert_eq(unwrap(count(repo, from(PETS) |> where(ilike(PETS.c.name, "PET 1%")))), 1111)
        assert_eq(unwrap(count(repo, from(PETS) |> where(in_list(PETS.c.id, range(1, 2001))))), 2000)
        let batched = cell.new(0)
        unwrap(each_batch(repo, from(PETS), 400, (rows) => { cell.update(batched, (n) => n + len(rows)); true }))
        assert_eq(cell.get(batched), 2500)
        let page = unwrap(paginate_cursor(repo, from(PETS) |> order_by([asc(PETS.c.id)]), { size: 10 }))
        assert_eq(unwrap(paginate_cursor(repo, from(PETS) |> order_by([asc(PETS.c.id)]), { size: 10, after: page.next_cursor })).items[0].id, 11)
        unwrap(delete(repo, PEOPLE, second))
        assert_eq(unwrap(count(repo, from(PEOPLE))), 0)
    })
}

test "postgres: transactions roll back, savepoints alone, and a failed one leaves the pool usable" {
    on_postgres((repo) => {
        let add = (r, name) => insert_all(r, PETS, [#{ "name": name }])
        assert_eq(transaction(repo, (tx) => { unwrap(add(tx, "lost")); Err("changed my mind") }), Err(SqlError("", "changed my mind")))
        unwrap(transaction(repo, (tx) => {
            unwrap(add(tx, "kept"))
            assert_true(is_err(transaction(tx, (inner) => { unwrap(add(inner, "undone")); raw_execute(inner, "SELECT nonsense") })))
            add(tx, "kept too")
        }))
        for _i in 0..20 { assert_true(is_err(transaction(repo, (tx) => raw_execute(tx, "SELECT nonsense")))) }
        assert_eq(map(unwrap(all(repo, from(PETS) |> order_by([asc(PETS.c.id)]))), (pet) => pet.name), ["kept", "kept too"])
    }, { max_connections: 2 })
}

test "postgres: tasks share a repo" {
    on_postgres((repo) => {
        let tasks = map(range(0, 8), (t) => spawn {
            for i in 0..25 { unwrap(with_retry(repo, {}, (tx) => insert_all(tx, PETS, [#{ "name": `${t}-${i}` }]))) }
        })
        for each in tasks { unwrap(task.join(each)) }
        assert_eq(unwrap(count(repo, from(PETS))), 200)
    }, { max_connections: 3 })
}

test "postgres: a migration from one schema to the next keeps the rows, and drift is then none" {
    on_postgres((repo) => {
        assert_eq(unwrap(check_drift(repo, [PEOPLE, PETS])), [])
        unwrap(insert_all(repo, PETS, [#{ "name": "Rex" }]))
        let next = define_table({ table: "pets", columns: map_set(PETS.columns, "age", col_int({ not_null: true, default: 3 })), indexes: [{ name: "pets_by_name", cols: ["name"] }] })
        assert_true(len(unwrap(check_drift(repo, [PEOPLE, next]))) > 0)
        assert_eq(unwrap(migrate(repo, [plan_to_step(diff_schemas([PEOPLE, PETS], [PEOPLE, next], "postgres"))])), 1)
        assert_eq(unwrap(check_drift(repo, [PEOPLE, next])), [])
        assert_eq(unwrap(find(repo, next, 1)).age, 3)
    })
}

test "postgres: a statement past the server's limit is a Timeout" {
    on_postgres((repo) => assert_eq(raw_query_one(repo, "SELECT pg_sleep(2)"), Err(Timeout(0))), { statement_timeout_ms: 100 })
}
