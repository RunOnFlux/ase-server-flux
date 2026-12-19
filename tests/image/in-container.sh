#!/bin/bash
# shellcheck disable=SC2016  # wait_for conditions are single-quoted and eval-ed later, on purpose
# Runs INSIDE the image (tests/test-image.sh). tests/ is mounted at /t and scripts/ at /s.
set -uo pipefail
export LC_ALL=C

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }
wait_for() {
  local _
  for _ in $(seq 1 $(($2 * 5))); do
    eval "$1" && return 0
    sleep 0.2
  done
  return 1
}

for tool in steamcmd python3 curl pgrep pkill tar; do
  check "${tool} is installed" "0" "$(status command -v "${tool}")"
done
check "flux-ase is on the PATH" "0" "$(status command -v flux-ase)"
check "the image's scripts are the repository's" "0" "$(status diff -r --exclude=__pycache__ /s /opt/flux)"
check "the unit tests pass with the image's Python" "0" "$(status bash -c 'cd /tmp && rm -rf repo && mkdir repo && cp -r /s repo/scripts && cp -r /t repo/tests && cd repo && ./tests/test-flux.sh')"

# A stand-in server: Source RCON on 127.0.0.1:27020 with the ini's admin password (ListPlayers,
# SaveWorld, Broadcast), a save file on SaveWorld and on SIGINT, then a hang like ARK's.
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
all=("$@")
dir=""
while [ $# -gt 0 ]; do [ "$1" = "+force_install_dir" ] && dir="$2"; shift; done
set -- "${all[@]}"
echo "$*" >>/tmp/steamcmd-calls
case " $* " in
  *" +app_info_print "*)
    # the branches Steam lists: public, and a password-free beta
    printf '"376030"\n{\n\t"depots"\n\t{\n\t\t"branches"\n\t\t{\n\t\t\t"public"\n\t\t\t{\n\t\t\t\t"buildid"\t\t"100"\n\t\t\t}\n\t\t\t"preaquatica"\n\t\t\t{\n\t\t\t\t"buildid"\t\t"50"\n\t\t\t}\n\t\t}\n\t}\n}\n'
    exit 0 ;;
esac
[ -n "${dir}" ] || exit 0
mkdir -p "${dir}/ShooterGame/Binaries/Linux" "${dir}/steamapps"
# -beta <branch> is remembered by the install (BetaKey), as SteamCMD does; -beta public clears it
acf="${dir}/steamapps/appmanifest_376030.acf"
beta="$(grep -o 'BetaKey"[^"]*"[^"]*"' "${acf}" 2>/dev/null | head -1 | cut -d'"' -f4)"
args=("$@")
for i in "${!args[@]}"; do [ "${args[$i]}" = "-beta" ] && beta="${args[$((i + 1))]}"; done
[ "${beta}" = "public" ] && beta=""
build="$(cat /tmp/standin-build 2>/dev/null || echo 100)"; [ "${beta}" = "preaquatica" ] && build=50
# Like SteamCMD: an installed build is updated from its manifest in the depot cache; without it the
# manifest is asked of Steam, which refuses any build but the one being installed (here: the target),
# and the job ends "state is 0x6". /tmp/standin-slow makes the call take 3 seconds first.
steam="${HOME}/.local/share/Steam"
[ -f /tmp/standin-slow ] && sleep 3
installed="$(awk -F'"' '$2 == "buildid" { print $4 }' "${acf}" 2>/dev/null)"
if [ -n "${installed}" ] && [ "${installed}" != "${build}" ] && [ ! -f "${steam}/depotcache/376031_${installed}.manifest" ]; then
  mkdir -p "${steam}/logs"
  echo "[now] CDepotDownloadMgr::BYldRequestDepotManifest(App: 376030, Depot: 376031, Manifest: ${installed}, branch: ): Failed to get manifest request code, 'Access Denied'" >>"${steam}/logs/content_log.txt"
  echo "Error! App '376030' state is 0x6 after update job."
  exit 8
fi
# Like real SteamCMD, the installed build's manifest is written on a fresh install, a validate and a
# real update, NOT when the app is already up to date.
mkdir -p "${steam}/depotcache"
if [ -z "${installed}" ] || [ "${installed}" != "${build}" ] || [[ " $* " == *" validate "* ]]; then
  : >"${steam}/depotcache/376031_${build}.manifest"
fi
if [ -n "${beta}" ]; then
  printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n\t"UserConfig"\n\t{\n\t\t"BetaKey"\t\t"%s"\n\t}\n\t"MountedConfig"\n\t{\n\t\t"BetaKey"\t\t"%s"\n\t}\n}\n' "${build}" "${beta}" "${beta}" >"${acf}"
else
  printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n\t"UserConfig"\n\t{\n\t\t"BetaKey"\t\t"public"\n\t}\n\t"MountedConfig"\n\t{\n\t}\n}\n' "${build}" >"${acf}"
