#!/bin/bash
# PID 1, and the supervisor of the ARK: Survival Evolved server.
#
#   - every start: SteamCMD update, ShooterGame/Saved linked to the data volume, a restore the panel
#     asked for (after a safety backup), the Workshop mods downloaded and unpacked (fluxase.py
#     sync-mods), a backup (unless one was made in the last FLUX_BACKUP_MIN_AGE_MINUTES), the ini
#     files from the environment and the panel (fluxase.py apply: also each map's own save folder
#     and the pruning of ARK's dated world copies), then the server
#   - SIGTERM/SIGINT from Docker: `SaveWorld` over RCON (0.6 s on a fresh world), then SIGINT. ARK
#     saves again on the signal, then hangs about a minute and dies with signal 11 (measured, every
#     time): the world is on disk long before Docker's 10 seconds, and a stop that does not end
#     within FLUX_STOP_GRACE is killed
#   - a new build on Steam or an updated mod: players warned in chat over RCON for
#     FLUX_WARN_MINUTES, then a restart onto it; ASE_RESTART_TIME = a daily one. A build or mod
#     that failed to download is not tried again for 6 hours (no restart loop while Steam fails)
#   - the server ending on its own: a new generation in place; FLUX_RESTART_MAX_ATTEMPTS
#     unplanned ones inside FLUX_RESTART_WINDOW end the container with 42
#   - backups every FLUX_BACKUP_HOURS (after a SaveWorld) and on a start; the newest
#     FLUX_BACKUP_KEEP kept, plus always the newest older than a day and the newest older than a
#     week, so a crash loop cannot rotate every good backup away
#
# THE RCON IS NOT PUBLISHED: the hub reaches it with an exec, on 127.0.0.1.

set -uo pipefail
# shellcheck source=scripts/flux-lib.sh
source /opt/flux/flux-lib.sh

FLUX_RESTART_MAX_ATTEMPTS="${FLUX_RESTART_MAX_ATTEMPTS:-5}"
FLUX_RESTART_WINDOW="${FLUX_RESTART_WINDOW:-3600}"
FLUX_RESTART_BACKOFF="${FLUX_RESTART_BACKOFF:-10}"
# ARK hangs ~60 s after it saved and before it dies: once the save is done there is nothing to
# wait for.
FLUX_STOP_GRACE="${FLUX_STOP_GRACE:-20}"
FLUX_BACKUP_HOURS="${FLUX_BACKUP_HOURS:-6}"
FLUX_BACKUP_KEEP="${FLUX_BACKUP_KEEP:-10}"
FLUX_BACKUP_MIN_AGE_MINUTES="${FLUX_BACKUP_MIN_AGE_MINUTES:-60}"
FLUX_UPDATE_CHECK_MINUTES="${FLUX_UPDATE_CHECK_MINUTES:-30}"
FLUX_WARN_MINUTES="${FLUX_WARN_MINUTES:-5}"

s="${FLUX_SERVER_DIR}"
d="${FLUX_DATA_DIR}"
ase() { python3 /opt/flux/fluxase.py "$@"; }
rcon() { python3 /opt/flux/fluxase.py rcon "$@" >/dev/null 2>&1; }

rm -f "${FLUX_RESTART_MARKER}"
mkdir -p "${s}" "${d}/Saved" "${FLUX_STATE_DIR}" "$(dirname "${FLUX_LOG}")"
# An older image kept flux.log on the synced data volume: move it here, once.
flux_log_migrate "${FLUX_STATE_DIR}/flux.log"
flux_banner "ARK: Survival Evolved"
# The state on the volume is the last container's: a "running" left from before must not read as
# this one being up.
ase state starting "Preparing the server"

