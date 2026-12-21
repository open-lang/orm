//! Compile-time @schema and @model decorators.
//! Helpers stay as meta fn inside this module because expansion does not
//! walk an imported module's own imports.

meta fn strip_share(src) = {
    let trimmed = str.trim_start(src)
    if str.starts_with(trimmed, "share ") => (true, str.trim_start(str.substring(trimmed, 6, str.length(trimmed))))
    else => (false, trimmed)
}

meta fn singular_pascal(table_name) = {
    let parts = str.split(table_name, "_")
    let pascal = parts
        |> filter((p) => str.length(p) > 0)
        |> map((p) => str.to_upper(str.substring(p, 0, 1)) + str.substring(p, 1, str.length(p)))
        |> join("")
    if str.ends_with(pascal, "ies") && str.length(pascal) > 3 =>
        str.substring(pascal, 0, str.length(pascal) - 3) + "y"
    else if str.ends_with(pascal, "s") && !str.ends_with(pascal, "ss") && str.length(pascal) > 1 =>
        str.substring(pascal, 0, str.length(pascal) - 1)
    else => pascal
}

meta fn snake_lower(name) = {
    let chars = str.chars(name)
    let mut out = ""
    let mut prev_lower = false
    for ch in chars {
        let up = str.to_upper(ch)
        let lo = str.to_lower(ch)
        let is_upper = up == ch && lo != ch
        if is_upper && prev_lower => { out = out + "_" }
        out = out + lo
        prev_lower = lo == ch && up != ch
    }
    out
}

meta fn find_field(fields, key) = {
    let hits = filter(fields, (f) => f.name == key)
    if len(hits) == 0 => () else => hits[0].value
}

meta fn col_fn_to_kind(target) = {
    if target == "col_int" => "int"
    else if target == "col_float" => "float"
    else if target == "col_text" => "text"
    else if target == "col_bool" => "bool"
    else if target == "col_bytes" => "bytes"
    else if target == "col_json" => "json"
    else if target == "col_timestamp" => "timestamp"
    else if target == "col_date" => "date"
    else if target == "col_uuid" => "uuid"
    else => ()
}

meta fn kind_to_olang_type(kind) = {
    if kind == "int" => "Int"
    else if kind == "float" => "Float"
    else if kind == "bool" => "Bool"
    else if kind == "bytes" => "Bytes"
    else if kind == "json" => "Any"
    else => "String"
}

meta fn opt_bool(opts_fields, key) = {
    let node = find_field(opts_fields, key)
    if node == () => false
    else if node.kind == "bool" => node.value
    else => raise(`@schema: option '${key}' must be true or false`)
}

meta fn lit_or_unit(val) =
    if val == () => "()" else => meta.lit(val)

meta fn decode_expr_for(col_name, kind, is_nullable, model_name) = {
    let raw_var = `raw_${col_name}`
    let label = `${model_name}.${col_name}`
    let null_branch = if is_nullable => `()` else => `return Err("${label}: expected ${kind}, got ()")`
    let check_expr =
        if kind == "int" =>
            `if typeof(${raw_var}) == "Int" => ${raw_var} else => return Err("${label}: expected Int, got " + typeof(${raw_var}))`
        else if kind == "float" =>
            `if typeof(${raw_var}) == "Float" => ${raw_var} else if typeof(${raw_var}) == "Int" => to_float(${raw_var}) else => return Err("${label}: expected Float, got " + typeof(${raw_var}))`
        else if kind == "bool" =>
            `if typeof(${raw_var}) == "Bool" => ${raw_var} else if typeof(${raw_var}) == "Int" => ${raw_var} != 0 else => return Err("${label}: expected Bool, got " + typeof(${raw_var}))`
        else if kind == "bytes" =>
            `if typeof(${raw_var}) == "Bytes" => ${raw_var} else => return Err("${label}: expected Bytes, got " + typeof(${raw_var}))`
        else if kind == "json" =>
            `if typeof(${raw_var}) == "String" => match json.parse(${raw_var}) { Ok(parsed) => parsed, Err(e) => return Err("${label}: invalid JSON: " + e) } else => ${raw_var}`
        else =>
            `if typeof(${raw_var}) == "String" => ${raw_var} else => return Err("${label}: expected String, got " + typeof(${raw_var}))`
    `let ${raw_var} = map_get(row, "${col_name}")
    let val_${col_name} = if ${raw_var} == () => ${null_branch} else => ${check_expr}`
}

