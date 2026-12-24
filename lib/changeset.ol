//! Immutable changesets, casting, validation, and constraint-to-error mapping.

use lib.schema { row_map }
use lib.error { OrmError, ValidationFailed, UniqueViolation, ForeignKeyViolation, CheckViolation }

share type ChangesetAction = "insert" | "update"

share type ConstraintSpec = {
    kind: "unique" | "foreign_key" | "check",
    field: String,
    name: String,
    message: String,
}

share type Changeset = {
    schema: Any,
    action: ChangesetAction,
    original: Any,
    params: Map,
    changes: Map,
    errors: Map,
    constraints: [ConstraintSpec],
    valid: Bool,
}

fn as_map(value) -> Map = {
    let ty = typeof(value)
    if ty == "Map" => value
    else => fold(map_keys(value), #{}, (acc, k) => map_set(acc, k, map_get(value, k)))
}

share fn new_changeset(schema, params = #{}) -> Changeset = {
    schema: schema,
    action: "insert",
    original: (),
    params: as_map(params),
    changes: #{},
    errors: #{},
    constraints: [],
    valid: true,
}

share fn change(existing, schema, params = #{}) -> Changeset = {
    let base_map = row_map(schema, existing)
    let param_map = as_map(params)
    let mut dirty = #{}
    for key in map_keys(param_map) {
        if contains(schema.column_names, key) => {
            let next_val = map_get(param_map, key)
            let prev_val = map_get(base_map, key)
            if !values_equal(prev_val, next_val) => {
                dirty = map_set(dirty, key, next_val)
            }
        }
    }
    {
        schema: schema,
        action: "update",
        original: existing,
        params: param_map,
        changes: dirty,
        errors: #{},
        constraints: [],
        valid: true,
    }
}

fn values_equal(left, right) -> Bool = {
    let lt = typeof(left)
    let rt = typeof(right)
    if lt == "Function" || rt == "Function" => false
    else if lt != rt => false
    else => left == right
}

share fn cast(cs: Changeset, allowed: [String]) -> Changeset = {
    let base_map = if cs.original == () => #{} else => row_map(cs.schema, cs.original)
    let mut next_changes = cs.changes
    for field in allowed {
        if map_has_key(cs.params, field) && contains(cs.schema.column_names, field) => {
            let next_val = map_get(cs.params, field)
            let prev_val = map_get(base_map, field)
            if cs.action == "insert" || !values_equal(prev_val, next_val) => {
                next_changes = map_set(next_changes, field, next_val)
            }
        }
    }
    { ...cs, changes: next_changes }
}

share fn put_change(cs: Changeset, field: String, value) -> Changeset =
    { ...cs, changes: map_set(cs.changes, field, value) }

share fn delete_change(cs: Changeset, field: String) -> Changeset = {
    let mut next_changes = #{}
    for key in map_keys(cs.changes) {
        if key != field => {
            next_changes = map_set(next_changes, key, map_get(cs.changes, key))
        }
    }
    { ...cs, changes: next_changes }
}

share fn get_change(cs: Changeset, field: String) =
    map_get(cs.changes, field)

share fn get_field(cs: Changeset, field: String) = {
    if map_has_key(cs.changes, field) => return map_get(cs.changes, field)
    if cs.original != () => {
        let base_map = row_map(cs.schema, cs.original)
        if map_has_key(base_map, field) => return map_get(base_map, field)
    }
    let col_spec = map_get(cs.schema.columns, field)
    if col_spec != () && col_spec.has_default => col_spec.default
    else => ()
}

share fn add_error(cs: Changeset, field: String, message: String) -> Changeset = {
    let existing = map_get(cs.errors, field) ?? []
    let next_errors = map_set(cs.errors, field, existing + [message])
    { ...cs, errors: next_errors, valid: false }
}

share fn is_valid(cs: Changeset) -> Bool = cs.valid

share fn changeset_errors(cs: Changeset) -> Map = cs.errors

fn is_blank(value) -> Bool = {
    if value == () => true
    else if typeof(value) == "String" => str.trim(value) == ""
    else => false
}

share fn validate_required(cs: Changeset, fields: [String], message: String = "is required") -> Changeset = {
    let mut cur = cs
    for field in fields {
        if is_blank(get_field(cur, field)) => {
            cur = add_error(cur, field, message)
        }
    }
    cur
}

share fn validate_length(cs: Changeset, field: String, opts = {}) -> Changeset = {
    let value = get_field(cs, field)
    if value == () => return cs
    let size = if typeof(value) == "String" => str.length(value)
        else if typeof(value) == "List" => len(value)
        else => return cs
    let mut cur = cs
    let min_len = opts.min ?? ()
    let max_len = opts.max ?? ()
    let exact_len = opts.is ?? ()
    if exact_len != () && size != exact_len => {
        cur = add_error(cur, field, opts.message ?? `must have length ${exact_len}`)
    }
    if min_len != () && size < min_len => {
        cur = add_error(cur, field, opts.message ?? `must be at least ${min_len}`)
    }
    if max_len != () && size > max_len => {
        cur = add_error(cur, field, opts.message ?? `must be at most ${max_len}`)
    }
    cur
}

share fn validate_number(cs: Changeset, field: String, opts = {}) -> Changeset = {
    let value = get_field(cs, field)
    if value == () => return cs
    let ty = typeof(value)
    if ty != "Int" && ty != "Float" => return add_error(cs, field, "must be a number")
    let mut cur = cs
    if opts.gt != () && !(value > opts.gt) => {
        cur = add_error(cur, field, opts.message ?? `must be greater than ${opts.gt}`)
    }
    if opts.gte != () && !(value >= opts.gte) => {
        cur = add_error(cur, field, opts.message ?? `must be at least ${opts.gte}`)
    }
    if opts.lt != () && !(value < opts.lt) => {
        cur = add_error(cur, field, opts.message ?? `must be less than ${opts.lt}`)
    }
    if opts.lte != () && !(value <= opts.lte) => {
        cur = add_error(cur, field, opts.message ?? `must be at most ${opts.lte}`)
    }
    if opts.eq != () && !(value == opts.eq) => {
        cur = add_error(cur, field, opts.message ?? `must equal ${opts.eq}`)
    }
    cur
}

share fn validate_format(cs: Changeset, field: String, pattern: String, message: String = "has invalid format") -> Changeset = {
    let value = get_field(cs, field)
    if value == () => return cs
    if typeof(value) != "String" => return add_error(cs, field, message)
    match re.is_match(pattern, value) {
        Ok(matched) => if matched => cs else => add_error(cs, field, message),
        Err(err) => add_error(cs, field, `invalid pattern: ${err}`),
    }
}

share fn validate_inclusion(cs: Changeset, field: String, allowed: [Any], message: String = "is not allowed") -> Changeset = {
    let value = get_field(cs, field)
    if value == () => return cs
    if contains(allowed, value) => cs else => add_error(cs, field, message)
}

share fn validate_exclusion(cs: Changeset, field: String, disallowed: [Any], message: String = "is reserved") -> Changeset = {
    let value = get_field(cs, field)
    if value == () => return cs
    if contains(disallowed, value) => add_error(cs, field, message) else => cs
}

share fn validate_custom(cs: Changeset, field: String, predicate, message: String) -> Changeset = {
    let value = get_field(cs, field)
    if predicate(value) => cs else => add_error(cs, field, message)
}

share fn unique_constraint(cs: Changeset, field: String, message: String = "has already been taken") -> Changeset =
    { ...cs, constraints: cs.constraints + [{ kind: "unique", field: field, name: field, message: message }] }

share fn foreign_key_constraint(cs: Changeset, field: String, message: String = "does not exist") -> Changeset =
    { ...cs, constraints: cs.constraints + [{ kind: "foreign_key", field: field, name: field, message: message }] }

share fn check_constraint(cs: Changeset, field: String, name: String, message: String = "is invalid") -> Changeset =
    { ...cs, constraints: cs.constraints + [{ kind: "check", field: field, name: name, message: message }] }

// The column in a name PostgreSQL gives a constraint, "users_email_key", when
// the table has that column.
fn column_in_constraint(target: String, schema) = {
    let prefix = `${schema.table}_`
    for ending in ["_key", "_fkey", "_check"] {
        if str.starts_with(target, prefix) && str.ends_with(target, ending) => {
            let middle = str.substring(target, str.length(prefix), str.length(target) - str.length(ending))
            if contains(schema.column_names, middle) => return middle
        }
    }
    ()
}

fn constraint_matches(spec: ConstraintSpec, kind: String, target: String, schema) -> Bool = {
    let table_name = schema.table
    if spec.kind != kind => return false
    // SQLite names the columns: "users.email" or "users.org_id, users.slug".
    if kind == "unique" && str.contains(target, ".") =>
        return contains(map(str.split(target, ","), str.trim), `${table_name}.${spec.field}`)
    let qualified = `${table_name}.${spec.field}`
    if target == spec.name => return true
    let column = column_in_constraint(target, schema)
    if column != () => return spec.field == column
    let lower_target = str.to_lower(target)
    str.contains(lower_target, str.to_lower(qualified))
        || str.contains(lower_target, str.to_lower(spec.name))
        || str.contains(lower_target, str.to_lower(spec.field))
        || (kind == "foreign_key" && lower_target == "foreign_key")
}

share fn apply_db_error(cs: Changeset, error: OrmError) -> OrmError = {
    let (kind, target) = match error {
        UniqueViolation(t, _) => ("unique", t),
        ForeignKeyViolation(t, _) => ("foreign_key", t),
        CheckViolation(t, _) => ("check", t),
        _ => return error,
    }
    for spec in cs.constraints {
        if constraint_matches(spec, kind, target, cs.schema) => {
            let updated = add_error(cs, spec.field, spec.message)
            return ValidationFailed(updated.errors)
        }
    }
    error
}