for var in ASE_PORT:7777 ASE_QUERY_PORT:27015; do
  name="${var%%:*}"
  if ! value="$(flux_valid_port "${!name:-}" "${var##*:}")"; then
    flux_log "ERROR ${name}='${!name:-}' is not a port; refusing to start"
    exit 42
  fi
  export "${name}=${value}"
done
if ! restart_at="$(flux_restart_time "${ASE_RESTART_TIME:-}")"; then
  flux_log "WARN ASE_RESTART_TIME='${ASE_RESTART_TIME}' is not HH:MM; no daily restart"
  restart_at=""
fi
flux_log "flux-entrypoint starting (image ${FLUX_IMAGE_VERSION:-dev}): game ${ASE_PORT}+$((ASE_PORT + 1))/udp, query ${ASE_QUERY_PORT}/udp, RCON on 127.0.0.1 only, daily restart ${restart_at:-off}"

game_pid=""
watch_pid=""
backup_pid=""
terminating=0
generation=0
restart_history=()

# SaveWorld over RCON, then SIGINT. Returns 0 when ARK answered "World Saved".
stop_server() {
  local pid saved=1
  pid="$(flux_game_pid)"
  pid="${pid:-${game_pid}}"
  [ -n "${pid}" ] || return 1
  if grep -q 'World Saved' < <(python3 /opt/flux/fluxase.py rcon SaveWorld 2>/dev/null); then
    saved=0
  fi
  kill -INT "${pid}" 2>/dev/null
  return "${saved}"
}

# shellcheck disable=SC2329  # invoked by the trap below
term_handler() {
  terminating=1
  flux_log "stop requested: saving the world and shutting down, no restart will follow"
  # Docker usually kills the container during ARK's post-save hang, before the loop below can
  # say "stopped": say it now, and say whether the save was confirmed (ARK also saves on SIGINT).
  if stop_server; then
    ase state stopped "Saved and stopped"
  else
    ase state stopped "Stopped (the save was not confirmed over RCON; ARK saves on the signal too)"
  fi
}
trap term_handler TERM INT

update_server() {
  local attempt validate want have req info got seen refused acf="${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf" beta=()
  want="$(ase steam-branch)"
  have="$(ase steam-branch installed)"
  req="$(ase steam-branch requested)"
  if flux_truthy "${SKIP_UPDATE:-}" && [ -x "${s}/${FLUX_GAME_BINARY}" ]; then
    flux_log "SKIP_UPDATE is set: not updating the server files"
    [ "${want}" != "${have}" ] && flux_log "WARN the Steam branch is set to '${want}' but the install is on '${have}': SKIP_UPDATE keeps it there"
    return 0
  fi
  ase state updating "Downloading the server from Steam (about 23 GB the first time)"
  # The Steam branch. Public (the default) adds nothing to the SteamCMD line, as before. A beta branch
  # is checked first: one Steam does not list, or that needs a password, would only fail five times
  # (anonymous login), so the server stays on the branch it is on and says so. Leaving a beta needs an
  # explicit -beta public: SteamCMD remembers the branch of an install.
  if [ "${want}" != "public" ]; then
    info="$(steamcmd +login anonymous +app_info_update 1 +app_info_print "${FLUX_STEAM_APP}" +quit 2>/dev/null)"
    if [ -z "$(flux_public_build "${want}" <<<"${info}")" ]; then
      flux_log "WARN Steam has no branch '${want}' for this server (or it needs a password, or Steam could not be read): staying on '${have}'"
      want="${have}"
    fi
  fi
  # A beta is named. The default names nothing, unless the install is on a beta or was last ASKED for
  # one (an update that never finished: a plain app_update would finish that switch, not undo it).
  if [ "${want}" != "public" ]; then
    beta=(-beta "${want}")
  elif [ "${have}" != "public" ] || [ "${req}" != "public" ]; then
    beta=(-beta public)
  fi
  flux_log "updating the server from Steam (app ${FLUX_STEAM_APP}, branch ${want})"
  # SteamCMD's depotcache lives on the install volume: it holds the installed build's manifest, which
  # an update starts from and which Steam refuses an anonymous login once a newer build is public.
  if ! flux_link_depotcache "${FLUX_STEAM_HOME}/depotcache" "${s}/flux-steam/depotcache"; then
    flux_log "WARN could not keep SteamCMD's depotcache on the install volume"
  fi
  validate=""
  # The link target starts EMPTY in a new container, and a plain app_update that finds the app up to
  # date does not refill it (only install, update and validate write the installed build's manifest):
  # the next game update would then end "state is 0x6". One validate (a re-hash of the install, no
  # download) fills it; once a game manifest is there it is not repeated.
  if [ -x "${s}/${FLUX_GAME_BINARY}" ] && ! flux_depotcache_filled "${FLUX_STEAM_HOME}/depotcache"; then
    flux_log "the depot cache is empty: one validate run to fill it"
    validate="validate"
  fi
  for attempt in 1 2 3 4 5; do
    [ "${terminating}" = "1" ] && return 2
    seen="$(flux_file_size "${FLUX_STEAM_CONTENT_LOG}")"
    # shellcheck disable=SC2086  # validate is "" or "validate"
    # app_info_update + a second app_update: SteamCMD answers "Missing configuration" to a first
    # app_update now and then (measured with this app and the ATS server).
    # When a branch was named, the install must end up on it: a run that exits 0 on another one is a
    # failure. The default path (no -beta) is judged by SteamCMD's exit code alone, as before.
    if steamcmd +force_install_dir "${s}" +login anonymous +app_info_update 1 +app_update "${FLUX_STEAM_APP}" "${beta[@]}" +app_update "${FLUX_STEAM_APP}" "${beta[@]}" ${validate} +quit >/tmp/steamcmd.log 2>&1 \
      && { [ "${#beta[@]}" = "0" ] || [ "$(ase steam-branch installed)" = "${want}" ]; }; then
      flux_log "server build $(flux_installed_build "${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf") (branch ${want})"
      return 0
    fi
    [ "${terminating}" = "1" ] && return 2
    validate="validate"
    refused=""
    if grep -aqE "state is 0x6( |$)" /tmp/steamcmd.log \
      && tail -c +"$((seen + 1))" "${FLUX_STEAM_CONTENT_LOG}" 2>/dev/null | flux_manifest_denied "${FLUX_STEAM_APP}"; then
      refused=" (Steam refused the manifest of build $(flux_installed_build "${acf}"); validate starts from the same manifest)"
    fi
    got="$(ase steam-branch installed)"
    flux_log "WARN steamcmd failed (attempt ${attempt}/5): $(grep -aE 'ERROR|Error|error' /tmp/steamcmd.log | tail -1 | tr -d '\r')${got:+ [install on branch ${got}, wanted ${want}]}${refused}; retrying in 5s with validate"
    sleep 5 &
    wait $!
  done
  [ "${terminating}" = "1" ] && return 2
  if [ -x "${s}/${FLUX_GAME_BINARY}" ]; then
    flux_log "WARN could not update from Steam; starting the build already installed"
    return 0
  fi
  flux_log "ERROR could not install the server from Steam"
  return 1
}

link_saved() {
  local saved="${s}/ShooterGame/Saved"
  mkdir -p "${s}/ShooterGame"
  if [ -L "${saved}" ]; then
    [ "$(readlink "${saved}")" = "${d}/Saved" ] && return 0
    rm -f "${saved}"
  elif [ -d "${saved}" ]; then
    cp -an "${saved}/." "${d}/Saved/" 2>/dev/null
    rm -rf "${saved}"
  fi
  ln -s "${d}/Saved" "${saved}"
}

# $1 = why. A "start" backup is skipped when the newest is younger than
# FLUX_BACKUP_MIN_AGE_MINUTES (a crash loop or a run of panel restarts would otherwise fill the
# rotation with copies of the same, possibly broken, saves). Returns 1 when the backup failed (a
# skipped one, or no saves to back up, is 0).
backup_saves() {
  local why="$1" out name rc made=0
  [ "${FLUX_BACKUP_KEEP}" -gt 0 ] 2>/dev/null || return 0
  [ -d "${d}/Saved/SavedArks" ] || return 0
  if [ "${why}" = "start" ] && ! ase backup-due "${FLUX_BACKUP_MIN_AGE_MINUTES}"; then
    return 0
  fi
  mkdir -p "${FLUX_BACKUP_DIR}"
  name="$(date -u +%Y%m%d-%H%M%S)-ark$([ "${why}" = "pre-restore" ] && echo "-pre-restore").tar.gz"
  out="${FLUX_BACKUP_DIR}/${name}"
  # Every map's world, players and tribes, and the config; not ARK's .bak and dated copies (each a
  # whole world, kept by the game itself), its logs or temp files.
  tar -C "${d}" --exclude='*.bak' --exclude='Saved/Logs' --exclude='*.tmp' --exclude='Saved/SavedArks/.flux-premigration' \
    --exclude='*_[0-9][0-9].[0-9][0-9].[0-9][0-9][0-9][0-9]_[0-9][0-9].[0-9][0-9].[0-9][0-9].ark' \
    -czf "${out}.part" Saved 2>/dev/null
  rc=$?
  # 1 = "file changed as we read it": ARK wrote a file while tar read it. The archive is still
  # whole (the files are read after a SaveWorld); kept when gzip says it is complete.
  if { [ "${rc}" = 0 ] || { [ "${rc}" = 1 ] && gzip -t "${out}.part" 2>/dev/null; }; } && mv "${out}.part" "${out}"; then
    flux_log "backup (${why}): flux/backups/${name}, $(du -h "${out}" | cut -f1)"
    made=1
  else
    rm -f "${out}.part"
    flux_log "WARN backup (${why}) failed (tar exit ${rc})"
  fi
  while IFS= read -r line; do flux_log "backups: ${line#\# }"; done < <(ase backups-prune "${FLUX_BACKUP_KEEP}" 2>&1)
  [ "${made}" = 1 ]
}

# shellcheck disable=SC2329  # run in the background below
backupper() {
  [ "${FLUX_BACKUP_HOURS}" -gt 0 ] 2>/dev/null || exit 0
  while true; do
    sleep $((FLUX_BACKUP_HOURS * 3600))
    rcon SaveWorld
    sleep 5
    backup_saves "every ${FLUX_BACKUP_HOURS}h"
  done
}

player_count() {
  python3 /opt/flux/fluxase.py rcon ListPlayers 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("players") or []))' 2>/dev/null
}

