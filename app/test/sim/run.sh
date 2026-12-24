#!/bin/bash
# End-to-end test of Zeus.app and install.sh on a simulated new Mac.
#
# The app runs with HOME set to an empty temporary folder and with simulated tools (xcode-select,
# curl, shasum, conda, gh, npm, claude, zeus) first on PATH, so nothing is downloaded and the real
# home folder, Claude Code, and GitHub login are not used. The test presses the app's buttons through
# its debug test actions (active only with ZEUS_APP_TRACE) and checks the trace.
#
# Usage: app/test/sim/run.sh [--features | --eu | --eu-simple | --vault | --signin | --quit | --integrations | --share]
# [screenshot-folder]
# With a folder, it saves a screenshot of each app window state there (the app's windows only).
# Without an option it runs the setup on a new Mac and the chat window (scenarios 1 to 2b). --features runs what else the
# chat window does on an installed Mac (scenarios 3 to 4b: dictation, shortcuts, automations) and the setup failures on a
# new Mac (scenarios 5 and 5b).
# --eu runs only the EU mode scenario with isolation (the EU vault), --eu-simple only the simple EU scenario (no
# isolation), --vault only the EU vault and Standard read block scenario, --signin only the Google sign-in step of
# the setup, --quit only the quit question whose window closes, and --integrations only the page bridge and the native
# sheets of Settings > Integrations, and --share only the shared files (version gate, restart, consent, rollback and the review of
# legacy vault files; app/test/run-all.sh runs each part with its own time limit).

# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

SIM_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$SIM_DIR/../.." && pwd)"
REPO_DIR="$(dirname "$APP_DIR")"
PART=main
case "${1:-}" in --eu | --eu-simple | --vault | --signin | --quit | --integrations | --share | --features) PART="${1#--}"; shift ;; esac
SHOTS="${1:-}"
# The simulated Mac has its own Claude Code folder in the temporary home folder. A CLAUDE_CONFIG_DIR of the shell that
# runs the test (for example a Claude Code session) would point the simulated claude and the app at a real folder, and
# make the simulated claude install the EU plugins instead of the Standard plugins.
unset CLAUDE_CONFIG_DIR

WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-sim.XXXXXX")"
BIN="$WORK/bin"
# Test actions reach only the app copy that this test starts, not another running Zeus app.
export ZEUS_APP_TEST_ID="sim-$$"
# The app copies of this run keep their settings in a domain of their own, not in the settings of the user.
export ZEUS_APP_DEFAULTS_SUITE="io.github.theo-henry.zeus.test-$ZEUS_APP_TEST_ID"
PREFS_DOMAIN="$ZEUS_APP_DEFAULTS_SUITE"
# The app stays behind the windows of other apps and does not take the keyboard (debug builds).
export ZEUS_APP_TEST_BACKGROUND=1
# The app copies download no dictation model (a test that needs one serves its own and sets this to 0).
export ZEUS_APP_NO_MODEL_DOWNLOAD=1
# The app copies write their notification sounds and banners to the trace, and do not play or show them (debug builds).
export ZEUS_APP_TEST_NOTIFY=trace
# The app copies write the launchctl calls of the automations LaunchAgent to the trace, and do not run them (debug builds).
export ZEUS_APP_TEST_LAUNCHCTL=trace
mkdir -p "$BIN"
[ -n "$SHOTS" ] && mkdir -p "$SHOTS"

FAILURES=0
SKIPPED=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
# skip <check> <reason>: a check that this Mac can not run now. It is not a pass; the end of the test counts it.
skip() {
  printf '  \033[33mSKIP\033[0m %s (%s)\n' "$1" "$2"
  SKIPPED=$((SKIPPED + 1))
}
# A failed check shows the end of the app's trace, so that a CI log tells what the app did.
fail() {
  printf '  \033[31mFAIL\033[0m %s\n' "$1"
  FAILURES=$((FAILURES + 1))
  if [ -n "${TRACE:-}" ] && [ -f "$TRACE" ]; then tail -n 25 "$TRACE" | sed 's/^/    | /'; fi
}
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
# need is a check that the later checks depend on: when it fails, the test stops at once (cleanup runs), so that
# every later check does not wait out its own limit.
need() {
  check "$@"
  if [ "$FAILURES" -gt 0 ]; then echo "  Stopping: the setup of this scenario failed, so the later checks cannot pass."; exit 1; fi
}

# Helpers: send a test action to the app, and list the app's windows.
cat >"$WORK/act.swift" <<'SWIFT'
import Foundation
let testID = ProcessInfo.processInfo.environment["ZEUS_APP_TEST_ID"].map { "." + $0 } ?? ""
DistributedNotificationCenter.default().postNotificationName(Notification.Name("io.github.theo-henry.zeus.test" + testID),
    object: CommandLine.arguments[1], userInfo: nil, deliverImmediately: true)
SWIFT
cat >"$WORK/windows.swift" <<'SWIFT'
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
let pid = Int(CommandLine.arguments[1]) ?? -1
for w in list where (w[kCGWindowOwnerPID as String] as? Int) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
    print(w[kCGWindowNumber as String] ?? 0, w[kCGWindowName as String] ?? "")
}
SWIFT
# The quit Apple event that loginwindow sends to each app when macOS logs out.
cat >"$WORK/logout.swift" <<'SWIFT'
import Foundation
let target = NSAppleEventDescriptor(processIdentifier: pid_t(CommandLine.arguments[1])!)
let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
    targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
event.setParam(NSAppleEventDescriptor(enumCode: OSType(kAEReallyLogOut)), forKeyword: AEKeyword(kAEQuitReason))
do { _ = try event.sendEvent(options: [.noReply], timeout: 5) } catch { print("logout event not sent: \(error)") }
SWIFT
swiftc -O -o "$BIN/act" "$WORK/act.swift" 2>/dev/null
swiftc -O -o "$BIN/logout" "$WORK/logout.swift" 2>/dev/null
swiftc -O -o "$BIN/windows" "$WORK/windows.swift" 2>/dev/null

echo "Building the development app"
APP="$("$APP_DIR/dev-bundle.sh" 2>/dev/null | tail -1)"
EXE="$APP/Contents/MacOS/Zeus"

REAL_NODE="$(command -v node)"
APP_PID=""

cleanup() {
  { [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null; } || true
  # The vault scenario: its mounted vault and its keychain go before the work folder.
  if declare -F vault_cleanup >/dev/null; then vault_cleanup; fi
  if declare -F integrations_cleanup >/dev/null; then integrations_cleanup; fi
  { [ -n "${MODEL_SERVER_PID:-}" ] && kill "$MODEL_SERVER_PID" 2>/dev/null; } || true
  defaults delete "$PREFS_DOMAIN" >/dev/null 2>&1 || true
  # defaults delete can leave the empty settings file of the domain.
  rm -f "$HOME/Library/Preferences/$PREFS_DOMAIN.plist"
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# Sends a test action to this test's copy of the app only.
act() { "$BIN/act" "@$APP_PID $1"; }

shot() {
  [ -n "$SHOTS" ] || return 0
  sleep 0.8
  local id
  id="$("$BIN/windows" "$APP_PID" | awk 'NR == 1 {print $1}')"
  # A screenshot is evidence, not a check: a failed capture must not end the test.
  if [ -z "$id" ] || ! screencapture -x -o -l "$id" "$SHOTS/$1.png"; then
    echo "    (screenshot $1 not saved)"
  fi
  return 0
}

# wait_for <trace pattern> [seconds]
wait_for() {
  local pattern="$1" limit="${2:-60}" waited=0
  until grep -q -- "$pattern" "$TRACE" 2>/dev/null; do
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge $((limit * 2)) ]; then
      echo "    (timed out waiting for: $pattern)"
      return 1
    fi
  done
}

# wait_count <trace pattern> <count> [seconds]
wait_count() {
  local pattern="$1" count="$2" limit="${3:-60}" waited=0
  until [ "$(grep -c -- "$pattern" "$TRACE" 2>/dev/null || true)" -ge "$count" ]; do
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge $((limit * 2)) ]; then
      echo "    (timed out waiting for $count x: $pattern)"
      return 1
    fi
  done
}

