//! Batched, N+1-free association preloading and preload-aware read entrypoints.

use lib.error { OrmError, NotFound, MultipleRows, DecodeFailed }
use lib.schema { col_ref }
use lib.expr { eq, in_list, as_alias }
use lib.query { Query, PreloadSpec, from, where, limit, join as query_join, select }
use lib.dialect { quote_ident, to_sql }
use lib.adapter { Repo, all_maps, decode_rows, query_raw_maps }

let OWNER_KEY_ALIAS = "_orm_owner_key"

// Unlike row_map, this keeps the relations already loaded.
fn to_row_map(schema, record) -> Map = {
    let ty = typeof(record)
    if ty == "Map" => record
    else if ty == "Object" => fold(map_keys(record), #{}, (acc, k) => map_set(acc, k, map_get(record, k)))
    else => (schema.encode)(record)
}

fn unique_non_null(values: [Any]) -> [Any] = {
    let mut seen = #{}
    for val in values {
        if val != () => { seen = map_set(seen, key_str(val), val) }
    }
    map_values(seen)
}

fn resolve_target_schema(repo: Repo, table_name: String) -> Result<Any, OrmError> = {
    let found = map_get(repo.schemas, table_name)
    if found == () => Err(DecodeFailed(table_name, `schema '${table_name}' is not registered on repo (pass opts.schemas or with_schemas)`))
    else => Ok(found)
}

fn group_by_path(preloads: [PreloadSpec]) -> Map = {
    let mut grouped = #{}
    for spec in preloads {
        let parts = str.split(spec.path, ".")
        let head_name = parts[0]
        let existing = map_get(grouped, head_name) ?? { scope: (), nested: [] }
        if len(parts) == 1 => {
            grouped = map_set(grouped, head_name, { ...existing, scope: spec.scope })
        } else => {
            let tail = join(col.slice(parts, 1, len(parts)), ".")
            grouped = map_set(grouped, head_name, {
                ...existing,
                nested: existing.nested + [{ path: tail, scope: spec.scope }],
            })
        }
    }
    grouped
}

fn apply_scope(q: Query, scope_fn) -> Query =
    if scope_fn == () => q else => scope_fn(q)

fn key_str(value) -> String = to_string(value)

fn preload_one_relation(
    repo: Repo,
    parent_schema,
    parents: [Map],
    rel_name: String,
    scope_fn,
    nested_preloads: [PreloadSpec]
) -> Result<[Map], OrmError> = {
    let rel = map_get(parent_schema.relations, rel_name)
    if rel == () => return Err(DecodeFailed(parent_schema.table, `unknown relation '${rel_name}'`))
    let target_schema = resolve_target_schema(repo, rel.target)?

    match rel.kind {
        "has_many" | "has_one" => {
            let owner_key = rel.owner_key ?? (parent_schema.pk ?? "id")
            let fk = rel.fk ?? `${parent_schema.table}_id`
            let parent_keys = unique_non_null(map(parents, (p) => map_get(p, owner_key)))
            let fallback = if rel.kind == "has_many" => [] else => ()
            if len(parent_keys) == 0 => {
                return Ok(map(parents, (p) => map_set(p, rel_name, fallback)))
            }
            let fk_spec = map_get(target_schema.columns, fk)
            if fk_spec == () => return Err(DecodeFailed(target_schema.table, `missing foreign key column '${fk}'`))
            let fk_col = col_ref(target_schema.table, fk, fk_spec.kind)
            let child_q = from(target_schema) |> where(in_list(fk_col, parent_keys)) |> apply_scope(scope_fn)
            let child_rows = all_maps(repo, child_q)?
            let decoded_children = decode_rows(repo, target_schema, child_rows)?
            let mut child_maps = map(decoded_children, (c) => to_row_map(target_schema, c))
            if len(nested_preloads) > 0 && len(child_maps) > 0 => {
                child_maps = preload_records(repo, target_schema, child_maps, nested_preloads)?
            }
            let mut buckets = #{}
            for child in child_maps {
                let k = key_str(map_get(child, fk))
                let cur = map_get(buckets, k) ?? []
                buckets = map_set(buckets, k, cur + [child])
            }
            Ok(map(parents, (p) => {
                let pk_val = map_get(p, owner_key)
                let matched = if pk_val == () => [] else => (map_get(buckets, key_str(pk_val)) ?? [])
                let attached = if rel.kind == "has_many" => matched
                    else if len(matched) > 0 => matched[0]
                    else => ()
                map_set(p, rel_name, attached)
            }))
        },
        "belongs_to" => {
            let fk = rel.fk ?? `${rel.target}_id`
            let target_key = rel.target_key ?? (target_schema.pk ?? "id")
            let fk_values = unique_non_null(map(parents, (p) => map_get(p, fk)))
            if len(fk_values) == 0 => {
                return Ok(map(parents, (p) => map_set(p, rel_name, ())))
            }
            let tk_spec = map_get(target_schema.columns, target_key)
            if tk_spec == () => return Err(DecodeFailed(target_schema.table, `missing target key column '${target_key}'`))
            let tk_col = col_ref(target_schema.table, target_key, tk_spec.kind)
            let target_q = from(target_schema) |> where(in_list(tk_col, fk_values)) |> apply_scope(scope_fn)
            let target_rows = all_maps(repo, target_q)?
            let decoded_targets = decode_rows(repo, target_schema, target_rows)?
            let mut target_maps = map(decoded_targets, (t) => to_row_map(target_schema, t))
            if len(nested_preloads) > 0 && len(target_maps) > 0 => {
                target_maps = preload_records(repo, target_schema, target_maps, nested_preloads)?
            }
            let mut by_key = #{}
            for t in target_maps {
                by_key = map_set(by_key, key_str(map_get(t, target_key)), t)
            }
            Ok(map(parents, (p) => {
                let fk_val = map_get(p, fk)
                let attached = if fk_val == () => () else => (map_get(by_key, key_str(fk_val)) ?? ())
                map_set(p, rel_name, attached)
            }))
        },
        "many_to_many" => {
            let through_name = rel.through ?? ()
            if through_name == () => return Err(DecodeFailed(parent_schema.table, `many_to_many '${rel_name}' requires through`))
            let owner_key = rel.owner_key ?? (parent_schema.pk ?? "id")
            let target_key = rel.target_key ?? (target_schema.pk ?? "id")
            let fk = rel.fk ?? `${parent_schema.table}_id`
            let other_fk = rel.other_fk ?? `${rel.target}_id`
            let parent_keys = unique_non_null(map(parents, (p) => map_get(p, owner_key)))
            if len(parent_keys) == 0 => {
                return Ok(map(parents, (p) => map_set(p, rel_name, [])))
            }
            let join_schema = { table: through_name, alias: () }
            let owner_col = col_ref(through_name, fk, "int")
            let other_col = col_ref(through_name, other_fk, "int")
            let target_spec = map_get(target_schema.columns, target_key)
            let tk_col = col_ref(target_schema.table, target_key, target_spec.kind)
            let target_cols = map(target_schema.column_names, (cname) => {
                let cspec = map_get(target_schema.columns, cname)
                col_ref(target_schema.table, cname, cspec.kind)
            })
            let m2m_q = from(target_schema)
                |> select(target_cols + [as_alias(owner_col, OWNER_KEY_ALIAS)])
                |> query_join(join_schema, eq(tk_col, other_col))
                |> where(in_list(owner_col, parent_keys))
                |> apply_scope(scope_fn)
            let compiled = to_sql(m2m_q, repo.dialect)
            let joined_rows = query_raw_maps(repo, compiled.sql, compiled.params, "preload_m2m")?
            let decoded_targets = decode_rows(repo, target_schema, joined_rows)?
            let mut target_maps = map(range(0, len(decoded_targets)), (i) => {
                let tm = to_row_map(target_schema, decoded_targets[i])
                map_set(tm, OWNER_KEY_ALIAS, map_get(joined_rows[i], OWNER_KEY_ALIAS))
            })
            if len(nested_preloads) > 0 && len(target_maps) > 0 => {
                target_maps = preload_records(repo, target_schema, target_maps, nested_preloads)?
            }
            let mut buckets = #{}
            for tm in target_maps {
                let owner_id = map_get(tm, OWNER_KEY_ALIAS)
                let k = key_str(owner_id)
                let clean = strip_key(tm, OWNER_KEY_ALIAS)
                let cur = map_get(buckets, k) ?? []
                buckets = map_set(buckets, k, cur + [clean])
            }
            Ok(map(parents, (p) => {
                let pk_val = map_get(p, owner_key)
                let matched = if pk_val == () => [] else => (map_get(buckets, key_str(pk_val)) ?? [])
                map_set(p, rel_name, matched)
            }))
        },
        _ => Err(DecodeFailed(parent_schema.table, `unsupported relation kind '${rel.kind}'`)),
    }
}

fn strip_key(m: Map, drop_key: String) -> Map = {
    let mut out = #{}
    for k in map_keys(m) {
        if k != drop_key => {
            out = map_set(out, k, map_get(m, k))
        }
    }
    out
}

share fn preload_records(repo: Repo, schema, records: [Any], preloads: [PreloadSpec]) -> Result<[Map], OrmError> = {
    if len(records) == 0 || len(preloads) == 0 => {
        return Ok(map(records, (r) => to_row_map(schema, r)))
    }
    let grouped = group_by_path(preloads)
    let mut current = map(records, (r) => to_row_map(schema, r))
    for rel_name in map_keys(grouped) {
        let entry = map_get(grouped, rel_name)
        current = preload_one_relation(repo, schema, current, rel_name, entry.scope, entry.nested)?
    }
    Ok(current)
}

share fn all_loaded(repo: Repo, query: Query) -> Result<[Any], OrmError> = {
    let rows = all_maps(repo, query)?
    if len(query.select) > 0 => return Ok(rows)
    let decoded = decode_rows(repo, query.schema, rows)?
    if len(query.preloads) == 0 => Ok(decoded)
    else => preload_records(repo, query.schema, decoded, query.preloads)
}

share fn one_loaded(repo: Repo, query: Query) -> Result<Any, OrmError> = {
    let bounded = if query.limit == () => limit(query, 2) else => query
    let rows = all_loaded(repo, bounded)?
    if len(rows) == 0 => Ok(())
    else if len(rows) > 1 => Err(MultipleRows(query.table))
    else => Ok(rows[0])
}

share fn one_or_err_loaded(repo: Repo, query: Query) -> Result<Any, OrmError> = {
    let item = one_loaded(repo, query)?
    if item == () => Err(NotFound(query.table)) else => Ok(item)
}
