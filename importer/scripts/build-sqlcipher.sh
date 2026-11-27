#!/bin/bash
# Builds the pinned SQLCipher release from source into build/sqlcipher as a
# static library (arm64 and x86_64) using Apple's CommonCrypto, so nothing is
# installed system-wide and no OpenSSL is needed.
#   SQLCIPHER_TARBALL=/path/to/sqlcipher-4.20.0.tar.gz  use a local copy
set -euo pipefail

VERSION=4.20.0
SHA256=38705f51b61ac0636a5fd064f9a77fafabc7227b2aa2513f1b14c8bb1102affc
URL="https://github.com/sqlcipher/sqlcipher/archive/refs/tags/v$VERSION.tar.gz"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/sqlcipher"
STAMP="$OUT/lib/.built-$VERSION-$SHA256"
[ ! -f "$STAMP" ] || exit 0

TARBALL="${SQLCIPHER_TARBALL:-$OUT/download/sqlcipher-$VERSION.tar.gz}"
if [ ! -f "$TARBALL" ]; then
  mkdir -p "$(dirname "$TARBALL")"
  /usr/bin/curl --fail --location --silent --show-error --output "$TARBALL.part" "$URL"
  mv "$TARBALL.part" "$TARBALL"
fi
have="$(shasum -a 256 "$TARBALL" | awk '{print $1}')"
if [ "$have" != "$SHA256" ]; then
  echo "error: $TARBALL has SHA-256 $have, expected $SHA256" >&2
  exit 1
fi

WORK="$OUT/work"
rm -rf "${WORK:?}" "${OUT:?}/lib" "${OUT:?}/include"
mkdir -p "$WORK/src" "$WORK/build" "$OUT/lib" "$OUT/include"
tar -xzf "$TARBALL" -C "$WORK/src" --strip-components 1

DEFINES=(-DSQLITE_HAS_CODEC -DSQLCIPHER_CRYPTO_CC -DSQLITE_TEMP_STORE=2 -DSQLITE_THREADSAFE=1
  -DSQLITE_EXTRA_INIT=sqlcipher_extra_init -DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown
  -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DEFAULT_FOREIGN_KEYS=0)

# Only the amalgamation is generated with the source tree's own tools (its
# bundled jimsh), so no Tcl installation is needed.
(
  cd "$WORK/build"
  env PATH=/usr/bin:/bin:/usr/sbin:/sbin "$WORK/src/configure" --with-tempstore=yes --disable-tcl \
    CFLAGS="${DEFINES[*]}" >configure.log 2>&1
  env PATH=/usr/bin:/bin:/usr/sbin:/sbin make sqlite3.c >make.log 2>&1
)

xcrun clang -c -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 -fvisibility=hidden \
  -w "${DEFINES[@]}" -o "$WORK/sqlcipher.o" "$WORK/build/sqlite3.c"
xcrun libtool -static -o "$OUT/lib/libsqlcipher.a" "$WORK/sqlcipher.o"
cp "$WORK/build/sqlite3.h" "$OUT/include/sqlite3.h"
cp "$WORK/src/LICENSE.md" "$OUT/LICENSE.md"
rm -rf "$WORK"
touch "$STAMP"
echo "SQLCipher $VERSION built in $OUT"
