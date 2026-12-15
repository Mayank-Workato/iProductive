#!/bin/bash
# Builds pysqlite3 against SQLite3 Multiple Ciphers, giving Python an SQLite
# that can encrypt the whole database (PRAGMA key). No OpenSSL needed: the
# ciphers are built into the amalgamation.
#
# Usage: scripts/build-pysqlite3mc.sh <pysqlite3 source dir> <sqlite3mc amalgamation dir> <python root> <output dir>
#   python root: a CPython 3.14 install (bin/, include/) whose headers we compile against.
# Output: <output dir>/pysqlite3/{__init__.py,dbapi2.py,_sqlite3.cpython-314-darwin.so}
set -euo pipefail
SRC="$1"; MC="$2"; PYROOT="$3"; OUT="$4"
PYINC=$(ls -d "$PYROOT"/include/python3.* | head -1)
[ -f "$MC/sqlite3mc_amalgamation.c" ] || { echo "no amalgamation in $MC" >&2; exit 1; }
[ -d "$SRC/src" ] || { echo "no pysqlite3 sources in $SRC" >&2; exit 1; }
SUFFIX=$("$PYROOT/bin/python3" -c "import sysconfig;print(sysconfig.get_config_var('EXT_SUFFIX'))")
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

DEFS=(-DMODULE_NAME='"pysqlite3.dbapi2"'
  -DSQLITE_ALLOW_COVERING_INDEX_SCAN=1 -DSQLITE_ENABLE_FTS5=1 -DSQLITE_ENABLE_FTS4=1
  -DSQLITE_ENABLE_JSON1=1 -DSQLITE_ENABLE_MATH_FUNCTIONS=1 -DSQLITE_ENABLE_RTREE=1
  -DSQLITE_ENABLE_STAT4=1 -DSQLITE_USE_URI=1 -DSQLITE_TEMP_STORE=3
  -DSQLITE_MAX_VARIABLE_NUMBER=250000 -DSQLITE_DEFAULT_FOREIGN_KEYS=1
  -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION=1)

OBJS=()
for c in "$SRC"/src/*.c; do
  o="$WORK/$(basename "${c%.c}").o"
  clang -c -O2 -fPIC -arch arm64 -mmacosx-version-min=11.0 -I"$MC" -I"$PYINC" "${DEFS[@]}" "$c" -o "$o"
  OBJS+=("$o")
done
clang -c -O2 -fPIC -arch arm64 -mmacosx-version-min=11.0 -I"$MC" "${DEFS[@]}" \
  "$MC/sqlite3mc_amalgamation.c" -o "$WORK/sqlite3mc.o"
OBJS+=("$WORK/sqlite3mc.o")

mkdir -p "$OUT/pysqlite3"
clang -bundle -undefined dynamic_lookup -arch arm64 -mmacosx-version-min=11.0 "${OBJS[@]}" \
  -o "$OUT/pysqlite3/_sqlite3$SUFFIX"
cp "$SRC/pysqlite3/__init__.py" "$SRC/pysqlite3/dbapi2.py" "$OUT/pysqlite3/"
cp "$SRC/LICENSE" "$OUT/pysqlite3/LICENSE.pysqlite3"
[ -f "$MC/README.md" ] && cp "$MC/README.md" "$OUT/pysqlite3/README.sqlite3mc.md"
echo "built $OUT/pysqlite3/_sqlite3$SUFFIX"
