#!/bin/bash
# Helpers for driving a *probe* instance of the Mac app next to the owner's own Baton.
# Sourced by scripts/probe-menubar-freeze.sh and scripts/probe-handoff-e2e.sh.
#
# A probe is the shipping app launched with `-baton.defaultsSuite <name>`: its
# preferences live in that suite, its files under `Application Support/Baton Probes/<name>`,
# and its Keychain secrets under `io.tonebox.secrets.probe.<name>`. Nothing here reads or
# writes the owner's `io.tonebox.baton` domain, their Application Support, their Keychain
# item, or their running app. Every UI action goes to the probe by process id, never by
# bundle identifier, because the probe and the owner's app share one.

PROBE_SUPPORT_ROOT="$HOME/Library/Application Support/Baton Probes"

# ---- one probe run at a time on this machine --------------------------------------
# Separate suites, ports and containers keep state apart, but the screen, the frontmost app and
# the keyboard are shared: two agents running probe checks at once made each other fail (a
# System Events click landing mid-launch of the other's probe) and put each other's windows in
# their screenshots. Every probe script takes this lock before its first launch and releases it
# on exit. The path is machine-wide on purpose, not per-$TMPDIR, since agents may not share one.
PROBE_LOCK="${BATON_PROBE_LOCK:-/tmp/baton-probe.lock}"
PROBE_LOCK_HELD=0

