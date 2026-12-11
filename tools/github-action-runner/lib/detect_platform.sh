#!/bin/bash

# Copyright 2026 FlagOS Contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Accelerator platform detection and device-isolation helpers.
#
# This file is meant to be sourced, not executed directly:
#   source "$SCRIPT_DIR/lib/detect_platform.sh"
#
# Provided functions (all prefixed with _ to mark them as internal):
#   _detect_accelerator        — detect chip vendor and device count
#   _get_isolation_env_vars    — soft-isolation env-var lines for a device set
#   _get_device_files          — per-device file paths for hard isolation
#   _get_shared_device_files   — shared management device files
#   _supports_hard_isolation   — whether the platform supports cgroups isolation
#   _compute_device_allocation — split N devices across M runners
#
# Supported platforms (detection priority order):
#   nvidia, ascend, thead, mthreads, metax, hygon, enflame, iluvatar, kunlun
#
# NOTE: CLI commands for non-NVIDIA platforms are based on publicly available
# documentation as of 2026-Q4.  Exact syntax may vary across driver versions;
# adjust the _count_*() helpers if a specific driver deviates.

# ---------------------------------------------------------------------------
# Guard against double-sourcing
# ---------------------------------------------------------------------------
if [ -n "${_DETECT_PLATFORM_LOADED:-}" ]; then
    return 0 2>/dev/null || true
fi
_DETECT_PLATFORM_LOADED=1

# ===========================================================================
# Per-platform device counting helpers
# ===========================================================================

_count_nvidia() {
    nvidia-smi -L 2>/dev/null | wc -l
}

_count_ascend() {
    # npu-smi info lists one "NPU ID" line per device
    npu-smi info -l 2>/dev/null | grep -c 'NPU ID' || \
    npu-smi info 2>/dev/null | grep -c '^\s*[0-9]' || echo 0
}

_count_thead() {
    # Zhenwu PPU (平头哥 振武) — SAIL stack
    ppu-smi -L 2>/dev/null | wc -l
}

_count_mthreads() {
    # Moore Threads S5000 — MUSA ecosystem
    mthreads-gmi -L 2>/dev/null | wc -l
}

_count_metax() {
    # MetaX (沐曦) C550 — MACA ecosystem
    mx-smi -L 2>/dev/null | wc -l
}

_count_hygon() {
    # Hygon (海光) BW100 DCU — ROCm/DTK ecosystem
    hy-smi -L 2>/dev/null | wc -l
}

_count_enflame() {
    # Enflame (燧原) S60 GCU — TopsRider/TOPS ecosystem
    efsmi -L 2>/dev/null | wc -l
}

_count_iluvatar() {
    # Tianshu Zhixin (天数智芯) BI-V150 — CoreX/ILUVATAR ecosystem
    ixsmi -L 2>/dev/null | wc -l
}

_count_kunlun() {
    # Kunlun (昆仑芯) P800 — XPU ecosystem
    xpu_smi -L 2>/dev/null | wc -l
}

# ===========================================================================
# _detect_accelerator
# ===========================================================================
# Sets the following global variables:
#   ACCEL_PLATFORM  — nvidia | ascend | thead | mthreads | metax | hygon
#                     | enflame | iluvatar | kunlun | none
#   ACCEL_COUNT     — integer ≥ 0
#   ACCEL_CLI       — CLI tool used for detection (empty when none)
# ---------------------------------------------------------------------------
_detect_accelerator() {
    ACCEL_PLATFORM="none"
    ACCEL_COUNT=0
    ACCEL_CLI=""

    # Ordered list: cli_tool  platform_id  counter_function
    local _PROBES=(
        "nvidia-smi:nvidia:_count_nvidia"
        "npu-smi:ascend:_count_ascend"
        "ppu-smi:thead:_count_thead"
        "mthreads-gmi:mthreads:_count_mthreads"
        "mx-smi:metax:_count_metax"
        "hy-smi:hygon:_count_hygon"
        "efsmi:enflame:_count_enflame"
        "ixsmi:iluvatar:_count_iluvatar"
        "xpu_smi:kunlun:_count_kunlun"
    )

    local _ENTRY _CLI _PLATFORM _COUNTER _N
    for _ENTRY in "${_PROBES[@]}"; do
        IFS=: read -r _CLI _PLATFORM _COUNTER <<< "$_ENTRY"

        if command -v "$_CLI" &>/dev/null; then
            _N=$("$_COUNTER" 2>/dev/null | tr -d '[:space:]')
            _N="${_N:-0}"

            if [ "$_N" -gt 0 ] 2>/dev/null; then
                ACCEL_PLATFORM="$_PLATFORM"
                ACCEL_COUNT="$_N"
                ACCEL_CLI="$_CLI"
                return 0
            fi
        fi
    done

    # No accelerator found — ACCEL_PLATFORM stays "none"
    return 0
}

