#!/bin/sh
# build: リリースに載せるファイルを dist/ に作る
# major|minor|patch: build が通ったら、build.zig.zon の .version を 1 つ上げて commit する
set -eu

# x86_64-windows は src/os.zig が POSIX の API だけで書かれているので、まだビルドできない
targets="x86_64-linux aarch64-macos"

usage() {
    echo "usage: scripts/release.sh build|major|minor|patch" >&2
    exit 2
}

[ $# -eq 1 ] || usage

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
file=build.zig.zon
current=$(sed -n 's/^ *\.version = "\([0-9]*\.[0-9]*\.[0-9]*\)",$/\1/p' "$file")
[ -n "$current" ] || { echo "no .version in $file" >&2; exit 1; }

# 速度優先でビルドする。small は約 0.6 倍のサイズだが、scripts/perf.py の時間が約 1.7 倍になる
build() {
    command -v bun > /dev/null || { echo "sqbyte-web needs bun: https://bun.sh" >&2; exit 1; }
    stage=zig-out/release
    mkdir -p dist "$stage"
    # macOS の tar が ._ のファイルを入れないようにする
    export COPYFILE_DISABLE=1
    for target in $targets; do
        name="sqbyte-$current-$target"
        zig build install web -Dtarget="$target" -Doptimize=fast -Dstrip=true --prefix "$stage/$name"
        cp LICENSE "$stage/$name/"
        tar -czf "dist/$name.tar.gz" -C "$stage" "$name"
    done
    name="sqbyte-$current-wasm"
    zig build wasm --prefix "$stage/$name"
    cp LICENSE "$stage/$name/"
    tar -czf "dist/$name.tar.gz" -C "$stage" "$name"
    (cd dist && shasum -a 256 "sqbyte-$current"-*.tar.gz > "sqbyte-$current-SHA256SUMS")
    ls -l dist
}

if [ "$1" = build ]; then
    build
    exit
fi

case "$1" in
    major | minor | patch) ;;
    *) usage ;;
esac

# ほかの変更を版上げの commit に混ぜない
git diff --cached --quiet || { echo "staged changes exist" >&2; exit 1; }
git diff --quiet -- "$file" || { echo "$file has changes" >&2; exit 1; }

build

major=${current%%.*}
rest=${current#*.}
minor=${rest%%.*}
patch=${rest#*.}

case "$1" in
    major) next="$((major + 1)).0.0" ;;
    minor) next="$major.$((minor + 1)).0" ;;
    patch) next="$major.$minor.$((patch + 1))" ;;
esac

updated=$(sed "s/^\( *\.version = \)\"$current\",\$/\1\"$next\",/" "$file")
printf '%s\n' "$updated" > "$file"
git commit --quiet -m "Bump the version to $next" -- "$file"
echo "$current -> $next"
