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

# Installs and registers GitHub Actions self-hosted runners for the flagos-ai
# organization.  Supports multi-runner setups with per-runner accelerator
# device isolation (soft via environment variables, hard via cgroups).
#
# Usage:
#   ./install.sh [OPTIONS]
#
# Examples:
#   ./install.sh                                        # interactive
#   ./install.sh --env-file .env --yes                  # batch / non-interactive
#   ./install.sh --device-type a100 --num-runners 2     # 2 runners, auto-split GPUs

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=lib/detect_platform.sh
source "${SCRIPT_DIR}/lib/detect_platform.sh"

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
LOG_PREFIX="[install]"
_log()      { echo "${LOG_PREFIX} $*"; }
_warn()     { echo "${LOG_PREFIX} WARNING: $*" >&2; }
_fatal()    { echo "${LOG_PREFIX} ERROR: $*" >&2; exit 1; }
_mask_pat() { local t="${1:-}"; [ ${#t} -ge 4 ] && echo "***${t: -4}" || echo "***"; }

# ---------------------------------------------------------------------------
# Error / interrupt handling
# ---------------------------------------------------------------------------
_on_error()     { _warn "An error occurred. Check the output above."; }
_on_interrupt() { echo ""; _warn "Interrupted. Partial installation may remain at ${INSTALL_DIR:-~/actions-runner}"; exit 130; }
trap '_on_error' ERR
trap '_on_interrupt' INT TERM

# ---------------------------------------------------------------------------
# Configuration cache helpers
# ---------------------------------------------------------------------------
_LAST_CONFIG="${HOME}/.config/flagcicd/last-install.conf"

_load_cached_config() {
    if [ -f "$_LAST_CONFIG" ]; then
        # Only fill variables that are still empty (CLI and env-file take precedence)
        local _key _val
        while IFS='=' read -r _key _val; do
            [[ "$_key" =~ ^#.*$ || -z "$_key" ]] && continue
            # Strip surrounding quotes
            _val="${_val#\"}" ; _val="${_val%\"}"
            _val="${_val#\'}" ; _val="${_val%\'}"
            if [ -z "${!_key:-}" ]; then
                eval "${_key}=\"\${_val}\""
            fi
        done < "$_LAST_CONFIG"
        _log "Loaded cached config from ${_LAST_CONFIG}"
    fi
}

_config_content() {
    cat <<EOF
# Auto-saved by install.sh — $(date -u +%Y-%m-%dT%H:%M:%SZ)
# Re-run install.sh to reuse these values; CLI args and --env-file override them.
ORG="${ORG}"
ACCEL_PLATFORM="${ACCEL_PLATFORM}"
ACCEL_COUNT="${ACCEL_COUNT}"
DEVICE_TYPE="${DEVICE_TYPE}"
NODE_ID="${NODE_ID}"
LABELS="${LABELS}"
NUM_RUNNERS="${NUM_RUNNERS}"
ISOLATION="${ISOLATION}"
INSTALL_DIR="${INSTALL_DIR}"
RUNNER_GROUP="${RUNNER_GROUP}"
WORK_DIR="${WORK_DIR}"
SERVICE_INSTALL="${SERVICE_INSTALL:-false}"
EOF
}

_save_cached_config() {
    # 1. User-level cache (for next install run)
    mkdir -p "$(dirname "$_LAST_CONFIG")"
    _config_content > "$_LAST_CONFIG"
    chmod 600 "$_LAST_CONFIG"
    _log "Saved config to ${_LAST_CONFIG}"

    # 2. Install-dir stub (for manage.sh / uninstall.sh to read)
    local stub="${INSTALL_DIR}/.install-config"
    mkdir -p "$INSTALL_DIR"
    _config_content > "$stub"
    chmod 600 "$stub"
    _log "Saved install stub to ${stub}"
}

_prompt() {
    local prompt="$1" default="${2:-}" var_name="$3"
    # Skip when already set via CLI or env-file
    if [ -n "${!var_name:-}" ]; then return; fi
    if [ -n "$default" ]; then
        read -rp "${prompt} [${default}]: " _val
        eval "${var_name}=\"\${_val:-${default}}\""
    else
        read -rp "${prompt}: " _val
        eval "${var_name}=\"\${_val}\""
    fi
}

_confirm() {
    local prompt="$1"
    if [ "${YES:-}" = "true" ]; then return 0; fi
    read -rp "${prompt} [Y/n]: " _ans
    case "${_ans,,}" in
        n|no) return 1 ;;
        *)    return 0 ;;
    esac
}

# ---------------------------------------------------------------------------
# PAT helpers
# ---------------------------------------------------------------------------
_decrypt_pat() {
    local enc_file="${INSTALL_DIR}/.pat.enc"
    if [ ! -f "$enc_file" ]; then return 1; fi
    local enc_pass
    read -rsp "${LOG_PREFIX} Enter password for .pat.enc: " enc_pass; echo ""
    PAT=$(openssl enc -aes-256-cbc -pbkdf2 -d -salt \
        -pass "pass:${enc_pass}" -base64 -in "$enc_file" 2>/dev/null) \
        || _fatal "Decryption failed (wrong password?)"
}

_acquire_pat() {
    # 1. Environment variable
    if [ -n "${GITHUB_PAT:-}" ]; then PAT="$GITHUB_PAT"; return; fi
    # 2. Encrypted file
    if [ -f "${INSTALL_DIR}/.pat.enc" ]; then _decrypt_pat && return; fi
    # 3. Already set (e.g. from env-file source)
    if [ -n "${PAT:-}" ]; then return; fi
    # 4. Interactive prompt
    if [ -t 0 ]; then
        read -rsp "${LOG_PREFIX} Enter GitHub PAT: " PAT; echo ""
        [ -n "$PAT" ] || _fatal "PAT cannot be empty"
        return
    fi
    _fatal "No PAT provided. Set GITHUB_PAT env var, use --env-file, or run interactively"
}

_choose_auth_mode() {
    # Already resolved (--token CLI flag or GITHUB_RUNNER_TOKEN env var)
    if [ -n "${REGISTRATION_TOKEN:-}" ]; then return; fi

    # Non-interactive: fall through to PAT flow
    if [ ! -t 0 ]; then
        _acquire_pat
        return
    fi

    echo ""
    echo "Select authentication mode:"
    echo "  1) Registration token  — paste the token from GitHub's 'Add new runner' UI"
    echo "                           (no API call needed; token expires in 1 hour)"
    echo "  2) PAT                 — a Personal Access Token; the script exchanges it"
    echo "                           for a registration token automatically"
    local choice
    read -rp "${LOG_PREFIX} Enter choice [1/2] (default: 2): " choice
    case "${choice:-2}" in
        1)
            read -rsp "${LOG_PREFIX} Paste registration token: " REGISTRATION_TOKEN; echo ""
            [ -n "$REGISTRATION_TOKEN" ] || _fatal "Registration token cannot be empty"
            ;;
        2|*)
            _acquire_pat
            ;;
    esac
}

_offer_encrypt_pat() {
    # Only offer when running interactively and PAT was entered manually
    [ -t 0 ] || return 0
    [ -z "${GITHUB_PAT:-}" ] || return 0  # came from env, don't store
    if _confirm "${LOG_PREFIX} Encrypt and save PAT for future use?"; then
        local enc_pass enc_pass2
        read -rsp "${LOG_PREFIX} Enter encryption password: " enc_pass; echo ""
        read -rsp "${LOG_PREFIX} Confirm encryption password: " enc_pass2; echo ""
        if [ "$enc_pass" != "$enc_pass2" ]; then
            _warn "Passwords do not match. Skipping encryption."
            return 0
        fi
        local enc_dir="$INSTALL_DIR"
        [ "$NUM_RUNNERS" -gt 1 ] && enc_dir="${INSTALL_DIR}"
        echo "$PAT" | openssl enc -aes-256-cbc -pbkdf2 -salt \
            -pass "pass:${enc_pass}" -base64 > "${enc_dir}/.pat.enc"
        chmod 600 "${enc_dir}/.pat.enc"
        _log "PAT encrypted and saved to ${enc_dir}/.pat.enc"
    fi
}

# ---------------------------------------------------------------------------
# OS / arch detection
# ---------------------------------------------------------------------------
_detect_os_arch() {
    local os arch
    os="$(uname -s)"
    arch="$(uname -m)"

    case "$os" in
        Linux)  RUNNER_OS="linux" ;;
        Darwin) RUNNER_OS="osx"   ;;
        *)      _fatal "Unsupported operating system: $os" ;;
    esac

    case "$arch" in
        x86_64)         RUNNER_ARCH="x64"   ;;
        aarch64|arm64)  RUNNER_ARCH="arm64" ;;
        *)              _fatal "Unsupported architecture: $arch" ;;
    esac

    RUNNER_PLATFORM="${RUNNER_OS}-${RUNNER_ARCH}"
}

