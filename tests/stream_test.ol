use index {
    schema, col_int, col_text,
    sqlite_repo, from, where, order_by,
    eq, asc, desc, count,
    insert_all,
    paginate, paginate_cursor, paginate_offset,
    each_batch, all_frame, insert_frame,
}

@schema
let EVENTS = {
    table: "events",
    model: "Event",
    columns: {
        id: col_int({ pk: true, auto: true }),
        kind: col_text({ not_null: true }),
        score: col_int({ not_null: true }),
    },
}

fn seed_events(total: Int) = {
    let conn = unwrap(db.open(":memory:"))
    unwrap(db.execute(conn, "CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, score INTEGER NOT NULL)"))
    let repo = sqlite_repo(conn)
    let rows = range(0, total) |> map((i) => #{
        "kind": if i % 2 == 0 => "click" else => "view",
        "score": i * 10,
    })
    unwrap(insert_all(repo, EVENTS, rows))
    repo
}

test "cursor pagination walks every row without skips or duplicates" {
    let repo = seed_events(12)
    let q = from(EVENTS) |> order_by([desc(EVENTS.c.score), desc(EVENTS.c.id)])
    let p1 = unwrap(paginate_cursor(repo, q, { size: 5 }))
    let p2 = unwrap(paginate_cursor(repo, q, { after: p1.next_cursor, size: 5 }))
    let p3 = unwrap(paginate_cursor(repo, q, { after: p2.next_cursor, size: 5 }))

    assert_eq(len(p1.items), 5)
    assert_eq(p1.has_more, true)
    assert_eq(len(p2.items), 5)
    assert_eq(p2.has_more, true)
    assert_eq(len(p3.items), 2)
    assert_eq(p3.has_more, false)
    assert_eq(p3.next_cursor, ())

    let ids = map(p1.items + p2.items + p3.items, (e) => e.id)
    assert_eq(ids, [12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
}

test "offset pagination computes total and total_pages" {
    let repo = seed_events(12)
    let q = from(EVENTS) |> order_by([asc(EVENTS.c.id)])
    let p = unwrap(paginate(repo, q, { page: 2, page_size: 5 }))
    assert_eq(p.total, 12)
    assert_eq(p.total_pages, 3)
    assert_eq(p.page, 2)
    assert_eq(map(p.items, (e) => e.id), [6, 7, 8, 9, 10])
    assert_eq(unwrap(paginate_offset(repo, q, { page: 3, page_size: 5 })).items |> len, 2)
}

test "each_batch streams via cursor, stops on false, and honors cancel token" {
    let repo = seed_events(55)
    let batches = cell(0)
    let seen = cell(0)
    let total = unwrap(each_batch(repo, from(EVENTS) |> order_by([asc(EVENTS.c.id)]), 20, (batch) => {
        cell.update(batches, (n) => n + 1)
        cell.update(seen, (n) => n + len(batch))
        true
    }))
    assert_eq(total, 55)
    assert_eq(cell.get(batches), 3)
    assert_eq(cell.get(seen), 55)

    let early = unwrap(each_batch(repo, from(EVENTS), 10, (batch) => false))
    assert_eq(early, 10)

    let tok = cancel.token()
    cancel.set(tok)
    let cancelled = unwrap(each_batch(repo, from(EVENTS), 10, (batch) => true, { cancel: tok }))
    assert_eq(cancelled, 0)
}

test "all_frame and insert_frame round-trip through ods" {
    let repo = seed_events(10)
    let clicks = unwrap(all_frame(repo, from(EVENTS) |> where(eq(EVENTS.c.kind, "click"))))
    assert_eq(len(clicks), 5)
    assert_eq(clicks["score"].sum(), 0 + 20 + 40 + 60 + 80)

    let extra = ods.frame({
        kind: ["signup", "signup"],
        score: [100, 200],
    })
    assert_eq(unwrap(insert_frame(repo, EVENTS, extra)), 2)
    assert_eq(unwrap(count(repo, from(EVENTS))), 12)
}
