//! Safe writes, upserts, bulk chunked inserts, optimistic locking, and nested transactions.

use lib.error { OrmError, NotFound, ValidationFailed, StaleRecord, SerializationFailure, DecodeFailed, SqlError, classify_db_error }
use lib.schema { pk_columns, row_map, type_errors }
use lib.query { Query, from, where }
use lib.dialect { compile_insert, compile_insert_many, compile_update, compile_upsert, on_conflict_sql, compile_update_all, compile_delete_all }
use lib.adapter { Repo, exec_raw, query_raw_one_map, decode_one, key_condition }
use lib.changeset { Changeset, apply_db_error }

let SQLITE_MAX_PARAMS = 900

// UTC with a fixed width, so the text sorts by time.
fn now_iso() -> String = dates.stamp_ms()

fn check_types(schema, data: Map) -> Result<(), OrmError> = {
    let errors = type_errors(schema, data)
    if len(map_keys(errors)) > 0 => Err(ValidationFailed(errors)) else => Ok(())
}

// UPDATE and DELETE have no LIMIT, joins or groups here. Leaving one out
// would reach rows the query does not.
fn check_only_filters(query: Query, what: String) -> Result<(), OrmError> = {
    let extra = if query.limit != () || query.offset != () => "limit or offset"
        else if len(query.joins) > 0 => "joins"
        else if len(query.group_by) > 0 || len(query.having) > 0 => "group_by or having"
        else if len(query.ctes) > 0 => "with_cte"
        else => ()
    if extra == () => Ok(())
    else => Err(SqlError("", `${what} takes a query with conditions only, not ${extra}; pick the rows with in_subquery`))
}

fn apply_insert_defaults(schema, data: Map) -> Map = {
    let mut out = data
    let ts = now_iso()
    for name in schema.column_names {
        let cs = map_get(schema.columns, name)
        if !map_has_key(out, name) => {
            if cs.auto_create || cs.auto_update => {
                out = map_set(out, name, ts)
            } else if cs.has_default => {
                out = map_set(out, name, cs.default)
            }
        }
    }
    out
}

fn apply_update_timestamps(schema, data: Map) -> Map = {
    let updated_col = schema.updated_at_column ?? ()
    if updated_col == () => data
    else if map_has_key(data, updated_col) => data
    else => map_set(data, updated_col, now_iso())
}

share fn insert(repo: Repo, cs: Changeset) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    check_types(cs.schema, cs.changes)?
    let payload = apply_insert_defaults(cs.schema, cs.changes)
    let compiled = compile_insert(cs.schema, payload, repo.dialect, true)
    let row_res = query_raw_one_map(repo, compiled.sql, compiled.params, "insert")
    match row_res {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => if row == () => Err(NotFound(cs.schema.table))
            else => decode_one(repo, cs.schema, row),
    }
}

share fn update(repo: Repo, cs: Changeset) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    if cs.original == () => return Err(DecodeFailed(cs.schema.table, "update changeset has no original record"))
    let lock_col = cs.schema.lock_column ?? ()
    // the lock column is orm's to write
    let changes = without(cs.changes, lock_col)
    if len(map_keys(changes)) == 0 => return Ok(cs.original)
    check_types(cs.schema, changes)?

    let keys = pk_columns(cs.schema)
    if len(keys) == 0 => return Err(DecodeFailed(cs.schema.table, "table has no primary key"))
    let pk_val = if len(keys) == 1 => map_get(cs.original, keys[0]) else => row_map(cs.schema, cs.original)
    let lock_val = if lock_col == () => () else => map_get(cs.original, lock_col)
    let payload = apply_update_timestamps(cs.schema, changes)
    let compiled = compile_update(cs.schema, payload, pk_val, lock_val, repo.dialect, true)

    match query_raw_one_map(repo, compiled.sql, compiled.params, "update") {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => {
            if row == () => {
                if lock_col != () => return Err(StaleRecord(cs.schema.table, pk_val))
                return Err(NotFound(`${cs.schema.table}/${show(pk_val)}`))
            }
            decode_one(repo, cs.schema, row)
        },
    }
}

// What a conflict overwrites: the columns in `set`, or else the ones
// `given` for the row, and updated_at. Defaults and created_at are for new
// rows only. An upsert with nothing to overwrite sets the conflict columns
// to themselves, so RETURNING still answers the row.
fn upsert_targets(schema, given: [String], conflict_cols: [String], set: [String] | ()) -> [String] = {
    let lock_col = schema.lock_column ?? ()
    let updated_col = schema.updated_at_column ?? ()
    let changed = filter(set ?? given, (name) => !contains(conflict_cols, name) && name != lock_col)
    if len(changed) == 0 || updated_col == () || contains(changed, updated_col) => changed else => changed + [updated_col]
}