stops() { grep -c " stop " "$STATE/sessions" 2>/dev/null || true; }

# wait_stops <count> [seconds]: waits until that many simulated zeus sessions have stopped.
wait_stops() {
  local waited=0 limit="${2:-20}"
  until [ "$(stops)" -ge "$1" ]; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt $((limit * 2)) ] || return 1
  done
}

# keyboard_has <text>: the selected tab writes where its keyboard is (chat or terminal) and its message box text
# into the trace, and the line has this text.
keyboard_has() {
  local before
  before="$(grep -c "test keyboard: " "$TRACE" || true)"
  act test-keyboard
  wait_count "test keyboard: " $((before + 1)) 10 >/dev/null && grep "test keyboard: " "$TRACE" | tail -1 | grep -qF -- "$1"
}

# pty_got <text>: the simulated zeus of a tab got this text as terminal input. Its terminal is in raw mode, as the
# terminal of zeus: the text comes in at once, without a line end.
pty_got() { grep -q "input [0-9a-f]*$(printf %s "$1" | xxd -p | tr -d '\n')" "$STATE/sessions"; }

# newest_page_loaded [seconds]: waits until the chat page of the newest session has loaded. A test action that runs
# in a chat page (a draft, a project pick, a Zeus Editor link) is lost while the page still loads.
# shellcheck disable=SC2120 # features.sh passes the seconds; ShellCheck checks each file alone.
newest_page_loaded() {
  local pid
  pid="$(grep -o "session [0-9]* started" "$TRACE" | tail -1 | awk '{print $2}')"
  [ -n "$pid" ] && wait_for "page loaded: http://127.0.0.1:[0-9]*/chat/$pid" "${1:-20}"
}

# sim_claude_pids: the simulated Claude Code process of each zeus session that started (payload/zeus.mjs).
sim_claude_pids() { awk '$2 == "claude" { print $3 }' "$STATE/sessions" | tr '\n' ' '; }

# newest_shell_file: the file with the background shell of the newest zeus session (payload/zeus.mjs, `!bg`).
newest_shell_file() { echo "$STATE/shell-$(awk '$2 == "start" { print $1 }' "$STATE/sessions" | tail -1)"; }

# wait_for_file <file> [seconds]: waits until the file is there.
wait_for_file() {
  local waited=0 limit="${2:-10}"
  until [ -s "$1" ]; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt $((limit * 2)) ] || return 1
  done
}

# wait_gone "<pid> ..." [seconds]: waits until none of these processes runs.
wait_gone() {
  local waited=0 limit="${2:-10}" pid alive
  while :; do
    alive=""
    for pid in $1; do kill -0 "$pid" 2>/dev/null && alive="$alive $pid"; done
    [ -z "$alive" ] && return 0
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge $((limit * 2)) ]; then
      echo "    (still running:$alive)"
      return 1
    fi
  done
}

# wait_starts <count>: waits until that many simulated zeus sessions have started.
wait_starts() {
  local waited=0
  until [ "$(grep -c " start " "$STATE/sessions" 2>/dev/null || true)" -ge "$1" ]; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 40 ] || return 1
  done
}

# start_app <name> [extra env...]
start_app() {
  local name="$1"
  SANDBOX="$WORK/$name/home"
  STATE="$WORK/$name/state"
  mkdir -p "$SANDBOX/Library/Keychains" "$STATE"
  : >"$SANDBOX/Library/Keychains/login.keychain-db"
  # A new Mac: no tools in the home folder, a login keychain, and the simulated tools before the system ones.
  printf 'export PATH="%s:/usr/bin:/bin:/usr/sbin:/sbin"\n' "$SIM_DIR/stubs" >"$SANDBOX/.zprofile"
  defaults delete "$PREFS_DOMAIN" >/dev/null 2>&1 || true
  launch_app "$@"
}

# launch_app <name> [extra env...]: starts the app again in the current simulated home folder.
launch_app() {
  local name="$1"
  shift
  TRACE="$WORK/$name/trace.log"
  mkdir -p "$WORK/$name"
  # ZEUS_APP_TEST_BACKGROUND: the app stays behind the other apps, so the test does not take the screen.
  env HOME="$SANDBOX" SHELL=/bin/zsh ZEUS_APP_TRACE="$TRACE" ZEUS_APP_TEST_BACKGROUND=1 \
    ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_SIM_REAL_NODE="$REAL_NODE" \
    ZEUS_SIM_INSTALLER="$REPO_DIR/install.sh" ZEUS_INSTALL_SYSTEM_CONDA_DIRS="" "$@" \
    "$EXE" >"$WORK/$name/app.out" 2>&1 &
  APP_PID=$!
}

stop_app() {
  act quit
  local waited=0
  while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 40 ]; do sleep 0.5; waited=$((waited + 1)); done
  if kill -0 "$APP_PID" 2>/dev/null; then fail "the app quits"; kill "$APP_PID"; else pass "the app quits"; fi
  APP_PID=""
  if [ -n "$SHOTS" ]; then cp "$TRACE" "$SHOTS/trace-$(basename "$(dirname "$TRACE")").log"; fi
}

# trace_count <text>: how often the trace has the text.
trace_count() { grep -c -- "$1" "$TRACE" 2>/dev/null || true; }

# notify_page: the chat page of the selected tab writes its window.zeusApp and its notify events into the trace.
notify_page() {
  local count
  count="$(trace_count "notify page:")"
  act test-notify-page
  wait_count "notify page:" "$((count + 1))" 5 >/dev/null && grep "notify page:" "$TRACE" | tail -1 | sed 's/.*notify page: //'
}

# shellcheck source=app/test/sim/eu.sh
source "$SIM_DIR/eu.sh"
# shellcheck source=app/test/sim/simple.sh
source "$SIM_DIR/simple.sh"
# shellcheck source=app/test/sim/vault.sh
source "$SIM_DIR/vault.sh"
# shellcheck source=app/test/sim/signin.sh
source "$SIM_DIR/signin.sh"
# shellcheck source=app/test/sim/quit.sh
source "$SIM_DIR/quit.sh"
# shellcheck source=app/test/sim/integrations.sh
source "$SIM_DIR/integrations.sh"
# shellcheck source=app/test/sim/share.sh
source "$SIM_DIR/share.sh"
# shellcheck source=app/test/sim/features.sh
source "$SIM_DIR/features.sh"
if [ "$PART" != main ]; then
  case "$PART" in
    eu) eu_scenario ;;
    eu-simple) eu_simple_scenario ;;
    vault) vault_scenario ;;
    signin) signin_scenario ;;
    quit) quit_scenario ;;
    integrations) integrations_scenario ;;
    share) share_scenario ;;
    features) features_scenario ;;
  esac
  echo
  if [ "$FAILURES" -eq 0 ]; then
    printf '\033[32mAll checks passed.\033[0m\n'
    exit 0
  fi
  printf '\033[31m%s checks failed.\033[0m\n' "$FAILURES"
  exit 1
