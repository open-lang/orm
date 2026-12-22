//! SQL compiler for SQLite and PostgreSQL dialects.

use lib.schema { Dialect, ColumnRef, pk_columns }
use lib.expr { Expr, OrderTerm }
use lib.query { Query }

share type CompiledSql = {
    sql: String,
    params: [Any],
}

// SQLite binds 32,766 values in a statement at most. A list longer than
// this goes in as one JSON value.
let MANY_VALUES = 500

type CompilerState = {
    dialect: Dialect,
    params: [Any],
}

share fn quote_ident(name: String) -> String =
    "\"" + str.replace(name, "\"", "\"\"") + "\""

fn qualify_col(cref: ColumnRef) -> String = {
    let qualifier = cref.alias ?? cref.table
    `${quote_ident(qualifier)}.${quote_ident(cref.name)}`
}

fn push_param(state: CompilerState, value) -> (String, CompilerState) = {
    let next_params = state.params + [value]
    let placeholder = match state.dialect {
        "sqlite" => "?",
        "postgres" => `$${len(next_params)}`,
    }
    (placeholder, { ...state, params: next_params })
}

fn normalize_param_value(dialect: Dialect, col_kind: String, value) = {
    if value == () => return ()
    if col_kind == "json" => return unwrap(json.stringify(value))
    if col_kind == "float" && typeof(value) == "Int" => return to_float(value)
    if (col_kind == "date" || col_kind == "timestamp") && typeof(value) != "String" => return to_string(value)
    if dialect == "sqlite" && col_kind == "bool" && typeof(value) == "Bool" => return if value => 1 else => 0
    value
}

fn renumber_raw_sql(sql: String, raw_params: [Any], state: CompilerState) -> (String, CompilerState) = {
    match state.dialect {
        "sqlite" => (sql, { ...state, params: state.params + raw_params }),
        "postgres" => {
            let chars = str.chars(sql)
            let mut out = ""
            let mut in_single = false
            let mut in_double = false
            let mut p_idx = 0
            let mut cur_state = state
            let mut i = 0
            let total = len(chars)
            while i < total {
                let ch = chars[i]
                if ch == "'" && !in_double => {
                    out = out + ch
                    if in_single && i + 1 < total && chars[i + 1] == "'" => {
                        out = out + "'"
                        i = i + 1
                    } else => {
                        in_single = !in_single
                    }
                } else if ch == "\"" && !in_single => {
                    in_double = !in_double
                    out = out + ch
                } else if ch == "?" && !in_single && !in_double && p_idx < len(raw_params) => {
                    let (ph, next_state) = push_param(cur_state, raw_params[p_idx])
                    out = out + ph
                    cur_state = next_state
                    p_idx = p_idx + 1
                } else => {
                    out = out + ch
                }
                i = i + 1
            }
            (out, cur_state)
        },
    }
}