# ---------------------------------------------------------------------------
# Prerequisite check
# ---------------------------------------------------------------------------
_check_prerequisites() {
    local missing=()
    for cmd in curl tar jq openssl; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    # shasum on macOS, sha256sum on Linux
    if ! command -v shasum &>/dev/null && ! command -v sha256sum &>/dev/null; then
        missing+=("shasum/sha256sum")
    fi
    if [ ${#missing[@]} -gt 0 ]; then
        _fatal "Missing required tools: ${missing[*]}. Please install them first."
    fi
}

# ---------------------------------------------------------------------------
# Proxy setup
# ---------------------------------------------------------------------------
_setup_proxy() {
    # Env-file values (sourced earlier) take precedence; fall back to existing
    # environment variables.  Normalize: if only one case is set, copy to the other.
    HTTP_PROXY="${HTTP_PROXY:-${http_proxy:-}}"
    HTTPS_PROXY="${HTTPS_PROXY:-${https_proxy:-}}"
    NO_PROXY="${NO_PROXY:-${no_proxy:-}}"

    # If only one of HTTP/HTTPS proxy is set, mirror it to the other so that
    # both plain-HTTP and HTTPS curl calls go through the proxy.
    [ -z "${HTTPS_PROXY:-}" ] && HTTPS_PROXY="${HTTP_PROXY:-}"
    [ -z "${HTTP_PROXY:-}" ]  && HTTP_PROXY="${HTTPS_PROXY:-}"

    http_proxy="${http_proxy:-${HTTP_PROXY:-}}"
    https_proxy="${https_proxy:-${HTTPS_PROXY:-}}"
    no_proxy="${no_proxy:-${NO_PROXY:-}}"

    [ -n "${HTTP_PROXY:-}" ]  && export HTTP_PROXY http_proxy
    [ -n "${HTTPS_PROXY:-}" ] && export HTTPS_PROXY https_proxy
    [ -n "${NO_PROXY:-}" ]    && export NO_PROXY no_proxy

    if [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]; then
        _log "Proxy configured: HTTP_PROXY=${HTTP_PROXY:-<unset>}  HTTPS_PROXY=${HTTPS_PROXY:-<unset>}  NO_PROXY=${NO_PROXY:-<unset>}"
    fi
}

# ---------------------------------------------------------------------------
# GitHub API helpers
# ---------------------------------------------------------------------------
_fetch_registration_token() {
    local api_url="https://api.github.com/orgs/${ORG}/actions/runners/registration-token"
    local curl_args=(-s -X POST -w '\n%{http_code}' --connect-timeout 15 --max-time 30)
    curl_args+=(-H "Accept: application/vnd.github+json")
    curl_args+=(-H "Authorization: Bearer ${PAT}")
    curl_args+=(-H "X-GitHub-Api-Version: 2022-11-28")

    local response http_status body curl_exit=0
    response=$(curl "${curl_args[@]}" "$api_url") || curl_exit=$?
    if [ "$curl_exit" -ne 0 ]; then
        _fatal "curl failed (exit ${curl_exit}) connecting to api.github.com — check network/proxy reachability"
    fi
    http_status=$(echo "$response" | tail -n1)
    body=$(echo "$response" | sed '$d')

    case "$http_status" in
        201) ;;
        401) _fatal "Authentication failed (HTTP 401). Check that your PAT is valid." ;;
        403) _fatal "Permission denied (HTTP 403). The PAT needs organization_self_hosted_runners:write (fine-grained) or admin:org (classic)." ;;
        404) _fatal "Organization '${ORG}' not found (HTTP 404) or PAT cannot access it." ;;
        *)   _fatal "Failed to fetch registration token (HTTP ${http_status}): $(echo "$body" | jq -r '.message // "unknown error"')" ;;
    esac

    REGISTRATION_TOKEN=$(echo "$body" | jq -r '.token')
}

