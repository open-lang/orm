//! DDL generation, schema diffing, SQLite table rebuilds, and migration runner.

use lib.error { OrmError, ForeignKeyViolation, SqlError, classify_db_error }
use lib.schema { Dialect, ColumnSpec, pk_columns }
use lib.dialect { quote_ident }
use lib.adapter { Repo, sqlite_repo, exec_raw, query_raw_maps }

share type MigrationOp = enum {
    CreateTable(String, String),
    DropTable(String, String),
    AddColumn(String, String, String),
    DropColumn(String, String, String),
    AlterColumn(String, String, String),
    RebuildTable(String, [String]),
    CreateIndex(String, String, String),
    DropIndex(String, String),
}

share type MigrationPlan = {
    ops: [MigrationOp],
    statements: [String],
    destructive: [String],
}

share fn sql_type_for(kind: String, dialect: Dialect, is_pk_auto: Bool) -> String =
    match dialect {
        "sqlite" => match kind {
            "int" | "bool" => "INTEGER",
            "float" => "REAL",
            "bytes" => "BLOB",
            _ => "TEXT",
        },
        "postgres" => {
            if kind == "int" && is_pk_auto => "BIGSERIAL"
            else => match kind {
                "int" => "BIGINT",
                "float" => "DOUBLE PRECISION",
                "bool" => "BOOLEAN",
                "bytes" => "BYTEA",
                "json" => "JSONB",
                "timestamp" => "TIMESTAMPTZ",
                "date" => "DATE",
                "uuid" => "UUID",
                _ => "TEXT",
            }
        },
    }

fn sql_default_literal(value, col_kind: String, dialect: Dialect) -> String = {
    if value == () => return "NULL"
    if col_kind == "json" => return "'" + str.replace(unwrap(json.stringify(value)), "'", "''") + "'"
    if typeof(value) == "Bytes" => return match dialect {
        "sqlite" => `X'${bytes.to_hex(value)}'`,
        "postgres" => `'\\x${bytes.to_hex(value)}'`,
    }
    let ty = typeof(value)
    if ty == "Bool" => {
        match dialect {
            "sqlite" => if value => "1" else => "0",
            "postgres" => if value => "TRUE" else => "FALSE",
        }
    } else if ty == "Int" || ty == "Float" => to_string(value)
    else if ty == "String" => "'" + str.replace(value, "'", "''") + "'"
    else => "'" + str.replace(to_string(value), "'", "''") + "'"
}

fn references_sql(target) -> String = {
    let base = `REFERENCES ${quote_ident(target.table)} (${quote_ident(target.column)})`
    if target.on_delete == () => base else => `${base} ON DELETE ${target.on_delete}`
}

// A key of several columns is a clause of the table's, and its columns are
// NOT NULL here.
fn column_ddl(col_name: String, declared: ColumnSpec, dialect: Dialect, shares_key: Bool = false) -> String = {
    let spec = if shares_key && declared.pk => { ...declared, pk: false, not_null: true } else => declared
    let is_pk_auto = spec.pk && spec.auto
    let ty_sql = sql_type_for(spec.kind, dialect, is_pk_auto)
    let mut parts = [quote_ident(col_name), ty_sql]
    if spec.pk => {
        parts = parts + ["PRIMARY KEY"]
        if spec.auto && dialect == "sqlite" => {
            parts = parts + ["AUTOINCREMENT"]
        }
    }
    if spec.not_null && !spec.pk => {
        parts = parts + ["NOT NULL"]
    }
    if spec.unique && !spec.pk => {
        parts = parts + ["UNIQUE"]
    }
    if spec.has_default => {
        parts = parts + ["DEFAULT", sql_default_literal(spec.default, spec.kind, dialect)]
    }
    if spec.check != () => {
        parts = parts + [`CHECK (${spec.check})`]
    }
    if spec.references != () => {
        parts = parts + [references_sql(spec.references)]
    }
    join(parts, " ")
}

fn table_body_sql(schema, dialect: Dialect) -> String = {
    let keys = pk_columns(schema)
    let shares_key = len(keys) > 1
    let cols = map(schema.column_names, (name) => column_ddl(name, map_get(schema.columns, name), dialect, shares_key))
    let key_clause = if shares_key => [`PRIMARY KEY (${join(map(keys, quote_ident), ", ")})`] else => []
    join(cols + key_clause, ", ")
}

share fn create_table_sql(schema, dialect: Dialect) -> String =
    `CREATE TABLE IF NOT EXISTS ${quote_ident(schema.table)} (${table_body_sql(schema, dialect)})`

fn index_name_for(schema, idx) -> String =
    idx.name ?? `idx_${schema.table}_${join(idx.cols, "_")}`

