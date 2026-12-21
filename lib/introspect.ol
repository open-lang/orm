//! Live schema introspection and drift checking against declared schemas.

use lib.error { OrmError }
use lib.dialect { quote_ident }
use lib.adapter { Repo, query_raw_maps }
use lib.migrate { sql_type_for }

share fn introspect(repo: Repo) -> Result<[Map], OrmError> =
    match repo.dialect {
        "sqlite" => introspect_sqlite(repo),
        "postgres" => introspect_postgres(repo),
    }

fn introspect_sqlite(repo: Repo) -> Result<[Map], OrmError> = {
    let tbl_rows = query_raw_maps(
        repo,
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'schema_version' ORDER BY name",
        [],
        "introspect_tables"
    )?
    let mut tables = []
    for row in tbl_rows {
        let tbl_name = row.name
        let col_rows = query_raw_maps(repo, `PRAGMA table_info(${quote_ident(tbl_name)})`, [], "introspect_cols")?
        let cols = map(col_rows, (c) => #{
            "name": c.name,
            "type": str.to_upper(c.type ?? ""),
            "not_null": (c.notnull ?? 0) != 0,
            "pk": (c.pk ?? 0) != 0,
        })
        let idx_rows = query_raw_maps(repo, `PRAGMA index_list(${quote_ident(tbl_name)})`, [], "introspect_indexes")?
        let mut indexes = []
        let mut unique_columns = []
        for idx in idx_rows {
            if (idx.origin ?? "") == "u" => {
                let parts = query_raw_maps(repo, `PRAGMA index_info(${quote_ident(idx.name)})`, [], "introspect_index_info")?
                if len(parts) == 1 => { unique_columns = unique_columns + [parts[0].name] }
            }
            if !str.starts_with(idx.name ?? "", "sqlite_autoindex_") => {
                let info_rows = query_raw_maps(repo, `PRAGMA index_info(${quote_ident(idx.name)})`, [], "introspect_index_info")?
                indexes = indexes + [#{
                    "name": idx.name,
                    "unique": (idx.unique ?? 0) != 0,
                    "cols": map(info_rows, (ir) => ir.name),
                }]
            }
        }
        tables = tables + [#{
            "table": tbl_name,
            "columns": cols,
            "indexes": indexes,
            "unique_columns": unique_columns,
        }]
    }
    Ok(tables)
}

fn introspect_postgres(repo: Repo) -> Result<[Map], OrmError> = {
    let tbl_rows = query_raw_maps(
        repo,
        "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' AND table_name <> 'schema_version' ORDER BY table_name",
        [],
        "introspect_tables"
    )?
    let mut tables = []
    for row in tbl_rows {
        let tbl_name = row.table_name
        let col_rows = query_raw_maps(
            repo,
            "SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_schema = 'public' AND table_name = $1 ORDER BY ordinal_position",
            [tbl_name],
            "introspect_cols"
        )?
        let cols = map(col_rows, (c) => #{
            "name": c.column_name,
            "type": str.to_upper(c.data_type ?? ""),
            "not_null": (c.is_nullable ?? "YES") == "NO",
            "pk": false,
        })
        let idx_rows = query_raw_maps(
            repo,
            "SELECT indexname FROM pg_indexes WHERE schemaname = 'public' AND tablename = $1 ORDER BY indexname",
            [tbl_name],
            "introspect_indexes"
        )?
        let indexes = map(idx_rows, (ir) => #{ "name": ir.indexname, "unique": false, "cols": [] })
        tables = tables + [#{
            "table": tbl_name,
            "columns": cols,
            "indexes": indexes,
        }]
    }
    Ok(tables)
}

fn live_table_map(tables: [Map]) -> Map = {
    let mut out = #{}
    for t in tables {
        out = map_set(out, t.table, t)
    }
    out
}

fn live_col_map(cols: [Map]) -> Map = {
    let mut out = #{}
    for c in cols {
        out = map_set(out, c.name, c)
    }
    out
}