fi

# For the full screen rounds of scenario 1: "locked" while the lock screen of this login session shows, else "open".
# CGSSessionScreenIsLocked is not in the CoreGraphics headers: macOS puts it in the session dictionary only while the
# screen is locked.
cat >"$WORK/screen.swift" <<'SWIFT'
import CoreGraphics
let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print((session["CGSSessionScreenIsLocked"] as? Bool) == true ? "locked" : "open")
SWIFT
swiftc -O -o "$BIN/screen" "$WORK/screen.swift" 2>/dev/null

echo
echo "Scenario 1: a new Mac, full setup, chat, close"
start_app new ZEUS_SIM_START_DELAY=2500
need "the setup window opens and checks this Mac" 'wait_for "setup ended: check=true code=0" 30'
todo="$(grep -c 'setup event: state [a-z-]* todo' "$TRACE" || true)"
need "the check finds 14 steps to do on a new Mac (got $todo)" '[ "$todo" = 14 ]'
# A new Mac has no Zeus Editor yet, so no EU profile with isolation: simple EU uses the plugins of Standard.
check "the EU plugins step is not needed on a new Mac (simple EU)" 'wait_for "setup event: state eu-plugins ok" 5'
shot 1-check

act setup-install
check "step 1 (xcode): the Xcode tools install (simulated system window)" 'wait_for "setup event: done xcode " 40'
check "step 2 (anaconda): the installer asks for the Anaconda license" 'wait_for "setup event: ask anaconda " 20'
shot 2-anaconda-license
act setup-answer-yes
check "step 2 (anaconda): Anaconda installs after Accept" 'wait_for "setup event: done anaconda " 30'
check "step 3 (gh): the GitHub CLI installs" 'wait_for "setup event: done gh " 30'
check "step 4 (github-login): the GitHub login starts" 'wait_for "setup event: running github-login " 10'
sleep 2
shot 3-github-code
act setup-enter
check "step 4 (github-login): the GitHub login completes after Open GitHub" 'wait_for "setup event: done github-login " 20'
check "step 5 (repo-access): access to the Zeus repos" 'wait_for "setup event: done repo-access " 20'
check "step 6 (node): Node.js installs" 'wait_for "setup event: done node " 60'
check "step 7 (claude): Claude Code installs" 'wait_for "setup event: done claude " 30'
check "step 8 (content-cli): content-cli installs" 'wait_for "setup event: done content-cli " 30'
check "step 9 (workspace): the Zeus workspace is cloned" 'wait_for "setup event: done workspace " 30'
check "step 10 (editor-plugin): the Zeus Editor plugin installs" 'wait_for "setup event: done editor-plugin " 30'
check "step 11 (zeus-command): the zeus command installs" 'wait_for "setup event: done zeus-command " 30'
check "step 12 (skill-plugins): the Zeus skill plugins install" 'wait_for "setup event: done skill-plugins " 90'
check "step 13 (claude-login): the Claude login starts" 'wait_for "setup event: running claude-login " 10'
sleep 1.5
shot 4-claude-login
check "step 13 (claude-login): the Claude login completes" 'wait_for "setup event: done claude-login " 30'
check "step 14 (gcloud): the Google Cloud CLI installs in ~/google-cloud-sdk" 'wait_for "setup event: done gcloud " 30 && [ -x "$SANDBOX/google-cloud-sdk/bin/gcloud" ]'
check "step 15 (eu-plugins): without an open EU vault, the EU plugins wait, and the setup writes nothing in ~/.zeus/eu" \
  'wait_for "setup event: skipped eu-plugins Zeus plugins of EU mode (EU vault not open)" 30 && [ ! -e "$SANDBOX/.zeus/eu" ] && [ ! -e "$SANDBOX/Code/zeus-eu" ]'
check "step 16 (google-sign-in): the installer asks for the Google sign-in of EU mode" 'wait_for "setup event: ask google-sign-in " 20'
shot 5-google-question
act setup-answer-yes
check "step 16 (google-sign-in): the installer asks if Google Cloud is set up with the Apolix email" 'wait_for "setup event: ask google-sign-in Did you already set up Google Cloud" 20'
shot 5-google-cloud-question
act setup-answer-yes
check "step 16 (google-sign-in): the Google sign-in runs, then the EU project becomes the quota project" \
  'wait_for "setup event: done google-sign-in Google sign-in (EU mode, sim@example.com)" 30 && grep -q "^auth application-default login$" "$STATE/gcloud.log" && grep -q "\"quota_project_id\": \"project-4bf0bacd-fec4-406b-a99\"" "$SANDBOX/.config/gcloud/application_default_credentials.json"'
check "the access check gets the token in files, never on the command line" 'grep -q ":testIamPermissions" "$STATE/curl.log" && ! grep -q "sim-access-token" "$STATE/curl.log"'
check "the setup finishes" 'wait_for "setup ended: check=false code=0" 20'
check "the run ends with end ok, and the app shows it as a finished setup" 'wait_for "setup event: end ok" 5 && wait_for "setup result: ok" 5'
check "each step has a result of this run: done or skipped" \
  'wait_for "setup states: " 5 && ! grep "setup states: " "$TRACE" | tail -1 | grep -qE "=(unknown|todo|always|running|failed|ok)( |$)"'
check "no line of the installer was refused" '! grep -q "setup event refused" "$TRACE"'
shot 5-finished
check "the installer wrote only into the simulated home folder" '[ -x "$SANDBOX/.local/bin/zeus" ] && [ -d "$SANDBOX/Code/zeus/.git" ]'
# The EU plugins step with an open vault (the EU vault scenario runs it in a real vault): ZEUS_INSTALL_TEST_EU_VAULT_OPEN.
eu_install() {
  env HOME="$SANDBOX" PATH="$SANDBOX/.local/bin:$SANDBOX/.local/node/bin:$SIM_DIR/stubs:/usr/bin:/bin" ZEUS_SIM_STATE="$STATE" \
    ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_INSTALL_APP=1 ZEUS_INSTALL_TEST_EU_VAULT_OPEN=1 "$@"
}
check "with an open EU vault, the step eu-plugins installs the Zeus plugins in the EU Claude Code folder" \
  'eu_install bash -c "ZEUS_INSTALL_SOURCED=1 source \"\$1\"; WORK_DIR=\"\$(mktemp -d)\"; run_install_step gcloud; run_install_step eu-plugins; run_install_step google-sign-in" _ "$REPO_DIR/install.sh" >"$WORK/eu-install.out" 2>&1 && grep -q "^@@zeus done eu-plugins Zeus plugins of EU mode" "$WORK/eu-install.out" && grep -q "zeus-editor@zeus-editor" "$SANDBOX/.zeus/eu/claude/plugins/installed_plugins.json" && grep -q "celonis-pql@celonis-pql" "$SANDBOX/.zeus/eu/claude/plugins/installed_plugins.json"'
