//! Column specifications, relation descriptors, and table schema records.

share type Dialect = "sqlite" | "postgres"

share type ColumnKind = "int" | "float" | "text" | "bool" | "bytes" | "json" | "timestamp" | "date" | "uuid"

share type ReferenceSpec = {
    table: String,
    column: String,
    on_delete: String | (),
}

share type ColumnSpec = {
    kind: ColumnKind,
    pk: Bool,
    auto: Bool,
    not_null: Bool,
    unique: Bool,
    has_default: Bool,
    default: Any,
    references: ReferenceSpec | (),
    check: String | (),
    lock: Bool,
    auto_create: Bool,
    auto_update: Bool,
    soft_delete: Bool,
}

share type ColumnRef = {
    kind: "col",
    table: String,
    name: String,
    col_type: ColumnKind,
    alias: String | (),
}

share type IndexSpec = {
    name: String,
    cols: [String],
    unique: Bool,
    where: String | (),
}

share type RelationSpec = {
    kind: "has_many" | "belongs_to" | "has_one" | "many_to_many",
    target: String,
    fk: String | (),
    owner_key: String | (),
    target_key: String | (),
    through: String | (),
    other_fk: String | (),
}

share fn make_column_spec(kind: ColumnKind, opts = {}) -> ColumnSpec = {
    let has_def = map_has_key(opts, "default")
    let ref_val = opts.references ?? ()
    let normalized_ref = if ref_val == () => () else => {
        table: ref_val.table,
        column: ref_val.column ?? "id",
        on_delete: ref_val.on_delete ?? (),
    }
    {
        kind,
        pk: opts.pk ?? false,
        auto: opts.auto ?? false,
        not_null: opts.not_null ?? (opts.pk ?? false),
        unique: opts.unique ?? false,
        has_default: has_def,
        default: if has_def => opts.default else => (),
        references: normalized_ref,
        check: opts.check ?? (),
        lock: opts.lock ?? false,
        auto_create: opts.auto_create ?? false,
        auto_update: opts.auto_update ?? false,
        soft_delete: opts.soft_delete ?? false,
    }
}

share fn col_int(opts = {}) -> ColumnSpec = make_column_spec("int", opts)
share fn col_float(opts = {}) -> ColumnSpec = make_column_spec("float", opts)
share fn col_text(opts = {}) -> ColumnSpec = make_column_spec("text", opts)
share fn col_bool(opts = {}) -> ColumnSpec = make_column_spec("bool", opts)
share fn col_bytes(opts = {}) -> ColumnSpec = make_column_spec("bytes", opts)
share fn col_json(opts = {}) -> ColumnSpec = make_column_spec("json", opts)
share fn col_timestamp(opts = {}) -> ColumnSpec = make_column_spec("timestamp", opts)
share fn col_date(opts = {}) -> ColumnSpec = make_column_spec("date", opts)
share fn col_uuid(opts = {}) -> ColumnSpec = make_column_spec("uuid", opts)

share fn has_many(target: String, opts = {}) -> RelationSpec = {
    kind: "has_many",
    target,
    fk: opts.fk ?? (),
    owner_key: opts.owner_key ?? (),
    target_key: opts.target_key ?? (),
    through: (),
    other_fk: (),
}

share fn belongs_to(target: String, opts = {}) -> RelationSpec = {
    kind: "belongs_to",
    target,
    fk: opts.fk ?? (),
    owner_key: opts.owner_key ?? (),
    target_key: opts.target_key ?? (),
    through: (),
    other_fk: (),
}

share fn has_one(target: String, opts = {}) -> RelationSpec = {
    kind: "has_one",
    target,
    fk: opts.fk ?? (),
    owner_key: opts.owner_key ?? (),
    target_key: opts.target_key ?? (),
    through: (),
    other_fk: (),
}

share fn many_to_many(target: String, opts = {}) -> RelationSpec = {
    kind: "many_to_many",
    target,
    fk: opts.fk ?? (),
    owner_key: opts.owner_key ?? (),
    target_key: opts.target_key ?? (),
    through: opts.through ?? (),
    other_fk: opts.other_fk ?? (),
}