fn create_index_sql_for(schema, idx) -> String = {
    let iname = index_name_for(schema, idx)
    let uniq = if idx.unique ?? false => "UNIQUE " else => ""
    let cols = join(map(idx.cols, quote_ident), ", ")
    let where_sql = if idx.where != () => ` WHERE ${idx.where}` else => ""
    `CREATE ${uniq}INDEX IF NOT EXISTS ${quote_ident(iname)} ON ${quote_ident(schema.table)} (${cols})${where_sql}`
}

share fn create_indexes_sql(schema, dialect: Dialect) -> [String] =
    map(schema.indexes ?? [], (idx) => create_index_sql_for(schema, idx))

share fn create_all(repo: Repo, schemas: [Any]) -> Result<Int, OrmError> = {
    let mut executed = 0
    for s in schemas {
        let tbl_sql = create_table_sql(s, repo.dialect)
        let _ = exec_raw(repo, tbl_sql, [], "create_table")?
        executed = executed + 1
        for idx_sql in create_indexes_sql(s, repo.dialect) {
            let _ = exec_raw(repo, idx_sql, [], "create_index")?
            executed = executed + 1
        }
    }
    Ok(executed)
}

share fn sqlite_memory(opts = {}) -> Result<Repo, OrmError> = {
    let conn = match db.open(":memory:") {
        Ok(c) => c,
        Err(msg) => return Err(classify_db_error("sqlite", msg)),
    }
    let repo = sqlite_repo(conn, opts)
    let _ = exec_raw(repo, "PRAGMA foreign_keys = ON", [], "pragma")?
    let schemas = opts.schemas ?? []
    if len(schemas) > 0 => {
        let _ = create_all(repo, schemas)?
    }
    Ok(repo)
}

fn index_map(schemas: [Any]) -> Map = {
    let mut out = #{}
    for s in schemas {
        out = map_set(out, s.table, s)
    }
    out
}

fn indexes_by_name(schema) -> Map = {
    let mut out = #{}
    for idx in schema.indexes ?? [] {
        out = map_set(out, index_name_for(schema, idx), idx)
    }
    out
}

fn columns_differ(old_spec: ColumnSpec, new_spec: ColumnSpec, dialect: Dialect) -> Bool = {
    let old_ty = sql_type_for(old_spec.kind, dialect, old_spec.pk && old_spec.auto)
    let new_ty = sql_type_for(new_spec.kind, dialect, new_spec.pk && new_spec.auto)
    old_ty != new_ty
        || old_spec.pk != new_spec.pk
        || old_spec.not_null != new_spec.not_null
        || old_spec.unique != new_spec.unique
        || old_spec.has_default != new_spec.has_default
        || (old_spec.has_default && new_spec.has_default && old_spec.default != new_spec.default)
        || old_spec.check != new_spec.check
        || old_spec.references != new_spec.references
}

// The ALTER statements that take a Postgres column from one spec to
// another. Constraint names are the ones Postgres gives a column's inline
// UNIQUE, CHECK and REFERENCES.
fn postgres_alter_statements(table_name: String, col_name: String, old_spec: ColumnSpec, new_spec: ColumnSpec) -> [String] = {
    let table_sql = `ALTER TABLE ${quote_ident(table_name)}`
    let column_sql = `${table_sql} ALTER COLUMN ${quote_ident(col_name)}`
    let constraint = (suffix) => quote_ident(`${table_name}_${col_name}_${suffix}`)
    let mut out: [String] = []

    let default_changed = old_spec.has_default != new_spec.has_default || old_spec.default != new_spec.default
    if default_changed && old_spec.has_default => { out = out + [`${column_sql} DROP DEFAULT`] }
    let old_ty = sql_type_for(old_spec.kind, "postgres", false)
    let new_ty = sql_type_for(new_spec.kind, "postgres", false)
    if old_ty != new_ty => { out = out + [`${column_sql} TYPE ${new_ty} USING ${quote_ident(col_name)}::${new_ty}`] }
    if default_changed && new_spec.has_default => {
        out = out + [`${column_sql} SET DEFAULT ${sql_default_literal(new_spec.default, new_spec.kind, "postgres")}`]
    }
    if old_spec.not_null != new_spec.not_null => {
        if new_spec.not_null && new_spec.has_default => {
            let filled = sql_default_literal(new_spec.default, new_spec.kind, "postgres")
            out = out + [`UPDATE ${quote_ident(table_name)} SET ${quote_ident(col_name)} = ${filled} WHERE ${quote_ident(col_name)} IS NULL`]
        }
        out = out + [if new_spec.not_null => `${column_sql} SET NOT NULL` else => `${column_sql} DROP NOT NULL`]
    }
    if old_spec.unique != new_spec.unique => {
        out = out + [if new_spec.unique => `${table_sql} ADD CONSTRAINT ${constraint("key")} UNIQUE (${quote_ident(col_name)})`
            else => `${table_sql} DROP CONSTRAINT ${constraint("key")}`]
    }
    if old_spec.check != new_spec.check => {
        if old_spec.check != () => { out = out + [`${table_sql} DROP CONSTRAINT ${constraint("check")}`] }
        if new_spec.check != () => { out = out + [`${table_sql} ADD CONSTRAINT ${constraint("check")} CHECK (${new_spec.check})`] }
    }
    if old_spec.references != new_spec.references => {
        if old_spec.references != () => { out = out + [`${table_sql} DROP CONSTRAINT ${constraint("fkey")}`] }
        if new_spec.references != () => {
            out = out + [`${table_sql} ADD CONSTRAINT ${constraint("fkey")} FOREIGN KEY (${quote_ident(col_name)}) ${references_sql(new_spec.references)}`]
        }
    }
    out
}