# Wait for the lock and take it. Exit status 3 on timeout. Messages go to stderr and name the
# holder, so a waiting run says what it is waiting on rather than looking hung.
probe_lock_acquire() {   # [$1 = timeout seconds; default $BATON_PROBE_LOCK_TIMEOUT or 1800]
  local timeout="${1:-${BATON_PROBE_LOCK_TIMEOUT:-1800}}"
  local grace="${BATON_PROBE_LOCK_GRACE:-10}"   # an ownerless lock older than this is stale
  local waited=0 ownerless=0 holder="" who="" told="" ident="" last_ident="" reclaimed=""
  while :; do
    if mkdir "$PROBE_LOCK" 2>/dev/null; then
      printf '%s %s\n' "$$" "$(basename "$0")" > "$PROBE_LOCK/owner"
      PROBE_LOCK_HELD=1
      [ -n "$told" ] && echo "probe lock: acquired after waiting ${waited}s for pid $told" >&2
      return 0
    fi
    # Which lock directory this is (inode and birth time), read with the owner, so a reclaim
    # can later prove it is still the same directory and not a fresh one.
    ident="$(stat -f '%i:%B' "$PROBE_LOCK" 2>/dev/null)"
    holder="$(cut -d' ' -f1 "$PROBE_LOCK/owner" 2>/dev/null)"
    who="$(cut -d' ' -f2- "$PROBE_LOCK/owner" 2>/dev/null)"
    [ "$ident" != "$last_ident" ] && ownerless=0
    last_ident="$ident"
    if [ -z "$holder" ]; then
      # Between another run's mkdir and its owner write, or a run that died right there.
      ownerless=$((ownerless + 1))
    else
      ownerless=0
    fi
    if [ -n "$ident" ] && { { [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; } || [ "$ownerless" -gt "$grace" ]; }; then
      # Stale. Test-only: widen the gap between judging it stale and reclaiming it.
      [ -n "${BATON_PROBE_LOCK_TEST_RECLAIM_DELAY:-}" ] && sleep "$BATON_PROBE_LOCK_TEST_RECLAIM_DELAY"
      reclaimed="$(probe_lock_reclaim "$ident" "$([ "$ownerless" -gt "$grace" ] && echo 1 || echo 0)")"
      [ -n "$reclaimed" ] && echo "probe lock: reclaimed a stale lock left by pid $reclaimed" >&2
      ownerless=0
      continue
    fi
    if [ -n "$holder" ] && [ "$told" != "$holder" ]; then
      echo "probe lock: waiting for pid $holder ($who) to finish its probe run" >&2
      told="$holder"
    fi
    if [ "$waited" -ge "$timeout" ]; then
      echo "probe lock: gave up after ${timeout}s; still held by pid ${holder:-unknown} (${who:-?})" >&2
      return 3
    fi
    sleep 1
    waited=$((waited + 1))
  done
}

# Remove the lock directory, but only if it is still the stale one the caller judged. Prints
# "<pid> (<script>)" when it reclaimed, nothing when it backed off.
#
# The judgement and the removal used to be two steps (a `kill -0`, then a `mv`), so a second
# waiter that judged the same dead lock could, a moment later, move aside the FRESH lock the
# first waiter had just taken, and both runs drove the screen at once. Now the
# removal runs in a critical section under `flock` on a side file, which the kernel releases if
# the holder dies, so the section itself can never go stale; and inside it the directory must
# still have the inode and birth time the caller read, and its owner must still be dead (or
# still unwritten, for an ownerless lock past its grace). A fresh lock is a new directory, so it
# fails that check and the waiter goes back to waiting.
probe_lock_reclaim() {   # $1 = "inode:birthtime" read with the stale judgement, $2 = 1 if ownerless past grace
  /usr/bin/perl -MFcntl=:flock -e '
      $^F = 255;                         # keep the lock fd open across exec: held until bash exits
      open(my $m, ">>", shift) or exit 0;
      flock($m, LOCK_EX) or exit 0;
      exec @ARGV or exit 0;' "$PROBE_LOCK.reclaim" \
    /bin/bash -c '
      lock="$1"; ident="$2"; ownerless_expired="$3"; me="$4"
      [ "$(stat -f "%i:%B" "$lock" 2>/dev/null)" = "$ident" ] || exit 0
      h="$(cut -d" " -f1 "$lock/owner" 2>/dev/null)"
      w="$(cut -d" " -f2- "$lock/owner" 2>/dev/null)"
      if [ -n "$h" ]; then
        kill -0 "$h" 2>/dev/null && exit 0
      else
        [ "$ownerless_expired" = 1 ] || exit 0
      fi
      mv "$lock" "$lock.stale.$me" 2>/dev/null || exit 0
      rm -rf "$lock.stale.$me"
      printf "%s (%s)\n" "${h:-unknown}" "${w:-no owner written}"' _ "$PROBE_LOCK" "$1" "$2" "$$"
}

# Release the lock, and only if this process holds it. Safe to call more than once.
probe_lock_release() {
  [ "$PROBE_LOCK_HELD" = 1 ] || return 0
  [ "$(cut -d' ' -f1 "$PROBE_LOCK/owner" 2>/dev/null)" = "$$" ] && rm -rf "$PROBE_LOCK"
  PROBE_LOCK_HELD=0
}

# Opt-in, immediate refusal without stale recovery. Call directly in the
# original Bash process, never through command substitution. Legacy APIs above are unchanged.
PROBE_LOCK_NO_RECLAIM_HELD=0
PROBE_LOCK_NO_RECLAIM_PROCESS=""
PROBE_LOCK_NO_RECLAIM_IDENT=""
PROBE_LOCK_NO_RECLAIM_OWNER=""

# This helper runs inside $(...), so its parent is that substitution shell. Read that
# shell's parent to identify the actual invoking Bash, including a forked Bash subshell.
# $$ alone would also name the original process from a subshell and allow inherited release.
probe_lock_no_reclaim_process() {
  /usr/bin/perl -e '
    open(my $p, "-|", "/bin/ps", "-p", getppid(), "-o", "ppid=") or exit 1;
    my $pid = <$p>; close($p) or exit 1;
    defined($pid) or exit 1; $pid =~ s/^\s+|\s+$//g;
    $pid =~ /^\d+$/ or exit 1;
    open(my $s, "-|", "/bin/ps", "-p", $pid, "-o", "lstart=") or exit 1;
    my $start = <$s>; close($s) or exit 1;
    defined($start) or exit 1; $start =~ s/^\s+|\s+$//g;
    length($start) or exit 1; print "$pid:$start";'
}

# 0: acquired; 3: any existing object or busy critical section; 1: uncertain/error.
# Failed metadata publication retains the exclusively created directory. Never reclaim it.
probe_lock_try_acquire_no_reclaim() {
  [ "$PROBE_LOCK_NO_RECLAIM_HELD" = 0 ] || return 3
  local process="" ident="" owner="" rc=0
  process="$(probe_lock_no_reclaim_process)" || return 1
  owner="${process%%:*} $(basename "$0")"
  ident="$(/usr/bin/perl -MFcntl=:flock -e '
      $^F = 255;
      open(my $m, ">>", shift) or exit 1;
      flock($m, LOCK_EX | LOCK_NB) or exit 3;
      exec @ARGV or exit 1;' "$PROBE_LOCK.reclaim" \
    /bin/bash -c '
      lock="$1"; process="$2"; owner="$3"
      pid="${process%%:*}"; start="${process#*:}"
      [ "$(/bin/ps -p "$pid" -o lstart= | sed "s/^ *//;s/ *$//")" = "$start" ] || exit 1
      [ ! -e "$lock" ] && [ ! -L "$lock" ] || exit 3
      mkdir "$lock" 2>/dev/null || exit 3
      ident="$(stat -f "%i:%B" "$lock" 2>/dev/null)" || exit 1
      [ -n "$ident" ] || exit 1
      # No foreign writes: creation and owner publication share the reclaim flock.
      (set -o noclobber; printf "%s\n" "$owner" > "$lock/owner") || exit 1
      printf "%s\n" "$owner" | cmp -s "$lock/owner" - || exit 1
      owner_ident="$(stat -f "%i:%B" "$lock/owner" 2>/dev/null)" || exit 1
      [ -n "$owner_ident" ] || exit 1
      printf "%s/%s\n" "$ident" "$owner_ident"' _ "$PROBE_LOCK" "$process" "$owner")" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  [ -n "$ident" ] || return 1
  PROBE_LOCK_NO_RECLAIM_PROCESS="$process"
  PROBE_LOCK_NO_RECLAIM_IDENT="$ident"
  PROBE_LOCK_NO_RECLAIM_OWNER="$owner"
  PROBE_LOCK_NO_RECLAIM_HELD=1
}

# Release only this original live process's exact acquired directory/owner under the same
# flock. Refuse substitutions, inherited state, extra entries and uncertainty; never rm -rf.
# Caller must separately prove its reserved children/resources empty before calling this.
probe_lock_release_no_reclaim() {
  [ "$PROBE_LOCK_NO_RECLAIM_HELD" = 1 ] || return 0
  local process="" rc=0
  process="$(probe_lock_no_reclaim_process)" || return 1
  [ "$process" = "$PROBE_LOCK_NO_RECLAIM_PROCESS" ] || return 1
  /usr/bin/perl -MFcntl=:flock -e '
      $^F = 255;
      open(my $m, ">>", shift) or exit 1;
      flock($m, LOCK_EX | LOCK_NB) or exit 3;
      exec @ARGV or exit 1;' "$PROBE_LOCK.reclaim" \
    /bin/bash -c '
      lock="$1"; ident="$2"; owner="$3"; process="$4"
      pid="${process%%:*}"; start="${process#*:}"
      [ "$(/bin/ps -p "$pid" -o lstart= | sed "s/^ *//;s/ *$//")" = "$start" ] || exit 1
      [ -d "$lock" ] && [ ! -L "$lock" ] || exit 1
      [ "$(stat -f "%i:%B" "$lock" 2>/dev/null)" = "${ident%%/*}" ] || exit 1
      [ -f "$lock/owner" ] && [ ! -L "$lock/owner" ] || exit 1
      [ "$(stat -f "%i:%B" "$lock/owner" 2>/dev/null)" = "${ident#*/}" ] || exit 1
      printf "%s\n" "$owner" | cmp -s "$lock/owner" - || exit 1
      # Refuse unexpected entries before altering metadata; glob includes dotfiles.
      shopt -s nullglob dotglob
      entries=("$lock"/*)
      [ "${#entries[@]}" = 1 ] && [ "${entries[0]}" = "$lock/owner" ] || exit 1
      rm "$lock/owner" && rmdir "$lock"' _ "$PROBE_LOCK" "$PROBE_LOCK_NO_RECLAIM_IDENT" \
      "$PROBE_LOCK_NO_RECLAIM_OWNER" "$process" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  PROBE_LOCK_NO_RECLAIM_HELD=0
  PROBE_LOCK_NO_RECLAIM_PROCESS=""
  PROBE_LOCK_NO_RECLAIM_IDENT=""
  PROBE_LOCK_NO_RECLAIM_OWNER=""
}

# A fresh, unused suite name. Lower-case letters, digits and dashes only (BatonStorage refuses
# anything else).
probe_new_suite() {   # $1 = short label
  printf 'probe-%s-%s\n' "$1" "$(date +%s)-$RANDOM"
}

# Launch a new instance of $1 with suite $2 and print its pid. `open -n` because the owner's
# Baton may already be running under the same bundle identifier.
probe_launch() {   # $1 = Baton.app, $2 = suite
  local app="$1" suite="$2" pid="" i
  # Preference sync off (DEBUG builds honour it): a probe must neither adopt the owner's shared
  # settings, which carry the gateway address, nor push its throwaway ones into them.
  open -n -a "$app" --env BATON_DEBUG_PREFERENCE_SYNC=off --args -baton.defaultsSuite "$suite" || return 1
  for i in $(seq 1 40); do
    pid="$(pgrep -f -- "-baton.defaultsSuite $suite" | head -1)"
    [ -n "$pid" ] && break
    sleep 0.5
  done
  [ -n "$pid" ] || { echo "probe did not start" >&2; return 1; }
  printf '%s\n' "$pid"
}

probe_quit() {   # $1 = pid
  local pid="$1" i
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  for i in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.25; done
  kill -KILL "$pid" 2>/dev/null || true
}

# HTTP status of an MCP `initialize` against the probe's own server, read from the probe's own
# discovery file. 200 means the main queue is being serviced; 000 means it is not (or no server).
probe_mcp_status() {   # $1 = suite
  local file="$PROBE_SUPPORT_ROOT/$1/mcp.json"
  [ -f "$file" ] || { echo "nofile"; return 0; }
  /usr/bin/python3 - "$file" <<'PY'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
cfg = 'header = "Authorization: Bearer %s"\n' % d["token"]
body = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}}'
r = subprocess.run(["curl", "-s", "-o", "/dev/null", "-m", "4", "-K", "-", "-X", "POST", d["url"],
                    "-H", "Content-Type: application/json", "-d", body, "-w", "%{http_code}"],
                   input=cfg, capture_output=True, text=True)
print(r.stdout.strip() or "000")
PY
}

# Call one MCP tool on the probe and print the text it returned (for assertions).
probe_mcp_tool() {   # $1 = suite, $2 = tool name
  probe_mcp_call "$1" "$2" '{}'
}

# Call one MCP tool on the probe with JSON arguments and print the text it returned.
probe_mcp_call() {   # $1 = suite, $2 = tool name, $3 = arguments as JSON (default {})
  local file="$PROBE_SUPPORT_ROOT/$1/mcp.json" args="${3:-}"
  [ -n "$args" ] || args='{}'
  /usr/bin/python3 - "$file" "$2" "$args" <<'PY3'
import json, subprocess, sys
d = json.load(open(sys.argv[1]))
cfg = 'header = "Authorization: Bearer %s"\n' % d["token"]
def call(body, sid=None, headers=False):
    args = ["curl", "-s", "-m", "6", "-K", "-", "-X", "POST", d["url"],
            "-H", "Content-Type: application/json", "-H", "Accept: application/json, text/event-stream"]
    args += ["-D", "-"] if headers else []
    args += ["-H", "Mcp-Session-Id: " + sid] if sid else []
    args += ["-d", body]
    return subprocess.run(args, input=cfg, capture_output=True, text=True).stdout
init = call('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"probe","version":"0"}}}', headers=True)
sid = next((l.split(":", 1)[1].strip() for l in init.splitlines() if l.lower().startswith("mcp-session-id:")), None)
body = call(json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": sys.argv[2], "arguments": json.loads(sys.argv[3])}}), sid)
try:
    print(json.loads(body)["result"]["content"][0]["text"])
except Exception:
    print(body)
PY3
}

# Sheets currently attached to the probe's windows (a SwiftUI .alert on macOS is a sheet).
probe_sheet_count() {   # $1 = pid
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $1)
    set n to 0
    repeat with w in windows
      set n to n + (count of sheets of w)
    end repeat
    return n
  end tell" 2>/dev/null || echo "error"
}

# Press a named button in any sheet of a probe window, by process id. SwiftUI alert buttons carry
# their title in AXDescription, not AXTitle, so both are checked. Prints "pressed", or a dump of
# every button's attributes so a miss says what was actually there.
probe_press_sheet_button() {   # $1 = pid, $2 = button title
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $1)
    set seen to {}
    repeat with w in windows
      repeat with s in sheets of w
        repeat with b in buttons of s
          set t to \"\"
          set d to \"\"
          try
            set t to (value of attribute \"AXTitle\" of b) as text
          end try
          try
            set d to (value of attribute \"AXDescription\" of b) as text
          end try
          set end of seen to t & \"/\" & d
          if t is \"$2\" or d is \"$2\" then
            perform action \"AXPress\" of b
            return \"pressed\"
          end if
        end repeat
      end repeat
    end repeat
    set dump to {}
    repeat with w in windows
      repeat with s in sheets of w
        repeat with b in buttons of s
          set desc to \"[\"
          repeat with a in (attributes of b)
            try
              set desc to desc & (name of a) & \"=\" & ((value of a) as text) & \"; \"
            end try
          end repeat
          try
            set desc to desc & \"kids=\" & ((value of every static text of b) as text)
          end try
          set end of dump to desc & \"]\"
        end repeat
      end repeat
    end repeat
    set AppleScript's text item delimiters to \" \"
    return \"no button $2 among: \" & (dump as text)
  end tell" 2>&1
}

# Remove everything a probe run created: its preferences suite, its files, its Keychain items.
probe_cleanup() {   # $1 = suite
  local suite="$1" service="io.tonebox.secrets.probe.$1"
  defaults delete "$suite" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$suite.plist"
  [ -n "$suite" ] && rm -rf "${PROBE_SUPPORT_ROOT:?}/$suite"
  while security delete-generic-password -s "$service" >/dev/null 2>&1; do :; done
}
