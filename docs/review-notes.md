# Review notes: process ownership

Notes kept with the code so the reasoning outlives the patch. Written after the third
review round on omacom/omarchy-plugin-marketplace#15102 reported that `start` and `stop`
could kill an unrelated FFmpeg session.

## The finding

`stop_stream()` located the stream by searching the process table: `pgrep -f "udp://@:8554"`
filtered down to processes whose executable is `ffmpeg`. Any other ffmpeg reading the same
UDP pattern — a recording, a second viewer, a command someone ran by hand — was treated as
this plugin's stream and received `SIGTERM`, followed by `SIGKILL` a few seconds later.

Reproduced before the fix: with the previous script loaded and a foreign ffmpeg holding a
matching command line, `stop_stream()` killed that process.

## The ownership model now

`start` records `<pid> <start time>` of the ffmpeg it launches in
`$XDG_RUNTIME_DIR/gopro-webcam.ffmpeg`. The start time is field 22 of `/proc/<pid>/stat`:
together with the PID it names one process for the whole boot, because a process that later
reuses the PID starts later, whatever its executable and arguments.

`stop_stream()` opens a pidfd for the recorded PID, verifies the start time after opening it,
and sends `SIGTERM`, then `SIGKILL`, through that descriptor. The pidfd pins the process, so
there is no window between the check and the signal in which a recycled PID could be hit. If
the start time does not match, or the file holds a bare PID, nothing is signalled.
`stop_stream()` removes the PID file after stopping and never removes, rewrites or follows
anything it did not create.

Session transitions — `start` up to recording its ffmpeg, `stop`, the exit cleanup, and lens
or resolution changes — hold `$XDG_RUNTIME_DIR/gopro-webcam.lock` (`flock`), so a concurrent
Start and Stop cannot remove each other's tracking. Long-lived children (ffmpeg, the watchdog)
do not inherit the lock descriptor.

## Fourth round: identity and the final rename

The previous model re-checked identity with heuristics — executable name and command line —
and then signalled by number. Both gaps follow from rule 2 below being applied halfway: the
PID was re-checked, but with a predicate a same-argument ffmpeg also satisfies, and the check
and the `kill` were separate operations. The same applied to the download: `mv --no-clobber`
was checked for "temporary file gone", which is also true when `mv` moved it *into* a
directory that appeared at the target. The result is now checked for what success means: the
target is a regular file with the downloaded file's inode, and `mv -T` treats the target as
a file name throughout.

## Why the construction review missed it

The fix alone would only move the next bug, so the causes are written down.

**1. The trust boundary was drawn around inputs, not around the process table.**
Both earlier findings were about untrusted *data*: file names chosen by the camera, packets
arriving on UDP 8554. Both are attacker-controlled input and both got validation. The process
table was treated as our own namespace. It is not: it is global, shared state that any local
process can enter, and `kill` is a destructive operation on it. Nothing in the review asked
"who owns this PID?" because the question was never framed.

**2. The earlier fix narrowed a predicate instead of re-deriving ownership.**
`cf0ae0f` answered a real observation: `pgrep -f` matched editors, greps and shell wrappers
that merely mentioned the pattern. The fix added an executable filter. That removed the false
positives we could see and left the underlying inference untouched: *if a process matches the
pattern, it is mine.* A symptom-driven patch feels finished because the reported symptom
disappears, and it hides the real question behind a patch that makes the neighbouring case
correct.

**3. The names encoded the assumption.**
`webcam_pids()` and `webcam_running()` read as statements about ownership. A function called
`pid_of_stream_we_started()` would have exposed the gap on the first read. Names are
documentation, and a wrong name is documentation that lies.

**4. Verification was behavioral, on the happy path, with a single stream.**
The stream was verified on real hardware: start, lens, resolution, stop. That validates the
functional contract and cannot observe interference from a second matching process, because
the test never created one. Negative tests need a hostile setup, not a working one.

**5. There was no rule for destructive operations.**
The review covered input validation and privilege, not "what can this command destroy, and is
the target provably mine?". Every `kill`, `rm`, `mv` and overwrite now needs an answer to that
question before the code counts as reviewed.

## Rules adopted

- Destructive operations target a handle this process created — a PID we spawned, a file we
  opened — never something rediscovered by searching. Verify identity immediately before use.
- A recorded identifier is untrusted when it is reused: PIDs, temporary names and paths are
  re-checked, not trusted because we wrote them earlier. Re-check with an exact identity
  (start time, inode), not a description that another object can also match, and act on a
  pinned handle (pidfd) so the check stays true until the action.
- Check the result for what success means, not for the absence of one failure.
- Fix the model, not the symptom: when a predicate produces false positives, ask what it was
  trying to prove instead of tightening its pattern.
- Every fix ships with the test that fails on the old code.
- Review each destructive operation by asking, out loud, what it can destroy.

## Marketplace baseline: the `/dev/null` false positive

The submission scanner flagged `curl ... > /dev/null` as a download whose target is
later executed. It extracts the redirect target (`/dev/null`), then treats any later
segment containing `/dev/null` — that is, every `2>/dev/null` — as an execution sink.
Nothing is executed: the camera replies are JSON parsed by a fixed Python script.

The safe shape the scanner documents ("capture first, pass as an argument") is also the
cleaner code, so both call sites changed: `api()` captures the body in a local variable
instead of redirecting it, and `webcam_status()` relies on `curl -s` instead of
`2>/dev/null`. Behaviour is unchanged — `api` still returns curl's exit status, so
`if api ...` and `api ... || true` keep working.

