# GitHub Actions Self-Hosted Runner Toolkit

Automated installation, management, and removal of GitHub Actions self-hosted runners
for the `flagos-ai` organization. Supports multi-runner setups with per-runner
accelerator device isolation across 9 chip platforms.

## Features

- **Multi-platform**: Auto-detects NVIDIA, Huawei Ascend, T-Head (平头哥), Moore Threads (摩尔线程),
  MetaX (沐曦), Hygon (海光), Enflame (燧原), Tianshu (天数智芯), and Kunlun (昆仑芯) accelerators
- **Multi-runner**: Install N runners on one machine, each bound to a subset of devices
- **Device isolation**: Soft isolation (environment variables) or hard isolation (cgroups + systemd)
- **Flexible runtime**: nohup mode (works in containers without systemd) or systemd/launchd service mode
- **Dual authentication**: Use a pre-obtained runner registration token (skips the GitHub API call)
  or a PAT; interactive runs prompt you to choose between the two modes
- **Secure PAT handling**: No `--pat` CLI flag; supports encrypted storage, env vars, or interactive input
- **Configuration cache**: Settings are saved after confirmation and reused on subsequent runs
- **Proxy auto-detection**: Picks up `http_proxy`/`HTTPS_PROXY` from the environment and writes them into runner `.env` files

## Prerequisites

- `curl`, `tar`, `jq`, `openssl`
- `shasum` (macOS) or `sha256sum` (Linux)
- One of:
  - A runner registration token from GitHub's **Settings → Actions → Runners → New self-hosted runner** page (valid for 1 hour), or
  - A GitHub Fine-grained PAT with `organization_self_hosted_runners:write` permission

## Quick Start

### Interactive Install (single runner)

```bash
./install.sh
```

The script auto-detects the accelerator platform and presents it as a default.
Press Enter to accept, or type a different platform name to override:

```
=== Step 3: Detect accelerator platform ===
[install] Supported platforms: nvidia, ascend, thead, mthreads, metax, hygon, enflame, iluvatar, kunlun, none
[install] Detected: nvidia (16 device(s), via nvidia-smi)
Enter accelerator platform [nvidia]:       ← Enter to accept, or type e.g. "ascend"
Enter number of devices [16]:              ← Enter to accept detected count
```

On subsequent runs, previously entered configuration is loaded from cache
(`~/.config/flagcicd/last-install.conf`), so only authentication needs to be re-entered.
At the authentication step the script asks you to pick a mode:

```
=== Step 5: Authentication ===
Select authentication mode:
  1) Registration token  — paste the token from GitHub's 'Add new runner' UI
                           (no API call needed; token expires in 1 hour)
  2) PAT                 — a Personal Access Token; the script exchanges it
                           for a registration token automatically
[install] Enter choice [1/2] (default: 2):
```

### Batch Install (non-interactive)

```bash
cp env.template .env
chmod 600 .env
# Edit .env with your values

./install.sh --env-file .env --yes
```

### Multi-Runner Install

```bash
# Install 2 runners on an 8-GPU NVIDIA machine (4 GPUs each)
./install.sh --device-type a100 --node-id node01 --num-runners 2 --yes
```

## Scripts

| Script | Purpose |
|--------|---------|
| `install.sh` | Download, configure, and register runner(s) |
| `manage.sh` | Start, stop, check status, and view logs |
| `uninstall.sh` | Deregister and remove runner(s) |

## Usage

### install.sh

```
Usage: install.sh [OPTIONS]

  --env-file <PATH>          Read config from env file
  --org <ORG>                GitHub Organization (default: flagos-ai)
  --device-type <TYPE>       Device model (e.g. a100, 910c, s5000)
  --node-id <ID>             Machine identifier (e.g. node01, gpu-rack3)
  --labels <L1,L2,...>       Extra labels appended after runner defaults
  --runner-group <GROUP>     Runner group (default: Default)
  --work-dir <PATH>          Work directory (default: ./_work)
  --runner-version <VER>     Runner version (default: latest)
  --install-dir <PATH>       Install root directory (default: ~/actions-runner)
  --num-runners <N>          Number of runners (default: 1)
  --isolation <MODE>         soft (default) | hard
  --service-install          Pre-install systemd/launchd service unit
  --token <TOKEN>            Use a pre-obtained runner registration token
                             (skips GitHub API call; also read from
                             GITHUB_RUNNER_TOKEN env var)
  --yes                      Skip confirmation prompts
  --help                     Show help
```

### manage.sh

