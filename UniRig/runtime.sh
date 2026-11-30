#!/usr/bin/env bash
export UNIRIG_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
_studio_root="$(dirname -- "$UNIRIG_ROOT")"
if [ -f "$_studio_root/.trellis-guided-setup" ] || [ -f "$_studio_root/.trellis-setup-test" ]; then
    _studio_selection="$(python3 "$UNIRIG_ROOT/runtime-profile.py" "$_studio_root")" || return 1
    mapfile -t _studio_profile <<< "$_studio_selection"
    _studio_id="$(printf '%s' "$UNIRIG_ROOT" | sha256sum | cut -c1-16)"
    export CUDA_VISIBLE_DEVICES="${_studio_profile[0]}"
    export UNIRIG_COMPUTE_CAP="${_studio_profile[1]}"
    export UNIRIG_PROFILE="${_studio_profile[2]}"
    _studio_scope=trellis-unirig-guided
    if [ -f "$_studio_root/.trellis-setup-test" ]; then _studio_scope=trellis-unirig-setup-test; fi
    export UNIRIG_ENV="$HOME/.local/share/$_studio_scope-$_studio_id/$UNIRIG_PROFILE-${_studio_profile[3]}"
    unset _studio_scope
    UNIRIG_REQUIREMENTS="${_studio_profile[4]}"
    UNIRIG_PYTHON_VERSION="${_studio_profile[5]}"
    UNIRIG_TORCH_INDEX="${_studio_profile[6]}"
    UNIRIG_PYG_WHEELS="${_studio_profile[7]}"
    export UNIRIG_PREBUILT_BLACKWELL="${_studio_profile[8]}"
    UNIRIG_PYTHON="$UNIRIG_ENV/venv/bin/python"
    unset _studio_id _studio_selection _studio_profile
else
    _studio_unirig="$HOME/.local/share/trellis-unirig"
    if [ -f "$_studio_root/bundled-web.json" ]; then
        _studio_unirig="$HOME/.local/share/trellis-unirig-setup"
    fi
    export UNIRIG_ENV="${TRELLIS_UNIRIG_ENV:-$_studio_unirig}"
    UNIRIG_REQUIREMENTS="$_studio_root/installer/requirements-unirig.txt"
    UNIRIG_PYTHON_VERSION="3.11"
    UNIRIG_TORCH_INDEX="https://download.pytorch.org/whl/cu124"
    UNIRIG_PYG_WHEELS="https://data.pyg.org/whl/torch-2.5.0+cu124.html"
    UNIRIG_PYTHON="python"
    unset UNIRIG_PREBUILT_BLACKWELL
    # Torch 2.5/cu124 has no Blackwell kernels: source installs on compute 12.0 use the Blackwell profile.
    _studio_smi=/usr/lib/wsl/lib/nvidia-smi
    [ -x "$_studio_smi" ] || _studio_smi="$(command -v nvidia-smi || true)"
    _studio_gpu="${CUDA_VISIBLE_DEVICES:-}"; _studio_gpu="${_studio_gpu%%,*}"
    _studio_cc=""
    if [ -n "$_studio_smi" ]; then
        # Query the selected card: a UUID, or an index only when CUDA uses PCI order like nvidia-smi.
        if [[ "$_studio_gpu" == GPU-* ]] || { [[ "$_studio_gpu" =~ ^[0-9]+$ ]] && [ "${CUDA_DEVICE_ORDER:-}" = PCI_BUS_ID ]; }; then
            _studio_cc="$("$_studio_smi" --query-gpu=compute_cap --format=csv,noheader --id="$_studio_gpu" 2>/dev/null | head -1 || true)"
        elif [ -z "$_studio_gpu" ]; then
            _studio_cc="$("$_studio_smi" --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -1 || true)"
        fi
    fi
    if [ "${_studio_cc//[[:space:]]/}" = 12.0 ]; then
        # Never share an environment with the cu124 profile, even under TRELLIS_UNIRIG_ENV.
        export UNIRIG_ENV="$UNIRIG_ENV-blackwell"
        export UNIRIG_PROFILE=torch28-cu128-blackwell UNIRIG_COMPUTE_CAP=12.0 UNIRIG_PREBUILT_BLACKWELL=1
        UNIRIG_REQUIREMENTS="$_studio_root/installer/requirements-unirig-blackwell.txt"
        UNIRIG_TORCH_INDEX="https://download.pytorch.org/whl/cu128"
        UNIRIG_PYG_WHEELS="https://data.pyg.org/whl/torch-2.8.0+cu128.html"
    fi
    unset _studio_unirig _studio_smi _studio_gpu _studio_cc
fi
unset _studio_root
export PATH="$UNIRIG_ENV/venv/bin:$UNIRIG_ENV/tools:$PATH"
export LD_LIBRARY_PATH="$UNIRIG_ENV/runtime/usr/lib/x86_64-linux-gnu:${LD_LIBRARY_PATH:-}"
if [ "${UNIRIG_PREBUILT_BLACKWELL:-0}" = 1 ]; then
    # The paired wheels link to CUDA libraries installed by the pinned Linux Torch stack.
    _studio_nvidia="$UNIRIG_ENV/venv/lib/python$UNIRIG_PYTHON_VERSION/site-packages/nvidia"
    export LD_LIBRARY_PATH="$_studio_nvidia/cuda_runtime/lib:$_studio_nvidia/cuda_nvrtc/lib:$LD_LIBRARY_PATH"
    unset _studio_nvidia
fi
export HF_HOME="$UNIRIG_ROOT/models/huggingface"
export WANDB_MODE=disabled
export HF_HUB_DISABLE_TELEMETRY=1
export PYTHONUNBUFFERED=1

require_unirig_python() {
    if [ "$UNIRIG_PYTHON" != python ] && [ ! -x "$UNIRIG_PYTHON" ]; then
        printf 'The selected UniRig runtime is missing. Run Repair or resume components.\n' >&2
        return 1
    fi
}