restart_with_warning() {
  local why="$1" left="${FLUX_WARN_MINUTES}"
  while [ "${left}" -gt 0 ] && [ "$(player_count)" != "0" ]; do
    rcon Broadcast "Server restart in ${left} minute$([ "${left}" = 1 ] || echo s): ${2}. Get somewhere safe."
    sleep 60
    left=$((left - 1))
  done
  printf '%s\n' "${why}" >"${FLUX_RESTART_MARKER}"
  flux_log "${why}: restarting the server"
  stop_server
}

# Mods with a newer version on the Workshop than the one unpacked (and not failing to download).
mods_outdated() {
  ase mods-outdated 2>/dev/null
}

# shellcheck disable=SC2329  # run in the background below
watcher() {
  local now last_check next_restart="" build public i outdated
  for i in $(seq 1 900); do
    if rcon ListPlayers; then
      ase state running
      flux_log "the server is up (generation ${generation})"
      # Settings, mods or a restore saved from the panel while this start was already past the
      # step that applies them (installing, downloading mods, loading the map): restart onto them
      # now, rather than leave them waiting for a restart nobody asked for.
      if ase pending; then
        printf '%s\n' "requested: changes saved while the server was starting" >"${FLUX_RESTART_MARKER}"
        flux_log "changes were saved while the server was starting: restarting onto them"
        stop_server
        exit 0
      fi
      break
    fi
    sleep 2
    [ "${i}" = 900 ] && flux_log "WARN the server's RCON has not answered in 30 minutes"
  done
  last_check="$(date -u +%s)"
  [ -n "${restart_at}" ] && next_restart="$(flux_next_daily "$(date -u +%s)" "${restart_at}")"
  while true; do
    sleep 60
    now="$(date -u +%s)"
    if [ "${FLUX_UPDATE_CHECK_MINUTES}" -gt 0 ] 2>/dev/null && [ $((now - last_check)) -ge $((FLUX_UPDATE_CHECK_MINUTES * 60)) ]; then
      last_check="${now}"
      build="$(flux_installed_build "${s}/steamapps/appmanifest_${FLUX_STEAM_APP}.acf")"
      public="$(steamcmd +login anonymous +app_info_update 1 +app_info_print "${FLUX_STEAM_APP}" +quit 2>/dev/null | flux_public_build "$(ase steam-branch installed)")"
      if [ -n "${public}" ] && [ -n "${build}" ] && [ "${public}" != "${build}" ] && ase update-due "${build}" "${public}"; then
        restart_with_warning "planned: game update ${build} -> ${public}" "a game update"
        exit 0
      fi
      outdated="$(mods_outdated)"
      if [ -n "${outdated}" ]; then
        restart_with_warning "planned: mod update ($(head -1 <<<"${outdated}"))" "a mod update"
        exit 0
      fi
    fi
    if [ -n "${next_restart}" ] && [ "${now}" -ge "${next_restart}" ]; then
      restart_with_warning "planned: the daily restart (${restart_at})" "the daily restart"
      exit 0
    fi
  done
}

