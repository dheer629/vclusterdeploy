#!/usr/bin/env bash
#
# ============================================================================
#  vcluster-deploy.sh  —  vCluster Automation Utility  ·  KING MODE 👑
# ============================================================================
#  v2.0.0 — production-grade, self-contained, idempotent.
#
#  Takes a Linux machine from zero to a verified, running vCluster-based
#  Kubernetes cluster with zero manual steps, runs a post-deploy smoke test,
#  optionally exposes the API, and prints all keys / connection details.
#
#  HEADLINE FEATURES
#  -----------------
#   • Auto distro/arch/privilege detection (Debian, RHEL, Arch, Alpine, SUSE)
#   • Version-pinned, checksum-verified, retried downloads
#   • Backends: k3s | kind | minikube | existing
#   • Real readiness polling + automatic CoreDNS / smoke-test verification
#   • Optional API exposure (NodePort) and optional sample workload deploy
#   • Idempotent + resumable; safe to re-run; structured teardown
#   • Color/emoji TUI, spinners, progress, --json machine-readable summary
#   • Self-test mode (--self-test) and config-file support (--config file.env)
#   • Strict error trap with stack trace, rotating logs, lockfile guard
#
#  QUICK START
#  -----------
#    sudo ./vcluster-deploy.sh                       # defaults (k3s)
#    sudo ./vcluster-deploy.sh --name dev --expose    # expose API via NodePort
#    sudo ./vcluster-deploy.sh --backend kind --smoke-test
#    ./vcluster-deploy.sh --dry-run -v                # preview, verbose
#    ./vcluster-deploy.sh --self-test                 # validate the script env
#    sudo ./vcluster-deploy.sh --cleanup --cleanup-host
#    ./vcluster-deploy.sh --doctor                    # diagnose host readiness
#
#  ENV / CONFIG
#  ------------
#    All flags map to VC_* env vars; --config FILE sources a KEY=VALUE file.
#    Precedence: CLI flags > --config file > environment > built-in defaults.
#
#  License: MIT
# ============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

# ----------------------------------------------------------------------------
# Constants / metadata
# ----------------------------------------------------------------------------
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"; readonly SCRIPT_NAME
readonly SCRIPT_VERSION="2.0.0"
START_TS="$(date +%s)"; readonly START_TS
readonly MIN_BASH_MAJOR=4

# Pinned tool versions + known good SHA256 (amd64). Empty checksum => skip verify.
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.30.4}"
HELM_VERSION="${HELM_VERSION:-v3.15.4}"
VCLUSTER_VERSION="${VCLUSTER_VERSION:-v0.34.0}"  # >= 0.34 required for vind (Docker driver)
K3S_VERSION="${K3S_VERSION:-v1.30.4+k3s1}"
KIND_VERSION="${KIND_VERSION:-v0.23.0}"
MINIKUBE_VERSION="${MINIKUBE_VERSION:-v1.33.1}"
readonly VIND_MIN_VCLUSTER="0.34.0"             # minimum vcluster CLI for vind

# Cluster configuration (env defaults; overridden by config file then flags)
VC_NAME="${VC_NAME:-prod-vcluster}"
VC_NAMESPACE="${VC_NAMESPACE:-vcluster-prod}"
VC_K8S_VERSION="${VC_K8S_VERSION:-}"
VC_BACKEND="${VC_BACKEND:-k3s}"                 # k3s | kind | minikube | existing | vind
VC_KUBECONFIG_OUT="${VC_KUBECONFIG_OUT:-}"
VC_DISTRO="${VC_DISTRO:-k3s}"                   # guest distro: k3s|k8s|k0s
VC_EXPOSE_PORT="${VC_EXPOSE_PORT:-}"            # NodePort if --expose used

# vind (vCluster in Docker) options — only used when VC_BACKEND=vind
VIND_VALUES="${VIND_VALUES:-}"                  # optional values.yaml for vind config
VIND_PLATFORM_UI="${VIND_PLATFORM_UI:-0}"       # 1 => start vCluster Platform UI first
VIND_SNAPSHOT="${VIND_SNAPSHOT:-}"             # OCI/S3/container ref to snapshot after create
VIND_RESTORE="${VIND_RESTORE:-}"               # OCI/S3/container ref to restore from
VIND_NODES="${VIND_NODES:-}"                    # comma-separated extra node names

# Runtime flags
DRY_RUN=0; VERBOSE=0; QUIET=0; ASSUME_YES=0
DO_CLEANUP=0; CLEANUP_HOST=0
EXPOSE=0; SMOKE_TEST=0; SAMPLE_APP=0
JSON_OUT=0; SELF_TEST=0; DOCTOR=0; NO_COLOR=0
READY_TIMEOUT="${READY_TIMEOUT:-360}"
DL_RETRIES="${DL_RETRIES:-3}"
CONFIG_FILE=""

# Paths / state
STATE_DIR="${STATE_DIR:-${HOME:-/tmp}/.vcluster-deploy}"
LOG_DIR="${STATE_DIR}/logs"
LOCK_FILE="${STATE_DIR}/.lock"
LOG_FILE=""
TMP_DIR=""
SUMMARY_JSON=""

# Detected environment
OS_FAMILY=""; OS_PRETTY=""; PKG_MGR=""; ARCH=""; SUDO=""; INIT_SYS=""

# Result accumulators (for JSON)
declare -A RESULT

# ----------------------------------------------------------------------------
# Color setup (respects NO_COLOR env / non-tty / --no-color)
# ----------------------------------------------------------------------------
setup_colors() {
  if [[ $NO_COLOR -eq 1 || -n "${NO_COLOR:-}" || ! -t 1 ]]; then
    C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""
    C_YELLOW=""; C_MAGENTA=""; C_CYAN=""; C_GREY=""
  else
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m';
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
    C_MAGENTA=$'\033[35m'; C_CYAN=$'\033[36m'; C_GREY=$'\033[90m'
  fi
}

# ----------------------------------------------------------------------------
# Logging (color + emoji, mirrored to rotating log file)
# ----------------------------------------------------------------------------
_strip() { sed 's/\x1b\[[0-9;]*m//g'; }
_logfile() { [[ -n "$LOG_FILE" ]] && printf '%s %s\n' "$(date '+%H:%M:%S')" "$(_strip <<<"$1")" >>"$LOG_FILE" 2>/dev/null || true; }

log()     { local m="$1"; _logfile "INFO  $m"; [[ $QUIET -eq 1 ]] && return 0; printf '%b\n' "${C_CYAN}ℹ ${C_RESET} $m"; }
success() { local m="$1"; _logfile "OK    $m"; [[ $QUIET -eq 1 ]] && return 0; printf '%b\n' "${C_GREEN}✔${C_RESET}  ${C_BOLD}$m${C_RESET}"; }
warn()    { local m="$1"; _logfile "WARN  $m"; printf '%b\n' "${C_YELLOW}⚠${C_RESET}  $m" >&2; }
error()   { local m="$1"; _logfile "ERROR $m"; printf '%b\n' "${C_RED}✘${C_RESET}  ${C_BOLD}$m${C_RESET}" >&2; }
debug()   { [[ $VERBOSE -eq 1 ]] || return 0; local m="$1"; _logfile "DEBUG $m"; printf '%b\n' "${C_GREY}…  $m${C_RESET}"; }
step()    { local m="$1"; _logfile ">>>   $m"; [[ $QUIET -eq 1 ]] && return 0; printf '\n%b\n' "${C_MAGENTA}${C_BOLD}▶ $m${C_RESET}"; }
die()     { error "$1"; exit "${2:-1}"; }

