//! Database repo wrappers for SQLite and PostgreSQL, query recording, and reads.

use lib.error { OrmError, NotFound, MultipleRows, DecodeFailed, classify_db_error }
use lib.schema { Dialect, col_ref, pk_columns }
use lib.expr { Expr, eq, and_ }
use lib.query { Query, from, where, limit }
use lib.dialect { to_sql, compile_count }

share type QueryRecord = {
    sql: String,
    params: [Any],
    duration_ms: Int,
    rows: Int,
    tag: String,
}

share type Repo = {
    dialect: Dialect,
    conn: Any,
    is_tx: Bool,
    tx_depth: Int,
    schemas: Map,
    log: Any,
    slow_ms: Int,
    timeout_ms: Int | (),
    recorder: Any,
    driver: Any,
}

fn schema_map_from_list(schemas: [Any]) -> Map = {
    let mut out = #{}
    for s in schemas {
        out = map_set(out, s.table, s)
    }
    out
}

share fn sqlite_repo(conn, opts = {}) -> Repo = {
    dialect: "sqlite",
    conn: conn,
    is_tx: false,
    tx_depth: 0,
    schemas: schema_map_from_list(opts.schemas ?? []),
    log: opts.log ?? (),
    slow_ms: opts.slow_ms ?? 0,
    timeout_ms: opts.timeout_ms ?? (),
    recorder: (),
    driver: (),
}

/// A repo on a pool from `pg.connect`. `opts.driver` stands in for olang's
/// `pg` module, for a test that has no server.
share fn postgres_repo(pool, opts = {}) -> Repo = {
    {
        dialect: "postgres",
        conn: pool,
        is_tx: false,
        tx_depth: 0,
        schemas: schema_map_from_list(opts.schemas ?? []),
        log: opts.log ?? (),
        slow_ms: opts.slow_ms ?? 0,
        timeout_ms: opts.timeout_ms ?? (),
        recorder: (),
        driver: opts.driver ?? pg,
    }
}

share fn with_schemas(repo: Repo, schemas: [Any]) -> Repo = {
    let mut merged = repo.schemas
    for s in schemas {
        merged = map_set(merged, s.table, s)
    }
    { ...repo, schemas: merged }
}

share fn recording_repo(inner: Repo) -> Repo =
    { ...inner, recorder: cell([]) }

share fn recorded_queries(repo: Repo) -> [QueryRecord] =
    if repo.recorder == () => [] else => cell.get(repo.recorder)

share fn query_count(repo: Repo) -> Int =
    len(recorded_queries(repo))

share fn clear_recorded(repo: Repo) =
    if repo.recorder != () => cell.set(repo.recorder, [])

share fn record_event(repo: Repo, sql: String, params: [Any], duration_ms: Int, row_count: Int, tag: String) = {
    let entry: QueryRecord = { sql: sql, params: params, duration_ms: duration_ms, rows: row_count, tag: tag }
    if repo.recorder != () => {
        cell.update(repo.recorder, (xs) => xs + [entry])
    }
    if repo.log != () && duration_ms >= repo.slow_ms => {
        (repo.log)(entry)
    }
}

