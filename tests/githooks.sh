#!/bin/sh
# Drive the hooks through real commits and pushes in throwaway repositories.
# Usage: sh tests/githooks.sh [revision]   (default: the .githooks next to this script)
# `zig build` is replaced by a recorder, so the fixtures never run a real build.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
real_zig=${ZIG_BIN:-zig}
command -v "$real_zig" >/dev/null 2>&1 || { echo "githooks: zig not found (set ZIG_BIN)" >&2; exit 1; }
real_zig=$(command -v "$real_zig")
tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-githooks.XXXXXXXX")
# mktemp keeps a trailing-slash TMPDIR verbatim while $PWD is normalized; compare canonical paths.
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

mkdir "$tmp/hooks" "$tmp/home" "$tmp/bin" "$tmp/hook-tmp"
if [ $# -gt 0 ]; then
  git -C "$root" archive "$1" .githooks | tar -x -C "$tmp/hooks"
else
  # Source archives carry the executable bits; a checkout also carries the tracked modes.
  top=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)
  for hook in pre-commit pre-push; do
    [ -x "$root/.githooks/$hook" ] || { echo "githooks: .githooks/$hook is not executable" >&2; exit 1; }
    if [ -n "$top" ] && [ "$(cd "$top" && pwd -P)" = "$root" ]; then
      mode=$(git -C "$root" ls-files -s ".githooks/$hook" | cut -d' ' -f1)
      [ "$mode" = 100755 ] || { echo "githooks: .githooks/$hook is tracked as ${mode:-missing}, not 100755" >&2; exit 1; }
    fi
  done
  cp -Rp "$root/.githooks" "$tmp/hooks/"
fi
hooks="$tmp/hooks/.githooks"

log="$tmp/builds"
cat >"$tmp/bin/zig" <<EOF
#!/bin/sh
case "\${1:-}" in
  version) echo 9.9.9 ;;
  build)
    if [ -e .git ]; then repo=repo; else repo=none; fi
    printf '%s|%s|GIT_DIR=%s|%s\n' "\$PWD" "\$*" "\${GIT_DIR:-}" "\$repo" >>"$log"
    [ ! -e fail-build ] ;;
  *) exec "$real_zig" "\$@" ;;
esac
EOF
chmod +x "$tmp/bin/zig"

# Keep the caller's configuration, templates and hooks out of the fixtures.
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null ZIG_BIN="$tmp/bin/zig" TMPDIR="$tmp/hook-tmp"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH

failures=0
case_no=0
check() { # check "description" command...
  desc=$1
  shift
  if "$@"; then echo "ok - $desc"; else
    echo "not ok - $desc"
    failures=$((failures + 1))
  fi
}
expect() { # expect pass|fail "name" command...
  want=$1 name=$2
  shift 2
  case_no=$((case_no + 1))
  : >"$log"
  if "$@" >"$tmp/out" 2>&1; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then
    echo "ok $case_no - $name"
  else
    echo "not ok $case_no - $name (wanted $want, got $got)"
    sed 's/^/#   /' "$tmp/out"
    failures=$((failures + 1))
  fi
  check "hook left no temporary files" [ -z "$(ls -A "$TMPDIR")" ]
}
says() { check "output names $1" grep -qF -- "$1" "$tmp/out"; }
builds() { check "$1 audit runs" [ "$(grep -c '|build audit ' "$log")" -eq "$1" ]; }
built_in_place() { check "built in the checkout" grep -qxF "$repo|build audit -j2 --summary all|GIT_DIR=|repo" "$log"; }
private_builds() {
  n=0
  while IFS= read -r line; do
    case "$line" in
      "$TMPDIR"/burin-pre-push.*/checkout"|build audit -j2 --summary all|GIT_DIR=|none") n=$((n + 1)) ;;
    esac
  done <"$log"
  echo "$n"
}
built_privately() { check "built $1 private checkouts" [ "$(private_builds)" -eq "$1" ]; }
state() { # everything a push must leave alone
  git rev-parse HEAD
  git symbolic-ref -q HEAD || true
  git for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags
  git ls-files -s --debug
  find . -path ./.git -prune -o -type f -exec cksum {} + | sort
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
  printf '.{\n    .name = .fixture,\n    .version = "0.0.0",\n    .minimum_zig_version = "0.17.1",\n    .paths = .{""},\n}\n' >build.zig.zon
  printf 'const std = @import("std");\n\npub fn build(b: *std.Build) void {\n    _ = b;\n}\n' >build.zig
  mkdir "dir with space"
  printf '%s\n' "$good" >"dir with space/a.zig"
  git add -A
  git commit -q --no-verify -m base
  git branch -M main
}
commit() { git commit -q -m "$1"; }
push() { git push -q origin "$@"; }
side_branch() { # side_branch name file content: commit on a branch without touching HEAD
  git checkout -q -b "$1"
  mkdir -p "$(dirname "$2")"
  printf '%s\n' "$3" >"$2"
  git add -A
  git commit -q --no-verify -m "$1"
  git checkout -q main
}

