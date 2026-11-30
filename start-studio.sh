#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NO_BROWSER=false
for arg in "$@"; do case "$arg" in --no-browser) NO_BROWSER=true ;; *) echo "Usage: start-studio.sh [--no-browser]" >&2; exit 2 ;; esac; done

# Handle port overrides
if [ -f "$ROOT/.trellis-setup-test" ]; then
    export TRELLIS_PORT='7890'
    export TRELLIS_MCP_PORT='7891'
fi

# Load version
PY="$ROOT/.venv/bin/python"
# jget JSON KEY -> prints the value ("true"/"false" for booleans, empty if missing or not JSON).
jget() {
    "$PY" -c 'import json,sys
try: d=json.loads(sys.argv[1])
except ValueError: d={}
v=d.get(sys.argv[2]) if isinstance(d,dict) else None
print("" if v is None else str(v).lower() if isinstance(v,bool) else v)' "$1" "$2" 2>/dev/null || true
}
# jhas JSON KEY -> prints "true" if the key exists in the object, else "false".
jhas() {
    "$PY" -c 'import json,sys
try: d=json.loads(sys.argv[1])
except ValueError: d={}
print("true" if isinstance(d,dict) and sys.argv[2] in d else "false")' "$1" "$2" 2>/dev/null || echo false
}
if [ ! -x "$PY" ]; then
    echo "TRELLIS Python environment is missing. Run ./install-studio.sh first." >&2
    exit 1
