#!/usr/bin/env bash
set -u
set -o pipefail

# ==============================================================================
# CONFIGURATION
# ==============================================================================

# --- SCHEDULE TRIGGERS ---
# Run automatically on a recurring schedule? (true/false)
ENABLE_DAILY_SCHEDULE=true
# systemd OnCalendar format. "*-*-* *:00:00" = every hour, on the hour.
DAILY_SCHEDULE_TIME="*-*-* *:00:00"

# Run automatically when you log in / start the computer? (true/false)
ENABLE_STARTUP_RUN=false
STARTUP_DELAY_MINUTES=3

# --- RETRY / GIVE-UP ---
# Attempts per job (waits for network between tries), then gives up until next run.
MAX_ATTEMPTS=3
# Hard cap on whole run so it never overlaps the next hourly run.
MAX_RUNTIME_MIN=50

# --- NOTIFICATIONS ---
# Offline / asleep / shutting down is normal: skip quietly, retry next run.
# Only speak up if nothing has succeeded for this many hours.
STALE_HOURS=48
# The same alert is shown at most once per this many hours.
RENOTIFY_HOURS=24

# --- DESTINATION ---
# Top-level Google Drive folder is PER MACHINE, stored in driveBackup.dest next to
# this script (gitignored, never auto-updated); it lives under gdrive:$DRIVE_PARENT/. If missing: uses the one Drive
# folder named "<hostname> - ...", else asks (terminal or desktop popup), else skips.
DEST_NAME=""
# Drive folder holding every machine's backup folder.
DRIVE_PARENT="PCBACKUPs"
DEST_ROOT=""

# --- BACKUP FOLDERS ---
# Whitelist/blacklist lives in driveBackup.conf (next to this script).

# ==============================================================================
# SCRIPT LOGIC (Do not edit below unless modifying core behavior)
# ==============================================================================

SCRIPT_PATH=$(readlink -f "$0")
BACKUP_DIR=$(dirname "$SCRIPT_PATH")
LOG_FILE="$BACKUP_DIR/driveBackup.log"
CONF_FILE="$BACKUP_DIR/driveBackup.conf"
DEST_FILE="$BACKUP_DIR/driveBackup.dest"
LOCK_FILE="/tmp/driveBackup.lock"
SYSTEMD_DIR="$HOME/.config/systemd/user"
PID_FILE="/tmp/driveBackup.pid"
STATE_FILE="/tmp/driveBackup.state"
PROGRESS_FILE="/tmp/driveBackup.progress"
RUN_OUT="/tmp/driveBackup.out"
STATE_DIR="$HOME/.local/state/driveBackup"
# Exit code for "already handled", so systemd doesn't add its own failure alert.
EXIT_HANDLED=75
DEADLINE=0

ERRORS=0
FAILED_JOBS=()
SKIP_REASON=""

say() {
  echo "$1"
}

notify() {
  local title="$1"
  local msg="$2"
  # Works from systemd (no session env) on KDE Plasma / Cinnamon / GNOME, X11 or Wayland.
  export DISPLAY="${DISPLAY:-:0}"
  export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}"
  if command -v notify-send >/dev/null; then
    notify-send "$title" "$msg" -i drive-harddisk -t 5000 || true
  elif command -v kdialog >/dev/null; then
    kdialog --passivepopup "$msg" 8 --title "$title" || true
  fi
}

# True if the file is missing or older than $2 hours.
older_than() {
  [[ ! -f "$1" ]] || (( $(date +%s) - $(stat -c %Y "$1") >= $2 * 3600 ))
}

# notify, but not again for the same key within RENOTIFY_HOURS (cleared on success).
alert() {
  local stamp="$STATE_DIR/alert-$1"
  older_than "$stamp" "$RENOTIFY_HOURS" || return 0
  mkdir -p "$STATE_DIR" && touch "$stamp"
  notify "⚠️ Google Drive Backup" "$2"
}

# Temporary condition: log it, stay quiet unless backups have been failing for long.
log_skip() {
  echo "$(date '+%Y-%m-%d %H:%M:%S'): SKIP: $1, will retry next run" >> "$LOG_FILE"
  say "Skipped: $1. Will retry next run."
  mkdir -p "$STATE_DIR"
  [[ -f "$STATE_DIR/last-ok" ]] || touch "$STATE_DIR/last-ok"
  if older_than "$STATE_DIR/last-ok" "$STALE_HOURS"; then
    alert stale "No successful backup in over $STALE_HOURS hours. Latest reason: $1."
  fi
}

