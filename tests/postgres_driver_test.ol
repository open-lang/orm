//! A PostgreSQL repo runs its SQL through the driver it is given. The driver
//! here only records, so this runs on an olang without the `pg` module.

use index { define_table, col_int, col_text, postgres_repo, from, where, eq, all, transaction, migrate, raw_execute, raw_query_one }

let NOTES = define_table({ table: "notes", columns: { id: col_int({ pk: true, auto: true }), title: col_text({ not_null: true }) } })

fn recording_driver(calls) = {
    let note = (call) => cell.update(calls, (xs) => xs + [call])
    {
        execute: (conn, sql, params) => { note(`execute on ${conn}`); Ok(1) },
        query: (conn, sql, params) => { note(`query on ${conn}`); Ok([#{ "id": 1, "title": "a" }]) },
        query_one: (conn, sql, params) => { note(`query_one on ${conn}`); Ok(#{ "id": 1 }) },
        transaction: (conn, body) => { note(`transaction on ${conn}`); body("tx") },
        migrate: (conn, steps) => { note(`migrate on ${conn}`); Ok(len(steps)) },
    }
}

test "a PostgreSQL repo runs through its driver, and inside a transaction on the transaction's connection" {
    let calls = cell.new([])
    let repo = postgres_repo("pool", { driver: recording_driver(calls), schemas: [NOTES] })
    assert_eq(unwrap(all(repo, from(NOTES) |> where(eq(NOTES.c.id, 1))))[0].title, "a")
    unwrap(raw_query_one(repo, "SELECT 1"))
    unwrap(transaction(repo, (tx) => raw_execute(tx, "DELETE FROM notes")))
    unwrap(migrate(repo, [["SELECT 1"]]))
    assert_eq(cell.get(calls), ["query on pool", "query_one on pool", "transaction on pool", "execute on tx", "migrate on pool"])
}

test "postgres_repo without a driver says what to pass" {
    match attempt(() => postgres_repo("pool")) {
        Ok(_) => assert_true(false),
        Err(why) => assert_true(str.contains(to_string(why), "{ driver: pg }")),
    }
}