// information_schema's name for a type sql_type_for writes.
fn information_schema_type(declared: String) -> String = match declared {
    "BIGSERIAL" => "BIGINT",
    "TIMESTAMPTZ" => "TIMESTAMP WITH TIME ZONE",
    _ => declared,
}

share fn check_drift(repo: Repo, schemas: [Any]) -> Result<[Map], OrmError> = {
    let live_list = introspect(repo)?
    let live_tables = live_table_map(live_list)
    let knows_keys = match repo.dialect { "sqlite" => true, "postgres" => false }
    let mut declared_names = []
    let mut findings = []

    for s in schemas {
        declared_names = declared_names + [s.table]
        let live_t = map_get(live_tables, s.table)
        if live_t == () => {
            findings = findings + [#{ "kind": "missing_table", "table": s.table, "detail": `table '${s.table}' is not in the database` }]
        } else => {
            let live_cols = live_col_map(live_t.columns)
            for cname in s.column_names {
                let live_c = map_get(live_cols, cname)
                if live_c == () => {
                    findings = findings + [#{ "kind": "missing_column", "table": s.table, "column": cname, "detail": `column '${s.table}.${cname}' is missing` }]
                } else => {
                    let spec = map_get(s.columns, cname)
                    let expected = sql_type_for(spec.kind, repo.dialect, spec.pk && spec.auto)
                    let actual = live_c.type ?? ""
                    if information_schema_type(expected) != actual => {
                        findings = findings + [#{ "kind": "type_mismatch", "table": s.table, "column": cname, "detail": `${s.table}.${cname}: expected ${expected}, got ${actual}` }]
                    }
                    let expected_nn = spec.not_null
                    if !spec.pk && expected_nn != live_c.not_null => {
                        let wanted = if expected_nn => "NOT NULL" else => "a column that takes NULL"
                        findings = findings + [#{ "kind": "nullability_mismatch", "table": s.table, "column": cname, "detail": `${s.table}.${cname}: expected ${wanted}` }]
                    }
                    // introspect knows keys and unique columns on SQLite only
                    if knows_keys => {
                        if spec.pk != live_c.pk => {
                            findings = findings + [#{ "kind": "key_mismatch", "table": s.table, "column": cname, "detail": `${s.table}.${cname}: expected ${if spec.pk => "to be in" else => "not to be in"} the primary key` }]
                        }
                        if !spec.pk && spec.unique != contains(live_t.unique_columns, cname) => {
                            findings = findings + [#{ "kind": "unique_mismatch", "table": s.table, "column": cname, "detail": `${s.table}.${cname}: expected ${if spec.unique => "UNIQUE" else => "no UNIQUE"}` }]
                        }
                    }
                }
            }
            for live_c in live_t.columns {
                if !contains(s.column_names, live_c.name) => {
                    findings = findings + [#{ "kind": "extra_column", "table": s.table, "column": live_c.name, "detail": `column '${s.table}.${live_c.name}' is not in schema` }]
                }
            }
            let live_idx_names = map(live_t.indexes, (i) => i.name)
            for idx in s.indexes ?? [] {
                let iname = idx.name ?? `idx_${s.table}_${join(idx.cols, "_")}`
                if !contains(live_idx_names, iname) => {
                    findings = findings + [#{ "kind": "missing_index", "table": s.table, "index": iname, "detail": `index '${iname}' is missing` }]
                } else if knows_keys => {
                    let live = first(filter(live_t.indexes, (i) => i.name == iname))
                    if live.cols != idx.cols || live.unique != (idx.unique ?? false) => {
                        findings = findings + [#{ "kind": "index_mismatch", "table": s.table, "index": iname, "detail": `index '${iname}' has other columns or uniqueness` }]
                    }
                }
            }
        }
    }

    for live_t in live_list {
        if !contains(declared_names, live_t.table) => {
            findings = findings + [#{ "kind": "extra_table", "table": live_t.table, "detail": `table '${live_t.table}' is not in declared schemas` }]
        }
    }

    Ok(findings)
}
