#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# End-to-end tests for the native build: real processes, real WebRTC.
#
#   bash tests/e2e.sh [work dir] [file size in MB]
#
# Runs on Linux/macOS and in Git Bash on Windows. Needs ~4x the file size of
# free disk space in the work dir (default: a temp dir). The swarm tests use
# their own sizes: MESH_MB (13-peer test, default 30) and RARE_MB (sender
# leaves early, default 100); CI lowers them for its small machines.
# ---------------------------------------------------------------------------
set -u
cd "$(dirname "$0")/.."
BUILD="$PWD/build"
WORK="${1:-$(mktemp -d)}"
SIZE_MB="${2:-200}"
MESH_MB="${MESH_MB:-30}"
RARE_MB="${RARE_MB:-100}"
PORT=8765
SERVER="ws://127.0.0.1:$PORT"
EXE=""; [ -f "$BUILD/p2pshare.exe" ] && EXE=".exe"
P2P="$BUILD/p2pshare$EXE"
SIGNAL="$BUILD/p2pshare-signal$EXE"
mkdir -p "$WORK" && cd "$WORK" || exit 1

PASSED=0; FAILED=0
T0=$(date +%s)
elapsed() { echo "at $(($(date +%s) - T0))s"; }  # time since the suite started
# In GitHub Actions, results also become annotations (visible without logging in).
note() { [ -n "${GITHUB_ACTIONS:-}" ] && echo "::$1 title=e2e::$2"; return 0; }
pass() { local t; t=$(elapsed); echo "PASS  $1 [$t]"; note notice "PASS $1 [$t]"; PASSED=$((PASSED + 1)); }
fail() { local t; t=$(elapsed); echo "FAIL  $1 [$t]"; note error "FAIL $1 [$t]"; FAILED=$((FAILED + 1)); }
begin() { echo "...   $1"; note notice "start: $1"; }

