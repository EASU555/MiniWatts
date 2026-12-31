#!/bin/bash
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/reserve-build.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
git init -q --bare "$tmp/remote.git"
git init -q "$tmp/a"
cd "$tmp/a"
git remote add origin "$tmp/remote.git"
git commit -qm "source" --allow-empty
first=$(git rev-parse HEAD)
if bash "$script" origin 2>/dev/null; then echo "Missing counter was reused"; exit 1; fi
echo 120 > last-build
git -c core.autocrlf=false add last-build
git commit -qm seed
git push -q origin HEAD:refs/heads/build-counter
git clone -q --branch build-counter "$tmp/remote.git" "$tmp/b"
test "$(bash "$script" origin)" = 121
git checkout -q --detach "$first"
test "$(bash "$script" origin)" = 122
test "$(bash "$script" origin)" = 123
bash "$script" origin > "$tmp/one" 2>"$tmp/one.err" &
a=$!
(cd "$tmp/b"; bash "$script" origin) > "$tmp/two" 2>"$tmp/two.err" &
b=$!
wait "$a" || { cat "$tmp/one.err"; exit 1; }
wait "$b" || { cat "$tmp/two.err"; exit 1; }
test "$(sort -n "$tmp/one" "$tmp/two" | paste -sd, -)" = "124,125"
test "$(git rev-parse HEAD)" = "$first"
test "$(bash "$script")" = 121
test "$(bash "$script")" = 122
echo "PASS: missing counter rejected, rollback B122, rebuild B123, concurrent B124/B125 and local increments"
