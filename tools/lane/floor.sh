#!/usr/bin/env bash
# SC2016: jq programs are single-quoted on purpose. SC2001: sed indents multi-line lists.
# shellcheck disable=SC2016,SC2001
# tools/lane/floor.sh — the upgrade-floor gate of the release lane (decisions 0544, 0545, 0566).
#
#   tools/lane/floor.sh [--json FILE]       compare this checkout's HEAD with the previous release:
#                                           the newest vX.Y.Z tag that is an ANCESTOR of HEAD^ (on
#                                           security/X.Y that is the previous patch, not the newest
#                                           tag overall). No earlier tag = skipped, exit 0.
#   tools/lane/floor.sh --trees PREV HEAD TAGS_FILE
#                                           compare two directory trees (tests)
#   tools/lane/floor.sh --self-test         prove the gate both ways on fixtures
#
# Each release declares the oldest version it can migrate from in docker/upgrade-floor
# (docker/README.md § The upgrade floor); the Manager routes older sites through it. Raising it is
# a human call that is easy to forget, so this gate FAILS when, since the previous release:
#   - a hook_update_N or hook_post_update_NAME was deleted from our modules, or
#   - one of our modules (web/modules/custom|studio/*/*.info.yml) was removed, or
#   - a drupal/* package left composer.json's require
# and docker/upgrade-floor was not raised in the same range. It also fails when the floor names a
# version that was never released (no vX.Y.Z tag): the Manager pulls that tag as a waypoint, so an
# unreleased floor strands every older install. Exit 0 = pass (or skipped), 1 = fail (the reason on
# stderr). --json FILE (default mode) writes {prev, floor, prev_floor, removed, skipped?, error?}
# for run.sh's result. Needs bash, git, jq.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
JSON=""

# Record a field for --json (no-op without it): jfield <jq args...> '<filter>'
jfield() { [ -n "$JSON" ] || return 0; local t; t="$(mktemp)"; jq "$@" "$JSON" >"$t" && mv "$t" "$JSON"; }
die() { jfield --arg e "$*" '. + {error: $e}'; echo "floor: $*" >&2; exit 1; }

# The facts a tree carries, one per line, sorted: update:<fn>, module:<name>, package:<name>.
facts() {   # $1 = tree root
  local root="$1"
  {
    find "$root/web/modules/custom" "$root/web/modules/studio" \
      \( -name '*.install' -o -name '*.post_update.php' \) -not -path '*/tests/*' -type f -print0 2>/dev/null \
      | xargs -0 grep -hoE '^function [a-z0-9_]+_(update_[0-9]+|post_update_[a-z0-9_]+)\(' 2>/dev/null \
      | sed -E 's/^function ([a-z0-9_]+)\(/update:\1/' || true
    find "$root/web/modules/custom" "$root/web/modules/studio" -name '*.info.yml' -not -path '*/tests/*' -type f 2>/dev/null \
      | sed -E 's#.*/([^/]+)\.info\.yml$#module:\1#' || true
    if [ -f "$root/composer.json" ]; then
      jq -r '.require // {} | keys[] | select(startswith("drupal/")) | "package:" + .' "$root/composer.json"
    fi
  } | sort -u
}

floor_of() {   # $1 = tree root
  [ -f "$1/docker/upgrade-floor" ] || die "no docker/upgrade-floor in $1"
  grep -vE '^\s*(#|$)' "$1/docker/upgrade-floor" | head -1 | tr -d '[:space:]'
}

