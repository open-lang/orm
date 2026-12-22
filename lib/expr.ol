//! Composable SQL expression AST and order-term builders.

use lib.schema { ColumnRef }

share type Expr = enum {
    Col(ColumnRef),
    Param(Any),
    Raw(String, [Any]),
    Binary(Expr, String, Expr),
    Unary(String, Expr),
    And([Expr]),
    Or([Expr]),
    Not(Expr),
    InList(ColumnRef, [Any]),
    Between(Expr, Expr, Expr),
    IsNull(Expr),
    IsNotNull(Expr),
    Func(String, [Expr]),
    Agg(String, Expr | ()),
    Alias(Expr, String),
    InSubquery(ColumnRef, Any),
    Exists(Any),
}

share type OrderTerm = {
    expr: Expr,
    direction: "ASC" | "DESC",
    nulls: "FIRST" | "LAST" | (),
}

fn is_expr(value) -> Bool = match typeof(value) {
    "Expr" => true,
    _ => false,
}

fn is_col_ref(value) -> Bool = {
    let ty = typeof(value)
    if ty != "Object" && ty != "Map" => false
    else => (value.kind ?? "") == "col" && (value.name ?? "") != "" && (value.table ?? "") != ""
}

// `()` is what reading a column that is not there answers, so it is never
// taken for a value here. `param(())` is an explicit NULL.
share fn to_col_expr(value) -> Expr =
    if value == () => raise("expected a column or a value, got (): is the column's name right? (param(()) is NULL)")
    else if is_expr(value) => value
    else if is_col_ref(value) => Col(value)
    else => Param(value)

share fn to_col_ref(value) -> ColumnRef =
    if is_col_ref(value) => value
    else => match value {
        Col(cref) => cref,
        _ => raise(`expected a column reference, got ${show(value)}`),
    }

share fn col_expr(cref: ColumnRef) -> Expr = Col(cref)
share fn param(value) -> Expr = Param(value)
share fn raw_expr(sql: String, params: [Any] = []) -> Expr = Raw(sql, params)

// In SQL nothing equals NULL, so `= NULL` would match no row.
share fn eq(left, right) -> Expr =
    if right == () => IsNull(to_col_expr(left)) else => Binary(to_col_expr(left), "=", to_col_expr(right))
share fn neq(left, right) -> Expr =
    if right == () => IsNotNull(to_col_expr(left)) else => Binary(to_col_expr(left), "<>", to_col_expr(right))
share fn lt(left, right) -> Expr = Binary(to_col_expr(left), "<", to_col_expr(right))
share fn lte(left, right) -> Expr = Binary(to_col_expr(left), "<=", to_col_expr(right))
share fn gt(left, right) -> Expr = Binary(to_col_expr(left), ">", to_col_expr(right))
share fn gte(left, right) -> Expr = Binary(to_col_expr(left), ">=", to_col_expr(right))
share fn like(left, right) -> Expr = Binary(to_col_expr(left), "LIKE", to_col_expr(right))
share fn ilike(left, right) -> Expr = Binary(to_col_expr(left), "ILIKE", to_col_expr(right))

share fn in_list(column, values: [Any]) -> Expr = {
    let cref = to_col_ref(column)
    if !contains(values, ()) => return InList(cref, values)
    Or([InList(cref, filter(values, (value) => value != ())), IsNull(Col(cref))])
}
share fn between(target, low, high) -> Expr = Between(to_col_expr(target), to_col_expr(low), to_col_expr(high))
share fn is_null(target) -> Expr = IsNull(to_col_expr(target))
share fn is_not_null(target) -> Expr = IsNotNull(to_col_expr(target))

share fn and_(exprs: [Expr]) -> Expr = And(exprs)
share fn or_(exprs: [Expr]) -> Expr = Or(exprs)
share fn not_(expr: Expr) -> Expr = Not(expr)

share fn sql_func(name: String, args: [Any]) -> Expr = Func(name, map(args, (arg) => if arg == () => Param(()) else => to_col_expr(arg)))
share fn count_all() -> Expr = Agg("COUNT", ())
share fn count_col(column) -> Expr = Agg("COUNT", to_col_expr(column))
share fn sum_col(column) -> Expr = Agg("SUM", to_col_expr(column))
share fn avg_col(column) -> Expr = Agg("AVG", to_col_expr(column))
share fn min_col(column) -> Expr = Agg("MIN", to_col_expr(column))
share fn max_col(column) -> Expr = Agg("MAX", to_col_expr(column))
share fn as_alias(target, alias_name: String) -> Expr = Alias(to_col_expr(target), alias_name)

share fn asc(target, nulls: "FIRST" | "LAST" | () = ()) -> OrderTerm = {
    expr: to_col_expr(target),
    direction: "ASC",
    nulls: nulls,
}

share fn desc(target, nulls: "FIRST" | "LAST" | () = ()) -> OrderTerm = {
    expr: to_col_expr(target),
    direction: "DESC",
    nulls: nulls,
}

share fn in_subquery(column, subquery) -> Expr = InSubquery(to_col_ref(column), subquery)
share fn exists_subquery(subquery) -> Expr = Exists(subquery)