# pre-commit
fixture commit
printf '%s\n' "$good" >"dir with space/b file.zig"
printf '.{ .a = 1 }\n' >"dir with space/c.zon"
git add -A
expect pass "clean staged Zig and ZON with spaces" commit clean
builds 0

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

for artifact in zig-pkg/dep.zig examples/consumer_smoke/zig-out/bad.txt \
  "examples/nested pkg/zig-pkg/dep/x.zig" tests/app/.zig-cache/o/x; do
  mkdir -p "$(dirname "$artifact")"
  printf 'x\n' >"$artifact"
  git add -A
  expect fail "cache or package artifact $artifact" commit cache
  says "$artifact"
  git reset -q --hard
  git clean -qfdx
done

mkdir -p docs/my-zig-out "examples/zig-out notes"
printf 'x\n' >docs/my-zig-out/a.txt
printf 'x\n' >"examples/zig-out notes/b.txt"
printf 'x\n' >docs/zig-pkg.md
git add -A
expect pass "names that only resemble caches" commit lookalike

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
expect pass "clean current revision" push main
builds 1
built_in_place

side_branch other "dir with space/other.zig" "$good"
expect pass "push --all with a ref whose tip is not HEAD" git push -q --all origin
builds 1
built_privately 1
git branch -q again other
git commit -q --no-verify --allow-empty -m next
git branch -q again2 main
expect pass "several refs and commits in one push" push again again2 main
builds 2
built_in_place
built_privately 1

printf '%s\n' "$bad" >"dir with space/a.zig"
printf '%s\npub const z = 3;\n' "$good" >"dir with space/other.zig"
git add "dir with space/other.zig"
printf 'scratch\n' >untracked.txt
before=$(state)
expect pass "dirty, partially staged working tree" push main:refs/heads/dirty
builds 1
built_privately 1
check "worktree, index and refs unchanged" [ "$(state)" = "$before" ]
git reset -q --hard
git clean -qfd

expect pass "valid tip that is not HEAD" push other:refs/heads/elsewhere
built_privately 1

side_branch broken "dir with space/broken.zig" "$bad"
expect fail "malformed snapshot among several refs" push main:refs/heads/fresh broken
says "dir with space/broken.zig"
builds 0

side_branch zon "dir with space/c.zon" ".{.a=1}"
expect fail "malformed ZON in a new branch" push zon
says "dir with space/c.zon"

side_branch artifact zig-out/out.txt "x"
expect fail "tracked build output" push artifact
side_branch nested examples/consumer_smoke/zig-out/bad.txt "x"
expect fail "tracked nested package output" push nested
says "examples/consumer_smoke/zig-out/bad.txt"
side_branch nested-pkg "examples/nested pkg/zig-pkg/dep/x.txt" "x"
expect fail "tracked nested package cache" push nested-pkg
says "examples/nested pkg/zig-pkg/dep/x.txt"
side_branch lookalike docs/my-zig-out/a.txt "x"
expect pass "pushed names that only resemble caches" push lookalike
built_privately 1

side_branch failing fail-build "x"
expect fail "failing build of a private checkout" push failing
built_privately 1

expect pass "ref deletion" push :refs/heads/elsewhere
builds 0

[ "$failures" -eq 0 ] || { echo "githooks: $failures failing checks" >&2; exit 1; }
echo "githooks: all checks passed"
