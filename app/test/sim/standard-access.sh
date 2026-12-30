# Standard access scenario of the app on a simulated Mac (app/test/sim/run.sh --standard-access). Sourced by run.sh: it uses
# its helpers (act, check, need, wait_for, launch_app, stop_app, ...) and eu_sandbox, mode_bar_has and last_pid of eu.sh.
# The intent (the maintainer's ask): everyone except the people on the Standard access list of the zeus repo
# (access/standard-mode.json, "on": true) works in EU mode only and does not even see the Standard | EU switch; listed people
# keep everything as before. Standard's code stays. The workspace answers `zeus.py standard-access --json` with the shape of
# the real command (payload/zeus_handoff.py reads the answer from $STATE/standard-access.json).
# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034,SC2154

# access_answer <allowed|granted|closed> [file]: what Zeus answers from now on (or what the file gets), for the maintainer on
# the list, for a consultant whom the maintainer added to it, or for that consultant before.
access_answer() {
  if [ "$1" = allowed ]; then
    printf '{"restricted": true, "allowed": true, "account": {"github_id": 231074612, "github_login": "theo-henry"}, "reason": null}\n'
  elif [ "$1" = granted ]; then
    printf '{"restricted": true, "allowed": true, "account": {"github_id": 98765432, "github_login": "sim-consultant"}, "reason": null}\n'
  else
    printf '{"restricted": true, "allowed": false, "account": {"github_id": 98765432, "github_login": "sim-consultant"}, "reason": "GitHub account sim-consultant is not on the Standard mode list"}\n'
  fi >"${2:-$STATE/standard-access.json}"
}

# menus_have <text>: the app writes the File menu items that show and the switch item of the last tab's menu, with this text.
menus_have() {
  local before
  before="$(grep -c "menus: " "$TRACE" || true)"
  act test-menus
  wait_count "menus: " $((before + 1)) 10 >/dev/null && grep "menus: " "$TRACE" | tail -1 | grep -qF -- "$1"
}

