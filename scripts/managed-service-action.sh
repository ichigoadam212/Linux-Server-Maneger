#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTION="${1:-}"

case "$ACTION" in
  start|stop|restart) ;;
  *)
    echo "Unsupported LinuxCore lifecycle action." >&2
    exit 2
    ;;
esac

umask 077
RUNTIME="$ROOT/.runtime"
LOCK="$RUNTIME/lifecycle.lock"
if [[ -L "$RUNTIME" ]]; then
  echo "Runtime path must not be a symlink." >&2
  exit 1
fi
mkdir -p -m 700 -- "$RUNTIME"

# mkdir is atomic, so it works as a portable lock even without flock (PRoot/Termux).
if ! mkdir -m 700 -- "$LOCK" 2>/dev/null; then
  holder="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [[ "$holder" =~ ^[0-9]+$ ]] && ! kill -0 "$holder" 2>/dev/null; then
    echo "Stale lifecycle lock (PID $holder is not running)." >&2
    echo "Verify nothing is running, then remove it: rm -r -- \"$LOCK\"" >&2
  else
    echo "Another LinuxCore lifecycle action is already running or starting." >&2
  fi
  exit 3
fi
printf '%s\\n' "$$" > "$LOCK/pid"
trap 'rm -rf -- "$LOCK"' EXIT

sleep 1
case "$ACTION" in
  start)   bash "$ROOT/scripts/start.sh" ;;
  stop)    bash "$ROOT/scripts/stop.sh" ;;
  restart) bash "$ROOT/scripts/stop.sh"; bash "$ROOT/scripts/start.sh" ;;
esac