fn compile_expr(expr: Expr, state: CompilerState) -> (String, CompilerState) = match expr {
    Col(cref) => (qualify_col(cref), state),
    Param(val) => push_param(state, val),
    Raw(raw_sql, raw_params) => renumber_raw_sql(raw_sql, raw_params, state),
    Binary(left, op, right) => {
        if op == "ILIKE" && state.dialect == "sqlite" => {
            let (l_sql, s1) = compile_expr(left, state)
            let (r_sql, s2) = compile_expr(right, s1)
            return (`LOWER(${l_sql}) LIKE LOWER(${r_sql})`, s2)
        }
        let (l_sql, s1) = compile_expr(left, state)
        let (r_sql, s2) = compile_expr(right, s1)
        (`(${l_sql} ${op} ${r_sql})`, s2)
    },
    Unary(op, inner) => {
        let (inner_sql, s1) = compile_expr(inner, state)
        (`(${op} ${inner_sql})`, s1)
    },
    And(items) => compile_bool_group(items, " AND ", "1 = 1", state),
    Or(items) => compile_bool_group(items, " OR ", "1 = 0", state),
    Not(inner) => {
        let (inner_sql, s1) = compile_expr(inner, state)
        (`NOT (${inner_sql})`, s1)
    },
    InList(cref, values) => {
        if len(values) == 0 => return ("1 = 0", state)
        let col_sql = qualify_col(cref)
        match state.dialect {
            "postgres" => {
                let (ph, s1) = push_param(state, values)
                (`${col_sql} = ANY(${ph})`, s1)
            },
            "sqlite" => {
                if len(values) > MANY_VALUES && cref.col_type != "bytes" && cref.col_type != "float" => {
                    let (ph, s1) = push_param(state, unwrap(json.stringify(map(values, (item) => normalize_param_value("sqlite", cref.col_type, item)))))
                    return (`${col_sql} IN (SELECT value FROM json_each(${ph}))`, s1)
                }
                let mut cur = state
                let mut marks = []
                for item in values {
                    let (ph, s1) = push_param(cur, normalize_param_value("sqlite", cref.col_type, item))
                    marks = marks + [ph]
                    cur = s1
                }
                (`${col_sql} IN (${join(marks, ", ")})`, cur)
            },
        }
    },
    Between(target, low, high) => {
        let (t_sql, s1) = compile_expr(target, state)
        let (l_sql, s2) = compile_expr(low, s1)
        let (h_sql, s3) = compile_expr(high, s2)
        (`(${t_sql} BETWEEN ${l_sql} AND ${h_sql})`, s3)
    },
    IsNull(target) => {
        let (t_sql, s1) = compile_expr(target, state)
        (`${t_sql} IS NULL`, s1)
    },
    IsNotNull(target) => {
        let (t_sql, s1) = compile_expr(target, state)
        (`${t_sql} IS NOT NULL`, s1)
    },
    Func(name, args) => {
        let mut cur = state
        let mut compiled = []
        for arg in args {
            let (a_sql, s1) = compile_expr(arg, cur)
            compiled = compiled + [a_sql]
            cur = s1
        }
        (`${name}(${join(compiled, ", ")})`, cur)
    },
    Agg(name, target) => {
        if target == () => return (`${name}(*)`, state)
        let (t_sql, s1) = compile_expr(target, state)
        (`${name}(${t_sql})`, s1)
    },
    Alias(inner, alias_name) => {
        let (inner_sql, s1) = compile_expr(inner, state)
        (`${inner_sql} AS ${quote_ident(alias_name)}`, s1)
    },
    InSubquery(cref, subq) => {
        let (sub_sql, s1) = compile_select(subq, state)
        (`${qualify_col(cref)} IN (${sub_sql})`, s1)
    },
    Exists(subq) => {
        let (sub_sql, s1) = compile_select(subq, state)
        (`EXISTS (${sub_sql})`, s1)
    },
}

fn compile_bool_group(items: [Expr], sep: String, empty_sql: String, state: CompilerState) -> (String, CompilerState) = {
    if len(items) == 0 => return (empty_sql, state)
    let mut cur = state
    let mut parts = []
    for item in items {
        let (part_sql, s1) = compile_expr(item, cur)
        parts = parts + [part_sql]
        cur = s1
    }
    if len(parts) == 1 => (parts[0], cur)
    else => (`(${join(parts, sep)})`, cur)
}

// ORDER BY and GROUP BY name an aliased expression by its alias.
fn compile_by_name(expr: Expr, state: CompilerState) -> (String, CompilerState) = match expr {
    Alias(_, alias_name) => (quote_ident(alias_name), state),
    _ => compile_expr(expr, state),
}

fn compile_order_term(term: OrderTerm, state: CompilerState) -> (String, CompilerState) = {
    let (expr_sql, s1) = compile_by_name(term.expr, state)
    let base = `${expr_sql} ${term.direction}`
    let full = if term.nulls == () => base else => `${base} NULLS ${term.nulls}`
    (full, s1)
}

