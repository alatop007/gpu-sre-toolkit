#!/usr/bin/env bash
set -uo pipefail

# MPS against plain time-slicing, measured on whatever GPU this host has.
#
# The setup matters more than the numbers. Each client launches a SMALL kernel,
# only a couple of blocks, so one process cannot fill the SMs. That leftover
# capacity is precisely what MPS can use and default time-slicing cannot:
#
#   without MPS  each process gets its own CUDA context, the driver interleaves
#                them, and N processes share roughly one process's throughput
#   with MPS     clients funnel through one server context and their kernels run
#                genuinely concurrently, so aggregate throughput scales
#
# If you enlarge the kernel until one process saturates the GPU, the difference
# disappears. That is not MPS failing, it is MPS having nothing left to exploit,
# and it is the most useful thing to understand about when to reach for it.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENTS="${MPS_CLIENTS:-4}"
BLOCKS="${MPS_BLOCKS:-2}"
SECS="${MPS_SECONDS:-8}"
ITERS="${MPS_ITERS:-400000}"
export CUDA_MPS_PIPE_DIRECTORY="${CUDA_MPS_PIPE_DIRECTORY:-/tmp/nvidia-mps}"
export CUDA_MPS_LOG_DIRECTORY="${CUDA_MPS_LOG_DIRECTORY:-/tmp/nvidia-mps-log}"

command -v nvidia-cuda-mps-control >/dev/null || {
  echo "nvidia-cuda-mps-control not found. it ships with the driver utilities." >&2; exit 1; }
nvidia-smi -L >/dev/null 2>&1 || { echo "no usable GPU on this host" >&2; exit 1; }

# the daemon is global to the GPU. never leave it running: it changes how every
# other CUDA process on this machine gets scheduled.
# unconditional and idempotent. do NOT gate this on pgrep: `pgrep -f` matches any
# command line containing the string, including the very shell that runs the
# check, so it happily reports a daemon that is not there. Sending quit to a
# daemon that does not exist is harmless and prints "Cannot find MPS control
# daemon process", which is why the output is swallowed.
stop_mps() {
  echo quit | nvidia-cuda-mps-control >/dev/null 2>&1 || true
  sleep 1
}
trap stop_mps EXIT INT TERM
stop_mps

run_one() {
  python3 "$HERE/gpu-mps-client.py" "$BLOCKS" "$SECS" "$ITERS" 2>/dev/null
}

run_round() {
  local label="$1" pids=() total=0 out
  local tmp; tmp="$(mktemp -d)"
  for i in $(seq "$CLIENTS"); do
    python3 "$HERE/gpu-mps-client.py" "$BLOCKS" "$SECS" "$ITERS" > "$tmp/$i" 2>"$tmp/$i.err" &
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p" || true; done
  for i in $(seq "$CLIENTS"); do
    out="$(cat "$tmp/$i" 2>/dev/null)"
    [[ "$out" =~ ^[0-9]+$ ]] && total=$(( total + out )) || {
      echo "  client $i produced no result:" >&2; head -2 "$tmp/$i.err" >&2; }
  done
  rm -rf "$tmp"
  printf '  %-22s %6d launches across %s clients\n' "$label" "$total" "$CLIENTS" >&2
  echo "$total"
}

echo "card: $(nvidia-smi --query-gpu=name,compute_cap --format=csv,noheader)"
echo "$CLIENTS clients, ${BLOCKS}-block kernel, ${SECS}s each. a small kernel cannot fill the SMs,"
echo "which is the headroom MPS exploits."
echo

# the reference the other two are judged against: what ONE process achieves alone.
# without it you can compute a ratio but not say what it means.
echo "== reference: a single client, alone on the GPU ==" >&2
ONE="$(CLIENTS=1 run_one)"
printf '  %-22s %6d launches from 1 client\n' "single client" "$ONE" >&2

echo >&2
echo "== baseline: no MPS, contexts are time-sliced ==" >&2
BASE="$(run_round 'time-sliced')"

echo
echo "== now with the MPS daemon =="
mkdir -p "$CUDA_MPS_PIPE_DIRECTORY" "$CUDA_MPS_LOG_DIRECTORY"
nvidia-cuda-mps-control -d >/dev/null 2>&1
sleep 2
# ask the daemon rather than grepping a process table: `get_server_list` answers
# only if it is actually up and reachable on this pipe directory.
echo get_server_list | nvidia-cuda-mps-control >/dev/null 2>&1 \
  || { echo "  MPS daemon did not come up, see $CUDA_MPS_LOG_DIRECTORY" >&2; exit 1; }
echo "  daemon up (pipe dir $CUDA_MPS_PIPE_DIRECTORY)"
MPS="$(run_round 'MPS concurrent')"

stop_mps
echo
if [[ "$BASE" -gt 0 ]]; then
  python3 -c "
one, b, m, n = $ONE, $BASE, $MPS, $CLIENTS
print(f'  1 client alone      {one:6d}')
print(f'  {n} clients, sliced   {b:6d}   = {b/one:.2f}x one client')
print(f'  {n} clients, MPS      {m:6d}   = {m/one:.2f}x one client,  {m/b:.2f}x the sliced run')
print()
if b < one * 1.3:
    print(f'  Time-slicing gave {n} clients roughly the throughput of ONE. The driver')
    print('  interleaved their contexts; it did not run them together.')
if m > b * 1.15:
    print(f'  MPS scaled to {m/one:.1f}x, because the small kernel left SMs idle that a')
    print('  single process could not reach and separate contexts could not share.')
elif m < b * 0.85:
    print('  MPS was SLOWER here: server overhead outweighed the concurrency at this size.')
else:
    print('  No meaningful difference. Either the kernel already fills the GPU or the')
    print('  clients are sync-bound. Both are real results: MPS only helps when there is')
    print('  idle capacity a single process cannot reach.')"
fi
echo
echo "  daemon stopped. MPS is global to the GPU, so never leave it running."
echo "  verify with:  echo get_server_list | nvidia-cuda-mps-control"
echo "  (\"Cannot find MPS control daemon process\" means it is off. do not use"
echo "   pgrep -f for this: it matches the shell running the check.)"