# ===========================================================================
# _get_isolation_env_vars
# ===========================================================================
# Prints soft-isolation environment variable assignments for a device set.
#
# Usage: _get_isolation_env_vars <platform> <device_indices>
#   platform       — one of the ACCEL_PLATFORM values
#   device_indices — comma-separated indices, e.g. "0,1,2,3"
#
# Output (stdout): one VAR=VALUE line per required variable.
# ---------------------------------------------------------------------------
_get_isolation_env_vars() {
    local PLATFORM="$1"
    local DEVICES="$2"

    case "$PLATFORM" in
        nvidia)
            echo "CUDA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        ascend)
            echo "ASCEND_RT_VISIBLE_DEVICES=${DEVICES}"
            ;;
        thead)
            # SAIL stack masquerades as CUDA
            echo "CUDA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        mthreads)
            # MUSA driver layer — never set to "all" (causes crashes)
            echo "MUSA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        metax)
            # MACA + cu-bridge compatibility — dual-write required
            echo "MACA_VISIBLE_DEVICES=${DEVICES}"
            echo "CUDA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        hygon)
            echo "ROCR_VISIBLE_DEVICES=${DEVICES}"
            ;;
        enflame)
            echo "ENFLAME_VISIBLE_DEVICES=${DEVICES}"
            ;;
        iluvatar)
            # CoreX SDK uses CUDA interface at application layer
            echo "CUDA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        kunlun)
            # vLLM-Kunlun requires both variables set identically
            echo "XPU_VISIBLE_DEVICES=${DEVICES}"
            echo "CUDA_VISIBLE_DEVICES=${DEVICES}"
            ;;
        *)
            # Unknown or "none" — no isolation variables
            return 1
            ;;
    esac
}

# ===========================================================================
# _get_device_files
# ===========================================================================
# Prints per-device file path(s) for a single device index.
# Used by hard-isolation (cgroups DeviceAllow) setup.
#
# Usage: _get_device_files <platform> <device_index>
#   device_index — single integer (e.g. 0, 3, 7)
#
# Output (stdout): one path per line.
# ---------------------------------------------------------------------------
_get_device_files() {
    local PLATFORM="$1"
    local IDX="$2"

    case "$PLATFORM" in
        nvidia)
            echo "/dev/nvidia${IDX}"
            ;;
        ascend)
            echo "/dev/davinci${IDX}"
            ;;
        thead)
            echo "/dev/alixpu_ppu${IDX}"
            ;;
        mthreads)
            # DRM render node — base minor 128
            echo "/dev/dri/renderD$(( 128 + IDX ))"
            ;;
        metax)
            echo "/dev/dri/renderD$(( 128 + IDX ))"
            ;;
        hygon)
            echo "/dev/dri/renderD$(( 128 + IDX ))"
            ;;
        enflame)
            echo "/dev/gcu${IDX}"
            ;;
        iluvatar)
            echo "/dev/iluvatar${IDX}"
            ;;
        kunlun)
            # Device files not publicly documented — hard isolation unsupported
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# ===========================================================================
# _get_shared_device_files
# ===========================================================================
# Prints shared management device files that ALL runners on this platform
# need access to, regardless of which per-device files they own.
#
# Usage: _get_shared_device_files <platform>
# Output (stdout): one path per line (may be empty for some platforms).
# ---------------------------------------------------------------------------
_get_shared_device_files() {
    local PLATFORM="$1"

    case "$PLATFORM" in
        nvidia)
            echo "/dev/nvidiactl"
            echo "/dev/nvidia-uvm"
            ;;
        ascend)
            echo "/dev/davinci_manager"
            echo "/dev/devmm_svm"
            echo "/dev/hisi_hdc"
            ;;
        thead)
            echo "/dev/alixpu"
            echo "/dev/alixpu_ctl"
            ;;
        mthreads)
            # DRM subsystem — no additional shared devices
            ;;
        metax)
            echo "/dev/mxcd"
            ;;
        hygon)
            echo "/dev/kfd"
            echo "/dev/mkfd"
            ;;
        enflame)
            echo "/dev/gcuctl"
            ;;
        iluvatar)
            echo "/dev/itrctl"
            ;;
        kunlun)
            # Not supported
            return 1
            ;;
        *)
            return 1
            ;;
    esac
}

# ===========================================================================
# _supports_hard_isolation
# ===========================================================================
# Returns 0 (true) if the platform supports cgroups-based device isolation,
# 1 (false) otherwise.
#
# Usage: if _supports_hard_isolation "$ACCEL_PLATFORM"; then …
# ---------------------------------------------------------------------------
_supports_hard_isolation() {
    local PLATFORM="$1"

    case "$PLATFORM" in
        kunlun)
            # Device files not publicly documented — cannot do hard isolation
            return 1
            ;;
        none)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

# ===========================================================================
# _compute_device_allocation
# ===========================================================================
# Splits TOTAL_DEVICES evenly across NUM_RUNNERS.
#
# Usage: _compute_device_allocation <total_device_count> <num_runners>
# Output (stdout): one line per runner in the format:
#   runner_id:device_indices
# Example (8 devices, 2 runners):
#   0:0,1,2,3
#   1:4,5,6,7
#
# Returns 1 and prints nothing if the devices cannot be split evenly.
# ---------------------------------------------------------------------------
_compute_device_allocation() {
    local TOTAL="$1"
    local RUNNERS="$2"

    # Validate inputs
    if [ "$TOTAL" -le 0 ] 2>/dev/null; then
        return 1
    fi
    if [ "$RUNNERS" -le 0 ] 2>/dev/null; then
        return 1
    fi

    # Check even division
    if [ $(( TOTAL % RUNNERS )) -ne 0 ]; then
        return 1
    fi

    local PER_RUNNER=$(( TOTAL / RUNNERS ))
    local RUNNER_ID START END DEVICES IDX

    for (( RUNNER_ID = 0; RUNNER_ID < RUNNERS; RUNNER_ID++ )); do
        START=$(( RUNNER_ID * PER_RUNNER ))
        END=$(( START + PER_RUNNER - 1 ))

        DEVICES=""
        for (( IDX = START; IDX <= END; IDX++ )); do
            if [ -n "$DEVICES" ]; then
                DEVICES="${DEVICES},${IDX}"
            else
                DEVICES="${IDX}"
            fi
        done

        echo "${RUNNER_ID}:${DEVICES}"
    done
}
