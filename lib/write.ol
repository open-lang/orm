//! Safe writes, upserts, bulk chunked inserts, optimistic locking, and nested transactions.

use lib.error { OrmError, NotFound, ValidationFailed, StaleRecord, SerializationFailure, DecodeFailed, classify_db_error }
use lib.schema { col_ref }
use lib.expr { eq }
use lib.query { Query, from, where }
use lib.dialect { compile_insert, compile_insert_many, compile_update, compile_upsert, compile_delete_by_pk, compile_update_all, compile_delete_all }
use lib.adapter { Repo, exec_raw, query_raw_one_map, decode_one }
use lib.changeset { Changeset, apply_db_error }

let SQLITE_MAX_PARAMS = 900

fn now_iso() -> String = to_string(dates.now())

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

fn extract_pk(schema, record_or_id) = {
    let ty = typeof(record_or_id)
    if ty == "Map" || ty == "Object" || ty == schema.model => {
        let pk_name = schema.pk ?? "id"
        map_get(record_or_id, pk_name)
    } else => record_or_id
}

share fn insert(repo: Repo, cs: Changeset) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    let payload = apply_insert_defaults(cs.schema, cs.changes)
    let compiled = compile_insert(cs.schema, payload, repo.dialect, true)
    let row_res = query_raw_one_map(repo, compiled.sql, compiled.params, "insert")
    match row_res {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => if row == () => Err(NotFound(cs.schema.table))
            else => decode_one(cs.schema, row),
    }
}

share fn update(repo: Repo, cs: Changeset) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    if cs.original == () => return Err(DecodeFailed(cs.schema.table, "update changeset has no original record"))
    if len(map_keys(cs.changes)) == 0 => return Ok(cs.original)

    let pk_name = cs.schema.pk ?? ()
    if pk_name == () => return Err(DecodeFailed(cs.schema.table, "table has no primary key"))
    let pk_val = map_get(cs.original, pk_name)
    let lock_col = cs.schema.lock_column ?? ()
    let lock_val = if lock_col == () => () else => map_get(cs.original, lock_col)
    let payload = apply_update_timestamps(cs.schema, cs.changes)
    let compiled = compile_update(cs.schema, payload, pk_val, lock_val, repo.dialect, true)

    match query_raw_one_map(repo, compiled.sql, compiled.params, "update") {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => {
            if row == () => {
                if lock_col != () => return Err(StaleRecord(cs.schema.table, pk_val))
                return Err(NotFound(`${cs.schema.table}/${show(pk_val)}`))
            }
            decode_one(cs.schema, row)
        },
    }
}

// What a conflict overwrites when `set` is not given: the columns the
// changeset has, and updated_at. Defaults and created_at are for new rows
// only. With nothing to overwrite, the conflict columns are set to
// themselves, so RETURNING still answers the row.
fn upsert_targets(cs: Changeset, conflict_cols: [String]) -> [String] = {
    let changed = filter(map_keys(cs.changes), (name) => !contains(conflict_cols, name))
    let updated_col = cs.schema.updated_at_column ?? ()
    let targets = if updated_col == () || contains(changed, updated_col) => changed else => changed + [updated_col]
    if len(targets) == 0 => conflict_cols else => targets
}

share fn upsert(repo: Repo, cs: Changeset, opts = {}) -> Result<Any, OrmError> = {
    if !cs.valid => return Err(ValidationFailed(cs.errors))
    let conflict_cols = opts.conflict ?? (if cs.schema.pk != () => [cs.schema.pk] else => [])
    let update_cols = opts.set ?? upsert_targets(cs, conflict_cols)
    let payload = apply_insert_defaults(cs.schema, cs.changes)
    let compiled = compile_upsert(cs.schema, payload, conflict_cols, update_cols, repo.dialect, true)
    match query_raw_one_map(repo, compiled.sql, compiled.params, "upsert") {
        Err(err) => Err(apply_db_error(cs, err)),
        Ok(row) => if row == () => Err(NotFound(cs.schema.table))
            else => decode_one(cs.schema, row),
    }
}