_resolve_runner_version() {
    if [ -n "${RUNNER_VERSION:-}" ]; then return; fi
    _log "Resolving latest runner version..."
    local curl_args=(-s -w '\n%{http_code}' --connect-timeout 15 --max-time 30)
    curl_args+=(-H "Accept: application/vnd.github+json")
    local response http_status body curl_exit=0
    response=$(curl "${curl_args[@]}" "https://api.github.com/repos/actions/runner/releases/latest") || curl_exit=$?
    if [ "$curl_exit" -ne 0 ]; then
        _fatal "curl failed (exit ${curl_exit}) resolving runner version — check network/proxy reachability"
    fi
    http_status=$(echo "$response" | tail -n1)
    body=$(echo "$response" | sed '$d')
    if [ "$http_status" != "200" ]; then
        _fatal "Failed to resolve latest runner version (HTTP ${http_status})"
    fi
    RUNNER_VERSION=$(echo "$body" | jq -r '.tag_name' | sed 's/^v//')
    _log "Latest runner version: ${RUNNER_VERSION}"
}

# ---------------------------------------------------------------------------
# Download runner package
# ---------------------------------------------------------------------------
_download_runner() {
    local tarball="actions-runner-${RUNNER_PLATFORM}-${RUNNER_VERSION}.tar.gz"
    local url="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${tarball}"

    RUNNER_TARBALL_PATH="${TMPDIR:-/tmp}/actions-runner-${RUNNER_VERSION}-${RUNNER_PLATFORM}.tar.gz"

    if [ -f "$RUNNER_TARBALL_PATH" ]; then
        # A cached tarball may be truncated (e.g. a previously interrupted
        # download); verify it is a readable gzip archive before reusing it.
        if tar -tzf "$RUNNER_TARBALL_PATH" &>/dev/null; then
            _log "Runner package already downloaded: ${RUNNER_TARBALL_PATH}"
            return
        fi
        _warn "Cached runner package is corrupt; re-downloading."
        rm -f "$RUNNER_TARBALL_PATH"
    fi

    _log "Downloading runner v${RUNNER_VERSION} for ${RUNNER_PLATFORM}..."
    # Download to a partial file first so an interrupted curl never leaves a
    # truncated tarball at the cache path.
    local partial="${RUNNER_TARBALL_PATH}.partial"
    local curl_args=(-L -o "$partial" --fail --retry 3 --retry-delay 5)
    if ! curl "${curl_args[@]}" "$url"; then
        rm -f "$partial"
        _fatal "Failed to download runner package from ${url}"
    fi
    mv "$partial" "$RUNNER_TARBALL_PATH"
}