check "the EU plugins are installed apart from the Standard plugins" '[ "$(ls "$STATE" | grep -c "^eu-plugin-")" = 4 ] && [ "$(ls "$STATE" | grep -c "^plugin-")" = 4 ]'
check "EU Claude Code starts without the first-start questions in the shared workspace ~/Code/zeus" \
  'python3 -c "import json,os,sys; c=json.load(open(sys.argv[1])); p=c[\"projects\"][os.path.realpath(sys.argv[2])]; sys.exit(0 if c[\"hasCompletedOnboarding\"] and p[\"hasTrustDialogAccepted\"] and p[\"hasClaudeMdExternalIncludesWarningShown\"] and not p[\"hasClaudeMdExternalIncludesApproved\"] and len(c[\"projects\"])==1 else 1)" "$SANDBOX/.zeus/eu/claude/.claude.json" "$SANDBOX/Code/zeus"'
check "the EU setup changes no shell profile" '! grep -qs "google-cloud-sdk\|zeus-eu\|CLOUDSDK\|CLAUDE_CONFIG_DIR\|\.zeus/eu" "$SANDBOX/.zprofile" "$SANDBOX/.zshrc" "$SANDBOX/.bash_profile" "$SANDBOX/.bashrc"'
check "install.sh --check then finds the EU steps done" \
  '[ "$(eu_install bash "$REPO_DIR/install.sh" --check 2>&1 | grep -cE "@@zeus state (gcloud|eu-plugins|google-sign-in) ok")" = 3 ]'
check "install.sh --check without an open vault says that the EU plugins step waits" \
  'env HOME="$SANDBOX" PATH="$SANDBOX/.local/bin:$SANDBOX/.local/node/bin:$SIM_DIR/stubs:/usr/bin:/bin" ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_INSTALL_APP=1 bash "$REPO_DIR/install.sh" --check >"$WORK/check-locked.out" 2>&1; grep -q "@@zeus state eu-plugins always" "$WORK/check-locked.out"'

act setup-start
if [ -n "$SHOTS" ]; then
  sleep 0.3
  shot 6-startup
  video_id="$("$BIN/windows" "$APP_PID" | awk 'NR == 1 {print $1}')"
  [ -z "$video_id" ] || { rm -f "$SHOTS/startup.mov"; screencapture -x -v -V 4 -l "$video_id" "$SHOTS/startup.mov" || echo "    (startup video not saved)"; }
fi
check "Start Zeus starts a hidden zeus session" 'wait_for "state: running(" 30'
check "the chat page loads in the app window" 'wait_for "page loaded: http://127.0.0.1" 20'
check "the first chat gets the globe hand-over" 'wait_for "hand-over: globe moves to" 10'
check "zeus runs in ~/Code/zeus with --no-open" 'grep -q "\"--no-open\"" "$STATE/zeus-started" && grep -q "/Code/zeus\"" "$STATE/zeus-started"'
shot 6-chat
# Unsent text is not a task (TabWork): the tab closes at once, without a question or a banner.
act test-draft
sleep 0.5
act close-chat
check "a tab with unsent text and no task closes at once" 'wait_for "state: ended" 20 && ! grep -q "close asks" "$TRACE"'
check "zeus got SIGTERM" '[ "$(cat "$STATE/zeus-stopped" 2>/dev/null)" = SIGTERM ]'
check "its simulated Claude Code stops with it" 'wait_gone "$(sim_claude_pids)"'

# New tabs must own different PTYs; terminal input must reach only the selected PTY.
# Each simulated zeus takes 2.5 s to start (ZEUS_SIM_START_DELAY), and longer on a busy Mac: the checks wait for it.
act test-cmd-t
wait_count "hand-over: at once" 1 30 >/dev/null || true
act test-cmd-t
check "each new tab starts a separate PTY" 'wait_starts 3 && [ "$(grep -c " start " "$STATE/sessions")" = 3 ]'
check "later tabs come in at once, without the globe hand-over" 'wait_count "hand-over: at once" 2 30 && [ "$(grep -c "hand-over: at once" "$TRACE")" = 2 ] && [ "$(grep -c "hand-over: globe moves" "$TRACE")" = 1 ]'

# Activity comes through the real WebKit streams and appears only on the originating tab.
activity_pid="$(awk '$2 == "start" {pid = $1} END {print pid}' "$STATE/sessions")"
activity_stream() {
  local waited=0
  until grep -q "^$activity_pid activity-stream $1$" "$STATE/sessions"; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 20 ] || return 1
  done
}
need "the chat activity stream is open" 'activity_stream chat'
activity_port="$(awk -v pid="$activity_pid" '$1 == pid && $2 == "activity-port" {print $3}' "$STATE/sessions")"
activity_event() { curl -fsS --max-time 5 --data "$1" "http://127.0.0.1:$activity_port/activity" >/dev/null; }
marked_tabs() {
  local count
  count="$(grep -c ' marked tabs:' "$TRACE" || true)"
  act test-tab-activity
  wait_count ' marked tabs:' "$((count + 1))" 5 >/dev/null && grep ' marked tabs:' "$TRACE" | tail -1 | sed 's/.* marked tabs: //'
}
# marked_tabs_are <marks>: the tabs that show a mark, "[<index>:<mark>]" ("done", "question~pulse", "background").
# The page reports the end of a turn 0.4 s later (it waits for the status of a background shell): a check waits up to 3 s.
marked_tabs_are() {
  local tries=0
  until [ "$(marked_tabs)" = "$1" ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 6 ] || { echo "    (marked tabs: $(marked_tabs), expected $1)"; return 1; }
    sleep 0.5
  done
}
# select_tab <n>: shows tab n and waits until it shows, so that the next page event comes after the switch.
select_tab() {
  local count
  act "test-select-tab:$1"
  count="$(trace_count "selected tab:")"
  act test-selected-tab
  wait_count "selected tab:" "$((count + 1))" 5 >/dev/null && [ "$(grep "selected tab:" "$TRACE" | tail -1 | sed 's/.*selected tab: //')" = "$1" ]
}
activity_session="$(awk -v pid="$activity_pid" '$1 == pid && $2 == "session" {print $3}' "$STATE/sessions")"
chat_turn_event() {
  activity_event "{\"type\":\"conversation\",\"data\":{\"session_id\":\"$activity_session\",\"state\":{\"turnOpen\":$1}}}"
}
act test-select-tab:0
chat_turn_event true
check "a turn in progress leaves the second tab unmarked" 'sleep 0.5 && marked_tabs_are "[]"'
chat_turn_event false
check "a completed turn marks the unselected tab with the pink dot" 'marked_tabs_are "[1:done]"'
check "the first banner asks macOS for the banner permission" 'wait_for "notify: banner permission asked" 5'
check "the done mark plays the Zeus chime at 50 and shows the done banner" \
  'wait_for "notify: alert done tab=" 5 && wait_for "notify: sound zeus-chime volume=50" 5 && wait_for "notify: banner .* | Zeus finished$" 5'