standard_access_scenario() {
  echo
  echo "Scenario Standard access: the maintainer on the list keeps Standard and the switch; for anyone else the switch, Switch"
  echo "Tab to Standard and New Standard Chat are gone, every tab starts in EU (the first one, new ones, restored Standard tabs"
  echo "on the same chat), no Standard tab opens in place of EU, and the EU status page gives the access words"
  eu_sandbox
  local plugin="$SANDBOX/.claude/plugins/cache/zeus-editor/zeus-editor/sim" workspace="$SANDBOX/Code/zeus"
  # Simple EU, the kind that ships, and a Zeus Editor that takes --standard (build 234 and later).
  python3 - "$plugin/eu-profile.json" <<'PY'
import json, sys
profile = json.load(open(sys.argv[1]))
profile["isolation"] = False
json.dump(profile, open(sys.argv[1], "w"))
PY
  printf '{"name": "zeus-editor", "zeusEditorBuild": 234}\n' >"$plugin/package.json"
  mkdir -p "$workspace/access"
  printf '{"schema_version": 1, "on": true, "accounts": [{"github_id": 231074612, "github_login": "theo-henry", "granted_at": "2026-12-23", "note": "Maintainer"}]}\n' \
    >"$workspace/access/standard-mode.json"
  # The mode that the user used last is Standard.
  defaults write "$PREFS_DOMAIN" zeusMode standard

  # The maintainer, on the list, whose GitHub confirmation is older than 24 hours: the start confirms it, then everything is
  # as before, and Standard tabs say --standard.
  access_answer allowed
  touch "$STATE/standard-access-unconfirmed"
  launch_app access-allowed ZEUS_APP_TEST_VAULT_AUTH=fail
  need "the app asks Zeus who may use Standard, with the GitHub check, before the first tab" \
    'wait_for "standard access: restricted=true allowed=true account=theo-henry (checked)" 30 && grep -q "\"standard-access\", \"--check\", \"--json\"" "$STATE/handoff.log"'
  need "the first tab is Standard, the mode used last" 'wait_for "session [0-9]* started (standard)" 30 && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1'
  standard_pid="$(last_pid)"
  check "the Standard tab starts zeus --standard, which a restricted Zeus needs for Standard" \
    'wait_file_has "\"pid\":$standard_pid,\"args\":\[\"--standard\",\"--no-open\"\]" "$STATE/zeus-starts" 20'
  check "the title bar shows the Standard | EU switch" 'mode_bar_has "mode=standard enabled=true" && ! mode_bar_has "switch=hidden"'
  check "File has New Standard Chat, and the tab menu offers Switch Tab to EU" \
    'menus_have "file=New Tab,New Chat,New Standard Chat,New EU Chat," && menus_have "tab=Switch Tab to EU…"'
  shot access-1-allowed
  act test-new-eu-chat
  need "New EU Chat starts an EU tab" 'wait_for "session [0-9]* started (eu)" 20 && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1'
  eu_pid="$(last_pid)"
  check "the EU tab's menu offers Switch Tab to Standard" 'menus_have "tab=Switch Tab to Standard…" && mode_bar_has "tabs=standard,eu"'
  act test-new-standard-chat
  need "New Standard Chat starts a second Standard tab" 'wait_count "started (standard)" 2 20 && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1'
  lost_pid="$(last_pid)"
  standard_chat="$(grep "^$standard_pid session " "$STATE/sessions" | tail -1 | awk '{print $3}')"
  eu_chat="$(grep "^$eu_pid session " "$STATE/sessions" | tail -1 | awk '{print $3}')"
  lost_chat="$(grep "^$lost_pid session " "$STATE/sessions" | tail -1 | awk '{print $3}')"
  act test-keep-tabs-and-quit
  check "the app keeps the two Standard tabs and the EU tab, as an update does, and quits" 'wait_for "restore: kept 3 tabs" 20'
  local waited=0
  while kill -0 "$APP_PID" 2>/dev/null && [ "$waited" -lt 40 ]; do sleep 0.5; waited=$((waited + 1)); done

  # The list does not name this person: the kept Standard tabs reopen as EU tabs on the same chat; the resume of the second
  # one fails (its chat is gone), so it keeps a new EU chat. The mode used last is Standard again.
  access_answer closed
  printf '%s\n' "$lost_chat" >"$STATE/resume-fails"
  defaults write "$PREFS_DOMAIN" zeusMode standard
  launch_app access-closed ZEUS_APP_TEST_VAULT_AUTH=fail ZEUS_APP_TEST_RESTORE=1
  need "the app asks Zeus again, and Standard is closed" 'wait_for "standard access: restricted=true allowed=false account=sim-consultant (checked)" 30'
  check "the three kept tabs open again as EU tabs, and no Standard session starts" \
    'wait_for "restore: 3 tabs in 1 windows" 30 && wait_count "started (restore, eu)" 3 20 && ! grep -q "started (restore, standard)" "$TRACE"'
  check "the first Standard tab resumes its chat in EU, and the EU tab its own" \
    'wait_file_has " resume $standard_chat" "$STATE/sessions" 30 && wait_file_has " resume $eu_chat" "$STATE/sessions" 30'
  check "the second Standard tab, whose resume fails, keeps a new EU chat" \
    'wait_for "restore: [0-9]* resume=$lost_chat not resumed" 30 && wait_file_has " resume-failed $lost_chat" "$STATE/sessions" 5'
  check "every session of this app start is zeus --eu" \
    'n="$(grep -c "\"args\":\[\"--eu\",\"--no-open\"\]" "$STATE/zeus-starts")" && [ "$n" -ge 4 ] && [ "$(grep -c "\"args\":\[\"--standard\"" "$STATE/zeus-starts")" = 2 ]'
  newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
  sleep 1
  check "the title bar shows no Standard | EU switch, and the three tabs are EU" 'mode_bar_has "switch=hidden mode=eu" && mode_bar_has "tabs=eu,eu,eu"'
  check "File has no New Standard Chat, and the tab menu has no Switch Tab to Standard" \
    'menus_have "file=New Tab,New Chat,New EU Chat," && menus_have "tab=-" && ! menus_have "Standard"'
  shot access-2-closed
  local starts
  starts="$(grep -c . "$STATE/zeus-starts")"
  act test-new-standard-chat
  check "New Standard Chat, run by its action, starts an EU tab" \
    'wait_starts_file $((starts + 1)) && tail -1 "$STATE/zeus-starts" | grep -q "\"args\":\[\"--eu\",\"--no-open\"\]"'
  newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
  sleep 1
  act new-chat
  check "New Tab starts an EU tab, though Standard is the mode used last" \
    'wait_starts_file $((starts + 2)) && tail -1 "$STATE/zeus-starts" | grep -q "\"args\":\[\"--eu\",\"--no-open\"\]"'
  newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
  sleep 1
  # Continue in a new chat of a run of a Standard rule.
  cat >"$SANDBOX/Library/Application Support/Zeus/automations.json" <<'JSON'
{"version":1,"automations":[{"id":"a-5170abcd","name":"Sim job health","type":"job-health","project":"demo-o2c","mode":"standard",
 "enabled":false,"revision":1,"createdAt":"2026-12-01T09:00:00+01:00","notify":"always","settings":{},
 "schedule":{"kind":"interval","hours":24}}]}
JSON
  act 'test-post:{"type":"automation-open-chat","automation":"a-5170abcd","run":"r-20261227T101500Z-a1b2"}'
  check "Continue in a new chat of a Standard rule starts an EU tab in the rule's project" \
    'wait_for "automations: chat [0-9]* started in demo-o2c (eu)" 20 &&
    chat_pid="$(grep -o "automations: chat [0-9]* started in demo-o2c" "$TRACE" | tail -1 | awk "{print \$3}")" &&
    wait_file_has "\"pid\":$chat_pid,\"args\":\[\"--eu\",\"--no-open\",\"--project\",\"demo-o2c\"\]" "$STATE/zeus-starts" 20'
  newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
  sleep 1
  act test-mode:standard
  check "a switch to Standard is refused, with no question" \
    'wait_for "switch to standard refused: Standard is closed to this person" 10 && ! grep -q "switch to standard asked" "$TRACE"'

  # A Google account without EU access: the status page gives the access words in place of Switch to Standard.
  printf 'no-access\n' >"$STATE/eu-preflight"
  act new-chat
  check "the EU start fails for a Google account without EU access" 'wait_for "eu start failed: .*Ask Theo Henry to give it access" 30'
  sleep 1
  # test-inspect writes the page text over several trace lines, from "test page: " on.
  act test-inspect
  check "the status page has the access words, Try again and Copy account name, and no Switch to Standard" \
    'wait_for "test page: " 10 && page="$(sed -n "/test page: /,\$p" "$TRACE")" && printf "%s" "$page" | grep -q "Your Google account sim@example.com has no access to the EU project yet. Ask Theo Henry" && printf "%s" "$page" | grep -q "Try again" && printf "%s" "$page" | grep -q "Copy account name" && ! printf "%s" "$page" | grep -q "Switch to Standard"'
  shot access-3-status-page
  # test-pasteboard keeps the pasteboard of the person who runs the test, and test-pasteboard-restore gives it back.
  act "test-pasteboard:-"
  act 'test-post:"copy-account"'
  check "Copy account name puts the Google account that the words name on the pasteboard" \
    'wait_for "standard access: copied account sim@example.com" 10 && [ "$(pbpaste)" = "sim@example.com" ]'
  act test-pasteboard-restore
  rm -f "$STATE/eu-preflight"

  # The maintainer adds this person to the list: the next ask (Try again) shows the switch again, with no app update.
  access_answer granted
  act test-access
  check "after a grant, the next ask opens Standard and the switch shows again" \
    'wait_for "standard access: restricted=true allowed=true account=sim-consultant" 20 && sleep 0.5 && ! mode_bar_has "switch=hidden"'
  stop_app
  rm -f "$STATE/resume-fails"

  # The list turns on during this person's own start: the app read no list, so the first tab starts zeus --standard, which
  # zeus refuses once its workspace update brought the list. The tab starts again in EU and the switch goes.
  rm -f "$workspace/access/standard-mode.json"
  access_answer closed "$STATE/standard-turn-on"
  check "no start of this person while Standard was closed saved EU as the mode used last" \
    '[ "$(defaults read "$PREFS_DOMAIN" zeusMode)" = standard ]'
  launch_app access-turn-on ZEUS_APP_TEST_VAULT_AUTH=fail
  need "with no list, the app asks Zeus nothing and the first tab is Standard" \
    'wait_for "standard access: open (no list, or the list is off)" 30 && wait_for "session [0-9]* started (standard)" 30'
  check "zeus refuses --standard, the app asks again, and the tab starts again in EU" \
    'wait_file_has " standard-refused" "$STATE/sessions" 30 && wait_for "standard access: restricted=true allowed=false account=sim-consultant" 30 && wait_for "standard start failed, and Standard is closed: the tab starts again in EU" 20 && wait_for "session [0-9]* started (eu)" 20'
  newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
  sleep 1
  check "one tab, now EU, and no Standard | EU switch" 'mode_bar_has "switch=hidden mode=eu" && mode_bar_has "tabs=eu"'
  shot access-4-turn-on
  stop_app
  printf '{"schema_version": 1, "on": true, "accounts": [{"github_id": 231074612, "github_login": "theo-henry", "granted_at": "2026-12-23", "note": "Maintainer"}]}\n' \
    >"$workspace/access/standard-mode.json"

  # No Standard tab in place of EU: the EU setup is missing (a Zeus Editor without its EU profile) at an app start that
  # reopens a kept Standard tab, as after an update. The kept tab is not lost: it waits until EU can start.
  access_answer closed
  cp "$plugin/eu-profile.json" "$WORK/eu-profile.json"
  rm -f "$plugin/eu-profile.json"
  write_kept_standard_tab
  # The question shows alone (no window), in a modal loop where the test's notifications do not arrive: the app presses
  # its Cancel itself (test-modal-answers), sent while the late access answer holds the start.
  printf '3\n' >"$STATE/standard-access-slow"
  local resumes
  resumes="$(grep -c " resume $standard_chat" "$STATE/sessions" || true)"
  launch_app access-no-eu ZEUS_APP_TEST_VAULT_AUTH=fail ZEUS_APP_TEST_RESTORE=1
  wait_for "launched: " 20 >/dev/null && sleep 0.5
  act "test-modal-answers:1"
  check "the app asks for the EU setup and opens no Standard tab in its place" \
    'wait_for "mode: EU setup missing: a Zeus Editor with EU mode" 30 && wait_for "test alert: modal -> 1" 10 && sleep 2 && ! grep -q "session [0-9]* started" "$TRACE" && ! grep -q "standard instead of eu" "$TRACE"'
  check "the kept Standard tab waits for EU, and is not dropped" 'wait_for "restore: 1 tabs held until EU can start" 10'
  # The setup brings the EU profile back; the next new tab opens the kept tab in EU on its chat, in place of a new one.
  # It is asked twice while the access answer is late, as a second Dock click with no window does, and an automation
  # banner is clicked in that time: one tab opens, and it shows the run of the banner.
  cp "$WORK/eu-profile.json" "$plugin/eu-profile.json"
  printf '2\n' >"$STATE/standard-access-slow"
  act new-chat
  act new-chat
  act "test-automation-banner-click:a-5170abcd/r-20261228T120000Z-c3d4"
  check "after the EU setup, New Tab opens the kept tab as an EU tab on the same chat" \
    'wait_for "restore: the held tabs open now" 20 && wait_for "session [0-9]* started (restore, eu)" 20 && wait_sessions_count " resume $standard_chat" $((resumes + 1))'
  check "a second request while the first waits for the access answer opens no second tab" \
    'wait_for "new chat: one is on its way already" 10 && sleep 3 && [ "$(grep -c "session [0-9]* started" "$TRACE")" = 1 ]'
  check "the banner clicked in that time shows its run in the tab that opened" \
    'wait_for "automations: show run r-20261228T120000Z-c3d4" 10 && wait_for "automations: [0-9]* show run sent=true" 20'
  rm -f "$STATE/standard-access-slow"
  stop_app

  # The same start, and the maintainer adds this person to the list while the EU setup is still missing: the next New Tab
  # opens the waiting tab, now as a Standard tab on its chat.
  rm -f "$plugin/eu-profile.json"
  write_kept_standard_tab
  printf '3\n' >"$STATE/standard-access-slow"
  launch_app access-held-grant ZEUS_APP_TEST_VAULT_AUTH=fail ZEUS_APP_TEST_RESTORE=1
  wait_for "launched: " 20 >/dev/null && sleep 0.5
  act "test-modal-answers:1"
  check "the kept tab waits again while EU can not start" 'wait_for "restore: 1 tabs held until EU can start" 30'
  rm -f "$STATE/standard-access-slow"
  access_answer granted
  act test-access
  wait_for "standard access: restricted=true allowed=true account=sim-consultant" 20 >/dev/null
  act new-chat
  check "after a grant, New Tab opens the waiting tab as a Standard tab" \
    'wait_for "restore: the held tabs open now" 20 && wait_for "session [0-9]* started (restore, standard)" 20 && [ "$(grep -c "session [0-9]* started" "$TRACE")" = 1 ]'
  stop_app
  cp "$WORK/eu-profile.json" "$plugin/eu-profile.json"

  # Bug found in review: Try again on a restored tab whose EU start failed closed it and opened an empty chat. The kept
  # Standard tab of this person, who is not listed, opens in EU and stops at the EU access check; Try again starts the
  # same tab again on its chat.
  access_answer closed
  write_kept_standard_tab
  printf 'no-access\n' >"$STATE/eu-preflight"
  launch_app access-retry ZEUS_APP_TEST_VAULT_AUTH=fail ZEUS_APP_TEST_RESTORE=1
  need "the kept Standard tab opens in EU, and its EU start fails" \
    'wait_for "session [0-9]* started (restore, eu)" 30 && wait_for "eu start failed: .*Ask Theo Henry to give it access" 30'
  sleep 1
  # Bug found in review: Run the Zeus setup on that page closed the tab, and the end of the setup opened an empty chat.
  resumes="$(grep -cF -- " resume $standard_chat" "$STATE/sessions" || true)"
  starts="$(grep -c "session [0-9]* started" "$TRACE")"
  act 'test-post:"setup"'
  need "Run the Zeus setup opens the setup, which checks this Mac" 'wait_for "setup ended: check=true code=0" 60'
  rm -f "$STATE/eu-preflight"
  act setup-start
  check "the end of the setup starts the same tab again on its kept chat, and opens no other tab" \
    'wait_sessions_count " resume $standard_chat" $((resumes + 1)) && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1 &&
    [ "$(grep -c "session [0-9]* started" "$TRACE")" = $((starts + 1)) ]'
  stop_app

  write_kept_standard_tab
  printf 'no-access\n' >"$STATE/eu-preflight"
  launch_app access-retry-twice ZEUS_APP_TEST_VAULT_AUTH=fail ZEUS_APP_TEST_RESTORE=1
  need "the kept Standard tab opens in EU again, and its EU start fails" \
    'wait_for "session [0-9]* started (restore, eu)" 30 && wait_for "eu start failed: .*Ask Theo Henry to give it access" 30'
  rm -f "$STATE/eu-preflight"
  sleep 1
  resumes="$(grep -cF -- " resume $standard_chat" "$STATE/sessions" || true)"
  # Bug found in review: the failed page keeps its buttons while Try again waits for the access answer, and a second
  # click stopped the session that the first one started. The answers come 2 seconds late; the second click comes 1
  # second after the first, so its answer arrives after the first restart.
  printf '2\n' >"$STATE/standard-access-slow"
  act 'test-post:"retry"'
  sleep 1
  act 'test-post:"retry"'
  check "Try again starts the same tab again in EU on its kept chat, and opens no other tab" \
    'wait_sessions_count " resume $standard_chat" $((resumes + 1)) &&
    newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1 && act test-mode-bar && sleep 1 && grep "mode bar: " "$TRACE" | tail -1 | grep -q "tabs=eu$"'
  check "a second Try again in that wait starts the tab no second time" \
    'sleep 3 && [ "$(grep -cF -- " resume $standard_chat" "$STATE/sessions")" = $((resumes + 1)) ]'
  rm -f "$STATE/standard-access-slow"
  stop_app

  # Bug found in review: a GitHub check that failed (the app starts before the network) counted as a check, so the
  # maintainer, on the list, stayed out of Standard for an hour. The next new tab checks again and opens Standard.
  access_answer allowed
  touch "$STATE/standard-access-unconfirmed" "$STATE/standard-access-check-fails"
  launch_app access-check-fails ZEUS_APP_TEST_VAULT_AUTH=fail
  need "the GitHub check fails at the start, and the first tab is EU" \
    'wait_for "standard access: restricted=true allowed=false account=theo-henry" 30 && wait_for "session [0-9]* started (eu)" 30 && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1'
  rm -f "$STATE/standard-access-check-fails"
  act new-chat
  check "the next New Tab checks GitHub again, and the switch shows" \
    'wait_for "standard access: restricted=true allowed=true account=theo-henry (checked)" 20 && newest_page_loaded $PAGE_LOAD_LIMIT && sleep 1 && ! mode_bar_has "switch=hidden"'
  stop_app
  rm -f "$STATE/standard-access-unconfirmed"
}

