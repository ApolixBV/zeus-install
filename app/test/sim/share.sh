# Shared files scenario of the app on a simulated Mac (app/test/sim/run.sh --share). Sourced by run.sh: it uses its helpers
# (act, check, need, wait_for, launch_app, stop_app, ...), eu_sandbox of eu.sh and the vault helpers of vault.sh.
# Shared files replace the live EU vault and the handover once Zeus and Zeus Editor are the compatible pair and the app was restarted.
# The vault is a real encrypted disk image in the simulated home folder; its key is in a keychain file of the test, and the test
# answers Touch ID (ZEUS_APP_TEST_VAULT_AUTH). The simulated zeus.py (payload/zeus_handoff.py) answers `version` and the legacy
# review like the real Zeus. With ZEUS_TEST_ZEUS_REPO (a checkout of the private zeus repo) the real file_trust.py of Zeus also
# verifies the signed records of the app.
# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034,SC2154

# share_state_has <text>: the app writes the state of the shared files into the trace, and it has this text.
share_state_has() {
  local before
  before="$(grep -c "file sharing state: " "$TRACE" || true)"
  act test-share-state
  wait_count "file sharing state: " $((before + 1)) 10 >/dev/null && grep "file sharing state: " "$TRACE" | tail -1 | grep -qF -- "$1"
}

# share_refresh: the app checks the versions again and the trace says what it found.
share_refresh() {
  local before
  before="$(grep -c "file sharing: refresh: " "$TRACE" || true)"
  act test-share-refresh
  wait_count "file sharing: refresh: " $((before + 1)) 20 >/dev/null
}

# open_dialog: Zeus > Shared Files… shows its question (the versions are checked first, so the question comes after a moment).
DIALOGS=0
open_dialog() {
  DIALOGS=$((DIALOGS + 1))
  act test-share-dialog
  wait_count "file sharing: dialog: " "$DIALOGS" 20 >/dev/null
}

# answer_notice: the notice that follows a change (done or refused) shows; OK closes it.
NOTICES=0
answer_notice() {
  NOTICES=$((NOTICES + 1))
  wait_count "file sharing: notice: " "$NOTICES" 20 >/dev/null
  sleep 1
  act test-alert:0
  sleep 1
}

# close_tab: the selected chat tab closes and its session stops.
close_tab() {
  local n asked ended
  n="$(stops)"
  ended="$(grep -c " state: ended" "$TRACE" || true)"
  asked="$(grep -c "close asks" "$TRACE" || true)"
  act test-cmd-w
  sleep 1
  if [ "$(grep -c "close asks" "$TRACE" || true)" -gt "$asked" ]; then act test-alert:0; fi
  wait_stops $((n + 1)) 20 || { fail "the tab closes and its session stops"; exit 1; }
  wait_count " state: ended" $((ended + 1)) 20 >/dev/null || { fail "the session of the closed tab ends"; exit 1; }
}

# tree_hash <folder>: one hash over the names and bytes of every file below the folder.
tree_hash() { (cd "$1" && find . -type f -not -name '.metadata_never_index' | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -d' ' -f1); }

# legacy_state_has <text>: the review writes its state into the trace, and it has this text.
legacy_state_has() {
  local before
  before="$(grep -c "legacy review state: " "$TRACE" || true)"
  act test-legacy-state
  wait_count "legacy review state: " $((before + 1)) 10 >/dev/null && grep "legacy review state: " "$TRACE" | tail -1 | grep -qF -- "$1"
}

# before_first_session <text>: the trace has this text, and its first line comes before the first chat session starts.
before_first_session() {
  local at session
  at="$(grep -n -- "$1" "$TRACE" | head -1 | cut -d: -f1)"
  session="$(grep -n "session [0-9]* started" "$TRACE" | head -1 | cut -d: -f1)"
  [ -n "$at" ] && [ -n "$session" ] && [ "$at" -lt "$session" ]
}