```
Usage: manage.sh <command> <target> [OPTIONS]

Commands:
  start <all|--runner-id N>  Start runner(s)
  stop  <all|--runner-id N>  Stop runner(s)
  status                     Show status of all runners
  logs  --runner-id <N>      Show logs for a specific runner

Options:
  --install-dir <PATH>       Install root directory (default: ~/actions-runner)
  --mode <MODE>              nohup (default) | service
  --follow, -f               Tail logs in real-time
  --lines <N>                Number of log lines (default: 50)
  --org <ORG>                GitHub org for status API query
  --env-file <PATH>          Read PAT from env file (for status)
  --help                     Show help
```

Examples:

```bash
# Start all runners
./manage.sh start all

# Start a specific runner
./manage.sh start --runner-id 0

# Stop all runners
./manage.sh stop all

# Check status (local info)
./manage.sh status

# Check status with GitHub API (online/offline/busy)
./manage.sh status --env-file .env

# View logs
./manage.sh logs --runner-id 0
./manage.sh logs --runner-id 0 -f    # real-time follow
```

### uninstall.sh

```
Usage: uninstall.sh [OPTIONS]

  --org <ORG>                GitHub Organization (default: flagos-ai)
  --install-dir <PATH>       Install root directory (default: ~/actions-runner)
  --env-file <PATH>          Read PAT from env file
  --yes                      Skip confirmation prompts
  --help                     Show help
```

## Runner Naming Convention

Format: `flagcicd-<vendor>-<device-type>-<node-id>[-<runner-id>]`

| Field | Source | Example |
|-------|--------|---------|
| `vendor` | Auto-detected as default, user can override | nvidia, ascend, mthreads |
| `device-type` | User input | a100, 910c, s5000 |
| `node-id` | User input (default: hostname) | node01, gpu-rack3 |
| `runner-id` | Auto (multi-runner only) | 0, 1, 2 |

Examples:
- `flagcicd-nvidia-a100-node01` (single runner)
- `flagcicd-nvidia-a100-node01-0`, `flagcicd-nvidia-a100-node01-1` (multi-runner)
- `flagcicd-ascend-910c-rack3-0`

## Labels

User-provided labels are appended after the runner's default labels (`self-hosted`, OS, architecture).
Labels align with the conventions in `flagos-user-tests/resource_map.yaml`.

Example: `--labels gpu-a100-40gb,training`

## Device Isolation

### Soft Isolation (default)

Uses environment variables to restrict device visibility. Each runner's `.env` file
contains the platform-specific variable:

| Platform | Environment Variable |
|----------|---------------------|
| NVIDIA | `CUDA_VISIBLE_DEVICES` |
| Ascend | `ASCEND_RT_VISIBLE_DEVICES` |
| T-Head | `CUDA_VISIBLE_DEVICES` |
| Moore Threads | `MUSA_VISIBLE_DEVICES` |
| MetaX | `MACA_VISIBLE_DEVICES` + `CUDA_VISIBLE_DEVICES` |
| Hygon | `ROCR_VISIBLE_DEVICES` |
| Enflame | `ENFLAME_VISIBLE_DEVICES` |
| Tianshu | `CUDA_VISIBLE_DEVICES` |
| Kunlun | `XPU_VISIBLE_DEVICES` + `CUDA_VISIBLE_DEVICES` |

Example (8 GPUs, 2 runners):
```
# runner-0/.env
CUDA_VISIBLE_DEVICES=0,1,2,3

# runner-1/.env
CUDA_VISIBLE_DEVICES=4,5,6,7
```

### Hard Isolation (`--isolation hard`)

Adds cgroups device control via systemd `DevicePolicy=closed` on top of soft isolation.
Requires `--service-install`, Linux, and systemd. Not supported for Kunlun (auto-degrades to soft).

## Proxy Configuration

The script auto-detects proxy settings from the current environment (both uppercase and lowercase
forms) and writes them into each runner's `.env` file using **lowercase** variable names, as
[recommended by GitHub](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/use-proxy-servers)
for Linux/macOS runners.

### How it works

1. **Install time**: `install.sh` reads `HTTP_PROXY`/`http_proxy`, `HTTPS_PROXY`/`https_proxy`,
   and `NO_PROXY`/`no_proxy` from the environment. If only one case is set, it auto-copies to
   the other so both curl and child processes work.
2. **Run time**: Each runner's `.env` file receives the lowercase form (`http_proxy`, `https_proxy`,
   `no_proxy`). The runner process reads these on startup.

### Setting up proxy

**Option 1 — Environment variables before running install.sh:**

```bash
export https_proxy=http://proxy.example.com:8080
export http_proxy=http://proxy.example.com:8080
export no_proxy=localhost,127.0.0.1,.internal.com
./install.sh
```

**Option 2 — Via env-file:**

```bash
# In .env file (chmod 600)
HTTPS_PROXY=http://proxy.example.com:8080
HTTP_PROXY=http://proxy.example.com:8080
NO_PROXY=localhost,127.0.0.1,.internal.com
```

