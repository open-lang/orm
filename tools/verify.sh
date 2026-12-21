#!/bin/sh
set -e
cd "$(dirname "$0")/.."
OLANG="${OLANG:-olang}"
"$OLANG" check .
"$OLANG" test
"$OLANG" examples/blog.ol