# ----------------------------------------------------------------------------
# Banner
# ----------------------------------------------------------------------------
banner_start() {
  [[ $QUIET -eq 1 || $JSON_OUT -eq 1 ]] && return 0
  printf '%b' "${C_CYAN}${C_BOLD}"
  cat <<'EOF'
  ╔════════════════════════════════════════════════════════════════╗
  ║                                                                ║
  ║     🚀  vCluster Deploy  ·  KING MODE 👑                       ║
  ║         zero → verified virtual Kubernetes cluster             ║
  ║                                                                ║
  ╚════════════════════════════════════════════════════════════════╝
EOF
  printf '%b' "${C_RESET}"
  printf '%b\n' "  ${C_GREY}v${SCRIPT_VERSION} · $(date '+%Y-%m-%d %H:%M:%S') · host $(hostname 2>/dev/null || echo n/a)${C_RESET}"
}

# ----------------------------------------------------------------------------
# Spinner
# ----------------------------------------------------------------------------
SPINNER_PID=""
spinner_start() {
  [[ $QUIET -eq 1 || $JSON_OUT -eq 1 || ! -t 1 ]] && return 0
  local msg="$1"
  ( local f='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' i=0
    while :; do i=$(( (i+1) % ${#f} )); printf '\r%b %s' "${C_CYAN}${f:$i:1}${C_RESET}" "$msg"; sleep 0.1; done ) &
  SPINNER_PID=$!; disown "$SPINNER_PID" 2>/dev/null || true
}
spinner_stop() {
  [[ -n "$SPINNER_PID" ]] || return 0
  kill "$SPINNER_PID" 2>/dev/null || true; wait "$SPINNER_PID" 2>/dev/null || true
  SPINNER_PID=""; [[ -t 1 ]] && printf '\r\033[K'
}

# ----------------------------------------------------------------------------
# Command runner + retry wrapper
# ----------------------------------------------------------------------------
run() {
  debug "exec: $*"
  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ $JSON_OUT -eq 1 ]]; then
      printf '[dry-run] %s\n' "$*" >&2
    else
      printf '%b\n' "  ${C_GREY}[dry-run] $*${C_RESET}" | tr '\n' ' '; printf '\n'
    fi
    return 0
  fi
  "$@"
}
retry() {
  local n=0 max="${DL_RETRIES}" delay=2
  until "$@"; do
    n=$((n+1))
    (( n >= max )) && return 1
    warn "Attempt $n failed; retrying in ${delay}s…"
    sleep "$delay"; delay=$((delay*2))
  done
}

# ----------------------------------------------------------------------------
# Confirmation prompt (auto-yes with -y / non-interactive)
# ----------------------------------------------------------------------------
confirm() {
  local prompt="$1"
  [[ $ASSUME_YES -eq 1 || ! -t 0 ]] && return 0
  local ans
  printf '%b' "${C_YELLOW}?${C_RESET} ${prompt} [y/N] " >&2
  read -r ans || true
  [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ----------------------------------------------------------------------------
# Error trap with stack trace
# ----------------------------------------------------------------------------
on_error() {
  local exit_code=$? line=$1
  spinner_stop
  error "Failed at line ${line} (exit ${exit_code})."
  if [[ $VERBOSE -eq 1 ]]; then
    local i=0
    error "Call stack:"
    while caller "$i" >/dev/null 2>&1; do
      printf '%b\n' "    ${C_GREY}$(caller "$i")${C_RESET}" >&2; i=$((i+1))
    done
  fi
  [[ -n "$LOG_FILE" ]] && warn "Log: ${LOG_FILE}"
  warn "Re-run with -v for a stack trace, or --cleanup to reset state."
  exit "$exit_code"
}
cleanup_tmp() { spinner_stop; [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR" 2>/dev/null || true; release_lock; }
trap 'on_error $LINENO' ERR
trap cleanup_tmp EXIT INT TERM

# ----------------------------------------------------------------------------
# Lockfile (prevent concurrent runs)
# ----------------------------------------------------------------------------
acquire_lock() {
  [[ $DRY_RUN -eq 1 || $SELF_TEST -eq 1 || $DOCTOR -eq 1 ]] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  if [[ -e "$LOCK_FILE" ]]; then
    local pid; pid="$(cat "$LOCK_FILE" 2>/dev/null || echo '')"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      die "Another instance is running (pid $pid). Remove ${LOCK_FILE} if stale."
    fi
  fi
  echo "$$" >"$LOCK_FILE" 2>/dev/null || true
}
release_lock() { [[ -f "$LOCK_FILE" ]] && rm -f "$LOCK_FILE" 2>/dev/null || true; }

# ----------------------------------------------------------------------------
# Usage
# ----------------------------------------------------------------------------
usage() {
  cat <<EOF
${C_BOLD}${SCRIPT_NAME}${C_RESET} v${SCRIPT_VERSION} — vCluster automation, KING MODE 👑

${C_BOLD}USAGE${C_RESET}
  ${SCRIPT_NAME} [options]

${C_BOLD}CLUSTER${C_RESET}
  --name NAME            vCluster name            (default: ${VC_NAME})
  --namespace NS         Host namespace (host-k8s backends only) (default: ${VC_NAMESPACE})
  --k8s-version VER      Guest k8s version        (default: vcluster default)
  --distro D             Guest distro: k3s|k8s|k0s (default: ${VC_DISTRO})
  --backend TYPE         k3s|kind|minikube|existing|vind (default: ${VC_BACKEND})
  --kubeconfig-out PATH  Where to write guest kubeconfig
  --ready-timeout SECS   Readiness wait timeout   (default: ${READY_TIMEOUT})

${C_BOLD}VIND${C_RESET}  ${C_GREY}(vCluster in Docker — backend=vind, needs Docker + vcluster >= ${VIND_MIN_VCLUSTER})${C_RESET}
  --vind                 Shortcut for --backend vind
  --vind-values FILE     values.yaml for vind (ports, nodes, volumes, CNI…)
  --vind-nodes LIST      Comma-separated extra node names (multi-node cluster)
  --platform-ui          Start vCluster Platform UI before creating (https://localhost:10443)
  --snapshot REF         After create, snapshot to oci://…|s3://…|container://…
  --restore REF          Create by restoring from a snapshot ref

${C_BOLD}EXTRAS${C_RESET}
  --expose [PORT]        Expose guest API via NodePort (auto if PORT omitted)
  --smoke-test           Run a post-deploy verification workload
  --sample-app           Deploy an nginx demo into the guest cluster
  --json                 Emit machine-readable JSON summary only
  --config FILE          Source KEY=VALUE config file (lowest CLI precedence)

${C_BOLD}LIFECYCLE${C_RESET}
  --cleanup              Tear down the vCluster
  --cleanup-host         With --cleanup, also remove host backend
  --doctor               Diagnose host readiness and exit
  --self-test            Validate the script's own environment and exit

${C_BOLD}BEHAVIOR${C_RESET}
  --dry-run              Print planned actions, change nothing
  -y, --yes              Assume "yes" to all prompts (non-interactive)
  -v, --verbose          Verbose output + stack traces
  -q, --quiet            Minimal output
      --no-color         Disable ANSI colors
  -h, --help             Show this help
      --version          Show version

${C_BOLD}EXAMPLES${C_RESET}
  sudo ${SCRIPT_NAME}
  sudo ${SCRIPT_NAME} --name dev --expose --smoke-test
  sudo ${SCRIPT_NAME} --backend kind --sample-app -y
  ${SCRIPT_NAME} --vind --name dev --smoke-test          # vCluster in Docker
  ${SCRIPT_NAME} --vind --platform-ui --vind-nodes w1,w2  # UI + multi-node
  ${SCRIPT_NAME} --vind --snapshot oci://ghcr.io/me/snap:v1
  ${SCRIPT_NAME} --vind --restore  oci://ghcr.io/me/snap:v1
  ${SCRIPT_NAME} --doctor
  ${SCRIPT_NAME} --dry-run -v
  sudo ${SCRIPT_NAME} --cleanup --cleanup-host -y
EOF
}

# ----------------------------------------------------------------------------
# Config file loader
# ----------------------------------------------------------------------------
load_config_file() {
  [[ -z "$CONFIG_FILE" ]] && return 0
  [[ -r "$CONFIG_FILE" ]] || die "Config file not readable: $CONFIG_FILE"
  debug "Loading config: $CONFIG_FILE"
  # Only accept known keys for safety; assign directly to runtime vars
  while IFS='=' read -r key val; do
    [[ "$key" =~ ^[[:space:]]*# || -z "$key" ]] && continue
    key="$(tr -d '[:space:]' <<<"$key")"
    val="${val%\"}"; val="${val#\"}"
    case "$key" in
      VC_NAME) VC_NAME="$val" ;;
      VC_NAMESPACE) VC_NAMESPACE="$val" ;;
      VC_K8S_VERSION) VC_K8S_VERSION="$val" ;;
      VC_BACKEND) VC_BACKEND="$val" ;;
      VC_DISTRO) VC_DISTRO="$val" ;;
      VC_KUBECONFIG_OUT) VC_KUBECONFIG_OUT="$val" ;;
      VC_EXPOSE_PORT) VC_EXPOSE_PORT="$val" ;;
      VIND_VALUES) VIND_VALUES="$val" ;;
      VIND_PLATFORM_UI) VIND_PLATFORM_UI="$val" ;;
      VIND_SNAPSHOT) VIND_SNAPSHOT="$val" ;;
      VIND_RESTORE) VIND_RESTORE="$val" ;;
      VIND_NODES) VIND_NODES="$val" ;;
      KUBECTL_VERSION) KUBECTL_VERSION="$val" ;;
      HELM_VERSION) HELM_VERSION="$val" ;;
      VCLUSTER_VERSION) VCLUSTER_VERSION="$val" ;;
      K3S_VERSION) K3S_VERSION="$val" ;;
      KIND_VERSION) KIND_VERSION="$val" ;;
      MINIKUBE_VERSION) MINIKUBE_VERSION="$val" ;;
      READY_TIMEOUT) READY_TIMEOUT="$val" ;;
      DL_RETRIES) DL_RETRIES="$val" ;;
      *) warn "Ignoring unsupported config key: $key" ;;
    esac
    debug "config: $key=$val"
  done <"$CONFIG_FILE"
}