// SQLite's ADD COLUMN takes no key, no UNIQUE, no NOT NULL without a
// default, and no reference with one.
fn sqlite_can_add(spec: ColumnSpec) -> Bool = {
    let has_value = spec.has_default && spec.default != ()
    !spec.pk && !spec.unique && (!spec.not_null || has_value) && (spec.references == () || !has_value)
}

fn sqlite_rebuild_statements(old_schema, new_schema) -> [String] = {
    let tmp_name = `__new_${new_schema.table}`
    let create_tmp = `CREATE TABLE ${quote_ident(tmp_name)} (${table_body_sql(new_schema, "sqlite")})`
    let kept = filter(new_schema.column_names, (n) => contains(old_schema.column_names, n))
    // a column that takes no NULLs from now on gets its default where it had one
    let copied = (name) => {
        let spec = map_get(new_schema.columns, name)
        let had_nulls = !map_get(old_schema.columns, name).not_null
        if spec.not_null && had_nulls && spec.has_default => `COALESCE(${quote_ident(name)}, ${sql_default_literal(spec.default, spec.kind, "sqlite")})`
        else => quote_ident(name)
    }
    let kept_sql = join(map(kept, quote_ident), ", ")
    let copy_sql = `INSERT INTO ${quote_ident(tmp_name)} (${kept_sql}) SELECT ${join(map(kept, copied), ", ")} FROM ${quote_ident(old_schema.table)}`
    let drop_old = `DROP TABLE ${quote_ident(old_schema.table)}`
    let rename_sql = `ALTER TABLE ${quote_ident(tmp_name)} RENAME TO ${quote_ident(new_schema.table)}`
    let idx_sqls = create_indexes_sql(new_schema, "sqlite")
    [create_tmp, copy_sql, drop_old, rename_sql] + idx_sqls
}