shot 8-tab-activity
chat_turn_event true
chat_turn_event false
check "a second reply keeps the dot, without a second alert" 'sleep 1 && marked_tabs_are "[1:done]" && [ "$(trace_count "notify: alert")" = 1 ]'
act test-select-tab:1
check "selecting the marked tab clears its marker" 'marked_tabs_are "[]"'

activity_event '{"type":"question","data":{"id":"selected","kind":"question"}}'
sleep 0.5
check "a question on the selected tab leaves it unmarked" 'marked_tabs_are "[]"'
act test-select-tab:0
check "leaving the tab does not bring back activity seen while selected" 'marked_tabs_are "[]"'
activity_event '{"type":"question","data":{"id":"question","kind":"question"}}'
check "a new question marks the unselected tab with the pulsing dot" 'marked_tabs_are "[1:question~pulse]"'
check "the question mark shows the question banner" 'wait_for "notify: banner .* | Zeus has a question$" 5'
shot 8-tab-question
act test-select-tab:1
check "selecting the tab clears the question marker" 'marked_tabs_are "[]"'
act test-select-tab:0
activity_event '{"type":"question","data":{"id":"permission","kind":"permission"}}'
check "a permission prompt marks the unselected tab" 'marked_tabs_are "[1:question~pulse]"'
act test-select-tab:1
check "selecting the tab clears the permission marker" 'marked_tabs_are "[]"'

act test-select-tab:0
activity_event '{"type":"wireframe","data":{"url":"/session/wireframe"}}'
need "the embedded editor activity stream is open" 'activity_stream editor'
check "the editor transcript on open leaves the tab unmarked" 'marked_tabs_are "[]"'
activity_event '{"editor":true,"type":"chat-sync","data":{"chat_revision":1,"chat":[{"role":"agent","at":"2026-11-16T00:01:00Z","text":"A new editor reply"}]}}'
check "a new wireframe reply marks its unselected chat tab" 'marked_tabs_are "[1:done]"'
shot 8-tab-activity-wireframe
act test-select-tab:1
check "selecting the tab clears the wireframe marker" 'marked_tabs_are "[]"'
act test-select-tab:0
activity_event '{"editor":true,"type":"chat-sync","data":{"chat_revision":2,"chat":[{"role":"agent","at":"2026-11-16T00:01:00Z","text":"A new editor reply","usage":{"output_tokens":24}}]}}'
check "updating usage on the same wireframe reply leaves the tab unmarked" 'sleep 0.5 && marked_tabs_are "[]"'
act test-select-tab:1

# A turn that ends while a background shell still runs (Claude Code's status "shell"): the hollow ring, which fills into
# the dot when the shell ends.
launcher_event() {
  activity_event "{\"type\":\"launcher\",\"data\":{\"bound\":\"$activity_session\",\"status\":\"$1\"}}"
}
launcher_event busy
select_tab 0
alerts="$(trace_count "notify: alert")"
chat_turn_event true
chat_turn_event false
launcher_event shell
check "a turn that ends with a background shell marks the tab with the ring" 'marked_tabs_are "[1:background]"'
check "the ring has the background banner" \
  'wait_for "notify: banner .* | Zeus finished - a background task is still running$" 5 && [ "$(trace_count "notify: alert")" = $((alerts + 1)) ]'
shot 8-tab-background
launcher_event idle
check "the end of the background shell fills the ring into the dot, without a second alert" \
  'marked_tabs_are "[1:done]" && sleep 0.5 && [ "$(trace_count "notify: alert")" = $((alerts + 1)) ]'
# The launcher status comes first: the ring at once, and the transcript changes nothing.
launcher_event busy
sleep 0.5
select_tab 1
select_tab 0
alerts="$(trace_count "notify: alert")"
launcher_event shell
chat_turn_event true
chat_turn_event false
check "a background status before the end of the transcript turn gives one ring and one alert" \
  'sleep 1 && marked_tabs_are "[1:background]" && [ "$(trace_count "notify: alert background")" -ge 2 ] && [ "$(trace_count "notify: alert")" = $((alerts + 1)) ]'
launcher_event idle

# A click on a banner brings Zeus to the front with the tab of the banner.
activity_event '{"type":"question","data":{"id":"banner","kind":"question"}}'
marked_tabs_are "[1:question~pulse]" >/dev/null || true
act test-banner-click:1
check "a banner click selects the tab of the banner" 'wait_for "notify: open tab $activity_pid " 5 && marked_tabs_are "[]"'
act test-selected-tab
check "the tab of the banner is the selected tab" 'wait_for "selected tab: 1" 5'

notify_last() { notify_page | python3 -c 'import json,sys; page=json.load(sys.stdin); print(json.dumps(page["events"][-1], sort_keys=True))'; }
# notify_last_has <pattern> [seconds]: the answer of the app reaches the page after the post, so read the page again
# until its last notify event matches.
notify_last_has() {
  local pattern="$1" limit="${2:-5}" waited=0
  until notify_last 2>/dev/null | grep -q -- "$pattern"; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -ge $((limit * 2)) ] && return 1
  done
  return 0
}
check "every Zeus page has window.zeusApp.notify" 'notify_page | grep -q "\"notify\":{\"version\":1}"'
act 'test-post:{"type":"notify-settings"}'
check "notify-settings answers with the defaults, the sounds, and the banner permission" \
  'notify_last_has "\"bannerPermission\": \"granted\", \"macSound\": \"on\", \"settings\": {\"banners\": true, \"enabled\": true, \"sound\": true, \"soundId\": \"zeus-chime\", \"volume\": 50, \"when\": \"unseen\"}, \"sounds\": \[{\"id\": \"zeus-chime\", \"label\": \"Zeus chime\"}, {\"id\": \"glass\", \"label\": \"Glass\"}"'
act 'test-post:{"type":"notify-settings-set","soundId":"tink","volume":20,"when":"always"}'
check "notify-settings-set saves a subset of the settings" \
  'notify_last_has "\"soundId\": \"tink\", \"volume\": 20, \"when\": \"always\"" && [ "$(defaults read "$PREFS_DOMAIN" notifySoundID)" = tink ]'
act 'test-post:{"type":"notify-settings-set","volume":101,"soundId":"Basso"}'
check "values that are not valid change nothing and the sender gets an error" \
  'notify_last_has "\"error\": \"Not a valid value: soundId, volume.\".*\"soundId\": \"tink\", \"volume\": 20"'
act 'test-post:{"type":"notify-sound-preview","soundId":"glass","volume":70}'
check "notify-sound-preview plays the sound once at its volume" 'wait_for "notify: sound glass volume=70" 5'
select_tab 0
# Alerts play at most one sound per second: the alert of the banner test must not hide this sound.
sleep 1
activity_event '{"type":"question","data":{"id":"settings","kind":"question"}}'
check "the alert uses the sound and the volume of the settings" 'wait_for "notify: sound tink volume=20" 5'
select_tab 1
act 'test-post:{"type":"notify-settings-set","sound":false,"banners":false}'
select_tab 0
alerts="$(trace_count "notify: alert")"
sounds="$(trace_count "notify: sound")"
banners="$(trace_count "notify: banner .* | ")"
activity_event '{"type":"question","data":{"id":"quiet","kind":"question"}}'
check "with sound and banners off, the dot still shows, without a sound or a banner" \
  'marked_tabs_are "[1:question~pulse]" && wait_count "notify: alert" $((alerts + 1)) 5 && sleep 0.5 && [ "$(trace_count "notify: sound")" = "$sounds" ] && [ "$(trace_count "notify: banner .* | ")" = "$banners" ]'