check() {   # $1 = prev tree, $2 = head tree, $3 = released tags (one vX.Y.Z per line), $4 = prev label
  local prev="$1" head="$2" tags="$3" label="$4" removed pf hf
  removed="$(comm -23 <(facts "$prev") <(facts "$head"))"
  pf="$(floor_of "$prev")"; hf="$(floor_of "$head")"
  jfield --arg p "$label" --arg f "$hf" --arg pf "$pf" --arg r "$removed" \
    '. + {prev: $p, floor: $f, prev_floor: $pf, removed: ($r | split("\n") | map(select(. != "")))}'
  [[ "$hf" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "docker/upgrade-floor must be one bare X.Y.Z, got '$hf'"
  grep -qx "v$hf" <<<"$tags" \
    || die "the floor $hf was never released (no tag v$hf) — the Manager pulls that tag as the waypoint; name a released version"
  if [ -n "$removed" ] && [ "$hf" = "$pf" ]; then
    jfield --arg e "removed since $label, but docker/upgrade-floor is still $hf: $(paste -sd ' ' <<<"$removed")" '. + {error: $e}'
    echo "floor: removed since $label, but docker/upgrade-floor is still $hf:" >&2
    sed 's/^/  - /' <<<"$removed" >&2
    cat >&2 <<EOF
A site older than this release may still need what was removed (an update that has
not run there, a module still enabled). Raise docker/upgrade-floor to the oldest
released version that already did that work — the Manager then routes older sites
through it — in the same change. See docker/README.md § The upgrade floor.
EOF
    exit 1
  fi
  if [ -n "$removed" ]; then
    echo "OK: removed since $label, floor raised $pf -> $hf:"; sed 's/^/  - /' <<<"$removed"
  else
    echo "OK: nothing removed since $label; floor $hf (a released version)"
  fi
}

self_test() {
  local t; t="$(mktemp -d)"; trap 'rm -rf "$t"' RETURN
  mk() {   # $1 = dir, $2 = floor, rest = "path=content"
    local d="$t/$1" f; shift; mkdir -p "$d/docker"; echo "$1" >"$d/docker/upgrade-floor"; shift
    echo '{"require":{"drupal/core":"^11","drupal/metatag":"^2"}}' >"$d/composer.json"
    for f in "$@"; do mkdir -p "$d/$(dirname "${f%%=*}")"; printf '%s\n' "${f#*=}" >"$d/${f%%=*}"; done
  }
  local base=("web/modules/custom/foo/foo.info.yml=name: Foo"
    "web/modules/custom/foo/foo.install=function foo_update_10001() {}"
    "web/modules/custom/foo/foo.post_update.php=function foo_post_update_0300_x(&\$s) {}")
  local tags=$'v0.1.0\nv0.29.0\nv0.30.0'
  local pass=0
  expect() {   # $1 = want (0|1), $2 = name, rest = check args
    local want="$1" name="$2" rc=0; shift 2
    (check "$@") >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq "$want" ]; then pass=$((pass + 1)); echo "  ok   $name"; else echo "  FAIL $name (exit $rc, wanted $want)"; return 1; fi
  }
  mk prev 0.1.0 "${base[@]}"
  mk same 0.1.0 "${base[@]}"
  mk added 0.1.0 "${base[@]}" "web/modules/custom/foo/foo.install=function foo_update_10001() {}
function foo_update_10002() {}"
  mk dropped_update 0.1.0 "web/modules/custom/foo/foo.info.yml=name: Foo" "web/modules/custom/foo/foo.post_update.php=function foo_post_update_0300_x(&\$s) {}"
  mk dropped_post 0.1.0 "web/modules/custom/foo/foo.info.yml=name: Foo" "web/modules/custom/foo/foo.install=function foo_update_10001() {}"
  mk dropped_module 0.1.0 "web/modules/custom/bar/bar.info.yml=name: Bar"
  mk raised 0.30.0 "web/modules/custom/foo/foo.info.yml=name: Foo"
  mk unreleased 0.31.0 "${base[@]}"
  mk dropped_package 0.1.0 "${base[@]}"; echo '{"require":{"drupal/core":"^11"}}' >"$t/dropped_package/composer.json"
  expect 0 "nothing removed passes"                 "$t/prev" "$t/same" "$tags" prev
  expect 0 "an added update passes"                 "$t/prev" "$t/added" "$tags" prev
  expect 1 "a deleted hook_update_N fails"          "$t/prev" "$t/dropped_update" "$tags" prev
  expect 1 "a deleted post_update fails"            "$t/prev" "$t/dropped_post" "$tags" prev
  expect 1 "a removed module fails"                 "$t/prev" "$t/dropped_module" "$tags" prev
  expect 1 "a dropped drupal/* package fails"       "$t/prev" "$t/dropped_package" "$tags" prev
  expect 0 "a removal with the floor raised passes" "$t/prev" "$t/raised" "$tags" prev
  expect 1 "an unreleased floor fails"              "$t/prev" "$t/unreleased" "$tags" prev
  echo "self-test: $pass/8 passed"
  [ "$pass" -eq 8 ]
}

# export_tree <ref> <dir>: only what facts() and floor_of() read (an older release may lack some).
export_tree() {
  local ref="$1" dir="$2" p paths=()
  for p in web/modules/custom web/modules/studio docker/upgrade-floor composer.json; do
    [ -n "$(git -C "$ROOT" ls-tree --name-only "$ref" -- "$p")" ] && paths+=("$p")
  done
  mkdir -p "$dir"
  [ ${#paths[@]} -eq 0 ] || git -C "$ROOT" archive "$ref" -- "${paths[@]}" | tar -x -C "$dir"
}

lane() {
  command -v jq >/dev/null || die "jq is required"
  # A shallow clone would hide the tags and make every run "skipped": refuse instead.
  [ "$(git -C "$ROOT" rev-parse --is-shallow-repository)" = false ] \
    || die "the checkout is shallow — the gate needs the history and tags (checkout fetch-depth: 0)"
  local prev tags
  # The previous release on HEAD's own line: the newest X.Y.Z tag reachable from HEAD^ (HEAD^, as
  # run.sh's upgrade job: a re-run on a tagged release commit still compares with the one before).
  prev="$(git -C "$ROOT" describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' --exclude 'v*-*' HEAD^ 2>/dev/null || true)"
  if [ -z "$prev" ]; then
    jfield '. + {skipped: "no earlier release"}'
    echo "floor: no earlier vX.Y.Z tag before this candidate, nothing to compare with (skipped)"
    return 0
  fi
  tags="$(git -C "$ROOT" tag -l 'v*')"
  # "Released" means the Manager can pull it from the real release repo. The rehearsal sandbox
  # carries only a few tags of its own (v0.32.3+), so a floor released for real (0.1.0) would fail
  # there: outside aincient-labs/atelier-cms, add the real repo's tags. Unreadable = fail, not pass.
  local canon="${LANE_FLOOR_RELEASE_REPO:-https://github.com/aincient-labs/atelier-cms.git}" more
  if [ -n "${GITHUB_REPOSITORY:-}" ] && [ "$GITHUB_REPOSITORY" != aincient-labs/atelier-cms ]; then
    more="$(git ls-remote --tags --refs "$canon" 'v*' | sed 's#.*refs/tags/##')" \
      || die "could not read the released tags of $canon"
    tags="$(printf '%s\n%s\n' "$tags" "$more" | sort -u)"
  fi
  FLOOR_WORK="$(mktemp -d)"; trap 'rm -rf "$FLOOR_WORK"' EXIT
  export_tree "$prev" "$FLOOR_WORK/prev"
  export_tree HEAD "$FLOOR_WORK/head"
  check "$FLOOR_WORK/prev" "$FLOOR_WORK/head" "$tags" "$prev"
}

case "${1:-}" in
  --self-test) self_test ;;
  --trees) [ $# -ge 4 ] || die "usage: --trees PREV HEAD TAGS_FILE"
    check "$2" "$3" "$(cat "$4")" "$2" ;;
  --json) [ $# -ge 2 ] || die "usage: --json FILE"
    JSON="$2"; [ -s "$JSON" ] || echo '{}' >"$JSON"; lane ;;
  "") lane ;;
  *) die "unknown argument: $1 (see the header)" ;;
esac
