#!/bin/bash
#
# The gate's preferences guard, around the Mac app-hosted test step.
#
# WHY. From 2026-10-22 19:52 until a `cfprefsd` restart at 06:54 the next morning, cfprefsd
# refused preference writes machine-wide: about 104,000 "Couldn't write values ... Path not
# accessible" errors, from loginwindow, other apps and the gate itself (2,698 in that gate's
# xcodebuild log). The gate went on and reported a result anyway. Every test that saves a
# setting was running against a store that dropped the write, so that result proved nothing,
# and the owner's own Baton lost its settings in the same window.
#
#   prefs-guard.sh begin
#       Before the step. Fails (exit 3) if cfprefsd has refused a write in the last two
#       minutes, or if a user cfprefsd already holds more than BATON_CFPREFSD_FD_LIMIT (300)
#       open files, so a broken or nearly exhausted store stops the gate before a
#       twelve-minute build. Otherwise prints one line for `end`: the start time and the
#       count of test-suite plists.
#   prefs-guard.sh end <start date> <start time> <test plist count> [xcodebuild log]
#       After the step. Fails (exit 1) if cfprefsd or a test host refused a write during the
#       step, by the unified log, or if the xcodebuild log records one. Reports growth in the
#       test-suite plists as a note: leaked suites become visible without failing a run.
#
# Counts only. It never prints a preference value, a key, or a log message, and it never
# writes, moves or deletes anything in ~/Library/Preferences. It never restarts cfprefsd:
# that ends every app's preference session, so it is the owner's step, named in the hint.
#
# `--events <ndjson file>` reads log events from a file instead of `log show`, so
# scripts/test-prefs-guard.sh can prove each verdict without a real cfprefsd failure. The
# gate never passes it. The test-suite plists are counted under $HOME/Library/Preferences.
set -uo pipefail

EVENTS_FILE=""
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --events) EVENTS_FILE="${2:-}"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- ${args[@]+"${args[@]}"}

PREFS_DIR="$HOME/Library/Preferences"
LOG_BOUND="${BATON_PREFS_GUARD_LOG_TIMEOUT:-180}"
HINT='the usual cure is `killall -u $USER cfprefsd` (by the owner: it restarts every app'"'"'s preferences session), then re-run the gate'

red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
yellow() { printf '\033[33m%s\033[0m\n' "$*" >&2; }

# Plists that Baton's tests create: the ThrowawayDefaults namespace and every other
# io.tonebox.tests.* suite, plus the agent kit's baton.remote.tests suite.
test_plist_count() {
  local n=0 f
  for f in "$PREFS_DIR"/io.tonebox.tests.*.plist "$PREFS_DIR"/baton.remote.tests*.plist; do
    [ -e "$f" ] && n=$((n + 1))
  done
  echo "$n"
}

# The most open file descriptors any of this user's cfprefsd processes holds, as
# "<max> <unreadable>": the highest count read, and how many running cfprefsd processes gave
# none. A cfprefsd always holds some descriptors, so 0 means lsof could not read it, not that
# it is healthy; with no cfprefsd running at all, <max> is -1. On 2026-10-23 the user agent went
# from 15 to 516 during one hosted run and then refused every app's writes.
# Counts only, from lsof's field output. BATON_PREFS_GUARD_CFPREFSD_FDS stands in for the
# measurement in scripts/test-prefs-guard.sh: one count per process, or "none" for no process.
cfprefsd_fds() {
  local counts pid n max=-1 unreadable=0
  if [ -n "${BATON_PREFS_GUARD_CFPREFSD_FDS:-}" ]; then
    counts="${BATON_PREFS_GUARD_CFPREFSD_FDS/none/}"
  else
    counts=""
    for pid in $(pgrep -u "$(id -u)" -x cfprefsd 2>/dev/null); do
      n="$(lsof -nP -p "$pid" -Ff 2>/dev/null | grep -c '^f[0-9]')"
      counts="$counts ${n:-0}"
    done
  fi
  for n in $counts; do
    if [ "$n" -le 0 ]; then unreadable=$((unreadable + 1)); continue; fi
    [ "$n" -gt "$max" ] && max="$n"
  done
  echo "$max $unreadable"
}
FD_LIMIT="${BATON_CFPREFSD_FD_LIMIT:-300}"

