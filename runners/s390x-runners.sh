#!/usr/bin/env bash
#
# s390x-runners.sh — Install and maintain the kedacore s390x GitHub Actions runners
#
# GitHub does not publish actions/runner for s390x, so it is built from source
# with the patches maintained in IBM/action-runner-image-pz. This script takes a
# bare Ubuntu host to N registered runners, and then keeps them updated and clean.
#
# Usage (as root, except status):
#   s390x-runners.sh bootstrap                # fresh host: install-deps + build + provision + install-timers
#   s390x-runners.sh install-deps             # apt packages, .NET 8 SDK, Docker (+ RUNNER_USER if not root)
#   s390x-runners.sh build [VERSION]          # build the runner (default: last version validated by IBM)
#   s390x-runners.sh provision [N]            # create/register runners 1..N (default RUNNER_COUNT)
#   s390x-runners.sh reprovision RUNNER       # drop the local registration and register it again
#   s390x-runners.sh deregister RUNNER        # unregister from GitHub (PURGE=1 also deletes its dir)
#   s390x-runners.sh check                    # installed vs. available versions
#   s390x-runners.sh deploy                   # deploy the latest build to the runners (rolling)
#   s390x-runners.sh update [VERSION]         # check + build + deploy (what the daily timer runs)
#   s390x-runners.sh rollback                 # restore the backup of each runner
#   s390x-runners.sh start|stop|restart [RUNNER]
#   s390x-runners.sh status                   # services, versions, jobs and GitHub status
#   s390x-runners.sh clean [RUNNER]           # wipe _work, caches, old logs and Docker leftovers
#   s390x-runners.sh cleanup-backups          # remove the .bak of every runner
#   s390x-runners.sh install-timers           # daily update + weekly clean with systemd timers
#
#   RUNNER is the full name (keda-s390x-1) or just the suffix (1).
#
# Tokens: provision/reprovision ask for a registration token only when a runner
# has to be registered (GitHub > org Settings > Actions > Runners > New runner;
# it is valid for 1 hour). deregister asks for the removal token shown when
# removing the runner in that page, or Enter to drop only the local registration.
# Nothing is stored. REG_TOKEN=... skips the prompt.
# If gh is installed and logged in, status also shows each runner's state in GitHub.
#
# Per-run options (environment variables):
#   FORCE=1          build/deploy even if already on that version; provision: re-register
#                    configured runners (after their running job); stop/restart/clean
#                    and reprovision/deregister: don't wait for running jobs
#   RUN_TESTS=1      run ./dev.sh test after building
#   WAIT_TIMEOUT=N   max seconds to wait for running jobs (default 3600)
#   START_TIMEOUT=N  max seconds for a runner to reach "Listening for Jobs" (default 180)
#   KEEP_BACKUP=0    deploy/update: remove the backups if every runner came up fine
#   PURGE=1          deregister: also delete the runner directory
#
# Host settings go in /etc/keda-s390x-runners.conf (sourced as bash; see the
# Configuration section for the variables and their defaults).
#
set -euo pipefail

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
CONFIG_FILE="${CONFIG_FILE:-/etc/keda-s390x-runners.conf}"
# shellcheck disable=SC1090
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

GH_ORG="${GH_ORG:-kedacore}"
RUNNER_COUNT="${RUNNER_COUNT:-4}"
RUNNERS_ROOT="${RUNNERS_ROOT:-/opt}"
RUNNER_PREFIX="${RUNNER_PREFIX:-keda-s390x-}"          # ${RUNNERS_ROOT}/${RUNNER_PREFIX}N
# Runners run as root: container jobs (keda-tools) write root-owned files into
# _work, which a non-root runner can't clean up afterwards. A non-root user is
# supported (created by install-deps, in the docker group) but not recommended.
RUNNER_USER="${RUNNER_USER:-root}"                     # new runners only
RUNNER_SUDO="${RUNNER_SUDO:-1}"                        # passwordless sudo for a non-root RUNNER_USER
BUILD_USER="${BUILD_USER:-root}"                       # git and the .NET build (any existing user)
RUNNER_LABELS="${RUNNER_LABELS:-}"                     # extra labels, comma separated
RUNNER_GROUP="${RUNNER_GROUP:-}"                       # runner group (empty = Default)
BUILD_DIR="${BUILD_DIR:-/var/lib/keda-s390x-runners}"  # IBM repo, sources and builds
GO_CACHE_DIR="${GO_CACHE_DIR:-/var/cache/keda-s390x-go}" # shared Go caches (empty = per runner HOME)
LOG_DIR="${LOG_DIR:-/var/log/keda-s390x-runners}"
INSTALL_PATH="${INSTALL_PATH:-/usr/local/sbin/keda-s390x-runners}"
DOTNET_ROOT_PATH="${DOTNET_ROOT_PATH:-/usr/lib/dotnet}"
DIAG_RETENTION_DAYS="${DIAG_RETENTION_DAYS:-7}"