# ---------------------------------------------------------------------------
# Install a single runner instance
# ---------------------------------------------------------------------------
_install_single_runner() {
    local idx="$1"
    local runner_dir runner_name

    if [ "$NUM_RUNNERS" -eq 1 ]; then
        runner_dir="$INSTALL_DIR"
        runner_name="flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}"
    else
        runner_dir="${INSTALL_DIR}/runner-${idx}"
        runner_name="flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}-${idx}"
    fi

    _log "--- Installing runner ${idx}: ${runner_name} ---"

    # Create directory and extract
    mkdir -p "$runner_dir"
    _log "Extracting runner to ${runner_dir}..."
    tar xzf "$RUNNER_TARBALL_PATH" -C "$runner_dir"

    # Configure runner
    _log "Configuring runner '${runner_name}'..."
    # Remove stale local credentials so config.sh does not refuse with
    # "already configured" when the directory was not fully cleaned up.
    rm -f "${runner_dir}/.runner" "${runner_dir}/.credentials" "${runner_dir}/.credentials_rsaparams"
    local config_args=(--unattended)
    config_args+=(--url "https://github.com/${ORG}")
    config_args+=(--token "$REGISTRATION_TOKEN")
    config_args+=(--name "$runner_name")
    config_args+=(--runnergroup "$RUNNER_GROUP")
    config_args+=(--work "$WORK_DIR")
    config_args+=(--replace)
    if [ -n "${LABELS:-}" ]; then
        config_args+=(--labels "$LABELS")
    fi

    "${runner_dir}/config.sh" "${config_args[@]}"

    # Write .env file (proxy + device isolation)
    _write_runner_env "$idx" "$runner_dir"

    # Hard isolation via systemd drop-in
    if [ "$ISOLATION" = "hard" ] && [ "${SERVICE_INSTALL:-}" = "true" ]; then
        _setup_hard_isolation "$idx" "$runner_dir" "$runner_name"
    fi

    # Service installation (without starting)
    if [ "${SERVICE_INSTALL:-}" = "true" ]; then
        _install_service "$runner_dir"
    fi
}

# ---------------------------------------------------------------------------
# Write per-runner .env file
# ---------------------------------------------------------------------------
_write_runner_env() {
    local idx="$1" runner_dir="$2"
    local env_file="${runner_dir}/.env"

    {
        echo "# Auto-generated by install.sh — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "# Runner index: ${idx}"

        # Proxy (lowercase — GitHub runner on Linux/macOS reads lowercase;
        # see https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/use-proxy-servers)
        [ -n "${HTTP_PROXY:-}" ]  && echo "http_proxy=${HTTP_PROXY}"
        [ -n "${HTTPS_PROXY:-}" ] && echo "https_proxy=${HTTPS_PROXY}"
        [ -n "${NO_PROXY:-}" ]    && echo "no_proxy=${NO_PROXY}"

        # Device isolation
        if [ "$NUM_RUNNERS" -gt 1 ] && [ "$ACCEL_PLATFORM" != "none" ]; then
            local devices
            devices=$(_get_runner_devices "$idx")
            if [ -n "$devices" ]; then
                _get_isolation_env_vars "$ACCEL_PLATFORM" "$devices"
            fi
        fi
    } > "$env_file"

    _log "Wrote ${env_file}"
}

# ---------------------------------------------------------------------------
# Get device indices for a specific runner
# ---------------------------------------------------------------------------
_get_runner_devices() {
    local idx="$1"
    local alloc
    alloc=$(_compute_device_allocation "$ACCEL_COUNT" "$NUM_RUNNERS")
    echo "$alloc" | grep "^${idx}:" | cut -d: -f2
}

