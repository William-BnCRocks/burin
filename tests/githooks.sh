#!/bin/sh
# Drive the hooks through real commits and pushes in throwaway repositories.
# Usage: sh tests/githooks.sh [revision]   (default: the .githooks next to this script)
# Run with ZIG_BIN=./toolchain/zig to exercise relative lookup across fixture changes.
# `zig build` is replaced by a recorder, so the fixtures never run a real build.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
real_zig=${ZIG_BIN:-zig}
command -v "$real_zig" >/dev/null 2>&1 || { echo "githooks: zig not found (set ZIG_BIN)" >&2; exit 1; }
real_zig=$(command -v "$real_zig")
case "$real_zig" in
  /*) ;;
  *) real_zig="$PWD/$real_zig" ;;
esac
tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-githooks.XXXXXXXX")
# mktemp keeps a trailing-slash TMPDIR verbatim while $PWD is normalized; compare canonical paths.
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

mkdir "$tmp/hooks" "$tmp/home" "$tmp/bin" "$tmp/hook-tmp" "$tmp/copies"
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
    [ -d "\$TMPDIR" ] || { echo "missing build TMPDIR" >&2; exit 1; }
    if [ -e .git ]; then repo=repo; else repo=none; fi
    copy=-
    if [ "\${2:-}" = audit ]; then
      copy="$tmp/copies/\$(ls "$tmp/copies" | wc -l | tr -d ' ')"
      cp -RPp . "\$copy"
    fi
    printf '%s|%s|GIT_DIR=%s|%s|%s\n' "\$PWD" "\$*" "\${GIT_DIR:-}" "\$repo" "\$copy" >>"$log"
    if [ "\$2" = wasm ] && [ -e fail-wasm ]; then exit 1; fi
    [ ! -e fail-build ] ;;
  *) exec "$real_zig" "\$@" ;;
esac
EOF
chmod +x "$tmp/bin/zig"

# Keep the caller's configuration, templates and hooks out of the fixtures.
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null ZIG_BIN="$tmp/bin/zig" TMPDIR="$tmp/hook-tmp"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH
# A parent git -c invocation can override the hook path of every fixture.
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG GIT_COMMON_DIR GIT_PREFIX GIT_TEMPLATE_DIR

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
build_order() {
  check "build order: $*" [ "$(awk -F'|' '{ split($2, a, " "); printf "%s%s", sep, a[2]; sep=" " }' "$log")" = "$*" ]
}
private_builds() {
  # These minimal snapshots have no parity script.
  if command -v node >/dev/null 2>&1; then web=-Dweb-parity=false; else web=-Dweb-tests=false; fi
  n=0
  while IFS= read -r line; do
    case "$line" in
      "$TMPDIR"/burin-pre-push.*/checkout"|build audit -j2 --summary all --cache-dir $repo/.git/burin-pre-push-cache $web|GIT_DIR=|none|"*)
        n=$((n + 1)) ;;
    esac
  done <"$log"
  echo "$n"
}
built_privately() { check "built $1 private checkouts" [ "$(private_builds)" -eq "$1" ]; }
tab=$(printf '\t')
same_tree() ( # commit dir: raw committed bytes, modes and symlinks, nothing else
  git ls-tree -r -z --full-tree "$1" | tr '\n\000' '\001\n' >"$tmp/want"
  n=0
  while IFS= read -r entry; do
    meta=${entry%%"$tab"*} path=${entry#*"$tab"}
    mode=${meta%% *} oid=${meta##* } f="$2/$path"
    n=$((n + 1))
    case $mode in
      160000)
        [ -d "$f" ] && [ ! -L "$f" ] && [ -z "$(ls -A "$f")" ] || exit 1
        n=$((n - 1)) # find below counts only files and symlinks
        continue
        ;;
      120000)
        [ -L "$f" ] || exit 1
        # BSD and GNU readlink differ when a target already ends in a newline.
        [ "$(readlink -n "$f" && printf .)" = "$(git cat-file blob "$oid" && printf .)" ] || exit 1
        ;;
      100755) [ -f "$f" ] && [ ! -L "$f" ] && [ -x "$f" ] || exit 1 ;;
      100644) [ -f "$f" ] && [ ! -L "$f" ] && [ ! -x "$f" ] || exit 1 ;;
      *) exit 1 ;;
    esac
    [ -L "$f" ] || [ "$(git hash-object --no-filters -- "$f")" = "$oid" ] || exit 1
  done <"$tmp/want"
  [ "$(find "$2" \( -type f -o -type l \) | wc -l)" -eq "$n" ]
)
built_commit() { # some audited tree is exactly this commit
  found=1
  while IFS='|' read -r _ args _ _ copy; do
    case "$args" in "build audit "*) same_tree "$1" "$copy" && found=0 ;; esac
  done <"$log"
  check "audited exactly the committed files of $1" [ "$found" -eq 0 ]
}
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
trusted_push() {
  reviewed=$(git rev-parse "$1^{commit}")
  shift
  git -c hooks.trustedCommit="$reviewed" push -q origin "$@"
}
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
  "examples/nested pkg/zig-pkg/dep/x.zig" tests/app/.zig-cache/o/x \
  src/__pycache__/probe.c __pycache__/x.pyc; do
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