fn effective_wheres(query: Query) -> [Expr] = {
    let sd_col = query.schema.soft_delete_column ?? ()
    if sd_col == () => return query.wheres
    let qual = query.alias ?? query.table
    let cref = { kind: "col", table: query.table, name: sd_col, col_type: "timestamp", alias: qual }
    if query.only_deleted => query.wheres + [IsNotNull(Col(cref))]
    else if query.include_deleted => query.wheres
    else => query.wheres + [IsNull(Col(cref))]
}

fn compile_select(query: Query, state: CompilerState) -> (String, CompilerState) = {
    let mut cur = state
    let mut cte_parts = []
    for cte in query.ctes {
        let (cte_sql, s1) = compile_select(cte.query, cur)
        cte_parts = cte_parts + [`${quote_ident(cte.name)} AS (${cte_sql})`]
        cur = s1
    }
    let with_prefix = if len(cte_parts) == 0 => "" else => `WITH ${join(cte_parts, ", ")} `

    let from_qual = query.alias ?? query.table
    let select_sql = if len(query.select) == 0 => `${quote_ident(from_qual)}.*`
        else => {
            let mut cols = []
            for expr in query.select {
                let (e_sql, s1) = compile_expr(expr, cur)
                cols = cols + [e_sql]
                cur = s1
            }
            join(cols, ", ")
        }
    let distinct_kw = if query.distinct => "DISTINCT " else => ""
    let from_sql = table_with_alias(query)

    let mut sql = `${with_prefix}SELECT ${distinct_kw}${select_sql} FROM ${from_sql}`

    for j in query.joins {
        let j_table = if j.alias == () => quote_ident(j.table)
            else => `${quote_ident(j.table)} AS ${quote_ident(j.alias)}`
        let (on_sql, s1) = compile_expr(j.on, cur)
        sql = `${sql} ${j.kind} JOIN ${j_table} ON ${on_sql}`
        cur = s1
    }

    let wheres = effective_wheres(query)
    if len(wheres) > 0 => {
        let mut w_parts = []
        for w in wheres {
            let (w_sql, s1) = compile_expr(w, cur)
            w_parts = w_parts + [w_sql]
            cur = s1
        }
        sql = `${sql} WHERE ${join(w_parts, " AND ")}`
    }

    if len(query.group_by) > 0 => {
        let mut g_parts = []
        for g in query.group_by {
            let (g_sql, s1) = compile_by_name(g, cur)
            g_parts = g_parts + [g_sql]
            cur = s1
        }
        sql = `${sql} GROUP BY ${join(g_parts, ", ")}`
    }

    if len(query.having) > 0 => {
        let mut h_parts = []
        for h in query.having {
            let (h_sql, s1) = compile_expr(h, cur)
            h_parts = h_parts + [h_sql]
            cur = s1
        }
        sql = `${sql} HAVING ${join(h_parts, " AND ")}`
    }

    if len(query.orders) > 0 => {
        let mut o_parts = []
        for o in query.orders {
            let (o_sql, s1) = compile_order_term(o, cur)
            o_parts = o_parts + [o_sql]
            cur = s1
        }
        sql = `${sql} ORDER BY ${join(o_parts, ", ")}`
    }

    if query.limit != () => {
        let (l_ph, s1) = push_param(cur, query.limit)
        sql = `${sql} LIMIT ${l_ph}`
        cur = s1
    } else if query.offset != () && cur.dialect == "sqlite" => {
        // SQLite has no OFFSET without a LIMIT; -1 is no limit.
        sql = `${sql} LIMIT -1`
    }

    if query.offset != () => {
        let (o_ph, s1) = push_param(cur, query.offset)
        sql = `${sql} OFFSET ${o_ph}`
        cur = s1
    }

    if query.for_update && cur.dialect == "postgres" => {
        sql = `${sql} FOR UPDATE`
    }

    (sql, cur)
}

fn table_with_alias(query: Query) -> String =
    if query.alias == () => quote_ident(query.table)
    else => `${quote_ident(query.table)} AS ${quote_ident(query.alias)}`

share fn to_sql(query: Query, dialect: Dialect) -> CompiledSql = {
    let (sql, final_state) = compile_select(query, { dialect: dialect, params: [] })
    { sql: sql, params: final_state.params }
}

