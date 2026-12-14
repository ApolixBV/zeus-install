#!/bin/bash
# Unit test of the app's side of shared cleared files (app/Sources/Zeus/FileSharingCore.swift): the signed message and its
# Ed25519 signature, the file policy text, the version gate, the restart rule of the activation, the records in ~/.zeus, and the
# profile change (main.swift). With ZEUS_TEST_ZEUS_REPO set to a Zeus folder, the records are also checked by Zeus's own verifier
# (scripts/file_trust.py). app/test/sim/run.sh --share tests the transition in the real app.
set -uo pipefail
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(cd "$TEST_DIR/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zeus-file-sharing.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if ! swiftc "$APP_DIR/Sources/Zeus/FileSharingCore.swift" "$TEST_DIR/main.swift" -o "$WORK/file-sharing" 2>"$WORK/build.log"; then
  cat "$WORK/build.log"
  exit 1
fi
mkdir "$WORK/records"
ZEUS_TEST_RECORDS="$WORK/records" "$WORK/file-sharing" || exit 1

ZEUS_REPO="${ZEUS_TEST_ZEUS_REPO:-}"
if [ -z "$ZEUS_REPO" ] || [ ! -f "$ZEUS_REPO/scripts/file_trust.py" ]; then
  echo "  SKIP Zeus's own verifier: ZEUS_TEST_ZEUS_REPO does not name a Zeus folder"
  exit 0
fi
python3 -I - "$ZEUS_REPO/scripts" "$WORK/records" <<'PY' || exit 1
import json, sys
sys.path.insert(0, sys.argv[1])
import file_trust
folder = sys.argv[2]
key = file_trust.read_public_key(folder + "/legacy-app-public-key")
activation = json.load(open(folder + "/legacy-activation.json"))
approval = json.load(open(folder + "/legacy-approvals/acme--0a1b2c3d.json"))
tampered = dict(approval, sha256="1" * 64)
checks = {
    "Zeus verifies the activation record": file_trust.valid(key, activation["signature"], "legacy-activation", str(activation["contract"]), activation["file_policy"], "restarted"),
    "Zeus verifies the approval": file_trust.valid(key, approval["signature"], "legacy-approval", approval["project"], approval["id"], approval["sha256"]),
    "Zeus refuses an approval of other bytes": not file_trust.valid(key, tampered["signature"], "legacy-approval", tampered["project"], tampered["id"], tampered["sha256"]),
}
for name, ok in checks.items():
    print(("  PASS " if ok else "  FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
