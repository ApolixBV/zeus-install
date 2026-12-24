#!/bin/bash
# Runs every test of the repo, one after the other, with a hard time bound on each test.
# .github/workflows/ci.yml (fast on pull requests, full on main, one job per group) and commands.test in .no-mistakes.yaml
# (fast) run this script.
#
# Each test starts in its own process group. It gets one start line and one end line with its duration.
# When a test runs longer than its bound, the group gets TERM (the test cleans up and stops its Zeus copies),
# and 10 s later KILL. The script then fails with the name of the test, and no later test runs.
# macOS has no GNU timeout, so a bash watchdog does this.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"

# Usage: run-all.sh [fast|full] [group]. The default is full, all groups. fast runs only the script-level suites; full
# adds the suites that start real app copies. A group runs only its rows of the tier: CI runs each group on its own
# runner. The row check below covers both tiers and every group, so every suite is in one of each.
# The matrix of the test job in .github/workflows/ci.yml lists these groups.
GROUPS_ALL="1 2 3 4 5"
# one_group <text>: the text is exactly one of the groups, not a part of the list such as "1 2".
one_group() { [[ "$1" != *" "* && " $GROUPS_ALL " == *" $1 "* && -n "$1" ]]; }
TIER="${1:-full}"
GROUP="${2:-}"
if { [ "$TIER" != fast ] && [ "$TIER" != full ]; } || { [ -n "$GROUP" ] && ! one_group "$GROUP"; }; then
  echo "usage: app/test/run-all.sh [fast|full] [group: $GROUPS_ALL]" >&2
  exit 2
fi

# run_test <name> <limit in seconds> <command> [argument...]
run_test() {
  local name="$1" limit="$2" start=$SECONDS pid watchdog status
  shift 2
  echo "=== START $name (limit ${limit}s)"
  # With job control, the background job is the leader of a new process group.
  set -m
  "$@" &
  pid=$!
  set +m
  (
    sleep "$limit"
    echo "=== TIMEOUT $name after ${limit}s: stopping it" >&2
    kill -TERM -- "-$pid" 2>/dev/null
    sleep 10
    kill -KILL -- "-$pid" 2>/dev/null
  ) &
  watchdog=$!
  wait "$pid"
  status=$?
  # Stop the watchdog first, then its sleep (a child of the watchdog), so that it does not report a timeout.
  kill "$watchdog" 2>/dev/null || true
  pkill -P "$watchdog" 2>/dev/null || true
  { wait "$watchdog"; } 2>/dev/null || true
  # Stop what the test left in its group.
  kill -KILL -- "-$pid" 2>/dev/null || true
  local took=$((SECONDS - start))
  if [ "$status" -ne 0 ]; then
    echo "=== FAIL $name after ${took}s (exit $status)"
    exit 1
  fi
  echo "=== END $name after ${took}s"
}