share fn compile_count(query: Query, dialect: Dialect) -> CompiledSql = {
    let stripped = { ...query, orders: [], limit: (), offset: () }
    if query.distinct || len(query.group_by) > 0 => {
        // PostgreSQL has no `table.*` in a grouped select.
        let counted = if len(query.select) == 0 && len(query.group_by) > 0 => { ...stripped, select: query.group_by } else => stripped
        let (inner_sql, s1) = compile_select(counted, { dialect: dialect, params: [] })
        { sql: `SELECT COUNT(*) AS "count" FROM (${inner_sql}) AS "_orm_count"`, params: s1.params }
    } else => {
        let count_q = { ...stripped, select: [Agg("COUNT", ())] }
        let (c_sql, s2) = compile_select(count_q, { dialect: dialect, params: [] })
        { sql: c_sql, params: s2.params }
    }
}

fn col_kind_of(schema, col_name: String) -> String = {
    let spec = map_get(schema.columns, col_name)
    if spec == () => "text" else => spec.kind
}

share fn compile_insert(schema, data: Map, dialect: Dialect, returning: Bool = true) -> CompiledSql = {
    let cols = map_keys(data)
    let mut cur: CompilerState = { dialect: dialect, params: [] }
    let mut col_sqls = []
    let mut val_sqls = []
    for col in cols {
        col_sqls = col_sqls + [quote_ident(col)]
        let raw = normalize_param_value(dialect, col_kind_of(schema, col), map_get(data, col))
        let (ph, s1) = push_param(cur, raw)
        val_sqls = val_sqls + [ph]
        cur = s1
    }
    let ret = if returning => " RETURNING *" else => ""
    let sql = if len(cols) == 0 => `INSERT INTO ${quote_ident(schema.table)} DEFAULT VALUES${ret}`
        else => `INSERT INTO ${quote_ident(schema.table)} (${join(col_sqls, ", ")}) VALUES (${join(val_sqls, ", ")})${ret}`
    { sql: sql, params: cur.params }
}

share fn compile_insert_many(schema, cols: [String], rows: [Map], dialect: Dialect) -> CompiledSql = {
    let kinds = map(cols, (col) => col_kind_of(schema, col))
    let width = len(cols)
    let mut params = []
    for row in rows {
        for i in 0..width { params = params + [normalize_param_value(dialect, kinds[i], map_get(row, cols[i]))] }
    }
    let tuples = match dialect {
        "sqlite" => {
            let marks = "(" + join(map(cols, (_col) => "?"), ", ") + ")"
            map(rows, (_row) => marks)
        },
        "postgres" => map(range(0, len(rows)), (r) => "(" + join(map(range(1, width + 1), (i) => `$${r * width + i}`), ", ") + ")"),
    }
    { sql: `INSERT INTO ${quote_ident(schema.table)} (${join(map(cols, quote_ident), ", ")}) VALUES ${join(tuples, ", ")}`, params: params }
}

share fn compile_update(schema, data: Map, pk_value, lock_value, dialect: Dialect, returning: Bool = true) -> CompiledSql = {
    let cols = map_keys(data)
    let mut cur: CompilerState = { dialect: dialect, params: [] }
    let mut sets = []
    for col in cols {
        let raw = normalize_param_value(dialect, col_kind_of(schema, col), map_get(data, col))
        let (ph, s1) = push_param(cur, raw)
        sets = sets + [`${quote_ident(col)} = ${ph}`]
        cur = s1
    }
    let lock_col = schema.lock_column ?? ()
    if lock_col != () && lock_value != () => {
        let q_lock = quote_ident(lock_col)
        sets = sets + [`${q_lock} = ${q_lock} + 1`]
    }
    let keys = pk_columns(schema)
    let mut key_sqls = []
    for key in keys {
        let (pk_ph, s2) = push_param(cur, if len(keys) == 1 => pk_value else => map_get(pk_value, key))
        key_sqls = key_sqls + [`${quote_ident(key)} = ${pk_ph}`]
        cur = s2
    }
    let mut where_sql = join(key_sqls, " AND ")
    if lock_col != () && lock_value != () => {
        let (lk_ph, s3) = push_param(cur, lock_value)
        where_sql = `${where_sql} AND ${quote_ident(lock_col)} = ${lk_ph}`
        cur = s3
    }
    let ret = if returning => " RETURNING *" else => ""
    {
        sql: `UPDATE ${quote_ident(schema.table)} SET ${join(sets, ", ")} WHERE ${where_sql}${ret}`,
        params: cur.params,
    }
}

