#!/usr/bin/env bash
#
# rsyncd-temp.sh - start a temporary, USER-LEVEL rsync daemon, open its port
# in ufw, wait for a key press, then tear everything down again.
#
# Run it as a normal user (NOT with sudo). sudo is only used for the ufw
# commands (add rule / delete rule). The rsync daemon itself, its config,
# log and secrets file all run as / belong to your user.
#
# The actual rsync transfer is done by you, from another machine/terminal,
# while this script is waiting.
#
# What it creates (all removed on exit, error, or Ctrl+C):
#   - a private temp dir with rsyncd.conf, log and a secrets file
#   - one rsync daemon process started by this script
#   - one ufw allow rule (only if this script added it)
# What it never touches:
#   - the rsync package/binary, /etc/rsyncd.conf, any systemd unit
#
# Usage:
#   ./rsyncd-temp.sh [options] DIRECTORY
#
# Options:
#   -p PORT     TCP port to listen on            (default: 8730, must be >1024)
#   -m MODULE   rsync module name                (default: share)
#   -s SOURCE   only allow this IP/CIDR in ufw   (default: any)
#   -a USER     login name for the daemon        (default: backup)
#   -P FILE     read the password from FILE      (default: random password)
#   -w          make the module writable         (default: read-only)
#   -h          show this help
#
# Without -P, a random password is generated and printed on start.
# With -P, the first line of FILE is used as the password (it is not printed,
# and FILE itself is never modified or deleted).
#
# Notes:
#   - Ports below 1024 (incl. rsync's standard 873) need root, so they are
#     rejected in user mode.
#   - The daemon runs as you, so it can only read (or, with -w, write) what
#     your user can read/write.
#
# Example:
#   ./rsyncd-temp.sh -s 192.168.1.0/24 ~/data
#   # then, from the other machine:
#   rsync -av --port=8730 rsync://backup@SERVER_IP/share/ ./local-copy/

set -Eeuo pipefail

# ---------- defaults ----------
PORT=8730
MODULE="share"
SOURCE="any"
WRITABLE=false
AUTH_USER="backup"
PASSWORD_FILE=""

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }
log()   { printf '[rsyncd-temp] %s\n' "$*"; }
warn()  { printf '[rsyncd-temp] WARNING: %s\n' "$*" >&2; }
die()   { printf '[rsyncd-temp] ERROR: %s\n' "$*" >&2; exit 1; }

# ---------- argument parsing ----------
while getopts ":p:m:s:a:P:wh" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    m) MODULE="$OPTARG" ;;
    s) SOURCE="$OPTARG" ;;
    a) AUTH_USER="$OPTARG" ;;
    P) PASSWORD_FILE="$OPTARG" ;;
    w) WRITABLE=true ;;
    h) usage; exit 0 ;;
    :) die "Option -$OPTARG needs an argument" ;;
    *) usage; die "Unknown option -$OPTARG" ;;
  esac
done
shift $((OPTIND - 1))

