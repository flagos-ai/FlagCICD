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

# Runtime management for GitHub Actions self-hosted runners.
#
# Usage:
#   ./manage.sh start all                   # Start all runners
#   ./manage.sh start --runner-id 0         # Start runner-0
#   ./manage.sh stop all                    # Stop all runners
#   ./manage.sh stop --runner-id 1          # Stop runner-1
#   ./manage.sh status                      # Show runner status
#   ./manage.sh logs --runner-id 0          # Show runner-0 logs
#   ./manage.sh logs --runner-id 0 -f       # Follow runner-0 logs

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=lib/detect_platform.sh
source "${SCRIPT_DIR}/lib/detect_platform.sh"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
INSTALL_DIR="${HOME}/actions-runner"
MODE="nohup"
MODE_CLI=""          # set to "true" when --mode is passed explicitly
ORG="flagos-ai"
RUNNER_ID=""
TARGET=""
FOLLOW="false"
LOG_LINES=50
ENV_FILE=""
PAT=""
LOG_PREFIX="[manage]"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
_log()   { echo "${LOG_PREFIX} $*"; }
_warn()  { echo "${LOG_PREFIX} WARNING: $*" >&2; }
_fatal() { echo "${LOG_PREFIX} ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
_usage() {
    cat <<'EOF'
Usage: manage.sh <command> <target> [OPTIONS]

Commands:
  start <all|--runner-id N>  Start runner(s)
  stop  <all|--runner-id N>  Stop runner(s)
  status                     Show status of all runners
  logs  --runner-id <N>      Show logs for a specific runner (required)

Target (required for start/stop):
  all                        All runners
  --runner-id <N>            Specific runner (0, 1, 2...)

Options:
  --install-dir <PATH>       Install root directory (default: ~/actions-runner)
  --mode <MODE>              Process mode: nohup (default) | service
  --follow, -f               logs: follow in real-time (tail -f)
  --lines <N>                logs: show last N lines (default: 50)
  --org <ORG>                status: GitHub org for API query (default: flagos-ai)
  --env-file <PATH>          status: read PAT from env file for GitHub API query
  --help                     Show help and exit

Examples:
  manage.sh start all                   # Start all runners (nohup)
  manage.sh start --runner-id 0         # Start runner-0 only
  manage.sh stop all --mode service     # Stop all via systemd/launchd
  manage.sh status --env-file .env      # Status with GitHub online info
  manage.sh logs --runner-id 0 -f       # Follow runner-0 logs
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

# Parse target (all | --runner-id N) plus trailing options for start/stop.
_parse_target_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            all)
                TARGET="all"; shift ;;
            --runner-id)
                [ $# -ge 2 ] || _fatal "--runner-id requires a value"
                RUNNER_ID="$2"; TARGET="single"; shift 2 ;;
            --install-dir)
                [ $# -ge 2 ] || _fatal "--install-dir requires a value"
                INSTALL_DIR="$2"; shift 2 ;;
            --mode)
                [ $# -ge 2 ] || _fatal "--mode requires a value"
                MODE="$2"; MODE_CLI="true"; shift 2 ;;
            --env-file)
                [ $# -ge 2 ] || _fatal "--env-file requires a value"
                ENV_FILE="$2"; shift 2 ;;
            --help|-h)
                _usage; exit 0 ;;
            *)
                _fatal "Unknown argument: $1" ;;
        esac
    done
    if [ -z "$TARGET" ]; then
        _fatal "start/stop requires a target: 'all' or '--runner-id <N>'"
    fi
}

# Parse options without a target for status/logs.
_parse_options() {
    while [ $# -gt 0 ]; do
        case "$1" in
            all)
                # status accepts an optional "all" target for symmetry with start/stop
                shift ;;
            --runner-id)
                [ $# -ge 2 ] || _fatal "--runner-id requires a value"
                RUNNER_ID="$2"; shift 2 ;;
            --install-dir)
                [ $# -ge 2 ] || _fatal "--install-dir requires a value"
                INSTALL_DIR="$2"; shift 2 ;;
            --mode)
                [ $# -ge 2 ] || _fatal "--mode requires a value"
                MODE="$2"; MODE_CLI="true"; shift 2 ;;
            --org)
                [ $# -ge 2 ] || _fatal "--org requires a value"
                ORG="$2"; shift 2 ;;
            --env-file)
                [ $# -ge 2 ] || _fatal "--env-file requires a value"
                ENV_FILE="$2"; shift 2 ;;
            --follow|-f)
                FOLLOW="true"; shift ;;
            --lines)
                [ $# -ge 2 ] || _fatal "--lines requires a value"
                LOG_LINES="$2"; shift 2 ;;
            --help|-h)
                _usage; exit 0 ;;
            *)
                _fatal "Unknown argument: $1" ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Runner discovery helpers