share fn diff_schemas(old_schemas: [Any], new_schemas: [Any], dialect: Dialect) -> MigrationPlan = {
    let old_map = index_map(old_schemas)
    let new_map = index_map(new_schemas)
    let mut ops: [MigrationOp] = []
    let mut statements: [String] = []
    let mut destructive: [String] = []

    for tbl_name in map_keys(new_map) {
        let new_s = map_get(new_map, tbl_name)
        let old_s = map_get(old_map, tbl_name)
        if old_s == () => {
            let ddl = create_table_sql(new_s, dialect)
            ops = ops + [CreateTable(tbl_name, ddl)]
            statements = statements + [ddl]
            for idx in new_s.indexes ?? [] {
                let iname = index_name_for(new_s, idx)
                let iddl = create_index_sql_for(new_s, idx)
                ops = ops + [CreateIndex(tbl_name, iname, iddl)]
                statements = statements + [iddl]
            }
        } else => {
            let added = filter(new_s.column_names, (c) => !contains(old_s.column_names, c))
            let dropped = filter(old_s.column_names, (c) => !contains(new_s.column_names, c))
            let altered = filter(
                new_s.column_names,
                (c) => contains(old_s.column_names, c)
                    && columns_differ(map_get(old_s.columns, c), map_get(new_s.columns, c), dialect)
            )

            for d_col in dropped {
                destructive = destructive + [`drop column ${tbl_name}.${d_col}`]
            }

            let cannot_add = filter(added, (c) => !sqlite_can_add(map_get(new_s.columns, c)))
            if dialect == "sqlite" && (len(altered) > 0 || len(dropped) > 0 || len(cannot_add) > 0) => {
                let stmts = sqlite_rebuild_statements(old_s, new_s)
                ops = ops + [RebuildTable(tbl_name, stmts)]
                statements = statements + stmts
            } else => {
                for a_col in added {
                    let ddl = `ALTER TABLE ${quote_ident(tbl_name)} ADD COLUMN ${column_ddl(a_col, map_get(new_s.columns, a_col), dialect)}`
                    ops = ops + [AddColumn(tbl_name, a_col, ddl)]
                    statements = statements + [ddl]
                }
                for d_col in dropped {
                    let ddl = `ALTER TABLE ${quote_ident(tbl_name)} DROP COLUMN ${quote_ident(d_col)}`
                    ops = ops + [DropColumn(tbl_name, d_col, ddl)]
                    statements = statements + [ddl]
                }
                for m_col in altered {
                    for ddl in postgres_alter_statements(tbl_name, m_col, map_get(old_s.columns, m_col), map_get(new_s.columns, m_col)) {
                        ops = ops + [AlterColumn(tbl_name, m_col, ddl)]
                        statements = statements + [ddl]
                    }
                    destructive = destructive + [`alter column ${tbl_name}.${m_col}`]
                }
                let old_idxs = indexes_by_name(old_s)
                let new_idxs = indexes_by_name(new_s)
                let same_index = (iname) => map_has_key(old_idxs, iname) && map_has_key(new_idxs, iname)
                    && create_index_sql_for(old_s, map_get(old_idxs, iname)) == create_index_sql_for(new_s, map_get(new_idxs, iname))
                for iname in map_keys(old_idxs) {
                    if !same_index(iname) => {
                        let iddl = `DROP INDEX IF EXISTS ${quote_ident(iname)}`
                        ops = ops + [DropIndex(tbl_name, iname)]
                        statements = statements + [iddl]
                    }
                }
                for iname in map_keys(new_idxs) {
                    if !same_index(iname) => {
                        let iddl = create_index_sql_for(new_s, map_get(new_idxs, iname))
                        ops = ops + [CreateIndex(tbl_name, iname, iddl)]
                        statements = statements + [iddl]
                    }
                }
            }
        }
    }

    for tbl_name in map_keys(old_map) {
        if !map_has_key(new_map, tbl_name) => {
            let ddl = `DROP TABLE IF EXISTS ${quote_ident(tbl_name)}`
            ops = ops + [DropTable(tbl_name, ddl)]
            statements = statements + [ddl]
            destructive = destructive + [`drop table ${tbl_name}`]
        }
    }

    { ops: ops, statements: statements, destructive: destructive }
}

share fn has_destructive_ops(plan: MigrationPlan) -> Bool =
    len(plan.destructive) > 0

share fn plan_to_step(plan: MigrationPlan) -> [String] =
    plan.statements

fn run_steps(repo: Repo, steps: [[String]]) -> Result<Int, OrmError> = {
    let res = match repo.dialect {
        "sqlite" => db.migrate(repo.conn, steps),
        "postgres" => (repo.driver.migrate)(repo.conn, steps),
    }
    match res {
        Ok(version) => Ok(version),
        Err(msg) => Err(classify_db_error(repo.dialect, msg)),
    }
}

fn broken_references(repo: Repo) -> Result<Int, OrmError> =
    Ok(len(query_raw_maps(repo, "PRAGMA foreign_key_check", [], "pragma")?))

/// Run the steps the database has not had yet; `Ok(version)`.
///
/// On SQLite foreign keys are off while the steps run. A rebuild drops the
/// old table, and with foreign keys on that deletes the rows that refer to
/// it (ON DELETE CASCADE) or fails. The pragma does nothing inside a
/// transaction, so `migrate` refuses to run in one. If the steps leave
/// references with no row behind them, the answer is a
/// `ForeignKeyViolation`; the steps are committed by then.
share fn migrate(repo: Repo, steps: [[String]]) -> Result<Int, OrmError> = {
    if repo.is_tx => return Err(SqlError("", "migrate cannot run inside a transaction"))
    if repo.dialect != "sqlite" => return run_steps(repo, steps)
    let setting = query_raw_maps(repo, "PRAGMA foreign_keys", [], "pragma")?
    if len(setting) == 0 || setting[0].foreign_keys == 0 => return run_steps(repo, steps)

    let broken_before = broken_references(repo)?
    exec_raw(repo, "PRAGMA foreign_keys = OFF", [], "pragma")?
    let outcome = run_steps(repo, steps)
    exec_raw(repo, "PRAGMA foreign_keys = ON", [], "pragma")?
    let version = outcome?
    let broken = broken_references(repo)? - broken_before
    if broken > 0 => Err(ForeignKeyViolation("foreign_key", `after migrating to version ${version}, ${broken} rows refer to rows that are gone`))
    else => Ok(version)
}