# ---------------------------------------------------------------------------
# Hard isolation — systemd drop-in
# ---------------------------------------------------------------------------
_setup_hard_isolation() {
    local idx="$1" runner_dir="$2" runner_name="$3"

    if [ "$RUNNER_OS" != "linux" ]; then
        _warn "Hard isolation via cgroups is only supported on Linux. Skipping."
        return
    fi

    if ! _supports_hard_isolation "$ACCEL_PLATFORM"; then
        _warn "Hard isolation is not supported for platform '${ACCEL_PLATFORM}'. Falling back to soft isolation."
        return
    fi

    # Discover systemd service name from svc.sh
    # The runner service name follows the pattern: actions.runner.<org>-<name>.<name>.service
    local svc_name
    svc_name="actions.runner.${ORG}.${runner_name}.service"
    local dropin_dir="/etc/systemd/system/${svc_name}.d"

    _log "Setting up hard isolation (cgroups) for ${runner_name}..."

    local devices
    devices=$(_get_runner_devices "$idx")

    # Build DeviceAllow lines
    local allow_lines=""

    # Shared management devices
    local shared_dev
    while IFS= read -r shared_dev; do
        [ -n "$shared_dev" ] && [ -e "$shared_dev" ] && \
            allow_lines+="DeviceAllow=${shared_dev} rw\n"
    done < <(_get_shared_device_files "$ACCEL_PLATFORM")

    # Per-device files
    local dev_idx
    for dev_idx in ${devices//,/ }; do
        local dev_file
        while IFS= read -r dev_file; do
            [ -n "$dev_file" ] && [ -e "$dev_file" ] && \
                allow_lines+="DeviceAllow=${dev_file} rw\n"
        done < <(_get_device_files "$ACCEL_PLATFORM" "$dev_idx")
    done

    # Write drop-in
    sudo mkdir -p "$dropin_dir"
    printf "[Service]\nDevicePolicy=closed\n%b" "$allow_lines" \
        | sudo tee "${dropin_dir}/device-isolation.conf" > /dev/null
    sudo systemctl daemon-reload

    _log "Created systemd drop-in: ${dropin_dir}/device-isolation.conf"
}

# ---------------------------------------------------------------------------
# Service installation (systemd / launchd)
# ---------------------------------------------------------------------------
_install_service() {
    local runner_dir="$1"

    if [ "$RUNNER_OS" = "linux" ]; then
        if ! command -v systemctl &>/dev/null; then
            _warn "systemd not available. Skipping service installation. Use 'manage.sh start' with nohup mode."
            return
        fi
        _log "Installing systemd service..."
        cd "$runner_dir"
        # If a stale unit file exists (e.g. from a failed previous uninstall),
        # remove it so svc.sh install does not refuse with "exists".
        local svc_name
        svc_name=$(sudo ./svc.sh 2>/dev/null | grep -oE 'actions\.runner\.[^ ]+' | head -1 || true)
        if [ -z "$svc_name" ]; then
            # Derive name from runner config as fallback
            local runner_name
            runner_name=$(grep -oP '"agentName"\s*:\s*"\K[^"]+' .runner 2>/dev/null || basename "$runner_dir")
            svc_name="actions.runner.${ORG}.${runner_name}"
        fi
        local unit_file="/etc/systemd/system/${svc_name}.service"
        if [ -f "$unit_file" ]; then
            _log "Removing stale service unit: ${unit_file}"
            sudo systemctl stop "${svc_name}.service" 2>/dev/null || true
            sudo systemctl disable "${svc_name}.service" 2>/dev/null || true
            sudo rm -f "$unit_file"
            sudo systemctl daemon-reload
        fi
        sudo ./svc.sh install "$(whoami)"
        _log "Systemd service installed (not started). Use 'manage.sh start' to start."
    elif [ "$RUNNER_OS" = "osx" ]; then
        _log "Installing launchd service..."
        cd "$runner_dir"
        ./svc.sh install
        _log "Launchd service installed (not started). Use 'manage.sh start' to start."
    fi
}

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------
_usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Install and register GitHub Actions self-hosted runners for an organization.
Runs interactively by default; all prompts can be skipped via CLI flags or
an env-file for batch deployments.

Options:
  --env-file <PATH>          Read config from env file (skip interactive prompts)

  --org <ORG>                GitHub Organization (default: flagos-ai)
  --device-type <TYPE>       Device model (e.g. a100, 910c, s5000)
  --node-id <ID>             Machine identifier (e.g. node01, gpu-rack3)
  --labels <L1,L2,...>       Extra labels appended after runner defaults
  --runner-group <GROUP>     Runner group (default: Default)
  --work-dir <PATH>          Work directory (default: ./_work)
  --runner-version <VER>     Runner version (default: latest)
  --install-dir <PATH>       Install root directory (default: ~/actions-runner)

  --num-runners <N>          Number of runners (default: 1, auto-split devices)
  --isolation <MODE>         Isolation mode: soft (default) | hard
  --service-install          Pre-install systemd/launchd service unit

  --token <TOKEN>            Use a pre-obtained runner registration token
                             instead of a PAT.  Skips the GitHub API call.
                             Also read from GITHUB_RUNNER_TOKEN env var.
                             Tokens expire after 1 hour.

  --yes                      Skip confirmation prompts
  --help                     Show this help and exit

Runner Naming:
  flagcicd-<vendor>-<device-type>-<node-id>[-<runner-id>]

Authentication (two modes, mutually exclusive):

  Registration token (--token / GITHUB_RUNNER_TOKEN):
    Pass the short-lived token shown by GitHub when you click
    "Add new runner" in the UI, or one you generated via the API
    yourself.  No GitHub API call is made during install.

  PAT (Personal Access Token):
    No --pat flag is provided for security (avoids shell history exposure).
    The PAT is obtained from (in order):
      1. GITHUB_PAT environment variable
      2. Encrypted .pat.enc file in install directory
      3. GITHUB_PAT in --env-file
      4. Interactive prompt (read -s, not echoed)
    The script exchanges the PAT for a registration token automatically.

Configuration Cache:
  After confirming the configuration summary, settings (excluding PAT) are
  saved to both ~/.config/flagcicd/last-install.conf (for future installs)
  and <install-dir>/.install-config (for manage.sh and uninstall.sh).
  On subsequent runs, cached values fill in any options not set via CLI
  flags or --env-file. CLI flags and --env-file always take priority.

EOF
    exit 0
}

