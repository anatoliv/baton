#!/bin/bash
# The Mac's Sound Machine on a real, isolated Baton.
#
#   scripts/probe-sound-machine.sh <Baton.app> <evidence-dir>
#
# Launches a probe Baton (its own defaults suite, preference sync off, no real alarms) whose
# Sound Machine plays to the virtual BlackHole 2ch output (BATON_DEBUG_SOUND_MACHINE_OUTPUT;
# the player bar's own picker shows only while library music plays, and a probe has none), so
# nothing reaches the owner's speakers. Without that device the script refuses to run, the app
# refuses to start a sound, and a start that sets any other idle output running is stopped at
# once and fails the run.
# Then, through the probe's MCP server, its accessibility tree and Core Audio: a sound starts
# and runs BlackHole; the player bar's button opens the sheet with every tile; a tile switches
# what plays; Add to Mix adds a layer; the pill shows what plays; stop ends it and the device
# goes quiet. Screenshots of the probe's windows go to <evidence-dir>.
#
# SOUND_MACHINE_PROBE_MODE=ui checks the same sheet with no audio at all: the Sound Machine is
# pointed at a device that does not exist, so every start fails by design, and the run checks
# the tiles, that a tile chooses without playing, Add to Mix, a refused start, and that no
# output device starts running. For when no silent device works (2026-11-05: BlackHole stuck
# in coreaudiod, so handing an engine to it blocked the main thread in AUHAL setDeviceID).
#
# In both modes the sheet's Your Sounds row is checked under the grid: it opens
# straight on Add Sound, From Files takes a bundled fixture (BATON_DEBUG_SOUND_MACHINE_IMPORT_FILE,
# DEBUG only, stands in for the open panel; SOUND_MACHINE_PROBE_IMPORT_FILE picks another), Save
# lists it, a tap chooses it and the row then names it. The probe's sounds live in its own
# redirected support folder, removed with the suite.
#
# What it cannot tell: how it sounds. Recording BlackHole needs a microphone grant this
# script does not ask for.
#
# Build a DEBUG probe under its own bundle id first, so it never shares the owner's Baton's
# ports or notifications:
#   PROBE_BUNDLE_ID=io.tonebox.baton.dev.soundmachine scripts/probe-build.sh <dir>
set -uo pipefail
cd "$(dirname "$0")/.."
. scripts/probe-lib.sh
APP="${1:?Baton.app}"
EVIDENCE="${2:?evidence dir}"
mkdir -p "$EVIDENCE"
EVIDENCE="$(cd "$EVIDENCE" && pwd -P)"
WORK="$(mktemp -d -t baton-sound-machine-probe)"
trap 'rm -rf "$WORK"' EXIT
SUITE="$(probe_new_suite soundmachine)"
DEVICE="${SOUND_MACHINE_PROBE_DEVICE:-BlackHole 2ch}"
MODE="${SOUND_MACHINE_PROBE_MODE:-audio}"
# bash 3.2 reads a quote inside "${x:-...}" as quoting, so the default is set apart.
FIXTURE="$PWD/ios/Tests/BatonMobileUITests/Fixtures/Grandma's Clock.m4a"
IMPORT_FILE="${SOUND_MACHINE_PROBE_IMPORT_FILE:-$FIXTURE}"
[ -f "$IMPORT_FILE" ] || { echo "no file to import at $IMPORT_FILE"; exit 2; }
[ "$MODE" = ui ] && DEVICE="no such device (probe guard)"
PID=""
fail=0
T0=$(date +%s)

AX_BIN="${TMPDIR:-/tmp}/baton-probe-ax-$(shasum scripts/probe-ax.swift | cut -c1-12)"
[ -x "$AX_BIN" ] || xcrun swiftc -O -o "$AX_BIN" scripts/probe-ax.swift || { echo "could not build probe-ax"; exit 2; }