fi
TASK_VERSION=$("$PY" -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$ROOT/package.json")

TASK_PORT=${TRELLIS_PORT:-7860}
TASK_MCP_PORT=${TRELLIS_MCP_PORT:-7861}

if ! [[ "$TASK_PORT" =~ ^[0-9]{1,5}$ && "$TASK_MCP_PORT" =~ ^[0-9]{1,5}$ ]] || [ "$TASK_PORT" -lt 1 ] || [ "$TASK_PORT" -gt 65535 ] || [ "$TASK_MCP_PORT" -lt 1 ] || [ "$TASK_MCP_PORT" -gt 65535 ] || [ "$TASK_PORT" -eq "$TASK_MCP_PORT" ]; then
    echo "Choose two different, valid loopback ports." >&2
    exit 1
fi

TASK_URL="http://127.0.0.1:$TASK_PORT"
TASK_MCP_URL="http://127.0.0.1:$TASK_MCP_PORT"
export TRELLIS_API_URL="$TASK_URL"

TASK_PYTHON="$ROOT/.venv/bin/python"
TASK_SCRIPT="$ROOT/app.py"
TASK_LOGS="$ROOT/logs"
TASK_CONFIG_PATH="$ROOT/config/runtime.json"
TASK_BUNDLE="$ROOT/bundled-web.json"

mkdir -p "$TASK_LOGS"

if [ ! -f "$TASK_PYTHON" ]; then
    echo "TRELLIS Python environment is missing. See README.md." >&2
    exit 1
fi

if [ ! -f "$ROOT/node_modules/three/build/three.module.js" ]; then
    echo "3D viewer dependency is missing. Run npm ci in TRELLIS." >&2
    exit 1
fi

TASK_RUNTIME_ERROR=""

# UniRig is optional: a failed check is recorded and the launch continues.
unirig_check() {
    if [ -f "$ROOT/.trellis-guided-setup" ] || [ -f "$ROOT/.trellis-setup-test" ]; then
        local state="$ROOT/config/component-install.json"
        [ -f "$state" ] || { echo "UniRig is optional. Open Repair or resume components to add rigging."; return 1; }
        local status
        status=$("$PY" -c 'import json,sys;print(json.load(open(sys.argv[1],encoding="utf-8"))["components"]["unirig"]["status"])' "$state" 2>/dev/null || true)
        [ "$status" = ready ] || { echo "UniRig is optional. Open Repair or resume components to add rigging."; return 1; }
    fi
    if [ -f "$TASK_BUNDLE" ] && [ ! -d "$ROOT/UniRig/source" ]; then
        echo "UniRig is optional. Install it to add rigging."; return 1
    fi
    if ! bash "$ROOT/UniRig/check-runtime.sh" > "$TASK_LOGS/unirig-demarrage.log" 2> "$TASK_LOGS/unirig-demarrage-erreurs.log"; then
        echo "UniRig check failed. See logs/unirig-demarrage-erreurs.log."; return 1
    fi
}
if ! TASK_RUNTIME_ERROR=$(unirig_check); then
    "$PY" -c 'import json,sys;json.dump({"unirig":{"ready":False,"message":sys.argv[1]}},open(sys.argv[2],"w",encoding="utf-8"))' "$TASK_RUNTIME_ERROR" "$TASK_LOGS/components.json"
else
    TASK_RUNTIME_ERROR=""
fi

# Port listener check
CHECK_CONN=$(ss -ltnpH "sport = :$TASK_PORT" || true)
if [ -n "$CHECK_CONN" ]; then
    PID=$(echo "$CHECK_CONN" | grep -oP 'pid=\K[0-9]+' | head -1 || true)
    CMDLINE=$(tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null || true)
    if [[ "$CMDLINE" != *"$TASK_SCRIPT"* ]]; then
        echo "Port $TASK_PORT belongs to another application; it was left running." >&2
        exit 1
    fi

    TASK_EXISTING=$(curl -fsS --max-time 5 "$TASK_URL/api/status" || true)
    if [ -n "$TASK_EXISTING" ]; then
        TASK_REVISION=$("$PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["source_revision"])' "$TASK_BUNDLE" 2>/dev/null || "$PY" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$TASK_SCRIPT")
        EXIST_VER=$(jget "$TASK_EXISTING" studio_version)
        EXIST_REV=$(jget "$TASK_EXISTING" source_revision)

        if [ "$EXIST_VER" != "$TASK_VERSION" ] || [ "$EXIST_REV" != "$TASK_REVISION" ]; then
            if [ "$(jhas "$TASK_EXISTING" export_active)" = false ]; then echo "An older Studio is still running. Close it from its interface when all tasks have finished, then reopen." >&2; exit 1; fi

            A1=$(jget "$TASK_EXISTING" active); A2=$(jget "$TASK_EXISTING" export_active); if [ "$A1" = true ] || [ "$A2" = true ]; then ACTIVE=true; else ACTIVE=false; fi
            if [ "$ACTIVE" = "true" ]; then
                echo "Waiting for the current computation to finish before updating."
                for ((i=0; i<600; i++)); do
                    sleep 0.5
                    TASK_EXISTING=$(curl -fsS --max-time 5 "$TASK_URL/api/status" || true)
                    A1=$(jget "$TASK_EXISTING" active); A2=$(jget "$TASK_EXISTING" export_active); if [ "$A1" = true ] || [ "$A2" = true ]; then ACTIVE=true; else ACTIVE=false; fi
                    [ "$ACTIVE" = "false" ] && break
                done
                if [ "$ACTIVE" = "true" ]; then
                    echo "Computation or export is still running. Try again later; no process was forcibly stopped." >&2
                    exit 1
                fi
            fi
            curl -fsS -X POST --max-time 5 "$TASK_URL/api/shutdown?idle_only=true" >/dev/null 2>&1 || true
            for ((i=0; i<30; i++)); do
                sleep 0.5
                if [ -z "$(ss -ltnpH "sport = :$TASK_PORT" || true)" ]; then break; fi
            done
            if [ -n "$(ss -ltnpH "sport = :$TASK_PORT" || true)" ]; then
                echo "The previous studio is still running; no process was forcibly stopped." >&2
                exit 1
            fi
        fi
    fi
fi

if [ -z "$(ss -ltnpH "sport = :$TASK_PORT" || true)" ]; then
    setsid nohup "$TASK_PYTHON" -u "$TASK_SCRIPT" >> "$TASK_LOGS/serveur.log" 2>> "$TASK_LOGS/serveur-erreurs.log" &
    echo $! > "$TASK_LOGS/serveur.pid"
fi

TASK_READY=false
for ((i=0; i<60; i++)); do
    TASK_RESPONSE=$(curl -fsS --max-time 2 "$TASK_URL/api/status" || true)
    if [ -n "$TASK_RESPONSE" ]; then
        if [ "$(jget "$TASK_RESPONSE" local)" = true ] && [ "$(jget "$TASK_RESPONSE" studio_version)" = "$TASK_VERSION" ]; then TASK_READY=true; break; fi
    fi
    sleep 0.5
done

if [ "$TASK_READY" = false ]; then
    echo "The server did not respond. See logs/serveur-erreurs.log." >&2
    exit 1
fi

# MCP Bridge
MCP_PY="$ROOT/.mcp-venv/bin/python"
MCP_SCRIPT="$ROOT/trellis_mcp.py"
if [ ! -f "$MCP_PY" ]; then
    echo "MCP environment is missing. See docs/MCP.md." >&2
    exit 1
fi

MCP_CONN=$(ss -ltnpH "sport = :$TASK_MCP_PORT" || true)
if [ -n "$MCP_CONN" ]; then
    MCP_PID=$(echo "$MCP_CONN" | grep -oP 'pid=\K[0-9]+' | head -1 || true)
    MCP_CMDLINE=$(tr '\0' ' ' < "/proc/$MCP_PID/cmdline" 2>/dev/null || true)
    if [[ "$MCP_CMDLINE" != *"$MCP_SCRIPT"* ]]; then
        echo "Port $TASK_MCP_PORT belongs to another application; it was left running." >&2
        exit 1
    fi
    MCP_HEALTH=$(curl -fsS --max-time 3 "$TASK_MCP_URL/health" || true)
    if [ -n "$MCP_HEALTH" ]; then
        MCP_SVC=$(jget "$MCP_HEALTH" service)
        if [ "$MCP_SVC" != "trellis-studio-mcp" ]; then
            echo "The existing listener could not be identified as the Studio MCP bridge." >&2
            exit 1
        fi
        MCP_V=$(jget "$MCP_HEALTH" version)
        MCP_A=$(jget "$MCP_HEALTH" api_url)
        if [ "$MCP_V" != "$TASK_VERSION" ] || [ "$MCP_A" != "$TASK_URL" ]; then
            kill "$MCP_PID" || true
            for ((i=0; i<5; i++)); do
                kill -0 "$MCP_PID" 2>/dev/null || break
                sleep 1
            done
            MCP_CONN=""
        fi
    fi
fi

if [ -z "$(ss -ltnpH "sport = :$TASK_MCP_PORT" || true)" ]; then
    env -u TRELLIS_API_TOKEN -u TRELLIS_API_CA_BUNDLE \
        setsid nohup "$MCP_PY" -u "$MCP_SCRIPT" --transport streamable-http --port "$TASK_MCP_PORT" >> "$TASK_LOGS/mcp.log" 2>> "$TASK_LOGS/mcp-errors.log" &
    echo $! > "$TASK_LOGS/mcp.pid"
fi

MCP_READY=false
for ((i=0; i<30; i++)); do
    MCP_STATUS=$(curl -fsS --max-time 2 "$TASK_MCP_URL/health" || true)
    if [ -n "$MCP_STATUS" ]; then
        if [ "$(jget "$MCP_STATUS" version)" = "$TASK_VERSION" ] && [ "$(jget "$MCP_STATUS" api_url)" = "$TASK_URL" ]; then MCP_READY=true; break; fi
    fi
    sleep 0.3
done

if [ "$MCP_READY" = false ]; then
    echo "MCP bridge did not respond with the expected version. See logs/mcp-errors.log." >&2
    exit 1
fi

echo "API reference: $TASK_URL/developers"
echo "MCP bridge ready: $TASK_MCP_URL/mcp"

# Browser launch
if [ "$NO_BROWSER" = false ]; then
    if command -v xdg-open >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
        xdg-open "$TASK_URL" >/dev/null 2>&1 &
    else
        echo "Open $TASK_URL (from another machine: ssh -L $TASK_PORT:127.0.0.1:$TASK_PORT <this-host>)"
    fi
fi

echo "TRELLIS Studio ready: $TASK_URL"
if [ -n "$TASK_RUNTIME_ERROR" ]; then
    echo "WARNING: UniRig unavailable: $TASK_RUNTIME_ERROR" >&2
else
    echo "UniRig and Blender ready. Computation starts on demand."
fi