# ===========================================================================
# Main
# ===========================================================================

# --- Defaults (overridden by CLI args, env-file, or interactive prompts) ---
ORG=""
DEVICE_TYPE=""
NODE_ID=""
LABELS=""
RUNNER_GROUP=""
WORK_DIR=""
RUNNER_VERSION=""
INSTALL_DIR=""
NUM_RUNNERS=""
ISOLATION=""
SERVICE_INSTALL=""
ENV_FILE=""
YES=""
PAT=""
REGISTRATION_TOKEN="${GITHUB_RUNNER_TOKEN:-}"

# --- Step 0: Parse arguments ---
while [ $# -gt 0 ]; do
    case "$1" in
        --env-file)       ENV_FILE="$2";        shift 2 ;;
        --org)            ORG="$2";             shift 2 ;;
        --device-type)    DEVICE_TYPE="$2";     shift 2 ;;
        --node-id)        NODE_ID="$2";         shift 2 ;;
        --labels)         LABELS="$2";          shift 2 ;;
        --runner-group)   RUNNER_GROUP="$2";    shift 2 ;;
        --work-dir)       WORK_DIR="$2";        shift 2 ;;
        --runner-version) RUNNER_VERSION="$2";  shift 2 ;;
        --install-dir)    INSTALL_DIR="$2";     shift 2 ;;
        --num-runners)    NUM_RUNNERS="$2";     shift 2 ;;
        --isolation)      ISOLATION="$2";       shift 2 ;;
        --service-install) SERVICE_INSTALL="true"; SERVICE_INSTALL_CLI="true"; shift ;;
        --token)          REGISTRATION_TOKEN="$2"; shift 2 ;;
        --yes)            YES="true";           shift ;;
        --help)           _usage ;;
        *)                _fatal "Unknown option: $1. Use --help for usage." ;;
    esac
done

# --- Step 1: Source env-file if provided ---
if [ -n "$ENV_FILE" ]; then
    [ -f "$ENV_FILE" ] || _fatal "Env file not found: ${ENV_FILE}"
    # Warn if permissions are too open
    if [ "$(uname -s)" != "Darwin" ]; then
        local_perms=$(stat -c '%a' "$ENV_FILE" 2>/dev/null || true)
    else
        local_perms=$(stat -f '%Lp' "$ENV_FILE" 2>/dev/null || true)
    fi
    if [ -n "$local_perms" ] && [ "$local_perms" != "600" ]; then
        _warn "Env file ${ENV_FILE} has permissions ${local_perms} (recommend 600)"
    fi
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
    _log "Loaded env file: ${ENV_FILE}"
fi

# --- Load cached config from previous run (lowest priority) ---
_load_cached_config

echo "=== Step 1: Detect environment ==="

# --- Step 2: Detect OS/architecture ---
_detect_os_arch
_log "OS: ${RUNNER_OS}  Arch: ${RUNNER_ARCH}  Platform: ${RUNNER_PLATFORM}"

# --- Step 3: Check prerequisites ---
echo ""
echo "=== Step 2: Check prerequisites ==="
_check_prerequisites
_log "All prerequisites satisfied"

# --- Step 4: Setup proxy ---
_setup_proxy

# --- Step 5: Detect accelerator platform ---
echo ""
echo "=== Step 3: Detect accelerator platform ==="

# Preserve any cached values before detection overwrites them
_cached_platform="${ACCEL_PLATFORM:-}"
_cached_count="${ACCEL_COUNT:-}"

_detect_accelerator

_log "Supported platforms: nvidia, ascend, thead, mthreads, metax, hygon, enflame, iluvatar, kunlun, none"
if [ "$ACCEL_PLATFORM" != "none" ]; then
    _log "Detected: ${ACCEL_PLATFORM} (${ACCEL_COUNT} device(s), via ${ACCEL_CLI})"
fi

# Use cached platform as default if detection found nothing, otherwise use detected
if [ "$ACCEL_PLATFORM" != "none" ]; then
    _detected_platform="$ACCEL_PLATFORM"
    _detected_count="$ACCEL_COUNT"
elif [ -n "$_cached_platform" ]; then
    _detected_platform="$_cached_platform"
    _detected_count="$_cached_count"
else
    _detected_platform="none"
    _detected_count="0"
fi

# Clear so _prompt does not skip — values are passed as defaults
ACCEL_PLATFORM=""
ACCEL_COUNT=""

