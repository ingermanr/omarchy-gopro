#!/usr/bin/env bash
# Regression test for camera HTTP replies: a peer on the camera's USB network must not
# be able to make the plugin buffer an unbounded body. Every camera fetch is capped,
# and a reply over the cap fails instead of being parsed.
#
# A local HTTP server stands in for the camera; curl runs for real against it.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gopro-replies-test.XXXXXX")
SERVER_PID=""
trap '[[ -n $SERVER_PID ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$WORK"' EXIT
pass=0 fail=0
ok()  { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n' "$1"; fail=$((fail + 1)); }

# Fake camera. /big-length declares a Content-Length; /big-chunked streams without one,
# which curl's --max-filesize cannot see in advance. Both send 64 MiB.
cat > "$WORK/server.py" <<'EOF'
import http.server, sys

STATE = b'{"status":{"1":1,"70":80,"54":1048576,"10":0},"settings":{"43":0}}'
BIG = 64 * 1024 * 1024
CHUNK = b"7" * 65536
# Larger than the generic cap, as on a well-filled SD card; still a valid listing.
MEDIA = ('{"media":[{"d":"100GOPRO","fs":[' + ",".join(
    '{"n":"GX%06d.MP4","cre":"1700000000","mod":"1700000000","s":"123456789"}' % i
    for i in range(5000)) + ']}]}').encode()

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send_big(self, length):
        self.send_response(200)
        if length:
            self.send_header("Content-Length", str(BIG))
        else:
            self.send_header("Connection", "close")
        self.end_headers()
        try:
            for _ in range(BIG // len(CHUNK)):
                self.wfile.write(CHUNK)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True
    def do_GET(self):
        mode = open(sys.argv[2]).read().strip()
        if mode == "big-length":
            return self.send_big(True)
        if mode == "big-chunked":
            return self.send_big(False)
        if mode.startswith("exact:"):
            # Body of exactly N bytes ending in a newline, sent without a Content-Length
            # so only fetch's own length check can judge it.
            n = int(mode[6:])
            self.send_response(200)
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"7" * (n - 1) + b"\n")
            self.close_connection = True
            return
        body = {"/gopro/webcam/status": b"1:2", "/gopro/media/list": MEDIA}.get(self.path, STATE)
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF
echo small > "$WORK/mode"
coproc SERVER { exec python3 -I "$WORK/server.py" x "$WORK/mode"; }
read -r -t 10 PORT <&"${SERVER[0]}" || { echo "fake camera did not start" >&2; exit 1; }

sed -n '1,/^cmd=\${1:-start}/p' "$ROOT/bin/gopro-webcam" | sed '$d' > "$WORK/lib.sh"
# shellcheck disable=SC1090
source "$WORK/lib.sh"
set +e   # lib.sh enables errexit; assertions must keep running after a failure
# shellcheck disable=SC2034  # read by the sourced helper
CAM="http://127.0.0.1:$PORT"
# shellcheck disable=SC2034  # read by the sourced helper
STATE="$WORK/state"
find_camera() { :; }
webcam_running() { return 1; }

# Normal replies still pass through unchanged.
out=$(json /gopro/camera/state); rc=$?
[[ $rc == 0 && $out == *'"settings"'* ]] && ok "json passes a normal reply" || bad "json normal reply (rc=$rc)"
[[ $(webcam_status) == 2 ]] && ok "webcam_status parses a normal reply" || bad "webcam_status normal reply"
out=$(status_json)
[[ $out == *'"connected": true'* && $out == *'"battery": 80'* ]] \
  && ok "status --json reports a normal camera" || bad "status --json normal camera: $out"

out=$(media_paths); rc=$?
[[ $rc == 0 && $(wc -l <<<"$out") == 5000 && ${out%%$'\n'*} == 100GOPRO/GX000000.MP4 ]] \
  && ok "media_paths reads a listing larger than the generic cap" || bad "media_paths (rc=$rc)"

# Boundary: a reply of exactly REPLY_MAX bytes is accepted; one byte more is rejected,
# even when that extra byte is a newline that command substitution would strip.
echo "exact:$REPLY_MAX" > "$WORK/mode"
json /gopro/camera/state >/dev/null 2>&1 \
  && ok "json accepts a reply of exactly the cap" || bad "json rejected a reply of exactly the cap"
echo "exact:$((REPLY_MAX + 1))" > "$WORK/mode"
json /gopro/camera/state >/dev/null 2>&1 \
  && bad "json accepted a reply one byte over the cap ending in a newline" \
  || ok "json rejects a reply one byte over the cap ending in a newline"
# Older curl only enforces --max-filesize against a declared Content-Length, so fetch's
# own length check must catch the same reply on its own.
curl() {
  local args=() arg skip=""
  for arg in "$@"; do
    if [[ -n $skip ]]; then skip=""; continue; fi
    if [[ $arg == --max-filesize ]]; then skip=1; continue; fi
    args+=("$arg")
  done
  command curl "${args[@]}"
}
json /gopro/camera/state >/dev/null 2>&1 \
  && bad "json accepted a reply one byte over the cap without curl's size check" \
  || ok "json rejects a reply one byte over the cap without curl's size check"
unset -f curl

# A failed request must fail fetch() on its own, not only because the plugin happens to
# enable pipefail.
echo small > "$WORK/mode"
( set +o pipefail; CAM="http://127.0.0.1:1"; json /gopro/camera/state ) >/dev/null 2>&1 \
  && bad "json reports success for an unreachable camera without pipefail" \
  || ok "json fails for an unreachable camera without pipefail"
# shellcheck disable=SC2034  # read by the sourced helper
( set +o pipefail; CAM="http://127.0.0.1:1"; api /gopro/camera/keep_alive ) >/dev/null 2>&1 \
  && bad "api reports success for an unreachable camera without pipefail" \
  || ok "api fails for an unreachable camera without pipefail"

for mode in big-length big-chunked; do
  echo "$mode" > "$WORK/mode"
  out=$(json /gopro/camera/state 2>/dev/null); rc=$?
  (( rc != 0 && ${#out} <= 1048576 )) \
    && ok "json rejects an oversized reply ($mode)" || bad "json accepted ${#out} bytes ($mode, rc=$rc)"
  api /gopro/camera/keep_alive 2>/dev/null; rc=$?
  (( rc != 0 )) && ok "api rejects an oversized reply ($mode)" || bad "api accepted an oversized reply ($mode)"
  out=$(webcam_status 2>/dev/null)
  (( ${#out} <= 64 )) && ok "webcam_status stays bounded ($mode)" || bad "webcam_status returned ${#out} bytes ($mode)"
  out=$(status_json 2>/dev/null)
  [[ $out == '{"connected": false}' ]] \
    && ok "status --json reports disconnected ($mode)" || bad "status --json with oversized reply: ${out:0:80}"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