# Each row: name|limit in seconds|tier|group|test folder|optional argument. The tier is fast (script-level suites, about
# 90 s) or full (suites that start real app copies, about 18 min more). A pull request runs the fast tier. Each test
# folder with a run.sh must have a row here, so that no test is left out.
# The groups balance the full tier by the durations of its CI run of 2026-12-15, about 5 minutes of tests each. Every job
# also builds the debug app once. Put a new row in the group with the least time.
SUITES=(
  "pty|300|fast|5|pty"
  "eu sign-in|120|fast|5|eu-sign-in"
  "google sign-in flow|240|fast|5|signin-flow"
  "gcloud python|120|fast|5|gcloud-python"
  "update handoff|120|fast|5|update-handoff"
  "update check|120|fast|5|update-check"
  "tab lifecycle|120|fast|5|tab-lifecycle"
  "tab work|120|fast|5|tab-work"
  "tab notify|120|fast|5|tab-notify"
  # The integrations broker without the app: the registry, the caller rules, the binding, the sign-in checks.
  "integrations unit|300|fast|5|integrations|unit"
  # Builds the debug app (swift build), then runs the automation ticks against a temporary home folder.
  "automations|600|full|3|automations"
  "eu week|120|fast|5|eu-week"
  # The shared file records and the version gate of the app (signatures that Zeus verifies, the restart rule, the profile switch).
  "file sharing|120|fast|5|file-sharing"
  # The scripts of the release check (.github/scripts), with a fake gh, and the starts of its workflow.
  "release reconcile|120|fast|5|release-reconcile"
  # The scripts that move green and open the main-red issue (.github/scripts/green.sh), with a local remote and a fake gh.
  "green|120|fast|5|green"
  # The groups of this script and of the CI matrix, with stand-in suites.
  "suite groups|120|fast|5|suite-groups"
  "app lifecycle|120|fast|5|lifecycle"
  "setup steps|120|fast|5|setup-steps"
  "install steps|120|fast|5|install-steps"
  # A release build and a debug build of the app. On a busy Mac (load average 20 to 30), the release build alone
  # took 767 s.
  "release env|1500|full|2|release-env"
  "plugin-scope|300|fast|5|plugin-scope"
  "env-failures|300|fast|5|env-failures"
  "claude update|300|fast|5|claude-update"
  # Each update part builds the development app first (swift build): on a busy Mac that alone can take minutes.
  "update install|600|full|4|update|install"
  "update app|600|full|4|update|app"
  "update upgrade|600|full|5|update|upgrade"
  # The update button of the title bar: background checks, its pop-up, and an update from it (three app cases).
  "update button|600|full|3|update|button"
  # The integrations broker in the debug app, with the Atlassian stand-in and the stub launcher (builds the development app).
  "integrations e2e|900|full|4|integrations|e2e"
  # The two halves of the sim: the setup and the chat window, then the chat window features of an installed Mac and the
  # setup failures on a new Mac. As one part, they took 8 to 11 minutes on a busy Mac (load average 45 to 50).
  "sim|900|full|3|sim"
  "sim features|900|full|1|sim|--features"
  "sim eu|600|full|3|sim|--eu"
  "sim eu simple|600|full|4|sim|--eu-simple"
  "sim vault|600|full|5|sim|--vault"
  "sim sign-in|600|full|2|sim|--signin"
  "sim quit|300|full|2|sim|--quit"
  # Settings > Integrations: the page bridge and the native sheets in the real app, with the Atlassian stand-in.
  "sim integrations|600|full|1|sim|--integrations"
  # Shared files: the version gate, the switch of isolation, the restart, the copy of the legacy vault's cleared files and the rollback (real hdiutil vault).
  "sim share|900|full|1|sim|--share"
)

suite_dirs=" "
used_groups=" "
for row in "${SUITES[@]}"; do
  IFS='|' read -r name _ tier group dir _ <<<"$row"
  if [ "$tier" != fast ] && [ "$tier" != full ]; then
    echo "=== FAIL app/test/run-all.sh: the row '$name' has tier '$tier', which is not fast or full"
    exit 1
  fi
  if ! one_group "$group"; then
    echo "=== FAIL app/test/run-all.sh: the row '$name' has group '$group', which is not one of: $GROUPS_ALL"
    exit 1
  fi
  if [ ! -f "$TEST_DIR/$dir/run.sh" ]; then
    echo "=== FAIL app/test/run-all.sh has a row for app/test/$dir/run.sh, which does not exist"
    exit 1
  fi
  suite_dirs+="$dir "
  used_groups+="$group "
done
# An empty group would be a green CI job that ran no test.
for group in $GROUPS_ALL; do
  if [[ "$used_groups" != *" $group "* ]]; then
    echo "=== FAIL app/test/run-all.sh: the group $group has no row"
    exit 1
  fi
done
for suite in "$TEST_DIR"/*/run.sh; do
  dir="$(basename "$(dirname "$suite")")"
  if [[ "$suite_dirs" != *" $dir "* ]]; then
    echo "=== FAIL app/test/$dir/run.sh has no row in SUITES in app/test/run-all.sh"
    exit 1
  fi
done

for row in "${SUITES[@]}"; do
  IFS='|' read -r name limit tier group dir arg <<<"$row"
  [ "$TIER" = fast ] && [ "$tier" != fast ] && continue
  [ -n "$GROUP" ] && [ "$group" != "$GROUP" ] && continue
  run_test "$name" "$limit" "$TEST_DIR/$dir/run.sh" ${arg:+"$arg"}
done
