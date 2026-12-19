# ase-server-flux

The ARK: Survival Evolved dedicated server for [Flux](https://runonflux.io), as
`runonflux/ase-server-flux`. The game's Linux server (Steam app 376030, ~23 GB), installed and
updated with SteamCMD on every start, under a supervisor that:

- keeps SteamCMD's depot cache on the install volume (`flux-steam/depotcache`): it holds the installed build's
  manifest, which an update starts from and which Steam refuses an anonymous login once a newer build is public
  (the update then ends `state is 0x6`). A stop seen while SteamCMD is not running (or once it returns) is a stop (exit 0), not a crash (exit 42); SteamCMD itself runs in the foreground and is not killed by the stop, so a download still running when Flux's 10 s stop timeout ends is SIGKILLed with the container
- writes `GameUserSettings.ini` and `Game.ini` from the environment and the hub's panel (session
  name, players, password, PvE, rates, difficulty, day/night, breeding, decay, damage, stacks...),
  keeping every line the server or the owner wrote that is not one of ours
- downloads Workshop mods (anonymous) and unpacks them itself, the way the game's Steam client
  does (`.z` chunked zlib, `<id>.mod` from `mod.info` and `modmeta.info`): no arkmanager, no Perl
- keeps the **RCON private** (Source RCON on 127.0.0.1, password = the admin password, made once)
- saves before every stop: `SaveWorld` over RCON, then SIGINT. ARK then hangs about a minute and
  dies with signal 11 (measured, every time); the world is on disk by then