for secret in config/.env config/.env.local "nested dir/deep/.env.production" .env.local; do
  mkdir -p "$(dirname "$secret")"
  printf 'TOKEN=x\n' >"$secret"
  git add -A
  expect fail "env file $secret" commit secret
  says "blocked path: $secret"
  git reset -q --hard
  git clean -qfd
done
mkdir -p config docs
printf 'x\n' >config/.envrc
printf 'x\n' >config/env.example
printf 'x\n' >config/my.env
printf 'x\n' >docs/.environment
git add -A
expect pass "names that only resemble env files" commit envlike

printf '%s\n// %s\n' "$good" "hack around it" >"dir with space/a.zig"
git add -A
expect fail "workaround comment" commit comment
git reset -q --hard

printf '%s \n' "$good" >"dir with space/a.zig"
git add -A
expect fail "trailing whitespace" commit space
git reset -q --hard

# pre-commit --tracked, as CI runs the installed hook over every tracked file
fixture tracked
tracked() { git hook run pre-commit -- --tracked; }
expect pass "every tracked file of a clean repository" tracked
expect pass "staged-only run with an empty index diff" git hook run pre-commit
git config core.quotePath true
git config status.showUntrackedFiles no
for artifact in "examples/a b/zig-out/x.bin" "examples/ü pkg/zig-pkg/dep/x.zig" ".config dir/.zig-cache/o/x" zig-out/y \
  src/__pycache__/probe.c; do
  mkdir -p "$(dirname "$artifact")"
  printf 'x\n' >"$artifact"
  git add -A
  git commit -q --no-verify -m artifact
  expect fail "tracked artifact $artifact" tracked
  says "blocked path: $artifact"
  git reset -q --hard HEAD~1
done
mkdir -p ".hidden dir"
printf '%s\n' "$bad" >".hidden dir/bad.zig"
printf '.{.a=1}\n' >".hidden dir/bad.zon"
git add -A
git commit -q --no-verify -m hidden
expect fail "tracked malformed Zig and ZON in a hidden directory" tracked
says ".hidden dir/bad.zig"
says ".hidden dir/bad.zon"
git reset -q --hard HEAD~1
mkdir -p docs/zig-outs x.zig-cache
printf 'x\n' >docs/zig-out
printf 'x\n' >docs/zig-outs/a
printf 'x\n' >x.zig-cache/b
printf 'x\n' >docs/zig-pkg.md
git add -A
git commit -q --no-verify -m lookalike
mkdir -p "ignored/zig-out" .zig-cache
printf '%s\n' "$bad" >ignored/zig-out/x.zig
printf '%s\n' "$bad" >.zig-cache/y.zig
printf '%s\n' "$bad" >"ignored/scratch.zig"
mkdir -p .git/info
printf 'ignored/\n.zig-cache/\n' >.git/info/exclude
expect pass "exact cache names only, ignored files untouched" tracked
mkdir -p "config dir"
printf 'TOKEN=x\n' >"config dir/.env.local"
git add -A
git commit -q --no-verify -m env
expect fail "tracked nested env file" tracked
says "blocked path: config dir/.env.local"
git reset -q --hard HEAD~1

