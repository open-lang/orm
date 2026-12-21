use index {
    schema, col_int, col_text, col_bool,
    sqlite_memory, from, where, order_by, limit, offset,
    eq, neq, lt, gt, ilike, in_list, and_, or_, not_, is_null, is_not_null, asc, desc,
    to_sql, all,
    new_changeset, cast, validate_required, insert,
}

@schema
let WIDGETS = {
    table: "widgets",
    model: "Widget",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({ not_null: true }),
        score: col_int({ not_null: true, default: 0 }),
        active: col_bool({ not_null: true, default: true }),
        note: col_text({}),
    },
}

fn next_rand(seed: Int) -> Int =
    (seed * 1103515245 + 12345) % 2147483648

fn count_char(text: String, target: String) -> Int =
    len(filter(str.chars(text), (ch) => ch == target))

fn has_contiguous_pg_placeholders(sql: String, param_count: Int) -> Bool = {
    for i in range(1, param_count + 1) {
        if !str.contains(sql, `$${i}`) => return false
    }
    !str.contains(sql, `$${param_count + 1}`)
}

fn random_predicate(seed: Int) = {
    let pick = seed % 8
    let val = (seed / 13) % 50
    if pick == 0 => eq(WIDGETS.c.score, val)
    else if pick == 1 => neq(WIDGETS.c.score, val)
    else if pick == 2 => lt(WIDGETS.c.score, val)
    else if pick == 3 => gt(WIDGETS.c.score, val)
    else if pick == 4 => ilike(WIDGETS.c.name, `%w${val % 10}%`)
    else if pick == 5 => in_list(WIDGETS.c.score, [val, val + 1, val + 2])
    else if pick == 6 => is_null(WIDGETS.c.note)
    else => not_(is_not_null(WIDGETS.c.note))
}

test "fuzz queries keep placeholder counts exact across SQLite and Postgres and run cleanly" {
    let repo = unwrap(sqlite_memory({ schemas: [WIDGETS] }))
    let mut seed = 42
    for i in range(0, 20) {
        seed = next_rand(seed)
        let cs = new_changeset(WIDGETS, #{
            "name": `w${i}`,
            "score": i * 3,
            "active": i % 2 == 0,
            "note": if i % 3 == 0 => () else => `note-${i}`,
        })
            |> cast(["name", "score", "active", "note"])
            |> validate_required(["name"])
        let inserted = unwrap(insert(repo, cs))
        assert_eq(inserted.name, `w${i}`)
    }

    for _ in range(0, 60) {
        seed = next_rand(seed)
        let p1 = random_predicate(seed)
        seed = next_rand(seed)
        let p2 = random_predicate(seed)
        seed = next_rand(seed)
        let combined = if seed % 2 == 0 => and_([p1, p2]) else => or_([p1, p2])
        let ord = if seed % 3 == 0 => asc(WIDGETS.c.score) else => desc(WIDGETS.c.id)
        let q = from(WIDGETS)
            |> where(combined)
            |> order_by([ord])
            |> limit((seed % 10) + 1)
            |> offset(seed % 5)

        let sq = to_sql(q, "sqlite")
        assert_eq(count_char(sq.sql, "?"), len(sq.params))

        let pg_q = to_sql(q, "postgres")
        assert_true(has_contiguous_pg_placeholders(pg_q.sql, len(pg_q.params)))

        let rows = unwrap(all(repo, q))
        assert_true(len(rows) <= (seed % 10) + 1)
    }
}
