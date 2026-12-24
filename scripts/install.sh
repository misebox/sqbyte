#!/bin/sh
# CLI (sqbyte) と sqbyte-web を速度優先でビルドし、$PREFIX/bin に置く
set -eu

usage() {
    echo "usage: [PREFIX=dir] scripts/install.sh [cli|web]..." >&2
    exit 2
}

[ $# -gt 0 ] || set -- cli web
for target in "$@"; do
    case "$target" in
        cli | web) ;;
        *) usage ;;
    esac
done

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
prefix="${PREFIX:-$HOME/.local}"

# ビルドの途中で止まらないように、bun がないことを先に知らせる
case " $* " in
    *" web "*) command -v bun > /dev/null || { echo "web needs bun: https://bun.sh" >&2; exit 1; } ;;
esac

mkdir -p "$prefix/bin"
for target in "$@"; do
    case "$target" in
        cli) zig build -Doptimize=fast && name=sqbyte ;;
        web) zig build web -Doptimize=fast && name=sqbyte-web ;;
    esac
    install -m 755 "zig-out/bin/$name" "$prefix/bin/$name"
    echo "installed $prefix/bin/$name"
done

case ":$PATH:" in
    *":$prefix/bin:"*) ;;
    *) echo "note: $prefix/bin is not in PATH" >&2 ;;
esac
