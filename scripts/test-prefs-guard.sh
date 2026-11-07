#!/bin/bash
#
# scripts/prefs-guard.sh can actually fail the gate, and never touches real preferences.
#
# Every case runs with HOME pointed at a temporary directory holding synthetic plists, and
# with `--events` feeding a planted unified-log extract, so nothing here reads or writes the
# owner's ~/Library/Preferences or depends on cfprefsd being broken. About a second.
set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '\033[32mok    %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '\033[31mFAIL  %s\033[0m\n' "$1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
PREFS="$HOME/Library/Preferences"
mkdir -p "$PREFS"
GUARD="$PWD/scripts/prefs-guard.sh"
# A healthy cfprefsd, unless a case says otherwise, so no case depends on the real one.
export BATON_PREFS_GUARD_CFPREFSD_FDS=15

# A synthetic owner plist and two leftover test suites, so "never modifies" has a subject.
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>k</key><true/></dict></plist>\n' \
  > "$PREFS/io.tonebox.baton.plist"
touch "$PREFS/io.tonebox.tests.baton.music.00000000-0000-0000-0000-000000000001.plist"
touch "$PREFS/baton.remote.tests.plist"
# Include hidden entries and file metadata, but not . or ..: our growth fixture
# changes the directory's metadata, and tools may create a sibling Library cache.
fingerprint() {
  (cd "$PREFS" && stat -f '%Lp %u %g' . && ls -lA . && shasum -a 256 ./*.plist) | shasum -a 256
}
cp -p "$PREFS/io.tonebox.baton.plist" "$WORK/owner-before.plist"
# Make directory-timestamp and parent-membership changes deterministic, including
# a run that finishes within one minute. Neither changes a preference file.
touch -t 200001010000 "$PREFS"
before_print="$(fingerprint)"
mkdir "$HOME/Library/fixture-cache"

event() {   # $1 = process path, $2 = subsystem, $3 = message
  printf '{"timestamp":"2026-10-22 19:52:11.000000-0400","processImagePath":"%s","subsystem":"%s","category":"x","eventMessage":"%s"}\n' "$1" "$2" "$3"
}
REFUSED='Couldn'"'"'t write values for keys (k) in CFPrefsPlistSource<0x1> (Domain: io.tonebox.baton): Path not accessible'
: > "$WORK/clean.ndjson"
event /usr/bin/log com.apple.log "args: 'log' 'show' 'Path not accessible'" > "$WORK/self.ndjson"
event /usr/sbin/cfprefsd com.apple.defaults "$REFUSED" > "$WORK/cfprefsd.ndjson"
event /tmp/baton-dd/Build/Products/Debug/Baton.app/Contents/MacOS/Baton com.apple.defaults "$REFUSED" > "$WORK/host.ndjson"
event /Applications/WhatsApp.app/Contents/MacOS/WhatsApp com.apple.defaults "$REFUSED" > "$WORK/other.ndjson"

run() {   # $1 = events file, rest = guard arguments; sets rc and out
  out="$("$GUARD" --events "$1" "${@:2}" 2>&1)"; rc=$?
}

# begin: a clean log passes and hands `end` its state.
run "$WORK/clean.ndjson" begin
if [ "$rc" -eq 0 ] && [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}\ 2$ ]]; then
  ok "begin passes on a clean log and counts the 2 test-suite plists"
else bad "begin on a clean log (rc=$rc, out=$out)"; fi
state="$out"

# begin: a store already refusing writes stops the gate before the build.
run "$WORK/cfprefsd.ndjson" begin
[ "$rc" -eq 3 ] && [[ "$out" == *"killall -u \$USER cfprefsd"* ]] \
  && ok "begin fails (3) with the cfprefsd hint when cfprefsd is already refusing" \
  || bad "begin with cfprefsd refusing (rc=$rc)"

# begin: a cfprefsd near its file limit stops the gate too, before any refusal is logged.
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS=301 "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 3 ] && [[ "$out" == *"holds 301 open files"* ]] && [[ "$out" == *"killall -u \$USER cfprefsd"* ]] \
  && ok "begin fails (3) with the cfprefsd hint when a user cfprefsd holds over 300 open files" \
  || bad "begin with cfprefsd at 301 fds (rc=$rc, out=$out)"
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS=300 "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "begin passes at exactly the 300-file limit" || bad "begin at 300 fds (rc=$rc, out=$out)"
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS=none "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *"no user cfprefsd is running"* ]] \
  && ok "begin notes, without failing, that no cfprefsd was there to count" || bad "no cfprefsd (rc=$rc, out=$out)"
# A running cfprefsd that lsof reads as 0 descriptors was not read; it is not healthy.
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS=0 "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *"could not count the open files of 1 running"* ]] \
  && ok "begin reports a cfprefsd read as 0 descriptors as unchecked, not healthy" || bad "zero fds (rc=$rc, out=$out)"
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS='15 0' "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *"could not count the open files of 1 running"* ]] \
  && ok "begin reports one unreadable cfprefsd as unchecked beside a healthy one" || bad "15 and 0 fds (rc=$rc, out=$out)"
out="$(BATON_PREFS_GUARD_CFPREFSD_FDS='0 301' "$GUARD" --events "$WORK/clean.ndjson" begin 2>&1)"; rc=$?
[ "$rc" -eq 3 ] && [[ "$out" == *"holds 301 open files"* ]] \
  && ok "begin still fails (3) on an exhausted cfprefsd when another could not be read" || bad "0 and 301 fds (rc=$rc, out=$out)"

# end: each verdict.
# shellcheck disable=SC2086
{ run "$WORK/clean.ndjson" end $state; }
[ "$rc" -eq 0 ] && ok "end passes on a clean log" || bad "end on a clean log (rc=$rc, out=$out)"
# shellcheck disable=SC2086
{ run "$WORK/self.ndjson" end $state; }
[ "$rc" -eq 0 ] && ok "end does not count log show's own query as a refusal" || bad "self-match (rc=$rc)"
# shellcheck disable=SC2086
{ run "$WORK/cfprefsd.ndjson" end $state; }
[ "$rc" -eq 1 ] && [[ "$out" == *"PREFERENCES BROKE DURING THE TESTS"* ]] && [[ "$out" == *"cfprefsd 1"* ]] \
  && ok "end fails (1) on a cfprefsd refusal during the step" || bad "cfprefsd refusal (rc=$rc)"
# shellcheck disable=SC2086
{ run "$WORK/host.ndjson" end $state; }
[ "$rc" -eq 1 ] && [[ "$out" == *"a Baton test host 1"* ]] \
  && ok "end fails (1) on a refusal logged by the Baton test host" || bad "host refusal (rc=$rc)"
# shellcheck disable=SC2086
{ run "$WORK/other.ndjson" end $state; }
[ "$rc" -eq 0 ] && [[ "$out" == *"from other apps"* ]] \
  && ok "end notes, without failing, a refusal from another app alone" || bad "other-app refusal (rc=$rc)"

# end: the xcodebuild log is an independent witness, as in the 2026-10-22 gate log.
printf 'Test Case started\n%s\n%s\n' "$REFUSED" "$REFUSED" > "$WORK/xcodebuild.log"
# shellcheck disable=SC2086
{ run "$WORK/clean.ndjson" end $state "$WORK/xcodebuild.log"; }
[ "$rc" -eq 1 ] && [[ "$out" == *"records 2"* ]] \
  && ok "end fails (1) on refusals in the xcodebuild log even when the unified log is clean" \
  || bad "xcodebuild log refusals (rc=$rc, out=$out)"

# end: an unreadable log is unchecked, not clean.
# shellcheck disable=SC2086
{ run "$WORK/missing.ndjson" end $state; }
[ "$rc" -eq 4 ] && ok "end reports an unreadable log as unchecked (4), not as a pass" || bad "unreadable (rc=$rc)"

# end: leaked suites are visible, and only noted.
touch "$PREFS/io.tonebox.tests.baton.music.00000000-0000-0000-0000-000000000002.plist" \
      "$PREFS/io.tonebox.tests.focusprune.plist"
# shellcheck disable=SC2086
{ run "$WORK/clean.ndjson" end $state; }
[ "$rc" -eq 0 ] && [[ "$out" == *"grew by 2 (2 → 4)"* ]] \
  && ok "end reports test-suite plist growth as a note" || bad "growth note (rc=$rc, out=$out)"
rm -f "$PREFS/io.tonebox.tests.baton.music.00000000-0000-0000-0000-000000000002.plist" \
      "$PREFS/io.tonebox.tests.focusprune.plist"

# Nothing it printed carries a preference value or a key, and the planted prefs are untouched.
all_out="$(for f in clean cfprefsd host other; do
  "$GUARD" --events "$WORK/$f.ndjson" begin 2>&1
  # shellcheck disable=SC2086
  "$GUARD" --events "$WORK/$f.ndjson" end $state "$WORK/xcodebuild.log" 2>&1
done)"
[[ "$all_out" != *"Domain: io.tonebox.baton"* && "$all_out" != *"(k)"* ]] \
  && ok "no log message, key or value is echoed" || bad "the guard echoed log content"
[ "$(fingerprint)" = "$before_print" ] \
  && ok "the synthetic Preferences directory is byte-for-byte unchanged" \
  || bad "the guard modified the Preferences directory"

# The comparison must still detect real changes after excluding directory noise.
printf '<!-- changed -->\n' >> "$PREFS/io.tonebox.baton.plist"
[ "$(fingerprint)" != "$before_print" ] \
  && ok "the fingerprint detects changed preference bytes" \
  || bad "the fingerprint missed changed preference bytes"
cp -p "$WORK/owner-before.plist" "$PREFS/io.tonebox.baton.plist"
touch "$PREFS/unexpected.plist"
[ "$(fingerprint)" != "$before_print" ] \
  && ok "the fingerprint detects changed preference membership" \
  || bad "the fingerprint missed changed preference membership"
rm -f "$PREFS/unexpected.plist"
chmod u-w "$PREFS/io.tonebox.baton.plist"
[ "$(fingerprint)" != "$before_print" ] \
  && ok "the fingerprint detects changed preference permissions" \
  || bad "the fingerprint missed changed preference permissions"
chmod u+w "$PREFS/io.tonebox.baton.plist"
chmod u-w "$PREFS"
[ "$(fingerprint)" != "$before_print" ] \
  && ok "the fingerprint detects changed directory permissions" \
  || bad "the fingerprint missed changed directory permissions"
chmod u+w "$PREFS"
[ "$(fingerprint)" = "$before_print" ] \
  && ok "the mutation controls restore the synthetic preferences" \
  || bad "the mutation controls left changed synthetic preferences"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