# zeus_accepts <activation | approval>: the real Zeus (legacy_file_review.py of the zeus repo) accepts the record of the app by its own
# rules (the contract and the policy it knows, the restart, the signature; for an approval, the project, file and bytes).
zeus_accepts() {
  python3 -I - "$ZEUS_TEST_ZEUS_REPO/scripts" "$SANDBOX" "$1" "$SANDBOX/Code/zeus/clients/acme/handoff/legacy-cleared/0a1b2c3d/notes.md" <<'PY'
import hashlib, sys
sys.path.insert(0, sys.argv[1])
import legacy_file_review as zeus
environ = {"HOME": sys.argv[2]}
try:
    if sys.argv[3] == "activation":
        zeus._activation(environ)
    else:
        zeus._decision("acme", "vault:0a1b2c3d", hashlib.sha256(open(sys.argv[4], "rb").read()).hexdigest(), environ)
except Exception as failure:
    print("Zeus refuses the record:", repr(failure))
    sys.exit(1)
PY
}

share_scenario() {
  echo
  echo "Scenario share: shared files replace the live EU vault (version gate, switch, restart, copy of the cleared legacy files, rollback)"
  eu_sandbox
  VAULT="$SANDBOX/.zeus/eu"
  BUNDLE="$SANDBOX/Library/Application Support/Zeus/eu-vault.sparsebundle"
  SHARE_STATE_FILE="$SANDBOX/Library/Application Support/Zeus/file-sharing.json"
  ACTIVATION="$SANDBOX/.zeus/legacy-activation.json"
  PROFILE="$SANDBOX/.claude/plugins/cache/zeus-editor/zeus-editor/sim/eu-profile.json"
  EDITOR_DIST="$SANDBOX/.claude/plugins/cache/zeus-editor/zeus-editor/sim/dist"
  VAULT_REAL="$(real_path "$VAULT")"
  VAULT_KEYCHAIN="$WORK/vault/test.keychain-db"
  mkdir -p "$WORK/vault" "$SANDBOX/Library/Application Support/Zeus"
  security create-keychain -p "$(uuidgen)" "$VAULT_KEYCHAIN"
  security set-keychain-settings "$VAULT_KEYCHAIN"
  cp "$PROFILE" "$WORK/profile-isolated.json"
  printf '{"contract": 6}\n' >"$SANDBOX/Code/zeus/.zeus-editor-contract.tmp"
  mkdir -p "$SANDBOX/Code/zeus/.zeus"
  mv "$SANDBOX/Code/zeus/.zeus-editor-contract.tmp" "$SANDBOX/Code/zeus/.zeus/editor-contract.json"
  mkdir -p "$STATE"
  # Zeus before this change: contract 6, no file policy.
  printf '{"format": 1, "contract": 6, "commit": "old", "branch": "main", "commands": []}\n' >"$STATE/zeus-version"
  local env_flags=(ZEUS_APP_TEST_VAULT_AUTH=allow ZEUS_APP_TEST_KEYCHAIN="$VAULT_KEYCHAIN")

  launch_app share-1 "${env_flags[@]}"
  need "the app opens a Standard chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'

  # The version gate: nothing changes while one of the two is old.
  need "an old Zeus keeps shared files off" 'wait_for "file sharing: start: off" 30 && share_state_has "off (" && [ ! -e "$ACTIVATION" ]'
  rm -f "$STATE/zeus-version"
  check "a current Zeus with an old Zeus Editor keeps shared files off" 'share_refresh && share_state_has "off (" && [ ! -e "$ACTIVATION" ]'
  printf '// attachment_keys: the list of attachment keys\n' >"$EDITOR_DIST/zeus-keys.mjs"
  check "a current Zeus and Zeus Editor with isolation on ask the user first" 'share_refresh && share_state_has "isolation on: asks the user"'
  check "no record of the shared files is written before the user answers" '[ ! -e "$ACTIVATION" ] && [ ! -e "$SANDBOX/.zeus/legacy-app-public-key" ]'

  # The vault of the old setup, with files of the old handover: one clean, one that Zeus holds.
  act test-vault-create
  need "the old EU vault exists (made by the old setup)" 'wait_for "vault: create ok" 90 && vault_mounted'
  mkdir -p "$VAULT/vault/acme"
  printf 'Join orders to items on the order key.\n' >"$VAULT/vault/acme/notes.md"
  printf 'SECRET customer list\n' >"$VAULT/vault/acme/leak.md"
  printf '{"notes.md": {"id": "vault:0a1b2c3d", "vault": "notes.md"}, "leak.md": {"id": "vault:4e5f6a7b", "vault": "leak.md"}}\n' >"$VAULT/vault/acme/index.json"
  # A project of the old vault that the workspace no longer has.
  mkdir -p "$VAULT/vault/gone"
  printf '{"x.md": {"id": "vault:99999999", "vault": "x.md"}}\n' >"$VAULT/vault/gone/index.json"
  printf 'files of a project that was deleted\n' >"$VAULT/vault/gone/x.md"
  VAULT_TREE="$(tree_hash "$VAULT/vault")"
  locks="$(grep -c "vault: lock ok" "$TRACE" || true)"
  act test-vault-lock
  # hdiutil may take longer than a few seconds on a busy Mac: wait for the app's own end of the lock (it gives hdiutil 30 s).
  need "the vault locks again" 'wait_count "vault: lock ok" $((locks + 1)) 40 >/dev/null && ! vault_mounted'
  BUNDLE_BEFORE="$(tree_hash "$BUNDLE")"

  # A tab is open: the choice is refused. Not Now changes nothing.
  open_dialog
  check "the question names the choice and the vault stays" 'wait_for "file sharing: dialog: Share cleared files between EU and Standard?" 20'
  act test-alert:1
  check "Not Now keeps isolation, the profile and the vault as they are" \
    'wait_for "test alert: Share cleared files between EU and Standard? -> 1" 10 && cmp -s "$PROFILE" "$WORK/profile-isolated.json" && [ ! -e "$ACTIVATION" ] && [ "$(tree_hash "$BUNDLE")" = "$BUNDLE_BEFORE" ]'
  open_dialog
  act test-alert:0
  check "a tab that is still open refuses the change" 'wait_for "file sharing: isolation off: Close every Zeus tab first" 20 && cmp -s "$PROFILE" "$WORK/profile-isolated.json"'
  answer_notice
  close_tab
  # No chat window is open now: the questions are modal alerts, which the app answers itself (Turn Off Isolation, then OK).
  act "test-modal-answers:0,0"
  open_dialog
  need "the user turns isolation off after the question: one atomic write of the profile" \
    'wait_for "file sharing: isolation off: done" 30 && ! cmp -s "$PROFILE" "$WORK/profile-isolated.json" && python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"isolation\"] is False else 1)" "$PROFILE"'
  wait_count "test alert: modal -> " 2 20 >/dev/null
  check "the vault is untouched and encrypted: the same bytes, one passphrase" '[ "$(tree_hash "$BUNDLE")" = "$BUNDLE_BEFORE" ] && vault_encrypted'
  check "the activation waits for the next start of the app" 'share_state_has "waiting for a restart" && [ ! -e "$ACTIVATION" ]'
  act "test-modal-answers:1"
  open_dialog
  check "a way back is offered while the restart is still due" 'wait_for "dialog: Shared files start after a restart buttons: \[\"Go Back to Isolated EU…\", \"Close\"\]" 10'
  stop_app
  # The folder of a simple EU setup at the mount point of the old vault: the copy sets it aside while the vault is open.
  mkdir -p "$VAULT/editor"
  printf 'state of simple EU\n' >"$VAULT/editor/state.txt"
  EU_FOLDER_BEFORE="$(tree_hash "$VAULT")"

  # The next start: the pair is compatible and the policy is active; before the first tab opens the app copies the files that Zeus
  # clears from the old vault (Touch ID is answered by the test), without a question.
  DIALOGS=0 NOTICES=0
  # The check of each file takes 3 seconds, so the first tab is asked for while the old vault is open.
  printf '3\n' >"$STATE/legacy-delay"
  launch_app share-2 "${env_flags[@]}"
  need "the app copies the cleared legacy file at the start, before a tab opens" \
    'wait_for "legacy review: copy at start" 60 && wait_for "legacy review: approve acme vault:0a1b2c3d: staged" 90 && wait_for "legacy review: closed, folder back" 60'
  check "a file that Zeus holds is not copied: no approval is signed" \
    'grep -q "legacy review: review acme vault:4e5f6a7b: held" "$TRACE" && ! grep -q "legacy review: approve acme vault:4e5f6a7b" "$TRACE" && [ ! -e "$SANDBOX/.zeus/legacy-approvals/acme--4e5f6a7b.json" ] && [ ! -d "$SANDBOX/Code/zeus/clients/acme/handoff/legacy-cleared/4e5f6a7b" ]'
  check "the copy of the clear file has its receipt, and the approval record is private" \
    '[ -f "$SANDBOX/Code/zeus/clients/acme/handoff/legacy-cleared/0a1b2c3d/notes.md.receipt.json" ] && [ "$(stat -f %Lp "$SANDBOX/.zeus/legacy-approvals/acme--0a1b2c3d.json")" = 600 ] && grep -q "legacy review: copied 1 files, 0 were already there, 1 stay held" "$TRACE"'
  check "a vault project without a workspace folder is reported, by count only" 'legacy_state_has "1 project in the old vault has no folder in this workspace" && ! grep "legacy review state" "$TRACE" | tail -1 | grep -q "gone"'
  check "the originals in the vault are the same bytes: the vault is encrypted and locked, the folder of simple EU is back" \
    '! vault_mounted && vault_encrypted && [ "$(tree_hash "$VAULT")" = "$EU_FOLDER_BEFORE" ] && [ ! -e "$SANDBOX/.zeus/eu.set-aside-by-review" ]'
  need "after the copy the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
  rm -f "$STATE/legacy-delay"
  check "the first tab waited for the copy with a one-line note and started by itself after it: no error beside the open vault" \
    'grep -q "legacy review: wait note shown" "$TRACE" && before_first_session "legacy review: closed" && ! grep -q "session not started" "$TRACE"'
  SESSION_STOPS="$(stops)"
  need "the shared files are active after the restart" 'wait_for "file sharing: start: active" 30 && share_state_has "active" && [ -f "$ACTIVATION" ]'
  check "the record is private to the user" '[ "$(stat -f %Lp "$ACTIVATION")" = 600 ] && [ "$(stat -f %Lp "$SANDBOX/.zeus")" = 700 ]'
  if [ -n "${ZEUS_TEST_ZEUS_REPO:-}" ]; then
    check "the real Zeus accepts the activation record by its own rules" 'zeus_accepts activation'
    check "the real Zeus accepts the approval of exactly those bytes" 'zeus_accepts approval'
  else
    skip "the real Zeus accepts the activation record and the approval of the app" "ZEUS_TEST_ZEUS_REPO does not name the zeus repo"
  fi
  check "the key of the app is in no trace and no output" '! grep -Eq "[0-9a-f]{64}" "$TRACE" "$WORK/share-2/app.out"'
  # A Standard tab and an EU tab side by side after the switch: neither mounts the vault, and Standard has no read block.
  act test-new-eu-chat
  check "an EU tab opens beside the Standard tab" 'wait_for "session [0-9]* started (eu)" 60'
  check "neither tab mounts the vault and Standard runs without the read block" \
    '! vault_mounted && ! grep -q "jail: on" "$TRACE" && grep -q "session [0-9]* started (standard)" "$TRACE" && [ ! -e "$SANDBOX/Library/Application Support/Zeus/jail/standard.sb" ]'
  check "the switch stopped no running tab" 'share_state_has "active" && [ "$(stops)" = "$SESSION_STOPS" ]'

  # Copy again from Shared Files: refused while a tab is open, and while an automation tick runs.
  act test-legacy-copy
  check "the copy of legacy files does not start while a tab is open" 'wait_for "file sharing: notice: The copy can not start" 20 && ! vault_mounted'
  answer_notice
  close_tab
  close_tab
  # An automation tick (here: another process holding the tick lock, as the LaunchAgent does) keeps the copy from starting.
  python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,fcntl.LOCK_EX); time.sleep(8)' "$SANDBOX/Library/Application Support/Zeus/automations.lock" &
  LOCK_PID=$!
  sleep 1
  act "test-modal-answers:0"
  act test-legacy-copy
  check "the copy does not start while an automation tick of another process runs, and says so" \
    'wait_for "legacy review: refused: an automation tick holds the lock" 20 && wait_count "file sharing: notice: The copy can not start" 2 20 && ! vault_mounted && [ -f "$VAULT/editor/state.txt" ]'
  wait "$LOCK_PID"
  printf '6\n' >"$STATE/legacy-delay"
  act "test-modal-answers:1"
  act test-legacy-copy
  need "the copy opens the old vault after Touch ID" 'wait_count "legacy review: listed 2 files in 1 projects" 2 90 && vault_mounted'
  check "the folder of simple EU is set aside while the vault is open" '[ ! -e "$VAULT/editor/state.txt" ] && [ -f "$SANDBOX/.zeus/eu.set-aside-by-review/editor/state.txt" ]'
  check "no original in the vault is changed or deleted by the copy" '[ "$(tree_hash "$VAULT/vault")" = "$VAULT_TREE" ]'
  sessions_before="$(grep -c " started (standard)" "$TRACE" || true)"
  act test-new-standard-chat
  check "a tab opened while the vault is open waits with one line and starts by itself after the copy, with no error" \
    'wait_for "legacy review: a chat waits for the copy" 15 && ! grep -q "session not started" "$TRACE" && [ "$(grep -c " started (standard)" "$TRACE" || true)" = "$sessions_before" ] && wait_count " started (standard)" $((sessions_before + 1)) 90 && [ "$(grep -n "legacy review: closed, folder back" "$TRACE" | tail -1 | cut -d: -f1)" -lt "$(grep -n " started (standard)" "$TRACE" | tail -1 | cut -d: -f1)" ] && newest_page_loaded $PAGE_LOAD_LIMIT'
  check "the copy ends: the vault locks and the folder of simple EU is back" \
    'wait_count "legacy review: closed, folder back" 2 90 && ! vault_mounted && [ "$(tree_hash "$VAULT")" = "$EU_FOLDER_BEFORE" ] && [ ! -e "$SANDBOX/.zeus/eu.set-aside-by-review" ]'
  rm -f "$STATE/legacy-delay"
  check "a second copy finds the file already there: its signed record stays and it is not counted as held" \
    'grep -q "legacy review: copied 0 files, 1 were already there, 1 stay held" "$TRACE" && [ -f "$SANDBOX/.zeus/legacy-approvals/acme--0a1b2c3d.json" ]'
  check "the vault bundle is still there and encrypted" '[ -f "$BUNDLE/Info.plist" ] && vault_encrypted'

  # Rollback: the old isolated EU comes back with the saved profile, byte for byte.
  # The chat that waited for the copy is still open and a change is refused while a tab runs: close it first.
  # It loaded its page above: the simulated zeus records a stop only once it has started.
  # Zeus Editor was updated since the app turned isolation off: the newest Editor reads another profile, so going back says so.
  close_tab
  EDITORS="$SANDBOX/.claude/plugins/cache/zeus-editor/zeus-editor"
  cp -R "$EDITORS/sim" "$EDITORS/9.9.9"
  act "test-modal-answers:1,0,0"
  open_dialog
  check "going back is refused while the newest Zeus Editor reads another profile" \
    'wait_for "file sharing: rollback: Zeus Editor now reads another EU profile" 30 && ! cmp -s "$PROFILE" "$WORK/profile-isolated.json" && [ -f "$ACTIVATION" ]'
  wait_count "test alert: modal -> " 4 30 >/dev/null
  rm -rf "$EDITORS/9.9.9"
  act "test-modal-answers:1,0,0"
  open_dialog
  check "going back asks first (Go Back, then confirm)" 'wait_count "test alert: modal -> " 7 30'
  check "going back restores the saved profile and removes the activation record" \
    'wait_for "file sharing: rollback: done" 30 && cmp -s "$PROFILE" "$WORK/profile-isolated.json" && [ ! -e "$ACTIVATION" ]'
  stop_app

  DIALOGS=0 NOTICES=0
  launch_app share-3 "${env_flags[@]}"
  need "after the rollback the app starts and does not turn isolation off again by itself" \
    'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && wait_for "file sharing: start: isolation on: asks the user" 30 && sleep 2 && ! grep -q "file sharing: isolation off" "$TRACE" && cmp -s "$PROFILE" "$WORK/profile-isolated.json"'
  check "the old vault still opens: shared files do not touch it" '[ -f "$BUNDLE/Info.plist" ] && vault_encrypted'
  stop_app

  # A Mac that never went back: at the first start before a tab opens, isolation goes off by itself, without a question.
  python3 - "$SHARE_STATE_FILE" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
