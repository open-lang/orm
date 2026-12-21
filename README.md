# orm

A package other projects use: index.ol is its face, lib/ its code.

```bash
olang examples/hello.ol      # run it
olang test             # run the tests
olang check .          # check the whole project
```

## Layout

```text
orm/
  olang.toml
  index.ol
  lib/greet.ol
  tests/greet_test.ol
  examples/hello.ol
  tools/verify.sh
  README.md
```

`index.ol` is the package's face: what `use` finds, re-exports and docs only. The code is under `lib/`, one module a file; once several modules belong together they move into `lib/<feature>/` with an `index.ol` of their own. Suites in `tests/` import the package by its name, as a caller would.

## Using it

```bash
otc add ../orm        # by folder, or shelve it once:
otc shelf add ../orm
otc add orm           # then by name, from any project
```
