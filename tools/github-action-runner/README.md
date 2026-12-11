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
- **Secure PAT handling**: No `--pat` CLI flag; supports encrypted storage, env vars, or interactive input

## Prerequisites

- `curl`, `tar`, `jq`, `openssl`
- `shasum` (macOS) or `sha256sum` (Linux)
- A GitHub Fine-grained PAT with `organization_self_hosted_runners:write` permission

## Quick Start

### Interactive Install (single runner)

```bash
./install.sh
```

The script prompts for all configuration interactively.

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
| `vendor` | Auto-detected, user confirms | nvidia, ascend, mthreads |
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

Proxy settings work in two stages:

1. **Install time**: Env vars are exported to the shell for curl API calls and downloads
2. **Run time**: Written to each runner's `.env` file (lowercase: `http_proxy`, `https_proxy`, `no_proxy`)

Configure via `env.template`:
```bash
HTTP_PROXY="http://proxy.example.com:8080"
HTTPS_PROXY="http://proxy.example.com:8080"
NO_PROXY="localhost,127.0.0.1"
```

## PAT Security

The PAT (Personal Access Token) is never passed as a CLI argument to avoid shell history exposure.

Acquisition priority:
1. `GITHUB_PAT` environment variable (for CI/automation)
2. Encrypted `.pat.enc` file (openssl AES-256-CBC, prompted for password)
3. `GITHUB_PAT` in `--env-file` (plaintext, file permission checked)
4. Interactive `read -s` prompt (most secure for manual use)

After interactive entry, `install.sh` offers to encrypt and save the PAT for reuse
by `uninstall.sh` and `manage.sh status`.

## Directory Structure

### Single Runner

```
~/actions-runner/
├── run.sh, config.sh, svc.sh, ...  (runner files)
├── .runner                          (runner config)
├── .env                             (proxy + isolation vars)
├── .pat.enc                         (encrypted PAT, optional)
├── runner.pid                       (PID file when running via nohup)
└── runner.log                       (log file when running via nohup)
```

### Multi-Runner

```
~/actions-runner/
├── .pat.enc                         (shared encrypted PAT)
├── runner-0/
│   ├── run.sh, config.sh, ...
│   ├── .runner
│   ├── .env                         (devices 0,1,2,3)
│   ├── runner.pid
│   └── runner.log
├── runner-1/
│   ├── run.sh, config.sh, ...
│   ├── .runner
│   ├── .env                         (devices 4,5,6,7)
│   ├── runner.pid
│   └── runner.log
└── ...
```

## Troubleshooting

### Runner fails to register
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