# Did this rclone stderr file fail because of the connection?
network_error() {
  grep -qiE 'dial tcp|dial udp|no such host|server misbehaving|network is (unreachable|down)|no route to host|connection (reset|refused|timed out)|i/o timeout|TLS handshake timeout|context deadline exceeded|unexpected EOF|broken pipe|connection abort' "$1"
}

# ------------------------------------------------------------------------------
# Environment detection + prerequisites
# Only prompts (y/N) to install missing software, and only when run from a
# terminal. Under systemd (no TTY) it never asks; it just logs and carries on.
# ------------------------------------------------------------------------------
detect_desktop() {
  local de="${XDG_CURRENT_DESKTOP:-${DESKTOP_SESSION:-unknown}}"
  case "${de,,}" in
    *kde*|*plasma*) DESKTOP="KDE" ;;
    *cinnamon*)     DESKTOP="Cinnamon" ;;
    *gnome*)        DESKTOP="GNOME" ;;
    *)              DESKTOP="$de" ;;
  esac
}

detect_pkg_manager() {
  if   command -v apt-get >/dev/null; then PKG_MGR=apt
  elif command -v dnf     >/dev/null; then PKG_MGR=dnf
  elif command -v pacman  >/dev/null; then PKG_MGR=pacman
  elif command -v zypper  >/dev/null; then PKG_MGR=zypper
  else PKG_MGR=""
  fi
}

# Map a command to the package that provides it for the detected package manager.
pkg_for() {
  case "$PKG_MGR:$1" in
    apt:rclone|dnf:rclone|pacman:rclone|zypper:rclone) echo rclone ;;
    apt:notify-send)    echo libnotify-bin ;;
    dnf:notify-send|zypper:notify-send) echo libnotify ;;
    pacman:notify-send) echo libnotify ;;
    apt:ping)           echo iputils-ping ;;
    dnf:ping|pacman:ping|zypper:ping) echo iputils ;;
    *:flock)            echo util-linux ;;
    *) echo "" ;;
  esac
}

install_pkgs() {
  case "$PKG_MGR" in
    apt)    sudo apt-get install -y "$@" ;;
    dnf)    sudo dnf install -y "$@" ;;
    pacman) sudo pacman -S --needed --noconfirm "$@" ;;
    zypper) sudo zypper install -y "$@" ;;
  esac
}