[[ $# -eq 1 ]] || { usage; die "Give exactly one DIRECTORY to share"; }
SHARE_DIR="$(realpath -- "$1")"

# ---------- validation ----------
[[ $EUID -ne 0 ]] || die "Run as a normal user, not root. sudo is used only for ufw."
command -v rsync >/dev/null || die "rsync is not installed"
command -v ufw   >/dev/null || die "ufw is not installed"
command -v sudo  >/dev/null || die "sudo is not installed (needed for ufw)"
[[ -d "$SHARE_DIR" ]] || die "Not a directory: $SHARE_DIR"
[[ -r "$SHARE_DIR" ]] || die "Directory is not readable by your user: $SHARE_DIR"
$WRITABLE && { [[ -w "$SHARE_DIR" ]] || warn "Directory is not writable by your user; uploads will fail"; }
[[ "$PORT" =~ ^[0-9]+$ ]] || die "Invalid port: $PORT"
(( PORT > 1024 && PORT <= 65535 )) || die "Port must be 1025-65535 in user mode (got $PORT)"
[[ "$MODULE" =~ ^[A-Za-z0-9_-]+$ ]]    || die "Module name may only contain letters, digits, _ and -"
[[ "$AUTH_USER" =~ ^[A-Za-z0-9_-]+$ ]] || die "Invalid auth user name"
if [[ -n "$PASSWORD_FILE" ]]; then
  [[ -f "$PASSWORD_FILE" ]] || die "Password file not found: $PASSWORD_FILE"
  [[ -r "$PASSWORD_FILE" ]] || die "Password file is not readable: $PASSWORD_FILE"
  if [[ -n "$(find "$PASSWORD_FILE" -maxdepth 0 -perm /o+rwx 2>/dev/null)" ]]; then
    warn "Password file is accessible by other users: $PASSWORD_FILE (consider chmod 600)"
  fi
fi
if ss -ltn "sport = :$PORT" 2>/dev/null | grep -q LISTEN; then
  die "Port $PORT is already in use"
fi

# ---------- state used by cleanup ----------
WORKDIR=""
DAEMON_PID=""
UFW_RULE_ADDED=false
CLEANED=false
UFW_RULE=(allow proto tcp from "$SOURCE" to any port "$PORT")

cleanup() {
  local rc=$?
  $CLEANED && return "$rc"
  CLEANED=true
  trap - EXIT INT TERM HUP ERR
  set +e   # keep cleaning up even if one step fails

  echo
  log "Cleaning up..."

  # 1. stop the daemon we started (only that PID, no sudo needed)
  if [[ -n "$DAEMON_PID" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill "$DAEMON_PID" 2>/dev/null
    for _ in 1 2 3 4 5; do
      kill -0 "$DAEMON_PID" 2>/dev/null || break
      sleep 1
    done
    kill -0 "$DAEMON_PID" 2>/dev/null && kill -9 "$DAEMON_PID" 2>/dev/null
    wait "$DAEMON_PID" 2>/dev/null
    log "rsync daemon stopped"
  fi

  # 2. remove the ufw rule (sudo needed), only if we added it
  if $UFW_RULE_ADDED; then
    if sudo ufw --force delete "${UFW_RULE[@]}" >/dev/null 2>&1; then
      log "ufw rule removed (port $PORT/tcp, source $SOURCE)"
    else
      warn "Could not remove ufw rule automatically. Check: sudo ufw status numbered"
    fi
  fi

  # 3. remove the temp files (owned by us, no sudo needed)
  if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
    rm -rf -- "$WORKDIR"
    log "Temp files removed ($WORKDIR)"
  fi

  if (( rc != 0 )); then
    warn "Exited with an error (code $rc). Everything this script created was removed."
  else
    log "Done. (rsync itself was left installed.)"
  fi
  exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
trap 'warn "Command failed at line $LINENO: $BASH_COMMAND"' ERR

# ---------- create config (user level) ----------
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/rsyncd-temp.XXXXXX")"
chmod 700 "$WORKDIR"
CONF="$WORKDIR/rsyncd.conf"
LOGFILE="$WORKDIR/rsyncd.log"
LOCKFILE="$WORKDIR/rsyncd.lock"
SECRETS="$WORKDIR/rsyncd.secrets"

if [[ -n "$PASSWORD_FILE" ]]; then
  # first line only, strip a trailing CR (Windows line endings)
  IFS= read -r PASSWORD < "$PASSWORD_FILE" || true
  PASSWORD="${PASSWORD%$'\r'}"
  [[ -n "$PASSWORD" ]] || die "Password file is empty (first line is blank): $PASSWORD_FILE"
else
  PASSWORD="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)"
fi
( umask 077; echo "$AUTH_USER:$PASSWORD" > "$SECRETS" )

{
  echo "port = $PORT"
  echo "log file = $LOGFILE"
  echo "lock file = $LOCKFILE"
  echo "use chroot = no"
  echo "max connections = 4"
  echo
  echo "[$MODULE]"
  echo "    path = $SHARE_DIR"
  echo "    comment = temporary share"
  echo "    read only = $($WRITABLE && echo no || echo yes)"
  echo "    list = yes"
  echo "    auth users = $AUTH_USER"
  echo "    secrets file = $SECRETS"
  [[ "$SOURCE" != "any" ]] && echo "    hosts allow = $SOURCE"
} > "$CONF"

# ---------- open ufw port (the only sudo part) ----------
log "sudo is needed only to change the ufw firewall rule (you may be asked for your password)"

UFW_STATUS="$(sudo ufw status | head -n1 || true)"
if [[ "$UFW_STATUS" != "Status: active" ]]; then
  warn "ufw is not active, so no rule is needed/added (status: ${UFW_STATUS:-unknown})"
else
  UFW_OUT="$(sudo ufw "${UFW_RULE[@]}" 2>&1)" || die "ufw failed: $UFW_OUT"
  if grep -qi 'skipping' <<<"$UFW_OUT"; then
    log "An identical ufw rule already existed - leaving it untouched on exit"
  else
    UFW_RULE_ADDED=true
    log "ufw: allowed $PORT/tcp from $SOURCE"
  fi
fi

# ---------- start daemon (as your user) ----------
rsync --daemon --no-detach --config="$CONF" &
DAEMON_PID=$!
sleep 1
if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
  [[ -f "$LOGFILE" ]] && tail -n 20 "$LOGFILE" >&2
  DAEMON_PID=""
  die "rsync daemon failed to start"
fi
log "rsync daemon running as $(id -un) (PID $DAEMON_PID) on port $PORT"

# ---------- show connection info ----------
HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
HOST_IP="${HOST_IP:-SERVER_IP}"
echo
echo "  Module : $MODULE  ->  $SHARE_DIR  ($($WRITABLE && echo read-write || echo read-only))"
echo "  Source : $SOURCE"
echo "  User   : $AUTH_USER"
if [[ -n "$PASSWORD_FILE" ]]; then
  echo "  Pass   : (from $PASSWORD_FILE)"
else
  echo "  Pass   : $PASSWORD"
fi
echo
echo "  Example (run from the other machine):"
echo "    rsync -av --port=$PORT rsync://$AUTH_USER@$HOST_IP/$MODULE/ ./dest/"
echo

# ---------- wait for key ----------
if [[ -r /dev/tty ]]; then
  read -r -n1 -s -p "Press any key to stop the daemon and clean up..." </dev/tty || true
else
  read -r -n1 -s -p "Press any key to stop the daemon and clean up..." || true
fi
echo

# cleanup runs automatically via the EXIT trap
exit 0
