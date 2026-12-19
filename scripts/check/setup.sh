#!/bin/sh
# 比べる相手の SQLite を tmp/check/sqlite に取得してビルドする
set -eu

version=3550000
year=2026

here="$(cd "$(dirname "$0")" && pwd)"
directory="$here/../../tmp/check/sqlite"
mkdir -p "$directory"
cd "$directory"

for name in "sqlite-amalgamation-$version" "sqlite-src-$version"; do
    [ -d "$name" ] && continue
    curl -fsSLO "https://sqlite.org/$year/$name.zip"
    unzip -q "$name.zip"
done

amalgamation="sqlite-amalgamation-$version"
options="-O2 -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION"
cc $options -o sqlite3 "$amalgamation/shell.c" "$amalgamation/sqlite3.c" -lm
cc $options -I "$amalgamation" -o record "$here/record.c" "$amalgamation/sqlite3.c" -lm
ln -sfn "sqlite-src-$version/test" test
./sqlite3 --version