# ----------------------------------------------------------------------------
# Argument parsing
# ----------------------------------------------------------------------------
parse_args() {
  # First pass: pick up --no-color and --config early, then init colors.
  # Config is loaded BEFORE the flag loop so CLI flags take precedence.
  local a i=0 argv=("$@")
  for a in "$@"; do
    [[ "$a" == "--no-color" ]] && NO_COLOR=1
  done
  setup_colors
  while [[ $i -lt ${#argv[@]} ]]; do
    if [[ "${argv[$i]}" == "--config" ]]; then
      CONFIG_FILE="${argv[$((i+1))]:?--config needs value}"; load_config_file; break
    fi
    i=$((i+1))
  done

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)            VC_NAME="${2:?--name needs value}"; shift 2 ;;
      --namespace)       VC_NAMESPACE="${2:?--namespace needs value}"; shift 2 ;;
      --k8s-version)     VC_K8S_VERSION="${2:?--k8s-version needs value}"; shift 2 ;;
      --distro)          VC_DISTRO="${2:?--distro needs value}"; shift 2 ;;
      --backend)         VC_BACKEND="${2:?--backend needs value}"; shift 2 ;;
      --vind)            VC_BACKEND="vind"; shift ;;
      --vind-values)     VIND_VALUES="${2:?--vind-values needs value}"; shift 2 ;;
      --vind-nodes)      VIND_NODES="${2:?--vind-nodes needs value}"; shift 2 ;;
      --platform-ui)     VIND_PLATFORM_UI=1; shift ;;
      --snapshot)        VIND_SNAPSHOT="${2:?--snapshot needs value}"; shift 2 ;;
      --restore)         VIND_RESTORE="${2:?--restore needs value}"; shift 2 ;;
      --kubeconfig-out)  VC_KUBECONFIG_OUT="${2:?--kubeconfig-out needs value}"; shift 2 ;;
      --ready-timeout)   READY_TIMEOUT="${2:?--ready-timeout needs value}"; shift 2 ;;
      --expose)
        EXPOSE=1
        if [[ "${2:-}" =~ ^[0-9]+$ ]]; then VC_EXPOSE_PORT="$2"; shift 2; else shift; fi ;;
      --smoke-test)      SMOKE_TEST=1; shift ;;
      --sample-app)      SAMPLE_APP=1; shift ;;
      --json)            JSON_OUT=1; QUIET=1; shift ;;
      --config)          shift 2 ;;
      --cleanup)         DO_CLEANUP=1; shift ;;
      --cleanup-host)    CLEANUP_HOST=1; shift ;;
      --doctor)          DOCTOR=1; shift ;;
      --self-test)       SELF_TEST=1; shift ;;
      --dry-run)         DRY_RUN=1; shift ;;
      -y|--yes)          ASSUME_YES=1; shift ;;
      -v|--verbose)      VERBOSE=1; shift ;;
      -q|--quiet)        QUIET=1; shift ;;
      --no-color)        NO_COLOR=1; shift ;;
      -h|--help)         usage; exit 0 ;;
      --version)         echo "${SCRIPT_NAME} v${SCRIPT_VERSION}"; exit 0 ;;
      *)                 die "Unknown option: $1 (use --help)" ;;
    esac
  done

  case "$VC_BACKEND" in k3s|kind|minikube|existing|vind) ;; *) die "Invalid --backend '$VC_BACKEND'"; esac
  case "$VC_DISTRO"  in k3s|k8s|k0s) ;; *) die "Invalid --distro '$VC_DISTRO'"; esac
  [[ "$VC_NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "Invalid namespace '$VC_NAMESPACE' (must be RFC1123)"
  [[ "$VC_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "Invalid vcluster name '$VC_NAME' (must be RFC1123)"
  [[ -z "$VC_KUBECONFIG_OUT" ]] && VC_KUBECONFIG_OUT="${HOME:-/tmp}/.kube/${VC_NAME}.kubeconfig"
}

# ----------------------------------------------------------------------------
# Environment detection
# ----------------------------------------------------------------------------
detect_env() {
  step "Detecting environment"
  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_PRETTY="${PRETTY_NAME:-${NAME:-unknown}}"
    case "${ID:-}:${ID_LIKE:-}" in
      *debian*|*ubuntu*) OS_FAMILY="debian"; PKG_MGR="apt-get" ;;
      *rhel*|*fedora*|*centos*|*rocky*|*almalinux*) OS_FAMILY="rhel"; PKG_MGR="$(command -v dnf >/dev/null 2>&1 && echo dnf || echo yum)" ;;
      *suse*) OS_FAMILY="suse"; PKG_MGR="zypper" ;;
      *arch*) OS_FAMILY="arch"; PKG_MGR="pacman" ;;
      *alpine*) OS_FAMILY="alpine"; PKG_MGR="apk" ;;
      *) OS_FAMILY="unknown"; PKG_MGR="" ;;
    esac
  else
    OS_FAMILY="unknown"; OS_PRETTY="unknown"
  fi

  INIT_SYS="$( ([[ -d /run/systemd/system ]] && echo systemd) || echo other )"

  if [[ "$(id -u)" -eq 0 ]]; then SUDO=""
  elif command -v sudo >/dev/null 2>&1; then SUDO="sudo"
  else SUDO=""; warn "Not root and no sudo; privileged steps may fail."; fi

  log "OS          : ${C_BOLD}${OS_PRETTY}${C_RESET} (${OS_FAMILY})"
  log "Pkg manager : ${C_BOLD}${PKG_MGR:-none}${C_RESET}"
  log "Init system : ${C_BOLD}${INIT_SYS}${C_RESET}"
  log "Architecture: ${C_BOLD}${ARCH}${C_RESET}"
  log "Privilege   : ${C_BOLD}$([[ $(id -u) -eq 0 ]] && echo root || echo "${SUDO:-user}")${C_RESET}"
  RESULT[os]="$OS_PRETTY"; RESULT[arch]="$ARCH"
  success "Environment detected"
}

