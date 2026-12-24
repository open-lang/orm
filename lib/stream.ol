//! Cursor/offset pagination, streaming cursors with cancellation, and ods.Frame bridge.

use lib.error { OrmError, DecodeFailed, SqlError, classify_db_error }
use lib.expr { Expr, Binary, Col, Param, And, Or, IsNull, IsNotNull, asc }
use lib.schema { Dialect, pk_columns }
use lib.query { Query, order_by, where, limit, offset }
use lib.dialect { to_sql }
use lib.adapter { Repo, count, decode_rows, json_columns, query_raw_maps, record_event }
use lib.preload { all_loaded, preload_records }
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

// The primary key comes last in the order, so rows that are equal in the
// rest have one place and no page leaves them out.
fn ensure_order(query: Query) -> Query = {
    if query.distinct || len(query.group_by) > 0 || len(query.select) > 0 => return query
    let ordered = map(query.orders, (term) => order_col_name(term.expr))
    let missing = filter(pk_columns(query.schema), (name) => !contains(ordered, name))
    query |> order_by(map(missing, (name) => asc({
        kind: "col", table: query.table, name: name, col_type: map_get(query.schema.columns, name).kind, alias: query.alias,
    })))
}

fn order_col_name(expr: Expr) -> String | () = match expr {
    Col(cref) => cref.name,
    _ => (),
}

// The rows after `value` in one order term, or `()` when there are none.
// NULLs have a place of their own, which SQL's < and > pass over: first in
// SQLite's ascending order and last in PostgreSQL's, unless the term says.
fn after_value(term, value, dialect: Dialect) -> Expr | () = {
    let is_descending = term.direction == "DESC"
    let nulls_last = if term.nulls != () => term.nulls == "LAST" else => (dialect == "postgres") != is_descending
    if value == () => return if nulls_last => () else => IsNotNull(term.expr)
    let beyond = Binary(term.expr, if is_descending => "<" else => ">", Param(value))
    if nulls_last => Or([beyond, IsNull(term.expr)]) else => beyond
}

fn keyset_condition(orders, cursor_values: [Any], dialect: Dialect) -> Expr = {
    let mut branches = []
    for i in range(0, len(orders)) {
        let after = after_value(orders[i], cursor_values[i], dialect)
        if after != () => {
            let same = map(range(0, i), (j) => if cursor_values[j] == () => IsNull(orders[j].expr)
                else => Binary(orders[j].expr, "=", Param(cursor_values[j])))
            branches = branches + [And(same + [after])]
        }
    }
    Or(branches)
}

fn extract_cursor_from_row(schema, orders, row) -> Result<[Any], OrmError> = {
    let values = if typeof(row) == "Map" => row else => (schema.encode)(row)
    let mut out = []
    for term in orders {
        let name = order_col_name(term.expr)
        if !map_has_key(values, name) => return Err(SqlError("", `cursor pagination needs '${name}' in the select: the pages are ordered by it`))
        out = out + [map_get(values, name)]
    }
    Ok(out)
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
        ordered |> where(keyset_condition(ordered.orders, after_vals, repo.dialect))
    } else => ordered
    let fetch_q = with_cursor |> limit(page_size + 1)
    let rows = all_loaded(repo, fetch_q)?
    let has_more = len(rows) > page_size
    let items = if has_more => col.slice(rows, 0, page_size) else => rows
    let next_cursor = if has_more && len(items) > 0 =>
        extract_cursor_from_row(query.schema, ordered.orders, items[len(items) - 1])?
    else => ()
    Ok({ items: items, next_cursor: next_cursor, has_more: has_more })
}

share fn paginate_offset(repo: Repo, query: Query, opts = {}) -> Result<OffsetPage, OrmError> = {
    let page_num = max(1, opts.page ?? 1)
    let page_size = max(1, opts.page_size ?? 25)
    let total = count(repo, query)?
    let total_pages = if total == 0 => 0 else => (total + page_size - 1) / page_size
    let paged_q = ensure_order(query) |> limit(page_size) |> offset((page_num - 1) * page_size)
    let items = all_loaded(repo, paged_q)?
    Ok({ items: items, total: total, page: page_num, page_size: page_size, total_pages: total_pages })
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
    let started = time.now_ms()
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
                let batch = if len(query.select) > 0 => maps else => match decode_rows(repo, query.schema, maps) {
                    Ok(d) => if len(query.preloads) == 0 => d else => match preload_records(repo, query.schema, d, query.preloads) {
                        Ok(loaded) => loaded,
                        Err(err) => {
                            let _ = db.close_cursor(cursor)
                            return Err(err)
                        },
                    },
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
            record_event(repo, compiled.sql, compiled.params, time.now_ms() - started, total, "each_batch")
            Ok(total)
        },
        "postgres" => {
            let mut total = 0
            let mut after_vals = ()
            let ordered = ensure_order(query)
            loop {
                if cancel_tok != () && cancel.is_set(cancel_tok) => break
                let left = if query.limit == () => size else => min(size, query.limit - total)
                if left <= 0 => break
                let page = paginate_cursor(repo, ordered, { after: after_vals, size: left })?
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

fn frame_value(value, is_json: Bool) =
    if value == () => ()
    else if is_json || contains(["JsonObject", "Map", "List"], typeof(value)) => unwrap(json.stringify(value))
    else => value

share fn all_frame(repo: Repo, query: Query) -> Result<Any, OrmError> = {
    let started = time.now_ms()
    let compiled = to_sql(query, repo.dialect)
    match repo.dialect {
        "sqlite" => {
            let res = if repo.timeout_ms != () =>
                db.query_frame(repo.conn, compiled.sql, compiled.params, #{ "timeout_ms": repo.timeout_ms })
            else =>
                db.query_frame(repo.conn, compiled.sql, compiled.params)
            let elapsed = time.now_ms() - started
            match res {
                Ok(frame) => {
                    record_event(repo, compiled.sql, compiled.params, elapsed, len(frame), "all_frame")
                    Ok(frame)
                },
                Err(msg) => Err(classify_db_error("sqlite", msg)),
            }
        },
        "postgres" => {
            let rows = query_raw_maps(repo, compiled.sql, compiled.params, "all_frame")?
            if len(rows) == 0 => return Ok(ods.frame({}))
            let cols = map_keys(rows[0])
            let mut col_data = #{}
            // a frame's column holds text and numbers, so JSON goes in as its text
            let json_names = if len(query.select) == 0 => json_columns(query.schema) else => []
            for col in cols {
                let is_json = contains(json_names, col)
                col_data = map_set(col_data, col, map(rows, (r) => frame_value(map_get(r, col), is_json)))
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