# ---------------------------------------------------------------------------

# Populate RUNNER_DIRS array with discovered runner directories.
_discover_runners() {
    RUNNER_DIRS=()
    if [ -f "${INSTALL_DIR}/.runner" ]; then
        # Single runner layout
        RUNNER_DIRS=("$INSTALL_DIR")
    else
        # Multi runner layout
        local d
        for d in "${INSTALL_DIR}"/runner-*/; do
            [ -d "$d" ] || continue
            if [ -f "${d}.runner" ]; then
                RUNNER_DIRS+=("${d%/}")
            fi
        done
    fi
    if [ ${#RUNNER_DIRS[@]} -eq 0 ]; then
        _fatal "No runners found in ${INSTALL_DIR}"
    fi
}

# Return the runner directory for a given numeric ID.
_get_runner_dir_by_id() {
    local id="$1"
    # Single runner: id must be 0
    if [ -f "${INSTALL_DIR}/.runner" ]; then
        if [ "$id" != "0" ]; then
            _fatal "Single runner installation — only runner-id 0 is valid"
        fi
        echo "$INSTALL_DIR"
        return
    fi
    local dir="${INSTALL_DIR}/runner-${id}"
    if [ ! -f "${dir}/.runner" ]; then
        _fatal "Runner ${id} not found at ${dir}"
    fi
    echo "$dir"
}

# Extract the numeric ID from a runner directory path.
# Single runner → "0", runner-N → "N".
_get_runner_id() {
    local runner_dir="$1"
    local base
    base=$(basename "$runner_dir")
    if [ "$base" = "$(basename "$INSTALL_DIR")" ]; then
        echo "0"
    else
        echo "${base#runner-}"
    fi
}

# Read the runner name from the .runner JSON file.
_get_runner_name() {
    local runner_dir="$1"
    local runner_file="${runner_dir}/.runner"
    if [ -f "$runner_file" ] && command -v jq &>/dev/null; then
        jq -r '.agentName // "unknown"' "$runner_file" 2>/dev/null || echo "unknown"
    else
        echo "unknown"
    fi
}

# Check whether a runner is currently running (via its pid file).
_is_runner_running() {
    local runner_dir="$1"
    local pid_file="${runner_dir}/runner.pid"
    if [ ! -f "$pid_file" ]; then
        return 1
    fi
    local pid
    pid=$(cat "$pid_file")
    kill -0 "$pid" 2>/dev/null
}

# ---------------------------------------------------------------------------
# PAT helpers (for status GitHub API query — non-fatal)
# ---------------------------------------------------------------------------
_decrypt_pat() {
    local enc_file="${INSTALL_DIR}/.pat.enc"
    if [ ! -f "$enc_file" ]; then return 1; fi
    local enc_pass
    read -rsp "${LOG_PREFIX} Enter password for .pat.enc: " enc_pass; echo ""
    PAT=$(openssl enc -aes-256-cbc -pbkdf2 -d -salt -pass "pass:${enc_pass}" -base64 \
        -in "$enc_file" 2>/dev/null) || { _warn "Decryption failed"; return 1; }
}

_try_acquire_pat() {
    # 1. Environment variable
    if [ -n "${GITHUB_PAT:-}" ]; then PAT="$GITHUB_PAT"; return 0; fi
    # 2. Encrypted file (only if interactive)
    if [ -f "${INSTALL_DIR}/.pat.enc" ] && [ -t 0 ]; then
        _decrypt_pat && return 0
    fi
    # 3. Env file
    if [ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ]; then
        local file_pat
        file_pat=$(grep -E '^GITHUB_PAT=' "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" || true)
        if [ -n "$file_pat" ]; then PAT="$file_pat"; return 0; fi
    fi
    PAT=""
    return 1
}

# ---------------------------------------------------------------------------
# start command
# ---------------------------------------------------------------------------
_start_runner_nohup() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    if _is_runner_running "$runner_dir"; then
        _warn "Runner '${runner_name}' is already running (PID $(cat "${runner_dir}/runner.pid"))"
        return 0
    fi

    # Build a clean environment with .env overlaid
    _log "Starting runner '${runner_name}' (nohup)..."
    (
        cd "$runner_dir"
        local env_file="${runner_dir}/.env"
        if [ -f "$env_file" ]; then
            set -a
            # shellcheck source=/dev/null
            source "$env_file"
            set +a
        fi
        # GitHub Actions runner refuses to run as root unless this variable is set.
        [ "$(id -u)" = "0" ] && export RUNNER_ALLOW_RUNASROOT=1
        nohup ./run.sh >> "${runner_dir}/runner.log" 2>&1 &
        echo $! > "${runner_dir}/runner.pid"
    )
    # Read the pid back (the subshell already wrote it)
    local pid
    pid=$(cat "${runner_dir}/runner.pid" 2>/dev/null || echo "?")
    _log "Runner '${runner_name}' started (PID ${pid})"
}

_start_runner_service() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    _log "Starting runner '${runner_name}' (service)..."
    cd "$runner_dir"
    local os
    os="$(uname -s)"
    if [ "$os" = "Linux" ]; then
        sudo ./svc.sh start
    else
        ./svc.sh start
    fi
    _log "Runner '${runner_name}' started via service"
}