# Process helpers that work with Git Bash (Windows PIDs) and POSIX shells.
pid_of() { if [ -r "/proc/$1/winpid" ]; then cat "/proc/$1/winpid"; else echo "$1"; fi; }
kill_hard() { if command -v taskkill >/dev/null; then taskkill //PID "$1" //F >/dev/null 2>&1; else kill -9 "$1" 2>/dev/null; fi; }
alive() { if command -v tasklist >/dev/null; then tasklist //FI "PID eq $1" 2>/dev/null | grep -q p2pshare; else kill -0 "$1" 2>/dev/null; fi; }
wait_gone() { for _ in $(seq 1 600); do alive "$1" || return 0; sleep 0.5; done; return 1; }
stop_all() { for p in ${PIDS:-}; do kill_hard "$p"; done; PIDS=""; }
trap stop_all EXIT

start_server() { "$SIGNAL" --port $PORT > "server-$1.log" 2>&1 & SERVER_PID=$(pid_of $!); PIDS="${PIDS:-} $SERVER_PID"; sleep 1; }
start_sender() { "$P2P" send test.bin --server "$SERVER" "$@" >> sender.log 2>&1 & SENDER_PID=$(pid_of $!); PIDS="$PIDS $SENDER_PID"; }
start_get() { "$P2P" get "$LINK" --out "$1" --exit-when-done > "$1.log" 2>&1 & GET_PID=$(pid_of $!); PIDS="$PIDS $GET_PID"; }
wait_link() { for _ in $(seq 1 120); do LINK=$(grep -o 'p2pshare://[^ ]*' sender.log | head -1); [ -n "$LINK" ] && return 0; sleep 0.5; done; return 1; }
chunks() { tr '\r' '\n' < "$1" | grep -oE '[0-9]+/[0-9]+ chunks' | tail -1 | cut -d/ -f1; }
percent() { tr '\r' '\n' < "$1" | grep -oE '^\[[a-z]+\] [0-9]+' | tail -1 | grep -oE '[0-9]+$'; }
wait_percent() { for _ in $(seq 1 1200); do p=$(percent "$1"); [ -n "$p" ] && [ "$p" -ge "$2" ] && return 0; sleep 0.1; done; return 1; }
same_file() { [ -f "$1" ] && [ "$(sha256sum "$1" | cut -c1-64)" = "$EXPECTED" ]; }
fresh() { stop_all; rm -rf out* ./*.log; }

echo "Work dir: $WORK  ($SIZE_MB MB test file)"
head -c $((SIZE_MB * 1024 * 1024 + 4321)) /dev/urandom > test.bin
EXPECTED=$(sha256sum test.bin | cut -c1-64)

# 1. Unit tests
"$BUILD/p2pshare-tests$EXE" > unit.log 2>&1 && pass "unit tests ($(tail -1 unit.log))" || fail "unit tests"

# 2. Transfer + wrong key + 3-peer mesh
fresh; start_server mesh; start_sender; wait_link
"$P2P" get "${LINK%%#key=*}#key=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" --out outBad > outBad.log 2>&1
grep -q "wrong #key" outBad.log && [ ! -e "outBad/test.bin" ] && pass "wrong key is rejected" || fail "wrong key"
# The link's id= pins the file: a file list that doesn't match it is ignored and nothing is written.
WRONG_ID="${LINK%%&id=*}&id=00000000000000000000000000000000"
"$P2P" get "$WRONG_ID" --out outWrongId > outWrongId.log 2>&1 & W=$(pid_of $!); PIDS="$PIDS $W"
for _ in $(seq 1 60); do grep -q "doesn't match the file in the link" outWrongId.log && break; sleep 0.25; done
sleep 1; kill_hard "$W"
case "$LINK" in *"&id="*) HAS_ID=1 ;; *) HAS_ID=0 ;; esac
grep -q "doesn't match the file in the link" outWrongId.log && [ "$HAS_ID" -eq 1 ] && [ ! -e outWrongId/test.bin ] &&
  [ ! -e outWrongId/test.bin.part ] && pass "link id= pins the file: a mismatching file list is ignored, nothing written" ||
  fail "file id pinning"
start_get outB; PEER_B=$GET_PID
wait_percent outB.log 25
start_get outC; PEER_C=$GET_PID
wait_gone "$PEER_B"; wait_gone "$PEER_C"
FROM=$(tr '\r' '\n' < outC.log | grep '^\[complete\]' | tail -1 | grep -o 'from .*')
if same_file outB/test.bin && same_file outC/test.bin && echo "$FROM" | grep -q 'sender' && [ "$(echo "$FROM" | tr ',' '\n' | wc -l)" -ge 2 ]; then
  pass "mesh: two peers byte-identical; third peer received $FROM"
else
  fail "mesh ($FROM)"
fi

# 3. Receiver crash -> restart resumes from saved chunks
fresh; start_server a; start_sender; wait_link
start_get outA; wait_percent outA.log 40; BEFORE=$(chunks outA.log)
kill_hard "$GET_PID"; sleep 1
timeout 300 "$P2P" get "$LINK" --out outA --exit-when-done > outA2.log 2>&1
RESUMED=$(grep -o 'Resuming: [0-9]* of [0-9]*' outA2.log)
same_file outA/test.bin && [ -n "$RESUMED" ] && pass "receiver crash at $BEFORE chunks -> '$RESUMED'" || fail "receiver resume"

# 4. Sender crash -> receiver pauses -> sender --resume -> receiver continues
fresh; rm -f sender.log; start_server b; start_sender; wait_link
start_get outB; wait_percent outB.log 40; BEFORE=$(chunks outB.log)
kill_hard "$SENDER_PID"; sleep 8
PAUSED=$(grep -c 'Connection lost' outB.log)
start_sender --resume "$LINK"
wait_gone "$GET_PID"
LOWEST=$(tr '\r' '\n' < outB.log | grep -oE '[0-9]+/[0-9]+ chunks' | cut -d/ -f1 |
  awk -v b="$BEFORE" 'seen || $1 >= b {seen=1; if (min == "" || $1 < min) min = $1} END {print min}')
same_file outB/test.bin && [ "$PAUSED" -ge 1 ] && [ "$LOWEST" -ge "$BEFORE" ] &&
  pass "sender crash at $BEFORE chunks: receiver paused, then resumed (never below $LOWEST)" || fail "sender resume"

# 5. Signaling server dies mid-transfer: direct links keep going
fresh; rm -f sender.log; start_server c; start_sender; wait_link
start_get outC; wait_percent outC.log 20
kill_hard "$SERVER_PID"; AT=$(percent outC.log); sleep 3; LATER=$(percent outC.log)
start_server c2
wait_gone "$GET_PID"
same_file outC/test.bin && [ "$LATER" -gt "$AT" ] &&
  pass "signaling server killed at $AT%: reached $LATER% without it, then finished" || fail "signaling outage"

# Helpers for the swarm tests
max_peers() { cat "$@" 2>/dev/null | tr '\r' '\n' | grep -oE '\| [0-9]+ peers' | grep -oE '[0-9]+' | sort -n | tail -1; }
sent_bytes() {  # last "sent X UNIT" on the sender's status line, in bytes
  tr '\r' '\n' < sender.log | grep -oE 'sent [0-9.]+ [KMGT]?B' | tail -1 |
    awk '{u = $3; m = 1; if (u == "KB") m = 1024; if (u == "MB") m = 1048576; if (u == "GB") m = 1073741824; printf "%d", $2 * m}'
}
complete() { grep -q "Download complete" "$1" 2>/dev/null; }

# 6. Partial mesh: 13 peers, each told to keep 3 links (accepting at most 5)
fresh; rm -f sender.log; start_server mesh2
begin "partial mesh ($MESH_MB MB, 13 peers)"
head -c $((MESH_MB * 1024 * 1024 + 99)) /dev/urandom > test.bin; EXPECTED=$(sha256sum test.bin | cut -c1-64)
start_sender --neighbours 3; wait_link
GUESTS=""
for n in $(seq 1 12); do
  "$P2P" get "$LINK" --out "big$n" --neighbours 3 --exit-when-done > "big$n.log" 2>&1 &
  G=$(pid_of $!); PIDS="$PIDS $G"; GUESTS="$GUESTS $G"; sleep 0.3
done
for g in $GUESTS; do wait_gone "$g"; done
OK=0; for n in $(seq 1 12); do same_file "big$n/test.bin" && OK=$((OK + 1)); done
MAXLINKS=$(max_peers sender.log big*.log)
RELAYED=$(cat big*.log | tr '\r' '\n' | grep '^\[complete\]' | grep -c 'from [0-9a-f]\{6\}\|, [0-9a-f]\{6\}')
[ "$OK" -eq 12 ] && [ "${MAXLINKS:-99}" -le 5 ] &&
  pass "partial mesh: 12/12 receivers byte-identical in a 13-peer swarm; max links per peer $MAXLINKS (limit 5); $RELAYED received from other receivers" ||
  fail "partial mesh ($OK/12 complete, max links $MAXLINKS)"

# 7. Rarest-first: the sender leaves after uploading 1.5x the file; the swarm must still finish
fresh; rm -f sender.log; start_server rare
begin "rarest-first ($RARE_MB MB, sender leaves early)"
head -c $((RARE_MB * 1024 * 1024 + 7)) /dev/urandom > test.bin; EXPECTED=$(sha256sum test.bin | cut -c1-64)
SIZE=$(stat -c %s test.bin)
start_sender; wait_link
GUESTS=""
for n in 1 2 3 4; do  # no --exit-when-done: finished peers keep seeding to the others
  "$P2P" get "$LINK" --out "rare$n" > "rare$n.log" 2>&1 &
  G=$(pid_of $!); PIDS="$PIDS $G"; GUESTS="$GUESTS $G"
done
for _ in $(seq 1 1200); do s=$(sent_bytes); [ -n "$s" ] && [ "$s" -ge $((SIZE * 3 / 2)) ] && break; sleep 0.1; done
SENT=$(sent_bytes); kill_hard "$SENDER_PID"
for _ in $(seq 1 600); do
  done_count=0; for n in 1 2 3 4; do complete "rare$n.log" && done_count=$((done_count + 1)); done
  [ "$done_count" -eq 4 ] && break; sleep 0.5
done
OK=0; for n in 1 2 3 4; do same_file "rare$n/test.bin" && OK=$((OK + 1)); done
[ "$OK" -eq 4 ] &&
  pass "rarest-first: sender killed after sending $((SENT * 100 / SIZE))% of the file; 4/4 receivers still finished from each other" ||
  fail "rarest-first ($OK/4 finished after the sender left at $((SENT * 100 / SIZE))%)"

stop_all
for _ in 1 2 3 4 5; do  # Windows releases file handles of killed processes asynchronously
  sleep 2; rm -rf "$WORK"/test.bin "$WORK"/out* "$WORK"/big* "$WORK"/rare* 2>/dev/null && break
done
echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