meta fn decode_expr_for_type(field_name, type_text, model_name) = {
    let trimmed = str.trim(type_text)
    let nullable = str.contains(trimmed, "| ()") || str.contains(trimmed, "() |")
    let base = str.trim(str.replace(str.replace(trimmed, "| ()", ""), "() |", ""))
    let kind =
        if base == "Int" => "int"
        else if base == "Float" => "float"
        else if base == "Bool" => "bool"
        else if base == "Bytes" => "bytes"
        else if base == "String" => "text"
        else => "json"
    if base == "Any" => `let val_${field_name} = map_get(row, "${field_name}")`
    else => decode_expr_for(field_name, kind, nullable, model_name)
}

meta fn schema(decl) = {
    let (is_shared, body_src) = strip_share(decl)
    let parsed = meta.parse(body_src)
    let node = match parsed {
        Ok(nodes) => if len(nodes) > 0 => nodes[0] else => raise("@schema: expected a let declaration"),
        Err(err) => raise("@schema: " + err),
    }
    if node.kind != "let" => raise("@schema: must decorate a `let` declaration")
    if node.value == () || node.value.kind != "object" => raise("@schema: value must be a record literal `{ table: ..., columns: { ... } }`")
    let top_fields = node.value.fields
    let table_node = find_field(top_fields, "table")
    if table_node == () || table_node.kind != "str" => raise("@schema: missing string field `table`")
    let table_name = table_node.value

    let model_node = find_field(top_fields, "model")
    let model_name = if model_node != () && model_node.kind == "str" => model_node.value else => singular_pascal(table_name)
    let fn_suffix = snake_lower(model_name)

    let cols_node = find_field(top_fields, "columns")
    if cols_node == () || cols_node.kind != "object" => raise("@schema: missing record field `columns`")
    if len(cols_node.fields) == 0 => raise("@schema: `columns` cannot be empty")

    let mut pk_name = ()
    let mut lock_name = ()
    let mut sd_name = ()
    let mut created_name = ()
    let mut updated_name = ()
    let mut col_names = []
    let mut struct_fields = []
    let mut decode_lines = []
    let mut ctor_fields = []
    let mut encode_lines = []
    let mut ref_fields = []

    for f in cols_node.fields {
        let cname = f.name
        let call = f.value
        if call.kind != "call" => raise(`@schema: column '${cname}' must call a col_* helper`)
        let kind = col_fn_to_kind(call.target)
        if kind == () => raise(`@schema: column '${cname}' uses unknown helper '${call.target}'`)
        if len(call.args) > 0 && call.args[0].kind != "object" => raise(`@schema: the options of column '${cname}' must be written as a record literal`)
        let opts_fields = if len(call.args) > 0 && call.args[0].kind == "object" => call.args[0].fields else => []
        let is_pk = opt_bool(opts_fields, "pk")
        let is_not_null = opt_bool(opts_fields, "not_null")
        let is_lock = opt_bool(opts_fields, "lock")
        let is_sd = opt_bool(opts_fields, "soft_delete")
        let is_auto_create = opt_bool(opts_fields, "auto_create")
        let is_auto_update = opt_bool(opts_fields, "auto_update")
        let is_nullable = !is_pk && !is_not_null && !is_auto_create && !is_auto_update

        if is_pk && pk_name == () => { pk_name = cname }
        if is_lock => {
            if lock_name != () => raise(`@schema: table '${table_name}' declares more than one lock column`)
            lock_name = cname
        }
        if is_sd => {
            if sd_name != () => raise(`@schema: table '${table_name}' declares more than one soft_delete column`)
            sd_name = cname
        }
        if is_auto_create => { created_name = cname }
        if is_auto_update => { updated_name = cname }

        let base_type = kind_to_olang_type(kind)
        let field_type = if is_nullable && base_type != "Any" => `${base_type} | ()` else => base_type
        col_names = col_names + [meta.lit(cname)]
        struct_fields = struct_fields + [`${cname}: ${field_type}`]
        decode_lines = decode_lines + [decode_expr_for(cname, kind, is_nullable, model_name)]
        ctor_fields = ctor_fields + [`${cname}: val_${cname}`]
        encode_lines = encode_lines + [`"${cname}": record.${cname}`]
        ref_fields = ref_fields + [`${cname}: { kind: "col", table: ${meta.lit(table_name)}, name: ${meta.lit(cname)}, col_type: ${meta.lit(kind)}, alias: () }`]
    }

    let raw_spec_src = str.substring(body_src, node.value.start, node.value.end)
    let prefix = if is_shared => "share " else => ""
    let var_name = node.name
    let col_names_src = "[" + join(col_names, ", ") + "]"
    let struct_src = join(struct_fields, ", ")
    let decode_body = join(decode_lines, "\n    ")
    let ctor_src = join(ctor_fields, ", ")
    let encode_src = join(encode_lines, ", ")
    let refs_src = join(ref_fields, ", ")
    let has_indexes = find_field(top_fields, "indexes") != ()
    let has_relations = find_field(top_fields, "relations") != ()
    let indexes_extra = if has_indexes => "" else => ", indexes: []"
    let relations_extra = if has_relations => "" else => ", relations: {}"

    `${prefix}type ${model_name} = struct { ${struct_src} }
${prefix}fn decode_${fn_suffix}(row: Map) -> Result<${model_name}, String> = {
    ${decode_body}
    Ok(${model_name} { ${ctor_src} })
}
${prefix}fn encode_${fn_suffix}(record: ${model_name}) -> Map = #{ ${encode_src} }
${prefix}let ${var_name} = { ...${raw_spec_src}${indexes_extra}${relations_extra}, model: ${meta.lit(model_name)}, alias: (), pk: ${lit_or_unit(pk_name)}, lock_column: ${lit_or_unit(lock_name)}, soft_delete_column: ${lit_or_unit(sd_name)}, created_at_column: ${lit_or_unit(created_name)}, updated_at_column: ${lit_or_unit(updated_name)}, column_names: ${col_names_src}, c: { ${refs_src} }, decode: decode_${fn_suffix}, encode: encode_${fn_suffix} }`
}