fi
cat >"${dir}/ShooterGame/Binaries/Linux/ShooterGameServer" <<'GAME'
#!/usr/bin/python3
import os, re, signal, socket, struct, sys, threading, time
gus = open("../../Saved/Config/LinuxServer/GameUserSettings.ini").read()
pw = re.search(r"^ServerAdminPassword=(.*)$", gus, re.M).group(1)
the_map = sys.argv[1].split("?")[0]
opts = dict(o.split("=", 1) for o in sys.argv[1].split("?")[1:] if "=" in o)
folder = "../../Saved/" + opts.get("AltSaveDirectoryName", "SavedArks")
def save():
    os.makedirs(folder, exist_ok=True)
    open(f"{folder}/{the_map}.ark", "a").write("saved\n")
def on_int(*_):
    save()
    time.sleep(120)   # ARK hangs after its save
signal.signal(signal.SIGINT, on_int)
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 27020)); srv.listen(5)
def send(c, rid, kind, body):
    p = struct.pack("<ii", rid, kind) + body.encode() + b"\0\0"
    c.sendall(struct.pack("<i", len(p)) + p)
def client(c):
    authed = False
    while True:
        head = c.recv(4)
        if len(head) < 4: return
        data = c.recv(struct.unpack("<i", head)[0])
        rid, kind = struct.unpack("<ii", data[:8]); body = data[8:-2].decode()
        if kind == 3:
            authed = body == pw
            send(c, rid if authed else -1, 2, "")
        elif authed and kind == 2:
            if body == "SaveWorld": save()
            send(c, rid, 0, {"ListPlayers": "No Players Connected \n ", "SaveWorld": "World Saved \n "}.get(body.split(" ")[0], "Server received, But no response!! \n "))
while True:
    c, _ = srv.accept()
    threading.Thread(target=client, args=(c,), daemon=True).start()
GAME
chmod +x "${dir}/ShooterGame/Binaries/Linux/ShooterGameServer"
STUB
chmod +x /usr/local/bin/steamcmd

data=/mnt/ase/data
logf=/mnt/ase/server/flux-logs/flux.log
export FLUX_RESTART_BACKOFF=1 FLUX_UPDATE_CHECK_MINUTES=0 FLUX_STOP_GRACE=3 ASE_SESSION_NAME="Image Test"
/opt/flux/flux-entrypoint.sh >/tmp/entry.log 2>&1 &
entry=$!
check "the server comes up (its RCON answers)" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 40)"
check "on the default map" "1" "$(pgrep -af 'ShooterGameServer ' | grep -c 'TheIsland?listen')"
check "without BattlEye by default" "1" "$(pgrep -af 'ShooterGameServer ' | grep -c -- '-NoBattlEye')"
check "Saved/ is the data volume" "${data}/Saved" "$(readlink /mnt/ase/server/ShooterGame/Saved)"
check "the settings catalog is found through the flux-ase symlink" "1" "$(flux-ase settings | python3 -c 'import json,sys;f=json.load(sys.stdin)["file"];print(1 if len(f) > 150 and "killXp" in f else 0)')"
check "status over RCON" "True []" "$(flux-ase status | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["rcon"], d["players"])')"
check "an RCON command" "World Saved" "$(flux-ase rcon SaveWorld | python3 -c 'import json,sys;print(json.load(sys.stdin)["reply"])')"

flux-ase set-settings '{"map": "Ragnarok"}' >/dev/null
flux-ase restart >/dev/null
check "a panel restart saves, gives up on the hang, comes back on the new map" "0" "$(status wait_for 'pgrep -af "ShooterGameServer " | grep -q Ragnarok && grep -q "\"running\"" ${data}/flux/state.json' 60)"
check "not counted as a crash" "0" "$(grep -c 'restarts within' /tmp/entry.log)"

# A launch option saved in the panel reaches the server's command line after a restart.
flux-ase set-settings '{"launch": {"forceAllowCaveFlyers": true}, "extraArgs": "-UseVivox"}' >/dev/null
flux-ase restart >/dev/null
check "a panel launch flag and a free one are on the server's command line" "0" "$(status wait_for 'pgrep -af "ShooterGameServer " | grep -q -- "-ForceAllowCaveFlyers.*-UseVivox" && grep -q "\"running\"" ${data}/flux/state.json' 60)"
check "and the supervisor's own flags are still there" "1" "$(pgrep -af 'ShooterGameServer ' | grep -c -- '-server -log -NoBattlEye')"
check "a backup on the second start" "0" "$(status wait_for 'ls ${data}/flux/backups/*-ark.tar.gz' 5)"