The remaining capabilities (`privilege` for `modprobe`, `service-management` for the
WirePlumber restart) are real and documented in the README; they force
`review-required`, which is expected.

## The UDP buffer was 150x larger than intended

`fifo_size` counts 188-byte packets, and the value was `50000000`. Multiplied out that
overflows a 32-bit int, so ffmpeg allocated about 810 MB instead of the 9.4 GB the
number suggests — confirmed by comparing `VmSize` with and without the option on a
listening socket. The option is gone: the default (28672 packets, 5.4 MB) is enough,
because the ring only absorbs jitter and adds no latency while ffmpeg keeps up.

## The camera can accept a change it cannot deliver

HERO12 answers 200 to `/gopro/webcam/start?res=7` and keeps streaming 1920x1080,
and answers 400 to `res=4`. The panel used to report the value it had requested,
so it showed 720p while the loopback device delivered 1080p, and a rejected
change left the webcam down with the state file describing a stream that did not
exist.

`status --json` now reads the format the loopback device is actually delivering
(`v4l2-ctl --get-fmt-video`) and only falls back to the request when ffmpeg has
not configured the device yet. `change_stream` compares the delivered size with
the requested one, reverts the state file, and brings the previous stream back
when the camera rejects the change. `test/status.sh` covers the device, the
fallback and the no-stream cases.

## Updating while the webcam is running

Versions before `1b7e065` recorded no PID file. A stock update fast-forwards the plugin
while the old `ffmpeg` keeps running, detached from the shell that started it. The new
helper had no handle to that process, so `stop` sent the camera stop, removed the state
file, reported success, and left the orphan holding `/dev/video42` and UDP 8554. The next
`start` then failed with "Device or resource busy", and `lens`/`res` refused to run.

`adopt_untracked_stream()` recovers that one handle, and only under conditions that make
it the stream rather than a lookalike:

- there is no PID file and `$STATE` still claims a stream;
- the candidate runs as `ffmpeg`, belongs to the current user, and has the stream's UDP
  URL and device on its command line;
- the candidate actually holds `$DEVICE` open, so a command line that merely mentions the
  strings (a recording, an editor, a wrapper) is not enough.

The recovered PID is recorded with its start time, and the normal pidfd path does the
signalling. This is a migration, not a return to searching the process table: it exists
because the older version left no handle, and it never runs once a PID file exists.
`test/process-ownership.sh` covers both sides — a lookalike without the device open is not
adopted, and a real orphan is recovered and stopped.

## Camera replies are size-capped

Every status poll fetched `/gopro/camera/state` with only a time limit and stored the
whole body in a shell variable before parsing it. Anything answering on the camera's USB
network address could stream an endless body for ten seconds on every poll and exhaust
user memory.

All camera requests now go through `fetch()`, which caps the reply before it is buffered:

- `--max-filesize` rejects a body whose declared `Content-Length` is too large, before
  any of it is read;
- `head -c` bounds a body sent without a length, which `--max-filesize` cannot see in
  advance;
- a reply over the cap is a failure, never truncated JSON handed to the parser. The length
  is measured with a sentinel appended inside the command substitution, so a final newline
  cannot be stripped and hide the one byte over the cap. This check matters on curl versions
  that only enforce `--max-filesize` against a declared `Content-Length`.
- `curl`'s exit status is read from `PIPESTATUS`, so a failed request fails `fetch()`
  on its own instead of relying on the script's `pipefail`.

The cap is 64 KiB for control and state replies, which are a few hundred bytes (and
`status_json` passes the state to python as one argument, limited to 128 KiB), and
16 MiB for the media list, which grows with the number of files on the SD card.
`test/camera-replies.sh` runs `curl` against a local fake camera that sends 64 MiB both
with and without a `Content-Length`, plus replies of exactly the cap and one byte over
it, the latter also with curl's own size check removed, and an unreachable camera
with `pipefail` turned off.

## Downloads abort when the camera stalls

The video download only failed on HTTP errors. A camera that kept the connection open and
stopped sending left `download` waiting forever, with a temporary file in the destination.

A total deadline would be wrong here: a large video over USB legitimately takes minutes. The
transfer is bounded by progress instead: `--connect-timeout 10`, and `--speed-limit`/
`--speed-time` abort it after `DOWNLOAD_STALL_SEC` (60 s) below `DOWNLOAD_MIN_RATE`
(1 KiB/s). The existing failure path removes the temporary file. `test/download.sh` runs a
real `curl` against a local camera that sends 4 KiB of a 1 GiB file and goes silent, under
an outer `timeout`, so a regression fails the test instead of hanging it.

## Running the test

```bash
./test/process-ownership.sh
./test/download.sh
./test/status.sh
./test/camera-replies.sh
```

All four load the plugin's shell functions without running the CLI dispatch and redirect their
paths to a temporary directory.

`process-ownership.sh` uses real ffmpeg processes as stand-ins for "our stream", "a foreign
ffmpeg that matches the old pattern", and "a recycled PID", including one with the stream's
exact arguments, and checks that `stop` waits for a session holding the lock. It also covers
the update path: a lookalike that only mentions the device is not adopted, and a stream left
by an older version is recovered and stopped. Fifteen assertions; exits 77 when ffmpeg is not
installed.

`download.sh` stubs the camera and changes the destination during the download: an existing
file, a directory and a symlink to a directory must all fail without leaving anything behind.
