use index {
    schema, model,
    col_int, col_float, col_text, col_bool, col_json, col_timestamp, col_bytes,
    has_many,
}

@schema
share let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        bio: col_text({}),
        score: col_float({ default: 0.0 }),
        active: col_bool({ not_null: true, default: true }),
        prefs: col_json({ default: {} }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        created_at: col_timestamp({ auto_create: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
    relations: {
        posts: has_many("posts", { fk: "author_id" }),
    },
}

@model
type UserSummary = struct {
    id: Int,
    email: String,
    bio: String | (),
    active: Bool,
}

@model
share type TagDto = struct {
    id: Int,
    label: String,
}

test "@schema emits metadata, column refs, and defaults" {
    assert_eq(USERS.table, "users")
    assert_eq(USERS.model, "User")
    assert_eq(USERS.pk, "id")
    assert_eq(USERS.lock_column, "version")
    assert_eq(USERS.soft_delete_column, "deleted_at")
    assert_eq(USERS.created_at_column, "created_at")
    assert_eq(USERS.c.email.table, "users")
    assert_eq(USERS.c.email.name, "email")
    assert_eq(USERS.c.email.col_type, "text")
    assert_eq(len(USERS.column_names), 10)
}

test "@schema decoder handles SQLite ints-as-bools, JSON text, and nullables" {
    let row = #{
        "id": 7,
        "email": "ada@acme.com",
        "name": "Ada",
        "bio": (),
        "score": 42,
        "active": 1,
        "prefs": "{\"theme\":\"dark\"}",
        "version": 3,
        "created_at": "2026-12-21T00:00:00Z",
        "deleted_at": (),
    }
    let decoded = unwrap(USERS.decode(row))
    assert_eq(typeof(decoded), "User")
    assert_eq(decoded.id, 7)
    assert_eq(decoded.active, true)
    assert_eq(decoded.score, 42.0)
    assert_eq(decoded.bio, ())
    assert_eq(decoded.prefs.theme, "dark")

    let encoded = USERS.encode(decoded)
    assert_eq(encoded.email, "ada@acme.com")
    assert_eq(encoded.active, true)
    assert_eq(encoded.version, 3)
}

test "@schema decoder rejects missing required fields and bad JSON" {
    let bad_row = #{
        "id": 1,
        "email": (),
        "name": "Ada",
        "bio": (),
        "score": 1.0,
        "active": true,
        "prefs": "{}",
        "version": 1,
        "created_at": "2026-12-21T00:00:00Z",
        "deleted_at": (),
    }
    assert_true(is_err(USERS.decode(bad_row)))

    let bad_json = map_set(bad_row, "email", "a@b.com") |> map_set("prefs", "{nope")
    assert_true(is_err(USERS.decode(bad_json)))
}

test "@model generates decoder and encoder for plain and shared structs" {
    let s = unwrap(decode_user_summary(#{ "id": 3, "email": "b@c.com", "bio": (), "active": 0 }))
    assert_eq(typeof(s), "UserSummary")
    assert_eq(s.active, false)
    assert_eq(encode_user_summary(s).email, "b@c.com")

    let t = unwrap(decode_tag_dto(#{ "id": 9, "label": "olang" }))
    assert_eq(typeof(t), "TagDto")
    assert_eq(encode_tag_dto(t).label, "olang")
}

test "@schema supports binary columns and defaults model name from table" {
    @schema
    let BLOB_ITEMS = {
        table: "blob_items",
        columns: {
            id: col_int({ pk: true }),
            payload: col_bytes({ not_null: true }),
        },
    }
    assert_eq(BLOB_ITEMS.model, "BlobItem")
    let raw = bytes.from_list([1, 2, 3])
    let item = unwrap(BLOB_ITEMS.decode(#{ "id": 1, "payload": raw }))
    assert_eq(item.payload, raw)
}
