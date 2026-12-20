#!/bin/sh
# Drive the tracked hooks through real commits and pushes in throwaway repositories.
# Usage: sh tests/githooks.sh [revision]   (default: the checked-out .githooks)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
zig_bin=${ZIG_BIN:-zig}
command -v "$zig_bin" >/dev/null 2>&1 || { echo "githooks: zig not found (set ZIG_BIN)" >&2; exit 1; }
zig_bin=$(command -v "$zig_bin")
tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-githooks.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

mkdir "$tmp/hooks" "$tmp/home"
if [ $# -gt 0 ]; then
  git -C "$root" archive "$1" .githooks | tar -x -C "$tmp/hooks"
else
  for hook in pre-commit pre-push; do
    mode=$(git -C "$root" ls-files -s ".githooks/$hook" | cut -d' ' -f1)
    [ "$mode" = 100755 ] || { echo "githooks: .githooks/$hook is tracked as ${mode:-missing}, not 100755" >&2; exit 1; }
    [ -x "$root/.githooks/$hook" ] || { echo "githooks: .githooks/$hook is not executable" >&2; exit 1; }
  done
  cp -Rp "$root/.githooks" "$tmp/hooks/"
fi
hooks="$tmp/hooks/.githooks"

# Keep the caller's configuration, templates and hooks out of the fixtures.
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null ZIG_BIN="$zig_bin"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH

failures=0
case_no=0
expect() { # expect pass|fail "name" command...
  want=$1 name=$2
  shift 2
  case_no=$((case_no + 1))
  if "$@" >"$tmp/out" 2>&1; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then
    echo "ok $case_no - $name"
  else
    echo "not ok $case_no - $name (wanted $want, got $got)"
    sed 's/^/#   /' "$tmp/out"
    failures=$((failures + 1))
  fi
}
says() { # the previous case printed this text
  if grep -qF -- "$1" "$tmp/out"; then echo "ok - output names $1"; else
    echo "not ok - output does not name $1"
    failures=$((failures + 1))
  fi
}

good='const x = 1;'
bad='const  x=1;'
fixture() {
  repo="$tmp/$1"
  rm -rf "$repo" "$repo.git"
  git init -q --template= "$repo"
  git init -q --bare --template= "$repo.git"
  cd "$repo"
  git config user.name fixture
  git config user.email fixture@example.invalid
  git config commit.gpgSign false
  git config core.hooksPath "$hooks"
  git remote add origin "$repo.git"
  printf '.{\n    .name = .fixture,\n    .version = "0.0.0",\n    .minimum_zig_version = "%s",\n    .paths = .{""},\n}\n' \
    "$("$zig_bin" version)" >build.zig.zon
  mkdir "dir with space"
  printf '%s\n' "$good" >"dir with space/a.zig"
  git add -A
  git commit -q --no-verify -m base
}
commit() { git commit -q -m "$1"; }
push() { git push -q origin "$@"; }

# pre-commit
fixture commit
printf '%s\n' "$good" >"dir with space/b file.zig"
printf '.{ .a = 1 }\n' >"dir with space/c.zon"
git add -A
expect pass "clean staged Zig and ZON with spaces" commit clean

printf '%s\n' "$bad" >"dir with space/a.zig"
git add -A
expect fail "malformed staged Zig" commit bad
says "dir with space/a.zig"
git reset -q --hard

printf '.{.a=1}\n' >"dir with space/c.zon"
git add -A
expect fail "malformed staged ZON" commit bad
git reset -q --hard

printf '%s\n' "$bad" >"dir with space/a.zig"
git add -A
printf '%s\n' "$good" >"dir with space/a.zig"
expect fail "staged blob is checked, not the formatted working file" commit partial
git reset -q --hard

printf '%s\npub const y = 2;\n' "$good" >"dir with space/a.zig"
git add -A
printf '%s\n' "$bad" >"dir with space/a.zig"
expect pass "formatted staged blob passes despite a malformed working file" commit partial
git reset -q --hard

printf '%s\n' "$bad" >"dir with space/0 early.zig"
printf '%s\n' "$bad" >"dir with space/z late.zig"
git add -A
expect fail "every malformed file is reported" commit both
says "0 early.zig"
says "z late.zig"
git reset -q --hard
git clean -qfd

printf '%s\n' "$bad" >legacy.zig
git add legacy.zig
git commit -q --no-verify -m legacy
git rm -q legacy.zig
expect pass "deleting a malformed file" commit delete

printf '%s\n' "$bad" >"dir with space/a.zig"
git add -A
expect fail "missing zig blocks staged Zig" env ZIG_BIN="$tmp/no-zig" git commit -q -m nozig
git reset -q --hard

mkdir -p examples/app/zig-pkg
printf 'x\n' >examples/app/zig-pkg/dep.zig
git add -A
expect fail "nested package cache" commit cache
git reset -q --hard
git clean -qfdx

printf '%s\n// %s\n' "$good" "hack around it" >"dir with space/a.zig"
git add -A
expect fail "workaround comment" commit comment
git reset -q --hard

printf '%s \n' "$good" >"dir with space/a.zig"
git add -A
expect fail "trailing whitespace" commit space
git reset -q --hard

# pre-push
fixture push
expect pass "clean revision" push HEAD:refs/heads/main

git checkout -q -b topic
printf '.{.a=1}\n' >"dir with space/c.zon"
git add -A
git commit -q --no-verify -m zon
expect fail "malformed ZON in a new branch" push HEAD:refs/heads/topic
says "dir with space/c.zon"

printf '.{ .a = 1 }\n' >"dir with space/c.zon"
printf '%s\n' "$bad" >"dir with space/a.zig"
git add -A
git commit -q --no-verify -m zig
expect fail "malformed Zig with spaces in the pushed revision" push HEAD:refs/heads/main

printf '%s\n' "$good" >"dir with space/a.zig"
git add -A
git commit -q --no-verify -m fixed
expect pass "pushed revision fixes an earlier commit" push HEAD:refs/heads/topic

printf '%s\n' "$bad" >"dir with space/a.zig"
expect fail "working tree differs from the pushed revision" push HEAD:refs/heads/dirty
git checkout -q -- .
expect fail "pushed revision is not the checkout" push main:refs/heads/elsewhere

mkdir -p tests/zig-out
printf 'x\n' >tests/zig-out/out.zig
git add -A
git commit -q --no-verify -m artifact
expect fail "tracked build output" push HEAD:refs/heads/topic
git reset -q --hard HEAD~1
expect pass "ref deletion" push :refs/heads/topic

[ "$failures" -eq 0 ] || { echo "githooks: $failures failing checks" >&2; exit 1; }
echo "githooks: all checks passed"
