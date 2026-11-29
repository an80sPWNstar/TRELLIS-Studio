#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASK_LOGS="$ROOT/logs"

# Determine ports
if [ -f "$ROOT/.trellis-setup-test" ]; then
    export TRELLIS_PORT='7890'
    export TRELLIS_MCP_PORT='7891'
fi
TASK_PORT=${TRELLIS_PORT:-7860}
TASK_MCP_PORT=${TRELLIS_MCP_PORT:-7861}
TASK_URL="http://127.0.0.1:$TASK_PORT"

# 1. Attempt graceful shutdown via API
if STATUS=$(curl -fsS --max-time 5 "$TASK_URL/api/status" 2>/dev/null); then
    BUSY=$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);print("true" if d.get("active") or d.get("export_active") else "false")' "$STATUS" 2>/dev/null || echo false)
    if [ "$BUSY" = true ]; then
        echo "A computation is still running; nothing was forcibly stopped." >&2
        exit 1
    fi
    curl -fsS -X POST --max-time 5 "$TASK_URL/api/shutdown?idle_only=true" >/dev/null 2>&1 || true
    STOPPED=false
    for ((i=0; i<20; i++)); do
        if ! curl -fsS --max-time 1 "$TASK_URL/api/status" >/dev/null 2>&1; then STOPPED=true; break; fi
        sleep 0.5
    done
    if [ "$STOPPED" = false ]; then
        # Studio refused the idle-only shutdown (a task started meanwhile): leave it running.
        echo "Studio did not accept the shutdown, a task may have started; nothing was forcibly stopped." >&2
        exit 1
    fi
elif (exec 3<>"/dev/tcp/127.0.0.1/$TASK_PORT") 2>/dev/null; then
    # The port is open but Studio did not answer: it may be busy, so never kill it blindly.
    echo "Studio on port $TASK_PORT did not answer; nothing was forcibly stopped." >&2
    exit 1
fi

# 2. Kill processes by PID file and cmdline verification
stop_proc() {
    local pid_file="$1"
    local pattern="$2"
    local name="$3"
    if [ -f "$pid_file" ]; then
        local pid
        pid=$(cat "$pid_file")
        if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
            local cmdline
            cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
            if [[ "$cmdline" == *"$pattern"* ]]; then
                kill "$pid" || true
                for ((i=0; i<10; i++)); do
                    kill -0 "$pid" 2>/dev/null || break
                    sleep 1
                done
                if kill -0 "$pid" 2>/dev/null; then
                    echo "$name (PID $pid) is still running." >&2
                else
                    echo "Stopped $name (PID $pid)."
                    rm -f "$pid_file"
                fi
            fi
        fi
    fi
}

stop_proc "$TASK_LOGS/serveur.pid" "$ROOT/app.py" "serveur"
stop_proc "$TASK_LOGS/mcp.pid" "$ROOT/trellis_mcp.py" "mcp"