act 'test-post:{"type":"notify-settings-set","enabled":false}'
check "turning the notifications off clears the marks" 'marked_tabs_are "[]"'
select_tab 1
select_tab 0
activity_event '{"type":"question","data":{"id":"off","kind":"question"}}'
check "with the notifications off, nothing shows" 'sleep 1 && marked_tabs_are "[]" && [ "$(trace_count "notify: alert")" = $((alerts + 1)) ]'
act 'test-post:{"type":"notify-settings-set","enabled":true,"sound":true,"banners":true,"when":"unseen","soundId":"zeus-chime","volume":50}'
select_tab 1


# Tab names: the project of the chat, until the user renames the tab. The app does not keep them.
check "a new tab without a project is named Project" 'grep "tab selected: " "$TRACE" | tail -1 | grep -q " Project$"'
{ newest_page_loaded >/dev/null && sleep 1; } || true
act test-pick-project:Solvias
check "a project picked in the chat names the tab" 'wait_for "tab name: Solvias project=Solvias custom=-" 10'
act test-rename-open
shot 8-tab-names
act "test-rename-save:Solvias QA"
check "a renamed tab shows the new name" 'wait_for "tab name: Solvias QA project=Solvias custom=Solvias QA" 10'
act test-pick-project:Vicat
check "a renamed tab keeps its name when the project changes" 'wait_for "tab name: Solvias QA project=Vicat custom=Solvias QA" 10'
act test-rename-open
act test-rename-save:
check "an empty name gives the tab the project name again" 'wait_for "tab name: Vicat project=Vicat custom=-" 10'
act "test-pick-project:No project"
check "a tab without a project is named Project again" 'wait_for "tab name: Project project=- custom=-" 10'
# "Go to the chat" in Zeus Editor: the chat page posts "chat-focus", and its tab (here the first, not selected) comes to the front.
# A banner click before this also brought a tab to the front: the check waits for a new line.
focused="$(trace_count "chat focused: ")"
act test-chat-focus
check "chat-focus brings the tab of that chat to the front" 'wait_count "chat focused: " $((focused + 1)) 10 && pid="$(grep "chat focused: " "$TRACE" | tail -1 | awk "{print \$4}")" && grep "tab selected: " "$TRACE" | tail -1 | grep -q "tab selected: $pid "'
check "chat-focus puts the keyboard in the chat page" 'grep "chat focused: " "$TRACE" | tail -1 | grep -q "page-has-keyboard=true"'
act test-cmd-j
check "the per-tab terminal opens" 'wait_for "terminal visible: .* true" 10'
# "show-terminal" from the chat page: a closed terminal opens with the keyboard in it, and a second post keeps it open.
check "every Zeus page has window.zeusApp.terminal" 'notify_page | grep -q "\"terminal\":{\"version\":1}"'
act test-cmd-j
check "Cmd+J hides the terminal before show-terminal" 'wait_for "terminal visible: .* false" 10'
shown="$(trace_count "terminal shown: ")"
act test-show-terminal
check "show-terminal opens a hidden terminal" 'wait_count "terminal shown: " $((shown + 1)) 10 && grep "terminal shown: " "$TRACE" | tail -1 | grep -q "visible=true"'
check "show-terminal gives the keyboard to the terminal" 'keyboard_has " terminal message="'
shot 8-show-terminal
act test-show-terminal
check "a second show-terminal keeps the terminal open" 'wait_count "terminal shown: " $((shown + 2)) 10 && grep "terminal shown: " "$TRACE" | tail -1 | grep -q "visible=true"'
act test-show-terminal:background
check "show-terminal from a tab that is not in view does not take the keyboard" 'wait_count "terminal shown: " $((shown + 3)) 10 && keyboard_has " terminal message="'
# That tab shows its terminal, with the keyboard in it, when the user opens it.
act test-next-tab
check "the tab that asked for its terminal shows it with the keyboard when the user opens it" \
  'bg="$(grep "terminal shown: " "$TRACE" | tail -1 | awk "{print \$4}")" && keyboard_has "test keyboard: $bg terminal message="'
shot 8-show-terminal-background-tab
act test-next-tab
act test-terminal-input
sleep 1
# The simulated zeus reads its terminal in raw mode, as zeus does: Enter comes in as \r.
check "xterm input reaches the live PTY" 'grep -q "input 7465726d696e616c2d746573740d" "$STATE/sessions"'
shot 8-terminal-tabs
# A paste goes where the user clicked. The test app is behind the other apps, so each click here is the click that
# only brings the window to the front, which the page does not get: that click must still move the keyboard.
check "Cmd+J gives the keyboard to the terminal" 'keyboard_has " terminal message="'
act "test-pasteboard:Paste line one\nPaste line two"
act test-click-chat
check "a click in the chat box takes the keyboard from the open terminal" 'wait_for "keyboard: .* chat (click)" 10'
act test-paste
check "a multi-line paste goes into the chat box" 'sleep 0.5 && keyboard_has " chat message=\"Paste line one\nPaste line two\""'
check "the paste in the chat box does not reach the terminal" 'sleep 0.5 && ! pty_got "Paste line"'
act test-clear
act "test-pasteboard:One line paste"
act test-paste
check "a one-line paste goes into the chat box" 'sleep 0.5 && keyboard_has " chat message=\"One line paste\""'
act test-clear
act "test-pasteboard:Terminal paste\n"
act test-click-terminal
check "a click in the terminal gives it the keyboard" 'wait_for "keyboard: .* terminal (click)" 10'
act test-paste
check "a paste in the terminal reaches its PTY, not the chat box" 'sleep 1 && pty_got "Terminal paste" && keyboard_has " terminal message=\"\""'
act test-pasteboard-restore
# Another tab, then back: the keyboard goes back to the part that had it, not to the terminal only because it is open.
act test-next-tab
act test-next-tab
check "a tab that shows again gives the keyboard back to its terminal" 'keyboard_has " terminal message="'
act test-click-chat
check "the click in the chat box moves the keyboard back" 'wait_count "keyboard: .* chat (click)" 2 10'
act test-next-tab
act test-next-tab
check "a tab that shows again with its terminal open gives the keyboard back to its chat" 'keyboard_has " chat message="'
# Full screen, twice: the tabs move to the left edge, where the window buttons were, and the bar of the title bar and
# toolbar hides with the menu bar. A bar that always shows covers the tabs (white under a light page).
# Full screen needs its own Space: the window comes in front for these few seconds.
# The toolbar value comes from the place of the bar window that macOS makes for full screen, not from the presentation
# options of Zeus: they read empty while another app is active, and on macOS 27 the app that was active (for example,
# the terminal that runs the test) keeps or takes back the activation during these seconds. The place of the bar stays
# when another app becomes active.
layout_has() {
  local before
  before="$(grep -c "window layout: " "$TRACE" || true)"
  act test-window-layout
  wait_count "window layout: " $((before + 1)) 10 >/dev/null && grep "window layout: " "$TRACE" | tail -1 | grep -qF -- "$1"
}
# The window buttons end at a different place on each macOS version (CI: 86, macOS 27: 80), so the test keeps the
# place of the first tab before full screen and checks that it comes back.
act test-window-layout
wait_for "window layout: " 10 || true
normal_tab="$(grep "window layout: " "$TRACE" | tail -1 | sed -n 's/.*fullScreen=false firstTab=\([0-9]*\) toolbar=-.*/\1/p' || true)"
check "before full screen, the tabs start after the window buttons (at $normal_tab)" '[ -n "$normal_tab" ] && [ "$normal_tab" -gt 60 ]'
# Behind a locked screen (for example, a local test run at night), macOS does not enter full screen: the window stays
# as it is (fullScreen=false), so the checks would fail for the lock, not for Zeus. Locally, a round that starts behind
# the lock does not run, and says why. A green Tests check must include all four checks, so on a GitHub Actions runner
# (also the self-hosted Mac of CI_RUNS_ON) a locked screen fails them, with the fix.
for round in 1 2; do
  if [ "$("$BIN/screen")" = locked ]; then
    for name in "full screen ($round): the tabs start at the left edge and the toolbar bar hides" \
      "after full screen ($round): the tabs start after the window buttons again"; do
      if [ "${GITHUB_ACTIONS:-}" = true ]; then
        fail "$name (the screen of this CI runner is locked: CI needs these checks, so unlock its login session)"
      else
        skip "$name" "the screen is locked"
      fi
    done
    continue
  fi
  act test-full-screen
  check "full screen ($round): the tabs start at the left edge and the toolbar bar hides" \
    'sleep 3 && layout_has "fullScreen=true firstTab=12 toolbar=auto-hide"'
  shot "9-full-screen-$round"
  act test-full-screen
  check "after full screen ($round): the tabs start after the window buttons again" 'sleep 3 && layout_has "fullScreen=false firstTab=$normal_tab toolbar=-"'