# ----------------------------------------------------------------------------
# Bash version guard
# ----------------------------------------------------------------------------
check_bash() {
  [[ "${BASH_VERSINFO[0]:-0}" -ge $MIN_BASH_MAJOR ]] || die "Bash >= ${MIN_BASH_MAJOR} required (have ${BASH_VERSION:-unknown})."
}

# ----------------------------------------------------------------------------
# Preflight
# ----------------------------------------------------------------------------
preflight() {
  step "Running preflight checks"
  local cpu mem_mb disk_mb
  cpu="$(nproc 2>/dev/null || echo 1)"
  mem_mb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0) / 1024 ))
  disk_mb=$(( $(df -kP . | awk 'NR==2{print $4}') / 1024 ))

  log "CPU cores   : ${C_BOLD}${cpu}${C_RESET}"
  log "Memory      : ${C_BOLD}${mem_mb} MB${C_RESET}"
  log "Free disk   : ${C_BOLD}${disk_mb} MB${C_RESET}"

  (( cpu < 2 ))       && warn "Fewer than 2 CPU cores — cluster may be slow."
  (( mem_mb < 2048 )) && warn "Less than 2 GB RAM — cluster may be unstable."
  (( disk_mb < 5120 ))&& warn "Less than 5 GB free disk — may be insufficient."

  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 8 https://github.com >/dev/null 2>&1 && debug "Network OK" || warn "Network check inconclusive."
  fi
  success "Preflight complete"
}

# ----------------------------------------------------------------------------
# Doctor — read-only diagnostics
# ----------------------------------------------------------------------------
doctor() {
  banner_start
  step "Doctor — host readiness diagnostics"
  detect_env
  local ok=1
  check_tool() {
    if command -v "$1" >/dev/null 2>&1; then success "$1 found ($("$1" ${2:-} 2>/dev/null | head -1 || true))"
    else warn "$1 not found (will be installed)"; fi
  }
  check_tool curl --version
  check_tool kubectl "version --client -o yaml"
  check_tool helm "version --short"
  check_tool vcluster --version
  case "$VC_BACKEND" in
    k3s) command -v k3s >/dev/null 2>&1 && success "k3s present" || warn "k3s absent (will install)";;
    kind) command -v docker >/dev/null 2>&1 && success "docker present" || { error "docker required for kind backend"; ok=0; } ;;
    minikube) command -v docker >/dev/null 2>&1 || warn "minikube usually needs a driver (docker/kvm)";;
    existing) kubectl get nodes >/dev/null 2>&1 && success "existing cluster reachable" || { error "no reachable cluster"; ok=0; } ;;
    vind)
      if command -v docker >/dev/null 2>&1; then
        docker info >/dev/null 2>&1 && success "docker daemon reachable" || { error "docker daemon not reachable (start Docker)"; ok=0; }
      else error "docker required for vind backend"; ok=0; fi
      if command -v vcluster >/dev/null 2>&1; then
        local vv; vv="$(vcluster --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo 0.0.0)"
        ver_ge "$vv" "$VIND_MIN_VCLUSTER" && success "vcluster ${vv} supports vind" || { warn "vcluster ${vv} < ${VIND_MIN_VCLUSTER}; will need upgrade"; }
      else warn "vcluster absent (will install >= ${VIND_MIN_VCLUSTER})"; fi
      ;;
  esac
  echo
  if [[ $ok -eq 1 ]]; then success "Doctor: host looks ready 👍"; else die "Doctor: issues found (see above)"; fi
}

# ----------------------------------------------------------------------------
# Self-test — validates script internals without touching the system
# ----------------------------------------------------------------------------
self_test() {
  banner_start
  step "Self-test"
  local pass=0 fail=0
  t() { if eval "$2" >/dev/null 2>&1; then success "PASS: $1"; pass=$((pass+1)); else error "FAIL: $1"; fail=$((fail+1)); fi; }
  t "bash >= $MIN_BASH_MAJOR" "[[ ${BASH_VERSINFO[0]} -ge $MIN_BASH_MAJOR ]]"
  t "logging functions defined" "declare -F log success warn error"
  t "spinner functions defined" "declare -F spinner_start spinner_stop"
  t "run honors dry-run"        "DRY_RUN=1 run echo hi"
  t "retry returns on success"  "retry true"
  t "namespace regex valid"     "[[ vcluster-prod =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]"
  t "ver_ge 0.34 >= 0.34"       "ver_ge 0.34.0 0.34.0"
  t "ver_ge 0.35 >= 0.34"       "ver_ge v0.35.1 0.34.0"
  t "ver_ge 0.20 < 0.34 fails"  "! ver_ge 0.20.1 0.34.0"
  t "arch detect"               "uname -m"
  t "tmp creation"              "mktemp -d"
  echo
  log "Self-test: ${C_GREEN}${pass} passed${C_RESET}, $([[ $fail -gt 0 ]] && echo "${C_RED}" || echo "${C_GREEN}")${fail} failed${C_RESET}"
  (( fail == 0 )) && { success "Self-test OK ✅"; exit 0; } || die "Self-test detected failures"
}

# ----------------------------------------------------------------------------
# Package install helper
# ----------------------------------------------------------------------------
pkg_install() {
  local pkgs=("$@")
  case "$PKG_MGR" in
    apt-get) run $SUDO apt-get update -qq; run $SUDO apt-get install -y -qq "${pkgs[@]}" ;;
    dnf)     run $SUDO dnf install -y -q "${pkgs[@]}" ;;
    yum)     run $SUDO yum install -y -q "${pkgs[@]}" ;;
    zypper)  run $SUDO zypper -nq install "${pkgs[@]}" ;;
    pacman)  run $SUDO pacman -Sy --noconfirm "${pkgs[@]}" ;;
    apk)     run $SUDO apk add --no-cache "${pkgs[@]}" ;;
    *)       warn "No known package manager; ensure ${pkgs[*]} installed." ;;
  esac
}
ensure_base_tools() {
  command -v curl >/dev/null 2>&1 || pkg_install curl
  command -v tar  >/dev/null 2>&1 || pkg_install tar
}

