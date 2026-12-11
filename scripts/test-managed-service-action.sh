#!/usr/bin/env bash
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/scripts"
cp "$SOURCE_ROOT/scripts/managed-service-action.sh" "$TEST_ROOT/scripts/managed-service-action.sh"
chmod +x "$TEST_ROOT/scripts/managed-service-action.sh"

cat > "$TEST_ROOT/scripts/start.sh" <<'START'
#!/usr/bin/env bash
printf 'start\n' >> "$TEST_ROOT/actions.log"
if [[ -n "${START_MARKER:-}" ]]; then
  : > "$START_MARKER"
  while [[ ! -e "$RELEASE_MARKER" ]]; do sleep 0.05; done
else
  sleep "$START_DELAY"
fi
START
cat > "$TEST_ROOT/scripts/stop.sh" <<'STOP'
#!/usr/bin/env bash
printf 'stop\n' >> "$TEST_ROOT/actions.log"
STOP
chmod +x "$TEST_ROOT/scripts/start.sh" "$TEST_ROOT/scripts/stop.sh"
export TEST_ROOT START_DELAY=0

ACTION="$TEST_ROOT/scripts/managed-service-action.sh"

# Unsupported actions fail before creating runtime state.
if bash "$ACTION" unsupported >"$TEST_ROOT/invalid.out" 2>&1; then
  echo "FAIL: unsupported lifecycle action was accepted." >&2
  exit 1
fi
[[ ! -e "$TEST_ROOT/.runtime" ]] || {
  echo "FAIL: unsupported action created runtime state." >&2
  exit 1
}

# Runtime symlinks are rejected.
mkdir -p "$TEST_ROOT/real-runtime"
ln -s "$TEST_ROOT/real-runtime" "$TEST_ROOT/.runtime"
if bash "$ACTION" start >"$TEST_ROOT/symlink.out" 2>&1; then
  echo "FAIL: symlink runtime path was accepted." >&2
  exit 1
fi
grep -Fq "Runtime path must not be a symlink." "$TEST_ROOT/symlink.out"
rm "$TEST_ROOT/.runtime"

# A stale lock is never removed or reclaimed automatically.
mkdir -p -m 700 "$TEST_ROOT/.runtime/lifecycle.lock"
printf '999999999\n' > "$TEST_ROOT/.runtime/lifecycle.lock/pid"
if bash "$ACTION" start >"$TEST_ROOT/stale.out" 2>&1; then
  echo "FAIL: stale lifecycle lock was reclaimed automatically." >&2
  exit 1
fi
grep -Fq "Stale lifecycle lock (PID 999999999 is not running)." "$TEST_ROOT/stale.out"
grep -Fq 'rm -r --' "$TEST_ROOT/stale.out"
[[ -f "$TEST_ROOT/.runtime/lifecycle.lock/pid" ]] || {
  echo "FAIL: stale lock was unexpectedly removed." >&2
  exit 1
}
rm -r -- "$TEST_ROOT/.runtime/lifecycle.lock"

# A lock directory with no PID is treated as occupied and is never removed.
mkdir -p -m 700 "$TEST_ROOT/.runtime/lifecycle.lock"
if bash "$ACTION" start >"$TEST_ROOT/empty-pid.out" 2>&1; then
  echo "FAIL: lock with missing PID was accepted." >&2
  exit 1
else
  status=$?
  [[ "$status" -eq 3 ]] || {
    echo "FAIL: missing-PID lock returned status $status instead of 3." >&2
    exit 1
  }
fi
grep -Fq "already running or starting" "$TEST_ROOT/empty-pid.out"
[[ -d "$TEST_ROOT/.runtime/lifecycle.lock" ]] || {
  echo "FAIL: missing-PID lock was unexpectedly removed." >&2
  exit 1
}
rm -r -- "$TEST_ROOT/.runtime/lifecycle.lock"

# A live/starting lock blocks a second lifecycle action. The stub waits
# for an explicit release marker so the overlap is deterministic on CI runners.
START_MARKER="$TEST_ROOT/start.ready" RELEASE_MARKER="$TEST_ROOT/start.release" \
  bash "$ACTION" start >"$TEST_ROOT/first.out" 2>&1 &
FIRST_PID=$!
ready=false
for attempt in {1..100}; do
  if [[ -f "$TEST_ROOT/start.ready" ]]; then
    ready=true
    break
  fi
  sleep 0.05
done
if [[ "$ready" != true ]]; then
  touch "$TEST_ROOT/start.release"
  wait "$FIRST_PID" 2>/dev/null || true
  echo "FAIL: first lifecycle action did not reach its start stub." >&2
  exit 1
fi
if bash "$ACTION" stop >"$TEST_ROOT/second.out" 2>&1; then
  touch "$TEST_ROOT/start.release"
  wait "$FIRST_PID" 2>/dev/null || true
  echo "FAIL: concurrent lifecycle action was accepted." >&2
  exit 1
else
  status=$?
  [[ "$status" -eq 3 ]] || {
    touch "$TEST_ROOT/start.release"
    wait "$FIRST_PID" 2>/dev/null || true
    echo "FAIL: concurrent action returned status $status instead of 3." >&2
    exit 1
  }
fi
grep -Fq "already running or starting" "$TEST_ROOT/second.out"
touch "$TEST_ROOT/start.release"
wait "$FIRST_PID"
[[ ! -e "$TEST_ROOT/.runtime/lifecycle.lock" ]] || {
  echo "FAIL: lifecycle lock was not cleaned after successful completion." >&2
  exit 1
}

# Restart preserves stop-then-start ordering.
: > "$TEST_ROOT/actions.log"
bash "$ACTION" restart
[[ "$(cat "$TEST_ROOT/actions.log")" == $'stop\nstart' ]] || {
  echo "FAIL: restart did not execute stop then start." >&2
  cat "$TEST_ROOT/actions.log" >&2
  exit 1
}

echo "LinuxCore lifecycle lock tests passed (fail-closed stale lock, concurrency, symlink guard and cleanup)."