_prompt "Enter accelerator platform" "${_detected_platform}" ACCEL_PLATFORM

case "$ACCEL_PLATFORM" in
    nvidia|ascend|thead|mthreads|metax|hygon|enflame|iluvatar|kunlun)
        # Prefer detected count, fall back to cached count
        _default_count=""
        if [ "$_detected_count" -gt 0 ] 2>/dev/null; then
            _default_count="$_detected_count"
        elif [ "$_cached_count" -gt 0 ] 2>/dev/null; then
            _default_count="$_cached_count"
        fi
        _prompt "Enter number of devices" "$_default_count" ACCEL_COUNT
        if ! [ "$ACCEL_COUNT" -gt 0 ] 2>/dev/null; then
            _fatal "Device count must be a positive integer"
        fi
        ;;
    none)
        ACCEL_COUNT=0
        ;;
    *)
        _fatal "Unknown platform: ${ACCEL_PLATFORM}. Supported: nvidia, ascend, thead, mthreads, metax, hygon, enflame, iluvatar, kunlun, none"
        ;;
esac

# --- Step 6: Interactive prompts for missing config ---
echo ""
echo "=== Step 4: Configuration ==="

_prompt "Enter GitHub Organization"        "flagos-ai"                             ORG
_prompt "Enter device type (e.g. a100, 910c, s5000)" ""                           DEVICE_TYPE
_prompt "Enter node identifier (e.g. node01, gpu-rack3)" "$(hostname -s 2>/dev/null || hostname)" NODE_ID
_prompt "Enter additional labels (comma-separated)" ""                             LABELS
_prompt "Enter number of runners"          "1"                                     NUM_RUNNERS
_prompt "Enter isolation mode (soft/hard)" "soft"                                  ISOLATION
_prompt "Enter install directory"          "${HOME}/actions-runner"                INSTALL_DIR
_prompt "Enter runner group"               "Default"                               RUNNER_GROUP
_prompt "Enter work directory"             "./_work"                               WORK_DIR

# SERVICE_INSTALL: cached "false" would silence the prompt below, so only a
# CLI flag / env-file "true" may pre-set it; otherwise ask every time.
if [ -z "${SERVICE_INSTALL_CLI:-}" ] && [ "${SERVICE_INSTALL:-}" != "true" ]; then
    SERVICE_INSTALL=""
    _prompt "Install as system service? (y/n)" "n" SERVICE_INSTALL
fi

# Normalize
INSTALL_DIR="${INSTALL_DIR/#\~/$HOME}"
NUM_RUNNERS="${NUM_RUNNERS:-1}"
ISOLATION="${ISOLATION:-soft}"
ORG="${ORG:-flagos-ai}"
RUNNER_GROUP="${RUNNER_GROUP:-Default}"
WORK_DIR="${WORK_DIR:-./_work}"
SERVICE_INSTALL="${SERVICE_INSTALL:-false}"
# Normalize yes/y/true -> true, everything else -> false
case "${SERVICE_INSTALL,,}" in
    y|yes|true|1) SERVICE_INSTALL="true" ;;
    *)             SERVICE_INSTALL="false" ;;
esac

# Lowercase device-type and node-id for naming
DEVICE_TYPE="${DEVICE_TYPE,,}"
NODE_ID="${NODE_ID,,}"

[ -n "$DEVICE_TYPE" ] || _fatal "Device type is required (e.g. a100, 910c, s5000)"

# --- Step 7: Validate multi-runner config ---
if [ "$NUM_RUNNERS" -gt 1 ]; then
    if [ "$ACCEL_PLATFORM" = "none" ]; then
        _fatal "Cannot create ${NUM_RUNNERS} runners: no accelerator detected"
    fi
    if [ $((ACCEL_COUNT % NUM_RUNNERS)) -ne 0 ]; then
        _fatal "Cannot evenly split ${ACCEL_COUNT} devices across ${NUM_RUNNERS} runners"
    fi
fi

# Validate isolation mode
case "$ISOLATION" in
    soft|hard) ;;
    *) _fatal "Invalid isolation mode: ${ISOLATION}. Must be 'soft' or 'hard'." ;;
esac

if [ "$ISOLATION" = "hard" ]; then
    if [ "${SERVICE_INSTALL:-}" != "true" ]; then
        _fatal "Hard isolation requires --service-install (systemd manages device cgroups)"
    fi
    if [ "$RUNNER_OS" != "linux" ]; then
        _fatal "Hard isolation (cgroups) is only supported on Linux"
    fi
    if ! command -v systemctl &>/dev/null; then
        _fatal "Hard isolation requires systemd, which is not available on this system. Use --isolation soft"
    fi
fi

# --- Step 8: Authentication ---
echo ""
echo "=== Step 5: Authentication ==="
if [ -n "${REGISTRATION_TOKEN:-}" ]; then
    _log "Using pre-obtained registration token: $(_mask_pat "$REGISTRATION_TOKEN")"
