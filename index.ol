//! orm: typed records, queries, checked writes and migrations for SQLite and PostgreSQL.

use lib.macro
share use lib.macro { schema, model }

share use lib.error {
    OrmError,
    NotFound, MultipleRows, ValidationFailed, UniqueViolation, ForeignKeyViolation,
    NotNullViolation, CheckViolation, StaleRecord, SerializationFailure,
    DecodeFailed, Timeout, SqlError,
    format_error, classify_db_error,
}
share use lib.schema {
    Dialect, ColumnKind, ReferenceSpec, ColumnSpec, ColumnRef, IndexSpec, RelationSpec,
    col_int, col_float, col_text, col_bool, col_bytes, col_json, col_timestamp, col_date, col_uuid,
    has_many, belongs_to, has_one, many_to_many,
    col_ref, is_col_nullable, pk_columns, define_table, table_alias, column_spec_of, decode_column_value,
}
share use lib.expr {
    Expr, OrderTerm, col_expr, param, raw_expr,
    eq, neq, lt, lte, gt, gte, like, ilike,
    in_list, between, is_null, is_not_null,
    and_, or_, not_,
    sql_func, count_all, count_col, sum_col, avg_col, min_col, max_col, as_alias,
    asc, desc, in_subquery, exists_subquery,
}
share use lib.query {
    JoinKind, JoinClause, CteClause, PreloadSpec, Query,
    from, select, select_cols, distinct, where, or_where,
    join, left_join, right_join, group_by, having, order_by,
    limit, offset, with_cte, with_deleted, only_deleted, for_update,
    preload, preload_with, after_cursor,
}
share use lib.dialect {
    CompiledSql, quote_ident, to_sql, compile_count,
    compile_insert, compile_insert_many, compile_update, compile_upsert,
    compile_delete_by_pk, compile_update_all, compile_delete_all,
}
share use lib.adapter {
    QueryRecord, Repo,
    sqlite_repo, postgres_repo, with_schemas,
    recording_repo, recorded_queries, query_count, clear_recorded,
    all_maps, find, count, exists,
    raw_query, raw_query_one, raw_execute,
}
share use lib.preload {
    preload_records,
    all_loaded as all,
    one_loaded as one,
    one_or_err_loaded as one_or_err,
}
share use lib.stream {
    CursorPage, OffsetPage,
    paginate, paginate_cursor, paginate_offset,
    each_batch, all_frame, insert_frame,
}
share use lib.migrate {
    MigrationOp, MigrationPlan,
    CreateTable, DropTable, AddColumn, DropColumn, AlterColumn, RebuildTable, CreateIndex, DropIndex,
    sql_type_for, create_table_sql, create_indexes_sql, create_all, sqlite_memory,
    diff_schemas, has_destructive_ops, plan_to_step, migrate,
}
share use lib.introspect {
    introspect, check_drift,
}
share use lib.changeset {
    ChangesetAction, ConstraintSpec, Changeset,
    new_changeset, change, cast, put_change, delete_change, get_change, get_field,
    add_error, is_valid, changeset_errors,
    validate_required, validate_length, validate_number, validate_format,
    validate_inclusion, validate_exclusion, validate_custom,
    unique_constraint, foreign_key_constraint, check_constraint, apply_db_error,
}
share use lib.write {
    insert, update, upsert, delete, hard_delete, restore,
    insert_all, upsert_all, update_all, delete_all, transaction, with_retry,
}