fixture staged
bad_oid=$(printf '%s\n' "$bad" | git hash-object -w --stdin)
good_oid=$(git rev-parse HEAD:build.zig)
git update-index --add --cacheinfo 100644 "$bad_oid" staged.zig
git replace "$bad_oid" "$good_oid"
expect fail "a replacement cannot hide a malformed staged blob" git hook run pre-commit
says "not zig fmt clean: staged.zig"
git replace -d "$bad_oid" >/dev/null
git update-index --cacheinfo 100644 "$good_oid" staged.zig
git replace "$good_oid" "$bad_oid"
expect pass "a clean staged blob passes despite a malformed replacement" git hook run pre-commit
git replace -d "$good_oid" >/dev/null

# Keep the colon in the index only, on platforms that accept it.
if git update-index --add --cacheinfo 100644 "$bad_oid" '0:build.zig' 2>/dev/null; then
  expect fail "stage-like filename checks its own blob" git hook run pre-commit
  says "not zig fmt clean: 0:build.zig"
  git update-index --cacheinfo 100644 "$good_oid" '0:build.zig'
  expect pass "clean stage-like filename" git hook run pre-commit
fi

fixture gitlink
git update-index --add --cacheinfo 160000 "$(git rev-parse HEAD)" "module name.zig"
expect pass "staged gitlink needs no formatter" env ZIG_BIN="$tmp/no-zig" git hook run pre-commit
expect pass "tracked gitlink skips formatting" tracked
git commit -q --no-verify -m gitlink
expect pass "gitlink materializes as an empty directory" push main
built_commit main

fixture links
mkdir -p "only links/nested"
ln -s ../../build.zig "only links/nested/a${tab}link"
ln -s missing "only links/dangling"
ln -s "dir with space/a.zig" "linked file.zig"
ln -s missing "dangling.zig"
ln -s build.zig.zon linked.zon
git add -A
rm linked.zon
printf '.{.a=1}\n' >linked.zon
expect pass "staged Zig and ZON symlinks despite a regular working file" git hook run pre-commit
git commit -q --no-verify -m links
git repack -adq
expect pass "tracked symlink targets skip formatting" tracked
expect pass "pushed symlinks survive in the snapshot" push main
built_commit main
git reset -q --hard
printf '%s\n' "$bad" >"executable file.zig"
git add --chmod=+x "executable file.zig"
rm "executable file.zig"
ln -s build.zig "executable file.zig"
expect fail "staged executable Zig despite a working symlink" commit executable
says "executable file.zig"

# Exercise duplicate leaf types directly in the fixture, without checking
# out or transferring the conflicting tree. Both names are simple leaves.
check_conflict() {
  printf 'HEAD %s refs/heads/main %s\n' "$1" "$(git rev-parse HEAD)" |
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=hooks.trustedCommit GIT_CONFIG_VALUE_0="$1" "$hooks/pre-push"
}
link_oid=$(printf missing | git hash-object -w --stdin)
for other in "160000 commit $(git rev-parse HEAD)" "120000 blob $link_oid"; do
  tree=$(printf '%s\toccupied\n120000 blob %s\toccupied\n' "$other" "$link_oid" | git mktree)
  conflict=$(git commit-tree -p HEAD -m conflict "$tree")
  expect fail "reject occupied symlink leaf beside ${other%% *}" check_conflict "$conflict"
  says "conflicting snapshot path occupied"
  builds 0
done

# Distinct children must not mask a repeated or case-aliased parent.
left=$(printf '100644 blob %s\ta\n' "$link_oid" | git mktree)
right=$(printf '100644 blob %s\tb\n' "$link_oid" | git mktree)
mkdir "$TMPDIR/Parent"
alias_name=Parent
if [ -d "$TMPDIR/parent" ]; then alias_name=parent; fi
rmdir "$TMPDIR/Parent"
tree=$(printf '040000 tree %s\tParent\n040000 tree %s\t%s\n' "$left" "$right" "$alias_name" | git mktree)
expect fail "reject repeated snapshot directory" check_conflict "$(git commit-tree -m repeated "$tree")"
says "conflicting snapshot path $alias_name"
builds 0

