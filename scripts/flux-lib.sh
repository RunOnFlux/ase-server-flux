#!/bin/bash
# Shared helpers for The Isle image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs
# as arguments, so the decision can be tested without a server, Steam or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. Two volumes: the install (SteamCMD's, disposable, local to the node) and the data (the
# server's -datapath and ours). The data is the only thing that has to survive.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/mnt/ase/server}"
FLUX_DATA_DIR="${FLUX_DATA_DIR:-/mnt/ase/data}"
FLUX_STATE_DIR="${FLUX_STATE_DIR:-${FLUX_DATA_DIR}/flux}"
# flux.log is on a LOCAL volume, never a synced one: it is written on every line, and on a synced
# volume that would be constant Syncthing traffic. One rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-${FLUX_SERVER_DIR}/flux-logs}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
FLUX_BACKUP_DIR="${FLUX_BACKUP_DIR:-${FLUX_STATE_DIR}/backups}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-376030}"
FLUX_GAME_BINARY="${FLUX_GAME_BINARY:-ShooterGame/Binaries/Linux/ShooterGameServer}"
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-/tmp/flux-restart-requested}"
# SteamCMD's own folder (the image runs as root: /root/.local/share/Steam, checked by the Dockerfile).
# logs/content_log.txt says why an update job failed where its console does not; depotcache/ holds the
# manifest of each installed depot build, which SteamCMD needs to update from that build
# (flux_link_depotcache).
FLUX_STEAM_HOME="${FLUX_STEAM_HOME:-${HOME}/.local/share/Steam}"
FLUX_STEAM_CONTENT_LOG="${FLUX_STEAM_CONTENT_LOG:-${FLUX_STEAM_HOME}/logs/content_log.txt}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# Once per start: a flux.log an older image left on the synced data volume ($@) is appended to
# the new one and deleted there, so Syncthing stops carrying it.
flux_log_migrate() {
  local old
  [ -n "${FLUX_LOG}" ] || return 0
  for old in "$@"; do
    [ -f "${old}" ] && [ "${old}" != "${FLUX_LOG}" ] || continue
    mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null
    if [ -s "${old}" ]; then
      cat "${old}" >>"${FLUX_LOG}" 2>/dev/null || continue
    fi
    rm -f "${old}" "${old}.tmp"
  done
  return 0
}