_start_single() {
    local runner_dir="$1"
    case "$MODE" in
        nohup)   _start_runner_nohup "$runner_dir" ;;
        service) _start_runner_service "$runner_dir" ;;
        *)       _fatal "Unknown mode: ${MODE}" ;;
    esac
}

_cmd_start() {
    _discover_runners
    if [ "$TARGET" = "all" ]; then
        for d in "${RUNNER_DIRS[@]}"; do
            _start_single "$d"
        done
    else
        local runner_dir
        runner_dir=$(_get_runner_dir_by_id "$RUNNER_ID")
        _start_single "$runner_dir"
    fi
}

# ---------------------------------------------------------------------------
# stop command
# ---------------------------------------------------------------------------
_stop_runner_nohup() {
    local runner_dir="$1"
    local pid_file="${runner_dir}/runner.pid"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    if [ ! -f "$pid_file" ]; then
        _warn "Runner '${runner_name}' has no pid file (not running?)"
        return 0
    fi

    local pid
    pid=$(cat "$pid_file")

    if ! kill -0 "$pid" 2>/dev/null; then
        _warn "Runner '${runner_name}' (PID ${pid}) is not running, cleaning up pid file"
        rm -f "$pid_file"
        return 0
    fi

    _log "Stopping runner '${runner_name}' (PID ${pid})..."
    kill -TERM "$pid"

    # Wait up to 30 seconds for graceful shutdown
    local timeout=30
    while [ $timeout -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        timeout=$((timeout - 1))
    done

    if kill -0 "$pid" 2>/dev/null; then
        _warn "Runner did not stop gracefully, sending SIGKILL"
        kill -9 "$pid" 2>/dev/null || true
        sleep 1
    fi

    rm -f "$pid_file"
    _log "Runner '${runner_name}' stopped"
}

_stop_runner_service() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    _log "Stopping runner '${runner_name}' (service)..."
    cd "$runner_dir"
    local os
    os="$(uname -s)"
    if [ "$os" = "Linux" ]; then
        sudo ./svc.sh stop
    else
        ./svc.sh stop
    fi
    _log "Runner '${runner_name}' stopped via service"
}

_stop_single() {
    local runner_dir="$1"
    case "$MODE" in
        nohup)   _stop_runner_nohup "$runner_dir" ;;
        service) _stop_runner_service "$runner_dir" ;;
        *)       _fatal "Unknown mode: ${MODE}" ;;
    esac
}

_cmd_stop() {
    _discover_runners
    if [ "$TARGET" = "all" ]; then
        for d in "${RUNNER_DIRS[@]}"; do
            _stop_single "$d"
        done
    else
        local runner_dir
        runner_dir=$(_get_runner_dir_by_id "$RUNNER_ID")
        _stop_single "$runner_dir"
    fi
}