```bash
./install.sh --env-file .env
```

**Option 3 — Manual edit after installation:**

Add proxy lines to each runner's `.env` file:

```bash
# runner-0/.env
http_proxy=http://proxy.example.com:8080
https_proxy=http://proxy.example.com:8080
no_proxy=localhost,127.0.0.1,.internal.com
```

Restart runners after editing `.env` files for changes to take effect.

## Authentication

The script supports two mutually exclusive authentication modes. If neither a token
nor a PAT is pre-supplied, interactive runs prompt you to choose.

### Mode 1 — Registration token

Pass the short-lived token shown by GitHub when you click **Settings → Actions → Runners → New self-hosted runner**,
or one you generated via the API yourself. No GitHub API call is made during install.

```bash
# Via CLI flag
./install.sh --token AXXXXXXXXXXXXXXXXXXXXXXXXXXXXX --device-type a100 --yes

# Via environment variable
GITHUB_RUNNER_TOKEN=AXXXXX ./install.sh --env-file .env --yes
```

Priority order for registration token:
1. `GITHUB_RUNNER_TOKEN` environment variable
2. `--token` CLI flag
3. Interactive prompt (mode 1 selected at the choice menu)

Tokens expire after 1 hour. The encrypt-and-save offer is skipped in this mode.

### Mode 2 — PAT (Personal Access Token)

The PAT is never passed as a CLI argument to avoid shell history exposure.
The script exchanges it for a registration token automatically via the GitHub API.

Acquisition priority:
1. `GITHUB_PAT` environment variable (for CI/automation)
2. Encrypted `.pat.enc` file (openssl AES-256-CBC, prompted for password)
3. `GITHUB_PAT` in `--env-file` (plaintext, file permission checked)
4. Interactive `read -s` prompt (most secure for manual use)

Required PAT permissions: `organization_self_hosted_runners:write` (fine-grained)
or `admin:org` (classic).

After interactive entry, `install.sh` offers to encrypt and save the PAT for reuse
by `uninstall.sh` and `manage.sh status`.

## Configuration Cache

After confirming the configuration summary (`Proceed with installation?`), all settings except
the PAT are saved to two locations:

1. **User-level cache** (`~/.config/flagcicd/last-install.conf`, permissions `600`) — used by
   subsequent `install.sh` runs to pre-fill defaults.
2. **Install-dir stub** (`<install-dir>/.install-config`, permissions `600`) — used by
   `manage.sh` and `uninstall.sh` to read the actual installed configuration (platform, device
   count, isolation mode, etc.) without re-detecting hardware.

On subsequent install runs, cached values fill in any options not set via CLI flags or
`--env-file`, so you don't have to re-enter them. Priority order:

1. CLI flags (highest)
2. `--env-file` values
3. Cached config from previous run
4. Interactive prompts (lowest)

## Directory Structure

### Single Runner

```
~/actions-runner/
├── run.sh, config.sh, svc.sh, ...  (runner files)
├── .runner                          (runner config)
├── .env                             (proxy + isolation vars)
├── .install-config                  (install-time settings stub)
├── .pat.enc                         (encrypted PAT, optional)
├── runner.pid                       (PID file when running via nohup)
└── runner.log                       (log file when running via nohup)
```

### Multi-Runner

```
~/actions-runner/
├── .install-config                  (install-time settings stub)
├── .pat.enc                         (shared encrypted PAT)
├── runner-0/
│   ├── run.sh, config.sh, ...
│   ├── .runner
│   ├── .env                         (proxy + devices 0,1,2,3)
│   ├── runner.pid
│   └── runner.log
├── runner-1/
│   ├── run.sh, config.sh, ...
│   ├── .runner
│   ├── .env                         (proxy + devices 4,5,6,7)
│   ├── runner.pid
│   └── runner.log
└── ...
```

## Troubleshooting

### Runner fails to register
- If using a registration token: it expires after 1 hour — request a fresh one and re-run
- Check PAT permissions: needs `organization_self_hosted_runners:write` (fine-grained) or `admin:org` (classic)
- Check organization name: `--org flagos-ai`
- Check network/proxy: ensure `api.github.com` and `github.com` are reachable

### Runner shows offline in GitHub
- Check if the process is running: `./manage.sh status`
- Check runner logs: `./manage.sh logs --runner-id 0`
- Restart: `./manage.sh stop all && ./manage.sh start all`

### Device isolation not working
- Verify `.env` file contents in the runner directory
- For soft isolation: ensure the application respects the environment variable
- For hard isolation: check systemd drop-in with `systemctl cat actions.runner.*`

### Container environment (no systemd)
- Use nohup mode (default): `./manage.sh start all`
- Do not use `--service-install` or `--isolation hard`