fixture entrypoints
git mv build.zig source.zig
git commit -q --no-verify -m missing
expect fail "missing build script" push main
says "regular build.zig"
builds 0
ln -s source.zig build.zig
git add build.zig
git commit -q --no-verify -m linked
expect fail "linked build script" push main
says "regular build.zig"
builds 0
rm build.zig
mv source.zig build.zig
mkdir tests
touch tests/web_parity.mjs tests/web_adversary.mjs
git add -A
git commit -q --no-verify -m optional
mkdir "$tmp/no-node"
for tool in git mktemp rm sort tr grep awk mkdir dirname cp ls wc; do
  ln -s "$(command -v "$tool")" "$tmp/no-node/$tool"
done
expect pass "optional scripts without node" env PATH="$tmp/no-node" git push -q origin main
says "skipping tests/web_parity.mjs (node not found)"
says "skipping tests/web_adversary.mjs (node not found)"
builds 1
check "missing Node disables the audit's Node steps" grep -Fq -- ' -Dweb-tests=false|' "$log"

# The audit owns parity. Only the standalone adversary should reach this stub.
cat >"$tmp/bin/node" <<'NODE'
#!/bin/sh
echo "node $1"
test "$1" = tests/web_adversary.mjs
NODE
chmod +x "$tmp/bin/node"
expect pass "regular parity runs through the audit only" env PATH="$tmp/bin:$PATH" git push -q origin main:refs/heads/regular
check "default audit keeps every web test" grep -Eq '\|build audit .*burin-pre-push-cache\|GIT_DIR=' "$log"
says "node tests/web_adversary.mjs"
rm tests/web_parity.mjs
ln -s web_adversary.mjs tests/web_parity.mjs
git add tests/web_parity.mjs
git commit -q --no-verify -m linked-parity
expect pass "linked parity is excluded before the audit" env PATH="$tmp/bin:$PATH" git push -q origin main
says "skipping tests/web_parity.mjs (missing or not a regular file)"
check "other Node checks stay enabled" grep -Fq -- ' -Dweb-parity=false|' "$log"
says "node tests/web_adversary.mjs"
git rm -q tests/web_parity.mjs
git commit -q --no-verify -m missing-parity
expect pass "missing parity is excluded before the audit" env PATH="$tmp/bin:$PATH" git push -q origin main
check "missing script skips only parity" grep -Fq -- ' -Dweb-parity=false|' "$log"
says "node tests/web_adversary.mjs"

# pre-push
fixture push
expect pass "relative TMPDIR survives snapshot chdir" env TMPDIR=../hook-tmp git push -q origin main:refs/heads/relative
built_privately 1
expect pass "clean current revision" push main
builds 1
built_privately 1
built_commit main

says "skipping tests/web_parity.mjs (missing or not a regular file)"
says "skipping tests/web_adversary.mjs (missing or not a regular file)"
side_branch other "dir with space/other.zig" "$good"
other=$(git rev-parse other)
expect fail "foreign tip" push other:refs/heads/foreign
check "refused tip ran no builds" [ ! -s "$log" ]
says "git -c hooks.trustedCommit=$other push"
builds 0
expect fail "mixed tips require approval before any build" push main:refs/heads/mixed other:refs/heads/mixed-other
says "untrusted commit $other"
builds 0
for value in "$(git rev-parse HEAD)" "$(git rev-parse --short other)" other true; do
  expect fail "reject unrelated or inexact approval $value" git -c hooks.trustedCommit="$value" push -q origin "other:refs/heads/inexact-$case_no"
  says "untrusted commit $other"
  builds 0
done
git config hooks.trustedCommit "$other"
expect fail "ignore persisted approval" push other:refs/heads/persisted
says "untrusted commit $other"
builds 0
git config --unset hooks.trustedCommit
side_branch extra extra.txt extra
expect fail "one approval cannot cover two foreign tips" git -c hooks.trustedCommit="$other" push -q origin \
  other:refs/heads/approved extra:refs/heads/unapproved
