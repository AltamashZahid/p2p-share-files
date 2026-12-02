#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Throughput and memory benchmark: one sender -> one receiver.
#
#   bash tests/bench.sh [file size in MB] [runs] [work dir]
#
# Reports, per run and as the median: time to hash the file, end-to-end transfer
# time (including connection setup), throughput, and the peak resident memory
# (RSS / working set) of the sender and receiver processes.
# Runs on Linux/macOS and in Git Bash on Windows.
# ---------------------------------------------------------------------------
set -u
cd "$(dirname "$0")/.."
BUILD="$PWD/build"
SIZE_MB="${1:-500}"
RUNS="${2:-3}"
WORK="${3:-$(mktemp -d)}"
PORT=8766
EXE=""; [ -f "$BUILD/p2pshare.exe" ] && EXE=".exe"
P2P="$BUILD/p2pshare$EXE"
mkdir -p "$WORK" && cd "$WORK" || exit 1

pid_of() { if [ -r "/proc/$1/winpid" ]; then cat "/proc/$1/winpid"; else echo "$1"; fi; }
kill_hard() { if command -v taskkill >/dev/null; then taskkill //PID "$1" //F >/dev/null 2>&1; else kill -9 "$1" 2>/dev/null; fi; }
alive() { if command -v tasklist >/dev/null; then tasklist //FI "PID eq $1" 2>/dev/null | grep -q p2pshare; else kill -0 "$1" 2>/dev/null; fi; }
rss_kb() {  # resident memory of a process in KB
  if command -v tasklist >/dev/null; then
    tasklist //FI "PID eq $1" //FO CSV //NH 2>/dev/null | awk -F'","' 'NF>4 {gsub(/[^0-9]/, "", $5); print $5}'
  else
    ps -o rss= -p "$1" 2>/dev/null | tr -d ' '
  fi
}
now_ms() { date +%s%3N; }
median() { sort -n | awk '{a[NR]=$1} END {print (NR % 2) ? a[(NR+1)/2] : (a[NR/2] + a[NR/2+1]) / 2}'; }

"$BUILD/p2pshare-signal$EXE" --port $PORT > server.log 2>&1 & SERVER=$(pid_of $!)
sleep 1
head -c $((SIZE_MB * 1024 * 1024)) /dev/urandom > bench.bin
EXPECTED=$(sha256sum bench.bin | cut -c1-64)
echo "Benchmark: $SIZE_MB MB, $RUNS runs, one sender -> one receiver"
printf "%-4s %10s %12s %10s %14s %14s %6s\n" run "hash (s)" "transfer (s)" "MB/s" "sender RSS MB" "receiver RSS MB" ok

for run in $(seq 1 "$RUNS"); do
  rm -rf out sender.log receiver.log
  t0=$(now_ms)
  "$P2P" send bench.bin --server "ws://127.0.0.1:$PORT" > sender.log 2>&1 & SENDER=$(pid_of $!)
  for _ in $(seq 1 600); do grep -q 'p2pshare://' sender.log && break; sleep 0.05; done
  t1=$(now_ms)
  LINK=$(grep -o 'p2pshare://[^ ]*' sender.log | head -1)
  "$P2P" get "$LINK" --out out --exit-when-done > receiver.log 2>&1 & RECEIVER=$(pid_of $!)
  peak_s=0; peak_r=0
  while alive "$RECEIVER"; do
    s=$(rss_kb "$SENDER"); r=$(rss_kb "$RECEIVER")
    [ -n "$s" ] && [ "$s" -gt "$peak_s" ] && peak_s=$s
    [ -n "$r" ] && [ "$r" -gt "$peak_r" ] && peak_r=$r
    grep -q "Download complete" receiver.log && break
    sleep 0.2
  done
  t2=$(now_ms)
  for _ in $(seq 1 50); do alive "$RECEIVER" || break; sleep 0.1; done
  kill_hard "$SENDER"; kill_hard "$RECEIVER"
  ok=no; [ -f out/bench.bin ] && [ "$(sha256sum out/bench.bin | cut -c1-64)" = "$EXPECTED" ] && ok=yes
  hash_s=$(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.2f", (b - a) / 1000}')
  xfer_s=$(awk -v a="$t1" -v b="$t2" 'BEGIN {printf "%.2f", (b - a) / 1000}')
  mbps=$(awk -v m="$SIZE_MB" -v s="$xfer_s" 'BEGIN {printf "%.1f", m / s}')
  printf "%-4s %10s %12s %10s %14s %14s %6s\n" "$run" "$hash_s" "$xfer_s" "$mbps" \
    "$((peak_s / 1024))" "$((peak_r / 1024))" "$ok"
  echo "$hash_s $xfer_s $mbps $((peak_s / 1024)) $((peak_r / 1024))" >> results.txt
  sleep 1
done

echo
printf "median: hash %ss, transfer %ss, %s MB/s, sender RSS %s MB, receiver RSS %s MB\n" \
  "$(cut -d' ' -f1 results.txt | median)" "$(cut -d' ' -f2 results.txt | median)" \
  "$(cut -d' ' -f3 results.txt | median)" "$(cut -d' ' -f4 results.txt | median)" \
  "$(cut -d' ' -f5 results.txt | median)"
kill_hard "$SERVER"
sleep 2
rm -rf bench.bin out results.txt
