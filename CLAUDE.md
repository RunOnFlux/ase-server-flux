# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A **Docker image repo**: the ARK: Survival Evolved dedicated server for Flux,
`runonflux/ase-server-flux`. steamcmd/steamcmd:ubuntu-24, the game's Linux server, and a
supervisor in bash. Same family as `~/work/theisle-server-flux`.

## Commands

```bash
./tests/test-flux.sh
docker build -t ase-server-flux:local .
./tests/test-image.sh
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x scripts/*.sh tests/*.sh tests/image/*.sh
```

## Things that will bite you

- **ARK hangs ~60 s after its shutdown save, then segfaults.** Save over RCON first, signal, and
  kill after FLUX_STOP_GRACE (20 s). Exit 137/139 after a requested stop is normal.
- **Never publish RCON**; the hub uses it from inside.
- **The ini files are shared with the server.** `set_ini` changes only our keys (case-insensitive)
  and keeps every other line.
- **The launch URL holds only the map and the ports.** Everything else is in the ini, so a `?`
  in a name or password would break nothing; passwords with `?` are refused anyway.
- **Mods: WindowsNoEditor, on Linux too** (arkmanager's default; "Linux mods are known to crash").
  `install_mod` is arkmanager's doExtractMod in Python (with its multi-map offset bug fixed).
- **No log to read**: readiness = RCON answering. ARK writes ShooterGame.log only on exit.
- **`AltSaveDirectoryName` is a URL option** (`?AltSaveDirectoryName=SavedArks/<Map>`); as a dash
  argument it is ignored (measured). Each map's folder holds its own players and tribes.
- **Dated `.ark` copies are never deleted by ARK**: `prune_dated` keeps FLUX_DATED_KEEP.
- **A restore cannot be done by an exec**: `flux-ase restore` records it and restarts; the
  supervisor applies it before the next start (`restore-apply`), after a `pre-restore` backup.
- **`flux.log` is local** (`$FLUX_SERVER_DIR/flux-logs/flux.log`, the `ml:` install volume; 5 MB then one `.1`), never on the synced data volume: a constantly written file there is constant Syncthing traffic. `flux_log_migrate` moves an old one off `data/flux/` at start. `flux_banner` prints the FluxCloud banner at container start and every generation; its text is tested. `state.json` and the backups stay in `data/flux/`.
- **The scheduled CI run publishes only with something to apply** (`.github/ci/needs-rebuild.sh`): urgent security updates, or commits on main since the published `:latest` (label `org.opencontainers.image.revision`) that touch the image inputs; anything else waits for the first Monday of the month.
- **`scripts/catalog.json` is the settings list, and the hub has a copy** (`npm run ase:sync-catalog` in games-website; its test fails when they differ). `flux-ase` is a SYMLINK to `fluxase.py`, so the catalog is found with `realpath`: with plain `__file__` the image knew 4 settings and said nothing (1.1.0 nearly shipped like that; `tests/image/in-container.sh` now checks it). A key's file and section matter: one in the wrong place silently does nothing.
- **Launch flags live in `settings.json` (`launch`, `extraArgs`), never in env**, so they need no spec change and are not locked. `apply` prints them as `ARG` lines; `OWNED_FLAGS` (port, BattlEye, mods, cluster...) are refused. A flag the game does not know is ignored without an error, hence the fixed `LAUNCH` table.
- **ini section and key names are case-insensitive** (`set_ini`, `ini_get`): people write `[/Script/ShooterGame.ShooterGameMode]` and ours is `[/script/shootergame.shootergamemode]`. Repeated-key Game.ini arrays (engrams, spawn weights, XP ramp) are NOT supported by `set_ini`, which keeps one line per key.
- **A Workshop item can be stuck in SteamCMD's acf** (`BytesDownloaded 0` in `appworkshop_346110.acf`): every download of it then fails with `ERROR! Download item failed`, on a volume that downloads other mods fine, and a delete + re-add does not clear it. `cmd_sync_mods` moves the whole acf to `.stuck` after a failed attempt (what worked by hand 3 times; dropping only the item's block or its downloads did not). A minimal planted acf does NOT reproduce it, a real one (made by an earlier download of another mod) does; `tests/test-flux.sh` uses a stand-in SteamCMD that fails on that entry.
- **Steam refuses an anonymous login the manifest of any build but the public one**, and SteamCMD needs the installed build's manifest to update from it. So SteamCMD's `depotcache` (`/root/.local/share/Steam/depotcache`, the image runs as root) is a link to `$FLUX_SERVER_DIR/flux-steam/depotcache` (`flux_link_depotcache`; it lives as long as the install it describes). An update that still ends `state is 0x6` is retried with validate as before and the log names the refused build (`flux_manifest_denied`, from SteamCMD's `logs/content_log.txt`). A new container's linked cache starts EMPTY and a plain `app_update` that finds the app up to date does NOT write the installed build's manifest (measured with real SteamCMD, app 1007: install, update and `validate` do), so without more the next game update would end `0x6`. `update_server` therefore starts the FIRST attempt with `validate` (a re-hash, no download) when the game is installed and `flux_depotcache_filled` finds no game manifest in the cache; once one is there it never validates again. Workshop downloads write `346110_<id>.manifest` into the same folder, so those do not count (the game's depots are 376031 and up); not done under SKIP_UPDATE. There is deliberately NO "install over the top" fallback as in the abiotic/icarus images: the install is ~23 GB and the fallback needs room to download a second copy of what changed. Workshop mods (`workshop_download_item`) are not depot updates and need none of this. `update_server` returns 2 on a stop and `start_generation` passes it on (a stop seen after SteamCMD returns, or between attempts, used to end the container with 42; SteamCMD runs in the foreground, bash is PID 1 and the TERM trap runs only when it exits, nothing kills it, so a real download is SIGKILLed after Flux's 10 s stop timeout).
- **The Steam branch is `settings.json` `steamBranch`** (default public, read by `flux-ase steam-branch` / `steam-branch installed`). The default SteamCMD line must stay byte for byte the old one (a changed line is not a problem, but every published `:latest` redeploys every server). SteamCMD REMEMBERS an install's branch (`BetaKey` in the appmanifest): leaving a beta needs an explicit `-beta public`. A branch Steam does not list is not attempted (it would fail 5 times, each with `validate`) and the install stays on its branch. The update watcher compares with the INSTALLED branch's build, never always `public`.
