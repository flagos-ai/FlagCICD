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

# Uninstall and deregister GitHub Actions self-hosted runners.
#
# Usage:
#   ./uninstall.sh [OPTIONS]
#
# Options:
#   --org <ORG>            GitHub Organization (default: flagos-ai)
#   --install-dir <PATH>   Install root directory (default: ~/actions-runner)
#   --env-file <PATH>      Read PAT and config from env file
#   --yes                  Skip confirmation prompts
#   --help                 Show help and exit

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=lib/detect_platform.sh
source "${SCRIPT_DIR}/lib/detect_platform.sh"

# =============================================================================
# Defaults
# =============================================================================
ORG="flagos-ai"
INSTALL_DIR="${HOME}/actions-runner"
ENV_FILE=""
YES="false"
PAT=""

LOG_PREFIX="[uninstall]"

# =============================================================================
# Logging
# =============================================================================
_log()   { echo "${LOG_PREFIX} $*"; }
_warn()  { echo "${LOG_PREFIX} WARNING: $*" >&2; }
_fatal() { echo "${LOG_PREFIX} ERROR: $*" >&2; exit 1; }

# =============================================================================
# Error handling
# =============================================================================
_on_interrupt() {
    echo ""
    _warn "Interrupted."
    exit 130
}
trap '_on_interrupt' INT TERM

# =============================================================================
# Usage
# =============================================================================
_usage() {
    cat <<'EOF'
Usage: uninstall.sh [OPTIONS]

Uninstall and deregister GitHub Actions self-hosted runners.

Options:
  --org <ORG>            GitHub Organization (default: flagos-ai)
  --install-dir <PATH>   Install root directory (default: ~/actions-runner)
  --env-file <PATH>      Read PAT and config from env file
  --yes                  Skip confirmation prompts
  --help                 Show help and exit

PAT is required for deregistration. Obtained via:
  1. GITHUB_PAT environment variable
  2. Encrypted .pat.enc file in install directory
  3. --env-file containing GITHUB_PAT
  4. Interactive prompt (read -s)
EOF
}

# =============================================================================
# PAT acquisition (same logic as install.sh)
# =============================================================================
_decrypt_pat() {
    local enc_file="${INSTALL_DIR}/.pat.enc"
    if [ ! -f "$enc_file" ]; then return 1; fi
    if [ ! -t 0 ]; then
        _warn "Cannot decrypt .pat.enc in non-interactive mode"
        return 1
    fi
    local enc_pass
    read -rsp "${LOG_PREFIX} Enter password for .pat.enc: " enc_pass
    echo ""
    PAT=$(openssl enc -aes-256-cbc -pbkdf2 -d -salt -pass "pass:${enc_pass}" -base64 \
        -in "$enc_file" 2>/dev/null) || { _warn "Decryption failed (wrong password?)"; return 1; }
}

_acquire_pat() {
    # 1. Environment variable
    if [ -n "${GITHUB_PAT:-}" ]; then PAT="$GITHUB_PAT"; return; fi
    # 2. Encrypted file
    if [ -f "${INSTALL_DIR}/.pat.enc" ]; then
        _decrypt_pat && [ -n "$PAT" ] && return
    fi
    # 3. Already set from env file
    if [ -n "${PAT:-}" ]; then return; fi
    # 4. Interactive prompt
    if [ -t 0 ]; then
        read -rsp "${LOG_PREFIX} Enter GitHub PAT: " PAT
        echo ""
        [ -n "$PAT" ] || _fatal "PAT cannot be empty"
        return
    fi
    _fatal "No PAT provided. Set GITHUB_PAT env var, use --env-file, or run interactively"
}

_mask_pat() {
    local pat="$1"
    if [ ${#pat} -gt 4 ]; then
        echo "***${pat: -4}"
    else
        echo "****"
    fi
}

# =============================================================================
# Parse arguments
# =============================================================================
_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --org)
                ORG="${2:?--org requires a value}"
                shift 2
                ;;
            --install-dir)
                INSTALL_DIR="${2:?--install-dir requires a value}"
                shift 2
                ;;
            --env-file)
                ENV_FILE="${2:?--env-file requires a value}"
                shift 2
                ;;
            --yes)
                YES="true"
                shift
                ;;
            --help|-h)
                _usage
                exit 0
                ;;
            *)
                _fatal "Unknown option: $1. Use --help for usage."
                ;;
        esac
    done
}

