use index {
    schema, col_int, col_text, col_bool,
    has_many, has_one, belongs_to, many_to_many,
    sqlite_repo, recording_repo, query_count, clear_recorded,
    from, where, order_by, preload, preload_with,
    eq, asc, desc, all,
}

@schema
let USERS = {
    table: "users",
    model: "User",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({ not_null: true }),
    },
    relations: {
        profile: has_one("profiles", { fk: "user_id" }),
        posts: has_many("posts", { fk: "author_id" }),
    },
}

@schema
let PROFILES = {
    table: "profiles",
    model: "Profile",
    columns: {
        id: col_int({ pk: true, auto: true }),
        user_id: col_int({ not_null: true, unique: true }),
        bio: col_text({ not_null: true }),
    },
}

@schema
let POSTS = {
    table: "posts",
    model: "Post",
    columns: {
        id: col_int({ pk: true, auto: true }),
        author_id: col_int({ not_null: true }),
        title: col_text({ not_null: true }),
        published: col_bool({ not_null: true, default: false }),
    },
    relations: {
        author: belongs_to("users", { fk: "author_id" }),
        comments: has_many("comments", { fk: "post_id" }),
        tags: many_to_many("tags", { through: "post_tags", fk: "post_id", other_fk: "tag_id" }),
    },
}

@schema
let COMMENTS = {
    table: "comments",
    model: "Comment",
    columns: {
        id: col_int({ pk: true, auto: true }),
        post_id: col_int({ not_null: true }),
        body: col_text({ not_null: true }),
    },
}

@schema
let TAGS = {
    table: "tags",
    model: "Tag",
    columns: {
        id: col_int({ pk: true, auto: true }),
        name: col_text({ not_null: true, unique: true }),
    },
}

fn seed_blog() = {
    let conn = unwrap(db.open(":memory:"))
    unwrap(db.execute(conn, "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"))
    unwrap(db.execute(conn, "CREATE TABLE profiles (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL UNIQUE, bio TEXT NOT NULL)"))
    unwrap(db.execute(conn, "CREATE TABLE posts (id INTEGER PRIMARY KEY, author_id INTEGER NOT NULL, title TEXT NOT NULL, published INTEGER NOT NULL)"))
    unwrap(db.execute(conn, "CREATE TABLE comments (id INTEGER PRIMARY KEY, post_id INTEGER NOT NULL, body TEXT NOT NULL)"))
    unwrap(db.execute(conn, "CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE)"))
    unwrap(db.execute(conn, "CREATE TABLE post_tags (post_id INTEGER NOT NULL, tag_id INTEGER NOT NULL)"))

    unwrap(db.execute(conn, "INSERT INTO users VALUES (1, 'Ada'), (2, 'Bob'), (3, 'Cleo')"))
    unwrap(db.execute(conn, "INSERT INTO profiles VALUES (10, 1, 'Pioneer')"))
    unwrap(db.execute(conn, "INSERT INTO posts VALUES (100, 1, 'Notes', 1), (101, 1, 'Draft', 0), (102, 2, 'Hello', 1)"))
    unwrap(db.execute(conn, "INSERT INTO comments VALUES (1000, 100, 'Great!'), (1001, 100, 'Agreed'), (1002, 102, 'Nice')"))
    unwrap(db.execute(conn, "INSERT INTO tags VALUES (1, 'math'), (2, 'olang')"))
    unwrap(db.execute(conn, "INSERT INTO post_tags VALUES (100, 1), (100, 2), (102, 2)"))

    recording_repo(sqlite_repo(conn, { schemas: [USERS, PROFILES, POSTS, COMMENTS, TAGS] }))
}

test "nested has_many, has_one, and filtered preload run in exact batched query counts" {
    let repo = seed_blog()
    clear_recorded(repo)
    let users = unwrap(all(
        repo,
        from(USERS)
            |> order_by([asc(USERS.c.id)])
            |> preload("profile")
            |> preload_with("posts", (q) => q |> where(eq(POSTS.c.published, true)) |> order_by([asc(POSTS.c.id)]))
            |> preload("posts.comments")
    ))
    // 1 users + 1 profiles + 1 posts + 1 comments = 4 queries total
    assert_eq(query_count(repo), 4)
    assert_eq(len(users), 3)

    let ada = users[0]
    assert_eq(ada.profile.bio, "Pioneer")
    assert_eq(len(ada.posts), 1)
    assert_eq(ada.posts[0].title, "Notes")
    assert_eq(len(ada.posts[0].comments), 2)

    let bob = users[1]
    assert_eq(bob.profile, ())
    assert_eq(len(bob.posts), 1)
    assert_eq(len(bob.posts[0].comments), 1)

    let cleo = users[2]
    assert_eq(cleo.profile, ())
    assert_eq(cleo.posts, [])
}

test "belongs_to and many_to_many preload in 1 query each" {
    let repo = seed_blog()
    clear_recorded(repo)
    let posts = unwrap(all(
        repo,
        from(POSTS)
            |> order_by([desc(POSTS.c.id)])
            |> preload("author")
            |> preload_with("tags", (q) => q |> order_by([asc(TAGS.c.name)]))
    ))
    // 1 posts + 1 authors + 1 tags (through post_tags join) = 3 queries
    assert_eq(query_count(repo), 3)
    assert_eq(len(posts), 3)

    let hello = posts[0]
    assert_eq(hello.author.name, "Bob")
    assert_eq(map(hello.tags, (t) => t.name), ["olang"])

    let notes = posts[2]
    assert_eq(notes.author.name, "Ada")
    assert_eq(map(notes.tags, (t) => t.name), ["math", "olang"])
}

test "empty parent set skips child preload queries" {
    let repo = seed_blog()
    clear_recorded(repo)
    let empty_users = unwrap(all(
        repo,
        from(USERS)
            |> where(eq(USERS.c.name, "Nobody"))
            |> preload("posts.comments")
    ))
    assert_eq(empty_users, [])
    assert_eq(query_count(repo), 1)
}