# write_kept_standard_tab: the record of one kept Standard tab on the first chat, as an update writes it (TabRestore).
write_kept_standard_tab() {
  printf '{"version": "0.0.0-dev", "createdAt": "%s", "id": "%s", "windows": [{"frame": "{{200, 200}, {900, 700}}", "tabs": [{"mode": "standard", "sessionID": "%s", "terminalVisible": false, "selected": true}]}]}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(uuidgen)" "$standard_chat" >"$SANDBOX/Library/Application Support/Zeus/restore.json"
}

# wait_starts_file <count>: waits until the simulated zeus has started that many sessions in all (zeus-starts).
wait_starts_file() {
  local waited=0
  until [ "$(grep -c . "$STATE/zeus-starts" 2>/dev/null || true)" -ge "$1" ]; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 40 ] || return 1
  done
}

# wait_sessions_count <text> <count>: waits until the simulated zeus has recorded that line that many times (sessions); the
# resume comes once the new tab's launcher connects, after its session started.
wait_sessions_count() {
  local waited=0
  until [ "$(grep -cF -- "$1" "$STATE/sessions" 2>/dev/null || true)" -ge "$2" ]; do
    sleep 0.5
    waited=$((waited + 1))
    [ "$waited" -lt 40 ] || return 1
  done
}