choose_dest() {
  local ans yn matches
  [[ -s "$DEST_FILE" ]] && DEST_NAME=$(head -n1 "$DEST_FILE")
  wait_for_network || { log_skip "no network"; exit 0; }
  if [[ -z "$DEST_NAME" ]]; then
    matches=$(rclone lsf --dirs-only "gdrive:$DRIVE_PARENT" 2>/dev/null | grep -i "^$(hostname) - " | sed 's|/$||')
    if [[ -n "$matches" && $(wc -l <<< "$matches") -eq 1 ]]; then
      DEST_NAME="$matches"
      echo "$DEST_NAME" > "$DEST_FILE"
      say "Drive folder auto-detected from hostname: $DEST_NAME"
    fi
  fi
  if [[ -t 0 ]]; then
    [[ -n "$DEST_NAME" ]] && { echo "This machine's Drive folder: \"$DEST_NAME\""; read -r -p "Is this correct? [Y/n] " ans; }
    if [[ -z "$DEST_NAME" || "$ans" =~ ^[Nn] ]]; then
      while true; do
        read -r -p "Drive folder name for THIS machine: " ans
        [[ -n "$ans" ]] || { echo "Empty name."; continue; }
        if rclone lsf --dirs-only "gdrive:$DRIVE_PARENT" 2>/dev/null | grep -qxF "$ans/"; then
          echo "Folder exists in Drive."
          break
        fi
        echo "'$ans' does not exist in Drive yet."
        read -r -p "Typed correctly? Create it \"$ans\"? [y/N] " yn
        if [[ "$yn" =~ ^[Yy]$ ]]; then
          rclone mkdir "gdrive:$DRIVE_PARENT/$ans" || { echo "Could not create folder."; exit 1; }
          break
        fi
      done
      DEST_NAME="$ans"
      echo "$DEST_NAME" > "$DEST_FILE"
    fi
  fi
  # No terminal (timer/startup): ask with a desktop popup instead.
  if [[ -z "$DEST_NAME" && ! -t 0 ]]; then
    export DISPLAY="${DISPLAY:-:0}"
    export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}"
    local q="Google Drive Backup: name of the Drive folder for THIS machine (created if missing):"
    local def; def="$(hostname) - Desktop"
    if command -v kdialog >/dev/null; then ans=$(timeout 900 kdialog --title "Google Drive Backup" --inputbox "$q" "$def" 2>/dev/null)
    elif command -v zenity >/dev/null; then ans=$(timeout 900 zenity --entry --title "Google Drive Backup" --text "$q" --entry-text "$def" 2>/dev/null)
    fi
    if [[ -n "${ans:-}" ]]; then
      rclone lsf --dirs-only "gdrive:$DRIVE_PARENT" 2>/dev/null | grep -qxF "$ans/" || rclone mkdir "gdrive:$DRIVE_PARENT/$ans" || exit 1
      DEST_NAME="$ans"
      echo "$DEST_NAME" > "$DEST_FILE"
    fi
  fi
  if [[ -z "$DEST_NAME" ]]; then
    log_error "no Drive folder set for this machine ($DEST_FILE)"
    alert no-dest "No Drive folder set for this machine. Run driveBackup.sh in a terminal."
    exit "$EXIT_HANDLED"
  fi
  DEST_ROOT="gdrive:$DRIVE_PARENT/$DEST_NAME"
  # Never silently start a fresh full upload if the folder was moved/renamed.
  # Only "missing" if Drive actually answered and the folder isn't in the list.
  local listing err rc
  err=$(mktemp)
  listing=$(rclone lsf --dirs-only "gdrive:$DRIVE_PARENT" 2>"$err"); rc=$?
  if (( rc != 0 && rc != 3 )); then
    if grep -q invalid_grant "$err"; then
      log_error "Google Drive login expired"
      alert auth "Google Drive login expired. Run: rclone config reconnect gdrive:"
      rm -f "$err"; exit "$EXIT_HANDLED"
    fi
    if network_error "$err"; then
      log_skip "Drive unreachable"
      rm -f "$err"; exit 0
    fi
    log_error "cannot list Drive (rclone rc=$rc): $(tail -n 1 "$err")"
    alert list "Can't read Google Drive. See driveBackup.log."
    rm -f "$err"; exit "$EXIT_HANDLED"
  fi
  rm -f "$err"
  if ! grep -qxF "$DEST_NAME/" <<< "$listing"; then
    log_error "Drive folder missing: $DEST_ROOT"
    alert dest-missing "Drive folder missing: $DRIVE_PARENT/$DEST_NAME. Fix $DEST_FILE or Drive."
    exit "$EXIT_HANDLED"
  fi
}