# Every audio output device, one per line: "<running 0|1>\t<name>". Running means some process
# is doing IO on it, which is how a sound reaching a device shows without recording it.
cat > "$WORK/devices.swift" <<'SWIFT'
import CoreAudio
func property<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ empty: T) -> T {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = empty
    var size = UInt32(MemoryLayout<T>.size)
    _ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
    return value
}
var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var size: UInt32 = 0
AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
for id in ids {
    var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var streamSize: UInt32 = 0
    AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize)
    guard streamSize > 0 else { continue }
    let name = property(id, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, "" as CFString) as String
    let running: UInt32 = property(id, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, 0)
    print("\(running == 0 ? 0 : 1)\t\(name)")
}
SWIFT
DEV_BIN="$WORK/devices"
xcrun swiftc -O -o "$DEV_BIN" "$WORK/devices.swift" 2>/dev/null || { echo "could not build the device lister"; exit 2; }

cleanup() {
  [ -n "$PID" ] && probe_mcp_call "$SUITE" sound_machine '{"action":"stop"}' >/dev/null 2>&1
  probe_quit "$PID"
  [ "${KEEP_PROBE:-0}" = 1 ] || probe_cleanup "$SUITE"
  rm -rf "$WORK"
  probe_lock_release
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Any device that was idle before the start and runs now, other than the probe's own, means the
# sound went somewhere audible (a fallback to the system output): stop at once and fail.
quiet_elsewhere() {   # $1 = the step just taken
  local loud
  "$DEV_BIN" > "$WORK/devices-now.txt"
  loud="$(join -t$'\t' -1 2 -2 2 <(sort -t$'\t' -k2 "$EVIDENCE/devices-before.txt") <(sort -t$'\t' -k2 "$WORK/devices-now.txt") \
    | awk -F'\t' -v d="$DEVICE" '$1 != d && $2 == 0 && $3 == 1 { print $1 }')"
  [ -z "$loud" ] && return 0
  machine '{"action":"stop"}' >/dev/null
  verdict "after $1 the sound went only to $DEVICE (it also started: $loud)" 1
  exit 1
}
say() { printf '\n== %s (+%ss)\n' "$1" "$(( $(date +%s) - T0 ))"; }
verdict() { if [ "$2" = 0 ]; then echo "   PASS  $1"; else echo "   FAIL  $1"; fail=1; fi; }
wait_for() {   # $1 = seconds, $2 = shell condition
  local limit=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$limit" ]; do eval "$2" && return 0; sleep 1; done
  return 1
}
machine() { probe_mcp_call "$SUITE" sound_machine "$1" 2>/dev/null; }
field() { /usr/bin/python3 -c 'import json,sys; v=json.loads(sys.stdin.read())
for k in sys.argv[1].split("."):
    if isinstance(v, list): v = v[int(k)] if int(k) < len(v) else None
    elif isinstance(v, dict): v = v.get(k)
    else: v = None
print(json.dumps(v) if isinstance(v, (list, dict)) else v)' "$1" 2>/dev/null; }
texts() { "$AX_BIN" texts "$PID" 2>/dev/null; }
running() { "$DEV_BIN" | awk -F'\t' -v d="$1" '$2 == d { print $1 }'; }
shoot() {
  /usr/bin/swift -e '
import CoreGraphics
let pid = Int(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list where (w[kCGWindowOwnerPID as String] as? Int) == pid {
    print(w[kCGWindowNumber as String] as! Int)
}' "$PID" 2>/dev/null | while read -r wid; do
    screencapture -x -o -l "$wid" "$EVIDENCE/mac-$1-$wid.png" && echo "   screenshot: $EVIDENCE/mac-$1-$wid.png"
  done
}

# The guard is DEBUG-only: a release build (the shipping /Applications/Baton.app included)
# ignores it and would play through the speakers. Refuse anything that does not carry it.
grep -rqa BATON_DEBUG_SOUND_MACHINE_OUTPUT "$APP/Contents/MacOS" \
  && [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null)" != io.tonebox.baton ] \
  || { echo "$APP is not a debug probe build with the output guard; refusing (scripts/probe-build.sh with PROBE_BUNDLE_ID)"; exit 2; }
[ "$MODE" = ui ] || "$DEV_BIN" | cut -f2 | grep -qxF "$DEVICE" || { echo "no output device named \"$DEVICE\"; refusing to play a sound out loud"; exit 2; }
probe_lock_acquire || exit 3

say "launch a probe"
open -n -a "$APP" --env BATON_DEBUG_PREFERENCE_SYNC=off --env BATON_DEBUG_ALARM_SYSTEM=off \
  --env "BATON_DEBUG_SOUND_MACHINE_OUTPUT=$DEVICE" --env "BATON_DEBUG_SOUND_MACHINE_IMPORT_FILE=$IMPORT_FILE" \
  --args -baton.defaultsSuite "$SUITE" || exit 1
wait_for 20 'PID="$(pgrep -f -- "-baton.defaultsSuite $SUITE" | head -1)"; [ -n "$PID" ]'
[ -n "$PID" ] || { echo "probe did not start"; exit 1; }
echo "   pid $PID, suite $SUITE"
wait_for 30 '[ "$(probe_mcp_status "$SUITE")" = 200 ]'; verdict "the probe's MCP server answers" $?

"$DEV_BIN" > "$EVIDENCE/devices-before.txt"
# A device another app already plays to would hide whether the probe reaches it.
[ "$MODE" = ui ] || [ "$(running "$DEVICE")" = 0 ] || { echo "$DEVICE is already in use by another app; refusing"; exit 2; }

say "status before anything plays"
status="$(machine '{"action":"status"}')"
echo "$status" > "$EVIDENCE/status-before.json"
echo "   $status" | cut -c1-300
[ "$(echo "$status" | field playing)" = False ]; verdict "nothing plays at launch" $?
for s in fan hairdryer dryer rain tent thunder ocean lake cave underwater stream waterfall shower fireplace forest frogs crickets summernight wind snowstorm chimes clock purr train intercity airplane; do
  echo "$status" | grep -q "\"$s\"" || { verdict "the build offers $s" 1; }
done

# The Your Sounds row under the grid: Add Sound with none, an import from the
# fixture, the list, a tap choosing it, the row naming it. Leaves that sound chosen.
your_sounds() {
  say "Your Sounds under the grid"
  [ "$("$AX_BIN" title "$PID" sound-machine-your-sounds 2>/dev/null)" = "Your Sounds" ]
  verdict "the row under the grid reads Your Sounds with none yet" $?
  "$AX_BIN" show "$PID" "sound-machine-your-sounds" >/dev/null 2>&1
  "$AX_BIN" press "$PID" "sound-machine-your-sounds" >/dev/null 2>&1
  sleep 2
  texts > "$EVIDENCE/your-sounds-add-texts.txt"
  grep -qx '\[button\] From Files' "$EVIDENCE/your-sounds-add-texts.txt" && grep -qx '\[button\] From a Link' "$EVIDENCE/your-sounds-add-texts.txt"
  verdict "with none, it opens straight on Add Sound (From Files, From a Link)" $?
  shoot your-sounds-add
  "$AX_BIN" press "$PID" "sound-machine-add-from-files" >/dev/null 2>&1
  wait_for 60 'texts | grep -qx "\[button\] Save"'; verdict "From Files prepares the file and offers Preview and Save" $?
  texts > "$EVIDENCE/your-sounds-preview-texts.txt"
  shoot your-sounds-preview
  "$AX_BIN" press "$PID" "sound-machine-import-save" >/dev/null 2>&1
  sleep 2
  now="$(machine '{"action":"status"}')"; echo "   $now" | cut -c1-300
  [ "$(echo "$now" | field custom_sounds.0)" = "Grandma's Clock" ]; verdict "Save keeps it as Grandma's Clock (MCP status lists it)" $?
  texts > "$EVIDENCE/your-sounds-list-texts.txt"
  shoot your-sounds-list
  # The row's identifier is the sound's id; on the list's page its name is the first button with it.
  "$AX_BIN" press "$PID" "Grandma's Clock" >/dev/null 2>&1
  sleep 1
  now="$(machine '{"action":"status"}')"; echo "   $now" | cut -c1-300
  [ "$(echo "$now" | field layers.0.sound)" = custom ] && [ "$(echo "$now" | field layers.0.name)" = "Grandma's Clock" ] && [ "$(echo "$now" | field layers.1)" = None ]
  verdict "a tap in the list chooses it alone, as a tile does" $?
  "$AX_BIN" press "$PID" "sound-machine-custom-done" >/dev/null 2>&1
  sleep 1
  [ "$("$AX_BIN" title "$PID" sound-machine-your-sounds 2>/dev/null)" = "Your Sounds · Grandma's Clock" ]
  verdict "the row names the chosen sound" $?
  shoot your-sound-chosen
  by_name="$(machine '{"action":"start","sound":"grandma'"'"'s clock","minutes":5}')"; echo "   $by_name" | cut -c1-240
  echo "$by_name" | grep -q "unknown sound" && verdict "sound_machine takes it by name" 1 || verdict "sound_machine takes it by name (not an unknown sound)" 0
}

if [ "$MODE" = ui ]; then
  say "the sheet, with no audio (every start refused)"
  "$AX_BIN" press "$PID" "Sound Machine" >/dev/null 2>&1
  sleep 2
  texts > "$EVIDENCE/sheet-texts.txt"
  missing=""
  for tile in Noise Fan "Hair Dryer" Dryer Rain "Tent Rain" Thunder Ocean Lake "Sea Cave" Underwater Stream Waterfall Shower Fireplace Forest Frogs Crickets "Summer Night" Wind Snowstorm "Wind Chimes" Clock "Cat Purr" Train Intercity Airplane; do
    grep -q "$tile" "$EVIDENCE/sheet-texts.txt" || missing="$missing $tile"
  done
  [ -z "$missing" ]; verdict "the player bar's button opens the sheet with all twenty-seven tiles${missing:+ (missing:$missing)}" $?
  grep -qx '\[button\] Start' "$EVIDENCE/sheet-texts.txt" && grep -qx '\[button\] Done' "$EVIDENCE/sheet-texts.txt"
  verdict "the popover has Start and Done (a toolbar in a popover shows nothing on the Mac)" $?
  shoot sheet
  your_sounds
  "$AX_BIN" press "$PID" "sound-machine-tile-thunder" >/dev/null 2>&1
  sleep 1
  now="$(machine '{"action":"status"}')"; echo "   $now" | cut -c1-240
  [ "$(echo "$now" | field layers.0.sound)" = thunder ] && [ "$(echo "$now" | field playing)" = False ]
  verdict "with nothing playing, a tile chooses Thunder and plays nothing" $?
  "$AX_BIN" pick "$PID" "sound-machine-add" "Train" >/dev/null 2>&1
  sleep 1
  now="$(machine '{"action":"status"}')"; echo "   $now" | cut -c1-240
  echo "$now" | grep -q '"thunder"' && echo "$now" | grep -q '"train"'; verdict "Add to Mix adds Train" $?
  texts > "$EVIDENCE/sheet-mix-texts.txt"
  shoot mix
  "$DEV_BIN" > "$EVIDENCE/devices-before.txt"
  "$AX_BIN" press "$PID" "sound-machine-start" >/dev/null 2>&1
  sleep 2
  [ "$(machine '{"action":"status"}' | field playing)" = False ]; verdict "the popover's Start, with no device to play to, is refused" $?
  refused="$(machine '{"action":"start","minutes":5}')"; echo "   $refused" | cut -c1-240
  sleep 2
  "$DEV_BIN" > "$EVIDENCE/devices-after.txt"
  [ "$(machine '{"action":"status"}' | field playing)" = False ]; verdict "a start with no device to play to is refused" $?
  started="$(join -t$'\t' -1 2 -2 2 <(sort -t$'\t' -k2 "$EVIDENCE/devices-before.txt") <(sort -t$'\t' -k2 "$EVIDENCE/devices-after.txt") | awk -F'\t' '$2 == 0 && $3 == 1 { print $1 }')"
  [ -z "$started" ]; verdict "no output device started running${started:+ ($started did)}" $?
  say "result"
  [ "$fail" = 0 ] && echo "PASS" || echo "FAIL"
  exit "$fail"
fi

say "start Rain for 5 minutes"
started="$(machine '{"action":"start","sound":"rain","minutes":5}')"
sleep 2
quiet_elsewhere "the start"
echo "   $started" | cut -c1-300
[ "$(echo "$started" | field playing)" = True ]; verdict "it plays" $?
[ "$(echo "$started" | field layers.0.sound)" = rain ]; verdict "Rain is the one layer" $?
[ "$(running "$DEVICE")" = 1 ]; verdict "$DEVICE is running: the engine renders to it" $?

say "the player bar's Sound Machine button"
"$AX_BIN" press "$PID" "Sound Machine" >/dev/null 2>&1
sleep 2
texts > "$EVIDENCE/sheet-texts.txt"
for tile in Noise Fan "Hair Dryer" Dryer Rain "Tent Rain" Thunder Ocean Lake "Sea Cave" Underwater Stream Waterfall Shower Fireplace Forest Frogs Crickets "Summer Night" Wind Snowstorm "Wind Chimes" Clock "Cat Purr" Train Intercity Airplane; do
  grep -q "$tile" "$EVIDENCE/sheet-texts.txt" || verdict "the sheet shows $tile" 1
done
grep -q "Thunder" "$EVIDENCE/sheet-texts.txt" && grep -q "Train" "$EVIDENCE/sheet-texts.txt"; verdict "the sheet shows the twenty-seven tiles" $?
shoot sheet
your_sounds
sleep 2
quiet_elsewhere "Your Sounds"

say "a tile switches what plays"
"$AX_BIN" press "$PID" "sound-machine-tile-thunder" >/dev/null 2>&1
sleep 2
quiet_elsewhere "the tile switch"
now="$(machine '{"action":"status"}')"
echo "   $now" | cut -c1-300
[ "$(echo "$now" | field layers.0.sound)" = thunder ] && [ "$(echo "$now" | field layers.1)" = None ]
verdict "Thunder replaced Rain, one layer" $?

say "Add to Mix"
"$AX_BIN" pick "$PID" "sound-machine-add" "Train" >/dev/null 2>&1
sleep 2
quiet_elsewhere "Add to Mix"
now="$(machine '{"action":"status"}')"
echo "   $now" | cut -c1-300
echo "$now" | grep -q '"thunder"' && echo "$now" | grep -q '"train"'; verdict "Train joined Thunder" $?
texts > "$EVIDENCE/sheet-mix-texts.txt"
shoot mix
[ "$(running "$DEVICE")" = 1 ]; verdict "$DEVICE still running with two layers" $?

say "stop"
stopped="$(machine '{"action":"stop"}')"
echo "   $stopped" | cut -c1-300
# A stop fades out, so it may still read as playing for a moment.
wait_for 90 '[ "$(machine '"'"'{"action":"status"}'"'"' | field playing)" = False ]'; verdict "it stops" $?
wait_for 90 '[ "$(running "$DEVICE")" = 0 ]'; verdict "$DEVICE goes quiet (the engine stops)" $?

say "result"
[ "$fail" = 0 ] && echo "PASS" || echo "FAIL"
exit "$fail"