fn without(data: Map, dropped: String | ()) -> Map = {
    if dropped == () || !map_has_key(data, dropped) => return data
    fold(map_keys(data), #{}, (kept, name) => if name == dropped => kept else => map_set(kept, name, map_get(data, name)))
}

// A row that leaves its automatic key to the database is new, so it goes in
// without ON CONFLICT. PostgreSQL's sequence does not see the ids that rows
// brought themselves: it can hand out one that is taken, and ON CONFLICT
// would overwrite that row. This way it is a UniqueViolation.
fn is_new_row(schema, given: [String], conflict_cols: [String]) -> Bool =
    len(conflict_cols) == 1 && !contains(given, conflict_cols[0]) && {
        let spec = map_get(schema.columns, conflict_cols[0])
        spec != () && spec.pk && spec.auto
    }

share fn upsert(repo: Repo, cs: Changeset, opts = {}) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    let conflict_cols = opts.conflict ?? pk_columns(cs.schema)
    if len(conflict_cols) == 0 => return Err(DecodeFailed(cs.schema.table, "upsert needs conflict columns: the table has no primary key"))
    if is_new_row(cs.schema, map_keys(cs.changes), conflict_cols) => return insert(repo, cs)
    check_types(cs.schema, cs.changes)?
    let targets = upsert_targets(cs.schema, map_keys(cs.changes), conflict_cols, opts.set ?? ())
    let update_cols = if len(targets) == 0 => conflict_cols else => targets
    let payload = apply_insert_defaults(cs.schema, cs.changes)
    let compiled = compile_upsert(cs.schema, payload, conflict_cols, update_cols, repo.dialect, true)
    match query_raw_one_map(repo, compiled.sql, compiled.params, "upsert") {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => if row == () => Err(NotFound(cs.schema.table))
            else => decode_one(repo, cs.schema, row),
    }
}

share fn hard_delete(repo: Repo, schema, record_or_id) -> Result<Int, OrmError> = {
    let every_row = { ...from(schema), include_deleted: true }
    let compiled = compile_delete_all(every_row |> where(key_condition(schema, record_or_id)?), repo.dialect)
    let affected = exec_raw(repo, compiled.sql, compiled.params, "hard_delete")?
    if affected == 0 => Err(NotFound(`${schema.table}/${show(record_or_id)}`))
    else => Ok(affected)
}

