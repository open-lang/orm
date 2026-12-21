//! Cursor/offset pagination, streaming cursors with cancellation, and ods.Frame bridge.

use lib.error { OrmError, DecodeFailed, SqlError, classify_db_error }
use lib.expr { Expr, Binary, Col, Param, And, Or, eq, asc, gt, lt }
use lib.query { Query, order_by, where, limit, offset }
use lib.dialect { to_sql }
use lib.adapter { Repo, count, decode_rows, query_raw_maps }
use lib.preload { all_loaded }
use lib.write { insert_all }

share type CursorPage = {
    items: [Any],
    next_cursor: [Any] | (),
    has_more: Bool,
}

share type OffsetPage = {
    items: [Any],
    total: Int,
    page: Int,
    page_size: Int,
    total_pages: Int,
}

fn ensure_order(query: Query) -> Query = {
    if len(query.orders) > 0 => return query
    let pk_name = query.schema.pk ?? ()
    if pk_name == () => return query
    let pk_spec = map_get(query.schema.columns, pk_name)
    let cref = { kind: "col", table: query.table, name: pk_name, col_type: pk_spec.kind, alias: query.alias }
    query |> order_by([asc(cref)])
}

fn order_col_name(expr: Expr) -> String | () = match expr {
    Col(cref) => cref.name,
    _ => (),
}

fn keyset_condition(orders, cursor_values: [Any]) -> Expr | () = {
    let n = min(len(orders), len(cursor_values))
    if n == 0 => return ()
    let mut branches = []
    for i in range(0, n) {
        let mut conjuncts = []
        for j in range(0, i) {
            conjuncts = conjuncts + [Binary(orders[j].expr, "=", Param(cursor_values[j]))]
        }
        let op = if orders[i].direction == "DESC" => "<" else => ">"
        conjuncts = conjuncts + [Binary(orders[i].expr, op, Param(cursor_values[i]))]
        let branch = if len(conjuncts) == 1 => conjuncts[0] else => And(conjuncts)
        branches = branches + [branch]
    }
    if len(branches) == 1 => branches[0] else => Or(branches)
}

fn extract_cursor_from_row(schema, orders, row) -> [Any] = {
    let row_map = if typeof(row) == "Map" => row else => (schema.encode)(row)
    let mut out = []
    for o in orders {
        let cname = order_col_name(o.expr)
        if cname != () => {
            out = out + [map_get(row_map, cname)]
        }
    }
    out
}

// A cursor holds the last row's value for each order term, so every term
// has to be a column of the row.
fn check_cursor(query: Query, after_vals) -> Result<(), OrmError> = {
    for term in query.orders {
        if order_col_name(term.expr) == () => return Err(SqlError("", "cursor pagination orders by columns only, not expressions"))
    }
    if after_vals != () && len(after_vals) > 0 && len(after_vals) != len(query.orders) =>
        return Err(SqlError("", `the cursor has ${len(after_vals)} values for ${len(query.orders)} order terms`))
    Ok(())
}

share fn paginate_cursor(repo: Repo, query: Query, opts = {}) -> Result<CursorPage, OrmError> = {
    let page_size = opts.size ?? 25
    let after_vals = opts.after ?? query.cursor
    let ordered = ensure_order(query)
    check_cursor(ordered, after_vals)?
    let with_cursor = if after_vals != () && len(after_vals) > 0 => {
        let cond = keyset_condition(ordered.orders, after_vals)
        if cond == () => ordered else => (ordered |> where(cond))
    } else => ordered
    let fetch_q = with_cursor |> limit(page_size + 1)
    let rows = all_loaded(repo, fetch_q)?
    let has_more = len(rows) > page_size
    let items = if has_more => rows[0..page_size] else => rows
    let next_cursor = if has_more && len(items) > 0 =>
        extract_cursor_from_row(query.schema, ordered.orders, items[len(items) - 1])
    else => ()
    Ok({ items, next_cursor, has_more })
}

share fn paginate_offset(repo: Repo, query: Query, opts = {}) -> Result<OffsetPage, OrmError> = {
    let page_num = max(1, opts.page ?? 1)
    let page_size = max(1, opts.page_size ?? 25)
    let total = count(repo, query)?
    let total_pages = if total == 0 => 0 else => (total + page_size - 1) / page_size
    let paged_q = query |> limit(page_size) |> offset((page_num - 1) * page_size)
    let items = all_loaded(repo, paged_q)?
    Ok({ items, total, page: page_num, page_size, total_pages })
}

share fn paginate(repo: Repo, query: Query, opts = {}) =
    if map_has_key(opts, "page") || map_has_key(opts, "page_size") => paginate_offset(repo, query, opts)
    else => paginate_cursor(repo, query, opts)