done
# A running turn is a Claude task: Cmd+W asks first (Close or Cancel). Cancel keeps the tab and its turn.
act test-draft
sleep 0.3
act test-send
sleep 0.3
act test-cmd-w
check "Cmd+W on a tab with a running turn asks first, for a Claude task" 'wait_for "close asks: [0-9]* claude$" 10'
shot 9-close-question
sleep 0.5
act test-alert:1
check "Cancel keeps the tab" 'wait_for "close cancelled:" 10 && sleep 0.5 && [ "$(stops)" = 1 ]'
check "the turn of the kept tab completes" 'sleep 4 && grep -q "reply Test chat turn" "$STATE/sessions"'
act test-cmd-w
check "after the turn, Cmd+W closes the idle tab at once" 'wait_stops 2 && [ "$(grep -c "close asks" "$TRACE")" = 1 ]'
check "closing one tab preserves the other PTY" '[ "$(stops)" = 2 ]'
act close-chat
check "an idle tab closes its PTY" 'wait_stops 3 && [ "$(stops)" = 3 ]'

# A chat page that cannot answer the close check of the page (an editor plugin older than the app) closes at once:
# the close asks only the launcher about tasks.
touch "$STATE/no-close-state"
act test-cmd-t
check "a tab with an older editor plugin starts" 'wait_starts 4'
rm -f "$STATE/no-close-state"
check "its chat page opens" 'wait_count "state: running(" 4 20 && newest_page_loaded && sleep 1'
act close-chat
check "a tab with an older editor plugin and no task closes at once" 'wait_count "state: ended" 4 10 && [ "$(stops)" = 4 ]'

# Close stops a running turn and a background shell at once. The turn is long, so that it still runs then.
touch "$STATE/long-turn"
act test-cmd-t
check "a new tab opens" 'wait_count "state: running(" 5 20 && newest_page_loaded && sleep 1'
rm -f "$STATE/long-turn"
act "test-terminal-type:!bg"$'\r'
check "the tab starts a background shell" 'wait_for_file "$(newest_shell_file)" 10'
act test-draft
sleep 0.3
act test-send
sleep 0.3
act test-cmd-w
# While a turn runs, Claude Code reports `busy` also with a background shell: the question names the Claude task.
check "the close question names the Claude task" 'wait_for "close asks: [0-9]* claude$" 10'
shot 11-close-tasks
shell_pid="$(cat "$(newest_shell_file)")"
sleep 0.5
act test-alert:0
check "Close stops the busy tab before its turn ends" 'wait_count "state: ended" 5 10 && [ "$(stops)" = 5 ] && [ "$(grep -c " reply " "$STATE/sessions")" = 1 ]'
check "Close stops its Claude Code and its background shell at once" 'grep -q "stops its tasks" "$TRACE" && wait_gone "$shell_pid $(sim_claude_pids)" 3'

# The red close button of the window quits the app: the quit question names the tab with a background shell only,
# and Quit stops every session, shell, and Claude Code, and the app quits.
act test-cmd-t
{ wait_starts 6 && newest_page_loaded >/dev/null; } || true
act "test-terminal-type:!bg"$'\r'
check "a tab starts a background shell" 'wait_for_file "$(newest_shell_file)" 10'
shell_pid="$(cat "$(newest_shell_file)")"
act test-cmd-t
{ wait_starts 7 && newest_page_loaded >/dev/null; } || true
sleep 1
act test-window-close-button
check "the red close button asks to quit, for the terminal task of one tab only" 'wait_for "quit asks: [0-9]*=terminal$" 10'
shot 11-red-button-quit-question
sleep 0.5
act test-alert:0
waited=0
while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 20 ]; do sleep 0.5; waited=$((waited + 1)); done
check "Quit quits the app at once" '! kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 8 ]'
kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
APP_PID=""
check "quit stops every remaining PTY" '[ "$(stops)" = 7 ]'
check "no background shell or Claude Code is left" 'wait_gone "$shell_pid $(sim_claude_pids)" 3'

echo
echo "Scenario 2: a cancelled logout, then a quit and a logout while one tab has a draft and one tab runs a turn"
defaults write "$PREFS_DOMAIN" setupDone -bool true
# The banner permission of Zeus 0.1.17 and earlier: banners only, so macOS shows no sound setting for Zeus.
launch_app logout ZEUS_APP_TEST_BANNER_PERMISSION=granted ZEUS_APP_TEST_MAC_SOUND=not-supported
check "the app opens a chat at once after the setup" 'wait_for "page loaded: http://127.0.0.1" 30'
check "with a banner permission that has no sound setting, the app asks macOS again with the sound" \
  '[ "$(trace_count "notify: sound permission asked")" = 1 ]'
