#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
RUNTIME="$ROOT/.runtime"
VENV="$ROOT/backend/.venv"
API_URL="http://127.0.0.1:8000/api/v1/health"
WEB_URL="http://127.0.0.1:8080/"

# Runtime files may contain logs and process identifiers. Keep the directory
# private and reject symlinks before opening any files.
umask 077
if [[ -L "$RUNTIME" ]]; then
  echo "Refusing to start: the LinuxCore runtime path must not be a symlink." >&2
  exit 1
fi
if [[ ! -e "$RUNTIME" ]]; then
  mkdir -m 700 -- "$RUNTIME" || {
    echo "Could not create the private LinuxCore runtime directory." >&2
    exit 1
  }
fi
if [[ ! -d "$RUNTIME" || -L "$RUNTIME" ]]; then
  echo "Refusing to start: the LinuxCore runtime path is not a safe directory." >&2
  exit 1
fi
cd -- "$RUNTIME" || {
  echo "Could not enter the LinuxCore runtime directory." >&2
  exit 1
}
RUNTIME_PINNED="$(pwd -P)"
if [[ "$RUNTIME_PINNED" != "$RUNTIME" || -L "$RUNTIME" ]]; then
  echo "Refusing to start: runtime directory identity changed during preflight." >&2
  exit 1
fi
chmod 700 -- . || {
  echo "Could not secure the LinuxCore runtime directory." >&2
  exit 1
}
RUNTIME_ID="$(stat -c '%d:%i' -- .)" || {
  echo "Could not identify the LinuxCore runtime directory." >&2
  exit 1
}

runtime_path_matches_pinned() {
  local current_id
  [[ ! -L "$RUNTIME" && -d "$RUNTIME" ]] || return 1
  current_id="$(stat -c '%d:%i' -- "$RUNTIME")" || return 1
  [[ ! -L "$RUNTIME" && "$current_id" == "$RUNTIME_ID" ]]
}

assert_runtime_path_matches_pinned() {
  if ! runtime_path_matches_pinned; then
    echo "Runtime path changed during startup; refusing to continue." >&2
    exit 1
  fi
}

for runtime_file in api.log api.pid web.log web.pid; do
  if [[ -L "$runtime_file" || ( -e "$runtime_file" && ! -f "$runtime_file" ) ]]; then
    echo "Refusing to use an unsafe runtime file: $runtime_file" >&2
    exit 1
  fi
done

for command_name in python3 curl; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "Required command is missing: $command_name"
    exit 1
  fi
done
if [[ ! -x "$VENV/bin/python" ]]; then
  echo "Creating the backend virtual environment..."
  if ! python3 -m venv --without-pip "$VENV"; then
    echo "Could not create a Python virtual environment."
    echo "Install the python3-venv package inside this Linux distribution, then retry."
    exit 1
  fi
fi
if ! "$VENV/bin/python" -c "import fastapi, uvicorn, psutil, dotenv" >/dev/null 2>&1; then
  echo "Backend dependencies are missing; installing requirements..."
  if [[ -x "$VENV/bin/pip" ]]; then
    "$VENV/bin/pip" install -r "$ROOT/backend/requirements.txt"
  elif python3 -m pip --version >/dev/null 2>&1; then
    python3 -m pip --python "$VENV/bin/python" install -r "$ROOT/backend/requirements.txt"
  else
    echo "pip is unavailable. Install python3-pip inside this Linux distribution."
    echo "No Android root access is requested or used by this script."
    exit 1
  fi
fi
if ! "$VENV/bin/python" -c "import fastapi, uvicorn, psutil, dotenv" >/dev/null 2>&1; then
  echo "Backend dependencies are still unavailable after installation."
  exit 1
fi
source "$ROOT/scripts/lib/api-health.sh"
source "$ROOT/scripts/lib/web-health.sh"

assert_runtime_path_matches_pinned
if api_is_linuxcore; then
  echo "LinuxCore API is already responding."
else
  api_probe_status=$?
  if [[ "$api_probe_status" -eq 2 ]]; then
    echo "Port 8000 responds, but it is not the LinuxCore API; refusing to treat it as healthy." >&2
    exit 1
  fi
  assert_runtime_path_matches_pinned
  # Open log and PID files while the shell is still in the pinned runtime
  # directory. The child inherits the log descriptor before changing cwd.
  (
    exec 3>api.log
    exec 4>api.pid
    cd -- "$ROOT/backend"
    nohup "$VENV/bin/uvicorn" main:app --host 127.0.0.1 --port 8000 >&3 2>&1 3>&- 4>&- &
    printf '%s\n' "$!" >&4
  )
fi
assert_runtime_path_matches_pinned

if web_is_linuxcore; then
  echo "LinuxCore dashboard is already responding."
else
  web_probe_status=$?
  if [[ "$web_probe_status" -eq 2 ]]; then
    echo "Port 8080 responds, but it is not the LinuxCore dashboard; refusing to treat it as healthy." >&2
    exit 1
  fi
  assert_runtime_path_matches_pinned
  (
    exec 3>web.log
    exec 4>web.pid
    nohup "$VENV/bin/python" "$ROOT/scripts/local-web.py" --directory "$ROOT/frontend" --bind 127.0.0.1 --port 8080 >&3 2>&1 3>&- 4>&- &
    printf '%s\n' "$!" >&4
  )
fi
assert_runtime_path_matches_pinned

api_ready=false
web_ready=false
if wait_for_api 20; then
  api_ready=true
  echo "API: http://127.0.0.1:8000"
else
  api_wait_status=$?
  if [[ "$api_wait_status" -eq 2 ]]; then
    echo "Port 8000 became occupied by a different service; refusing to report LinuxCore as ready." >&2
  else
    echo "API did not become ready as LinuxCore. Check api.log in the pinned runtime directory."
  fi
fi
assert_runtime_path_matches_pinned

if wait_for_web 20; then
  web_ready=true
  echo "Website: http://127.0.0.1:8080"
else
  web_wait_status=$?
  if [[ "$web_wait_status" -eq 2 ]]; then
    echo "Port 8080 became occupied by a different service; refusing to report the LinuxCore dashboard as ready." >&2
  else
    echo "Website did not become ready as LinuxCore. Check web.log in the pinned runtime directory."
  fi
fi
assert_runtime_path_matches_pinned

echo "Both services bind to localhost only; they are not exposed to your network."
[[ "$api_ready" == true && "$web_ready" == true ]]