check_prereqs() {
  detect_desktop
  detect_pkg_manager
  say "System: ${DESKTOP} desktop, package manager: ${PKG_MGR:-none}"

  local missing=() pkgs=() cmd pkg
  for cmd in rclone flock ping systemctl; do
    command -v "$cmd" >/dev/null || missing+=("$cmd")
  done
  # notify-send is optional (notifications only); kdialog also counts on KDE.
  if ! command -v notify-send >/dev/null && ! command -v kdialog >/dev/null; then
    missing+=("notify-send")
  fi

  if (( ${#missing[@]} > 0 )); then
    for cmd in "${missing[@]}"; do
      pkg=$(pkg_for "$cmd")
      [[ -n "$pkg" ]] && pkgs+=("$pkg")
    done
    say "Missing: ${missing[*]}"
    if [[ -t 0 && -n "$PKG_MGR" && ${#pkgs[@]} -gt 0 ]]; then
      read -r -p "Install ${pkgs[*]} with $PKG_MGR now? [y/N] " ans
      if [[ "$ans" =~ ^[Yy]$ ]]; then
        install_pkgs "${pkgs[@]}" || say "Install failed."
      fi
    else
      log_error "missing prerequisites: ${missing[*]} (run script from a terminal to install)"
    fi
    # Only rclone, flock, systemctl are fatal; ping/notify degrade gracefully.
    for cmd in rclone flock; do
      command -v "$cmd" >/dev/null || { say "Cannot continue without $cmd."; exit 1; }
    done
  fi

  # rclone remote "gdrive" must exist (one-time browser login).
  if ! rclone listremotes 2>/dev/null | grep -q '^gdrive:$'; then
    log_error "rclone remote 'gdrive' not configured"
    if [[ -t 0 ]]; then
      say "rclone remote 'gdrive' is not set up."
      read -r -p "Run 'rclone config' now? (create a Google Drive remote named gdrive) [y/N] " ans
      [[ "$ans" =~ ^[Yy]$ ]] && rclone config
      rclone listremotes 2>/dev/null | grep -q '^gdrive:$' || exit 1
    else
      alert no-remote "rclone remote 'gdrive' not configured. Run the script in a terminal."
      exit "$EXIT_HANDLED"
    fi
  fi
}

log_ok() {
  echo "$(date '+%Y-%m-%d %H:%M:%S'): OK: backup completed" >> "$LOG_FILE"
}

log_error() {
  echo "$(date '+%Y-%m-%d %H:%M:%S'): ERROR: $1" >> "$LOG_FILE"
}

install_triggers() {
  mkdir -p "$SYSTEMD_DIR"
  
  rm -f "$HOME/.config/autostart/google-drive-backup.desktop"
  rm -f "$HOME/.config/autostart/drive-backup.desktop"

  # Auto-update: on login/startup, git pull this repo if a new version exists.
  cat > "$SYSTEMD_DIR/google-drive-backup-update.service" <<EOF
[Unit]
Description=Google Drive Backup auto-update (git pull on startup)

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$SCRIPT_PATH" --update

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  systemctl --user enable google-drive-backup-update.service >/dev/null 2>&1 || true

  local service_file="$SYSTEMD_DIR/google-drive-backup.service"
  local timer_file="$SYSTEMD_DIR/google-drive-backup.timer"

  # 1. Update Service File
  cat > "$service_file" <<EOF
[Unit]
Description=Google Drive Backup Service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$SCRIPT_PATH"
# 75 = script already handled it, 143 = stopped by shutdown/logout/-x.
SuccessExitStatus=$EXIT_HANDLED 143
# Notify if the run dies for any reason (crash, script moved, killed).
Environment=DISPLAY=:0
ExecStopPost=/bin/sh -c '[ "\$\$SERVICE_RESULT" = success ] || notify-send -i drive-harddisk "⚠️ Google Drive Backup" "Backup service failed (\$\$SERVICE_RESULT). journalctl --user -u google-drive-backup"'
EOF

  # 2. Update Timer File based on variables
  if [[ "$ENABLE_DAILY_SCHEDULE" == "false" ]] && [[ "$ENABLE_STARTUP_RUN" == "false" ]]; then
    systemctl --user disable --now google-drive-backup.timer >/dev/null 2>&1 || true
    say "All automated schedules disabled."
    return 0
  fi

  cat > "$timer_file" <<EOF
[Unit]
Description=Run Google Drive backup triggers

[Timer]
Persistent=true
EOF

  if [[ "$ENABLE_DAILY_SCHEDULE" == "true" ]]; then
    echo "OnCalendar=$DAILY_SCHEDULE_TIME" >> "$timer_file"
  fi

  if [[ "$ENABLE_STARTUP_RUN" == "true" ]]; then
    echo "OnStartupSec=${STARTUP_DELAY_MINUTES}m" >> "$timer_file"
  fi

  cat >> "$timer_file" <<EOF

[Install]
WantedBy=timers.target
EOF

  systemctl --user daemon-reload >/dev/null 2>&1 || true
  systemctl --user enable --now google-drive-backup.timer >/dev/null 2>&1 || true
}

wait_for_network() {
  command -v ping >/dev/null || return 0   # can't tell, let rclone find out
  for _ in $(seq 1 15); do
    if ping -c 1 -W 2 google.com >/dev/null 2>&1; then
      return 0
    fi
    sleep 4
  done
  return 1
}

trim() {
    local var="$*"
    var="${var#"${var%%[![:space:]]*}"}"
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "$var"
}

# Parse driveBackup.conf into BACKUP_JOBS ("name|src|dest|excludes").
load_conf() {
  BACKUP_JOBS=()
  [[ -f "$CONF_FILE" ]] || { say "Missing config: $CONF_FILE"; log_error "missing config: $CONF_FILE"; exit 1; }
  local -a inc_src=() inc_dst=() ex_paths=() ex_globs=()
  local line op rest src dst i
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"; line=$(trim "$line")
    [[ -z "$line" ]] && continue
    op="${line:0:1}"; rest=$(trim "${line:1}")
    rest="${rest/#\~/$HOME}"
    case "$op" in
      +) if [[ "$rest" == *"->"* ]]; then
           src=$(trim "${rest%%->*}"); dst=$(trim "${rest#*->}")
         else src="$rest"; dst=$(basename "$rest"); fi
         src="${src/#\~/$HOME}"; src="${src%/}"
         # Same Drive subfolder listed twice = alternatives: first existing folder wins.
         for i in "${!inc_dst[@]}"; do
           [[ "${inc_dst[$i]}" == "$dst" ]] || continue
           [[ ! -d "${inc_src[$i]}" && -d "$src" ]] && inc_src[$i]="$src"
           continue 2
         done
         inc_src+=("$src"); inc_dst+=("$dst") ;;
      -) if [[ "$rest" == /* ]]; then ex_paths+=("${rest%/}"); else ex_globs+=("$rest"); fi ;;
      *) say "Bad config line: $line"; log_error "bad config line: $line" ;;
    esac
  done < "$CONF_FILE"
  local x ex
  for i in "${!inc_src[@]}"; do
    ex=""
    for x in "${ex_paths[@]}"; do
      [[ "$x" == "${inc_src[$i]}"/* ]] && ex+="/${x#"${inc_src[$i]}"/}/**,"
    done
    for x in "${ex_globs[@]}"; do ex+="$x,"; done
    BACKUP_JOBS+=("$(basename "${inc_src[$i]}") | ${inc_src[$i]} | ${inc_dst[$i]} | ${ex%,}")
  done
}

execute_sync() {
  local name="$1"
  local source="$2"
  local dest="$DEST_ROOT/$3"
  local raw_excludes="$4"

  local err_file
  err_file="$(mktemp)"

  local exclude_args=()
  if [[ -n "$raw_excludes" ]]; then
    IFS=',' read -ra excl_arr <<< "$raw_excludes"
    for e in "${excl_arr[@]}"; do
      exclude_args+=(--exclude "$(trim "$e")")
    done
  fi

  if [[ ! -d "$source" ]]; then
    say "Missing, skipped: $name"
    log_error "missing folder: $name | $source"
    ERRORS=$((ERRORS + 1))
    FAILED_JOBS+=("$name (folder missing)")
    rm -f "$err_file"
    return 0
  fi

  say "Syncing: $name -> $dest"

  [[ -n "$SKIP_REASON" ]] && { rm -f "$err_file"; return 0; }

  # Retry loop: completed files are skipped on each retry (resume at file level;
  # in-flight chunks retry inside rclone). Gives up on time cap / auth / attempts.
  local attempt rc=1 remaining
  for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
    remaining=$(( DEADLINE - $(date +%s) ))
    if (( remaining < 60 )); then
      say "Time cap reached, giving up: $name"
      echo "time cap reached" > "$err_file"
      rc=10
      break
    fi
    echo "$name (attempt $attempt/$MAX_ATTEMPTS)" > "$STATE_FILE"
    if ! wait_for_network; then
      say "No network (attempt $attempt/$MAX_ATTEMPTS)"
      echo "no network" > "$err_file"
      SKIP_REASON="no network"
      rc=1
      break
    fi

    rclone sync "$source" "$dest" \
      "${exclude_args[@]}" \
      --create-empty-src-dirs \
      --fast-list \
      --transfers=4 \
      --checkers=8 \
      --tpslimit=8 \
      --tpslimit-burst=4 \
      --drive-chunk-size=16M \
      --retries=3 \
      --retries-sleep=20s \
      --low-level-retries=20 \
      --timeout=60s \
      --contimeout=30s \
      --max-duration "${remaining}s" \
      --stats=5s --stats-one-line --stats-log-level NOTICE \
      --log-level NOTICE \
      2> >(tee "$err_file" "$PROGRESS_FILE" >&2) &
    wait $!
    rc=$?
    (( rc == 0 )) && break
    say "Attempt $attempt/$MAX_ATTEMPTS failed (rc=$rc)"
    grep -q invalid_grant "$err_file" 2>/dev/null && { say "Auth expired, not retrying."; break; }
    (( rc == 10 )) && break
    sleep 5
  done

  # Out of time (big upload, or slept mid-run) or connection dropped: not an error.
  if (( rc != 0 )) && [[ -z "$SKIP_REASON" ]] && ! grep -q invalid_grant "$err_file"; then
    if (( rc == 10 )); then SKIP_REASON="time cap reached during $name"
    elif network_error "$err_file"; then SKIP_REASON="connection lost during $name"
    fi
  fi

  if (( rc == 0 )); then
    say "OK: $name"
  elif [[ -n "$SKIP_REASON" ]]; then
    say "Interrupted: $name"
  else
    say "FAILED: $name"
    log_error "failed syncing: $name ($source -> $dest)"
    grep -v 'ETA' "$err_file" | sed 's/^/    /' >> "$LOG_FILE"
    ERRORS=$((ERRORS + 1))
    FAILED_JOBS+=("$name")
  fi

  rm -f "$err_file"
}

main() {
  chmod +x "$SCRIPT_PATH" 2>/dev/null || true

  # Pick up new versions every run (laptops rarely reboot), then restart on them.
  if [[ -z "${DRIVEBACKUP_UPDATED:-}" ]]; then
    cmd_update
    DRIVEBACKUP_UPDATED=1 exec bash "$SCRIPT_PATH" --run
  fi

  check_prereqs
  load_conf
  choose_dest

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    say "Backup already running. Exiting."
    exit 0
  fi

  install_triggers

  DEADLINE=$(( $(date +%s) + MAX_RUNTIME_MIN * 60 ))
  echo $$ > "$PID_FILE"
  : > "$PROGRESS_FILE"
  trap 'pkill -TERM -P $$ 2>/dev/null; rm -f "$PID_FILE" "$STATE_FILE"' EXIT
  trap 'exit 143' TERM INT

  say "Google Drive backup started. Logging to: $LOG_FILE"

  for job in "${BACKUP_JOBS[@]}"; do
    IFS='|' read -r raw_name raw_src raw_dest raw_excludes <<< "$job"
    execute_sync "$(trim "$raw_name")" "$(trim "$raw_src")" "$(trim "$raw_dest")" "$(trim "$raw_excludes")"
  done

  if [[ -n "$SKIP_REASON" && "$ERRORS" -eq 0 ]]; then
    log_skip "$SKIP_REASON"
  elif [[ "$ERRORS" -eq 0 ]]; then
    say "Backup finished successfully."
    log_ok
    mkdir -p "$STATE_DIR" && rm -f "$STATE_DIR"/alert-* && touch "$STATE_DIR/last-ok"
  else
    say "Backup finished with $ERRORS error(s). See: $LOG_FILE"
    local failed_list
    failed_list=$(printf '%s\n' "${FAILED_JOBS[@]}")
    alert "jobs-$(cksum <<< "$failed_list" | cut -d' ' -f1)" "$ERRORS error(s):
$failed_list"
  fi
}

cmd_update() {
  local repo; repo=$(git -C "$BACKUP_DIR" rev-parse --show-toplevel 2>/dev/null) || { say "Not a git checkout, skip update."; return 0; }
  wait_for_network || return 0
  GIT_TERMINAL_PROMPT=0 timeout 60 git -C "$repo" fetch -q || { say "Update check failed, continuing."; return 0; }
  local cur new; cur=$(git -C "$repo" rev-parse HEAD); new=$(git -C "$repo" rev-parse '@{u}' 2>/dev/null) || return 0
  git -C "$repo" merge-base --is-ancestor "$new" "$cur" && { say "Up to date."; return 0; }
  if git -C "$repo" pull -q --ff-only --autostash; then
    echo "$(date '+%Y-%m-%d %H:%M:%S'): UPDATED: ${cur:0:7} -> ${new:0:7}" >> "$LOG_FILE"
    say "Updated ${cur:0:7} -> ${new:0:7}"
    install_triggers   # pick up any unit changes from the new version
  else
    log_error "update: git pull failed (local changes or diverged)"
    alert update "Auto-update failed: git pull in $repo. Fix manually."
    return 1
  fi
}

# Restore Drive -> this machine. Only uses `rclone copy` with Drive as the source:
# nothing on Drive changes. Local files that differ are replaced by the Drive
# version; local-only files are kept.
cmd_pull() {
  check_prereqs
  load_conf
  choose_dest

  exec 9>"$LOCK_FILE"
  flock -n 9 || { say "Backup already running, stop it first (-x)."; exit 1; }

  # A backup of a half-restored machine would delete the rest from Drive.
  systemctl --user disable --now google-drive-backup.timer >/dev/null 2>&1 || true

  local job raw_name raw_src raw_dest raw_excludes src remote e failed=0
  for job in "${BACKUP_JOBS[@]}"; do
    IFS='|' read -r raw_name raw_src raw_dest raw_excludes <<< "$job"
    src=$(trim "$raw_src")
    remote="$DEST_ROOT/$(trim "$raw_dest")"
    local exclude_args=() excl_arr=()
    IFS=',' read -ra excl_arr <<< "$(trim "$raw_excludes")"
    for e in "${excl_arr[@]}"; do exclude_args+=(--exclude "$(trim "$e")"); done

    rclone lsf --max-depth 1 "$remote" >/dev/null 2>&1
    (( $? == 3 )) && { say "Not on Drive, skipped: $remote"; continue; }

    say "Pulling: $remote -> $src"
    rclone copy "$remote" "$src" "${exclude_args[@]}" \
      --create-empty-src-dirs --fast-list \
      --transfers=4 --checkers=8 --tpslimit=8 --retries=3 --low-level-retries=20 \
      --progress || { say "FAILED: $remote"; log_error "pull failed: $remote -> $src"; failed=$((failed + 1)); }
  done

  if (( failed == 0 )); then
    say "Pull finished. Hourly backup is OFF; once your files look right, turn it on with: $SCRIPT_PATH -i"
  else
    say "Pull had $failed failure(s), run --pull again. Don't run a backup until it's clean."
    return 1
  fi
}

is_running() { ! ( flock -n 8 ) 8>"$LOCK_FILE"; }

cmd_status() {
  if is_running; then
    echo "RUNNING pid=$(cat "$PID_FILE" 2>/dev/null || echo ?)"
    echo "job:      $(cat "$STATE_FILE" 2>/dev/null)"
    echo "progress: $(tail -n 1 "$PROGRESS_FILE" 2>/dev/null | cut -c1-140)"
  else
    echo "IDLE"
  fi
  echo "timer:    $(systemctl --user list-timers google-drive-backup.timer --no-legend 2>/dev/null | awk '{print $1,$2,$3}')"
  echo "last log:"
  tail -n 3 "$LOG_FILE" 2>/dev/null | cut -c1-160 | sed 's/^/  /'
}

cmd_start() {
  if is_running; then echo "already running"; cmd_status; return 0; fi
  setsid nohup "$SCRIPT_PATH" --run > "$RUN_OUT" 2>&1 < /dev/null &
  sleep 1
  cmd_status
}

cmd_stop() {
  if ! is_running; then echo "not running"; return 0; fi
  local pid; pid=$(cat "$PID_FILE" 2>/dev/null)
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid"
  else
    for p in $(pgrep -f "$SCRIPT_PATH"); do [[ "$p" != "$$" ]] && kill -TERM "$p"; done
    pkill -TERM -f 'rclone sync' 2>/dev/null
  fi
  sleep 1
  is_running && echo "still running?" || echo "stopped"
}

cmd_progress() {
  while true; do
    clear; cmd_status
    is_running || break
    sleep 2
  done
}

cmd_help() {
  cat <<EOF
Usage: $(basename "$0") [option]
  (none), -r, --run    run backup now, foreground (systemd uses this)
  --pull               restore Drive -> this machine (Drive wins conflicts, turns timer off)
  -s, --start          start in background
  -x, --stop           stop running backup
  -t, --status         running? current job, progress line, timer, last log
  -u, --update         git pull new version if any (every run + on login)
  -i, --install        (re)install hourly systemd timer only
  -p, --progress       live status, refreshes every 2s (ctrl-c to exit)
  -l, --log            follow log file
  -h, --help           this help

Files: log=$LOG_FILE  stdout=$RUN_OUT
Gives up after $MAX_ATTEMPTS attempts/job or ${MAX_RUNTIME_MIN}min total; next hourly timer retries.
EOF
}

case "${1:-}" in
  ""|-r|--run)      main ;;
  --pull)           cmd_pull ;;
  -s|--start)       cmd_start ;;
  -x|--stop)        cmd_stop ;;
  -t|--status)      cmd_status ;;
  -p|--progress)    cmd_progress ;;
  -u|--update)      cmd_update ;;
  -i|--install)     install_triggers; echo "timer installed -> $SCRIPT_PATH" ;;
  -l|--log)         tail -n 20 -f "$LOG_FILE" ;;
  -h|--help)        cmd_help ;;
  *)                echo "unknown option: $1"; cmd_help; exit 1 ;;
esac
