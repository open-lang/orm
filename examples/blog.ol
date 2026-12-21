use index {
    schema, col_int, col_text, col_bool, col_timestamp,
    has_many, belongs_to,
    sqlite_memory, recording_repo, query_count, clear_recorded,
    from, where, order_by, preload_with,
    eq, asc, desc, all,
    new_changeset, change, cast, validate_required, validate_format, unique_constraint,
    insert, update, delete, transaction,
    paginate_cursor, all_frame, check_drift,
}

@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        email: col_text({ not_null: true, unique: true }),
        name: col_text({ not_null: true }),
        version: col_int({ not_null: true, default: 1, lock: true }),
        created_at: col_timestamp({ auto_create: true }),
        deleted_at: col_timestamp({ soft_delete: true }),
    },
    relations: {
        posts: has_many("posts", { fk: "author_id" }),
    },
}

@schema
let POSTS = {
    table: "posts",
    model: "Post",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ not_null: true, references: { table: "users", column: "id", on_delete: "CASCADE" } }),
        title: col_text({ not_null: true }),
        views: col_int({ not_null: true, default: 0 }),
        published: col_bool({ not_null: true, default: false }),
    },
    relations: {
        author: belongs_to("users", { fk: "author_id" }),
    },
}

fn user_changeset(params) =
    new_changeset(USERS, params)
        |> cast(["email", "name"])
        |> validate_required(["email", "name"])
        |> validate_format("email", "@", "must contain @")
        |> unique_constraint("email", "already taken")

fn post_changeset(params) =
    new_changeset(POSTS, params)
        |> cast(["author_id", "title", "views", "published"])
        |> validate_required(["author_id", "title"])

let repo = recording_repo(unwrap(sqlite_memory({ schemas: [USERS, POSTS] })))
assert_eq(unwrap(check_drift(repo, [USERS, POSTS])), [])

let seeded = unwrap(transaction(repo, (tx) => {
    let ada = insert(tx, user_changeset(#{ "email": "ada@acme.com", "name": "Ada" }))?
    let bob = insert(tx, user_changeset(#{ "email": "bob@acme.com", "name": "Bob" }))?
    let _ = insert(tx, post_changeset(#{ "author_id": ada.id, "title": "Analytical Engine", "views": 120, "published": true }))?
    let _ = insert(tx, post_changeset(#{ "author_id": ada.id, "title": "Draft Notes", "views": 5, "published": false }))?
    let _ = insert(tx, post_changeset(#{ "author_id": bob.id, "title": "Hello olang", "views": 80, "published": true }))?
    let renamed = update(tx, change(ada, USERS, #{ "name": "Ada Lovelace" }))?
    Ok(renamed)
}))
println(`Updated ${seeded.name} (version ${seeded.version})`)

clear_recorded(repo)
let authors = unwrap(all(
    repo,
    from(USERS)
        |> order_by([asc(USERS.c.id)])
        |> preload_with("posts", (q) => q |> where(eq(POSTS.c.published, true)) |> order_by([desc(POSTS.c.views)]))
))
println(`Loaded ${len(authors)} authors in ${query_count(repo)} queries`)
for author in authors {
    println(`- ${author.name}: ${len(author.posts)} published post(s)`)
}

let page = unwrap(paginate_cursor(repo, from(POSTS) |> order_by([desc(POSTS.c.views), desc(POSTS.c.id)]), { size: 2 }))
println(`Top page: ${map(page.items, (p) => p.title) |> join(", ")} (has_more=${page.has_more})`)

let frame = unwrap(all_frame(repo, from(POSTS) |> where(eq(POSTS.c.published, true))))
println(`Published views total: ${frame["views"].sum()}`)

let _ = unwrap(delete(repo, USERS, seeded.id))
println(`Remaining active users: ${len(unwrap(all(repo, from(USERS))))}`)