meta fn model(decl) = {
    // meta.parse omits struct fields when `share` precedes `type`.
    let (is_shared, body_src) = strip_share(decl)
    let parsed = meta.parse(body_src)
    let node = match parsed {
        Ok(nodes) => if len(nodes) > 0 => nodes[0] else => raise("@model: expected a type declaration"),
        Err(err) => raise("@model: " + err),
    }
    if node.kind != "type" || node.definition != "struct" =>
        raise("@model: must decorate a `type Name = struct { ... }` declaration")
    let model_name = node.name
    let fn_suffix = snake_lower(model_name)
    let prefix = if is_shared => "share " else => ""
    let decode_lines = node.fields
        |> map((f) => decode_expr_for_type(f.name, f.type, model_name))
        |> join("\n    ")
    let ctor_src = node.fields
        |> map((f) => `${f.name}: val_${f.name}`)
        |> join(", ")
    let encode_src = node.fields
        |> map((f) => `"${f.name}": record.${f.name}`)
        |> join(", ")
    `${decl}
${prefix}fn decode_${fn_suffix}(row: Map) -> Result<${model_name}, String> = {
    ${decode_lines}
    Ok(${model_name} { ${ctor_src} })
}
${prefix}fn encode_${fn_suffix}(record: ${model_name}) -> Map = #{ ${encode_src} }`
}