fn set_deleted_at(repo: Repo, query: Query, record_or_id, deleted_at, tag: String) -> Result<Int, OrmError> = {
    let schema = query.schema
    let updates = apply_update_timestamps(schema, map_set(#{}, schema.soft_delete_column, deleted_at))
    let compiled = compile_update_all(query |> where(key_condition(schema, record_or_id)?), updates, repo.dialect)
    let affected = exec_raw(repo, compiled.sql, compiled.params, tag)?
    if affected == 0 => Err(NotFound(`${schema.table}/${show(record_or_id)}`))
    else => Ok(affected)
}

share fn delete(repo: Repo, schema, record_or_id) -> Result<Int, OrmError> =
    if (schema.soft_delete_column ?? ()) == () => hard_delete(repo, schema, record_or_id)
    else => set_deleted_at(repo, from(schema), record_or_id, now_iso(), "soft_delete")

share fn restore(repo: Repo, schema, id) -> Result<Int, OrmError> = {
    if (schema.soft_delete_column ?? ()) == () => return Err(DecodeFailed(schema.table, "table has no soft_delete column"))
    set_deleted_at(repo, { ...from(schema), include_deleted: true, only_deleted: true }, id, (), "restore")
}

// Every column any of the rows has, in the order they come.
fn columns_of(rows: [Map]) -> [String] = {
    let mut seen = #{}
    for row in rows {
        for name in map_keys(row) {
            if !map_has_key(seen, name) => { seen = map_set(seen, name, true) }
        }
    }
    map_keys(seen)
}

fn write_many(repo: Repo, schema, rows: [Map], suffix: String, tag: String) -> Result<Int, OrmError> = {
    let cols = columns_of(rows)
    if len(cols) == 0 => return Ok(0)
    let chunk_size = max(1, SQLITE_MAX_PARAMS / len(cols))
    transaction(repo, (tx) => {
        let mut written = 0
        let mut idx = 0
        while idx < len(rows) {
            let stop = min(len(rows), idx + chunk_size)
            let compiled = compile_insert_many(schema, cols, col.slice(rows, idx, stop), tx.dialect)
            written = written + exec_raw(tx, compiled.sql + suffix, compiled.params, tag)?
            idx = stop
        }
        Ok(written)
    })
}

fn prepared_rows(schema, items: [Map]) -> Result<[Map], OrmError> = {
    for item in items { check_types(schema, item)? }
    Ok(map(items, (item) => apply_insert_defaults(schema, item)))
}

share fn insert_all(repo: Repo, schema, items: [Map]) -> Result<Int, OrmError> =
    write_many(repo, schema, prepared_rows(schema, items)?, "", "insert_all")

/// Insert the rows, or update the ones that have the same `conflict`
/// columns, many in a statement. `opts` are `upsert`'s. Of rows that share
/// a key the last one counts. `Ok(rows written)`.
share fn upsert_all(repo: Repo, schema, items: [Map], opts = {}) -> Result<Int, OrmError> = {
    let conflict_cols = opts.conflict ?? pk_columns(schema)
    if len(conflict_cols) == 0 => return Err(DecodeFailed(schema.table, "upsert_all needs conflict columns: the table has no primary key"))
    // a row with a NULL in its key conflicts with none
    let mut by_key = #{}
    for i in 0..len(items) {
        let key = map(conflict_cols, (name) => map_get(items[i], name))
        by_key = map_set(by_key, if contains(key, ()) => `row ${i}` else => show(key), items[i])
    }
    // A statement writes every column it names to every row, so rows with
    // different columns go in different statements.
    let unique = map_values(by_key)
    let shapes = map(unique, (item) => show(map_keys(item)))
    let mut writes = []
    for shape in map_keys(fold(shapes, #{}, (seen, each) => map_set(seen, each, true))) {
        let group = map(filter(range(0, len(unique)), (i) => shapes[i] == shape), (i) => unique[i])
        let targets = upsert_targets(schema, map_keys(group[0]), conflict_cols, opts.set ?? ())
        let suffix = if is_new_row(schema, map_keys(group[0]), conflict_cols) => "" else => " " + on_conflict_sql(schema, conflict_cols, targets)
        writes = writes + [(prepared_rows(schema, group)?, suffix)]
    }
    transaction(repo, (tx) => {
        let mut written = 0
        for (rows, suffix) in writes { written = written + write_many(tx, schema, rows, suffix, "upsert_all")? }
        Ok(written)
    })
}

share fn update_all(repo: Repo, query: Query, updates: Map) -> Result<Int, OrmError> = {
    check_only_filters(query, "update_all")?
    if len(map_keys(updates)) == 0 => return Ok(0)
    check_types(query.schema, updates)?
    let payload = apply_update_timestamps(query.schema, updates)
    let compiled = compile_update_all(query, payload, repo.dialect)
    exec_raw(repo, compiled.sql, compiled.params, "update_all")
}

share fn delete_all(repo: Repo, query: Query) -> Result<Int, OrmError> = {
    check_only_filters(query, "delete_all")?
    let compiled = compile_delete_all(query, repo.dialect)
    exec_raw(repo, compiled.sql, compiled.params, "delete_all")
}

share fn transaction(repo: Repo, body) -> Result<Any, OrmError> = {
    if repo.tx_depth > 0 => {
        let sp_name = `sp_${repo.tx_depth}`
        exec_raw(repo, `SAVEPOINT ${sp_name}`, [], "savepoint")?
        let child_repo = { ...repo, is_tx: true, tx_depth: repo.tx_depth + 1 }
        let outcome = body(child_repo)
        match outcome {
            Ok(val) => {
                exec_raw(repo, `RELEASE SAVEPOINT ${sp_name}`, [], "release_savepoint")?
                Ok(val)
            },
            Err(err) => {
                let _ = exec_raw(repo, `ROLLBACK TO SAVEPOINT ${sp_name}`, [], "rollback_savepoint")
                let _ = exec_raw(repo, `RELEASE SAVEPOINT ${sp_name}`, [], "release_savepoint")
                Err(err)
            },
        }
    } else => {
        let res = match repo.dialect {
            "sqlite" => db.transaction(repo.conn, (tx_conn) => {
                let tx_repo = { ...repo, conn: tx_conn, is_tx: true, tx_depth: 1 }
                body(tx_repo)
            }),
            "postgres" => (repo.driver.transaction)(repo.conn, (tx_conn) => {
                let tx_repo = { ...repo, conn: tx_conn, is_tx: true, tx_depth: 1 }
                body(tx_repo)
            }),
        }
        match res {
            Ok(val) => Ok(val),
            Err(err) => if typeof(err) == "OrmError" => Err(err)
                // the database's own words start with the module's name; others are the body's
                else if str.starts_with(to_string(err), "db.") || str.starts_with(to_string(err), "pg.") => Err(classify_db_error(repo.dialect, to_string(err)))
                else => Err(SqlError("", to_string(err))),
        }
    }
}

share fn with_retry(repo: Repo, opts = {}, body) -> Result<Any, OrmError> = {
    let max_retries = opts.retries ?? 3
    let mut attempt_num = 0
    loop {
        match transaction(repo, body) {
            Ok(val) => break Ok(val),
            Err(err) => match err {
                SerializationFailure(_) if attempt_num < max_retries => {
                    attempt_num = attempt_num + 1
                },
                _ => break Err(err),
            },
        }
    }
}
