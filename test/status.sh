#!/usr/bin/env bash
# Regression test for "status --json": the reported resolution must be the one
# the loopback device is actually delivering, not the one that was requested.
# HERO12 answers 200 to res=7 and keeps streaming 1080p, so the state file alone
# is not a trustworthy source.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gopro-status-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0
ok()  { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n' "$1"; fail=$((fail + 1)); }

sed -n '1,/^cmd=\${1:-start}/p' "$ROOT/bin/gopro-webcam" | sed '$d' > "$WORK/lib.sh"
# shellcheck disable=SC1090
source "$WORK/lib.sh"
set +e   # lib.sh enables errexit; assertions must keep running after a failure

STATE="$WORK/state"
printf '%s\n%s\n' "/gopro/webcam/start?res=7&fov=0&port=8554" "$$" > "$STATE"

find_camera() { :; }
json() { echo '{"status":{"1":1,"70":80,"54":1048576,"10":0},"settings":{"43":0}}'; }
webcam_status() { echo 2; }
webcam_running() { return 0; }

# v4l2-ctl reports whatever size the fake device is delivering.
v4l2-ctl() { printf 'Format Video Capture:\n\tWidth/Height      : %s\n' "$FAKE_WH"; }

FAKE_WH=1920/1080
got=$(status_json)
[[ $got == *'"res": "1080"'* ]] \
  && ok "reports the size the device delivers, not the requested one" \
  || bad "reported $got instead of 1080"

FAKE_WH=1280/720
got=$(status_json)
[[ $got == *'"res": "720"'* ]] \
  && ok "follows the device when the size really changes" \
  || bad "reported $got instead of 720"

# No producer has configured the device yet: fall back to the request.
v4l2-ctl() { return 1; }
got=$(status_json)
[[ $got == *'"res": "720"'* ]] \
  && ok "falls back to the requested size when the device has no format" \
  || bad "reported $got instead of the requested 720"

# No stream at all: the request is the only information available.
webcam_running() { return 1; }
got=$(status_json)
[[ $got == *'"res": "720"'* && $got == *'"process": false'* ]] \
  && ok "reports the requested size when no stream is running" \
  || bad "reported $got with no stream"

printf '\npassed=%d failed=%d\n' "$pass" "$fail"
(( fail > 0 )) && exit 1
exit 0