on_branch() { [ "$(flux-ase status 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["branch"])' 2>/dev/null)" = "$1" ] && grep -q '"running"' "${data}/flux/state.json"; }

# The Steam branch: nothing on the SteamCMD line by default; a branch saved in the panel is
# installed (and remembered) on the next start; one Steam does not list changes nothing; public
# is asked for explicitly to leave a beta.
check "by default no -beta is on the SteamCMD line" "0" "$(grep -c -- '-beta' /tmp/steamcmd-calls)"
check "the status names the branch" "public" "$(flux-ase status | python3 -c 'import json,sys;print(json.load(sys.stdin)["branch"])')"
flux-ase set-settings '{"steamBranch": "preaquatica"}' >/dev/null
flux-ase restart >/dev/null
check "a saved beta branch is installed on the next start" "0" "$(status wait_for 'on_branch preaquatica' 90)"
check "with -beta on the SteamCMD line" "1" "$(grep -c -- '+app_update 376030 -beta preaquatica +app_update 376030 -beta preaquatica' /tmp/steamcmd-calls)"
check "and the status reports it" "preaquatica 50" "$(flux-ase status | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["branch"], d["build"])')"
flux-ase set-settings '{"steamBranch": "nonexistent"}' >/dev/null
flux-ase restart >/dev/null
check "a branch Steam does not have is refused and the server stays where it is" "0" "$(status wait_for 'grep -q "no branch .nonexistent. for this server" ${logf} && grep -q "\"running\"" ${data}/flux/state.json' 90)"
check "still on the beta it was on" "preaquatica" "$(flux-ase status | python3 -c 'import json,sys;print(json.load(sys.stdin)["branch"])')"
flux-ase set-settings '{"steamBranch": "public"}' >/dev/null
flux-ase restart >/dev/null
check "back to public (-beta public) on the next start" "0" "$(status wait_for 'on_branch public' 90)"
check "the install is on the public build again" "public 100" "$(flux-ase status | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["branch"], d["build"])')"
check "and -beta public was asked for explicitly" "1" "$([ "$(grep -c -- '-beta public' /tmp/steamcmd-calls)" -ge 1 ] && echo 1 || echo 0)"

# A switch that never finished (SteamCMD was asked for a beta, the files are still public) is not finished by
# a plain update when the setting says public: the update names -beta public.
calls_before="$(grep -c -- '-beta public' /tmp/steamcmd-calls)"
export calls_before  # read by the eval in wait_for
printf '"AppState"\n{\n\t"buildid"\t\t"100"\n\t"UserConfig"\n\t{\n\t\t"BetaKey"\t\t"preaquatica"\n\t}\n\t"MountedConfig"\n\t{\n\t}\n}\n' >/mnt/ase/server/steamapps/appmanifest_376030.acf
flux-ase restart >/dev/null
check "an unfinished switch is undone with -beta public, not finished by a plain update" "0" "$(status wait_for '[ "$(grep -c -- "-beta public" /tmp/steamcmd-calls)" -gt "${calls_before}" ] && on_branch public' 90)"

# A restore while running: the server saves, a safety backup is taken, the archive replaces the
# saves, the server comes back.
echo before-restore >"${data}/Saved/SavedArks/Ragnarok/marker.txt"
backup="$(flux-ase backups | python3 -c 'import json,sys;print(json.load(sys.stdin)["backups"][-1]["file"])')"
check "a restore is accepted while running" "True" "$(flux-ase restore "${backup}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["restarting"])')"
check "the server comes back after the restore" "0" "$(status wait_for '! test -e ${data}/flux/restore-pending && grep -q "\"running\"" ${data}/flux/state.json && grep -q "restored ${backup}" ${logf}' 60)"
check "a safety backup was taken first" "1" "$(find "${data}/flux/backups" -name '*-ark-pre-restore.tar.gz' | wc -l)"
check "the saves are the backup's" "1" "$(status test -e "${data}/Saved/SavedArks/Ragnarok/marker.txt")"

kill -TERM "${entry}"
check "a stop ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry} 2>/dev/null' 30)"
check "with the world saved first, in the map's own folder" "0" "$(status grep -q saved "${data}/Saved/SavedArks/Ragnarok/Ragnarok.ark")"
check "and says it was saved" "Saved and stopped" "$(python3 -c 'import json;print(json.load(open("'"${data}"'/flux/state.json"))["message"])')"
check "the log never shows the admin password" "0" "$(grep -c "ServerAdminPassword=$(flux-ase admin-password)" "${logf}")"