state.pop("keepIsolation", None)
json.dump(state, open(sys.argv[1], "w"))
PY
  DIALOGS=0 NOTICES=0
  launch_app share-4 "${env_flags[@]}"
  need "isolation goes off at the start without a question" \
    'wait_for "file sharing: isolation off: done" 60 && python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"isolation\"] is False else 1)" "$PROFILE" && ! grep -q "file sharing: dialog:" "$TRACE" && ! grep -q "file sharing: notice:" "$TRACE"'
  need "the app opens a chat after that" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT'
  check "isolation went off before the first tab started" 'before_first_session "file sharing: isolation off: done"'
  check "the vault is untouched and encrypted, and the activation waits for the next start" \
    '[ -f "$BUNDLE/Info.plist" ] && vault_encrypted && share_state_has "waiting for a restart" && [ ! -e "$ACTIVATION" ]'
  stop_app

  # Bug found in review: Try again on a failed tab during the copy gave an error in place of the wait for its end.
  DIALOGS=0 NOTICES=0
  launch_app share-5 "${env_flags[@]}"
  need "shared files are on again and the app opens a chat" \
    'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1 && share_state_has "active"'
  close_tab
  printf 'signin\n' >"$STATE/eu-preflight"
  act test-new-eu-chat
  need "the only tab is an EU tab whose start failed" 'wait_for "eu start failed: [0-9]* exit=3 sign-in=true" 60 && sleep 1'
  rm -f "$STATE/eu-preflight"
  local failed_pid
  failed_pid="$(last_pid)"
  printf '6\n' >"$STATE/legacy-delay"
  act test-legacy-copy
  need "the copy opens the old vault beside the failed tab" 'wait_for "legacy review: listed 2 files in 1 projects" 90 && vault_mounted'
  act 'test-post:"retry"'
  check "Try again during the copy waits, with no error" \
    'wait_for "legacy review: a chat waits for the copy" 15 && ! grep -q "session not started" "$TRACE" && ! grep -q "tab mode: $failed_pid switch now eu" "$TRACE"'
  check "the tab starts again by itself after the copy" \
    'wait_for "tab mode: $failed_pid switch now eu" 90 && [ "$(grep -n "legacy review: closed, folder back" "$TRACE" | tail -1 | cut -d: -f1)" -lt "$(grep -n "tab mode: $failed_pid switch now eu" "$TRACE" | cut -d: -f1)" ] && newest_page_loaded $PAGE_LOAD_LIMIT'
  rm -f "$STATE/legacy-delay"
  stop_app
  echo
}