says "untrusted commit $(git rev-parse extra)"
builds 0
expect pass "push --all with a ref whose tip is not HEAD" git -c hooks.trustedCommit="$other" -c hooks.trustedCommit="$(git rev-parse extra)" push -q --all origin
builds 2
built_privately 2
git branch -q again other
git commit -q --no-verify --allow-empty -m next
git branch -q again2 main
expect pass "several refs and commits in one push" trusted_push other again again2 main
builds 2
built_privately 2
built_commit main
built_commit other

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

expect pass "valid tip that is not HEAD" trusted_push other other:refs/heads/elsewhere
built_privately 1

expect pass "same tree as HEAD" push HEAD~1:refs/heads/same
built_commit HEAD~1
git tag -a reviewed -m reviewed other
expect pass "repeat approvals for annotated tag and branch" git -c hooks.trustedCommit="$other" \
  -c hooks.trustedCommit="$(git rev-parse extra)" push -q origin refs/tags/reviewed extra:refs/heads/extra-copy
builds 2
built_commit other
built_commit extra
build_order audit wasm audit wasm

# A clean-looking checkout must still not leak into the audited source.
git config status.showUntrackedFiles no
printf '%s\n' "$bad" >scratch.zig
expect pass "untracked malformed Zig hidden by status.showUntrackedFiles=no" push main:refs/heads/untracked
built_privately 1
built_commit main
rm scratch.zig
git config --unset status.showUntrackedFiles

mkdir -p "ignored dir/.hidden"
printf '%s\n' "$bad" >"ignored dir/.hidden/x.zig"
printf '.{.a=1}\n' >ignored.zon
mkdir -p .git/info
printf 'ignored dir/\nignored.zon\n' >.git/info/exclude
expect pass "ignored malformed Zig and ZON" push main:refs/heads/ignored
built_privately 1
built_commit main
rm -rf "ignored dir" ignored.zon .git/info/exclude

printf '%s\n' "$bad" >"dir with space/a.zig"
git update-index --assume-unchanged "dir with space/a.zig"
printf '%s\npub const w = 4;\n' "$good" >build.zig.zon
git update-index --skip-worktree build.zig.zon
before=$(state)
expect pass "assume-unchanged and skip-worktree edits" push main:refs/heads/hidden
built_privately 1
built_commit main
check "worktree, index and refs unchanged" [ "$(state)" = "$before" ]
git update-index --no-assume-unchanged "dir with space/a.zig"
git update-index --no-skip-worktree build.zig.zon
git checkout -q -- .

mkdir "outside cone"
printf '%s\n' "$good" >"outside cone/x.zig"
git add -A
git commit -q --no-verify -m outside
git config index.sparse true
git sparse-checkout set --cone "dir with space"
check "sparse checkout hides a directory" [ ! -e "outside cone/x.zig" ]
check "index is sparse" sh -c 'git ls-files --sparse | grep -qx "outside cone/"'
expect pass "sparse checkout" push main:refs/heads/sparse
built_privately 1
built_commit main
git sparse-checkout disable
git config --unset index.sparse

side_branch broken "dir with space/broken.zig" "$bad"
git replace broken main
expect fail "a clean replacement cannot hide a malformed pushed tree" trusted_push broken broken:refs/heads/replaced
says "not zig fmt clean in $(git rev-parse broken): dir with space/broken.zig"
builds 0
git replace -d broken >/dev/null

git replace main other
expect pass "audit the original pushed tree despite a different clean replacement" push main:refs/heads/original
git replace -d main >/dev/null
built_privately 1
built_commit main

expect fail "malformed snapshot among several refs" trusted_push broken main:refs/heads/fresh broken
says "not zig fmt clean in $(git rev-parse broken): dir with space/broken.zig"
builds 0

side_branch zon "dir with space/c.zon" ".{.a=1}"
expect fail "malformed ZON in a new branch" trusted_push zon zon
says "not zig fmt clean in $(git rev-parse zon): dir with space/c.zon"
builds 0

