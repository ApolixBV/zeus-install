# Features of the chat window on a simulated Mac (app/test/sim/run.sh --features): dictation, keyboard shortcuts,
# automations, and the setup failures on a new Mac. Sourced by run.sh: it uses its helpers (act, check, wait_for,
# launch_app, stop_app, notify_page, ...) and eu_sandbox of eu.sh for an installed Mac.
# check runs its test, in single quotes, with eval; ShellCheck does not see the variables in it.
# shellcheck disable=SC2016,SC2034,SC2154,SC2317

features_scenario() {
  eu_sandbox
echo
echo "Scenario 3: speech to text in the chat and in Zeus Editor (simulated recognizer)"
launch_app speech ZEUS_APP_TEST_SPEECH=1
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
# page_has <text>: the chat page (or with "editor-", the Zeus Editor page) writes its state into the trace, and it has this text.
page_has() {
  local before
  before="$(grep -c "speech page: " "$TRACE" || true)"
  act "test-${2:-}speech-page"
  wait_count "speech page: " $((before + 1)) 10 >/dev/null && grep "speech page: " "$TRACE" | tail -1 | grep -qF -- "$1"
}
# page_wait <text> [seconds]: page_has again and again until the page has the text. The page gets a status from the
# app after the app event that the trace shows, so one look right after the trace line can come too early under load.
page_wait() {
  local waited=0
  until page_has "$1"; do
    waited=$((waited + 1))
    if [ "$waited" -ge $((${2:-10} * 2)) ]; then echo "    (the page never had: $1)"; return 1; fi
    sleep 0.5
  done
}
check "the chat page can use speech to text, also after it sets window.zeusApp" 'page_has "\"version\":1,\"versions\":[1,2],\"close\":\"function\""'
act 'test-speech-post:{"type":"speech-languages"}'
check "the languages are those on this Mac, with the default" 'sleep 1 && page_has "languages  en-US,fr-FR,nl-NL,de-DE/en-US"'
act test-draft
sleep 0.3
act 'test-speech-post:{"type":"speech-start","id":"s1","locale":"fr-FR"}'
check "a start listens" 'wait_for "speech event: state s1 listening" 10'
check "the words come in while the user speaks" 'wait_for "speech event: partial s1 chars=10" 10 && page_has "Test chat turnHello Zeus\""'
act 'test-speech-post:{"type":"speech-stop","id":"s1"}'
check "a stop gives the final text, then stopped" 'wait_for "speech event: state s1 stopped" 10'
check "the text replaces only the dictated part of the message" 'page_has "\"text\":\"Test chat turnHello Zeus.\""'
check "the page gets the events in order" 'page_has "\"state s1 listening\",\"partial s1 Hello\",\"partial s1 Hello Zeus\",\"final s1 Hello Zeus.\",\"state s1 stopped\""'
act 'test-speech-post:{"type":"speech-start","id":"s2","locale":null}'
check "a start with no language uses the default" 'wait_for "speech event: state s2 listening" 10 && grep -q "speech: start s2 locale=default" "$TRACE"'
act 'test-speech-post:{"type":"speech-start","id":"s3","locale":"en-US"}'
check "a second start while one runs is busy" 'sleep 0.5 && page_has "error s3 busy" && ! grep -q "speech event: state s3" "$TRACE"'
act test-cmd-t
check "showing another tab stops speech to text in the tab that the user leaves" 'wait_for "speech: stop s2 (tab hidden)" 10 && wait_for "speech event: state s2 stopped" 10'
check "the new tab opens" 'wait_count "state: running(" 2 20 && newest_page_loaded && sleep 1'
act 'test-speech-post:{"type":"speech-start","id":"s4","locale":"ja-JP"}'
check "a language without recognition on the Mac gives no-on-device" 'wait_for "speech event: error s4 no-on-device" 10 && sleep 0.5 && ! grep -q "speech event: state s4" "$TRACE"'
act test-open-editor
check "a Zeus Editor page opens" 'wait_for "page loaded: http://127.0.0.1:[0-9]*/editor" 10'
check "the Zeus Editor page can use speech to text" 'page_has "\"version\":1,\"versions\":[1,2]" editor-'
act 'test-editor-speech-post:{"type":"speech-start","id":"e1","locale":"de-DE"}'
check "speech to text runs in the Zeus Editor page" 'wait_for "speech event: partial e1 chars=10" 10 && page_has "\"text\":\"Hello Zeus\"" editor-'
act 'test-speech-post:{"type":"speech-stop","id":"e1"}'
check "another page cannot stop it" 'sleep 0.5 && ! grep -q "speech: stop e1" "$TRACE"'
act test-close-editor
check "closing the Zeus Editor window ends it" 'wait_for "speech: cancel e1 (window closed)" 10'
act 'test-speech-post:{"type":"speech-start","id":"s5","locale":"nl-NL"}'
check "speech to text starts again after a cancel" 'wait_for "speech event: state s5 listening" 10'
act close-chat
check "closing the tab ends it" 'wait_for "speech: cancel s5 (tab closed)" 10 && ! grep -q "speech event: final s5" "$TRACE"'
act test-clear
sleep 0.5
act test-open-editor
check "a Zeus Editor page opens again" 'wait_count "page loaded: http://127.0.0.1:[0-9]*/editor" 2 10'
act 'test-editor-speech-post:{"type":"speech-start","id":"e2","locale":"en-US"}'
check "speech to text runs in Zeus Editor before the quit" 'wait_for "speech event: state e2 listening" 10'
stop_app
check "quitting the app ends it" 'grep -q "speech: cancel e2 (app quits)" "$TRACE"'
# Apple's recognizer of this Mac: the language list and a language that no Mac knows need no permission question.
launch_app speech-apple
check "the app opens a chat with Apple's speech recognition" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
act 'test-speech-post:{"type":"speech-languages"}'
check "Apple's recognizer lists the languages of this Mac and a default" 'sleep 3 && page_has "\"languages  "'
act 'test-speech-post:{"type":"speech-start","id":"a1","locale":"xx-XX"}'
check "Apple's recognizer gives no-on-device for a language that it does not know" 'wait_for "speech event: error a1 no-on-device" 10'
stop_app

echo
echo "Scenario 3b: Whisper dictation with a simulated model (download, fallback, settings, model swap)"
# A model server on this Mac: it sends 64 KiB every 10 ms, and holds a file while "<file>.hold" exists.
MODELS_SRV="$WORK/model-server"
mkdir -p "$MODELS_SRV"
cat >"$WORK/model-server.py" <<'PY'
import http.server, os, socketserver, sys, time
root = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = os.path.join(root, os.path.basename(self.path.split("?")[0]))
        while os.path.exists(path + ".hold"):
            time.sleep(0.1)
        if not os.path.isfile(path):
            self.send_response(404); self.end_headers(); return
        with open(os.path.join(root, "requests.log"), "a") as log:
            log.write(os.path.basename(path) + "\n")
        size = os.path.getsize(path)
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.end_headers()
        with open(path, "rb") as f:
            while chunk := f.read(65536):
                self.wfile.write(chunk)
                time.sleep(0.01)
    def log_message(self, *args):
        pass
class Server(http.server.ThreadingHTTPServer):
    # HTTPServer.server_bind calls socket.getfqdn, a reverse DNS lookup that can take 30 s or more on a host with slow DNS.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]
server = Server(("127.0.0.1", 0), Handler)
# The port file shows complete or not at all: write it beside, then rename.
with open(os.path.join(root, "port.tmp"), "w") as f:
    f.write(str(server.server_address[1]))
os.replace(os.path.join(root, "port.tmp"), os.path.join(root, "port"))
server.serve_forever()
PY
python3 "$WORK/model-server.py" "$MODELS_SRV" &
MODEL_SERVER_PID=$!
# On a busy Mac, the start of python3 can take more than 10 s. Wait for the port by the clock, up to 60 s,
# and stop at once if the server stops.
port_deadline=$((SECONDS + 60))
until [ -s "$MODELS_SRV/port" ]; do
  if ! kill -0 "$MODEL_SERVER_PID" 2>/dev/null; then
    fail "the simulated model server stopped before it wrote its port"
    exit 1
  fi
  if [ "$SECONDS" -ge "$port_deadline" ]; then
    fail "the simulated model server wrote no port in 60 s"
    exit 1
  fi
  sleep 0.1
done
MODEL_URL="http://127.0.0.1:$(cat "$MODELS_SRV/port")"
# make_model <file> <first line>: a simulated model of 3 MiB.
make_model() {
  { printf '%s\n' "$2"; head -c 3145728 /dev/zero; } >"$MODELS_SRV/$1"
}
sha_of() { shasum -a 256 "$MODELS_SRV/$1" | awk '{print $1}'; }
size_of() { stat -f %z "$MODELS_SRV/$1"; }
# make_manifest <name> <accurate id> <accurate file> [accurate sha256]: a model list with that accurate model and the fast model.
make_manifest() {
  local sha="${4:-$(sha_of "$3")}"
  cat >"$MODELS_SRV/$1" <<JSON
{"version": 1, "defaultRole": "accurate", "models": [
 {"id": "$2", "role": "accurate", "engine": "whisper", "name": "Accurate", "description": "Simulated multilingual model.",
  "url": "$MODEL_URL/$3", "bytes": $(size_of "$3"), "sha256": "$sha", "multilingual": true, "license": "MIT", "source": "test"},
 {"id": "sim-fast-1", "role": "fast", "engine": "whisper", "name": "Fast", "description": "Simulated English model.",
  "url": "$MODEL_URL/fast-1.bin", "bytes": $(size_of fast-1.bin), "sha256": "$(sha_of fast-1.bin)", "multilingual": false,
  "languages": ["en"], "license": "MIT", "source": "test"}]}
JSON
}
make_model accurate-1.bin "ZEUS-SIMULATED-MODEL multilingual 1"
make_model accurate-2.bin "ZEUS-SIMULATED-MODEL multilingual 2"
make_model accurate-3.bin "NOT A MODEL"
make_model fast-1.bin "ZEUS-SIMULATED-MODEL english-only"
make_manifest v1.json sim-accurate-1 accurate-1.bin
make_manifest v2-bad.json sim-accurate-2 accurate-2.bin 0000000000000000000000000000000000000000000000000000000000000000
make_manifest v2.json sim-accurate-2 accurate-2.bin
make_manifest v3.json sim-accurate-3 accurate-3.bin
MODELS_DIR="$SANDBOX/Library/Application Support/io.github.theo-henry.zeus/whisper-models"
whisper_env() { echo "ZEUS_APP_TEST_SPEECH=whisper ZEUS_APP_NO_MODEL_DOWNLOAD=0 ZEUS_APP_DICTATION_MANIFEST=$MODELS_SRV/$1"; }
# speech_round <id> [seconds]: a start, then a stop after that many seconds, then the final text.
speech_round() {
  act "test-speech-post:{\"type\":\"speech-start\",\"id\":\"$1\",\"locale\":null,\"version\":2}"
  wait_for "speech event: state $1 listening" 10 && sleep "${2:-0.6}"
  act "test-speech-post:{\"type\":\"speech-stop\",\"id\":\"$1\"}"
  wait_for "speech event: state $1 stopped" 10
}

touch "$MODELS_SRV/accurate-1.bin.hold"
# shellcheck disable=SC2046
launch_app whisper $(whisper_env v1.json)
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
check "the chat page has speech bridge versions 1 and 2" 'page_has "\"version\":1,\"versions\":[1,2],\"close\":\"function\""'
check "the accurate model downloads in the background after the start" 'wait_for "dictation: download sim-accurate-1 starts (needed)" 10'
act 'test-speech-post:{"type":"speech-status"}'
check "the status says Apple's recognizer while the model is not ready" 'page_wait "\"engine\":\"apple\""'
act test-draft
sleep 0.3
act 'test-speech-post:{"type":"speech-start","id":"w0","locale":null}'
check "dictation without a model uses Apple's recognizer" 'wait_for "speech: start w0 locale=default engine=apple" 10 && wait_for "speech event: state w0 listening engine=apple" 10'
act 'test-speech-post:{"type":"speech-stop","id":"w0"}'
check "Apple's recognizer gives its final text" 'wait_for "speech event: state w0 stopped" 10 && page_has "\"text\":\"Test chat turnHello Zeus.\""'
rm -f "$MODELS_SRV/accurate-1.bin.hold"
check "the download shows its progress, is checked, and the model loads" 'wait_for "dictation: download sim-accurate-1 checked" 20 && wait_for "dictation: loaded sim-accurate-1" 10 && page_wait "accurate:sim-accurate-1:downloading" && page_wait "accurate:sim-accurate-1:ready"'
check "the status says Whisper when the model is loaded" 'page_wait "\"engine\":\"whisper\""'
check "the model is in the models folder of the app, with installed.json" '[ -f "$MODELS_DIR/sim-accurate-1.bin" ] && grep -q "sim-accurate-1" "$MODELS_DIR/installed.json"'
act test-clear
speech_round w1 0.8
check "Whisper listens, sends the audio level, then processing, then the final text after the stop" \
  'page_has "\"state w1 listening\",\"level w1 \"" && page_has "\"state w1 processing\",\"final w1 Hello Zeus.\",\"state w1 stopped\"" && page_has "\"text\":\"Hello Zeus.\""'
check "the trace has the time from the stop to the text" 'grep -q "speech: final w1 engine=whisper stop-to-text=[0-9]* ms" "$TRACE"'
act test-clear
act 'test-speech-post:{"type":"speech-start","id":"v1","locale":null}'
check "a version 1 page (no version in its start) still gets the words while the user speaks" \
  'wait_for "speech: start v1 locale=default engine=hybrid bridge=1" 10 && wait_for "speech event: partial v1 chars=10" 10'
act 'test-speech-post:{"type":"speech-stop","id":"v1"}'
check "then it gets the Whisper text through the version 1 events, before its 4 s deadline" \
  'wait_for "speech event: state v1 stopped" 10 && grep -q "speech: final v1 engine=whisper stop-to-text=[0-9]* ms" "$TRACE" && [ "$(grep "speech: final v1 " "$TRACE" | sed "s/.*stop-to-text=\([0-9]*\) ms/\1/")" -lt 4000 ] && page_has "\"partial v1 Hello Zeus\",\"final v1 Hello Zeus.\",\"state v1 stopped\""'
act 'test-speech-post:{"type":"speech-settings-set","customWords":[" Celonis ","Apolix","celonis",""]}'
check "the custom words are saved for both chats, cleaned, and counted in tokens" \
  'page_wait "\"customWords\":[\"Celonis\",\"Apolix\"]" && page_wait "\"included\":2" && defaults read "$PREFS_DOMAIN" dictationCustomWords | grep -q Apolix'
act test-clear
speech_round w2
check "the custom words go to the model as its prompt" 'page_has "\"text\":\"Hello Zeus. [Celonis, Apolix.]\""'
act 'test-speech-post:{"type":"speech-settings-set","language":"fr"}'
act test-clear
speech_round w3
check "a fixed language goes to the model" 'page_has "Hello Zeus. (fr) [Celonis, Apolix.]"'
act 'test-speech-post:{"type":"speech-settings-set","language":"xx"}'
check "an unknown language is refused with an error, and the setting stays" 'page_wait "unknown language" && page_has "\"language\":\"fr\""'
act 'test-speech-post:{"type":"speech-start","id":"w4","locale":null,"version":2}'
wait_for "speech event: state w4 listening" 10 >/dev/null
# The stop and the next start go in one post, so the start comes while Whisper processes, also under load.
act 'test-speech-post:[{"type":"speech-stop","id":"w4"},{"type":"speech-start","id":"w5","locale":null,"version":2}]'
check "a start while Whisper processes is busy" 'wait_for "speech event: state w4 processing" 10 && page_wait "error w5 busy"'
check "the processing recording still gives its text" 'wait_for "speech event: final w4 " 10'
act 'test-speech-post:{"type":"speech-start","id":"w6","locale":null,"version":2}'
wait_for "speech event: state w6 listening" 10 >/dev/null
act 'test-speech-post:{"type":"speech-stop","id":"w6"}'
wait_for "speech event: state w6 processing" 10 >/dev/null
act 'test-speech-post:{"type":"speech-cancel","id":"w6"}'
check "a cancel while Whisper processes gives stopped and no text" 'wait_for "speech: cancel w6 (page)" 10 && page_wait "state w6 stopped" && sleep 1 && ! grep -q "speech event: final w6" "$TRACE"'
act 'test-speech-post:{"type":"speech-settings-set","model":"fast"}'
check "the Fast model downloads when the user picks it, and loads" 'wait_for "dictation: download sim-fast-1 starts (needed)" 10 && wait_for "dictation: loaded sim-fast-1" 20'
act test-clear
speech_round w7
check "the English-only model decodes English, also with French in the settings" 'page_has "\"text\":\"Hello Zeus. (en) [Celonis, Apolix.]\"" && page_has "\"effectiveLanguage\":\"en\""'
act test-clear
act 'test-speech-post:{"type":"speech-start","id":"v3","locale":"de-DE"}'
wait_for "speech event: state v3 listening" 10 >/dev/null
act 'test-speech-post:{"type":"speech-stop","id":"v3"}'
check "a version 1 page in a language that the English-only model does not decode gets only Apple's text" \
  'wait_for "speech event: state v3 stopped" 10 && grep -q "speech: final v3 engine=apple" "$TRACE"'
act 'test-speech-post:{"type":"speech-settings-set","model":"accurate","language":"auto"}'
check "back to the Accurate model: it loads again from this Mac" 'wait_count "dictation: loaded sim-accurate-1" 2 10 && [ "$(grep -c "^accurate-1.bin$" "$MODELS_SRV/requests.log")" = 1 ]'
touch "$MODELS_SRV/accurate-1.bin.hold"
act 'test-speech-post:{"type":"speech-model-download","model":"accurate"}'
check "a re-download of the model on this Mac fetches it again" 'wait_count "dictation: download sim-accurate-1 starts (requested)" 1 10'
act test-clear
speech_round w9
check "dictation keeps working with the current model during the re-download" 'page_has "\"final w9 Hello Zeus." && grep -q "speech: final w9 engine=whisper" "$TRACE"'
rm -f "$MODELS_SRV/accurate-1.bin.hold"
check "the re-download is checked again, replaces the file, and the runtime loads the new copy" \
  'wait_count "dictation: download sim-accurate-1 checked" 2 20 && wait_count "dictation: loaded sim-accurate-1" 3 10 && [ "$(grep -c "^accurate-1.bin$" "$MODELS_SRV/requests.log")" = 2 ] && [ ! -e "$MODELS_DIR/sim-accurate-1.bin.download" ]'
# The dictated text is a draft; without it, the quit asks nothing.
act test-clear
sleep 0.3
stop_app
# shellcheck disable=SC2046
launch_app whisper-limit $(whisper_env v1.json) ZEUS_APP_TEST_RECORDING_LIMIT=2 ZEUS_APP_TEST_V1_DEADLINE=0.2
check "the app loads the model on this Mac at start, without a download" 'wait_for "dictation: loaded sim-accurate-1" 60 && ! grep -q "download sim-accurate-1 starts" "$TRACE"'
check "the chat opens" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
act 'test-speech-post:{"type":"speech-start","id":"v2","locale":null}'
wait_for "speech event: state v2 listening" 10 >/dev/null
sleep 0.5
act 'test-speech-post:{"type":"speech-stop","id":"v2"}'
check "when Whisper is not ready in time, a version 1 page gets the text of Apple's recognizer" \
  'wait_for "speech: v1 Whisper text not ready in 0.2 s" 10 && wait_for "speech: final v2 engine=apple" 10 && wait_for "speech event: state v2 stopped" 10'
act test-clear
sleep 0.3
act 'test-speech-post:{"type":"speech-start","id":"w8","locale":null,"version":2}'
check "the recording limit stops the recording and gives the text" 'wait_for "speech: whisper recording 2\.[0-9] s (10-minute limit)" 10 && wait_for "speech event: final w8 " 10 && page_has "\"state w8 processing\""'
act test-clear
sleep 0.3
stop_app
# shellcheck disable=SC2046
launch_app whisper-bad $(whisper_env v2-bad.json)
# The models start 2 s after the first window opens, and under load that window can take more than 20 s, so the
# limits of the dictation checks count from the start of the models, not from the launch.
check "a new model with a wrong checksum fails and Zeus tries again later" 'wait_for "dictation: models start" $PAGE_LOAD_LIMIT && wait_for "dictation: download sim-accurate-2 failed: The download does not have the expected SHA-256 checksum.; retry in 30 s" 20'
check "the old model stays in use" 'wait_for "dictation: loaded sim-accurate-1" 20 && [ -f "$MODELS_DIR/sim-accurate-1.bin" ] && [ ! -e "$MODELS_DIR/sim-accurate-2.bin" ]'
# A quit while the chat page still loads is deferred: the page can not answer the close check yet.
newest_page_loaded 60 >/dev/null || true
stop_app
# shellcheck disable=SC2046
launch_app whisper-swap $(whisper_env v2.json)
check "after an app update with a new model list, the new model downloads, loads, and replaces the old one" \
  'wait_for "dictation: models start" $PAGE_LOAD_LIMIT && wait_for "dictation: loaded sim-accurate-2" 30 && wait_for "dictation: accurate model is now sim-accurate-2, was sim-accurate-1" 5'
check "the old model file is deleted, and the new one is kept" 'wait_for "dictation: deleting unused model file sim-accurate-1.bin" 5 && sleep 0.5 && [ ! -e "$MODELS_DIR/sim-accurate-1.bin" ] && [ -f "$MODELS_DIR/sim-accurate-2.bin" ] && [ -f "$MODELS_DIR/sim-fast-1.bin" ]'
# A quit while the chat page still loads is deferred: the page can not answer the close check yet.
newest_page_loaded "$PAGE_LOAD_LIMIT" >/dev/null || true
stop_app
# shellcheck disable=SC2046
launch_app whisper-noload $(whisper_env v3.json)
check "a new model that does not load is removed, and the old model stays in use" \
  'wait_for "dictation: models start" $PAGE_LOAD_LIMIT && wait_for "dictation: model sim-accurate-3 does not load" 30 && wait_for "dictation: loaded sim-accurate-2" 10 && [ ! -e "$MODELS_DIR/sim-accurate-3.bin" ] && [ -f "$MODELS_DIR/sim-accurate-2.bin" ]'
stop_app
kill "$MODEL_SERVER_PID" 2>/dev/null || true
rm -rf "$MODELS_DIR"
defaults delete "$PREFS_DOMAIN" dictationModel >/dev/null 2>&1 || true
defaults delete "$PREFS_DOMAIN" dictationLanguage >/dev/null 2>&1 || true
defaults delete "$PREFS_DOMAIN" dictationCustomWords >/dev/null 2>&1 || true

echo
echo "Scenario 4: keyboard shortcuts from the Zeus settings file"
SETTINGS="$SANDBOX/Library/Application Support/Zeus/settings.json"
mkdir -p "$(dirname "$SETTINGS")"
# Changed shortcuts only; a reserved shortcut, a shortcut without Cmd or Ctrl, and a shortcut of another action give the default.
cat >"$SETTINGS" <<'JSON'
{"version": 1, "shortcuts": {"app.newTab": "Shift+Cmd+K", "app.toggleTerminal": "Cmd+Q", "app.closeTab": "Shift+K",
 "app.newChat": "Ctrl+Tab", "chat.send": "Cmd+Enter"}, "theme": "dark"}
JSON
DEFAULT_SHORTCUTS="app.newChat=Cmd+N app.closeTab=Cmd+W app.nextTab=Ctrl+Tab app.prevTab=Ctrl+Shift+Tab app.toggleTerminal=Cmd+J"
launch_app shortcuts
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
check "the app reads the changed shortcuts at launch" 'grep -q "shortcuts: app.newTab=Shift+Cmd+K $DEFAULT_SHORTCUTS (launch)" "$TRACE"'
check "a reserved shortcut, a shortcut without Cmd or Ctrl, and a shortcut of two actions give the default" \
  'grep -q "app.toggleTerminal Cmd+Q is reserved" "$TRACE" && grep -q "app.closeTab Shift+K needs Cmd or Ctrl" "$TRACE" && grep -q "app.newChat Ctrl+Tab is used twice" "$TRACE"'
# menu_has <text>: the app writes the shortcuts of the app menu items into the trace, and the line has this text.
menu_has() {
  local before
  before="$(grep -c "menu shortcuts: " "$TRACE" || true)"
  act test-menu-shortcuts
  wait_count "menu shortcuts: " $((before + 1)) 10 >/dev/null && grep "menu shortcuts: " "$TRACE" | tail -1 | grep -qF -- "$1"
}
# shortcuts_page_has <text>: the chat page of the selected tab writes its window.zeusApp into the trace, and it has this text.
shortcuts_page_has() {
  local before
  before="$(grep -c "shortcuts page: " "$TRACE" || true)"
  act test-shortcuts-page
  wait_count "shortcuts page: " $((before + 1)) 10 >/dev/null && grep "shortcuts page: " "$TRACE" | tail -1 | grep -qF -- "$1"
}
check "the menu shows the shortcuts of the settings file" 'menu_has "app.newTab=Shift+Cmd+K $DEFAULT_SHORTCUTS"'
check "the chat page knows the app actions, also after it sets window.zeusApp" \
  'shortcuts_page_has "{\"shortcuts\":{\"appActions\":[\"app.newTab\",\"app.newChat\",\"app.closeTab\",\"app.nextTab\",\"app.prevTab\",\"app.toggleTerminal\"],\"version\":1},\"close\":\"function\""'
starts="$(grep -c " start " "$STATE/sessions")"
act test-key:Cmd+T
check "the old shortcut Cmd+T does not open a tab" 'sleep 3 && [ "$(grep -c " start " "$STATE/sessions")" = "$starts" ]'
act test-key:Shift+Cmd+K
check "the new shortcut Shift+Cmd+K opens a tab" 'wait_starts $((starts + 1)) && wait_count "state: running(" 2 20 && newest_page_loaded && sleep 1'
act test-key:Cmd+J
check "Cmd+J still shows the terminal" 'wait_for "terminal visible: .* true" 10'
act test-key:Ctrl+Shift+Tab
check "Control-Shift-Tab still shows the previous tab" 'wait_count "tab selected: " 3 10'
# A browser saves the settings: a temp file and a rename. The app applies the change at once.
printf '%s\n' '{"version": 1, "shortcuts": {"app.newTab": "Alt+Cmd+T", "app.nextTab": "Ctrl+]"}}' >"$SETTINGS.tmp"
mv "$SETTINGS.tmp" "$SETTINGS"
check "a saved settings file applies at once" 'wait_for "shortcuts: app.newTab=Alt+Cmd+T app.newChat=Cmd+N app.closeTab=Cmd+W app.nextTab=Ctrl+] .* (file)" 10'
# The menu shows a symbol key as the character of this Mac's keyboard at that place ("]" can show as "´").
check "the menu shows the new shortcuts" 'menu_has "app.newTab=Alt+Cmd+T app.newChat=Cmd+N app.closeTab=Cmd+W app.nextTab=Ctrl+" && ! menu_has "app.nextTab=Ctrl+Tab"'
act test-key:Alt+Cmd+T
check "the changed shortcut opens a tab" 'wait_starts $((starts + 2)) && newest_page_loaded'
selected="$(grep -c "tab selected: " "$TRACE")"
act "test-key:Ctrl+]"
check "the changed next-tab shortcut shows the next tab" 'wait_count "tab selected: " $((selected + 1)) 10'
# An editor that writes the file in place.
printf '%s\n' '{"version": 1, "shortcuts": {"app.newTab": "Ctrl+Alt+T"}}' >"$SETTINGS"
check "a file written in place applies at once" 'wait_for "shortcuts: app.newTab=Ctrl+Alt+T $DEFAULT_SHORTCUTS (file)" 10'
act test-settings-changed
check "the settings-changed message of a page reads the file again" 'wait_for "shortcuts: unchanged (page)" 10'
printf '{not json' >"$SETTINGS"
check "a damaged settings file gives the defaults without a crash" 'wait_for "settings file is not valid JSON" 10 && wait_for "shortcuts: app.newTab=Cmd+T $DEFAULT_SHORTCUTS (file)" 10 && kill -0 "$APP_PID"'
act test-key:Cmd+T
check "Cmd+T opens a tab again" 'wait_starts $((starts + 3)) && newest_page_loaded'
# A chain of collisions: newTab keeps Cmd+N only until newChat goes back to its default Cmd+N.
printf '%s\n' '{"version": 1, "shortcuts": {"app.newTab": "Cmd+N", "app.newChat": "Cmd+J"}}' >"$SETTINGS"
check "a chain of collisions gives each action its own shortcut" \
  'wait_for "app.newChat Cmd+J is used twice" 10 && wait_for "app.newTab Cmd+N is used twice" 10 && wait_for "shortcuts: unchanged (file)" 10'
# Zeus Editor windows match a symbol key with Shift by its place, as the chat window does (";" with Shift types ":").
printf '%s\n' '{"version": 1, "shortcuts": {"app.newTab": "Shift+Cmd+;"}}' >"$SETTINGS"
check "a symbol key shortcut applies" 'wait_for "shortcuts: app.newTab=Shift+Cmd+; $DEFAULT_SHORTCUTS (file)" 10'
act test-open-editor
check "a Zeus Editor page opens" 'wait_for "page loaded: http://127.0.0.1:[0-9]*/editor" 10'
# Settings… at once after the new tab opens, while the tab still shows its loading screen: no chat page has loaded yet.
hand_overs="$(grep -c "hand-over: " "$TRACE" || true)"
act "test-editor-key:Shift+Cmd+;"
act test-close-editor
act test-settings
check "the shortcut opens a tab from a Zeus Editor window" 'wait_starts $((starts + 4))'
new_tab="$(grep "session [0-9]* started" "$TRACE" | tail -1 | awk '{print $3}')"
check "Settings… while the new tab loads waits for its chat page" 'wait_for "settings: waiting for the chat page of $new_tab" 10'
check "Settings… then opens the settings of the chat page in front, once" \
  'wait_for "page loaded: http://127.0.0.1:[0-9]*/chat/$new_tab" 20 && shortcuts_page_has "\"settings\":1"'
rm -f "$SETTINGS"
# Settings… goes to the chat page of the tab in front, so the new tab shows its chat page first.
wait_count "hand-over: " $((hand_overs + 1)) 30 >/dev/null
act test-settings
check "Settings… opens the settings of a loaded chat page at once" 'wait_count "settings opened" 2 10 && shortcuts_page_has "\"settings\":2"'
shot 13-shortcuts
stop_app

echo
echo "Scenario 4b: automations (docs/automations.md) in the app"
launch_app automations
check "the app opens a chat" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
# The page bridge, Run now, the run events, the banner, "Continue in a new chat",
# and the banner click. The fake `zeus run` (payload/zeus.mjs) writes a result that needs attention.
check "every Zeus page has window.zeusApp.automations" 'notify_page | grep -q "\"automations\":{\"version\":1}"'
AUTOMATION_RUNS="$SANDBOX/Library/Application Support/Zeus/automation-runs/a-5170abcd"
# automation_event <field=value>...: the chat page of the last tab got an automation event with these fields
# (a.b is field b of field a).
automation_event() {
  notify_page | python3 -c '
import json, sys
page = json.load(sys.stdin)
wanted = dict(arg.split("=", 1) for arg in sys.argv[1:])
def value(e, key):
    for part in key.split("."):
        e = e.get(part) if isinstance(e, dict) else None
    return str(e)
sys.exit(0 if any(all(value(e, k) == v for k, v in wanted.items()) for e in page.get("automationEvents") or []) else 1)' "$@"
}
write_automation() { # enabled
  cat >"$SANDBOX/Library/Application Support/Zeus/automations.json" <<JSON
{"version":1,"automations":[{"id":"a-5170abcd","name":"Sim job health","type":"job-health","project":"demo-o2c","mode":"standard",
 "enabled":$1,"revision":1,"createdAt":"2026-12-01T09:00:00+01:00","notify":"always","settings":{},
 "schedule":{"kind":"interval","hours":24}}]}
JSON
}
write_automation true
act 'test-post:{"type":"automations-changed"}'
check "a turned-on rule installs the LaunchAgent" 'wait_for "launchctl bootstrap gui/" 10'
touch "$STATE/automation-run-hold"
act 'test-post:{"type":"automation-run-now","automation":"a-5170abcd"}'
check "Run now starts zeus run for the rule" \
  'wait_for "automations: run r-.* of a-5170abcd (manual, missed 0)" 15 && for _ in $(seq 100); do grep -q a-5170abcd "$STATE/automation-runs" 2>/dev/null && break; sleep 0.1; done'
act 'test-post:{"type":"automations-status"}'
check "automations-status during a run names the run in progress" \
  'sleep 1 && automation_event type=automations-status running.automation=a-5170abcd'
rm -f "$STATE/automation-run-hold"
check "Run now runs zeus run for the rule in the workspace" \
  'wait_for "automations: run r-.* done exit=0" 30 && grep -q "\"run\",\"--automation\",\"a-5170abcd\"" "$STATE/automation-runs"'
check "the run needs attention: a banner with its summary" 'wait_for "notify: automation banner Sim job health | 2 data jobs failed" 5'
check "the pages get the run-started and run-ended events" \
  'sleep 1 && automation_event type=automation-run-started automation=a-5170abcd && automation_event type=automation-run-ended state=done'
automation_run="$(find "$AUTOMATION_RUNS" -mindepth 1 -maxdepth 1 -name 'r-*' | sed 's|.*/||' | sort | tail -1)"
act "test-post:{\"type\":\"automation-open-chat\",\"automation\":\"a-5170abcd\",\"run\":\"$automation_run\"}"
# The app writes the trace line when it starts the process; the simulated zeus writes zeus-starts only after node
# starts, which can take seconds on a busy Mac. So wait for the zeus-starts line of that process.
check "Continue in a new chat starts zeus in the project of the rule" \
  'wait_for "automations: chat .* started in demo-o2c (standard)" 10 &&
  chat_pid="$(grep -o "automations: chat [0-9]* started in demo-o2c" "$TRACE" | tail -1 | awk "{print \$3}")" &&
  wait_file_has "\"pid\":$chat_pid,\"args\":\[[^]]*\"--project\",\"demo-o2c\"" "$STATE/zeus-starts" 20'
check "the new chat has the result in its message box, not sent" 'wait_for "restore: .* message box text back=true" 20'
act test-keyboard
check "the message box names the automation and holds the result" \
  'wait_for "test keyboard: " 5 && grep "test keyboard: " "$TRACE" | tail -1 | grep -q "Sim job health.*run of .*Two data jobs failed"'
shot 8a-automation-chat
act "test-automation-banner-click:a-5170abcd/$automation_run"
check "a banner click asks the front chat to show that run" \
  'wait_for "automations: show run $automation_run" 5 && wait_for "show run sent=true" 20 && automation_event type=automation-show automation=a-5170abcd run="$automation_run"'
write_automation false
act 'test-post:{"type":"automations-changed"}'
check "no rule on: the LaunchAgent is removed" 'wait_for "launchctl bootout gui/" 10'
stop_app

echo
echo "Scenario 5: the account has no access to one private repo"
start_app noaccess ZEUS_SIM_NO_ACCESS=ApolixBV/celonis-pql
check "the setup window checks this Mac" 'wait_for "setup ended: check=true code=0" 30'
act setup-install
wait_for "setup event: ask anaconda " 40 >/dev/null && act setup-answer-yes
wait_for "setup event: running github-login " 40 >/dev/null && sleep 1 && act setup-enter
check "step 5 (repo-access) fails and names the missing access" 'wait_for "setup event: failed repo-access " 40'
check "the setup stops with an error" 'wait_for "setup ended: check=false code=1" 20'
check "the run ends with end failed, and the result names the failed step" \
  'wait_for "setup event: end failed" 5 && wait_for "setup result: failed(Zeus.SetupSteps.Failure.step(\"repo-access\"))" 5'
shot 7-no-access
check "nothing after step 5 (repo-access) is installed" '[ ! -d "$SANDBOX/.local/node" ] && [ ! -d "$SANDBOX/Code/zeus" ]'
stop_app

echo
echo "Scenario 5b: an EU step fails, and the Standard setup still completes"
# EU mode is for some users only: a failed EU step is a warning. The app tells what EU mode misses when the user switches.
start_app eu-step-fails ZEUS_SIM_GCLOUD_DOWNLOAD_FAIL=1
check "the setup window checks this Mac" 'wait_for "setup ended: check=true code=0" 30'
act setup-install
wait_for "setup event: ask anaconda " 40 >/dev/null && act setup-answer-yes
wait_for "setup event: running github-login " 40 >/dev/null && sleep 1 && act setup-enter
check "step 14 (gcloud) fails: the Google Cloud CLI download fails" 'wait_for "setup event: failed gcloud The download of google-cloud-cli-" 120 && [ ! -e "$SANDBOX/google-cloud-sdk" ]'
check "the later EU steps still run" 'wait_for "setup event: skipped eu-plugins " 30'
check "step 16 (google-sign-in) fails without the Google Cloud CLI, and asks nothing" 'wait_for "setup event: failed google-sign-in The Google Cloud CLI is not installed" 30 && ! grep -q "setup event: ask google-sign-in " "$TRACE"'
check "the setup completes without an error" 'wait_for "setup ended: check=false code=0" 20 && [ "$(grep -c "setup event: failed " "$TRACE")" = 2 ]'
check "the failed EU steps stay failed in a finished setup" \
  'wait_for "setup result: ok" 5 && grep "setup states: " "$TRACE" | tail -1 | grep -q "gcloud=failed .*google-sign-in=failed"'
shot 7b-eu-step-failed
act setup-start
check "Standard mode starts" 'wait_for "page loaded: http://127.0.0.1" $PAGE_LOAD_LIMIT && sleep 1'
act test-mode:eu
check "EU mode names the missing Google Cloud CLI" 'wait_for "mode: EU setup missing: .*the Google Cloud CLI" 10'
act test-alert:1
check "in Terminal use, a failed EU step is a warning, and the steps after it run" \
  'out="$(env HOME="$SANDBOX" PATH="$SANDBOX/.local/bin:$SANDBOX/.local/node/bin:$SIM_DIR/stubs:/usr/bin:/bin" ZEUS_SIM_STATE="$STATE" ZEUS_SIM_PAYLOAD="$SIM_DIR/payload" ZEUS_SIM_INSTALLER="$REPO_DIR/install.sh" ZEUS_SIM_GCLOUD_DOWNLOAD_FAIL=1 bash -c "ZEUS_INSTALL_SOURCED=1 source \"\$1\"; WORK_DIR=\"\$(mktemp -d)\"; run_install_step gcloud; run_install_step eu-plugins; run_install_step google-sign-in; echo after-eu; printf \"%s\\n\" \"\${SUMMARY[@]}\"" _ "$REPO_DIR/install.sh" 2>&1)" && printf "%s" "$out" | grep -q "^after-eu$" && printf "%s" "$out" | grep -q "Warning:.*google-cloud-cli" && printf "%s" "$out" | grep -q "^warning   Google Cloud CLI (not set up; EU mode only)$" && ! printf "%s" "$out" | grep -q "Stopped:"'
blocked="$WORK/eu-config-blocked"
mkdir -p "$blocked/.zeus" "$blocked/.claude/plugins/cache/zeus-editor/zeus-editor/sim/dist"
: >"$blocked/.zeus/eu"
: >"$blocked/.claude/plugins/cache/zeus-editor/zeus-editor/sim/dist/zeus.mjs"
cp "$SIM_DIR/payload/eu-profile.json" "$blocked/.claude/plugins/cache/zeus-editor/zeus-editor/sim/eu-profile.json"
check "an EU step that fails without its own message (an EU config folder that can not be made) is reported failed, and the setup goes on" \
  'out="$(env HOME="$blocked" PATH="$SIM_DIR/stubs:/usr/bin:/bin" ZEUS_INSTALL_APP=1 ZEUS_INSTALL_TEST_EU_VAULT_OPEN=1 bash -c "ZEUS_INSTALL_SOURCED=1 source \"\$1\"; WORK_DIR=\"\$(mktemp -d)\"; run_install_step eu-plugins; echo after-eu; printf \"%s\\n\" \"\${SUMMARY[@]}\"" _ "$REPO_DIR/install.sh" 2>&1)" && [ "$(printf "%s\n" "$out" | grep -c "^@@zeus failed ")" = 1 ] && printf "%s" "$out" | grep -q "^@@zeus failed eu-plugins Zeus plugins of EU mode could not be set up" && printf "%s" "$out" | grep -q "^after-eu$" && printf "%s" "$out" | grep -q "^warning   Zeus plugins of EU mode (not set up; EU mode only)$"'
stop_app
}