fn rows_to_maps(col_names: [String], raw_rows: [[Any]]) -> [Map] =
    map(raw_rows, (vals) => {
        let mut m = #{}
        for i in range(0, min(len(col_names), len(vals))) {
            m = map_set(m, col_names[i], vals[i])
        }
        m
    })

share fn each_batch(repo: Repo, query: Query, batch_size: Int, handler, opts = {}) -> Result<Int, OrmError> = {
    let size = max(1, batch_size)
    let cancel_tok = opts.cancel ?? ()
    match repo.dialect {
        "sqlite" => {
            let compiled = to_sql(query, repo.dialect)
            let cur_res = if repo.timeout_ms != () =>
                db.cursor(repo.conn, compiled.sql, compiled.params, #{ "timeout_ms": repo.timeout_ms })
            else =>
                db.cursor(repo.conn, compiled.sql, compiled.params)
            let cursor = match cur_res {
                Ok(c) => c,
                Err(msg) => return Err(classify_db_error("sqlite", msg)),
            }
            let col_names = match db.columns(cursor) {
                Ok(cols) => map(cols, (c) => c.name),
                Err(msg) => {
                    let _ = db.close_cursor(cursor)
                    return Err(classify_db_error("sqlite", msg))
                },
            }
            let mut total = 0
            loop {
                if cancel_tok != () && cancel.is_set(cancel_tok) => break
                let next_res = db.next(cursor, size)
                let raw_rows = match next_res {
                    Ok(r) => r,
                    Err(msg) => {
                        let _ = db.close_cursor(cursor)
                        return Err(classify_db_error("sqlite", msg))
                    },
                }
                if len(raw_rows) == 0 => break
                let maps = rows_to_maps(col_names, raw_rows)
                let batch = if len(query.select) > 0 => maps else => match decode_rows(query.schema, maps) {
                    Ok(d) => d,
                    Err(err) => {
                        let _ = db.close_cursor(cursor)
                        return Err(err)
                    },
                }
                total = total + len(batch)
                let keep_going = handler(batch)
                if keep_going == false => break
            }
            let _ = db.close_cursor(cursor)
            Ok(total)
        },
        "postgres" => {
            let mut total = 0
            let mut after_vals = ()
            let ordered = ensure_order(query)
            loop {
                if cancel_tok != () && cancel.is_set(cancel_tok) => break
                let page = paginate_cursor(repo, ordered, { after: after_vals, size })?
                if len(page.items) == 0 => break
                total = total + len(page.items)
                let keep_going = handler(page.items)
                if keep_going == false || !page.has_more => break
                after_vals = page.next_cursor
            }
            Ok(total)
        },
    }
}

share fn all_frame(repo: Repo, query: Query) -> Result<Any, OrmError> = {
    let compiled = to_sql(query, repo.dialect)
    match repo.dialect {
        "sqlite" => {
            let res = if repo.timeout_ms != () =>
                db.query_frame(repo.conn, compiled.sql, compiled.params, #{ "timeout_ms": repo.timeout_ms })
            else =>
                db.query_frame(repo.conn, compiled.sql, compiled.params)
            match res {
                Ok(frame) => Ok(frame),
                Err(msg) => Err(classify_db_error("sqlite", msg)),
            }
        },
        "postgres" => {
            let rows = query_raw_maps(repo, compiled.sql, compiled.params, "all_frame")?
            if len(rows) == 0 => return Ok(ods.frame({}))
            let cols = map_keys(rows[0])
            let mut col_data = #{}
            for col in cols {
                col_data = map_set(col_data, col, map(rows, (r) => map_get(r, col)))
            }
            Ok(ods.frame(col_data))
        },
    }
}

share fn insert_frame(repo: Repo, schema, frame, opts = {}) -> Result<Int, OrmError> = {
    match repo.dialect {
        "sqlite" => {
            let res = db.insert_frame(
                repo.conn,
                schema.table,
                frame,
                create: opts.create ?? false,
                replace: opts.replace ?? false
            )
            match res {
                Ok(n) => Ok(n),
                Err(msg) => Err(classify_db_error("sqlite", msg)),
            }
        },
        "postgres" => {
            let col_names = frame.columns()
            let row_count = len(frame)
            if row_count == 0 => return Ok(0)
            let col_lists = map(col_names, (c) => frame[c].to_list())
            let items = map(range(0, row_count), (i) => {
                let mut m = #{}
                for j in range(0, len(col_names)) {
                    m = map_set(m, col_names[j], col_lists[j][i])
                }
                m
            })
            insert_all(repo, schema, items)
        },
    }
}