side_branch artifact zig-out/out.txt "x"
expect fail "tracked build output" trusted_push artifact artifact
says "tracked cache/package artifact in $(git rev-parse artifact): zig-out/out.txt"
builds 0
side_branch nested examples/consumer_smoke/zig-out/bad.txt "x"
expect fail "tracked nested package output" trusted_push nested nested
says "tracked cache/package artifact in $(git rev-parse nested): examples/consumer_smoke/zig-out/bad.txt"
builds 0
side_branch nested-pkg "examples/nested pkg/zig-pkg/dep/x.txt" "x"
expect fail "tracked nested package cache" trusted_push nested-pkg nested-pkg
says "tracked cache/package artifact in $(git rev-parse nested-pkg): examples/nested pkg/zig-pkg/dep/x.txt"
builds 0
side_branch python-cache src/__pycache__/probe.c "x"
expect fail "tracked Python cache" trusted_push python-cache python-cache
says "tracked cache/package artifact in $(git rev-parse python-cache): src/__pycache__/probe.c"
builds 0
side_branch lookalike docs/my-zig-out/a.txt "x"
expect pass "pushed names that only resemble caches" trusted_push lookalike lookalike
built_privately 1

side_branch failing fail-build "x"
expect fail "failing build of a private checkout" trusted_push failing failing
built_privately 1

side_branch wasm-failure fail-wasm "x"
expect fail "Wasm failure after successful audit blocks push" trusted_push wasm-failure wasm-failure
build_order audit wasm

expect pass "ref deletion" push :refs/heads/elsewhere
builds 0

# The audited snapshot holds raw committed bytes whatever attributes and filters say.
fixture raw
printf '#!/bin/sh\necho tool\n' >tool.sh
chmod +x tool.sh
ln -s "dir with space/a.zig" link
ln -s -- "-ends-with-a-newline
" odd-link
printf '// $Id$\n%s\n' "$good" >"dir with space/ident.zig"
printf 'subst $Format:%%H$\nline two\n' >notes.txt
printf 'dropped by export\n' >export-ignored.txt
printf 'build.zig filter=probe ident\n*.txt export-subst text eol=crlf\nexport-ignored.txt export-ignore\n' >.gitattributes
git -c core.safecrlf=false add -A
git commit -q --no-verify -m attributes
marker="$tmp/smudge-ran"
printf '#!/bin/sh\necho ran >>"%s"\nsed "s/^/SMUDGED /"\n' "$marker" >"$tmp/bin/probe"
chmod +x "$tmp/bin/probe"
mkdir -p .git/info
printf '*.zig filter=probe ident\n* text=auto eol=crlf\n' >.git/info/attributes
printf '*.zon filter=probe\ntool.sh filter=probe\n' >"$tmp/attributes"
git config core.attributesFile "$tmp/attributes"
git config filter.probe.smudge "'$tmp/bin/probe'"
git config filter.probe.clean cat
git config core.autocrlf true
printf '[filter "probe"]\n\tsmudge = %s\n[core]\n\tautocrlf = true\n\teol = crlf\n' "'$tmp/bin/probe'" >"$tmp/global.gitconfig"
before=$(state)
expect pass "filters, ident, eol and export attributes" env GIT_CONFIG_GLOBAL="$tmp/global.gitconfig" git push -q origin main
built_privately 1
built_commit main
check "no smudge filter ran" [ ! -e "$marker" ]
check "worktree, index and refs unchanged" [ "$(state)" = "$before" ]
check "the probe filter would have changed the bytes" sh -c 'printf "a\n" | "$1" | grep -qx "SMUDGED a"' _ "$tmp/bin/probe"
rm -f "$marker"

blob=$(printf 'x\n' | git hash-object -w --stdin)
escape=$(printf '100644 blob %s\tevil\n' "$blob" | git mktree)
escape=$(printf '040000 tree %s\t..\n' "$escape" | git mktree)
escape=$(printf '040000 tree %s\t..\n' "$escape" | git mktree)
escape=$(git commit-tree -p HEAD -m escape "$escape")
expect fail "crafted tree path escaping the snapshot" trusted_push "$escape" "$escape:refs/heads/escape"
says "unsafe tree path ../../evil"
builds 0

[ "$failures" -eq 0 ] || { echo "githooks: $failures failing checks" >&2; exit 1; }
echo "githooks: all checks passed"