flux_truthy() {
  case "${1,,}" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# $1 = a port as given, $2 = the default. Prints it, or returns 1 for a value that is not one.
flux_valid_port() {
  local value="${1:-$2}"
  [[ "${value}" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#${value}))
  [ "${value}" -ge 1024 ] && [ "${value}" -le 65535 ] || return 1
  printf '%s' "${value}"
}

# ---------------------------------------------------------------------------------------------
# The supervisor's restart budget: a server that keeps dying is not fixed by restarting it in
# the same container forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. A restart the supervisor planned (a game update, the
# daily restart, one the panel asked for) is the plan working, not a crash.
flux_restart_counts() {
  case "$1" in
    planned* | requested*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The daily restart. Players are warned in chat over RCON first.
# ---------------------------------------------------------------------------------------------

# $1 = ASE_RESTART_TIME as given. Prints HH:MM (in TZ), or "" when off. Returns 1 for a value that
# is not a time.
flux_restart_time() {
  local value="${1-}" h m
  case "${value,,}" in
    "" | off | none | false | 0) printf ''; return 0 ;;
  esac
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%02d:%02d' "${h}" "${m}"
}

# $1 = now (epoch seconds), $2 = HH:MM in the container's time zone (TZ; UTC when unset). Prints
# the epoch of the next time it is $2: today when that is still ahead, tomorrow otherwise. Through
# `date`, so a daylight-saving change is the zone's, not an hour off.
flux_next_daily() {
  local now="$1" at
  at="$(date -d "$(date -d "@${now}" +%F) $2" +%s 2>/dev/null)" || return 1
  if [ "${at}" -le "${now}" ]; then
    at="$(date -d "$(date -d "@$((now + 86400))" +%F) $2" +%s 2>/dev/null)" || return 1
  fi
  printf '%s' "${at}"
}

# ---------------------------------------------------------------------------------------------
# Rotation of the game logs and the backups.
# ---------------------------------------------------------------------------------------------

# $1 = number to keep, then the files NEWEST FIRST. Prints the ones to delete.
flux_files_to_prune() {
  local keep="$1" i=0 f
  shift
  for f in "$@"; do
    i=$((i + 1))
    [ "${i}" -gt "${keep}" ] && printf '%s\n' "${f}"
  done
  return 0
}

# $1 = directory, $2 = glob, $3 = number to keep.
flux_prune() {
  local f files=()
  # shellcheck disable=SC2012,SC2086  # $2 is a glob on purpose; names are ours, no spaces
  mapfile -t files < <(ls -t "$1"/$2 2>/dev/null)
  while IFS= read -r f; do
    [ -n "${f}" ] && rm -f "${f}"
  done < <(flux_files_to_prune "$3" "${files[@]}")
}

# ---------------------------------------------------------------------------------------------
# Steam builds: an outdated server refuses players on the new client, so a new build means a
# restart (onto it). SteamCMD's own "up to date" check is not trusted: the installed buildid
# (appmanifest) is compared with the public branch's (app_info).
# ---------------------------------------------------------------------------------------------

# $1 = an appmanifest_<app>.acf. Prints its buildid.
flux_installed_build() {
  [ -f "$1" ] || return 0
  awk -F'"' '$2 == "buildid" { print $4; exit }' "$1"
}

# $1 = SteamCMD's depotcache path, $2 = a folder on the install volume. Makes $1 a link to $2, keeping
# what $1 already held. SteamCMD updates an installed build from that build's depot manifest; when the
# manifest is not in its depotcache it asks Steam for it, and Steam refuses an anonymous login every
# manifest but the public branch's current one. The cache therefore lives as long as the install it
# describes, not as long as the container.
flux_link_depotcache() {
  mkdir -p "$2" || return 1
  [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ] && return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    cp -pR "$1"/. "$2"/ || return 1
    rm -rf "$1"
  fi
  mkdir -p "$(dirname "$1")" && ln -sfn "$2" "$1"
}

# $1 = SteamCMD's depotcache. True when it holds the GAME's depot manifest (any *.manifest that is not
# the Workshop app's). A plain app_update that finds the app up to date does not rewrite the manifest
# of the installed build (measured with real SteamCMD: only install, update and validate do), so a new
# container, whose linked cache starts empty, needs one validate to refill it. The Workshop downloads
# (workshop_download_item 346110) write 346110_<id>.manifest into the same folder: those do not count,
# or the first mod would hide an empty game cache. The game's depots are 376031 and up, never 346110.
flux_depotcache_filled() {
  local f
  for f in "$1"/*.manifest; do
    [ -f "${f}" ] || continue
    case "${f##*/}" in 346110_*) ;; *) return 0 ;; esac
  done
  return 1
}

# $1 = a file. Prints its size in bytes, 0 when it does not exist.
flux_file_size() {
  if [ -f "$1" ]; then wc -c <"$1" | tr -d ' '; else echo 0; fi
}

# stdin = lines of SteamCMD's content log, $1 = the app. True when Steam refused the request code
# for one of the app's depot manifests: the installed build's manifest is not in the depotcache, so
# no update can succeed while appmanifest_<app>.acf names that build.
flux_manifest_denied() {
  awk -v app="BYldRequestDepotManifest(App: $1," '
    index($0, app) && index($0, "Failed to get manifest request code, '"'"'Access Denied'"'"'") { found = 1 }
    END { exit !found }
  '
}

# stdin = steamcmd +app_info_print output. Prints the buildid of branch $1 (default public), and
# nothing when Steam lists no such branch or it needs a password. Only the keys of the "branches"
# block count (depth 1): a branch's own fields (buildid, description, timeupdated...) are not branches.
flux_public_build() {
  awk -v want="\"${1:-public}\"" '
    /"branches"/ { inb = 1; depth = 0; next }
    inb && /\{/ { depth++; next }
    inb && /\}/ {
      depth--
      if (inp && depth == 1) { if (!pw && build != "") { print build; exit } inp = 0; pw = 0; build = "" }
      if (depth <= 0) inb = 0
      next
    }
    inb && depth == 1 && $1 == want { inp = 1; next }
    inb && inp && depth == 2 && $1 == "\"buildid\"" { gsub(/"/, "", $2); build = $2 }
    inb && inp && depth == 2 && $1 == "\"pwdrequired\"" { gsub(/"/, "", $2); if ($2 != "0") pw = 1 }
  '
}

flux_game_pid() {
  pgrep -f 'ShooterGameServer ' 2>/dev/null | head -1
}
