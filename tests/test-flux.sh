#!/bin/bash
# Unit tests: the pure decisions in flux-lib.sh and the A2S client against a fake server.
# No Docker, no Proton, no game. Run from the repository root.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

# shellcheck source=scripts/flux-lib.sh
FLUX_LOG="" source scripts/flux-lib.sh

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

# Every script parses: a script that does not is a helper that silently never runs (the mods
# watch once lost a quote and only the supervisor's own end-of-generation check was left).
for f in scripts/*.sh; do
  check "${f} parses" "0" "$(status bash -n "${f}")"
done

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"; kill "${fake_pid:-}" 2>/dev/null' EXIT

# --- Restart time ------------------------------------------------------------------------------
check "no files: installing" "installing" "$(flux_boot_phase 0 0)"
check "files, no process: starting" "starting" "$(flux_boot_phase 1 0)"
check "process up: loading" "loading" "$(flux_boot_phase 1 1)"
check "05:00 is minute 300" "300" "$(flux_restart_minute_of_day 05:00)"
check "5:07 is minute 307" "307" "$(flux_restart_minute_of_day 5:07)"
check "23:59 is the last minute" "1439" "$(flux_restart_minute_of_day 23:59)"
check "00:08 is not octal" "8" "$(flux_restart_minute_of_day 00:08)"
check "24:00 is refused" "1" "$(status flux_restart_minute_of_day 24:00)"
check "05:60 is refused" "1" "$(status flux_restart_minute_of_day 05:60)"
check "empty means no restart" "1" "$(status flux_restart_minute_of_day '')"
check "a cron line is refused" "1" "$(status flux_restart_minute_of_day '0 5 * * *')"

check "an hour ahead" "3600" "$(flux_seconds_until 300 240 0)"
check "the seconds already past count" "3570" "$(flux_seconds_until 300 240 30)"
check "earlier today means tomorrow" "82800" "$(flux_seconds_until 300 360 0)"
check "due this very minute means tomorrow" "86370" "$(flux_seconds_until 300 300 30)"
check "exactly now means tomorrow" "86400" "$(flux_seconds_until 300 300 0)"

# --- Waiting for players -----------------------------------------------------------------------
check "max wait defaults to 60" "60" "$(flux_max_wait_minutes '')"
check "max wait is capped at 180" "180" "$(flux_max_wait_minutes 999)"
check "max wait of 0 is allowed" "0" "$(flux_max_wait_minutes 0)"
check "max wait 08 is not octal" "8" "$(flux_max_wait_minutes 08)"
check "a non-number max wait is 60" "60" "$(flux_max_wait_minutes soon)"

check "nobody online restarts" "restart" "$(flux_restart_decision 0 0 60)"
check "players online wait" "wait" "$(flux_restart_decision 3 0 60)"
check "still waiting at 59" "wait" "$(flux_restart_decision 1 59 60)"
check "the wait runs out" "restart" "$(flux_restart_decision 1 60 60)"
check "max wait 0 never waits" "restart" "$(flux_restart_decision 5 0 0)"
check "no answer restarts" "restart" "$(flux_restart_decision '' 0 60)"
check "garbage restarts" "restart" "$(flux_restart_decision 'x' 0 60)"

# --- Watchdog ----------------------------------------------------------------------------------
# The kernel's own format, header line included. 3D15 is 15637.
cat >"${tmp}/udp" <<'T'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
  412: 00000000:3D15 00000000:0000 07 00000000:00000000 00:00000000 00000000 10000        0 1234 2 0000000000000000 0
  500: 0100007F:A3D1 00000000:0000 07 00000000:00000000 00:00000000 00000000 10000        0 1235 2 0000000000000000 0
T
cat >"${tmp}/udp6" <<'T'
  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
   12: 00000000000000000000000000000000:3D16 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000 10000        0 99 2 0000000000000000 0
T
: >"${tmp}/udp-empty"
check "the query port is bound" "0" "$(status flux_port_bound 15637 "${tmp}/udp" "${tmp}/udp6")"
check "bound on IPv6 only" "0" "$(status flux_port_bound 15638 "${tmp}/udp" "${tmp}/udp6")"
check "a port nobody has" "1" "$(status flux_port_bound 27015 "${tmp}/udp" "${tmp}/udp6")"
check "a remote port does not count" "1" "$(status flux_port_bound 0 "${tmp}/udp-empty")"
check "41937 (A3D1) is not 15637 (3D15)" "1" "$(status flux_port_bound 15637 "${tmp}/udp6" "${tmp}/udp-empty")"

check "a healthy server" "ok" "$(flux_watchdog_verdict 0 0 3 600)"
check "port gone two checks" "ok" "$(flux_watchdog_verdict 2 0 3 600)"
check "port gone three checks" "unbound" "$(flux_watchdog_verdict 3 0 3 600)"
check "silent nine minutes" "ok" "$(flux_watchdog_verdict 0 540 3 600)"
check "silent ten minutes" "unresponsive" "$(flux_watchdog_verdict 0 600 3 600)"
check "the silence rule turned off" "ok" "$(flux_watchdog_verdict 0 99999 3 0)"

# --- Update validation -------------------------------------------------------------------------
check "a container's first start validates" "0" "$(status flux_update_validates '')"
check "a crash validates" "0" "$(status flux_update_validates 'the server ended on its own')"
check "the watchdog validates" "0" "$(status flux_update_validates 'watchdog: the query port 15637 has not been bound for 3 checks')"
check "the daily restart does not" "1" "$(status flux_update_validates 'scheduled restart at 05:00')"

# --- Restart budget ----------------------------------------------------------------------------
check "old restarts age out" "900 950" "$(flux_restarts_in_window 1000 200 100 700 900 950)"
check "no history" "" "$(flux_restarts_in_window 1000 200)"
check "a scheduled restart is not counted" "1" "$(status flux_restart_counts 'scheduled restart at 05:00')"
check "a crash is counted" "0" "$(status flux_restart_counts 'the server ended on its own')"
check "a watchdog restart is counted" "0" "$(status flux_restart_counts 'watchdog: the server has not answered the player query for 10 minutes')"

# --- The game's process -------------------------------------------------------------------------
matches() { printf '%s\n' "$1" | grep -cE "${FLUX_GAME_PATTERN}"; }
check "Wine's game process matches" "1" "$(matches 'Z:\home\steam\enshrouded\enshrouded_server.exe')"
check "and as Proton named it" "1" "$(matches 'X:\enshrouded\enshrouded_server.exe')"
check "Wine's launcher does not" "0" "$(matches 'wine Z:\home\steam\enshrouded\enshrouded_server.exe')"
check "Proton's launcher does not" "0" "$(matches '/home/steam/steamcmd/compatibilitytools.d/GE-Proton10-26/proton run /home/steam/enshrouded/enshrouded_server.exe')"
check "the image's own entrypoint does not" "0" "$(matches '/bin/bash /home/steam/entrypoint.sh enshrouded_server.exe')"
check "Wine's services match the sweep" "1" "$(printf '%s\n' 'C:\windows\system32\services.exe' | grep -cE "${FLUX_WINE_SERVICES_PATTERN}")"
check "the game is not one of them" "0" "$(printf '%s\n' 'X:\enshrouded\enshrouded_server.exe' | grep -cE "${FLUX_WINE_SERVICES_PATTERN}")"
check "a lookalike name does not" "0" "$(matches 'X:\enshrouded\enshrouded_serverXexe')"

# --- enshrouded_server.json --------------------------------------------------------------------
: >"${tmp}/empty.json"
printf '{"queryPort": 16000, "name": "x"}' >"${tmp}/ok.json"
printf '{"name": "x"}' >"${tmp}/noport.json"
printf '{"queryPort": "abc"}' >"${tmp}/badport.json"
printf '{"name": ' >"${tmp}/broken.json"
check "a missing file" "missing" "$(flux_config_state "${tmp}/nope.json")"
check "FluxOS's empty file mount" "empty" "$(flux_config_state "${tmp}/empty.json")"
check "a valid file" "ok" "$(flux_config_state "${tmp}/ok.json")"
check "a broken file" "invalid" "$(flux_config_state "${tmp}/broken.json")"
check "the port the file sets" "16000" "$(flux_query_port "${tmp}/ok.json")"
check "no port in the file" "15637" "$(flux_query_port "${tmp}/noport.json")"
check "a port that is not a number" "15637" "$(flux_query_port "${tmp}/badport.json")"
check "an empty file" "15637" "$(flux_query_port "${tmp}/empty.json")"
check "no file" "15637" "$(flux_query_port "${tmp}/nope.json")"

# --- FLUX_QUERY_PORT -----------------------------------------------------------------------------
check "41234 is a port" "0" "$(status flux_valid_port 41234)"
check "0 is not" "1" "$(status flux_valid_port 0)"
check "65536 is not" "1" "$(status flux_valid_port 65536)"
check "a word is not" "1" "$(status flux_valid_port abc)"
check "an empty file gets the port alone" '{"queryPort": 41234}' "$(flux_config_with_port "${tmp}/empty.json" 41234)"
check "a missing file too" '{"queryPort": 41234}' "$(flux_config_with_port "${tmp}/nope.json" 41234)"
check "a leading zero is not octal" '{"queryPort": 41234}' "$(flux_config_with_port "${tmp}/empty.json" 041234)"
check "another port is replaced" "41234" "$(flux_config_with_port "${tmp}/ok.json" 41234 | jq -r .queryPort)"
check "and nothing else changes" "x" "$(flux_config_with_port "${tmp}/ok.json" 41234 | jq -r .name)"
check "the same port means no write" "1" "$(status flux_config_with_port "${tmp}/ok.json" 16000)"
check "no port in the file gets one" "41234" "$(flux_config_with_port "${tmp}/noport.json" 41234 | jq -r .queryPort)"
check "a broken file is left alone" "1" "$(status flux_config_with_port "${tmp}/broken.json" 41234)"
printf '{"name":"Mine","queryPort":15637,"userGroups":[{"name":"Admin","password":"pw"}],"gameSettings":{"enemyDamageFactor":2}}' >"${tmp}/full.json"
check "groups survive" "pw" "$(flux_config_with_port "${tmp}/full.json" 50000 | jq -r '.userGroups[0].password')"
check "game settings survive" "2" "$(flux_config_with_port "${tmp}/full.json" 50000 | jq -r '.gameSettings.enemyDamageFactor')"

# --- A2S client, against a fake Steam query server ---------------------------------------------
cat >"${tmp}/fake.py" <<'PY'
import socket, struct, sys
mode, players = sys.argv[1], int(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1], flush=True)
H = b"\xff\xff\xff\xff"
info = (H + b"\x49\x11" + b"Enshrouded Server\x00" + b"map\x00" + b"enshrouded\x00"
        + b"Enshrouded\x00" + struct.pack("<h", 0) + bytes([players, 16, 0]) + b"dw\x01")
while True:
    data, addr = s.recvfrom(4096)
    if mode == "silent":
        continue
    if mode == "garbage":
        s.sendto(b"hello", addr)
    elif mode == "challenge" and not data.endswith(b"\x01\x02\x03\x04"):
        s.sendto(H + b"\x41\x01\x02\x03\x04", addr)
    else:
        s.sendto(info, addr)
PY
fake() { # mode, players -> starts the fake, sets ${port}
  kill "${fake_pid:-}" 2>/dev/null
  rm -f "${tmp}/port"
  python3 "${tmp}/fake.py" "$1" "$2" >"${tmp}/port" &
  fake_pid=$!
  for _ in $(seq 50); do [ -s "${tmp}/port" ] && break; sleep 0.1; done
  port="$(cat "${tmp}/port")"
}
fake plain 3
check "players from a plain reply" "3" "$(python3 scripts/flux-a2s.py "${port}")"
fake challenge 7
check "players after a challenge" "7" "$(python3 scripts/flux-a2s.py "${port}")"
fake plain 0
check "an empty server" "0" "$(python3 scripts/flux-a2s.py "${port}")"
fake garbage 0
check "a reply that is not A2S exits 2" "2" "$(status python3 scripts/flux-a2s.py "${port}")"
fake silent 0
check "no reply exits 1" "1" "$(status python3 scripts/flux-a2s.py "${port}")"
kill "${fake_pid}" 2>/dev/null

# --- Mods: the decisions -------------------------------------------------------------------------
check "no mods is off" "off" "$(flux_mods_mode 0 '' '' '')"
check "mods load" "on" "$(flux_mods_mode 2 abc '' '')"
check "the set that failed is safe mode" "safe" "$(flux_mods_mode 2 abc abc '')"
check "a changed set is tried again" "on" "$(flux_mods_mode 2 abd abc '')"
check "FLUX_MODS_DISABLED wins" "off" "$(flux_mods_mode 2 abc '' 1)"
check "a broken count is off" "off" "$(flux_mods_mode x abc '' '')"
check "a traceback becomes one line" "boom stack traceback: [C]: in ?" "$(printf 'boom\nstack traceback:\n\t[C]: in ?\n' | flux_one_line)"
check "safe mode holds for the same EML" "abc" "$(flux_mods_safe_for abc 0.1.2 0.1.2)"
check "a safe mode from before versions holds" "abc" "$(flux_mods_safe_for abc '' 0.1.2)"
check "another EML gets the set one more try" "" "$(flux_mods_safe_for abc 0.1.2 0.1.3)"
check "mods on never restores" "1" "$(status flux_mods_restore_needed on abc 1)"
check "off after EML patched restores" "0" "$(status flux_mods_restore_needed off abc 0)"
check "off with EML's backup restores" "0" "$(status flux_mods_restore_needed off '' 1)"
check "safe mode restores" "0" "$(status flux_mods_restore_needed safe abc 1)"
check "a vanilla install is left alone" "1" "$(status flux_mods_restore_needed off '' 0)"
check "boot: an EML error fails at once" "failed" "$(flux_mods_boot_verdict 3 1800 1 0)"
check "boot: the port means loaded" "loaded" "$(flux_mods_boot_verdict 30 1800 0 1)"
check "boot: a bound port wins over a logged error" "loaded" "$(flux_mods_boot_verdict 30 1800 1 1)"
check "boot: still loading waits" "wait" "$(flux_mods_boot_verdict 30 1800 0 0)"
check "boot: too long fails" "failed" "$(flux_mods_boot_verdict 1800 1800 0 0)"
check "mods restarts do not count" "1" "$(status flux_restart_counts 'mods: EML stopped the server')"
check "mods restarts validate" "0" "$(status flux_update_validates 'mods: EML stopped the server')"

# --- Mods: reading the library, as EML would -----------------------------------------------------
lib="${tmp}/lib" run="${tmp}/run"
mkdir -p "${lib}" "${run}"
mkzip() { # zip path, then name=content pairs
  local out="$1"
  shift
  python3 - "${out}" "$@" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for pair in sys.argv[2:]:
        name, _, content = pair.partition("=")
        z.writestr(name, content)
PY
}
manifest() { printf '{"id":"%s","name":"%s","version":"%s","capabilities":["patch"]%s}' "$1" "$1" "$2" "${3:-}"; }
mkzip "${lib}/good.zip" "mod.json=$(manifest good 1.2.0)" "src/mod.lua=print(1)"
mkzip "${lib}/off.zip.disabled" "mod.json=$(manifest off 1.0.0)" "src/mod.lua=print(1)"
mkzip "${lib}/nested.zip" "nested/mod.json=$(manifest nested 1.0.0)"
mkzip "${lib}/badver.zip" "mod.json=$(manifest badver 1.0)"
mkzip "${lib}/badid.zip" "mod.json=$(manifest Bad.Id 1.0.0)"
mkzip "${lib}/EMBER.zip" "mod.json=$(manifest EMBER 1.0.0)"
mkzip "${lib}/badcap.zip" 'mod.json={"id":"badcap","name":"x","version":"1.0.0","capabilities":["fly"]}'
mkzip "${lib}/notjson.zip" "mod.json={nope"
mkzip "${lib}/zz-dup.zip" "mod.json=$(manifest good 2.0.0)"
mkzip "${lib}/needs.zip" "mod.json=$(manifest needs 1.0.0 ',"dependencies":[{"id":"absent","version":"^1"}]')"
mkzip "${lib}/needs-good.zip" "mod.json=$(manifest needsgood 1.0.0 ',"dependencies":[{"id":"good","version":"^2"}]')"
mkdir -p "${lib}/folder-mod/src" && manifest folder 0.1.0 >"${lib}/folder-mod/mod.json"
printf 'not a mod' >"${lib}/readme.txt"
printf 'x' >"${lib}/.hidden.zip"
python3 scripts/flux-mods.py plan "${lib}" >"${tmp}/plan.json"
state() { jq -r --arg e "$1" '.mods[] | select(.entry == $e) | .state' "${tmp}/plan.json"; }
check "a good zip loads" "active" "$(state good.zip)"
check "a .disabled zip is off" "off" "$(state off.zip.disabled)"
check "mod.json in a subfolder is refused" "invalid" "$(state nested.zip)"
check "a two-part version is refused" "invalid" "$(state badver.zip)"
check "an id with a dot is refused" "invalid" "$(state badid.zip)"
check "an id with capitals loads (EMBER)" "active" "$(state EMBER.zip)"
check "an unknown capability is refused" "invalid" "$(state badcap.zip)"
check "broken JSON is refused" "invalid" "$(state notjson.zip)"
check "the second of one id (by name) is refused" "duplicate" "$(state zz-dup.zip)"
check "a missing dependency is refused" "missing-dependency" "$(state needs.zip)"
check "a dependency at another version only warns" "active" "$(state needs-good.zip)"
check "and the warning says so" "wants good ^2, installed is 1.2.0" \
  "$(jq -r '.mods[] | select(.entry == "needs-good.zip") | .warning' "${tmp}/plan.json")"
check "a folder mod loads" "active" "$(state folder-mod)"
check "other files are not mods" "" "$(state readme.txt)"
check "hidden entries are skipped" "" "$(state .hidden.zip)"
check "what loads" "EMBER.zip folder-mod good.zip needs-good.zip" "$(jq -r '.active | join(" ")' "${tmp}/plan.json")"
fp1="$(jq -r .fingerprint "${tmp}/plan.json")"
check "a fingerprint names the set" "16" "${#fp1}"
mkzip "${lib}/good.zip" "mod.json=$(manifest good 1.2.0)" "src/mod.lua=print(2)"
check "changing a mod changes the fingerprint" "1" "$([ "$(python3 scripts/flux-mods.py plan "${lib}" | jq -r .fingerprint)" != "${fp1}" ] && echo 1)"
check "nothing to load, no fingerprint" "" "$(python3 scripts/flux-mods.py plan "${tmp}/nothing" | jq -r .fingerprint)"

# --- Mods: the folder EML reads ------------------------------------------------------------------
printf 'x' >"${run}/notes.txt"
mkzip "${run}/handmade.zip" "mod.json=$(manifest handmade 1.0.0)"
check "a mod put there by hand moves into the library" "handmade.zip" "$(python3 scripts/flux-mods.py adopt "${lib}" "${run}")"
check "and is in the library" "1" "$([ -f "${lib}/handmade.zip" ] && echo 1)"
python3 scripts/flux-mods.py plan "${lib}" >"${tmp}/plan.json"
python3 scripts/flux-mods.py sync "${lib}" "${run}" "${tmp}/plan.json" >/dev/null
check "sync leaves exactly what loads" "EMBER.zip folder-mod good.zip handmade.zip needs-good.zip" "$(find "${run}" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')"
check "and records it" '["EMBER.zip", "folder-mod", "good.zip", "handmade.zip", "needs-good.zip"]' "$(cat "${run}/.flux-synced.json")"
check "a second sync copies nothing" "" "$(python3 scripts/flux-mods.py sync "${lib}" "${run}" "${tmp}/plan.json")"
mv "${lib}/good.zip" "${lib}/good.zip.disabled"
check "our copy of a mod turned off is never adopted back" "" "$(python3 scripts/flux-mods.py adopt "${lib}" "${run}")"
check "it stays off in the library" "1" "$([ -f "${lib}/good.zip.disabled" ] && [ ! -e "${lib}/good.zip" ] && echo 1)"
mkzip "${run}/byhand.zip" "mod.json=$(manifest byhand 1.0.0)"
python3 scripts/flux-mods.py clear "${run}" >/dev/null
check "clear removes only our copies" "byhand.zip" "$(find "${run}" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')"

# --- Mods: EML's log and the status file ---------------------------------------------------------
mkdir -p "${tmp}/emllog"
cat >"${tmp}/emllog/2026-10-14.eml.log" <<'LOG'
{"timestamp":"t","level":"INFO","fields":{"message":"Running mod","mod_id":"good"}}
{"timestamp":"t","level":"INFO","fields":{"message":"Applied 3 patches"}}
not json
LOG
check "the patch count" "3" "$(python3 scripts/flux-mods.py report "${tmp}/emllog" | jq -r .applied)"
check "no errors" "0" "$(python3 scripts/flux-mods.py report "${tmp}/emllog" | jq -r '.errors | length')"
printf '%s\n' '{"timestamp":"t","level":"ERROR","fields":{"message":"Error running mod loader","error":"runtime error: [string \"mods.broken-one\"]:1: boom"}}' >>"${tmp}/emllog/2026-10-14.eml.log"
check "an error is read" "1" "$(python3 scripts/flux-mods.py report "${tmp}/emllog" | jq -r '.errors | length')"
python3 scripts/flux-mods.py status "${tmp}/status.json" "${tmp}/plan.json" safe failed "EML stopped the server" 0.1.2 "${tmp}/emllog"
check "the status names the mod that failed" "broken-one" "$(jq -r .failedMod "${tmp}/status.json")"
check "the status lists every mod" "good" "$(jq -r '.mods["good.zip"].id' "${tmp}/status.json")"
check "the status carries the loader version" "0.1.2" "$(jq -r .loader.version "${tmp}/status.json")"

# --- flux.log: local, rotated, migrated; the start-up banner -------------------------------------
lt="$(mktemp -d)"
rule='====================================================================='
want="$(printf '%s\n %s server image by FluxCloud - https://runonflux.com\n Host this and 30+ other games in one click: https://runonflux.com/games\n%s' "${rule}" "Test Game" "${rule}")"
banner_out="$(FLUX_LOG="${lt}/logs/flux.log" flux_banner "Test Game")"
check "the banner is exactly the FluxCloud text" "${want}" "${banner_out}"
check "the banner is ASCII only" "0" "$(printf '%s' "${banner_out}" | LC_ALL=C grep -c -P '[^\x00-\x7F]')"
check "the banner goes to flux.log too" "${want}" "$(cat "${lt}/logs/flux.log")"
# shellcheck source=scripts/flux-lib.sh
check "flux.log lives in flux/ on the install volume by default" "/x/flux/flux.log" "$(unset FLUX_LOG FLUX_LOG_DIR; FLUX_GAME_DIR=/x; source scripts/flux-lib.sh; echo "${FLUX_LOG}")"
check "an empty FLUX_LOG writes no file" "" "$(FLUX_LOG="" flux_log hello >/dev/null; ls "${lt}/none" 2>/dev/null)"
for i in $(seq 1 40); do FLUX_LOG="${lt}/logs/flux.log" FLUX_LOG_MAX_BYTES=500 flux_log "line number ${i} padding padding padding" >/dev/null; done
check "flux.log rotates to one .1" "1" "$([ -s "${lt}/logs/flux.log.1" ] && echo 1 || echo 0)"
check "and the live file stays under the cap" "1" "$([ "$(stat -c %s "${lt}/logs/flux.log")" -le 600 ] && echo 1 || echo 0)"
check "no second rotated copy" "1" "$(status test -e "${lt}/logs/flux.log.2")"
printf 'old 1\nold 2\n' >"${lt}/old.log"
printf 'new 1\n' >"${lt}/mig.log"
FLUX_LOG="${lt}/mig.log" flux_log_migrate "${lt}/old.log" "${lt}/absent.log"
check "an old flux.log is appended to the new one" "new 1 old 1 old 2" "$(tr '\n' ' ' <"${lt}/mig.log" | sed 's/ $//')"
check "and deleted from the data volume" "1" "$(status test -e "${lt}/old.log")"
check "migrating with nothing to migrate is harmless" "0" "$(FLUX_LOG="${lt}/mig.log" status flux_log_migrate "${lt}/old.log")"
rm -rf "${lt}"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]