# ---------------------------------------------------------------------------
# status command
# ---------------------------------------------------------------------------
_format_uptime() {
    local seconds="$1"
    if [ "$seconds" -lt 60 ]; then
        echo "${seconds}s"
    elif [ "$seconds" -lt 3600 ]; then
        echo "$((seconds / 60))m"
    elif [ "$seconds" -lt 86400 ]; then
        echo "$((seconds / 3600))h $((seconds % 3600 / 60))m"
    else
        echo "$((seconds / 86400))d $((seconds % 86400 / 3600))h"
    fi
}

# Get the uptime in seconds for a running process.
_get_uptime_seconds() {
    local pid="$1"
    local os
    os="$(uname -s)"
    if [ "$os" = "Linux" ]; then
        ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ' || echo "0"
    else
        # macOS: ps -o etime gives elapsed time as [[dd-]hh:]mm:ss
        local etime
        etime=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ' || echo "0")
        _parse_etime "$etime"
    fi
}

# Parse macOS etime format [[dd-]hh:]mm:ss into seconds.
_parse_etime() {
    local etime="$1"
    local days=0 hours=0 minutes=0 seconds=0

    # Strip leading whitespace
    etime=$(echo "$etime" | tr -d ' ')

    # dd-hh:mm:ss
    if [[ "$etime" == *-* ]]; then
        days="${etime%%-*}"
        etime="${etime#*-}"
    fi

    # Count colons to determine format
    local colons
    colons=$(echo "$etime" | tr -cd ':' | wc -c | tr -d ' ')

    if [ "$colons" -eq 2 ]; then
        # hh:mm:ss
        IFS=: read -r hours minutes seconds <<< "$etime"
    elif [ "$colons" -eq 1 ]; then
        # mm:ss
        IFS=: read -r minutes seconds <<< "$etime"
    else
        seconds="$etime"
    fi

    # Remove leading zeros to avoid octal interpretation
    days=$((10#${days}))
    hours=$((10#${hours}))
    minutes=$((10#${minutes}))
    seconds=$((10#${seconds}))

    echo $(( days * 86400 + hours * 3600 + minutes * 60 + seconds ))
}

# Parse device list from a runner's .env file.
_get_devices_from_env() {
    local runner_dir="$1"
    local env_file="${runner_dir}/.env"
    if [ ! -f "$env_file" ]; then
        echo "-"
        return
    fi
    # Try known isolation variable names in priority order
    local var_names=(
        CUDA_VISIBLE_DEVICES
        ASCEND_RT_VISIBLE_DEVICES
        MUSA_VISIBLE_DEVICES
        MACA_VISIBLE_DEVICES
        ROCR_VISIBLE_DEVICES
        ENFLAME_VISIBLE_DEVICES
        XPU_VISIBLE_DEVICES
    )
    local var_name
    for var_name in "${var_names[@]}"; do
        local value
        value=$(grep -E "^${var_name}=" "$env_file" 2>/dev/null | head -1 | cut -d= -f2- || true)
        if [ -n "$value" ]; then
            echo "$value"
            return
        fi
    done
    echo "-"
}

# Detect isolation variable name from a runner's .env file.
_get_isolation_var_from_env() {
    local runner_dir="$1"
    local env_file="${runner_dir}/.env"
    if [ ! -f "$env_file" ]; then
        echo "-"
        return
    fi
    local var_names=(
        CUDA_VISIBLE_DEVICES
        ASCEND_RT_VISIBLE_DEVICES
        MUSA_VISIBLE_DEVICES
        MACA_VISIBLE_DEVICES
        ROCR_VISIBLE_DEVICES
        ENFLAME_VISIBLE_DEVICES
        XPU_VISIBLE_DEVICES
    )
    local var_name
    for var_name in "${var_names[@]}"; do
        if grep -qE "^${var_name}=" "$env_file" 2>/dev/null; then
            echo "$var_name"
            return
        fi
    done
    echo "-"
}

# Query GitHub API for runner statuses (returns JSON array).
_fetch_github_runners() {
    local page=1
    local all_runners="[]"
    while true; do
        local api_url="https://api.github.com/orgs/${ORG}/actions/runners?per_page=100&page=${page}"
        local curl_args=(-s -w '\n%{http_code}' --connect-timeout 15 --max-time 30)
        curl_args+=(-H "Accept: application/vnd.github+json")
        curl_args+=(-H "Authorization: Bearer ${PAT}")
        curl_args+=(-H "X-GitHub-Api-Version: 2022-11-28")

        local response
        response=$(curl "${curl_args[@]}" "$api_url") || { _warn "GitHub API request failed"; return 1; }

        local http_status
        http_status=$(echo "$response" | tail -n1)
        local body
        body=$(echo "$response" | sed '$d')

        if [ "$http_status" != "200" ]; then
            local msg
            msg=$(echo "$body" | jq -r '.message // "unknown error"' 2>/dev/null || echo "HTTP ${http_status}")
            _warn "GitHub API: ${msg}"
            return 1
        fi

        local page_runners
        page_runners=$(echo "$body" | jq '.runners' 2>/dev/null) || return 1
        local count
        count=$(echo "$page_runners" | jq 'length' 2>/dev/null) || return 1

        if [ "$count" -eq 0 ]; then
            break
        fi

        all_runners=$(echo "$all_runners" "$page_runners" | jq -s '.[0] + .[1]')
        page=$((page + 1))
    done
    echo "$all_runners"
}

_cmd_status() {
    _discover_runners

    # Attempt to get PAT for GitHub status (non-fatal)
    local has_github="false"
    local github_runners=""
    if _try_acquire_pat 2>/dev/null; then
        if [ -n "$PAT" ]; then
            github_runners=$(_fetch_github_runners 2>/dev/null) && has_github="true" || true
        fi
    fi

    echo ""
    echo "=== Runner Status ==="

    # Determine whether to show GitHub column
    local gh_header=""
    if [ "$has_github" = "true" ]; then
        gh_header="GitHub Status"
    fi

    # Print header
    printf "%-4s %-40s %-8s %-10s %-10s %-18s %s\n" \
        "ID" "Name" "PID" "State" "Uptime" "Devices" "$gh_header"
    printf "%-4s %-40s %-8s %-10s %-10s %-18s %s\n" \
        "──" "────" "───" "─────" "──────" "───────" \
        "$([ "$has_github" = "true" ] && echo "─────────────" || echo "")"

    local first_dir="${RUNNER_DIRS[0]}"
    local isolation_var
    isolation_var=$(_get_isolation_var_from_env "$first_dir")

    for runner_dir in "${RUNNER_DIRS[@]}"; do
        local rid
        rid=$(_get_runner_id "$runner_dir")
        local rname
        rname=$(_get_runner_name "$runner_dir")
        local devices
        devices=$(_get_devices_from_env "$runner_dir")

        local pid="-" state="stopped" uptime="-"
        local pid_file="${runner_dir}/runner.pid"
        if [ -f "$pid_file" ]; then
            pid=$(cat "$pid_file")
            if kill -0 "$pid" 2>/dev/null; then
                state="running"
                local secs
                secs=$(_get_uptime_seconds "$pid")
                uptime=$(_format_uptime "$secs")
            else
                pid="-"
                state="dead"
            fi
        elif [ "$MODE" = "service" ]; then
            local svc_name="actions.runner.${ORG}.${rname}.service"
            local svc_active
            svc_active=$(systemctl is-active "$svc_name" 2>/dev/null || true)
            case "$svc_active" in
                active)
                    state="running"
                    pid=$(systemctl show -p MainPID --value "$svc_name" 2>/dev/null || echo "-")
                    [ "$pid" = "0" ] && pid="-"
                    if [ "$pid" != "-" ]; then
                        local secs
                        secs=$(_get_uptime_seconds "$pid")
                        uptime=$(_format_uptime "$secs")
                    fi
                    ;;
                failed)   state="dead" ;;
                inactive) state="stopped" ;;
                *)        state="stopped" ;;
            esac
        fi

        # GitHub status
        local gh_status=""
        if [ "$has_github" = "true" ] && [ -n "$github_runners" ]; then
            local gh_entry
            gh_entry=$(echo "$github_runners" | jq -r \
                --arg name "$rname" \
                '.[] | select(.name == $name)' 2>/dev/null || true)
            if [ -n "$gh_entry" ]; then
                local online
                online=$(echo "$gh_entry" | jq -r '.status' 2>/dev/null || echo "unknown")
                local busy
                busy=$(echo "$gh_entry" | jq -r '.busy' 2>/dev/null || echo "false")
                if [ "$busy" = "true" ]; then
                    gh_status="${online} (busy)"
                else
                    gh_status="${online} (idle)"
                fi
            else
                gh_status="not registered"
            fi
        fi

        printf "%-4s %-40s %-8s %-10s %-10s %-18s %s\n" \
            "$rid" "$rname" "$pid" "$state" "$uptime" "$devices" "$gh_status"
    done

    # Footer info
    echo ""
    # Read platform from install stub (written by install.sh at install time)
    local stub="${INSTALL_DIR}/.install-config"
    local _stub_platform="" _stub_count="" _stub_isolation=""
    if [ -f "$stub" ]; then
        _stub_platform=$(grep -E '^ACCEL_PLATFORM=' "$stub" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true)
        _stub_count=$(grep -E '^ACCEL_COUNT=' "$stub" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true)
        _stub_isolation=$(grep -E '^ISOLATION=' "$stub" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true)
    fi
    if [ -n "$_stub_platform" ] && [ "$_stub_platform" != "none" ]; then
        echo "Platform: ${_stub_platform} (${_stub_count:-?} devices)"
    elif command -v _detect_accelerator &>/dev/null; then
        # Fallback: live detection (pre-existing installations without stub)
        _detect_accelerator 2>/dev/null || true
        if [ "${ACCEL_PLATFORM:-none}" != "none" ]; then
            echo "Platform: ${ACCEL_PLATFORM} (${ACCEL_COUNT:-?} devices)"
        fi
    fi
    if [ -n "$_stub_isolation" ]; then
        echo "Isolation: ${_stub_isolation}$([ "$isolation_var" != "-" ] && echo " (${isolation_var})" || true)"
    elif [ "$isolation_var" != "-" ]; then
        echo "Isolation: soft (${isolation_var})"
    fi
    echo "Install dir: ${INSTALL_DIR}"
    echo ""
}

# ---------------------------------------------------------------------------
# logs command
# ---------------------------------------------------------------------------
_cmd_logs() {
    if [ -z "${RUNNER_ID:-}" ]; then
        _fatal "logs command requires --runner-id <N>"
    fi

    local runner_dir
    runner_dir=$(_get_runner_dir_by_id "$RUNNER_ID")

    local log_file="${runner_dir}/runner.log"
    if [ ! -f "$log_file" ]; then
        # Fall back to the runner's internal diagnostic logs
        local diag_pattern="${runner_dir}/_diag/Runner_*.log"
        # shellcheck disable=SC2086
        log_file=$(ls -t $diag_pattern 2>/dev/null | head -1 || true)
        if [ -z "$log_file" ]; then
            _fatal "No log file found for runner ${RUNNER_ID}"
        fi
        _log "Using diagnostic log: ${log_file}"
    fi

    if [ "$FOLLOW" = "true" ]; then
        tail -f "$log_file"
    else
        tail -n "$LOG_LINES" "$log_file"
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    local command="${1:-}"
    shift || true

    case "$command" in
        start)
            _parse_target_args "$@"
            ;;
        stop)
            _parse_target_args "$@"
            ;;
        status)
            _parse_options "$@"
            ;;
        logs)
            _parse_options "$@"
            ;;
        --help|-h|help)
            _usage
            exit 0
            ;;
        "")
            _fatal "No command specified. Use --help for usage."
            ;;
        *)
            _fatal "Unknown command: ${command}. Use --help for usage."
            ;;
    esac

    # After INSTALL_DIR is finalised (possibly set via --install-dir above),
    # read SERVICE_INSTALL from the stub and honour it — unless the user
    # already passed --mode explicitly.
    if [ -z "${MODE_CLI:-}" ]; then
        local stub="${INSTALL_DIR}/.install-config"
        if [ -f "$stub" ]; then
            local _stub_service
            _stub_service=$(grep -E '^SERVICE_INSTALL=' "$stub" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true)
            if [ "${_stub_service:-false}" = "true" ]; then
                MODE="service"
            fi
        fi
    fi

    case "$command" in
        start)  _cmd_start ;;
        stop)   _cmd_stop ;;
        status) _cmd_status ;;
        logs)   _cmd_logs ;;
    esac
}

main "$@"