check "macOS then adds Play sound for notification, off" 'wait_for "notify: mac sound off" 5'
act test-draft
# The turn of the second tab is long, so that it is still busy when the quit checks the tabs (a 3 s turn can end
# before the close check of a slow run reaches it).
touch "$STATE/long-turn"
act test-cmd-t
check "a second tab opens" 'wait_count "state: running(" 2 20 && newest_page_loaded && sleep 1'
# Play sound for notification is off in macOS: a question in the first tab, which is not selected, marks it and shows
# the banner without the sound; the preview of the settings still plays.
off_pid="$(awk '$2 == "start" {print $1}' "$STATE/sessions" | tail -2 | head -1)"
off_stream() { grep -q "^$off_pid activity-stream chat$" "$STATE/sessions"; }
check "the activity stream of the first tab is open" 'waited=0; until off_stream || [ "$waited" -ge 20 ]; do sleep 0.5; waited=$((waited + 1)); done; off_stream'
off_port="$(awk -v pid="$off_pid" '$1 == pid && $2 == "activity-port" {print $3}' "$STATE/sessions")"
curl -fsS --max-time 5 --data '{"type":"question","data":{"id":"mac-off","kind":"question"}}' "http://127.0.0.1:$off_port/activity" >/dev/null || true
check "with the sound of macOS off, an alert shows the banner and plays no sound" \
  'wait_for "notify: alert question tab=.* sound=off-in-mac banner=on" 5 && wait_for "notify: banner .* | Zeus has a question$" 5 && [ "$(trace_count "notify: sound [a-z-]* volume=")" = 0 ]'
act 'test-post:{"type":"notify-settings"}'
check "the pages get macSound off" 'notify_last_has "\"macSound\": \"off\""'
act 'test-post:{"type":"notify-sound-preview","soundId":"glass","volume":70}'
check "with the sound of macOS off, the preview still plays" 'wait_for "notify: sound glass volume=70" 5'
rm -f "$STATE/long-turn"
act test-draft
sleep 0.3
act test-send
sleep 0.5
# A logout that another app cancels: macOS warns of the power off, but no quit follows.
act test-power-off
check "a power-off warning alone stops nothing" 'wait_for "macOS powers off" 10 && sleep 1 && [ "$(stops)" = 7 ]'
act quit
check "a later quit asks about the tab with the running turn only, not about the draft" \
  'wait_for "quit asks: " 10 && grep "quit asks: " "$TRACE" | tail -1 | grep -q "quit asks: [0-9]*=claude$"'
shot 12-quit-question
# A real logout: macOS first warns of the power off, then sends the quit event.
logout_start=$(date +%s)
act test-power-off
"$BIN/logout" "$APP_PID"
waited=0
while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 0.5; waited=$((waited + 1)); done
logout_time=$(($(date +%s) - logout_start))
kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
APP_PID=""
if [ -n "$SHOTS" ]; then cp "$TRACE" "$SHOTS/trace-logout.log"; fi
check "a logout during the quit question ends the quit within 12 s (took $logout_time s)" '[ "$logout_time" -le 12 ]'
check "the logout stops every PTY" '[ "$(stops)" = 9 ]'

# A logout quit event while a user quit still waits for a task check that the launcher does not answer (up to 2 s), and
# zeus takes 4 s to stop: the app asks nothing, also after the check ends.
touch "$STATE/hung-launcher-state"
# Notifications of Zeus are off in macOS (a denied banner permission): an alert plays no sound and shows no banner; the
# preview of the settings still plays.
launch_app logout-event ZEUS_SIM_STOP_DELAY=4000 ZEUS_APP_TEST_BANNER_PERMISSION=denied
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT'
rm -f "$STATE/hung-launcher-state"
denied_pid="$(awk '$2 == "start" {pid = $1} END {print pid}' "$STATE/sessions")"
denied_stream() { grep -q "^$denied_pid activity-stream chat$" "$STATE/sessions"; }
check "the activity stream of the tab is open" 'waited=0; until denied_stream || [ "$waited" -ge 20 ]; do sleep 0.5; waited=$((waited + 1)); done; denied_stream'
denied_port="$(awk -v pid="$denied_pid" '$1 == pid && $2 == "activity-port" {print $3}' "$STATE/sessions")"
curl -fsS --max-time 5 --data '{"type":"question","data":{"id":"denied","kind":"question"}}' "http://127.0.0.1:$denied_port/activity" >/dev/null || true
check "with the notifications of Zeus off in macOS, an alert plays no sound" \
  'wait_for "notify: alert question tab=.* sound=off-in-mac banner=on" 5 && sleep 0.5 && [ "$(trace_count "notify: sound [a-z-]* volume=")" = 0 ] && [ "$(trace_count "notify: banner .* | ")" = 0 ]'
act 'test-post:{"type":"notify-sound-preview","soundId":"glass","volume":70}'
check "with the notifications of Zeus off in macOS, the preview still plays" 'wait_for "notify: sound glass volume=70" 5'
act quit
sleep 0.5
logout_start=$(date +%s)
"$BIN/logout" "$APP_PID"
waited=0
while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 0.5; waited=$((waited + 1)); done
logout_time=$(($(date +%s) - logout_start))
kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
APP_PID=""
if [ -n "$SHOTS" ]; then cp "$TRACE" "$SHOTS/trace-logout-event.log"; fi
check "the quit event of a logout ends the app within 12 s (took $logout_time s)" '[ "$logout_time" -le 12 ]'
check "the quit event of a logout asks nothing" 'grep -q "quit by macOS" "$TRACE" && ! grep -q "quit asks" "$TRACE"'
check "the quit event of a logout stops the PTY" '[ "$(stops)" = 10 ]'

echo
echo "Scenario 2b: the install line closes an open app that has unsent text"
# install-app.sh closes an open app before it replaces it (quit_zeus_app in install.sh). Its quit request must
# reach the app's own quit check, so that a tab with unsent text asks first and nothing is lost.
# The app runs as Zeus.app, as in the Applications folder.
mkdir -p "$WORK/apps"
ditto "$APP" "$WORK/apps/Zeus.app"
DEV_EXE="$EXE"
EXE="$WORK/apps/Zeus.app/Contents/MacOS/Zeus"
touch "$STATE/long-turn"
launch_app install-quit
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
rm -f "$STATE/long-turn"
act test-draft
sleep 0.3
act test-send
sleep 0.5
(
  export ZEUS_INSTALL_SOURCED=1
  # shellcheck source=install.sh
  source "$REPO_DIR/install.sh"
  quit_zeus_app "$WORK/apps"
) >"$WORK/install-quit/out" 2>&1 &
QUIT_PID=$!
check "the quit of the install line asks about the running turn, as the app's own quit does" \
  'wait_for "quit asks: [0-9]*=claude$" 10'
check "the app stays open and the install line waits while the app asks" 'sleep 2 && kill -0 "$APP_PID" && kill -0 "$QUIT_PID"'
kill "$QUIT_PID" 2>/dev/null || true
wait "$QUIT_PID" 2>/dev/null || true
# A logout ends the quit question and the app.
act test-power-off
"$BIN/logout" "$APP_PID"
waited=0
while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 0.5; waited=$((waited + 1)); done
check "a logout then ends the app" '! kill -0 "$APP_PID" 2>/dev/null'
kill -0 "$APP_PID" 2>/dev/null && kill "$APP_PID"
APP_PID=""
EXE="$DEV_EXE"

echo
if [ "$SKIPPED" -gt 0 ]; then printf '\033[33m%s checks did not run (SKIP above).\033[0m\n' "$SKIPPED"; fi
if [ "$FAILURES" -eq 0 ] && [ "$SKIPPED" -gt 0 ]; then
  printf '\033[32mAll checks that ran passed.\033[0m\n'
elif [ "$FAILURES" -eq 0 ]; then
  printf '\033[32mAll checks passed.\033[0m\n'
else
  printf '\033[31m%s checks failed.\033[0m\n' "$FAILURES"
  exit 1
fi