share fn compile_upsert(schema, data: Map, conflict_cols: [String], update_cols: [String] | (), dialect: Dialect, returning: Bool = true) -> CompiledSql = {
    let ins = compile_insert(schema, data, dialect, false)
    let targets = update_cols ?? filter(map_keys(data), (c) => !contains(conflict_cols, c))
    let ret = if returning => " RETURNING *" else => ""
    { sql: `${ins.sql} ${on_conflict_sql(schema, conflict_cols, targets)}${ret}`, params: ins.params }
}

/// What an insert does with a row that is there. A write that changes the
/// row also moves its lock column on, as an update does.
share fn on_conflict_sql(schema, conflict_cols: [String], update_cols: [String]) -> String = {
    let conflicts = join(map(conflict_cols, quote_ident), ", ")
    let lock_col = schema.lock_column ?? ()
    let targets = filter(update_cols, (c) => c != lock_col)
    if len(targets) == 0 => return `ON CONFLICT (${conflicts}) DO NOTHING`
    let assigns = map(targets, (c) => `${quote_ident(c)} = excluded.${quote_ident(c)}`)
    let changes_row = any(targets, (c) => !contains(conflict_cols, c))
    let bump = if lock_col != () && changes_row => [`${quote_ident(lock_col)} = ${quote_ident(schema.table)}.${quote_ident(lock_col)} + 1`] else => []
    `ON CONFLICT (${conflicts}) DO UPDATE SET ${join(assigns + bump, ", ")}`
}

share fn compile_delete_by_pk(schema, pk_value, dialect: Dialect) -> CompiledSql = {
    let (ph, s1) = push_param({ dialect: dialect, params: [] }, pk_value)
    { sql: `DELETE FROM ${quote_ident(schema.table)} WHERE ${quote_ident(schema.pk)} = ${ph}`, params: s1.params }
}

share fn compile_update_all(query: Query, updates: Map, dialect: Dialect) -> CompiledSql = {
    let schema = query.schema
    let cols = map_keys(updates)
    let mut cur: CompilerState = { dialect: dialect, params: [] }
    let mut sets = []
    for col in cols {
        let raw = normalize_param_value(dialect, col_kind_of(schema, col), map_get(updates, col))
        let (ph, s1) = push_param(cur, raw)
        sets = sets + [`${quote_ident(col)} = ${ph}`]
        cur = s1
    }
    let wheres = effective_wheres(query)
    let mut sql = `UPDATE ${table_with_alias(query)} SET ${join(sets, ", ")}`
    if len(wheres) > 0 => {
        let mut w_parts = []
        for w in wheres {
            let (w_sql, s1) = compile_expr(w, cur)
            w_parts = w_parts + [w_sql]
            cur = s1
        }
        sql = `${sql} WHERE ${join(w_parts, " AND ")}`
    }
    { sql: sql, params: cur.params }
}

share fn compile_delete_all(query: Query, dialect: Dialect) -> CompiledSql = {
    let mut cur: CompilerState = { dialect: dialect, params: [] }
    let wheres = effective_wheres(query)
    let mut sql = `DELETE FROM ${table_with_alias(query)}`
    if len(wheres) > 0 => {
        let mut w_parts = []
        for w in wheres {
            let (w_sql, s1) = compile_expr(w, cur)
            w_parts = w_parts + [w_sql]
            cur = s1
        }
        sql = `${sql} WHERE ${join(w_parts, " AND ")}`
    }
    { sql: sql, params: cur.params }
}