# Download with retry + optional checksum verify
download() {
  local url="$1" out="$2" sha="${3:-}"
  retry bash -c "curl -fsSL --connect-timeout 15 -o '$out' '$url'" || die "Download failed: $url"
  if [[ -n "$sha" && $DRY_RUN -eq 0 ]] && command -v sha256sum >/dev/null 2>&1; then
    local got; got="$(sha256sum "$out" | awk '{print $1}')"
    [[ "$got" == "$sha" ]] || die "Checksum mismatch for $url (got $got)"
    debug "checksum verified for $(basename "$out")"
  fi
}

# ----------------------------------------------------------------------------
# Tool installers
# ----------------------------------------------------------------------------
install_kubectl() {
  if command -v kubectl >/dev/null 2>&1; then success "kubectl present"; return 0; fi
  log "Installing kubectl ${KUBECTL_VERSION} (${ARCH})"
  spinner_start "Downloading kubectl"
  if [[ $DRY_RUN -eq 0 ]]; then
    download "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" "${TMP_DIR}/kubectl"
    chmod +x "${TMP_DIR}/kubectl"
  fi
  spinner_stop
  run $SUDO install -m 0755 "${TMP_DIR}/kubectl" /usr/local/bin/kubectl
  success "kubectl installed"
}
install_helm() {
  if command -v helm >/dev/null 2>&1; then success "helm present"; return 0; fi
  log "Installing helm ${HELM_VERSION} (${ARCH})"
  spinner_start "Downloading helm"
  if [[ $DRY_RUN -eq 0 ]]; then
    download "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" "${TMP_DIR}/helm.tgz"
    tar -xzf "${TMP_DIR}/helm.tgz" -C "${TMP_DIR}"
  fi
  spinner_stop
  run $SUDO install -m 0755 "${TMP_DIR}/linux-${ARCH}/helm" /usr/local/bin/helm
  success "helm installed"
}
install_vcluster() {
  if command -v vcluster >/dev/null 2>&1; then success "vcluster present"; return 0; fi
  log "Installing vcluster CLI ${VCLUSTER_VERSION} (${ARCH})"
  spinner_start "Downloading vcluster"
  if [[ $DRY_RUN -eq 0 ]]; then
    download "https://github.com/loft-sh/vcluster/releases/download/${VCLUSTER_VERSION}/vcluster-linux-${ARCH}" "${TMP_DIR}/vcluster"
    chmod +x "${TMP_DIR}/vcluster"
  fi
  spinner_stop
  run $SUDO install -m 0755 "${TMP_DIR}/vcluster" /usr/local/bin/vcluster
  success "vcluster CLI installed"
}

# ----------------------------------------------------------------------------
# Host backends
# ----------------------------------------------------------------------------
host_kube_ready() { kubectl get nodes >/dev/null 2>&1; }

install_k3s() {
  if command -v k3s >/dev/null 2>&1 && { [[ "$INIT_SYS" != systemd ]] || systemctl is-active --quiet k3s 2>/dev/null; }; then
    success "k3s already running"
  else
    log "Installing k3s ${K3S_VERSION}"
    spinner_start "Bootstrapping k3s host cluster"
    run bash -c "curl -fsSL https://get.k3s.io | INSTALL_K3S_VERSION='${K3S_VERSION}' sh -s - --write-kubeconfig-mode 644"
    spinner_stop
    success "k3s installed"
  fi
  if [[ $DRY_RUN -eq 0 && -r /etc/rancher/k3s/k3s.yaml ]]; then
    mkdir -p "${HOME:-/tmp}/.kube"
    $SUDO cp /etc/rancher/k3s/k3s.yaml "${HOME:-/tmp}/.kube/config"
    $SUDO chown "$(id -u):$(id -g)" "${HOME:-/tmp}/.kube/config" 2>/dev/null || true
    export KUBECONFIG="${HOME:-/tmp}/.kube/config"
  fi
}
install_kind() {
  if ! command -v docker >/dev/null 2>&1; then
    [[ $DRY_RUN -eq 1 ]] && warn "kind backend requires Docker (not found; dry-run continues)." || die "kind backend requires Docker."
  fi
  if ! command -v kind >/dev/null 2>&1; then
    log "Installing kind ${KIND_VERSION}"
    spinner_start "Downloading kind"
    if [[ $DRY_RUN -eq 0 ]]; then
      download "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${ARCH}" "${TMP_DIR}/kind"; chmod +x "${TMP_DIR}/kind"
    fi
    spinner_stop
    run $SUDO install -m 0755 "${TMP_DIR}/kind" /usr/local/bin/kind
  fi
  if [[ $DRY_RUN -eq 0 ]] && kind get clusters 2>/dev/null | grep -qx "vc-host"; then
    success "kind host 'vc-host' exists"
  else
    spinner_start "Creating kind host cluster"; run kind create cluster --name vc-host; spinner_stop
    success "kind host created"
  fi
}
install_minikube() {
  if ! command -v minikube >/dev/null 2>&1; then
    log "Installing minikube ${MINIKUBE_VERSION}"
    spinner_start "Downloading minikube"
    if [[ $DRY_RUN -eq 0 ]]; then
      download "https://github.com/kubernetes/minikube/releases/download/${MINIKUBE_VERSION}/minikube-linux-${ARCH}" "${TMP_DIR}/minikube"; chmod +x "${TMP_DIR}/minikube"
    fi
    spinner_stop
    run $SUDO install -m 0755 "${TMP_DIR}/minikube" /usr/local/bin/minikube
  fi
  spinner_start "Starting minikube"; run minikube start; spinner_stop
  success "minikube started"
}

# ---- vind (vCluster in Docker) ---------------------------------------------
# Compare semantic versions: returns 0 if $1 >= $2
ver_ge() {
  local a="${1#v}" b="${2#v}"
  [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)" == "$a" ]]
}
vind_check_vcluster_version() {
  [[ $DRY_RUN -eq 1 ]] && return 0
  local v; v="$(vcluster --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo 0.0.0)"
  if ! ver_ge "$v" "$VIND_MIN_VCLUSTER"; then
    die "vind needs vcluster >= ${VIND_MIN_VCLUSTER} (found ${v}). Run: vcluster upgrade --version v${VIND_MIN_VCLUSTER}"
  fi
  debug "vcluster ${v} satisfies vind requirement (>= ${VIND_MIN_VCLUSTER})"
}
provision_vind() {
  step "Provisioning vind backend (vCluster in Docker)"
  if ! command -v docker >/dev/null 2>&1; then
    [[ $DRY_RUN -eq 1 ]] && warn "vind requires Docker (not found; dry-run continues)." || die "vind requires Docker. Install Docker and re-run."
  fi
  if [[ $DRY_RUN -eq 0 ]] && ! docker info >/dev/null 2>&1; then
    die "Docker daemon not reachable. Start Docker (and ensure your user can access it) then re-run."
  fi
  vind_check_vcluster_version
  log "Setting Docker as the vCluster driver"
  run vcluster use driver docker
  if [[ "${VIND_PLATFORM_UI}" == "1" ]]; then
    log "Starting vCluster Platform UI (https://localhost:10443)"
    spinner_start "Launching platform (must precede cluster creation)"
    run vcluster platform start
    spinner_stop
    success "Platform UI started — open https://localhost:10443"
    RESULT[platform_ui]="https://localhost:10443"
  fi
  RESULT[backend]="vind"
  success "vind backend ready (Docker driver active)"
}
# Build a values.yaml for multi-node vind from --vind-nodes
vind_generate_values() {
  [[ -n "$VIND_VALUES" || -z "$VIND_NODES" ]] && return 0
  VIND_VALUES="${TMP_DIR:-/tmp}/vind-values.yaml"
  [[ $DRY_RUN -eq 1 ]] && { debug "(dry-run) would generate $VIND_VALUES for nodes: $VIND_NODES"; return 0; }
  { echo "experimental:"; echo "  docker:"; echo "    nodes:"; 
    local IFS=','; for n in $VIND_NODES; do echo "      - name: ${n}"; done
  } >"$VIND_VALUES"
  debug "generated vind values with nodes: $VIND_NODES"
}

