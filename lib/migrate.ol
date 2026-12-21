//! DDL generation, schema diffing, SQLite table rebuilds, and migration runner.

use lib.error { OrmError, classify_db_error }
use lib.schema { Dialect, ColumnSpec }
use lib.dialect { quote_ident }
use lib.adapter { Repo, sqlite_repo, exec_raw }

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
    let ty = typeof(value)
    if ty == "Bool" => {
        match dialect {
            "sqlite" => if value => "1" else => "0",
            "postgres" => if value => "TRUE" else => "FALSE",
        }
    } else if ty == "Int" || ty == "Float" => to_string(value)
    else if ty == "String" => "'" + str.replace(value, "'", "''") + "'"
    else if col_kind == "json" => "'" + str.replace(unwrap(json.stringify(value)), "'", "''") + "'"
    else => "'" + str.replace(to_string(value), "'", "''") + "'"
}

fn column_ddl(col_name: String, spec: ColumnSpec, dialect: Dialect) -> String = {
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
        let r = spec.references
        let mut ref_sql = `REFERENCES ${quote_ident(r.table)} (${quote_ident(r.column)})`
        if r.on_delete != () => {
            ref_sql = `${ref_sql} ON DELETE ${r.on_delete}`
        }
        parts = parts + [ref_sql]
    }
    join(parts, " ")
}

share fn create_table_sql(schema, dialect: Dialect) -> String = {
    let cols = map(schema.column_names, (name) => column_ddl(name, map_get(schema.columns, name), dialect))
    `CREATE TABLE IF NOT EXISTS ${quote_ident(schema.table)} (${join(cols, ", ")})`
}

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
        || old_spec.not_null != new_spec.not_null
        || old_spec.unique != new_spec.unique
        || old_spec.has_default != new_spec.has_default
        || (old_spec.has_default && new_spec.has_default && old_spec.default != new_spec.default)
}

fn sqlite_rebuild_statements(old_schema, new_schema) -> [String] = {
    let tmp_name = `__new_${new_schema.table}`
    let new_cols = map(new_schema.column_names, (n) => column_ddl(n, map_get(new_schema.columns, n), "sqlite"))
    let create_tmp = `CREATE TABLE ${quote_ident(tmp_name)} (${join(new_cols, ", ")})`
    let kept = filter(new_schema.column_names, (n) => contains(old_schema.column_names, n))
    let kept_sql = join(map(kept, quote_ident), ", ")
    let copy_sql = `INSERT INTO ${quote_ident(tmp_name)} (${kept_sql}) SELECT ${kept_sql} FROM ${quote_ident(old_schema.table)}`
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

            if dialect == "sqlite" && (len(altered) > 0 || len(dropped) > 0) => {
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
                    let new_spec = map_get(new_s.columns, m_col)
                    let new_ty = sql_type_for(new_spec.kind, dialect, new_spec.pk && new_spec.auto)
                    let ddl = `ALTER TABLE ${quote_ident(tbl_name)} ALTER COLUMN ${quote_ident(m_col)} TYPE ${new_ty}`
                    ops = ops + [AlterColumn(tbl_name, m_col, ddl)]
                    statements = statements + [ddl]
                    destructive = destructive + [`alter column ${tbl_name}.${m_col}`]
                }
                let old_idxs = indexes_by_name(old_s)
                let new_idxs = indexes_by_name(new_s)
                for iname in map_keys(new_idxs) {
                    if !map_has_key(old_idxs, iname) => {
                        let iddl = create_index_sql_for(new_s, map_get(new_idxs, iname))
                        ops = ops + [CreateIndex(tbl_name, iname, iddl)]
                        statements = statements + [iddl]
                    }
                }
                for iname in map_keys(old_idxs) {
                    if !map_has_key(new_idxs, iname) => {
                        let iddl = `DROP INDEX IF EXISTS ${quote_ident(iname)}`
                        ops = ops + [DropIndex(tbl_name, iname)]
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

    { ops, statements, destructive }
}

share fn has_destructive_ops(plan: MigrationPlan) -> Bool =
    len(plan.destructive) > 0

share fn plan_to_step(plan: MigrationPlan) -> [String] =
    plan.statements

share fn migrate(repo: Repo, steps: [[String]]) -> Result<Int, OrmError> = {
    let res = match repo.dialect {
        "sqlite" => db.migrate(repo.conn, steps),
        "postgres" => pg.migrate(repo.conn, steps),
    }
    match res {
        Ok(version) => Ok(version),
        Err(msg) => Err(classify_db_error(repo.dialect, msg)),
    }
}