- follows game updates and mod updates: warns players in chat over RCON, then restarts
- keeps **each map in its own save folder** (`Saved/SavedArks/<Map>/`, ARK's `?AltSaveDirectoryName`):
  its world, players and tribes, so characters do not travel between maps; servers from 1.0.0/1.0.1
  are moved on their first start (the shared players and tribes copied beside every world)
- prunes ARK's dated world copies (`<Map>_DD.MM.YYYY_HH.MM.SS.ark`, never deleted by the game) to the
  newest `FLUX_DATED_KEEP` (4) per map
- makes backups every 6 hours and on a start (not when the last is under an hour old); keeps the
  newest 10 plus always the newest older than a day and older than a week; restores one on request
  (a safety backup first)
- does not retry a game or mod update that failed to download for 6 hours (no restart loop)
- gives the hub JSON status and RCON (`flux-ase`)

## Volumes

| Path | Flux mount | What |
|---|---|---|
| `/mnt/ase/data` | `g:` (synced) | `Saved/` (the install's `ShooterGame/Saved` links here: `SavedArks/` with the world, players and tribes, `Config/LinuxServer/*.ini`), `cluster/` when `ASE_CLUSTER_ID` is set, and `flux/` (state, backups) |
| `/mnt/ase/server` | `ml:server` (local) | the game (~22 GB) and the unpacked mods, downloaded again on a new node; also `flux-logs/flux.log`, our supervisor log (5 MB, then one `.1`): local, never synced |

## Ports

| Variable | Default | |
|---|---|---|
| `ASE_PORT` | 7777/udp | the game; **the next port (7778/udp) too** |
| `ASE_QUERY_PORT` | 27015/udp | the Steam query (server list) |

RCON (27020/tcp) stays inside.

## Environment

| Variable | | |
|---|---|---|
| `ASE_MAP` | | `TheIsland` (default), `TheCenter`, `Ragnarok`, `Valguero_P`, `CrystalIsles`, `LostIsland`, `Fjordur`, `ScorchedEarth_P`, `Aberration_P`, `Extinction`, `Genesis`, `Gen2`. Free to host; players need the DLC for the last five. The FIRST map: once the hub's Map tab picks one, that wins (the one exception to env-first) |
| `ASE_SESSION_NAME` | `SessionName` | |
| `ASE_MAX_PLAYERS` | `MaxPlayers` | |
| `ASE_PASSWORD` | `ServerPassword` | no `?` |
| `ASE_PVE` | `serverPVE` | |
| `ASE_XP`, `ASE_TAMING`, `ASE_HARVEST` | rates | |
| `ASE_DIFFICULTY` | `OverrideOfficialDifficulty` | 5 = level 150 wild dinos |
| `ASE_MODS` | `ActiveMods` | Workshop IDs or links |
| `ASE_ADMIN_PASSWORD` | `ServerAdminPassword` | unset: made once and kept |
| `ASE_BATTLEYE` | | `true` = BattlEye on (default off) |
| `ASE_CROSSPLAY` | `-crossplay -PublicIPForEpic` | Epic players; vanilla only (Epic cannot use mods). Measured: the Linux server then connects to Epic's services; an Epic client joining is untested |
| `ASE_RESTART_TIME` | | `HH:MM`, a daily restart with warnings |

A variable that is set but EMPTY counts as unset (the marketplace writes declared parameters even
when left blank). Panel-only settings (no variable): a Workshop map (`modMap`, `-MapModID`) and
transfers between this server's maps (`mapTransfers`: a one-server cluster in `Saved/clusters`).

## For the hub

| Command | |
|---|---|
| `flux-ase status` | `state`, `players` (`name`, `id`), `map`, `name`, `max_players`, `mods`, `build`, `rcon`, `pending` |
| `flux-ase rcon <command...>` | `ListPlayers`, `SaveWorld`, `Broadcast <text>`, `ServerChat <text>`, `KickPlayer <id>`, `BanPlayer <id>`, `UnbanPlayer <id>`, `DestroyWildDinos`, `SetTimeOfDay HH:MM`, `GetChat`... |
| `flux-ase settings` / `set-settings '<json>'` | every setting with its source; `map` too; the admin password |
| `flux-ase mods` / `set-mods '{"mods": [...]}'` | |
| `flux-ase saves` | the worlds on disk (one `.ark` per map: switching maps keeps each one), players, tribes, the game's `.bak` copies and our backups |
| `flux-ase saves` | each map's folder (world, players, tribes, dated copies, ARK's .bak), disk use |
| `flux-ase backups` / `restore <file>` | our backups; a restore is applied before the next start, only after a safety backup, and its outcome is `lastRestore` in `status` |
| `flux-ase restart` | |

## Measured (build 21241282, ARK 361.7)

- 22.9 GB download; TheIsland up in 60-70 s cold, ~42 s warm; 4.8-6.5 GB RAM empty.
- SIGTERM, SIGINT and `DoExit` all save, then hang ~60 s and die with signal 11 (exit 139).
- **A GameUserSettings.ini written before the first start is overwritten** with ARK's defaults
  ("ARK #546145", 70 players, no admin password, so no RCON). The session name, players and
  passwords therefore go on the launch URL (ARK writes them back into the ini); the rest stays in
  the ini, where later starts keep it.
- `docker stop`: the world is saved within the first second; Docker then kills ARK in its hang.
- A Workshop mod (Awesome SpyGlass, 1404697612) downloaded, unpacked and loaded: the server
  started with it in ActiveMods.
- `ShooterGame.log` stays empty and `-log` prints nothing: readiness is the RCON answering.
- `app_update` answers "Missing configuration" now and then: `app_info_update 1` and a second
  `app_update` in the same run.

## Versions

- **1.2.1** (2026-12-19): game updates after a re-created container: SteamCMD's depotcache is kept on the install volume (`flux-steam/depotcache`) so the installed build's manifest survives a container re-creation; when that cache holds no manifest of the game itself, a Workshop manifest `346110_*` does not count (every server after this release, since a plain start that finds the game up to date does not refill it) one `validate` run fills it. A stop seen while SteamCMD is not running is a stop (exit 0), not a crash (exit 42). No `state is 0x6` fresh-install fallback: this install is too large to hold two copies.
- **1.2.0** (2026-11-27): the game can run on a Steam beta branch, such as `preaquatica` (the build before the Aquatica update).
  - `flux-ase set-settings '{"steamBranch": "preaquatica"}'` (the hub's Game Version card does this); `public`, blank or
    null is the default. It is kept in `settings.json`, so it needs no spec update and applies on the next start.
  - The SteamCMD line gets `-beta <branch>` on both `app_update`s only for a beta; on the default it is byte for byte
    what it was. SteamCMD remembers an install's branch, so leaving a beta passes `-beta public` explicitly.
  - A branch Steam does not list (or that needs a password: only anonymous login) is not tried five times: the start says
    so and the install stays where it is. After the update the install's `BetaKey` must be the wanted branch, else it
    counts as a failed attempt.
  - The 30-minute update check compares with the branch the install is on, not always `public`.
  - `flux-ase status` reports `branch` (installed) and `wantedBranch`; `flux-ase settings` reports `steamBranch` and
    `installedBranch`. The hub shows the card only when `steamBranch` is there.
  - Going back to an older build with a world saved by a newer one may not load: take a backup first.
- **1.1.1** (2026-11-16): a Workshop mod that "the download failed" on every start now downloads.
  - SteamCMD refuses an item whose entry in `appworkshop_346110.acf` is stuck at `BytesDownloaded 0`, and the
    entry survives a restart and a delete + re-add of the mod (3 tickets, 29 Oct to 16 Nov). After a failed
    attempt `sync-mods` moves the whole acf to `appworkshop_346110.acf.stuck`, asks again only for the mods still
    missing, and keeps the versions SteamCMD had recorded.
  - The log line for a failed download now carries SteamCMD's own `ERROR!` line (it was the `Starting` line of
    steamcmd.sh).

- **1.1.0** (2026-11-01): every ARK option the hub can set.
  - `scripts/catalog.json` is the one list of 280 `GameUserSettings.ini` / `Game.ini` settings, taken from
    ark.wiki.gg/wiki/Server_configuration (ASE column), including the indexed per-level stat keys
    (`PerLevelStatsMultiplier_*[n]`, `PlayerBaseStatMultipliers[n]`, `MutagenLevelBoost[n]`). The hub's Server
    Settings tab is built from a copy of it.
  - `launch` (32 known dash flags such as `-ForceAllowCaveFlyers`, `-culture=`, `-ActiveEvent=`) and `extraArgs`
    (any other `-Flag`) in `flux-ase set-settings`: stored in `settings.json`, printed by `apply` as `ARG`
    lines, so no spec change is needed. Flags the image owns (`-Port`, `-NoBattlEye`, `-MapModID`,
    `-clusterid`...) are refused, with the reason.
  - `lists`: 15 repeated-key `Game.ini` lists (item stack limits, engram changes, per-creature damage,
    resistance, speed and stamina, spawn weights, replacements, breeding/taming/transfer blocks) as typed
    entries; the image renders the lines and rewrites every line of a key it manages, leaving keys it never
    touched alone. An emptied list deletes its lines once. `flux-ase settings` reports `listSchemas`.
    Not covered: order-dependent lists (`LevelExperienceRampOverrides`, `OverridePlayerLevelEngramPoints`)
    and the nested ones (supply crates, crafting costs, spawn containers).
  - `set-settings` with `null` for a setting deletes its line from the ini (back to the game's default).
  - ini section and key names are matched case-insensitively; whole-number settings refuse a fraction.
- **1.0.6** (2026-10-28): the ini files and their folder are open to FluxOS's file editor (they were root 0600, so editing `Game.ini` said "access denied"); repaired at every start and after every game exit.
- **1.0.5** (2026-10-20): `flux.log` moved off the synced data volume to `/mnt/ase/server/flux-logs/flux.log`
  (5 MB, one `.1`; an old one is moved there once); start-up banner at the container start and on
  every generation; the Monday CI run also builds when commits touching the image inputs are not
  published yet (`.github/ci/needs-rebuild.sh`).
- **1.0.4** (2026-10-19): a restore never loses a backup or the current world: the backup it
  waits for is never pruned, nothing is touched when the safety backup fails, and the outcome is
  in `flux-ase status` (`lastRestore`) for the panel. Changes saved from the panel while the
  server was still starting are applied by a restart once it is up (`flux-ase pending`).
- **1.0.3** (2026-10-18): built on the base pinned by digest and with Ubuntu's pending updates
  applied; the scheduled CI run publishes only when there is something to apply
  (`.github/ci/needs-rebuild.sh`), because every new `:latest` restarts every server.
- **1.0.2** (2026-10-11): one save folder per map (with the migration of a flat layout); dated
  world copies pruned and left out of backups; backups not on every start, a retention that keeps
  a day-old and a week-old one; `flux-ase backups` / `restore`; failed game/mod updates not retried
  for 6 h; mods downloaded only when the Workshop has a newer version, the download removed once
  unpacked, the installed version taken from SteamCMD's record; Epic (EOS) ids in ListPlayers;
  `|` refused in RCON commands; a Workshop map (`-MapModID`) and transfers between this server's
  maps; passwords masked in our log; "Saved and stopped" only when ARK confirmed the save; the
  state reset at boot; empty env values count as unset; `ASE_CLUSTER_ID` removed.

- **1.0.1** (2026-10-11): `flux-ase saves` (the hub's Map tab lists the worlds and backups); the panel's map wins over `ASE_MAP`, which is the first map.
- **1.0.0** (2026-10-11): first release.
