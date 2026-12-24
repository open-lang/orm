//! Error enum and dialect-specific database error classification.

share type OrmError = enum {
    NotFound(String),
    MultipleRows(String),
    ValidationFailed(Map),
    UniqueViolation(String, String),
    ForeignKeyViolation(String, String),
    NotNullViolation(String, String),
    CheckViolation(String, String),
    StaleRecord(String, Any),
    SerializationFailure(String),
    DecodeFailed(String, String),
    Timeout(Int),
    SqlError(String, String),
}

share fn format_error(error: OrmError) -> String = match error {
    NotFound(detail) => `not found: ${detail}`,
    MultipleRows(detail) => `expected one row, got multiple: ${detail}`,
    ValidationFailed(errors) => `validation failed: ${show(errors)}`,
    UniqueViolation(target, detail) => `unique violation on ${target}: ${detail}`,
    ForeignKeyViolation(target, detail) => `foreign key violation on ${target}: ${detail}`,
    NotNullViolation(target, detail) => `not-null violation on ${target}: ${detail}`,
    CheckViolation(target, detail) => `check violation on ${target}: ${detail}`,
    StaleRecord(table, id) => `stale record in ${table} (${show(id)})`,
    SerializationFailure(detail) => `serialization failure: ${detail}`,
    DecodeFailed(model_name, detail) => `decode failed for ${model_name}: ${detail}`,
    Timeout(ms) => `query timed out after ${ms} ms`,
    SqlError(code, detail) => if code == "" => detail else => `[${code}] ${detail}`,
}

share fn classify_db_error(dialect: "sqlite" | "postgres", message: String) -> OrmError =
    match dialect {
        "sqlite" => classify_sqlite_error(message),
        "postgres" => classify_postgres_error(message),
    }

fn classify_sqlite_error(message: String) -> OrmError = {
    if str.contains(message, "UNIQUE constraint failed:") => {
        let target = str.trim(after_marker(message, "UNIQUE constraint failed:"))
        return UniqueViolation(target, message)
    }
    if str.contains(message, "NOT NULL constraint failed:") => {
        let target = str.trim(after_marker(message, "NOT NULL constraint failed:"))
        return NotNullViolation(target, message)
    }
    if str.contains(message, "FOREIGN KEY constraint failed") => {
        return ForeignKeyViolation("foreign_key", message)
    }
    if str.contains(message, "CHECK constraint failed:") => {
        let target = str.trim(after_marker(message, "CHECK constraint failed:"))
        return CheckViolation(target, message)
    }
    if str.contains(message, "timed out after ") => {
        let rest = after_marker(message, "timed out after ")
        let parts = str.split(str.trim(rest), " ")
        let parsed = if len(parts) > 0 => unwrap_or(str.parse_int(parts[0]), 0) else => 0
        return Timeout(parsed)
    }
    if str.contains(message, "database is locked") || str.contains(message, "database table is locked") => {
        return SerializationFailure(message)
    }
    if str.contains(message, "interrupted") => {
        return Timeout(0)
    }
    SqlError("sqlite", message)
}

fn classify_postgres_error(message: String) -> OrmError = {
    let code = extract_sqlstate(message)
    if code == "23505" => return UniqueViolation(extract_pg_target(message), message)
    if code == "23503" => return ForeignKeyViolation(extract_pg_target(message), message)
    if code == "23502" => return NotNullViolation(extract_pg_target(message), message)
    if code == "23514" => return CheckViolation(extract_pg_target(message), message)
    if code == "40001" || code == "40P01" => return SerializationFailure(message)
    if code == "57014" => return Timeout(0)
    SqlError(code, message)
}

fn after_marker(text: String, marker: String) -> String = {
    let idx = str.index_of(text, marker)
    if idx < 0 => ""
    else => str.substring(text, idx + str.length(marker), str.length(text))
}

fn extract_sqlstate(message: String) -> String = {
    let marker = "[SQLSTATE "
    let idx = str.index_of(message, marker)
    if idx < 0 => return ""
    let rest = str.substring(message, idx + str.length(marker), str.length(message))
    let end = str.index_of(rest, "]")
    if end < 0 => "" else => str.substring(rest, 0, end)
}

// The constraint a message names, or else the first name in it: the column,
// for a NULL. A foreign key's and a check's message name the table first.
fn extract_pg_target(text: String) -> String = {
    let named = after_marker(text, " constraint ")
    let message = if str.starts_with(named, "\"") => named else => text
    let first_q = str.index_of(message, "\"")
    if first_q < 0 => return "constraint"
    let after_q = str.substring(message, first_q + 1, str.length(message))
    let second_q = str.index_of(after_q, "\"")
    if second_q < 0 => "constraint" else => str.substring(after_q, 0, second_q)
}