share fn hard_delete(repo: Repo, schema, record_or_id) -> Result<Int, OrmError> = {
    let pk_name = schema.pk ?? ()
    if pk_name == () => return Err(DecodeFailed(schema.table, "table has no primary key"))
    let pk_val = extract_pk(schema, record_or_id)
    let compiled = compile_delete_by_pk(schema, pk_val, repo.dialect)
    let affected = exec_raw(repo, compiled.sql, compiled.params, "hard_delete")?
    if affected == 0 => Err(NotFound(`${schema.table}/${show(pk_val)}`))
    else => Ok(affected)
}

share fn delete(repo: Repo, schema, record_or_id) -> Result<Int, OrmError> = {
    let sd_col = schema.soft_delete_column ?? ()
    if sd_col == () => return hard_delete(repo, schema, record_or_id)
    let pk_name = schema.pk ?? ()
    if pk_name == () => return Err(DecodeFailed(schema.table, "table has no primary key"))
    let pk_val = extract_pk(schema, record_or_id)
    let pk_spec = map_get(schema.columns, pk_name)
    let pk_col = col_ref(schema.table, pk_name, pk_spec.kind)
    let q = from(schema) |> where(eq(pk_col, pk_val))
    let updates = apply_update_timestamps(schema, map_set(#{}, sd_col, now_iso()))
    let compiled = compile_update_all(q, updates, repo.dialect)
    let affected = exec_raw(repo, compiled.sql, compiled.params, "soft_delete")?
    if affected == 0 => Err(NotFound(`${schema.table}/${show(pk_val)}`))
    else => Ok(affected)
}

share fn restore(repo: Repo, schema, id) -> Result<Int, OrmError> = {
    let sd_col = schema.soft_delete_column ?? ()
    if sd_col == () => return Err(DecodeFailed(schema.table, "table has no soft_delete column"))
    let pk_name = schema.pk ?? ()
    if pk_name == () => return Err(DecodeFailed(schema.table, "table has no primary key"))
    let pk_spec = map_get(schema.columns, pk_name)
    let pk_col = col_ref(schema.table, pk_name, pk_spec.kind)
    let q = { ...from(schema), include_deleted: true, only_deleted: true } |> where(eq(pk_col, id))
    let updates = apply_update_timestamps(schema, map_set(#{}, sd_col, ()))
    let compiled = compile_update_all(q, updates, repo.dialect)
    let affected = exec_raw(repo, compiled.sql, compiled.params, "restore")?
    if affected == 0 => Err(NotFound(`${schema.table}/${show(id)}`))
    else => Ok(affected)
}

share fn insert_all(repo: Repo, schema, items: [Map]) -> Result<Int, OrmError> = {
    if len(items) == 0 => return Ok(0)
    let prepared = map(items, (item) => apply_insert_defaults(schema, item))
    let mut cols = []
    for item in prepared {
        for key in map_keys(item) {
            if !contains(cols, key) => { cols = cols + [key] }
        }
    }
    if len(cols) == 0 => return Ok(0)
    let chunk_size = max(1, SQLITE_MAX_PARAMS / len(cols))
    transaction(repo, (tx) => {
        let mut inserted = 0
        let mut idx = 0
        let total = len(prepared)
        while idx < total {
            let stop = min(total, idx + chunk_size)
            let batch = prepared[idx..stop]
            let compiled = compile_insert_many(schema, cols, batch, tx.dialect)
            let n = exec_raw(tx, compiled.sql, compiled.params, "insert_all")?
            inserted = inserted + n
            idx = stop
        }
        Ok(inserted)
    })
}

share fn update_all(repo: Repo, query: Query, updates: Map) -> Result<Int, OrmError> = {
    if len(map_keys(updates)) == 0 => return Ok(0)
    let payload = apply_update_timestamps(query.schema, updates)
    let compiled = compile_update_all(query, payload, repo.dialect)
    exec_raw(repo, compiled.sql, compiled.params, "update_all")
}

share fn delete_all(repo: Repo, query: Query) -> Result<Int, OrmError> = {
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
            "postgres" => pg.transaction(repo.conn, (tx_conn) => {
                let tx_repo = { ...repo, conn: tx_conn, is_tx: true, tx_depth: 1 }
                body(tx_repo)
            }),
        }
        match res {
            Ok(val) => Ok(val),
            Err(err) => if typeof(err) == "OrmError" => Err(err)
                else => Err(classify_db_error(repo.dialect, to_string(err))),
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
