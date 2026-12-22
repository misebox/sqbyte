#!/bin/sh
# build.zig.zon の .version を 1 つ上げて commit する
set -eu

usage() {
    echo "usage: scripts/bump-version.sh major|minor|patch" >&2
    exit 2
}

[ $# -eq 1 ] || usage

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
file=build.zig.zon
current=$(sed -n 's/^ *\.version = "\([0-9]*\.[0-9]*\.[0-9]*\)",$/\1/p' "$file")
[ -n "$current" ] || { echo "no .version in $file" >&2; exit 1; }

# ほかの変更を版上げの commit に混ぜない
git diff --cached --quiet || { echo "staged changes exist" >&2; exit 1; }
git diff --quiet -- "$file" || { echo "$file has changes" >&2; exit 1; }

major=${current%%.*}
rest=${current#*.}
minor=${rest%%.*}
patch=${rest#*.}

case "$1" in
    major) next="$((major + 1)).0.0" ;;
    minor) next="$major.$((minor + 1)).0" ;;
    patch) next="$major.$minor.$((patch + 1))" ;;
    *) usage ;;
esac

updated=$(sed "s/^\( *\.version = \)\"$current\",\$/\1\"$next\",/" "$file")
printf '%s\n' "$updated" > "$file"
git commit --quiet -m "Bump the version to $next" -- "$file"
echo "$current -> $next"