IBM_REPO_URL="https://github.com/IBM/action-runner-image-pz.git"
IBM_REPO_DIR="${BUILD_DIR}/action-runner-image-pz"
RUNNER_REPO_URL="https://github.com/actions/runner.git"
ARCH="$(uname -m)"

# systemd starts services with a minimal environment (no HOME), and NuGet/dotnet
# refuse to build without it
export HOME="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
export DOTNET_CLI_HOME="${DOTNET_CLI_HOME:-$HOME}"

FORCE="${FORCE:-0}"
RUN_TESTS="${RUN_TESTS:-0}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-3600}"
KEEP_BACKUP="${KEEP_BACKUP:-1}"
START_TIMEOUT="${START_TIMEOUT:-180}"   # seconds to wait for "Listening for Jobs"
PURGE="${PURGE:-0}"

# What a runner needs to be restored: its binaries plus the top-level files
# (.runner, .credentials*, .env, .path, .service, config.sh, svc.sh...).
# Every other directory is the runner's HOME at runtime (_work, _diag, .cache,
# go/...) and is never backed up nor touched by a rollback.
RUNNER_FILTER=(--include='/bin/***' --include='/externals/***' --exclude='/*/')

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
# To stderr, so they never end up inside a $(...) capture
log()  { echo "$(date '+%F %T') [INFO]  $*" >&2; }
warn() { echo "$(date '+%F %T') [WARN]  $*" >&2; }
die()  { echo "$(date '+%F %T') [ERROR] $*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

setup_logging() {
  mkdir -p "$LOG_DIR"
  find "$LOG_DIR" -name '*.log' -mtime +30 -delete 2>/dev/null || true
  LOG_FILE="${LOG_DIR}/$(date +%Y%m%d-%H%M%S)-$1.log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  # Let tee flush before exiting: under systemd it is killed with the service,
  # and the last lines would never reach the log file
  TEE_PID=$!
  trap 'exec 1>&- 2>&-; wait "$TEE_PID" 2>/dev/null || true' EXIT
}

# One mutating command at a time (manual runs and timers alike)
take_lock() {
  mkdir -p "$BUILD_DIR"
  exec 9>"${BUILD_DIR}/.lock"
  flock -n 9 || die "Another run is already in progress (${BUILD_DIR}/.lock)."
}

require() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command '$cmd'. Run: $0 install-deps"
  done
}

# Runner directories (configured or not), skipping backups and anything without a runner layout
runner_dirs() {
  local d
  for d in "${RUNNERS_ROOT}/${RUNNER_PREFIX}"*; do
    [[ -d "$d" ]] || continue
    [[ "$d" == *.bak* ]] && continue
    { is_configured "$d" || [[ -x "$d/bin/Runner.Listener" ]]; } || continue
    echo "$d"
  done
}

# Runner directories matching an optional filter (full name or suffix; empty = all)
select_runners() {
  local filter="${1:-}" d name
  for d in $(runner_dirs); do
    name=$(basename "$d")
    if [[ -z "$filter" || "$name" == "$filter" || "$name" == "${RUNNER_PREFIX}${filter}" ]]; then
      echo "$d"
    fi
  done
}

# Exactly one runner directory; it does not need to exist yet
runner_dir_of() {
  local name="${1:?Missing RUNNER}"
  [[ "$name" == "${RUNNER_PREFIX}"* ]] || name="${RUNNER_PREFIX}${name}"
  echo "${RUNNERS_ROOT}/${name}"
}

# svc.sh records the unit name in .service; fall back to its naming scheme
service_of() {
  if [[ -f "$1/.service" ]]; then
    basename "$(<"$1/.service")"
  else
    echo "actions.runner.${GH_ORG}.$(basename "$1").service"
  fi
}

is_active() { systemctl is-active --quiet "$(service_of "$1")"; }
is_busy()   { pgrep -f "$1/bin/Runner.Worker" >/dev/null 2>&1; }
# Same test as the runner itself: newer versions keep the registration in .runner_migrated
is_configured() { [[ -f "$1/.runner" || -f "$1/.runner_migrated" ]]; }

installed_version() {
  "$1/bin/Runner.Listener" --version 2>/dev/null || echo "unknown"
}

# Run a command as the owner of a runner directory
as_owner() {
  local d="$1" owner; shift
  owner=$(stat -c %U "$d")
  if [[ "$owner" == "root" ]]; then
    (cd "$d" && RUNNER_ALLOW_RUNASROOT=1 HOME="$d" "$@")
  else
    (cd "$d" && runuser -u "$owner" -- env HOME="$d" "$@")
  fi
}

set_env() {
  local f="$1/.env" key="$2" value="$3"
  touch "$f"
  if grep -q "^${key}=" "$f"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$f"
  else
    echo "${key}=${value}" >> "$f"
  fi
}