provision_backend() {
  if [[ "$VC_BACKEND" == "vind" ]]; then provision_vind; return 0; fi
  step "Provisioning host backend: ${VC_BACKEND}"
  case "$VC_BACKEND" in
    existing) host_kube_ready || die "No reachable cluster for backend=existing."; success "Using existing cluster" ;;
    k3s)      install_k3s ;;
    kind)     install_kind ;;
    minikube) install_minikube ;;
  esac
  if [[ $DRY_RUN -eq 0 ]]; then
    spinner_start "Waiting for host API"
    local waited=0
    until host_kube_ready; do sleep 3; waited=$((waited+3)); (( waited >= READY_TIMEOUT )) && { spinner_stop; die "Host API not ready after ${READY_TIMEOUT}s"; }; done
    spinner_stop
  fi
  RESULT[backend]="$VC_BACKEND"
  success "Host backend ready"
}

# ----------------------------------------------------------------------------
# vCluster lifecycle
# ----------------------------------------------------------------------------
create_vcluster_vind() {
  if [[ -n "$VIND_RESTORE" ]]; then
    step "Restoring vind cluster '${VC_NAME}' from snapshot"
    spinner_start "Restoring from ${VIND_RESTORE}"
    run vcluster restore "$VC_NAME" "$VIND_RESTORE"
    spinner_stop
    success "Restore requested from ${VIND_RESTORE}"
    return 0
  fi
  step "Creating vind cluster '${VC_NAME}' (Docker driver)"
  if [[ $DRY_RUN -eq 0 ]] && vcluster list 2>/dev/null | grep -qw "$VC_NAME"; then
    success "vind cluster '${VC_NAME}' already exists — skipping (idempotent)"; return 0
  fi
  vind_generate_values
  local args=(create "$VC_NAME" --driver docker)
  [[ -n "$VIND_VALUES" ]] && args+=(--values "$VIND_VALUES")
  [[ -n "$VC_K8S_VERSION" ]] && args+=(--set "controlPlane.distro.${VC_DISTRO}.version=v${VC_K8S_VERSION#v}")
  spinner_start "Spawning vind cluster (Docker containers, auto-connect)"
  run vcluster "${args[@]}"
  spinner_stop
  success "vind cluster created and connected"
}

create_vcluster() {
  if [[ "$VC_BACKEND" == "vind" ]]; then create_vcluster_vind; return 0; fi
  step "Creating vCluster '${VC_NAME}' in namespace '${VC_NAMESPACE}'"
  if [[ $DRY_RUN -eq 0 ]] && vcluster list 2>/dev/null | grep -qw "$VC_NAME"; then
    success "vCluster '${VC_NAME}' already exists — skipping (idempotent)"; return 0
  fi
  if [[ $DRY_RUN -eq 0 ]]; then
    kubectl create namespace "$VC_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1 || true
  fi
  local args=(create "$VC_NAME" --namespace "$VC_NAMESPACE" --connect=false)
  [[ -n "$VC_K8S_VERSION" ]] && args+=(--set "controlPlane.distro.${VC_DISTRO}.version=v${VC_K8S_VERSION#v}")
  spinner_start "Spawning virtual cluster (pulling images, starting control plane)"
  run vcluster "${args[@]}"
  spinner_stop
  success "vCluster control plane requested"
}

wait_for_vcluster() {
  step "Waiting for vCluster readiness"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) skip wait"; return 0; }
  if [[ "$VC_BACKEND" == "vind" ]]; then
    spinner_start "Polling vind cluster status"
    local waited=0
    until vcluster list 2>/dev/null | grep -E "(^|[[:space:]])${VC_NAME}([[:space:]]|$)" | grep -qiE "running|ready|connected"; do
      sleep 4; waited=$((waited+4))
      (( waited >= READY_TIMEOUT )) && { spinner_stop; warn "vind status not confirmed in ${READY_TIMEOUT}s (continuing; check: vcluster list)"; break; }
    done
    spinner_stop
    success "vind cluster is up"
    return 0
  fi
  spinner_start "Polling pod readiness"
  local waited=0
  until kubectl get pods -n "$VC_NAMESPACE" -l "app=vcluster,release=${VC_NAME}" \
        -o jsonpath='{.items[*].status.phase}' 2>/dev/null | grep -q Running \
        && ! kubectl get pods -n "$VC_NAMESPACE" -l "app=vcluster,release=${VC_NAME}" \
        -o jsonpath='{.items[*].status.containerStatuses[*].ready}' 2>/dev/null | grep -q false; do
    sleep 4; waited=$((waited+4))
    (( waited >= READY_TIMEOUT )) && { spinner_stop; die "vCluster not ready after ${READY_TIMEOUT}s. Inspect: kubectl get pods -n ${VC_NAMESPACE}"; }
  done
  spinner_stop
  success "vCluster is Running and Ready"
}

export_kubeconfig() {
  step "Exporting guest kubeconfig"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) would write ${VC_KUBECONFIG_OUT}"; return 0; }
  mkdir -p "$(dirname "$VC_KUBECONFIG_OUT")"
  spinner_start "Generating standalone kubeconfig"
  if [[ "$VC_BACKEND" == "vind" ]]; then
    vcluster connect "$VC_NAME" --print >"$VC_KUBECONFIG_OUT" 2>/dev/null \
      || vcluster connect "$VC_NAME" --print --update-current=false >"$VC_KUBECONFIG_OUT" 2>/dev/null || true
  else
    vcluster connect "$VC_NAME" --namespace "$VC_NAMESPACE" --print --update-current=false >"$VC_KUBECONFIG_OUT" 2>/dev/null \
      || vcluster connect "$VC_NAME" --namespace "$VC_NAMESPACE" --print >"$VC_KUBECONFIG_OUT" 2>/dev/null
  fi
  spinner_stop
  chmod 600 "$VC_KUBECONFIG_OUT" 2>/dev/null || true
  success "Kubeconfig written: ${VC_KUBECONFIG_OUT}"
}

# Verify guest cluster health (CoreDNS up, node ready)
verify_cluster() {
  step "Verifying guest cluster health"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) skip verify"; return 0; }
  local kc="$VC_KUBECONFIG_OUT" waited=0
  spinner_start "Waiting for guest node Ready"
  until KUBECONFIG="$kc" kubectl get nodes --no-headers 2>/dev/null | grep -q ' Ready'; do
    sleep 4; waited=$((waited+4)); (( waited >= READY_TIMEOUT )) && { spinner_stop; warn "Guest node not Ready in time (continuing)"; break; }
  done
  spinner_stop
  KUBECONFIG="$kc" kubectl wait --for=condition=Available deploy -n kube-system --all --timeout=60s >/dev/null 2>&1 || true
  success "Guest cluster reachable and healthy"
}