share fn col_ref(table_name: String, column_name: String, col_kind: ColumnKind) -> ColumnRef = {
    kind: "col",
    table: table_name,
    name: column_name,
    col_type: col_kind,
    alias: (),
}

share fn is_col_nullable(spec: ColumnSpec) -> Bool =
    !spec.pk && !spec.not_null && !spec.has_default

share fn define_table(spec) = {
    let table_name: String = spec.table
    let col_map = spec.columns
    let names = map_keys(col_map)
    let mut pk_name = ()
    let mut lock_name = ()
    let mut sd_name = ()
    let mut created_name = ()
    let mut updated_name = ()
    let mut refs = #{}
    for name in names {
        let cs = map_get(col_map, name)
        if cs.pk && pk_name == () => { pk_name = name }
        if cs.lock => { lock_name = name }
        if cs.soft_delete => { sd_name = name }
        if cs.auto_create => { created_name = name }
        if cs.auto_update => { updated_name = name }
        refs = map_set(refs, name, col_ref(table_name, name, cs.kind))
    }
    let decoder = (row: Map) -> Result<Map, String> => decode_dynamic_row(table_name, col_map, names, row)
    let encoder = (rec) -> Map => encode_dynamic_row(names, rec)
    {
        table: table_name,
        model: spec.model ?? table_name,
        alias: spec.alias ?? (),
        columns: col_map,
        indexes: spec.indexes ?? [],
        relations: spec.relations ?? {},
        column_names: names,
        pk: pk_name,
        lock_column: lock_name,
        soft_delete_column: sd_name,
        created_at_column: created_name,
        updated_at_column: updated_name,
        c: refs,
        decode: decoder,
        encode: encoder,
    }
}

share fn table_alias(schema, alias_name: String) = {
    let names = schema.column_names
    let col_map = schema.columns
    let mut refs = #{}
    for name in names {
        let cs = map_get(col_map, name)
        refs = map_set(refs, name, {
            kind: "col",
            table: schema.table,
            name,
            col_type: cs.kind,
            alias: alias_name,
        })
    }
    { ...schema, alias: alias_name, c: refs }
}

share fn column_spec_of(schema, column_name: String) =
    map_get(schema.columns, column_name)

share fn schema_qualifier(schema) -> String =
    schema.alias ?? schema.table

fn decode_dynamic_row(table_name: String, col_map, names: [String], row: Map) -> Result<Map, String> = {
    let mut out = #{}
    for name in names {
        let cs = map_get(col_map, name)
        let raw = map_get(row, name)
        let decoded = decode_column_value(cs.kind, !is_col_nullable(cs), table_name, name, raw)?
        out = map_set(out, name, decoded)
    }
    Ok(out)
}

fn encode_dynamic_row(names: [String], rec) -> Map = {
    let mut out = #{}
    for name in names {
        if map_has_key(rec, name) => {
            out = map_set(out, name, map_get(rec, name))
        }
    }
    out
}

share fn decode_column_value(kind: ColumnKind, required: Bool, table_name: String, col_name: String, raw) -> Result<Any, String> = {
    if raw == () => {
        if required => return Err(`${table_name}.${col_name}: expected ${kind}, got ()`)
        return Ok(())
    }
    let ty = typeof(raw)
    match kind {
        "int" => if ty == "Int" => Ok(raw) else => Err(`${table_name}.${col_name}: expected Int, got ${ty}`),
        "float" => if ty == "Float" => Ok(raw) else if ty == "Int" => Ok(to_float(raw)) else => Err(`${table_name}.${col_name}: expected Float, got ${ty}`),
        "bool" => if ty == "Bool" => Ok(raw) else if ty == "Int" => Ok(raw != 0) else => Err(`${table_name}.${col_name}: expected Bool, got ${ty}`),
        "bytes" => if ty == "Bytes" => Ok(raw) else => Err(`${table_name}.${col_name}: expected Bytes, got ${ty}`),
        "json" => if ty == "String" => match json.parse(raw) {
            Ok(parsed) => Ok(parsed),
            Err(err) => Err(`${table_name}.${col_name}: invalid JSON: ${err}`),
        } else => Ok(raw),
        "text" | "timestamp" | "date" | "uuid" =>
            if ty == "String" => Ok(raw) else => Err(`${table_name}.${col_name}: expected String, got ${ty}`),
    }
}