# Environment of the runner process (.env is read by run.sh/runsvc.sh)
write_env() {
  local d="$1" owner gocache
  set_env "$d" HOME "$d"   # per-runner HOME: concurrent jobs don't share ~/.kube, ~/.docker...
  set_env "$d" DOTNET_ROOT "$DOTNET_ROOT_PATH"
  set_env "$d" LANG "C.UTF-8"
  if [[ -n "$GO_CACHE_DIR" ]]; then
    # Shared Go caches (safe for concurrent use), one per owner to avoid permission clashes
    owner=$(stat -c %U "$d")
    gocache="${GO_CACHE_DIR}/${owner}"
    mkdir -p "${gocache}/build" "${gocache}/mod"
    chown -R "${owner}:" "$gocache"
    set_env "$d" GOCACHE "${gocache}/build"
    set_env "$d" GOMODCACHE "${gocache}/mod"
  fi
}

# Restore ownership of what we write, without walking _work and the caches
fix_owner() {
  local d="$1" owner
  owner=$(stat -c %U "$d")
  chown -R "${owner}:" "$d/bin" "$d/externals"
  find "$d" -maxdepth 1 -type f -exec chown "${owner}:" {} +
}

# Read a secret from the terminal: not echoed and never written to the log
ask_secret() {
  local value
  { : > /dev/tty; } 2>/dev/null || return 1
  printf '%s' "$1" > /dev/tty
  IFS= read -rs value < /dev/tty
  printf '\n' > /dev/tty
  echo "$value"
}

RUNNERS_URL="https://github.com/organizations/${GH_ORG}/settings/actions/runners"

# Accept the bare token or the whole './config.sh ... --token XXX' line from GitHub;
# drop whitespace, CR and quotes that come along with copy/paste
clean_token() {
  local t="$1"
  [[ "$t" == *"--token"* ]] && t="${t##*--token}"
  t=$(printf '%s' "$t" | tr -d "[:space:]\"'")
  echo "$t"
}

registration_token() {
  local token
  if [[ -n "${REG_TOKEN:-}" ]]; then clean_token "$REG_TOKEN"; return; fi
  token=$(ask_secret "Registration token (${RUNNERS_URL}/new): ") ||
    die "No terminal to ask for the registration token. Pass it with REG_TOKEN=..."
  token=$(clean_token "$token")
  [[ -n "$token" ]] || die "Empty registration token."
  # Enough to spot a bad paste without printing the token
  log "Token read: ${#token} chars, starts with ${token:0:3}... (registration tokens are usually 29 chars and start with 'A')"
  echo "$token"
}

removal_token() {
  local t
  t=$(ask_secret "Removal token for $1 (${RUNNERS_URL} > runner > Remove), Enter to skip: ") || true
  clean_token "$t"
}

# Version whose patch has been validated by IBM
ibm_validated_version() {
  local f="${IBM_REPO_DIR}/patches/last_processed_tag.txt"
  [[ -f "$f" ]] || die "Cannot find $f"
  tr -d '[:space:]v' < "$f"
}

upstream_latest_version() {
  as_builder git ls-remote --tags --refs --sort='v:refname' "${RUNNER_REPO_URL}" \
    | awk -F/ '{print $NF}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | tail -n1 | tr -d 'v'
}

version_lt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]; }

staging_dir_for() { echo "${BUILD_DIR}/staging-$1"; }

latest_staging() {
  find "$BUILD_DIR" -maxdepth 1 -type d -name 'staging-*' 2>/dev/null | sort -V | tail -n1
}

# Unprivileged user for git and the build: nothing there needs root
builder() {
  if [[ "$BUILD_USER" != "root" ]] && id -u "$BUILD_USER" >/dev/null 2>&1; then
    echo "$BUILD_USER"
  else
    echo root
  fi
}

# Run as the builder (runuser keeps the environment, but sets HOME to the builder's)
as_builder() {
  local user
  user=$(builder)
  if [[ "$user" == "root" ]]; then
    "$@"
  else
    runuser -u "$user" -- "$@"
  fi
}

# Directory owned by the builder (created or taken over, e.g. after a root-owned clone)
builder_dir() {
  local dir="$1" user
  user=$(builder)
  mkdir -p "$dir"
  [[ "$(stat -c %U "$dir")" == "$user" ]] || chown -R "${user}:" "$dir"
}

update_ibm_repo() {
  builder_dir "$IBM_REPO_DIR"
  if [[ -d "${IBM_REPO_DIR}/.git" ]]; then
    log "Updating ${IBM_REPO_DIR}"
    as_builder git -C "${IBM_REPO_DIR}" pull --ff-only -q
  else
    log "Cloning ${IBM_REPO_URL}"
    as_builder git clone -q "${IBM_REPO_URL}" "${IBM_REPO_DIR}"
  fi
}