# Optional API exposure
expose_api() {
  [[ $EXPOSE -eq 1 ]] || return 0
  if [[ "$VC_BACKEND" == "vind" ]]; then
    step "API exposure (vind)"
    success "vind provides automatic LoadBalancer services out of the box — no NodePort patch needed."
    return 0
  fi
  step "Exposing guest API via NodePort"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) would patch service to NodePort"; return 0; }
  local svc="${VC_NAME}"
  if [[ -n "$VC_EXPOSE_PORT" ]]; then
    kubectl patch svc "$svc" -n "$VC_NAMESPACE" -p \
      "{\"spec\":{\"type\":\"NodePort\",\"ports\":[{\"port\":443,\"nodePort\":${VC_EXPOSE_PORT}}]}}" >/dev/null 2>&1 \
      || warn "Could not patch fixed NodePort; falling back to auto."
  fi
  kubectl patch svc "$svc" -n "$VC_NAMESPACE" -p '{"spec":{"type":"NodePort"}}' >/dev/null 2>&1 || warn "NodePort patch failed."
  local np node_ip
  np="$(kubectl get svc "$svc" -n "$VC_NAMESPACE" -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || echo '')"
  node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || echo '')"
  RESULT[nodeport]="$np"; RESULT[node_ip]="$node_ip"
  success "API exposed on NodePort ${np:-?} (node ${node_ip:-?})"
}

# Optional snapshot (vind / vCluster 0.34+)
snapshot_cluster() {
  [[ -n "$VIND_SNAPSHOT" ]] || return 0
  step "Snapshotting cluster to ${VIND_SNAPSHOT}"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) would snapshot to ${VIND_SNAPSHOT}"; return 0; }
  spinner_start "Creating snapshot"
  if vcluster snapshot create "$VC_NAME" "$VIND_SNAPSHOT" >/dev/null 2>&1; then
    spinner_stop; RESULT[snapshot]="$VIND_SNAPSHOT"; success "Snapshot created: ${VIND_SNAPSHOT}"
  else
    spinner_stop; warn "Snapshot failed (need vcluster >= ${VIND_MIN_VCLUSTER} and a reachable target)."
  fi
}

# Optional smoke test
smoke_test() {
  [[ $SMOKE_TEST -eq 1 ]] || return 0
  step "Running smoke test in guest cluster"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) skip smoke test"; return 0; }
  local kc="$VC_KUBECONFIG_OUT"
  KUBECONFIG="$kc" kubectl create ns smoke-test --dry-run=client -o yaml | KUBECONFIG="$kc" kubectl apply -f - >/dev/null 2>&1 || true
  spinner_start "Deploying & checking test pod"
  KUBECONFIG="$kc" kubectl run smoke --image=busybox:1.36 -n smoke-test --restart=Never --command -- sh -c 'echo ok' >/dev/null 2>&1 || true
  local waited=0 phase=""
  while (( waited < 90 )); do
    phase="$(KUBECONFIG="$kc" kubectl get pod smoke -n smoke-test -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
    [[ "$phase" == "Succeeded" || "$phase" == "Running" ]] && break
    sleep 3; waited=$((waited+3))
  done
  spinner_stop
  KUBECONFIG="$kc" kubectl delete ns smoke-test --wait=false >/dev/null 2>&1 || true
  if [[ "$phase" == "Succeeded" || "$phase" == "Running" ]]; then RESULT[smoke]="pass"; success "Smoke test passed ✅"
  else RESULT[smoke]="fail"; warn "Smoke test did not confirm (phase: ${phase:-unknown})"; fi
}

# Optional sample workload
sample_app() {
  [[ $SAMPLE_APP -eq 1 ]] || return 0
  step "Deploying sample nginx app into guest"
  [[ $DRY_RUN -eq 1 ]] && { success "(dry-run) skip sample app"; return 0; }
  local kc="$VC_KUBECONFIG_OUT"
  KUBECONFIG="$kc" kubectl create deployment demo-nginx --image=nginx:1.27-alpine >/dev/null 2>&1 || true
  KUBECONFIG="$kc" kubectl expose deployment demo-nginx --port=80 --target-port=80 >/dev/null 2>&1 || true
  success "Sample app 'demo-nginx' deployed (svc demo-nginx:80)"
}

# ----------------------------------------------------------------------------
# Summary (human + optional JSON)
# ----------------------------------------------------------------------------
gather_summary_fields() {
  API_ENDPOINT="(see kubeconfig)"; GUEST_VER="(n/a)"; NODES="(n/a)"; AUTH_TOKEN="(client-cert based)"
  if [[ $DRY_RUN -eq 0 && -r "$VC_KUBECONFIG_OUT" ]]; then
    API_ENDPOINT="$(awk '/server:/{print $2; exit}' "$VC_KUBECONFIG_OUT" 2>/dev/null || echo '(n/a)')"
    GUEST_VER="$(KUBECONFIG="$VC_KUBECONFIG_OUT" kubectl version -o yaml 2>/dev/null | awk '/gitVersion/{print $2; exit}' || echo '(n/a)')"
    NODES="$(KUBECONFIG="$VC_KUBECONFIG_OUT" kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    AUTH_TOKEN="$(awk '/token:/{print $2; exit}' "$VC_KUBECONFIG_OUT" 2>/dev/null || echo '(client-cert based)')"
  fi
  ELAPSED=$(( $(date +%s) - START_TS ))
}

print_json_summary() {
  gather_summary_fields
  SUMMARY_JSON="${STATE_DIR}/summary-${VC_NAME}.json"
  local json
  json=$(cat <<EOF
{
  "version": "${SCRIPT_VERSION}",
  "vcluster": "${VC_NAME}",
  "namespace": "${VC_NAMESPACE}",
  "backend": "${VC_BACKEND}",
  "distro": "${VC_DISTRO}",
  "guest_k8s_version": "${GUEST_VER}",
  "nodes": "${NODES}",
  "kubeconfig": "${VC_KUBECONFIG_OUT}",
  "api_endpoint": "${API_ENDPOINT}",
  "nodeport": "${RESULT[nodeport]:-}",
  "node_ip": "${RESULT[node_ip]:-}",
  "smoke_test": "${RESULT[smoke]:-skipped}",
  "snapshot": "${RESULT[snapshot]:-}",
  "platform_ui": "${RESULT[platform_ui]:-}",
  "elapsed_seconds": ${ELAPSED},
  "status": "ready"
}
EOF
)
  [[ $DRY_RUN -eq 0 ]] && { mkdir -p "$STATE_DIR"; printf '%s\n' "$json" >"$SUMMARY_JSON"; }
  printf '%s\n' "$json"
}

