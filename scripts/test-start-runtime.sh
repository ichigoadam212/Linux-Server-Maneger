#!/usr/bin/env bash
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

FIXTURE="$TEST_ROOT/fixture"
TEST_OUTSIDE="$TEST_ROOT/outside-runtime"
mkdir -p "$FIXTURE/backend/.venv/bin" "$FIXTURE/frontend" \
  "$FIXTURE/scripts/lib" "$TEST_ROOT/bin" "$TEST_OUTSIDE"
cp "$SOURCE_ROOT/scripts/start.sh" "$FIXTURE/scripts/start.sh"
cp "$SOURCE_ROOT/scripts/lib/api-auth.sh" "$FIXTURE/scripts/lib/api-auth.sh"
cp "$SOURCE_ROOT/scripts/lib/api-health.sh" "$FIXTURE/scripts/lib/api-health.sh"
cp "$SOURCE_ROOT/scripts/lib/web-health.sh" "$FIXTURE/scripts/lib/web-health.sh"
touch "$FIXTURE/scripts/local-web.py" "$FIXTURE/frontend/index.html"

cat > "$FIXTURE/backend/.venv/bin/python" <<'PYTHON'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "-c" ]]; then
  exit 0
fi
printf 'python-stub %s\n' "$*"
PYTHON

cat > "$FIXTURE/backend/.venv/bin/uvicorn" <<'UVICORN'
#!/usr/bin/env bash
printf 'uvicorn-stub %s\n' "$*"
UVICORN

cat > "$TEST_ROOT/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
count=0
if [[ -f "$TEST_CURL_COUNT_FILE" ]]; then
  count="$(cat "$TEST_CURL_COUNT_FILE")"
fi
count=$((count + 1))
printf '%s\n' "$count" > "$TEST_CURL_COUNT_FILE"

case "$count" in
  1|2)
    exit 7
    ;;
  3)
    mv -- "$TEST_FIXTURE/.runtime" "$TEST_FIXTURE/.runtime.original"
    ln -s -- "$TEST_OUTSIDE" "$TEST_FIXTURE/.runtime"
    printf '%s\n' '{"status":"ok","service":"linuxcore-api"}' '200'
    ;;
  *)
    exit 7
    ;;
esac
CURL

chmod +x "$FIXTURE/backend/.venv/bin/python" \
  "$FIXTURE/backend/.venv/bin/uvicorn" "$TEST_ROOT/bin/curl"

if PATH="$TEST_ROOT/bin:$PATH" \
  TEST_FIXTURE="$FIXTURE" \
  TEST_OUTSIDE="$TEST_OUTSIDE" \
  TEST_CURL_COUNT_FILE="$TEST_ROOT/curl-count" \
  bash "$FIXTURE/scripts/start.sh" > "$TEST_ROOT/start.log" 2>&1; then
  START_STATUS=0
else
  START_STATUS=$?
fi

[[ "$START_STATUS" -ne 0 ]] || fail "startup accepted a replaced runtime path"
grep -Fq "Runtime path changed during startup" "$TEST_ROOT/start.log" ||
  fail "startup did not report the runtime identity change"
[[ -L "$FIXTURE/.runtime" ]] || fail "the runtime swap fixture did not install its symlink"

PINNED_RUNTIME="$FIXTURE/.runtime.original"
for runtime_file in api.log api.pid web.log web.pid; do
  [[ -f "$PINNED_RUNTIME/$runtime_file" ]] ||
    fail "pinned runtime is missing $runtime_file"
done
[[ "$(cat "$PINNED_RUNTIME/api.pid")" =~ ^[0-9]+$ ]] ||
  fail "API PID was not written to the pinned runtime"
[[ "$(cat "$PINNED_RUNTIME/web.pid")" =~ ^[0-9]+$ ]] ||
  fail "web PID was not written to the pinned runtime"
grep -Fq -- "--host 127.0.0.1 --port 8000" "$PINNED_RUNTIME/api.log" ||
  fail "API was not started with a loopback-only bind"
grep -Fq -- "--bind 127.0.0.1 --port 8080" "$PINNED_RUNTIME/web.log" ||
  fail "dashboard was not started with a loopback-only bind"
[[ -z "$(find "$TEST_OUTSIDE" -mindepth 1 -maxdepth 1 -print -quit)" ]] ||
  fail "startup wrote a log or PID file through the replaced runtime symlink"

printf '%s\n' 'Startup runtime pinning tests passed (1 isolated path-swap scenario).'