# Refusals in the unified log, as "<cfprefsd> <test host> <other>" counts, or "unreadable".
# `log show` itself logs its own arguments (subsystem com.apple.log), so the predicate is
# held to the defaults subsystem or a query would count itself.
refusal_counts() {   # $@ = log show time arguments
  local source_cmd
  if [ -n "$EVENTS_FILE" ]; then
    [ -r "$EVENTS_FILE" ] || { echo unreadable; return; }
    source_cmd=(cat "$EVENTS_FILE")
  else
    source_cmd=(timeout "$LOG_BOUND" /usr/bin/log show "$@" --style ndjson
      --predicate 'subsystem == "com.apple.defaults" AND eventMessage CONTAINS "Path not accessible"')
  fi
  "${source_cmd[@]}" 2>/dev/null | python3 -c '
import json, sys
cfprefsd = host = other = 0
hosts = {"Baton", "xctest", "BatonTests", "xctestrunner"}
for line in sys.stdin:
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if not isinstance(event, dict) or "eventMessage" not in event:
        continue
    if event.get("subsystem") != "com.apple.defaults":
        continue
    if "Path not accessible" not in str(event.get("eventMessage", "")):
        continue
    process = str(event.get("processImagePath", "")).rsplit("/", 1)[-1]
    if process == "cfprefsd":
        cfprefsd += 1
    elif process in hosts:
        host += 1
    else:
        other += 1
print(cfprefsd, host, other)
'
  local rc=("${PIPESTATUS[@]}")
  # A `log show` that timed out or failed has not proved anything either way.
  if [ "${rc[0]}" -ne 0 ] || [ "${rc[1]}" -ne 0 ]; then echo unreadable; fi
}

case "${1:-}" in
  begin)
    start="$(date '+%Y-%m-%d %H:%M:%S')"
    counts="$(refusal_counts --last 2m | tail -1)"
    if [ "$counts" = unreadable ]; then
      yellow "  prefs guard: the unified log could not be read before the step; cfprefsd is unchecked"
    else
      read -r c h o <<<"$counts"
      if [ $((c + h)) -gt 0 ]; then
        red "✗ PREFERENCES BROKEN BEFORE THE TESTS: cfprefsd refused $((c + h)) write(s) in the last 2 minutes"
        red "  (\"Path not accessible\": cfprefsd $c, a Baton test host $h, other apps $o)."
        red "  Every test that saves a setting would run against a store that drops it."
        red "  $HINT"
        exit 3
      fi
    fi
    read -r fds fds_unreadable <<<"$(cfprefsd_fds)"
    if [ "$fds" -gt "$FD_LIMIT" ]; then
      red "✗ PREFERENCES NEARLY EXHAUSTED BEFORE THE TESTS: a user cfprefsd holds $fds open files (limit $FD_LIMIT)."
      red "  At about 516 it refuses every app's preference writes (2026-10-23), so the tests would run"
      red "  against a store that drops them. $HINT"
      exit 3
    elif [ "$fds_unreadable" -gt 0 ]; then
      yellow "  prefs guard: lsof could not count the open files of $fds_unreadable running user cfprefsd process(es); their headroom is unchecked"
    elif [ "$fds" -lt 0 ]; then
      yellow "  prefs guard: no user cfprefsd is running to count; its headroom is unchecked"
    fi
    echo "$start $(test_plist_count)"
    ;;
  end)
    [ "$#" -ge 4 ] || { red "usage: $0 end <date> <time> <test plist count> [xcodebuild log]"; exit 2; }
    start="$2 $3"; before="$4"; xclog="${5:-}"
    status=0
    counts="$(refusal_counts --start "$start" | tail -1)"
    if [ "$counts" = unreadable ]; then
      yellow "  prefs guard: the unified log since $start could not be read; cfprefsd during the step is unchecked"
      status=4
    else
      read -r c h o <<<"$counts"
      if [ $((c + h)) -gt 0 ]; then
        red "✗ PREFERENCES BROKE DURING THE TESTS: $((c + h)) refused write(s) since $start"
        red "  (\"Path not accessible\": cfprefsd $c, a Baton test host $h, other apps $o)."
        red "  The test result is void: settings the tests saved may never have been stored."
        red "  $HINT"
        status=1
      elif [ "$o" -gt 0 ]; then
        yellow "  prefs guard: $o refused preference write(s) from other apps since $start; none from cfprefsd or Baton"
      fi
    fi
    if [ -n "$xclog" ] && [ -f "$xclog" ]; then
      n="$(grep -c 'Path not accessible' "$xclog" 2>/dev/null)"; n="${n:-0}"
      if [ "$n" -gt 0 ]; then
        red "✗ PREFERENCES BROKE DURING THE TESTS: the xcodebuild log records $n \"Path not accessible\" refusal(s)"
        red "  ($xclog). $HINT"
        status=1
      fi
    fi
    after="$(test_plist_count)"
    if [ "$after" -gt "$before" ]; then
      yellow "  prefs guard: test-suite plists in ~/Library/Preferences grew by $((after - before)) ($before → $after);"
      yellow "  ThrowawayDefaults removes its own at exit and 30 s later, so growth that stays is a leaked suite."
    fi
    [ "$status" -eq 1 ] && exit 1
    [ "$status" -eq 4 ] && exit 4
    exit 0
    ;;
  *)
    echo "usage: $0 [--events file] begin | end <date> <time> <test plist count> [xcodebuild log]" >&2
    exit 2
    ;;
esac
