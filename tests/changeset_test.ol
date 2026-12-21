use index {
    schema, col_int, col_text, col_bool,
    new_changeset, change, cast, put_change, delete_change, get_change, get_field,
    is_valid, changeset_errors,
    validate_required, validate_length, validate_number, validate_format,
    validate_inclusion, validate_exclusion, validate_custom,
    unique_constraint, foreign_key_constraint, check_constraint, apply_db_error,
    UniqueViolation, ForeignKeyViolation, CheckViolation, ValidationFailed, SqlError,
}

@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        role: col_text({ not_null: true, default: "member" }),
        age: col_int({}),
        active: col_bool({ not_null: true, default: true }),
    },
}

test "cast filters allowed fields and validates all rules" {
    let cs = new_changeset(USERS, #{
        "email": "bad-email",
        "name": "A",
        "role": "superadmin",
        "age": 12,
        "ignored": "nope",
    })
        |> cast(["email", "name", "role", "age"])
        |> validate_required(["email", "name"])
        |> validate_format("email", "^[^@]+@[^@]+\\.[^@]+$", "must be an email")
        |> validate_length("name", { min: 2, max: 50 })
        |> validate_inclusion("role", ["member", "admin"])
        |> validate_exclusion("name", ["root"])
        |> validate_number("age", { gte: 18, lte: 120 })
        |> validate_custom("email", (v) => !str.ends_with(v ?? "", ".invalid"), "invalid domain")

    assert_eq(is_valid(cs), false)
    assert_eq(get_change(cs, "ignored"), ())
    let errs = changeset_errors(cs)
    assert_eq(errs.email, ["must be an email"])
    assert_eq(errs.name, ["must be at least 2"])
    assert_eq(errs.role, ["is not allowed"])
    assert_eq(errs.age, ["must be at least 18"])
}

test "change diffs against existing struct and supports put/delete change" {
    let user = User { id: 1, email: "ada@acme.com", name: "Ada", role: "member", age: 30, active: true }
    let cs = change(user, USERS, #{ "email": "ada@acme.com", "name": "Ada L." })
        |> put_change("role", "admin")
        |> delete_change("active")

    assert_eq(get_change(cs, "email"), ())
    assert_eq(get_change(cs, "name"), "Ada L.")
    assert_eq(get_change(cs, "role"), "admin")
    assert_eq(get_field(cs, "email"), "ada@acme.com")
    assert_eq(is_valid(cs), true)
}

test "apply_db_error maps declared constraints to ValidationFailed" {
    let cs = new_changeset(USERS, #{ "email": "ada@acme.com", "name": "Ada" })
        |> cast(["email", "name"])
        |> unique_constraint("email", "already taken")
        |> foreign_key_constraint("role", "unknown role")
        |> check_constraint("age", "users_age_check", "invalid age")

    match apply_db_error(cs, UniqueViolation("users.email", "raw")) {
        ValidationFailed(errs) => assert_eq(errs.email, ["already taken"]),
        _ => assert_true(false),
    }
    match apply_db_error(cs, ForeignKeyViolation("foreign_key", "raw")) {
        ValidationFailed(errs) => assert_eq(errs.role, ["unknown role"]),
        _ => assert_true(false),
    }
    match apply_db_error(cs, CheckViolation("users_age_check", "raw")) {
        ValidationFailed(errs) => assert_eq(errs.age, ["invalid age"]),
        _ => assert_true(false),
    }
    match apply_db_error(cs, SqlError("sqlite", "boom")) {
        SqlError(_, msg) => assert_eq(msg, "boom"),
        _ => assert_true(false),
    }
}