start_generation() {
  local line url="" args=() extra=() safety
  generation=$((generation + 1))
  rm -f "${FLUX_RESTART_MARKER}"

  update_server
  case $? in 0) ;; 2) return 2 ;; *) return 1 ;; esac
  while IFS= read -r line; do flux_log "update: ${line#\# }"; done < <(ase update-done 2>&1)
  [ "${terminating}" = "1" ] && return 2
  link_saved
  if [ -f "${FLUX_STATE_DIR}/restore-pending" ]; then
    ase state updating "Restoring a backup"
    # No safety backup, no restore: the current saves would be replaced with no copy of them.
    if backup_saves "pre-restore"; then safety=ok; else safety=failed; fi
    while IFS= read -r line; do flux_log "restore: ${line#\# }"; done < <(ase restore-apply "${safety}" 2>&1)
  fi
  ase state updating "Downloading and unpacking the mods"
  while IFS= read -r line; do
    flux_log "mods: ${line#\# }"
  done < <(ase sync-mods 2>&1)
  [ "${terminating}" = "1" ] && return 2
  backup_saves "start"
  while IFS= read -r line; do
    case "${line}" in
      "# "*) flux_log "config: ${line#\# }" ;;
      "ARG "*) extra+=("${line#ARG }") ;;
      *\?listen\?*) url="${line}" ;;
    esac
  done < <(ase apply 2>&1)
  [ -n "${url}" ] || { flux_log "ERROR no launch line"; return 1; }

  args=(-server -log)
  if flux_truthy "${ASE_BATTLEYE:-false}"; then
    flux_log "BattlEye: on"
  else
    args+=(-NoBattlEye)
  fi
  if flux_truthy "${ASE_CROSSPLAY:-false}"; then
    # Epic players: the server has to tell Epic its public address. Measured on the Linux server:
    # with -crossplay it connects to Epic's services (api.epicgames.dev); without it, it does not.
    # An Epic client joining has not been tested.
    local ip
    ip="$(curl -fsS --max-time 10 https://api.ipify.org 2>/dev/null)"
    if [[ "${ip}" =~ ^[0-9.]+$ ]]; then
      args+=(-crossplay "-PublicIPForEpic=${ip}")
      flux_log "crossplay: on (Epic sees ${ip}); Epic players cannot use mods"
    else
      flux_log "WARN crossplay asked for, but the public address could not be found; off"
    fi
  fi
  # -MapModID for a Workshop map, and the cluster flags for transfers between this server's maps
  # (fluxase.py apply decides both; a cluster shared between two Flux apps is not possible, their
  # volumes are separate).
  args+=("${extra[@]}")
  [ "${terminating}" = "1" ] && return 2

  ase state starting "Loading the map (about a minute)"
  flux_banner "ARK: Survival Evolved"
  flux_log "starting the server (generation ${generation}): $(ase mask "${url}") ${args[*]}"
  (
    cd "${s}/ShooterGame/Binaries/Linux" || exit 1
    exec ./ShooterGameServer "${url}" "${args[@]}"
  ) &
  game_pid=$!
  watcher &
  watch_pid=$!
  backupper &
  backup_pid=$!
  return 0
}