# Stop the given runners as they become idle, so busy ones don't block the rest
stop_when_idle() {
  local deadline=$(( SECONDS + WAIT_TIMEOUT )) d last_log=-60
  local -a pending
  while :; do
    pending=()
    for d in "$@"; do
      is_active "$d" || continue
      if [[ "$FORCE" == "1" ]] || ! is_busy "$d"; then
        log "Stopping $(basename "$d")"
        systemctl stop "$(service_of "$d")"
      else
        pending+=("$(basename "$d")")
      fi
    done
    (( ${#pending[@]} == 0 )) && return 0
    if (( SECONDS >= deadline )); then
      warn "Still running a job after ${WAIT_TIMEOUT}s: ${pending[*]} (FORCE=1 to stop anyway)."
      return 1
    fi
    if (( SECONDS - last_log >= 60 )); then
      log "Waiting for running jobs: ${pending[*]}"
      last_log=$SECONDS
    fi
    sleep 10
  done
}

wait_until_idle() {
  local d="$1" waited=0
  while is_busy "$d"; do
    (( waited >= WAIT_TIMEOUT )) && return 1
    (( waited % 60 == 0 )) && log "$(basename "$d") is running a job, waiting..."
    sleep 10; waited=$(( waited + 10 ))
  done
}

# After a restart the listener can take over a minute to get its session back
verify_started() {
  local svc="$1" since="$2"
  for _ in $(seq 1 $(( START_TIMEOUT / 5 ))); do
    if journalctl -u "$svc" --since "$since" --no-pager 2>/dev/null | grep -q "Listening for Jobs"; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Single backup per runner in <dir>.bak. It is written to <dir>.bak.new first and
# only replaces the previous backup once it is complete and looks valid.
backup_runner() {
  local d="$1" bak="${1}.bak" tmp="${1}.bak.new"
  rm -rf "$tmp"
  rsync -a "${RUNNER_FILTER[@]}" "$d"/ "$tmp"/ || { rm -rf "$tmp"; return 1; }
  if [[ ! -x "$tmp/bin/Runner.Listener" || ! -f "$tmp/.runner" && ! -f "$tmp/.runner_migrated" ]]; then
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$bak"
  mv "$tmp" "$bak"
  log "$(basename "$d"): backup in ${bak} ($(du -sh "$bak" | cut -f1))"
}

# Register one runner (directory created from the latest build if needed)
provision_one() {
  local d="$1" token="$2" name staging svc since
  local -a args
  name=$(basename "$d")

  if is_configured "$d" && [[ "$FORCE" != "1" ]]; then
    log "${name} is already configured."
  else
    # config.sh refuses to configure over an existing registration; --replace
    # below takes over the GitHub side, so no removal token is needed
    if is_configured "$d"; then drop_local_registration "$d"; fi
    if [[ ! -x "$d/bin/Runner.Listener" ]]; then
      staging=$(latest_staging)
      [[ -n "$staging" ]] || die "No build found. Run: $0 build"
      log "${name}: installing $("$staging/bin/Runner.Listener" --version) from ${staging}"
      mkdir -p "$d"
      rsync -a "$staging"/ "$d"/
      chown -R "${RUNNER_USER}:" "$d"
    fi
    write_env "$d"
    fix_owner "$d"

    args=(--unattended --replace --disableupdate
          --url "https://github.com/${GH_ORG}" --token "$token"
          --name "$name" --work _work)
    [[ -n "$RUNNER_LABELS" ]] && args+=(--labels "$RUNNER_LABELS")
    [[ -n "$RUNNER_GROUP" ]] && args+=(--runnergroup "$RUNNER_GROUP")

    log "${name}: registering in github.com/${GH_ORG}"
    as_owner "$d" ./config.sh "${args[@]}"
  fi

  if [[ ! -f "$d/.service" ]]; then
    (cd "$d" && ./svc.sh install "$(stat -c %U "$d")")
  fi
  svc=$(service_of "$d")
  systemctl enable --quiet "$svc"
  if ! systemctl is-active --quiet "$svc"; then
    since=$(date '+%F %T')
    systemctl start "$svc"
    if verify_started "$svc" "$since"; then
      log "${name} OK: listening for jobs."
    else
      warn "${name} did not reach 'Listening for Jobs'. Check: journalctl -u ${svc}"
      return 1
    fi
  fi
}

# Stop and uninstall the service and forget the registration locally,
# keeping binaries, .env and _work
drop_local_registration() {
  local d="$1"
  if [[ -f "$d/.service" ]]; then
    systemctl stop "$(service_of "$d")" || true
    (cd "$d" && ./svc.sh uninstall) || warn "$(basename "$d"): svc.sh uninstall failed."
  fi
  rm -f "$d/.runner" "$d/.runner_migrated" "$d"/.credentials* "$d/.service"
}

# Unregister a runner from GitHub and drop it locally
unregister_one() {
  local d="$1" token
  if [[ -f "$d/.service" ]]; then
    systemctl stop "$(service_of "$d")" || true
  fi
  if is_configured "$d"; then
    token=$(removal_token "$(basename "$d")")
    if [[ -n "$token" ]] && as_owner "$d" ./config.sh remove --token "$token"; then
      log "$(basename "$d"): removed from GitHub."
    else
      warn "$(basename "$d"): not removed from GitHub (skipped, already gone or bad token). Dropping the local registration only; delete it in ${RUNNERS_URL} if it is still listed."
    fi
  fi
  drop_local_registration "$d"
}

# ----------------------------------------------------------------------------
# Commands
# ----------------------------------------------------------------------------
cmd_install_deps() {
  [[ -f /etc/os-release ]] && . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Only Ubuntu is supported (found ${ID:-unknown})."
  [[ "$ARCH" == "s390x" ]] || warn "This host is ${ARCH}, not s390x."
  export DEBIAN_FRONTEND=noninteractive

  log "Installing packages"
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    ca-certificates curl git jq rsync tar gzip unzip zstd iputils-ping \
    software-properties-common build-essential cmake autoconf automake libtool m4 \
    docker.io
  apt-get install -y -qq --no-install-recommends docker-buildx ||
    warn "docker-buildx is not available in this release."

  # .NET 8 SDK: Ubuntu archive on 22.04/24.04, ppa:dotnet/backports on newer releases
  if ! dpkg -s dotnet-sdk-8.0 >/dev/null 2>&1; then
    log "Installing .NET 8 SDK"
    if ! apt-get install -y -qq dotnet-sdk-8.0; then
      add-apt-repository -y ppa:dotnet/backports
      apt-get update -qq
      apt-get install -y -qq dotnet-sdk-8.0
    fi
  fi
  [[ -x "${DOTNET_ROOT_PATH}/dotnet" ]] || die "dotnet not found in ${DOTNET_ROOT_PATH} (set DOTNET_ROOT_PATH)."

  systemctl enable --now docker

  if [[ "$RUNNER_USER" != "root" ]] && ! id -u "$RUNNER_USER" >/dev/null 2>&1; then
    log "Creating user ${RUNNER_USER}"
    useradd -c "GitHub Actions runner" -m -s /bin/bash "$RUNNER_USER"
    usermod -L "$RUNNER_USER"
  fi
  if [[ "$RUNNER_USER" != "root" ]]; then
    usermod -aG docker,systemd-journal "$RUNNER_USER"
    if [[ "$RUNNER_SUDO" == "1" ]]; then
      echo "${RUNNER_USER} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/${RUNNER_USER}"
      chmod 440 "/etc/sudoers.d/${RUNNER_USER}"
    fi
  fi
  log "Dependencies OK (dotnet $("${DOTNET_ROOT_PATH}/dotnet" --version), $(docker --version))"
}

cmd_build() {
  require git "${DOTNET_ROOT_PATH}/dotnet" rsync
  update_ibm_repo
  local version="${1:-$(ibm_validated_version)}"
  local staging src patch tarball built
  staging=$(staging_dir_for "$version")
  src="${BUILD_DIR}/src-${version}"
  patch="${IBM_REPO_DIR}/patches/runner-sdk8-${ARCH}.patch"

  if [[ -x "${staging}/bin/Runner.Listener" && "$FORCE" != "1" ]]; then
    log "A build of ${version} already exists in ${staging} (FORCE=1 to rebuild)."
    return 0
  fi
  [[ -f "$patch" ]] || die "Patch ${patch} does not exist"

  log "Building actions/runner v${version} for ${ARCH} as $(builder)"
  rm -rf "$src" "$staging"
  builder_dir "$src"
  as_builder git clone -q --branch "v${version}" --depth 1 "${RUNNER_REPO_URL}" "$src"
  as_builder git -C "$src" apply --whitespace=nowarn "$patch" || die "The IBM patch does not apply on v${version}."
  as_builder sed -i -e '/version/s/8......"$/8.0.100"/' "$src/src/global.json"

  export DOTNET_ROOT="${DOTNET_ROOT_PATH}"
  export DOTNET_NUGET_SIGNATURE_VERIFICATION=false
  export DOTNET_CLI_TELEMETRY_OPTOUT=1
  # shellcheck disable=SC2016
  as_builder bash -c 'cd "$1/src" && ./dev.sh layout Release && ./dev.sh package Release' _ "$src"
  if [[ "$RUN_TESTS" == "1" ]]; then
    # shellcheck disable=SC2016
    as_builder bash -c 'cd "$1/src" && ./dev.sh test' _ "$src" || warn "Some tests failed (common on s390x)."
  fi

  tarball=$(find "$src/_package" -maxdepth 1 -name 'actions-runner-*.tar.gz' 2>/dev/null | head -n1)
  [[ -n "$tarball" ]] || die "The package was not generated."
  mkdir -p "$staging"
  tar -xzf "$tarball" -C "$staging"
  cp "$tarball" "${BUILD_DIR}/"

  built=$("${staging}/bin/Runner.Listener" --version)
  [[ "$built" == "$version" ]] || die "The build reports ${built}, expected ${version}."
  [[ -d "${staging}/externals/node24" ]] || warn "The build does not include node24."
  rm -rf "$src" "$(getent passwd "$(builder)" | cut -d: -f6)/.nuget/packages"

  # Keep the two most recent builds
  find "$BUILD_DIR" -maxdepth 1 -type d -name 'staging-*' | sort -V | head -n -2 | xargs -r rm -rf
  find "$BUILD_DIR" -maxdepth 1 -name 'actions-runner-*.tar.gz' | sort -V | head -n -2 | xargs -r rm -f
  log "Build OK: ${staging}"
}

cmd_provision() {
  local count="${1:-$RUNNER_COUNT}" token i failed=0
  [[ "$count" =~ ^[0-9]+$ ]] || die "N must be a number."
  require rsync
  [[ "$RUNNER_USER" == "root" ]] || id -u "$RUNNER_USER" >/dev/null 2>&1 ||
    die "User ${RUNNER_USER} does not exist. Run: $0 install-deps"

  token=""
  for i in $(seq 1 "$count"); do
    local d; d=$(runner_dir_of "$i")
    if { ! is_configured "$d" || [[ "$FORCE" == "1" ]]; } && [[ -z "$token" ]]; then
      token=$(registration_token)
    fi
    if [[ "$FORCE" == "1" ]] && is_configured "$d" && ! wait_until_idle "$d"; then
      warn "$(basename "$d") still busy after ${WAIT_TIMEOUT}s, skipping."
      failed=1; continue
    fi
    provision_one "$d" "${token:-unused}" || failed=1
  done
  return $failed
}

cmd_reprovision() {
  local d token
  d=$(runner_dir_of "${1:-}")
  [[ -d "$d" ]] || die "$(basename "$d") does not exist. Use: $0 provision"
  if is_busy "$d" && [[ "$FORCE" != "1" ]]; then
    wait_until_idle "$d" || die "$(basename "$d") still busy (FORCE=1 to go ahead)."
  fi
  token=$(registration_token)
  FORCE=1 provision_one "$d" "$token"
}

cmd_deregister() {
  local d
  d=$(runner_dir_of "${1:-}")
  [[ -d "$d" ]] || die "$(basename "$d") does not exist."
  if is_busy "$d" && [[ "$FORCE" != "1" ]]; then
    wait_until_idle "$d" || die "$(basename "$d") still busy (FORCE=1 to go ahead)."
  fi
  unregister_one "$d"
  if [[ "$PURGE" == "1" ]]; then
    log "Deleting ${d} and ${d}.bak"
    rm -rf "$d" "${d}.bak" "${d}.bak.new"
  fi
}

cmd_status() {
  local d name gh_status="" busy svc ghs
  command -v gh >/dev/null 2>&1 &&
  gh_status=$(gh api "/orgs/${GH_ORG}/actions/runners?per_page=100" 2>/dev/null |
    jq -r '.runners[] | "\(.name) \(.status)\(if .busy then "/busy" else "" end)"' 2>/dev/null) || gh_status=""

  printf '%-18s %-10s %-10s %-6s %s\n' "RUNNER" "VERSION" "SERVICE" "JOB" "GITHUB"
  for d in $(runner_dirs); do
    name=$(basename "$d")
    svc=$(service_of "$d")
    busy="no"; is_busy "$d" && busy="yes"
    if ! is_configured "$d"; then
      ghs="not configured"
    elif [[ -z "$gh_status" ]]; then
      ghs="-"
    else
      ghs=$(awk -v n="$name" '$1 == n {print $2}' <<< "$gh_status")
      ghs="${ghs:-MISSING -> $0 reprovision ${name#"$RUNNER_PREFIX"}}"
    fi
    printf '%-18s %-10s %-10s %-6s %s\n' "$name" "$(installed_version "$d")" \
      "$(systemctl is-active "$svc" 2>/dev/null || true)" "$busy" "$ghs"
  done
  echo
  local unit result when
  for unit in update clean; do
    result=$(systemctl show "keda-s390x-runners-${unit}.service" -p Result --value 2>/dev/null || true)
    when=$(systemctl show "keda-s390x-runners-${unit}.service" -p ExecMainExitTimestamp --value 2>/dev/null || true)
    [[ -n "$when" ]] || continue
    if [[ "$result" == "success" ]]; then
      echo "Last ${unit}: OK (${when})"
    else
      echo "Last ${unit}: FAILED (${when}) -> journalctl -u keda-s390x-runners-${unit}.service"
    fi
  done
  df -h "$RUNNERS_ROOT" | tail -n1 | awk '{print "Disk " $6 ": " $3 " used of " $2 " (" $5 ")"}'
}

cmd_check() {
  update_ibm_repo
  local ibm upstream d v outdated=0
  ibm=$(ibm_validated_version)
  upstream=$(upstream_latest_version)
  log "Latest actions/runner version:   ${upstream}"
  log "Latest IBM-validated version:    ${ibm}"
  if version_lt "$ibm" "$upstream"; then
    warn "IBM has not validated ${upstream} yet. You can force it with: $0 update ${upstream} (the patch may fail)."
  fi
  for d in $(runner_dirs); do
    v=$(installed_version "$d")
    if [[ "$v" == "$ibm" ]]; then
      log "$(basename "$d"): ${v} (up to date)"
    else
      warn "$(basename "$d"): ${v} -> ${ibm} pending"
      outdated=1
    fi
  done
  return $outdated
}

cmd_deploy() {
  require rsync
  local staging version d svc old since was_active failed=0
  staging=$(latest_staging)
  [[ -n "$staging" && -x "$staging/bin/Runner.Listener" ]] || die "No build found. Run: $0 build"
  version=$("$staging/bin/Runner.Listener" --version)
  log "Deploying ${version} from ${staging}"

  # Rolling: one runner at a time, so the rest keep taking jobs
  for d in $(runner_dirs); do
    is_configured "$d" || continue
    svc=$(service_of "$d")
    old=$(installed_version "$d")
    if [[ "$old" == "$version" && "$FORCE" != "1" ]]; then
      log "$(basename "$d") is already on ${version}, skipping."
      continue
    fi
    if ! wait_until_idle "$d"; then
      warn "$(basename "$d") still busy after ${WAIT_TIMEOUT}s, skipping."
      failed=1; continue
    fi

    log "== $(basename "$d"): ${old} -> ${version}"
    # A runner that was stopped stays stopped after the update
    was_active=0
    if is_active "$d"; then was_active=1; fi
    systemctl stop "$svc"
    if ! backup_runner "$d"; then
      warn "$(basename "$d"): backup failed, not updating it."
      (( was_active )) && systemctl start "$svc"
      failed=1; continue
    fi

    rsync -a \
      --exclude='.runner*' --exclude='.credentials*' --exclude='.env' --exclude='.path' \
      --exclude='.service' --exclude='_work' --exclude='_diag' \
      "$staging"/ "$d"/
    write_env "$d"
    fix_owner "$d"

    if (( ! was_active )); then
      log "$(basename "$d") updated to $(installed_version "$d"); it was stopped, so it is left stopped."
      continue
    fi
    since=$(date '+%F %T')
    systemctl start "$svc"
    if verify_started "$svc" "$since"; then
      log "$(basename "$d") OK: $(installed_version "$d"), listening for jobs."
    else
      warn "$(basename "$d") did not reach 'Listening for Jobs'. Check: journalctl -u $svc"
      failed=1
    fi
  done

  if [[ "$KEEP_BACKUP" == "0" ]]; then
    if (( failed )); then
      warn "Some runners failed: keeping backups for rollback despite KEEP_BACKUP=0."
    else
      cmd_cleanup_backups
    fi
  fi
  return $failed
}

cmd_cleanup_backups() {
  local d b
  for d in $(runner_dirs); do
    for b in "${d}.bak" "${d}.bak.new"; do
      [[ -d "$b" ]] || continue
      log "Removing ${b} ($(du -sh "$b" | cut -f1))"
      rm -rf "$b"
    done
  done
}

cmd_rollback() {
  local d svc bak
  for d in $(runner_dirs); do
    bak="${d}.bak"
    svc=$(service_of "$d")
    [[ -d "$bak" ]] || { warn "$(basename "$d"): no backup found."; continue; }
    log "Restoring $(basename "$d") from ${bak}"
    systemctl stop "$svc"
    # Only touches what the backup covers: bin/, externals/ and top-level files.
    # Excluded dirs (_work, _diag, Go caches...) are protected from --delete.
    rsync -a --delete "${RUNNER_FILTER[@]}" "$bak"/ "$d"/
    fix_owner "$d"
    systemctl start "$svc"
    log "$(basename "$d"): $(installed_version "$d")"
  done
}

cmd_stop() {
  local -a dirs
  mapfile -t dirs < <(select_runners "${1:-}")
  (( ${#dirs[@]} )) || die "No runner matches '${1:-}'."
  stop_when_idle "${dirs[@]}"
}

cmd_start() {
  local d svc since failed=0
  local -a dirs started=()
  mapfile -t dirs < <(select_runners "${1:-}")
  (( ${#dirs[@]} )) || die "No runner matches '${1:-}'."
  since=$(date '+%F %T')
  for d in "${dirs[@]}"; do
    is_configured "$d" || { warn "$(basename "$d") is not configured, skipping."; continue; }
    if is_active "$d"; then
      log "$(basename "$d") is already running."
      continue
    fi
    log "Starting $(basename "$d")"
    systemctl start "$(service_of "$d")"
    started+=("$d")
  done
  # Start all first, then verify, so we don't wait up to 60s per runner sequentially
  for d in ${started[@]+"${started[@]}"}; do
    svc=$(service_of "$d")
    if verify_started "$svc" "$since"; then
      log "$(basename "$d") OK: listening for jobs."
    else
      warn "$(basename "$d") did not reach 'Listening for Jobs'. Check: journalctl -u ${svc}"
      failed=1
    fi
  done
  return $failed
}

cmd_restart() {
  cmd_stop "${1:-}" || warn "Some runners could not be stopped; they will be left running."
  cmd_start "${1:-}"
}

cmd_clean() {
  local filter="${1:-}" d before
  local -a dirs was_active=()
  mapfile -t dirs < <(select_runners "$filter")
  (( ${#dirs[@]} )) || die "No runner matches '${filter}'."
  before=$(df -h --output=used "$RUNNERS_ROOT" | tail -n1 | tr -d ' ')

  for d in "${dirs[@]}"; do is_active "$d" && was_active+=("$d"); done
  stop_when_idle "${dirs[@]}" || warn "Busy runners are skipped."

  for d in "${dirs[@]}"; do
    if is_active "$d"; then continue; fi
    log "Cleaning $(basename "$d")"
    # _work is recreated on the next job; HOME caches are rebuilt on demand
    find "$d/_work" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    rm -rf "$d/.cache" "$d/go" "$d/.npm" "$d/.nuget"
    find "$d/_diag" -type f -mtime "+${DIAG_RETENTION_DAYS}" -delete 2>/dev/null || true
  done

  # Shared state: only when cleaning every runner
  if [[ -z "$filter" ]]; then
    if [[ -n "$GO_CACHE_DIR" && -d "$GO_CACHE_DIR" ]]; then
      log "Cleaning Go caches in ${GO_CACHE_DIR}"
      find "$GO_CACHE_DIR" -mindepth 3 -maxdepth 3 -exec rm -rf {} + 2>/dev/null || true
    fi
    if command -v docker >/dev/null 2>&1; then
      log "Pruning Docker (containers, images, volumes, build cache not in use)"
      docker system prune -af --volumes || warn "docker system prune failed."
      docker volume prune -af || true
      docker builder prune -af || true
    fi
    journalctl --vacuum-time=14d >/dev/null 2>&1 || true
  fi

  for d in ${was_active[@]+"${was_active[@]}"}; do
    is_active "$d" || systemctl start "$(service_of "$d")"
  done
  log "Disk used on ${RUNNERS_ROOT}: ${before} -> $(df -h --output=used "$RUNNERS_ROOT" | tail -n1 | tr -d ' ')"
}

cmd_install_timers() {
  local self
  self=$(readlink -f "$0")
  if [[ "$self" != "$INSTALL_PATH" ]]; then
    install -m 0755 "$self" "$INSTALL_PATH"
    log "Installed ${INSTALL_PATH}"
  fi

  cat > /etc/systemd/system/keda-s390x-runners-update.service <<EOF
[Unit]
Description=Update the kedacore s390x GitHub Actions runners
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=${INSTALL_PATH} update
EOF
  cat > /etc/systemd/system/keda-s390x-runners-update.timer <<EOF
[Unit]
Description=Daily update of the kedacore s390x runners

[Timer]
OnCalendar=*-*-* 03:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  cat > /etc/systemd/system/keda-s390x-runners-clean.service <<EOF
[Unit]
Description=Clean the kedacore s390x GitHub Actions runners
After=docker.service

[Service]
Type=oneshot
Environment=HOME=/root
ExecStart=${INSTALL_PATH} clean
EOF
  cat > /etc/systemd/system/keda-s390x-runners-clean.timer <<EOF
[Unit]
Description=Weekly cleanup of the kedacore s390x runners

[Timer]
OnCalendar=Sun *-*-* 02:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now keda-s390x-runners-update.timer keda-s390x-runners-clean.timer
  systemctl list-timers 'keda-s390x-runners-*' --no-pager
}

cmd_update() {
  local version="${1:-}"
  if [[ -z "$version" && "$FORCE" != "1" ]] && cmd_check; then
    log "All runners are up to date."
    return 0
  fi
  cmd_build "$version"
  cmd_deploy
  cmd_status
}

cmd_bootstrap() {
  # The registration token is asked after the build: it is only valid for 1 hour
  cmd_install_deps
  cmd_build
  cmd_provision
  cmd_install_timers
  cmd_status
}

# ----------------------------------------------------------------------------
cmd="${1:-}"
case "$cmd" in
  ""|-h|--help|help) usage; exit 0 ;;
esac
case "$cmd" in
  status) ;;  # read-only: no root, no lock, no log file
  *)
    [[ $EUID -eq 0 ]] || die "Run as root (sudo $0 $*)."
    setup_logging "$cmd"; take_lock ;;
esac

case "$cmd" in
  bootstrap)       cmd_bootstrap ;;
  install-deps)    cmd_install_deps ;;
  build)           cmd_build "${2:-}" ;;
  provision)       cmd_provision "${2:-}" ;;
  reprovision)     cmd_reprovision "${2:-}" ;;
  deregister)      cmd_deregister "${2:-}" ;;
  check)           cmd_check ;;
  deploy)          cmd_deploy ;;
  update)          cmd_update "${2:-}" ;;
  rollback)        cmd_rollback ;;
  start)           cmd_start "${2:-}" ;;
  stop)            cmd_stop "${2:-}" ;;
  restart)         cmd_restart "${2:-}" ;;
  status)          cmd_status ;;
  clean)           cmd_clean "${2:-}" ;;
  cleanup-backups) cmd_cleanup_backups ;;
  install-timers)  cmd_install_timers ;;
  *)               usage; exit 1 ;;
esac
[[ -n "${LOG_FILE:-}" ]] && log "Full log at ${LOG_FILE}"
exit 0
