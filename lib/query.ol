//! Immutable pipeline query value and builders.

use lib.expr { Expr, OrderTerm, to_col_expr, and_, or_ }

share type JoinKind = "INNER" | "LEFT" | "RIGHT"

share type JoinClause = {
    kind: JoinKind,
    table: String,
    alias: String | (),
    on: Expr,
}

share type CteClause = {
    name: String,
    query: Any,
}

share type PreloadSpec = {
    path: String,
    scope: Any,
}

share type Query = {
    schema: Any,
    table: String,
    alias: String | (),
    select: [Expr],
    distinct: Bool,
    joins: [JoinClause],
    wheres: [Expr],
    group_by: [Expr],
    having: [Expr],
    orders: [OrderTerm],
    limit: Int | (),
    offset: Int | (),
    ctes: [CteClause],
    include_deleted: Bool,
    only_deleted: Bool,
    for_update: Bool,
    preloads: [PreloadSpec],
    cursor: [Any] | (),
}

share fn from(schema) -> Query = {
    schema: schema,
    table: schema.table,
    alias: schema.alias ?? (),
    select: [],
    distinct: false,
    joins: [],
    wheres: [],
    group_by: [],
    having: [],
    orders: [],
    limit: (),
    offset: (),
    ctes: [],
    include_deleted: false,
    only_deleted: false,
    for_update: false,
    preloads: [],
    cursor: (),
}

share fn select(query: Query, exprs: [Any]) -> Query =
    { ...query, select: map(exprs, to_col_expr) }

share fn select_cols(query: Query, cols: [Any]) -> Query =
    { ...query, select: map(cols, to_col_expr) }

share fn distinct(query: Query) -> Query =
    { ...query, distinct: true }

share fn where(query: Query, expr: Expr) -> Query =
    { ...query, wheres: query.wheres + [expr] }

/// Everything the query asks for so far, or else `expr`.
share fn or_where(query: Query, expr: Expr) -> Query = {
    let next_wheres = if len(query.wheres) == 0 => [expr]
        else => [or_([and_(query.wheres), expr])]
    { ...query, wheres: next_wheres }
}

fn add_join(query: Query, kind: JoinKind, target_schema, on_expr: Expr) -> Query =
    {
        ...query,
        joins: query.joins + [{
            kind: kind,
            table: target_schema.table,
            alias: target_schema.alias ?? (),
            on: on_expr,
        }],
    }

share fn join(query: Query, target_schema, on_expr: Expr) -> Query =
    add_join(query, "INNER", target_schema, on_expr)

share fn left_join(query: Query, target_schema, on_expr: Expr) -> Query =
    add_join(query, "LEFT", target_schema, on_expr)

share fn right_join(query: Query, target_schema, on_expr: Expr) -> Query =
    add_join(query, "RIGHT", target_schema, on_expr)

share fn group_by(query: Query, exprs: [Any]) -> Query =
    { ...query, group_by: query.group_by + map(exprs, to_col_expr) }

share fn having(query: Query, expr: Expr) -> Query =
    { ...query, having: query.having + [expr] }

share fn order_by(query: Query, terms: [OrderTerm]) -> Query =
    { ...query, orders: query.orders + terms }

share fn limit(query: Query, count: Int) -> Query =
    { ...query, limit: count }

share fn offset(query: Query, count: Int) -> Query =
    { ...query, offset: count }

share fn with_cte(query: Query, name: String, subquery: Query) -> Query =
    { ...query, ctes: query.ctes + [{ name: name, query: subquery }] }

share fn with_deleted(query: Query) -> Query =
    { ...query, include_deleted: true, only_deleted: false }

share fn only_deleted(query: Query) -> Query =
    { ...query, include_deleted: true, only_deleted: true }

share fn for_update(query: Query) -> Query =
    { ...query, for_update: true }

share fn preload(query: Query, path: String) -> Query =
    { ...query, preloads: query.preloads + [{ path: path, scope: () }] }

share fn preload_with(query: Query, path: String, scope_fn) -> Query =
    { ...query, preloads: query.preloads + [{ path: path, scope: scope_fn }] }

share fn after_cursor(query: Query, values: [Any]) -> Query =
    { ...query, cursor: values }