# =============================================================================
# Runner discovery
# =============================================================================
_discover_runners() {
    RUNNER_DIRS=()
    if [ -f "${INSTALL_DIR}/.runner" ]; then
        # Single runner mode
        RUNNER_DIRS=("$INSTALL_DIR")
    else
        # Multi runner mode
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

_get_runner_name() {
    local runner_dir="$1"
    if [ -f "${runner_dir}/.runner" ] && command -v jq &>/dev/null; then
        jq -r '.agentName // "unknown"' "${runner_dir}/.runner" 2>/dev/null || echo "unknown"
    else
        basename "$runner_dir"
    fi
}

# =============================================================================
# Stop runner (best effort)
# =============================================================================
_stop_runner() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    # Try stopping via pid file (nohup mode)
    local pid_file="${runner_dir}/runner.pid"
    if [ -f "$pid_file" ]; then
        local pid
        pid=$(cat "$pid_file")
        if kill -0 "$pid" 2>/dev/null; then
            _log "Stopping runner '${runner_name}' (PID ${pid})..."
            kill -TERM "$pid" 2>/dev/null || true
            local timeout=15
            while [ $timeout -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
                sleep 1
                timeout=$((timeout - 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                kill -9 "$pid" 2>/dev/null || true
            fi
        fi
        rm -f "$pid_file"
    fi

    # Try stopping via svc.sh (service mode)
    if [ -f "${runner_dir}/svc.sh" ]; then
        local os
        os="$(uname -s)"
        if [ "$os" = "Linux" ]; then
            sudo "${runner_dir}/svc.sh" stop 2>/dev/null || true
        else
            "${runner_dir}/svc.sh" stop 2>/dev/null || true
        fi
        _log "Service for '${runner_name}' stopped"
    fi
}

# =============================================================================
# Deregister runner
# =============================================================================
_fetch_removal_token() {
    local api_url="https://api.github.com/orgs/${ORG}/actions/runners/remove-token"
    local curl_args=(-s -X POST -w '\n%{http_code}' --connect-timeout 15 --max-time 30)
    curl_args+=(-H "Accept: application/vnd.github+json")
    curl_args+=(-H "Authorization: Bearer ${PAT}")
    curl_args+=(-H "X-GitHub-Api-Version: 2022-11-28")

    local response
    response=$(curl "${curl_args[@]}" "$api_url")
    local http_status
    http_status=$(echo "$response" | tail -n1)
    local body
    body=$(echo "$response" | sed '$d')

    if [ "$http_status" != "201" ]; then
        _warn "Failed to fetch removal token (HTTP ${http_status}): $(echo "$body" | jq -r '.message // "unknown error"' 2>/dev/null || echo "$body")"
        return 1
    fi

    REMOVAL_TOKEN=$(echo "$body" | jq -r '.token')
}

_deregister_runner() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")

    _log "Deregistering runner '${runner_name}'..."

    if _fetch_removal_token; then
        # GitHub Actions runner refuses to run as root unless this variable is set.
        [ "$(id -u)" = "0" ] && export RUNNER_ALLOW_RUNASROOT=1
        cd "$runner_dir"
        # config.sh remove handles stop + svc uninstall + GitHub deregistration in one step.
        ./config.sh remove --token "$REMOVAL_TOKEN" 2>&1 || {
            _warn "config.sh remove failed for '${runner_name}'. You may need to remove it manually from GitHub org settings."
            # Fall back: uninstall the service unit manually so systemd is left clean.
            if [ -f "${runner_dir}/svc.sh" ]; then
                local os
                os="$(uname -s)"
                if [ "$os" = "Linux" ]; then
                    sudo "${runner_dir}/svc.sh" uninstall 2>/dev/null || true
                else
                    "${runner_dir}/svc.sh" uninstall 2>/dev/null || true
                fi
            fi
        }
    else
        _warn "Could not deregister '${runner_name}'. Remove it manually: https://github.com/organizations/${ORG}/settings/actions/runners"
        # Still uninstall the service unit so systemd is left clean.
        if [ -f "${runner_dir}/svc.sh" ]; then
            local os
            os="$(uname -s)"
            if [ "$os" = "Linux" ]; then
                sudo "${runner_dir}/svc.sh" uninstall 2>/dev/null || true
            else
                "${runner_dir}/svc.sh" uninstall 2>/dev/null || true
            fi
        fi
    fi
}

# =============================================================================
# Clean up systemd drop-in (hard isolation)
# =============================================================================
_cleanup_systemd_dropin() {
    local runner_dir="$1"
    local runner_name
    runner_name=$(_get_runner_name "$runner_dir")
    # The service name pattern used by the runner's svc.sh
    local service_name
    service_name=$(basename "${runner_dir}" | sed 's/[^a-zA-Z0-9._-]//g')
    local dropin_dir="/etc/systemd/system/actions.runner.${ORG}.${service_name}.service.d"
    if [ -d "$dropin_dir" ]; then
        _log "Removing systemd drop-in for '${runner_name}'..."
        sudo rm -rf "$dropin_dir"
        sudo systemctl daemon-reload 2>/dev/null || true
    fi
}

# =============================================================================
# Main
# =============================================================================
main() {
    _parse_args "$@"

    # Source env file if provided
    if [ -n "$ENV_FILE" ]; then
        if [ ! -f "$ENV_FILE" ]; then
            _fatal "Env file not found: ${ENV_FILE}"
        fi
        # Check permissions
        local file_perms
        file_perms=$(stat -c '%a' "$ENV_FILE" 2>/dev/null || stat -f '%Lp' "$ENV_FILE" 2>/dev/null || echo "unknown")
        if [ "$file_perms" != "600" ] && [ "$file_perms" != "unknown" ]; then
            _warn "Env file permissions are ${file_perms} (recommended: 600)"
        fi
        set -a
        # shellcheck source=/dev/null
        source "$ENV_FILE"
        set +a
    fi

    # Expand tilde in INSTALL_DIR
    INSTALL_DIR="${INSTALL_DIR/#\~/$HOME}"

    echo "=== Step 1: Discover runners ==="
    if [ ! -d "$INSTALL_DIR" ]; then
        _fatal "Install directory not found: ${INSTALL_DIR}"
    fi
    _discover_runners
    _log "Found ${#RUNNER_DIRS[@]} runner(s) in ${INSTALL_DIR}"

    # List runners to be removed
    echo ""
    echo "Runners to be uninstalled:"
    for runner_dir in "${RUNNER_DIRS[@]}"; do
        local name
        name=$(_get_runner_name "$runner_dir")
        echo "  - ${name} (${runner_dir})"
    done
    echo ""

    # Confirm
    if [ "$YES" != "true" ] && [ -t 0 ]; then
        read -rp "${LOG_PREFIX} Proceed with uninstall? [y/N]: " confirm
        case "$confirm" in
            [yY]|[yY][eE][sS]) ;;
            *) _log "Aborted."; exit 0 ;;
        esac
    fi

    echo ""
    echo "=== Step 2: Acquire PAT for deregistration ==="
    _acquire_pat
    _log "PAT: $(_mask_pat "$PAT")"

    echo ""
    echo "=== Step 3: Stop and deregister runners ==="
    for runner_dir in "${RUNNER_DIRS[@]}"; do
        local name
        name=$(_get_runner_name "$runner_dir")
        echo ""
        _log "--- Processing '${name}' ---"

        # Stop
        _stop_runner "$runner_dir"

        # Deregister
        _deregister_runner "$runner_dir"

        # Clean up systemd drop-in if present
        _cleanup_systemd_dropin "$runner_dir"
    done

    echo ""
    echo "=== Step 4: Clean up files ==="
    _log "Removing install directory: ${INSTALL_DIR}"
    rm -rf "$INSTALL_DIR"

    # Remove encrypted PAT file location reference
    _log "Cleanup complete"

    echo ""
    echo "=== Uninstall Complete ==="
    echo "  Removed: ${#RUNNER_DIRS[@]} runner(s)"
    echo "  Directory: ${INSTALL_DIR} (deleted)"
    echo ""
    echo "  Note: If deregistration failed for any runner, remove it manually:"
    echo "    https://github.com/organizations/${ORG}/settings/actions/runners"
}

main "$@"