else
    _choose_auth_mode
    if [ -n "${REGISTRATION_TOKEN:-}" ]; then
        _log "Registration token acquired: $(_mask_pat "$REGISTRATION_TOKEN")"
    else
        _log "PAT acquired: $(_mask_pat "$PAT")"
    fi
fi

# --- Step 9: Display summary and confirm ---
echo ""
echo "=== Configuration Summary ==="
echo "  Organization:   ${ORG}"
echo "  Platform:       ${ACCEL_PLATFORM} (${ACCEL_COUNT} device(s))"
echo "  Device type:    ${DEVICE_TYPE}"
echo "  Node ID:        ${NODE_ID}"
echo "  Num runners:    ${NUM_RUNNERS}"
echo "  Isolation:      ${ISOLATION}"
echo "  Labels:         ${LABELS:-<none>}"
echo "  Runner group:   ${RUNNER_GROUP}"
echo "  Install dir:    ${INSTALL_DIR}"
echo "  Work dir:       ${WORK_DIR}"
echo "  Service:        ${SERVICE_INSTALL:-false}"
if [ -n "${REGISTRATION_TOKEN:-}" ]; then
    echo "  Auth mode:      registration token $(_mask_pat "$REGISTRATION_TOKEN")"
else
    echo "  Auth mode:      PAT $(_mask_pat "$PAT")"
fi
if [ -n "${HTTP_PROXY:-}" ]; then
    echo "  HTTP Proxy:     ${HTTP_PROXY}"
fi

if [ "$NUM_RUNNERS" -gt 1 ]; then
    local_devices_per=$((ACCEL_COUNT / NUM_RUNNERS))
    echo "  Devices/runner: ${local_devices_per}"
    echo ""
    echo "  Runners to create:"
    for i in $(seq 0 $((NUM_RUNNERS - 1))); do
        local_devs=$(_get_runner_devices "$i" 2>/dev/null || echo "?")
        echo "    [${i}] flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}-${i}  devices=${local_devs}"
    done
else
    echo ""
    echo "  Runner name:    flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}"
fi
echo ""

_confirm "Proceed with installation?" || { _log "Aborted."; exit 0; }

# Save config for next run (excludes PAT for security)
_save_cached_config

# --- Step 10: Fetch registration token ---
echo ""
echo "=== Step 6: Fetch registration token ==="
if [ -n "${REGISTRATION_TOKEN:-}" ]; then
    _log "Skipping API call — using pre-obtained registration token"
else
    _fetch_registration_token
    _log "Registration token acquired (expires in 1 hour)"
fi

# --- Step 11: Resolve runner version ---
echo ""
echo "=== Step 7: Resolve runner version ==="
_resolve_runner_version
_log "Runner version: ${RUNNER_VERSION}"

# --- Step 12: Download runner package ---
echo ""
echo "=== Step 8: Download runner package ==="
_download_runner
_log "Runner package ready: ${RUNNER_TARBALL_PATH}"

# --- Step 13: Install runner(s) ---
echo ""
echo "=== Step 9: Install runners ==="
mkdir -p "$INSTALL_DIR"

# GitHub Actions runner refuses to run as root unless this variable is set.
[ "$(id -u)" = "0" ] && export RUNNER_ALLOW_RUNASROOT=1

for i in $(seq 0 $((NUM_RUNNERS - 1))); do
    _install_single_runner "$i"
    echo ""
done

# --- Step 14: Offer to encrypt PAT (PAT mode only) ---
if [ -z "${REGISTRATION_TOKEN:-}" ]; then
    _offer_encrypt_pat
fi

# --- Step 15: Print final summary ---
echo ""
echo "=== Installation Complete ==="
echo ""

if [ "$NUM_RUNNERS" -eq 1 ]; then
    echo "  Runner name:  flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}"
    echo "  Install dir:  ${INSTALL_DIR}"
else
    printf "  %-4s %-45s %-30s %s\n" "ID" "Name" "Directory" "Devices"
    printf "  %-4s %-45s %-30s %s\n" "──" "────" "─────────" "───────"
    for i in $(seq 0 $((NUM_RUNNERS - 1))); do
        local_name="flagcicd-${ACCEL_PLATFORM}-${DEVICE_TYPE}-${NODE_ID}-${i}"
        local_dir="${INSTALL_DIR}/runner-${i}"
        local_devs=$(_get_runner_devices "$i" 2>/dev/null || echo "?")
        printf "  %-4s %-45s %-30s %s\n" "$i" "$local_name" "$local_dir" "$local_devs"
    done
fi

echo ""
echo "  Labels:       ${LABELS:-<default>}"
echo "  Isolation:    ${ISOLATION}"
echo "  Service:      ${SERVICE_INSTALL:-false}"
echo ""
echo "Next steps:"
echo "  Start runner(s):  ${SCRIPT_DIR}/manage.sh start all --install-dir ${INSTALL_DIR}"
echo "  Check status:     ${SCRIPT_DIR}/manage.sh status --install-dir ${INSTALL_DIR}"
echo ""