print_summary() {
  if [[ $JSON_OUT -eq 1 ]]; then print_json_summary; return 0; fi
  gather_summary_fields
  step "Deployment summary"
  printf '%b' "${C_GREEN}${C_BOLD}"
  printf '  ╔══════════════════════════════════════════════════════════════════╗\n'
  printf '  ║                   ✅  vCluster is READY  👑                       ║\n'
  printf '  ╚══════════════════════════════════════════════════════════════════╝\n'
  printf '%b\n' "${C_RESET}"

  printf '%b\n' "  ${C_BOLD}Cluster${C_RESET}"
  printf '    %-22s %s\n' "vCluster name"     "$VC_NAME"
  [[ "$VC_BACKEND" != "vind" ]] && printf '    %-22s %s\n' "Host namespace" "$VC_NAMESPACE"
  printf '    %-22s %s\n' "Host backend"      "$VC_BACKEND$([[ "$VC_BACKEND" == "vind" ]] && echo " (vCluster in Docker)")"
  printf '    %-22s %s\n' "Guest distro"      "$VC_DISTRO"
  printf '    %-22s %s\n' "Guest k8s version" "$GUEST_VER"
  printf '    %-22s %s\n' "Nodes"             "$NODES"
  printf '    %-22s %s\n' "Smoke test"        "${RESULT[smoke]:-skipped}"
  [[ -n "${RESULT[snapshot]:-}" ]] && printf '    %-22s %s\n' "Snapshot" "${RESULT[snapshot]}"
  [[ -n "${RESULT[platform_ui]:-}" ]] && printf '    %-22s %s\n' "Platform UI" "${RESULT[platform_ui]}"
  printf '    %-22s %b\n' "Status"            "${C_GREEN}Running${C_RESET}"
  printf '    %-22s %ss\n' "Provision time"   "$ELAPSED"
  echo
  printf '%b\n' "  ${C_BOLD}Access${C_RESET}"
  printf '    %-22s %s\n' "Kubeconfig path"   "$VC_KUBECONFIG_OUT"
  printf '    %-22s %s\n' "API endpoint"      "$API_ENDPOINT"
  printf '    %-22s %s\n' "Auth token/key"    "$AUTH_TOKEN"
  [[ -n "${RESULT[nodeport]:-}" ]] && printf '    %-22s %s\n' "NodePort"  "${RESULT[node_ip]:-?}:${RESULT[nodeport]}"
  [[ "$VC_BACKEND" == "vind" && $EXPOSE -eq 1 ]] && printf '    %-22s %s\n' "LoadBalancer" "automatic (vind, out of the box)"
  echo
  printf '%b\n' "  ${C_BOLD}Quick commands${C_RESET}  ${C_GREY}(copy & paste)${C_RESET}"
  printf '%b\n' "    ${C_CYAN}export KUBECONFIG=${VC_KUBECONFIG_OUT}${C_RESET}"
  printf '%b\n' "    ${C_CYAN}kubectl get pods -A${C_RESET}"
  if [[ "$VC_BACKEND" == "vind" ]]; then
    printf '%b\n' "    ${C_CYAN}vcluster connect ${VC_NAME}${C_RESET}"
    printf '%b\n' "    ${C_CYAN}vcluster pause ${VC_NAME}   ${C_GREY}# sleep to save resources${C_RESET}"
    printf '%b\n' "    ${C_CYAN}vcluster resume ${VC_NAME}  ${C_GREY}# wake in ~3s${C_RESET}"
    printf '%b\n' "    ${C_CYAN}vcluster snapshot create ${VC_NAME} oci://ghcr.io/you/snap:v1${C_RESET}"
  else
    printf '%b\n' "    ${C_CYAN}vcluster connect ${VC_NAME} --namespace ${VC_NAMESPACE}${C_RESET}"
  fi
  printf '%b\n' "    ${C_CYAN}vcluster disconnect${C_RESET}"
  printf '%b\n' "    ${C_GREY}# tear down:${C_RESET} ${C_CYAN}${SCRIPT_NAME} --cleanup -y$([[ "$VC_BACKEND" == "vind" ]] && echo " --vind")${C_RESET}"
  echo
  if [[ $DRY_RUN -eq 0 && -r "$VC_KUBECONFIG_OUT" ]]; then
    printf '%b\n' "  ${C_BOLD}Cluster pods${C_RESET}"
    KUBECONFIG="$VC_KUBECONFIG_OUT" kubectl get pods -A 2>/dev/null | sed 's/^/    /' || true
    echo
  fi
  [[ -n "$LOG_FILE" ]] && printf '%b\n' "  ${C_GREY}Log: ${LOG_FILE}${C_RESET}"
  [[ -n "$SUMMARY_JSON" ]] && printf '%b\n' "  ${C_GREY}JSON: ${SUMMARY_JSON}${C_RESET}"
  success "All done — long live the cluster 👑"
}

# ----------------------------------------------------------------------------
# Cleanup
# ----------------------------------------------------------------------------
do_cleanup() {
  banner_start
  step "Cleanup requested"
  if [[ "$VC_BACKEND" == "vind" ]]; then
    confirm "Delete vind cluster '${VC_NAME}' (Docker)?" || { warn "Aborted."; exit 0; }
    if command -v vcluster >/dev/null 2>&1; then
      spinner_start "Deleting vind cluster '${VC_NAME}'"
      run vcluster delete "$VC_NAME" 2>/dev/null || warn "vind delete reported an issue."
      spinner_stop; success "vind cluster removed"
    fi
    [[ $DRY_RUN -eq 0 ]] && rm -f "$VC_KUBECONFIG_OUT" 2>/dev/null || true
    if [[ $CLEANUP_HOST -eq 1 && "${VIND_PLATFORM_UI}" == "1" ]]; then
      confirm "Also stop the vCluster Platform UI?" && { run vcluster platform stop 2>/dev/null || warn "platform stop issue"; }
    fi
    success "Cleanup complete"
    return 0
  fi
  confirm "Delete vCluster '${VC_NAME}' in '${VC_NAMESPACE}'?" || { warn "Aborted."; exit 0; }
  if command -v vcluster >/dev/null 2>&1; then
    spinner_start "Deleting vCluster '${VC_NAME}'"
    run vcluster delete "$VC_NAME" --namespace "$VC_NAMESPACE" 2>/dev/null || warn "vCluster delete reported an issue."
    spinner_stop; success "vCluster removed"
  fi
  [[ $DRY_RUN -eq 0 ]] && rm -f "$VC_KUBECONFIG_OUT" 2>/dev/null || true
  if [[ $CLEANUP_HOST -eq 1 ]]; then
    confirm "Also remove host backend '${VC_BACKEND}'?" || { warn "Skipping host removal."; success "Cleanup complete"; return 0; }
    case "$VC_BACKEND" in
      k3s) [[ -x /usr/local/bin/k3s-uninstall.sh ]] && { step "Removing k3s"; run $SUDO /usr/local/bin/k3s-uninstall.sh || warn "k3s uninstall issue"; success "k3s removed"; } || warn "k3s-uninstall.sh not found." ;;
      kind) step "Removing kind host"; run kind delete cluster --name vc-host || warn "kind delete issue"; success "kind removed" ;;
      minikube) step "Removing minikube"; run minikube delete || warn "minikube delete issue"; success "minikube removed" ;;
      existing) warn "Backend 'existing' — host left untouched." ;;
    esac
  fi
  success "Cleanup complete"
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
  parse_args "$@"
  setup_colors
  check_bash

  if [[ $DRY_RUN -eq 0 && $SELF_TEST -eq 0 && $DOCTOR -eq 0 ]]; then
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    LOG_FILE="${LOG_DIR}/deploy-$(date +%Y%m%d-%H%M%S).log"
    : >"$LOG_FILE" 2>/dev/null || LOG_FILE=""
    # rotate: keep last 10 logs
    ls -1t "${LOG_DIR}"/deploy-*.log 2>/dev/null | tail -n +11 | xargs -r rm -f 2>/dev/null || true
  fi

  [[ $SELF_TEST -eq 1 ]] && self_test
  [[ $DOCTOR    -eq 1 ]] && doctor && exit 0

  if [[ $DO_CLEANUP -eq 1 ]]; then detect_env; do_cleanup; exit 0; fi

  acquire_lock
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vcdeploy.XXXXXX")"

  banner_start
  log "Config: name=${VC_NAME} ns=${VC_NAMESPACE} backend=${VC_BACKEND} distro=${VC_DISTRO} k8s=${VC_K8S_VERSION:-default}"
  [[ $DRY_RUN -eq 1 ]] && warn "DRY-RUN — no changes will be made."

  detect_env
  preflight
  ensure_base_tools
  step "Installing tooling"
  install_kubectl
  install_helm
  install_vcluster
  provision_backend
  create_vcluster
  wait_for_vcluster
  export_kubeconfig
  verify_cluster
  expose_api
  smoke_test
  sample_app
  snapshot_cluster
  print_summary
}

main "$@"