# --- Steam updates: the depot cache lives on the install volume ----------------------------------
# One container start: until the server runs, then a stop. $1 = the log.
start_once() {
  /opt/flux/flux-entrypoint.sh >"$1" 2>&1 &
  local pid=$!
  wait_for 'grep -q "\"running\"" ${data}/flux/state.json' 90
  kill -TERM "${pid}"
  wait_for '! kill -0 '"${pid}"' 2>/dev/null' 30
}
srv=/mnt/ase/server
acf="${srv}/steamapps/appmanifest_376030.acf"
buildid() { awk -F'"' '$2 == "buildid" { print $4 }' "${acf}"; }
check "SteamCMD's depot cache is on the install volume" "${srv}/flux-steam/depotcache" "$(readlink "${HOME}/.local/share/Steam/depotcache")"
check "with the installed build's manifest" "0" "$(status test -f "${srv}/flux-steam/depotcache/376031_100.manifest")"
# A new container (SteamCMD's own folder starts empty) and a new build on Steam.
rm -rf "${HOME}/.local/share/Steam/depotcache"
echo 200 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry3.log
check "a new container updates from the kept cache" "200" "$(buildid)"
check "in one SteamCMD call" "1" "$(grep -c -- '+app_update' /tmp/steamcmd-calls)"
# An install whose cache is gone: Steam refuses its manifest. There is no fallback (the install is
# 23 GB): the old build is kept and started, and the log says why.
rm -f "${srv}/flux-steam/depotcache"/*
echo 300 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry4.log
check "an install without its cached manifest stays on its build" "200" "$(buildid)"
check "the log names the refused build" "1" "$([ "$(grep -c 'Steam refused the manifest of build 200' /tmp/entry4.log)" -ge 1 ] && echo 1 || echo 0)"
check "and the server starts on it" "1" "$(grep -c 'starting the build already installed' /tmp/entry4.log)"
# An empty linked cache (a new container) with the game installed: one validate run fills it, once.
# A Workshop manifest alone does not count as filled.
rm -f "${srv}/flux-steam/depotcache"/*
: >"${srv}/flux-steam/depotcache/346110_77.manifest"
echo 200 >/tmp/standin-build
: >/tmp/steamcmd-calls
start_once /tmp/entry6.log
check "an empty cache with the game installed: the first call validates" "1" "$(grep -c -- '+app_update 376030 +app_update 376030 validate' /tmp/steamcmd-calls)"
check "the log says why" "1" "$(grep -c 'the depot cache is empty: one validate run to fill it' /tmp/entry6.log)"
check "and the game's manifest is back" "0" "$(status test -f "${srv}/flux-steam/depotcache/376031_200.manifest")"
: >/tmp/steamcmd-calls
start_once /tmp/entry7.log
check "the next start does not validate again" "0" "$(grep -c 'validate' /tmp/steamcmd-calls)"
check "and still updates in one call" "1" "$(grep -c -- '+app_update' /tmp/steamcmd-calls)"
check "without the empty-cache line" "0" "$(grep -c 'the depot cache is empty' /tmp/entry7.log)"
# A stop during the Steam download is a stop (exit 0), not "could not be prepared" (exit 42).
touch /tmp/standin-slow
: >/tmp/steamcmd-calls
/opt/flux/flux-entrypoint.sh >/tmp/entry5.log 2>&1 &
entry5=$!
wait_for '[ -s /tmp/steamcmd-calls ]' 30
kill -TERM "${entry5}"
wait "${entry5}"
check "a stop during the Steam download exits 0" "0" "$?"
check "and is not reported as a failed install" "0" "$(grep -c 'could not be prepared' /tmp/entry5.log)"
check "the state is stopped" "stopped" "$(python3 -c 'import json;print(json.load(open("'"${data}"'/flux/state.json"))["state"])')"
rm -f /tmp/standin-slow /tmp/standin-build

# --- flux.log is local; the banner ----------------------------------------------------------------
check "flux.log is on the install volume" "0" "$(status test -s "${logf}")"
check "and not on the synced data volume" "1" "$(status test -e "${data}/flux/flux.log")"
check "the banner is in the container output" "0" "$(status grep -q 'ARK: Survival Evolved server image by FluxCloud - https://runonflux.com' /tmp/entry.log)"
check "and in flux.log" "0" "$(status grep -q 'Host this and 30+ other games in one click: https://runonflux.com/games' "${logf}")"
check "at the container start and again for each generation" "1" "$([ "$(grep -c 'server image by FluxCloud' /tmp/entry.log)" -ge 2 ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ] || { echo '--- entrypoint log'; cat /tmp/entry.log; exit 1; }