share fn exec_raw(repo: Repo, sql: String, params: [Any] = [], tag: String = "exec") -> Result<Int, OrmError> = {
    let started = time.now_ms()
    let raw_res = match repo.dialect {
        "sqlite" => if repo.timeout_ms != () => db.execute(repo.conn, sql, params, #{ "timeout_ms": repo.timeout_ms })
            else => db.execute(repo.conn, sql, params),
        "postgres" => (repo.driver.execute)(repo.conn, sql, params),
    }
    let elapsed = time.now_ms() - started
    match raw_res {
        Ok(affected) => {
            record_event(repo, sql, params, elapsed, affected, tag)
            Ok(affected)
        },
        Err(msg) => {
            record_event(repo, sql, params, elapsed, 0, tag + ":err")
            Err(classify_db_error(repo.dialect, msg))
        },
    }
}

share fn query_raw_maps(repo: Repo, sql: String, params: [Any] = [], tag: String = "query") -> Result<[Map], OrmError> = {
    let started = time.now_ms()
    let raw_res = match repo.dialect {
        "sqlite" => if repo.timeout_ms != () => db.query(repo.conn, sql, params, #{ "timeout_ms": repo.timeout_ms })
            else => db.query(repo.conn, sql, params),
        "postgres" => (repo.driver.query)(repo.conn, sql, params),
    }
    let elapsed = time.now_ms() - started
    match raw_res {
        Ok(rows) => {
            record_event(repo, sql, params, elapsed, len(rows), tag)
            Ok(rows)
        },
        Err(msg) => {
            record_event(repo, sql, params, elapsed, 0, tag + ":err")
            Err(classify_db_error(repo.dialect, msg))
        },
    }
}

share fn query_raw_one_map(repo: Repo, sql: String, params: [Any] = [], tag: String = "query_one") -> Result<Map | (), OrmError> = {
    let started = time.now_ms()
    let raw_res = match repo.dialect {
        "sqlite" => if repo.timeout_ms != () => db.query_one(repo.conn, sql, params, #{ "timeout_ms": repo.timeout_ms })
            else => db.query_one(repo.conn, sql, params),
        "postgres" => (repo.driver.query_one)(repo.conn, sql, params),
    }
    let elapsed = time.now_ms() - started
    match raw_res {
        Ok(row) => {
            let n = if row == () => 0 else => 1
            record_event(repo, sql, params, elapsed, n, tag)
            Ok(row)
        },
        Err(msg) => {
            record_event(repo, sql, params, elapsed, 0, tag + ":err")
            Err(classify_db_error(repo.dialect, msg))
        },
    }
}

share fn raw_query(repo: Repo, sql: String, params: [Any] = []) -> Result<[Map], OrmError> =
    query_raw_maps(repo, sql, params, "raw_query")

share fn raw_query_one(repo: Repo, sql: String, params: [Any] = []) -> Result<Map | (), OrmError> =
    query_raw_one_map(repo, sql, params, "raw_query_one")

share fn raw_execute(repo: Repo, sql: String, params: [Any] = []) -> Result<Int, OrmError> =
    exec_raw(repo, sql, params, "raw_execute")

/// The names of a schema's JSON columns.
share fn json_columns(schema) -> [String] =
    filter(schema.column_names, (name) => map_get(schema.columns, name).kind == "json")

// `pg` answers a JSON column already parsed and SQLite answers its text,
// which is what a decoder reads. A parsed String has to be text again, or
// the decoder would parse it a second time.
fn json_strings_as_text(repo: Repo, names: [String], row: Map) -> Map = {
    if repo.dialect != "postgres" => return row
    fold(names, row, (out, name) => {
        let value = map_get(out, name)
        if typeof(value) == "String" => map_set(out, name, unwrap(json.stringify(value))) else => out
    })
}

share fn decode_rows(repo: Repo, schema, rows: [Map]) -> Result<[Any], OrmError> = {
    let decoder = schema.decode
    let names = json_columns(schema)
    let mut out = []
    for row in rows {
        match decoder(json_strings_as_text(repo, names, row)) {
            Ok(rec) => { out = out + [rec] },
            Err(why) => return Err(DecodeFailed(schema.model ?? schema.table, why)),
        }
    }
    Ok(out)
}

share fn decode_one(repo: Repo, schema, row: Map) -> Result<Any, OrmError> =
    match (schema.decode)(json_strings_as_text(repo, json_columns(schema), row)) {
        Ok(rec) => Ok(rec),
        Err(why) => Err(DecodeFailed(schema.model ?? schema.table, why)),
    }

share fn all_maps(repo: Repo, query: Query) -> Result<[Map], OrmError> = {
    let compiled = to_sql(query, repo.dialect)
    query_raw_maps(repo, compiled.sql, compiled.params, "all")
}

share fn all(repo: Repo, query: Query) -> Result<[Any], OrmError> = {
    let rows = all_maps(repo, query)?
    if len(query.select) > 0 => Ok(rows)
    else => decode_rows(repo, query.schema, rows)
}

share fn one(repo: Repo, query: Query) -> Result<Any, OrmError> = {
    let bounded = if query.limit == () => limit(query, 2) else => query
    let rows = all(repo, bounded)?
    if len(rows) == 0 => Ok(())
    else if len(rows) > 1 => Err(MultipleRows(query.table))
    else => Ok(rows[0])
}

/// The condition that picks one row by its key: `id` is the key's value, or
/// for a key of several columns a map, record or row that has them all.
share fn key_condition(schema, id) -> Result<Expr, OrmError> = {
    let keys = pk_columns(schema)
    if len(keys) == 0 => return Err(DecodeFailed(schema.table, "table has no primary key"))
    if id == () => return Err(DecodeFailed(schema.table, "the key is ()"))
    let ty = typeof(id)
    let is_row = ty == "Map" || ty == "Object" || ty == schema.model
    if len(keys) > 1 && !is_row => return Err(DecodeFailed(schema.table, `the key is ${join(keys, " and ")}: pass a map with both`))
    let mut parts = []
    for key in keys {
        let value = if is_row => map_get(id, key) else => id
        if value == () => return Err(DecodeFailed(schema.table, `the key has no '${key}'`))
        let cref = { ...col_ref(schema.table, key, map_get(schema.columns, key).kind), alias: schema.alias ?? () }
        parts = parts + [eq(cref, value)]
    }
    Ok(and_(parts))
}

share fn find(repo: Repo, schema, id) -> Result<Any, OrmError> = {
    let item = one(repo, from(schema) |> where(key_condition(schema, id)?))?
    if item == () => Err(NotFound(`${schema.table}/${show(id)}`)) else => Ok(item)
}

share fn count(repo: Repo, query: Query) -> Result<Int, OrmError> = {
    let compiled = compile_count(query, repo.dialect)
    let row = query_raw_one_map(repo, compiled.sql, compiled.params, "count")?
    if row == () => return Ok(0)
    let vals = map_values(row)
    if len(vals) == 0 => Ok(0) else => Ok(vals[0] ?? 0)
}

share fn exists(repo: Repo, query: Query) -> Result<Bool, OrmError> = {
    let q = query |> limit(1)
    let compiled = to_sql(q, repo.dialect)
    let row = query_raw_one_map(repo, compiled.sql, compiled.params, "exists")?
    Ok(row != ())
}