sweep_generation() {
  local pid
  for pid in "${watch_pid}" "${backup_pid}"; do
    [ -n "${pid}" ] && kill "${pid}" 2>/dev/null
  done
  watch_pid="" backup_pid=""
  pkill -KILL -f 'ShooterGameServer ' 2>/dev/null
  # ARK rewrites GameUserSettings.ini on its way out: keep it open to the owner's file editor
  ase open-config >/dev/null 2>&1
  game_pid=""
}

wait_for_generation() {
  local asked_at=0 now
  while kill -0 "${game_pid}" 2>/dev/null; do
    sleep 1 &
    wait $!
    if [ "${terminating}" = "1" ] || [ -f "${FLUX_RESTART_MARKER}" ]; then
      now="$(date -u +%s)"
      [ "${asked_at}" = "0" ] && asked_at="${now}"
      if [ $((now - asked_at)) -ge "${FLUX_STOP_GRACE}" ]; then
        flux_log "the server saved and was asked to stop ${FLUX_STOP_GRACE}s ago (ARK hangs after its save): ending it"
        kill -KILL "${game_pid}" 2>/dev/null
        break
      fi
    else
      asked_at=0
    fi
  done
  wait "${game_pid}" 2>/dev/null
}

while true; do
  if [ "${terminating}" = "1" ]; then
    ase state stopped
    exit 0
  fi
  start_generation
  started=$?
  if [ "${started}" = "2" ]; then
    ase state stopped
    exit 0
  elif [ "${started}" != "0" ]; then
    flux_log "ERROR the server could not be prepared; ending the container (42)"
    ase state crashed "The server could not be installed or started"
    exit 42
  fi
  wait_for_generation
  rc=$?
  reason=""
  [ -f "${FLUX_RESTART_MARKER}" ] && reason="$(cat "${FLUX_RESTART_MARKER}" 2>/dev/null)"
  sweep_generation
  rm -f "${FLUX_RESTART_MARKER}"
  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request (server exited ${rc})"
    ase state stopped
    exit 0
  fi
  [ -z "${reason}" ] && reason="the server ended on its own (exit ${rc})"
  if flux_restart_counts "${reason}"; then
    now="$(date -u +%s)"
    read -r -a restart_history <<<"$(flux_restarts_in_window "${now}" "${FLUX_RESTART_WINDOW}" "${restart_history[@]}")"
    restart_history+=("${now}")
    if [ "${#restart_history[@]}" -gt "${FLUX_RESTART_MAX_ATTEMPTS}" ]; then
      flux_log "${reason}: ${#restart_history[@]} restarts within ${FLUX_RESTART_WINDOW}s; ending the container (42)"
      ase state crashed "The server keeps stopping: ${reason}"
      exit 42
    fi
  fi
  ase state restarting "${reason}"
  flux_log "${reason}: restarting the server in place in ${FLUX_RESTART_BACKOFF}s"
  sleep "${FLUX_RESTART_BACKOFF}" &
  wait $!
done
