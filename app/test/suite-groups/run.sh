#!/bin/bash
# The checks are strings that check() evaluates later, so they are in single quotes.
# shellcheck disable=SC2016,SC2034
# Tests the test groups that make the full tier fit on five CI runners: app/test/run-all.sh runs every suite in exactly one
# group, the test matrix of .github/workflows/ci.yml lists the same groups, and release, green, and main-red wait for all
# of them. run-all.sh runs here in a copy of the test folder whose suites only record that they ran.
#
# Usage: app/test/suite-groups/run.sh
set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$TEST_DIR/../../.." && pwd)"
RUN_ALL="$REPO_DIR/app/test/run-all.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-suite-groups.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# The rows of run-all.sh, as "folder argument": what a run of every group must run, each once.
rows="$(sed -n '/^SUITES=(/,/^)/s/^  "\(.*\)"$/\1/p' "$RUN_ALL")"
expected="$(printf '%s\n' "$rows" | awk -F'|' '{ print $5 " " $6 }' | sort)"
groups="$(sed -n 's/^GROUPS_ALL="\(.*\)"$/\1/p' "$RUN_ALL")"

# copy <name>: a copy of run-all.sh with stand-in suites in $WORK/<name>.
copy() {
  local dir
  mkdir -p "$WORK/$1"
  cp "$RUN_ALL" "$WORK/$1/run-all.sh"
  for dir in $(printf '%s\n' "$rows" | cut -d'|' -f5 | sort -u); do
    mkdir -p "$WORK/$1/$dir"
    printf '#!/bin/sh\necho "%s ${1:-}" >>"%s"\n' "$dir" "$WORK/$1/ran" >"$WORK/$1/$dir/run.sh"
    chmod +x "$WORK/$1/$dir/run.sh"
  done
  : >"$WORK/$1/ran"
}

echo "run-all.sh"
copy groups
status=0
for group in $groups; do
  "$WORK/groups/run-all.sh" full "$group" >"$WORK/groups/out-$group" 2>&1 || status=1
done
check "the groups together run every suite exactly once" '[ "$status" = 0 ] && [ "$(sort "$WORK/groups/ran")" = "$expected" ]'

# refused <name> <sed edit of run-all.sh>: run-all.sh with that edit fails, names the row, and starts no suite.
refused() {
  copy "$1"
  sed "$2" "$RUN_ALL" >"$WORK/$1/run-all.sh"
  ! "$WORK/$1/run-all.sh" full >"$WORK/$1/out" 2>&1 && grep -q "row 'pty'" "$WORK/$1/out" && [ ! -s "$WORK/$1/ran" ]
}
check "a row in a group that no CI job runs fails the run" 'refused unknown "s/^\(  \"pty|[0-9]*|fast|\)[0-9]*|/\19|/"'
check "a row without a group fails the run" 'refused none "s/^\(  \"pty|[0-9]*|fast|\)[0-9]*|/\1/"'
check "a row in two groups fails the run" 'refused two "s/^\(  \"pty|[0-9]*|fast|\)[0-9]*|/\11 2|/"'

echo "ci.yml"
# ci.yml read with the YAML parser of Ruby (part of macOS).
ci() { /usr/bin/ruby -ryaml -e 'w = YAML.load_file(ARGV[0]); exit(eval(ARGV[1]) ? 0 : 1)' "$REPO_DIR/.github/workflows/ci.yml" "$1"; }
export CI_GROUPS="${groups// /,}"
check "the full tier runs one job for each group of run-all.sh" \
  'ci "w[\"jobs\"][\"test\"][\"strategy\"][\"matrix\"][\"group\"].include?(\"|| \x27[#{ENV[\"CI_GROUPS\"]}]\x27\")"'
for job in release green main-red tests; do
  check "$job waits for every test group" 'ci "[w[\"jobs\"][\"$job\"][\"needs\"]].flatten == [\"test\"]"'
done

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES checks failed."
  exit 1
fi
echo "All checks passed."
