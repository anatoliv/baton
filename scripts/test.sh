#!/usr/bin/env bash
#
# The local test gate for Baton.
#
# GitHub Actions is intentionally off (validate locally), so this script is the
# single executable merge/release gate: it regenerates the Xcode project from
# project.yml and runs the full test suite, exiting nonzero on any failure.
# `scripts/publish.sh` runs this before packaging a release.
#
# Usage:
#   ./scripts/test.sh              # regenerate + test (incremental derived data)
#   CLEAN=1 ./scripts/test.sh      # wipe derived data first (release-grade)
#   ./scripts/test.sh -only-testing:BatonTests/ScrobbleTests   # pass-through args
#   ALLOW_NO_TESTS=1 ./scripts/test.sh …   # a run that matches nothing may still pass
#
set -euo pipefail
cd "$(dirname "$0")/.."

APP_DIR="app"
PROJECT="$APP_DIR/Baton.xcodeproj"
SCHEME="Baton"
DERIVED="${BATON_DERIVED_DATA:-/tmp/baton-dd}"
LOG="$(mktemp -t baton-test.XXXXXX).log"

bold(){ printf '\033[1m%s\033[0m\n' "$*"; }
red(){ printf '\033[31m%s\033[0m\n' "$*" >&2; }
green(){ printf '\033[32m%s\033[0m\n' "$*"; }
# For a check that could not run, as distinct from one that failed. An unmeasurable
# environment is not a broken feature, and it must not read like one.
yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }

# --- Reading a build failure the way xcodebuild states it --------------------
#
# WHY THIS EXISTS. When a run failed before any test executed, this script printed
# "Compile errors:" and then whatever `grep 'error: '` found — which, on 2026-09-07,
# was nothing at all, twice. The cause was `Command CodeSign failed with a nonzero
# exit code` on an Xcode-provided test dylib (`errSecInternalComponent`, a keychain
# refusal), and the second run added a collateral `Ld` failure that printed no
# diagnostic of its own. Zero `error:` lines in either log. So the report named a
# cause the evidence did not support and then supported it with nothing.
#
# That is this file's oldest defect wearing a new coat. It has twice reported a status
# that did not mean what it looked like — a 790-test run as "Executed 4 tests", five
# crashes as "0 failures" — and both times the fix was to read what the tool actually
# said instead of assuming the common case. Here the tool says it plainly, in two
# places: the `The following build commands failed:` block, and the inline
# `Command X failed with a nonzero exit code` lines. Read those.
#
# Compilation, code signing and "the test runner never started" send a reader to three
# different places — your diff, the machine, the test host — and until now all three
# printed identically, which is worst exactly when the tree is innocent.
#
# THE STRUCTURAL HALF, which matters more than the wording: `diagnose_build_failure`
# composes its evidence FIRST and refuses to print a header with nothing under it. An
# empty section is unreachable rather than merely unlikely, so the next unhandled
# failure shape degrades into "the log names no cause, here is its tail" instead of
# into a confident wrong answer. `scripts/test-gate-diagnosis.sh` asserts that on every
# fixture it has, including one deliberately made of nonsense.
#
# TWO SHELL HAZARDS, both of which this file has been bitten by and both of which are
# worse here than anywhere else, because this code only ever runs when something has
# already gone wrong — a crash here replaces a bad diagnosis with none at all:
#
#   * `head` closes the pipe and the producer dies of SIGPIPE (141), which `pipefail`
#     reports as failure and `set -e` turns into a silent exit. That is an internal task bug
#     exactly. So `first_n`/`last_n` below use awk, which reads its input to the end.
#   * a pipeline that legitimately matches nothing also fails under `pipefail`, and an
#     assignment takes that status. Every extractor therefore ends `|| true` and never
#     returns nonzero for "found nothing", which is not an error here.

first_n() { awk -v n="${1:-10}" 'NR <= n'; }
last_n()  { awk -v n="${1:-10}" '{ a[NR % n] = $0 } END { for (i = NR > n ? NR - n + 1 : 1; i <= NR; i++) print a[i % n] }'; }

# Every build command xcodebuild listed as failed, verbatim, from its own summary block.
# "Testing project … with scheme …" is dropped: it is always present and names nothing.
failed_build_commands() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  awk '
    /^The following build commands failed:/ { inblk = 1; next }
    inblk {
      if ($0 ~ /^\t/) { sub(/^\t/, ""); if ($0 !~ /^Testing project /) print; next }
      inblk = 0
    }
  ' "$1" || true
}

# The command NAMES that failed, deduped in first-seen order. Taken from the summary
# block AND from the inline markers, because a log truncated mid-build (a killed run,
# a full disk) can carry the second without ever reaching the first.
failed_command_names() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  { failed_build_commands "$1" | awk '{ print $1 }' || true
    grep -oE 'Command [A-Za-z_][A-Za-z0-9_]* failed with a nonzero exit code' "$1" 2>/dev/null \
      | awk '{ print $2 }' || true
  } | awk 'NF && !seen[$0]++' || true
}

# xcodebuild's command names are build-system internals. Say what they mean.
human_build_command() {   # $1 = command name
  case "$1" in
    CodeSign|CodeSigning)                     printf 'code signing' ;;
    Validate|ValidateEmbeddedBinary)          printf 'validation' ;;
    Ld|Libtool)                               printf 'linking' ;;
    SwiftCompile|SwiftDriver|SwiftEmitModule|CompileC|CompileSwift|CompileSwiftSources)
                                              printf 'compilation' ;;
    PhaseScriptExecution|RuleScriptExecution) printf 'a build script' ;;
    CompileAssetCatalog|CompileXIB|CompileStoryboard|ProcessInfoPlistFile)
                                              printf 'resource processing' ;;
    *)                                        printf '%s' "$1" ;;
  esac
}

# A failing XCTest case also prints `error: `, so the exclusions are what keep a test
# failure from being reported as a compile error — the same confusion, one class over.
compile_error_lines() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  grep -E '(^|[[:space:]])error: ' "$1" 2>/dev/null \
    | grep -vE '^xcodebuild: error:| error: -\[|XCTAssert|recorded an issue' || true
}

# xcodebuild refusing the whole run — an unavailable destination, unresolvable packages,
# a missing scheme. Not a compile error, and not caused by the tree.
tool_error_lines() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  grep -E '^xcodebuild: error:' "$1" 2>/dev/null || true
}

# The build succeeded and the test host still never ran a test. A different place to look
# again: the runner, the simulator, the test bundle's load-time dependencies.
runner_failure_lines() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  grep -E 'Test runner never began executing|Lost connection to the test runner|Failed to background test runner|The test runner exited with code|never finished bootstrapping|Test session ended unexpectedly|Unable to load test bundle|Failed to load the test bundle' \
    "$1" 2>/dev/null || true
}

test_failure_lines() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  grep -E ' error: .*XCTAssert| failed \([0-9]| recorded an issue' "$1" 2>/dev/null || true
}

# One short phrase naming the cause, for the one-line summary. Kept in step with
# `diagnose_build_failure` below by sharing every extractor with it, so the headline
# and the evidence under it cannot disagree.
diagnose_headline() {   # $1 = log
  local log="${1:-}"
  [ -r "$log" ] || { printf 'no log was kept, so nothing can be said about why'; return 0; }
  if grep -q 'Could not resolve package dependencies' "$log" 2>/dev/null; then
    printf 'package resolution failed'; return 0
  fi
  local names; names="$(failed_command_names "$log")"
  if [ -n "$names" ]; then
    local phrase
    phrase="$(printf '%s\n' "$names" \
      | while read -r n; do human_build_command "$n"; printf '\n'; done \
      | awk 'NF && !seen[$0]++ { a[++c] = $0 }
             END { for (i = 1; i <= c; i++) printf "%s%s", a[i], (i < c - 1 ? ", " : (i == c - 1 ? " and " : "")) }')"
    printf 'the build failed at %s' "$phrase"; return 0
  fi
  if compile_error_lines  "$log" | grep -q .; then printf 'compile errors';                 return 0; fi
  if tool_error_lines     "$log" | grep -q .; then printf 'xcodebuild refused the run';     return 0; fi
  if runner_failure_lines "$log" | grep -q .; then printf 'the test runner never started';  return 0; fi
  if test_failure_lines   "$log" | grep -q .; then printf 'tests failed';                   return 0; fi
  printf 'a cause the log does not name'
}

# The full report: what failed, in xcodebuild's own words, with the diagnostic that
# explains it and a pointer to the right place to look.
diagnose_build_failure() {   # $1 = log
  local log="${1:-}"
  if [ ! -r "$log" ]; then
    red "  No log to read — the failure cannot be explained, which is itself the finding."
    return 0
  fi

  local body; body="$(mktemp -t baton-diag.XXXXXX)"
  local lead="" names cmds
  names="$(failed_command_names "$log")"
  cmds="$(failed_build_commands "$log")"

  if grep -q 'Could not resolve package dependencies' "$log" 2>/dev/null; then
    lead="Package resolution failed — this is not a compile error and the tree is probably fine."
    { grep -E "Could not resolve package dependencies|Package.swift|missing or invalid" "$log" 2>/dev/null || true; } \
      | first_n 10 >>"$body"
    { echo
      echo "macOS reaps \$TMPDIR by age and leaves the directory tree standing, so SPM sees"
      echo "resolved checkouts, skips re-resolving, and finds no manifests. Move the derived"
      echo "data aside and re-run:  mv $DERIVED $DERIVED.old"
    } >>"$body"

  elif [ -n "$names" ]; then
    lead="$(diagnose_headline "$log" | sed 's/^the/The/'). No test ran, so no test is implicated."
    { echo "Build commands xcodebuild reported as failed:"
      printf '%s\n' "${cmds:-$names}" | sed 's/^/  /' | first_n 10
    } >>"$body"

    # The diagnostic line sits above the failure marker, not in the summary block, and for
    # codesign — the case that produced this card — it is never an `error:` line.
    local sign_evidence
    sign_evidence="$({ grep -E 'errSec[A-Za-z]+|resource fork, Finder information|no identity found|The specified item could not be found in the keychain|unable to build chain|bundle format unrecognized|code object is not signed' "$log" 2>/dev/null || true; } | sort -u | first_n 5)"
    if [ -n "$sign_evidence" ]; then
      { echo; echo "Signing diagnostics:"; printf '%s\n' "$sign_evidence" | sed 's/^/  /'; } >>"$body"
    fi
    if grep -q 'errSecInternalComponent' "$log" 2>/dev/null; then
      { echo
        echo "errSecInternalComponent is the keychain refusing to sign — commonly another"
        echo "process signing at the same moment, or a locked login keychain. Nothing in the"
        echo "tree can cause it. Re-run before re-reading your diff."
      } >>"$body"
    fi

    local compile_evidence; compile_evidence="$(compile_error_lines "$log" | first_n 20)"
    if [ -n "$compile_evidence" ]; then
      { echo; echo "Compiler diagnostics:"; printf '%s\n' "$compile_evidence" | sed 's/^/  /'; } >>"$body"
    fi
    local link_evidence
    link_evidence="$({ grep -E '^ld: |Undefined symbols?|duplicate symbol|linker command failed' "$log" 2>/dev/null || true; } | first_n 10)"
    if [ -n "$link_evidence" ]; then
      { echo; echo "Linker diagnostics:"; printf '%s\n' "$link_evidence" | sed 's/^/  /'; } >>"$body"
    fi

  elif compile_error_lines "$log" | grep -q .; then
    lead="Compile errors:"
    compile_error_lines "$log" | first_n 20 >>"$body"

  elif tool_error_lines "$log" | grep -q .; then
    lead="xcodebuild refused the run — it never got as far as building the tree."
    tool_error_lines "$log" | first_n 10 >>"$body"

  elif runner_failure_lines "$log" | grep -q .; then
    lead="The test runner never started — the build is fine, the host never ran a test."
    runner_failure_lines "$log" | first_n 10 >>"$body"
    { echo; echo "Look at the test host and its load-time dependencies, not at the diff."; } >>"$body"

  elif test_failure_lines "$log" | grep -q .; then
    lead="Failing cases:"
    test_failure_lines "$log" | last_n 25 >>"$body"
  fi

  # THE INVARIANT. Every branch above composed its evidence into $body before anything
  # was printed, so an empty $body means the log holds nothing this routine understands.
  # Say exactly that and hand over the tail, rather than printing a confident header
  # above nothing — which is the whole defect this block exists to remove.
  if [ ! -s "$body" ]; then
    lead="The build failed and the log names no cause this gate recognises. Its last lines:"
    { grep -v '^[[:space:]]*$' "$log" 2>/dev/null || true; } | last_n 15 >>"$body"
  fi
  if [ ! -s "$body" ]; then
    lead="The build failed and its log is empty ($(wc -c <"$log" | tr -d ' ') bytes) — there is no evidence at all."
    echo "(nothing was captured — check that the command's output was redirected)" >>"$body"
  fi

  red "  $lead"
  sed 's/^/    /' "$body" >&2
  rm -f "$body"
}

# `BATON_DIAGNOSE_LOG` exists so `scripts/test-gate-diagnosis.sh` can drive the routines
# **above** over planted logs, rather than keeping its own copy of them — the same hatch
# `LINT_ONLY` opens for the lints, and for the same reason: a guard that reimplements its
# subject can pass while the subject is broken.
if [ -n "${BATON_DIAGNOSE_LOG:-}" ]; then
  printf 'HEADLINE: %s\n' "$(diagnose_headline "$BATON_DIAGNOSE_LOG")"
  diagnose_build_failure "$BATON_DIAGNOSE_LOG"
  exit 0
fi

# --- "Did this run prove anything?" — one definition, used by both suites -----
#
# Green here means "this tree is safe to merge or publish". A run that executed **no
# tests** has not established that, however cleanly it exited — and exiting cleanly is
# precisely what it does. A typo'd `-only-testing` (this script forwards "$@" straight to
# xcodebuild), a scheme that lost its test targets, or a filter that stopped matching
# after a rename each produce a successful build that asserts nothing, and the gate used
# to print `✓ TESTS PASSED — no tests ran` in green for all three. The summary text was
# honest; the verdict was not.
#
# It is the same lesson this gate has already learned twice, at its limit: the log once
# reported a 790-test run as "Executed 4 tests", and a run with five crashes as "0
# failures". Both were fixed by checking the *count* rather than the tick. Zero is a count.
#
# One function rather than a check at each site, because there are two suites here and
# "when something exists in more than one place, put it in one" is the rule this codebase
# keeps paying to relearn.
#
# `ALLOW_NO_TESTS=1` is the escape hatch, and it is deliberately **not** an automatic
# exemption for `-only-testing` runs: a mistyped filter is the likeliest way to arrive
# here, so exempting filtered runs would exempt exactly the case worth catching. Someone
# who genuinely means to run nothing can say so, and it shows up in their shell history.
empty_run_is_failure() { [ -z "${ALLOW_NO_TESTS:-}" ]; }

# --- Counting a run, when a run has two reporters in it ----------------------
#
# WHY THIS EXISTS. `Executed N tests` is the **XCTest** reporter's rollup. Swift-testing
# (the `@Test` macro) never prints that line — it ends with `Test run with N tests in M
# suites` — so a count scraped from that grep describes only half of a suite that has both.
# Measured 2026-09-08 on one iPhone run: the grep said 154, the result bundle said 157, and
# the three it could not see were the `Artwork wash` suite. Nothing was lost; the gate
# simply could not count them, and it could not have counted any `@Test` written since.
#
#
# The consequence is this file's oldest defect wearing yet another coat: **delete every
# swift-testing test in the phone suite tomorrow and the gate's iPhone line would not
# move.** A suite that quietly loses tests looks exactly like a healthy one. That is why
# the Mac summary was rebuilt around the result bundle; the iPhone and gateway stages had
# not caught up, and new tests here are more likely to be `@Test` than `XCTestCase`.
#
# `totalTestCount` in the bundle counts BOTH reporters — measured, not assumed, on
# ~/Library/Logs/Baton/gate-failures/2026-09-08_12-34-00: the log's `.xctest` rollups sum
# to 1815, its swift-testing line says 149, and the bundle says 1964. 1815 + 149 = 1964.
#
# All four extractors are pure text over a log or over JSON, so `scripts/test-gate-counts.sh`
# can plant evidence at the REAL routines and assert the number moves when tests are added
# or removed. A count nobody plants a change against is precisely what is being fixed here;
# replacing it with another one would miss the point.

# Every `.xctest` bundle rollup in a log, summed: "<tests> <bundles> <failures>", or nothing.
#
# Keyed by bundle name so a repeated print cannot double it. `tail -2` took the last two
# matching lines regardless of what they were and xcodebuild prints one rollup per *suite*,
# so a green 790-test run was announced as "Executed 4 tests" when the last suite was small;
# "take the largest" then dropped two hundred tests once the scheme gained package bundles.
# The truth is per bundle: each ".xctest" prints exactly one rollup.
xctest_log_counts() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  awk '
    /Test Suite .*\.xctest. (passed|failed) at/ { name = $3; want = 1; next }
    want && /Executed [0-9]+ tests?,/ {
        if (!(name in seen)) {
            seen[name] = 1
            for (i = 1; i <= NF; i++) {
                if ($i == "Executed") tests += $(i + 1)
                if ($(i + 1) ~ /^failures?[,.]?$/) failures += $i
            }
        }
        want = 0
    }
    END { if (length(seen)) printf "%d %d %d\n", tests, length(seen), failures }
  ' "$1"
}

# Swift-testing's own rollup: "<tests> <suites>", or nothing when the run had none.
swift_testing_log_counts() {   # $1 = log
  [ -r "${1:-}" ] || return 0
  # `|| true` is load-bearing, for the same reason it is everywhere else in this file:
  # under `pipefail` a grep that matches nothing fails the pipeline and the caller's
  # assignment takes that status. "This run had no swift-testing tests" is an answer.
  { grep -hoE 'Test run with [0-9]+ tests? in [0-9]+ suites?' "$1" | tail -1 || true; } \
    | awk '{ print $4, $7 }'
}

# What a log says the whole run was, both reporters added up. A number, or nothing at all
# when the log holds neither rollup — which is a build that never reached the tests, and
# must stay distinguishable from a run that executed zero.
log_test_total() {   # $1 = log
  local xctest swift_testing xctest_n swift_testing_n
  xctest="$(xctest_log_counts "$1")"
  swift_testing="$(swift_testing_log_counts "$1")"
  if [ -z "$xctest$swift_testing" ]; then return 0; fi
  xctest_n=0; swift_testing_n=0
  if [ -n "$xctest" ]; then xctest_n="${xctest%% *}"; fi
  if [ -n "$swift_testing" ]; then swift_testing_n="${swift_testing%% *}"; fi
  printf '%d\n' "$((xctest_n + swift_testing_n))"
}

# The counts a result bundle records: "<total> <passed> <failed> <skipped>", or nothing.
# Split from `bundle_counts` so the parse is testable without Xcode, a bundle, or a machine
# that has ever run the suite.
counts_from_summary_json() {   # JSON on stdin
  python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
print("%d %d %d %d" % (d.get("totalTestCount", 0), d.get("passedTests", 0),
                       d.get("failedTests", 0), d.get("skippedTests", 0)))
' 2>/dev/null || true
}

bundle_counts() {   # $1 = .xcresult path
  [ -d "${1:-}" ] || return 0
  { xcrun xcresulttool get test-results summary --path "$1" --compact 2>/dev/null || true; } \
    | counts_from_summary_json
}

# `BATON_COUNT_LOG` / `BATON_COUNT_JSON` exist so `scripts/test-gate-counts.sh` can drive
# the routines **above** over planted evidence rather than keeping a copy of them — the
# same hatch `BATON_DIAGNOSE_LOG` opens, for the same reason: a guard that reimplements its
# subject can pass while the subject is broken. `BATON_COUNT_BUNDLE` is the by-hand one,
# for pointing the real bundle reader at a real result bundle.
if [ -n "${BATON_COUNT_LOG:-}" ]; then
  printf 'XCTEST: %s\n' "$(xctest_log_counts "$BATON_COUNT_LOG")"
  printf 'SWIFTTESTING: %s\n' "$(swift_testing_log_counts "$BATON_COUNT_LOG")"
  printf 'TOTAL: %s\n' "$(log_test_total "$BATON_COUNT_LOG")"
  exit 0
fi
if [ -n "${BATON_COUNT_JSON:-}" ]; then
  printf 'BUNDLE: %s\n' "$(counts_from_summary_json <"$BATON_COUNT_JSON")"
  exit 0
fi
if [ -n "${BATON_COUNT_BUNDLE:-}" ]; then
  printf 'BUNDLE: %s\n' "$(bundle_counts "$BATON_COUNT_BUNDLE")"
  exit 0
fi

# --- One Baton.app test host at a time on this machine -----------------------
#
# WHY THIS EXISTS. On 2026-09-08 at 17:20 a gate died at the Mac suite with the
# `BATON-DIAG` runner-death signature, and the backtrace named `_handleAEQuit`: a Quit
# Apple Event from **outside** the process. Nothing in the test host asked to exit. A Mac
# release had started four seconds after this run reached its Mac stage, `publish.sh` runs
# this script first, and both runs app-hosted the same `Baton.app` out of `/tmp/baton-dd`.
# Launching the second instance made LaunchServices quit the first. `testmanagerd` logged
# two "Initiating session" lines 400 ms apart, which is the same event seen from the other
# side.
#
# Two properties make it worth a guard rather than a note:
#
#   * It lies. The victim reports a runner death against whatever test was in flight, so
#     the reader goes and reads an internal task four failed repro attempts before the backtrace
#     points anywhere else.
#   * The victim is arbitrary. That afternoon the release won and an ad-hoc gate lost;
#     twenty seconds the other way and a **release** dies twelve minutes in.
#
# THE STEP, not the whole script. The collision is over the app-hosted
# `Baton.app`, and only the Mac `xcodebuild test` of the Baton scheme hosts it, so only that
# step takes the `mac-app-host` lock (scripts/gate-lock.sh over scripts/native-lock.sh). The
# lints, the guard scripts, the iPhone and Watch steps and the gateway run unlocked, beside
# another run's Mac step. Each shared writer they have gets its own lock for its own step:
# the iPhone simulator (`sim-<UDID>`), each DerivedData directory, and the gateway's
# directory on the Linux build host. Holding the whole run cost releases about 45 minutes
# on 2026-10-16, queued behind steps that never touch Baton.app.
#
# WAIT, bounded. A busy lock is waited for, up to BATON_GATE_LOCK_WAIT seconds (default
# 3600), naming the holder once and again when it changes. BATON_GATE_LOCK_WAIT=0 keeps the
# old immediate refusal. A release that has to wait registers an intent, and ordinary runs
# wait behind it, so a publish is not stuck behind somebody's exploratory gate.
#
# STALE LOCKS MUST NOT WEDGE THE MACHINE. The file stays in place, but ownership is a
# kernel `lockf` lock held by a holder process that watches its owner. A normal release
# clears the record, an owner's death (SIGKILL included) ends the holder, and pid reuse is
# irrelevant. Keeping one inode also prevents two concurrent stale reclaimers from deleting
# each other's successor lock.
#
# NO LOCK WITHOUT Baton.app. LINT_ONLY exits after the lints and takes none. A run whose
# `-only-testing` filters name no BatonTests target runs package suites only: it hosts no
# Baton.app, so it takes the DerivedData writer lock and not `mac-app-host`. A release takes
# `mac-app-host` before it can reap a test host; its direct child gate inherits that live
# parent-owned lock, so the release does not deadlock itself. BATON_ALLOW_CONCURRENT_GATE=1
# skips every lock in this script.
# shellcheck source=scripts/gate-lock.sh
. "$(dirname "$0")/gate-lock.sh"

# --- A receipt for a passing full run ----------------------------------------
#
# The Mac and iPhone releases each ran this whole gate, on the same commit, one after the
# other. A passing FULL run over a clean tree now writes a receipt
# (scripts/gate-receipt.sh) that both releases accept for that exact commit, gate script
# and Xcode. Anything narrower than the full gate writes none: pass-through arguments,
# SKIP_IOS, ALLOW_NO_TESTS, the concurrency override, or a tree that was dirty or moved.
#
# A lint-source override is narrower too, though it changes no test count: BATON_LINT_SRC and
# its siblings (every BATON_*LINT* variable) point a lint at a planted tree rather than this
# one, so a run with one set never linted this tree. The variables are
# captured and then tested, never `env | grep -q`, which fails open under pipefail.
GATE_SKIPS=""
GATE_RECEIPT_HEAD=""
gate_receipt_eligible() {
  local overrides
  [ "$#" = 0 ] && [ -z "${SKIP_IOS:-}" ] && [ -z "${ALLOW_NO_TESTS:-}" ] \
    && [ -z "${BATON_ALLOW_CONCURRENT_GATE:-}" ] && [ -z "${LINT_ONLY:-}" ] \
    && [ -z "${BATON_GATE_LOCK_PROBE:-}" ] && [ -z "$(git status --porcelain 2>/dev/null)" ] \
    || return 1
  overrides="$(env | grep -E '^BATON_[A-Z0-9_]*LINT[A-Z0-9_]*=.' || true)"
  [ -z "$overrides" ]
}
if gate_receipt_eligible "$@"; then
  GATE_RECEIPT_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
fi

NATIVE_LOCKS=1
if [ -n "${BATON_ALLOW_CONCURRENT_GATE:-}" ]; then NATIVE_LOCKS=""; fi
trap native_lock_release_all EXIT INT TERM

# Whether the Mac `xcodebuild test` these arguments describe launches Baton.app. Only the
# BatonTests bundle is hosted by the app; the package suites in the scheme run in the plain
# XCTest runner. Anything this cannot read is treated as hosting the app.
mac_run_hosts_app() {
  local arg target only=0 hosted=0 skipped=0
  for arg in "$@"; do
    case "$arg" in
      -only-testing:*)
        only=1
        target="${arg#-only-testing:}"
        target="${target%%/*}"
        if [ "$target" = BatonTests ]; then hosted=1; fi
        ;;
      -skip-testing:BatonTests) skipped=1 ;;
      -only-testing|-skip-testing|-testPlan|-xctestrun|-only-test-configuration) return 0 ;;
    esac
  done
  if [ "$only" = 1 ]; then [ "$hosted" = 1 ]; return; fi
  [ "$skipped" = 0 ]
}

# One step's lock, held until step_unlock. A refusal or a timeout ends the run here.
step_lock() {   # $1 = resource name, $2 = derived-data path
  [ -n "$NATIVE_LOCKS" ] || return 0
  native_lock_acquire "$1" gate "$2" || exit 1
}
step_unlock() {   # $1 = resource name
  native_lock_release "$1"
}

# The Mac app-hosted step: `mac-app-host` (inherited from a release parent, or taken here),
# then this run's DerivedData. Same order everywhere, so nothing waits in a circle.
MAC_DD_LOCK="$(native_lock_derived_name "$DERIVED")"
mac_step_lock() {   # "$@" = the arguments forwarded to xcodebuild
  [ -n "$NATIVE_LOCKS" ] || return 0
  if mac_run_hosts_app "$@"; then
    if ! gate_lock_inherit_parent; then
      gate_lock_acquire gate "$DERIVED"
    fi
  else
    MAC_STEP_HOSTS_APP=""
  fi
  step_lock "$MAC_DD_LOCK" "$DERIVED"
}
# This run's own Baton.app test hosts: processes whose executable lives in THIS run's
# DerivedData. Matched on the exact path prefix, never a pattern, so another run's host is
# never touched.
# Both spellings of the path: macOS reports /tmp as /private/tmp in `ps`, so a DerivedData
# under /tmp is matched by its resolved path too.
own_test_hosts() {
  local resolved
  resolved="$(cd "$DERIVED" 2>/dev/null && pwd -P || printf '%s' "$DERIVED")"
  ps -axo pid=,command= 2>/dev/null | awk -v a="$DERIVED/Build/Products/" -v b="$resolved/Build/Products/" '
    { pid = $1; $1 = ""; sub(/^ /, "") }
    (index($0, a) == 1 || index($0, b) == 1) && index($0, "/Baton.app/Contents/MacOS/Baton") { print pid }'
}
# The test host does not always exit when the tests do (it is the real app: it starts the MCP
# server and keeps its run loop alive). Before handing mac-app-host to the next run, give it a
# moment to leave, then end it, so the next run never meets a live host from this one.
reap_own_test_hosts() {
  local pids _
  for _ in $(seq 1 20); do
    pids="$(own_test_hosts)"
    [ -n "$pids" ] || return 0
    sleep 0.5
  done
  echo "  · ending this run's leftover test host(s): $(printf '%s' "$pids" | tr '\n' ' ')"
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  sleep 1
  pids="$(own_test_hosts)"
  # shellcheck disable=SC2086
  [ -z "$pids" ] || kill -9 $pids 2>/dev/null || true
}
mac_step_unlock() {
  [ -n "$NATIVE_LOCKS" ] || return 0
  if [ -n "$MAC_STEP_HOSTS_APP" ]; then reap_own_test_hosts; fi
  step_unlock "$MAC_DD_LOCK"
  gate_lock_release
}
MAC_STEP_HOSTS_APP=1

# `BATON_GATE_LOCK_PROBE` exists so `scripts/test-gate-lock.sh` can drive the Mac step's
# acquire rather than keeping a copy of it, the same hatch `BATON_COUNT_LOG` and `LINT_ONLY`
# open and for the same reason. It takes exactly the locks the Mac step takes, for the same
# arguments, and stops, because the alternative way to test the stale-lock path is to start
# a real gate and kill it, and a guard whose test costs a twelve-minute build is a guard
# nobody runs.
#
# It holds the locks for `BATON_GATE_LOCK_PROBE` seconds so a second shell can contend with
# a genuinely live holder, which is the case that matters.
if [ -n "${BATON_GATE_LOCK_PROBE:-}" ]; then
  mac_step_lock "$@"
  if [ -z "$MAC_STEP_HOSTS_APP" ]; then
    echo "GATE LOCK: not taken; this run hosts no Baton.app"
  elif [ -n "$GATE_LOCK_PARENT_KIND" ]; then
    echo "GATE LOCK: inherited from $GATE_LOCK_PARENT_KIND parent $PPID"
  else
    echo "GATE LOCK: acquired by $$"
  fi
  sleep "$BATON_GATE_LOCK_PROBE"
  mac_step_unlock
  exit 0
fi

bold "==> Generating Xcode project (xcodegen)"
( cd "$APP_DIR" && xcodegen generate >/dev/null )

# --- Source lints (fast, fail before the build) ----------------------------
bold "==> Lints"
lint_fail=0
# `BATON_LINT_SRC` and `LINT_ONLY` exist so `scripts/test-lints.sh` can drive **this** block
# over a tree of planted violations rather than keeping its own copy of the patterns. A guard
# that reimplements what it guards drifts from it, and then passes for the wrong reason —
# which is the failure mode this whole file keeps paying for.
SRC="${BATON_LINT_SRC:-$APP_DIR/Sources/Baton}"
# CAPTURE, then test — never `producer | grep -q`.
#
# Both lints below used to be `grep … | grep -q .` with the *violation* in the `then`
# branch, and under the `set -o pipefail` at the top of this file that shape fails OPEN.
# `grep -q` exits at its first match, the producer dies on the closed pipe with SIGPIPE,
# and pipefail reports 141 — which `if` reads as false, i.e. "no violations found".
#
# Worse than a flake, because it depends on whether the producer's output fits the pipe
# buffer before `grep -q` leaves: a couple of violations pass through and the lint works;
# many violations and the producer is still writing when the pipe closes. **It fails open
# precisely when there is the most to find.** Demonstrated with 8000 planted violations of
# An internal task below — the lint printed nothing and returned success.
#
# An internal task is the one that matters: it is a credential lint (Subsonic auth rides in the query
# string of a URL), so it could pass while the thing it guards was leaking.
#
# `scripts/test-lints.sh` plants real violations and asserts each lint fires, so this
# cannot come back silently.
lint_hits() { grep -rnE "$1" "$SRC" --include='*.swift' || true; }

# A single log subsystem (io.tonebox.baton) so `log show` captures everything and
# doesn't collide with the Tonebox app. Any other Logger(subsystem:) is a regression.
subsystem_hits="$(lint_hits 'Logger\(subsystem:' | grep -v 'io.tonebox.baton' || true)"
if [ -n "$subsystem_hits" ]; then
  red "  lint: non-baton Logger subsystem found:"
  printf '%s\n' "$subsystem_hits" | sed 's/^/    /' >&2
  lint_fail=1
fi
# Never log a full URL (Subsonic auth rides in the query string).
url_hits="$(lint_hits '(^|[^A-Za-z])[Ll]og[A-Za-z]*\.(error|info|notice|debug|warning|fault|log)\(.*absoluteString')"
if [ -n "$url_hits" ]; then
  red "  lint: a full URL (.absoluteString) is being logged:"
  printf '%s\n' "$url_hits" | sed 's/^/    /' >&2
  lint_fail=1
fi
# An icon-only Button must carry an .accessibilityLabel. `.help()` is not one:
# SwiftUI maps it to the accessibility *hint*, so VoiceOver falls back to reading the SF
# Symbol name and the user hears "backward.fill". 89 of the Mac app's 114 icon-only
# controls had drifted that way before this rule existed, including a five-button
# transport on fourteen screens and two identical copy buttons in Settings, one of which
# copies the remote-control token (D-F20, D-F21).
#
# Narrow in one dimension only, on purpose, because a noisy lint gets bypassed and then
# guards nothing: it looks only at a button body that *starts* with a bare
# `Image(systemName:)`, in the two shapes this codebase writes — a `label:` closure and
# `Button(action:) { ... }`. A body built from a ZStack, a Label, or an image plus text is
# not flagged. It reads the modifier chain by brace balance rather than a fixed line
# window, because the queue button in NowPlayingBar carries its label eighteen lines below
# the closure and a windowed version reported it as a violation.
#
# It USED to also be narrow by file: a fixed allowlist of nine primary-path files, on the
# argument that a lint scoped to files nobody had fixed yet couldn't be blocking. That left
# 55 unlabelled controls sitting outside the allowlist, in both apps, found only by a
# one-off grep. Every one of those is fixed now, so the allowlist is gone: this
# scans every `.swift` file under both apps' view trees. `BATON_LINT_SRC`, when set,
# replaces the whole root list with that one directory — that's how `test-lints.sh` points
# it at a planted tree without also picking up the real source.
#
# `Shared` and `watch/Sources` are here because "both apps' view trees" was still not every
# view directory. `Shared` is compiled into the Mac app and the iPhone app alike, so a
# violation there ships twice while sitting in neither app's directory; it happened to be
# clean, which is worth keeping rather than discovering later. `watch/Sources` had three
# unlabelled transport buttons and the parked Watch is in the gate for exactly this reason
# (docs/watch-app-parked.md): nothing else was going to look at it.
ACCESSIBILITY_LINT_ROOTS="${BATON_LINT_SRC:-$APP_DIR/Sources/Baton ios/Sources Shared watch/Sources}"
icon_button_hits() {
  local f root
  for root in $ACCESSIBILITY_LINT_ROOTS; do
    while IFS= read -r f; do
      awk -v FN="$f" '
        function braces(s,   i, c, n) {
          n = 0
          for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (c == "{") n++; else if (c == "}") n-- }
          return n
        }
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function has_ax(s) { return (s ~ /accessibilityLabel|accessibilityHidden|accessibilityElement|accessibilityRepresentation/) }
        { lines[NR] = $0 }
        END {
          for (i = 1; i <= NR; i++) {
            l = lines[i]
            tail = l
            if (l ~ /label:[ \t]*\{/) sub(/^.*label:[ \t]*\{/, "", tail)
            else if (l ~ /Button\(action:[^)]*\)[ \t]*\{/) sub(/^.*Button\(action:[^)]*\)[ \t]*\{/, "", tail)
            else continue
            bare = 0
            if (trim(tail) ~ /^Image\(systemName:/) bare = 1
            else if (trim(tail) == "" && i < NR && trim(lines[i+1]) ~ /^Image\(systemName:/) bare = 1
            if (!bare) continue
            found = has_ax(l)
            bal = 1 + braces(tail)
            j = i
            while (bal > 0 && j < NR && j < i + 60) { j++; bal += braces(lines[j]); if (has_ax(lines[j])) found = 1 }
            depth = 0
            for (k = j + 1; k <= NR && k < i + 60 && !found; k++) {
              t = trim(lines[k])
              if (depth == 0 && t != "" && t !~ /^\./ && t !~ /^\/\// && t !~ /^\/\*/) break
              if (has_ax(lines[k])) { found = 1; break }
              depth += braces(lines[k])
              if (depth < 0) break
            }
            if (!found) printf "%s:%d:%s\n", FN, i, trim(l)
          }
        }
      ' "$f"
    done < <(find "$root" -type f -name '*.swift')
  done
}
icon_hits="$(icon_button_hits || true)"
if [ -n "$icon_hits" ]; then
  red "  lint: an icon-only Button has no .accessibilityLabel (.help is the hint, not the label):"
  printf '%s\n' "$icon_hits" | sed 's/^/    /' >&2
  lint_fail=1
fi
# A bare import of a framework the Linux gateway image (swift:6.0-jammy) does not have,
# outside `#if canImport(...)`, breaks a build nothing here checks. Until now the only
# compiler for this was the Linux Docker image, which meant `deploy.sh` on the deploy host was the
# first place it could fail. It failed there twice in eleven days:
# `BatonStorage.swift` and `VersionedStore.swift` each wrote `import OSLog` directly instead
# of going through `PlatformCompat.swift`, which exists precisely to shim OSLog, CryptoKit and
# Security for Linux. Every other file in the package gets this right by omission, which is
# exactly the shape of rule a compiler should enforce and nothing was.
#
# Scoped to the packages the gateway's `Package.swift` actually depends on, plus the gateway's
# own sources: the same boundary the Linux Docker build below draws, so this lint and that
# build are checking the same seam at two different costs.
#
# `Observation` is deliberately NOT in the forbidden list: it ships in the Linux Swift 6
# toolchain (`swift:6.0-jammy`), so gating it would be a lint wrong about the platform it
# claims to protect. `AVFoundation`, `CoreAudio` and `MediaPlayer` are here because
# `BatonAgentKit` used to pull in the whole playback engine for three read-only properties
# (fixed via `RemotePlayerContext`); the entries stay so a regression is caught at lint speed
# rather than at the next Linux build.
#
# `BATON_IMPORT_LINT_SRC` lets `scripts/test-lints.sh` point this at a planted tree, the same
# way `BATON_LINT_SRC` does for the lints above: one directory, not the five real ones.
if [ -n "${BATON_IMPORT_LINT_SRC:-}" ]; then
  IMPORT_LINT_DIRS=("$BATON_IMPORT_LINT_SRC")
else
  IMPORT_LINT_DIRS=(
    Packages/BatonAgentKit/Sources
    Packages/BatonSubsonicKit/Sources
    Packages/BatonSubsonicModels/Sources
    Packages/BatonMCPProtocol/Sources
    Packages/BatonDocuments/Sources
    # The song-sharing kit: the gateway package depends on it for baton-share (Linux).
    Packages/BatonShareKit/Sources
    gateway/Sources
  )
fi
IMPORT_LINT_PY="$(mktemp -t baton-import-lint.XXXXXX).py"
cat > "$IMPORT_LINT_PY" <<'PYEOF'
import glob, os, re, sys

# Frameworks the Linux gateway image cannot provide (or, for the playback-engine trio,
# must never reach the agent layer). Kept in sync by hand with PlatformCompat.swift and
# the RemotePlayerContext boundary. Not derived from either, since deriving it from the
# shim would let a new shim silently widen what is allowed.
FORBIDDEN = {
    "OSLog", "Security", "CryptoKit", "Network", "Combine",
    "SwiftUI", "AppKit", "UIKit", "AVFoundation", "CoreAudio", "MediaPlayer",
}

IMPORT_RE = re.compile(r'^\s*import\s+([A-Za-z_][A-Za-z0-9_]*)\s*$')
IF_RE = re.compile(r'^\s*#if\s+(.*)$')
ELIF_RE = re.compile(r'^\s*#elseif\s+(.*)$')
ELSE_RE = re.compile(r'^\s*#else\b')
ENDIF_RE = re.compile(r'^\s*#endif\b')
CANIMPORT_RE = re.compile(r'canImport\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)')

def guarded_modules(cond):
    # Modules this branch positively requires: a `canImport(X)` in the condition that is
    # not negated. `!canImport(X)` means this branch runs where X is ABSENT, so it does
    # not guard an `import X` inside it.
    mods = set()
    for m in CANIMPORT_RE.finditer(cond):
        if cond[:m.start()].rstrip().endswith('!'):
            continue
        mods.add(m.group(1))
    return mods

violations = []
for root in sys.argv[1:]:
    for path in sorted(glob.glob(os.path.join(root, '**', '*.swift'), recursive=True)):
        with open(path, encoding='utf-8', errors='replace') as f:
            lines = f.readlines()
        stack = []  # one guarded-module set per open #if/#elseif/#else level
        for i, line in enumerate(lines, start=1):
            m = IF_RE.match(line)
            if m:
                stack.append(guarded_modules(m.group(1)))
                continue
            m = ELIF_RE.match(line)
            if m:
                if stack:
                    stack[-1] = guarded_modules(m.group(1))
                else:
                    stack.append(guarded_modules(m.group(1)))
                continue
            if ELSE_RE.match(line):
                if stack:
                    stack[-1] = set()  # the #else branch: none of the #if's guards hold
                continue
            if ENDIF_RE.match(line):
                if stack:
                    stack.pop()
                continue
            m = IMPORT_RE.match(line)
            if m and m.group(1) in FORBIDDEN:
                active = set()
                for level in stack:
                    active |= level
                if m.group(1) not in active:
                    violations.append("%s:%d:%s" % (path, i, line.rstrip()))

for v in violations:
    print(v)
PYEOF
import_lint_hits="$(python3 "$IMPORT_LINT_PY" "${IMPORT_LINT_DIRS[@]}" || true)"
rm -f "$IMPORT_LINT_PY"
if [ -n "$import_lint_hits" ]; then
  red "  lint: a bare import of a framework missing on Linux, outside #if canImport(...):"
  printf '%s\n' "$import_lint_hits" | sed 's/^/    /' >&2
  red "  route it through Packages/BatonSubsonicKit/Sources/BatonSubsonicKit/PlatformCompat.swift"
  red "  instead, or guard it with #if canImport(<module>) if the file itself is Apple-only."
  lint_fail=1
fi
# No em dash (U+2014) or en dash (U+2012, U+2013) inside a string a user reads.
# Published copy here is written with the punctuation the sentence actually wants instead:
# a period between two independent clauses, a colon before a definition, parentheses around
# an aside, a comma only for a tight one.
#
# The 0.19.0 copy pass fixed the strings a review had listed by hand. A count afterwards
# found 74 more in 29 files by grep, and the real figure was 117 in 34 files, because a grep
# for a quoted dash on one line cannot see a backslash-continued or triple-quoted string and
# cannot tell a string from a comment either. Both misses are why this is a Python
# lexer over the source rather than another pattern: it knows single-line, multi-line and raw
# literals, interpolation with strings nested inside it, and comments.
#
# Deliberate glyphs (the "no value" em dash in a table cell, a "Title — Artist" separator, a
# range in shipped release notes) live in the allowlist beside the script, keyed on the file
# path plus the text of the line, so rewriting the sentence ends the exemption.
#
# `Packages`, `gateway` and `watch/Sources` joined the default roots in an internal task, a follow-up
# to the card above: the lexer's own roots stopped at the two apps, so the Telegram/Discord
# bot replies in `Packages/BatonAgentKit` (a user reads every one of those in a chat window)
# and the gateway's own replies went unguarded. `Tests/` is out of scope inside a package the
# same way comments are (see the lexer's own docstring), so widening to whole packages does
# not touch test fixtures.
#
# `BATON_DASH_LINT_SRC` and `BATON_DASH_LINT_ALLOWLIST` let `scripts/test-lints.sh` drive
# THIS block over a planted tree, the same way `BATON_IMPORT_LINT_SRC` does for an internal task.
DASH_LINT_ALLOWLIST="${BATON_DASH_LINT_ALLOWLIST:-scripts/lint-prose-dashes-allowlist.txt}"
if [ -n "${BATON_DASH_LINT_SRC:-}" ]; then
  DASH_LINT_DIRS=("$BATON_DASH_LINT_SRC")
else
  DASH_LINT_DIRS=("$APP_DIR/Sources" ios/Sources Shared Packages gateway watch/Sources)
fi
dash_lint_hits="$(python3 scripts/lint-prose-dashes.py --allowlist "$DASH_LINT_ALLOWLIST" "${DASH_LINT_DIRS[@]}" 2>/dev/null || true)"
if [ -n "$dash_lint_hits" ]; then
  red "  lint: an em or en dash inside a string a user reads:"
  printf '%s\n' "$dash_lint_hits" | sed 's/^/    /' >&2
  red "  rewrite the sentence with the punctuation it wants (a period between two independent"
  red "  clauses, a colon before a definition, parentheses around an aside, a comma for a tight"
  red "  one). If the dash is typography rather than prose, add it to $DASH_LINT_ALLOWLIST."
  lint_fail=1
fi
# A package under Packages/ that ships a test target but is missing from the Mac
# scheme's `test.targets` list in app/project.yml. `BatonSubsonicKitTests` (added by WS3,
# An internal task) sat in exactly this hole: it passed under `swift test` run by hand inside the
# package, which is how WS3 verified it, and was never added to the scheme, so
# scripts/test.sh built the package and executed none of its tests. A suite green in one
# place looks identical to one that runs nowhere. This is the rule from
# CLAUDE.md, "check the test count, not just the tick", one level up, at the scheme itself.
#
# A package left out on purpose (its scheme wiring belongs to a card already in flight, or
# its tests run a different way) goes in the allowlist file below, one line per package
# with the reason after a colon. An unlisted package with a Tests/ directory is a finding,
# not a judgement call, so there is no silent skip.
#
# `BATON_SCHEME_LINT_PACKAGES_DIR`, `BATON_SCHEME_LINT_PROJECT_YML` and
# `BATON_SCHEME_LINT_ALLOWLIST` let `scripts/test-lints.sh` point this at a planted tree,
# the same way `BATON_IMPORT_LINT_SRC` does for an internal task.
SCHEME_LINT_PACKAGES_DIR="${BATON_SCHEME_LINT_PACKAGES_DIR:-Packages}"
SCHEME_LINT_PROJECT_YML="${BATON_SCHEME_LINT_PROJECT_YML:-app/project.yml}"
SCHEME_LINT_ALLOWLIST="${BATON_SCHEME_LINT_ALLOWLIST:-scripts/test-lint-scheme-allowlist.txt}"
scheme_lint_hits() {
  local pkg_dir pkg scheme_pkgs allow_pkgs
  scheme_pkgs="$(grep -oE -- '- package: [A-Za-z0-9_]+/[A-Za-z0-9_]+' "$SCHEME_LINT_PROJECT_YML" 2>/dev/null \
    | sed -E 's#^- package: ([A-Za-z0-9_]+)/.*#\1#')"
  allow_pkgs=""
  if [ -f "$SCHEME_LINT_ALLOWLIST" ]; then
    allow_pkgs="$(sed -E 's/#.*//; s/:.*//' "$SCHEME_LINT_ALLOWLIST" | tr -d ' \t' | grep -v '^$' || true)"
  fi
  for pkg_dir in "$SCHEME_LINT_PACKAGES_DIR"/*/Tests; do
    [ -d "$pkg_dir" ] || continue
    pkg="$(basename "$(dirname "$pkg_dir")")"
    if printf '%s\n' "$allow_pkgs" | grep -qx "$pkg"; then continue; fi
    if ! printf '%s\n' "$scheme_pkgs" | grep -qx "$pkg"; then
      echo "$pkg has $pkg_dir but is not in $SCHEME_LINT_PROJECT_YML's scheme test targets"
    fi
  done
}
scheme_hits="$(scheme_lint_hits || true)"
if [ -n "$scheme_hits" ]; then
  red "  lint: a package under Packages/ ships tests the Mac scheme never runs:"
  printf '%s\n' "$scheme_hits" | sed 's/^/    /' >&2
  red "  add \"- package: <Pkg>/<Pkg>Tests\" to app/project.yml's Baton scheme test targets,"
  red "  or list it in $SCHEME_LINT_ALLOWLIST with the reason if it is deliberately excluded."
  lint_fail=1
fi

# Every place that copies the gateway's sibling packages copies all of them.
#
# The gateway package reaches `../Packages/*` by path, and SwiftPM resolves every declared
# dependency whichever product is built. Five places copy that set by hand: both Dockerfiles,
# both deploy scripts, and the Linux build further down this file. The document-clippings
# merge added BatonDocuments to three of them; baton-share's image then failed at
# `swift build` with "the package at '/src/Packages/BatonDocuments' cannot be accessed",
# which nothing noticed until a deploy was about to run from that main.
#
# The set is read from the manifests (gateway/Package.swift, then each package's own, so a
# transitive path dependency counts too). An unreadable manifest is a finding, not an empty
# set, so this cannot pass by finding nothing. `BATON_GATEWAY_PKG_LINT_ROOT` points it at a
# planted tree for `scripts/test-lints.sh`.
GATEWAY_PKG_LINT_ROOT="${BATON_GATEWAY_PKG_LINT_ROOT:-.}"
gateway_pkg_lint_hits() {
  python3 - "$GATEWAY_PKG_LINT_ROOT" <<'PYEOF'
import os, re, shlex, sys
root = sys.argv[1]
path_dep = re.compile(r'\.package\(\s*path:\s*"([^"]+)"')

def reached(manifest_dir, seen):
    manifest = os.path.join(manifest_dir, "Package.swift")
    try:
        text = open(manifest, encoding="utf-8").read()
    except OSError:
        print(f"cannot read {os.path.relpath(manifest, root)}")
        return
    for rel in path_dep.findall(text):
        dep = os.path.normpath(os.path.join(manifest_dir, rel))
        if dep not in seen:
            seen.add(dep)
            reached(dep, seen)

seen = set()
reached(os.path.join(root, "gateway"), seen)
names = sorted(os.path.basename(d) for d in seen)
if not names:
    print("gateway/Package.swift declares no path packages, which cannot be right")

def copy_line(name):    # Dockerfile: COPY Packages/<name> ...
    return lambda line: re.match(rf"COPY\s+Packages/{name}\s", line)
def deploy_packages(lines, place):
    # Parse the actual copy commands, including continued archive arguments. A
    # comment, echo or later ssh command mentioning a path cannot supply a package.
    # Keep this to the two supported deployment forms; never evaluate shell text.
    copied = set()
    logical_lines = "\n".join(lines).replace("\\\n", "").splitlines()
    for line in logical_lines:
        if not re.match(r"\s*(?:git|rsync)\s", line):
            continue
        try:
            lexer = shlex.shlex(line, posix=True, punctuation_chars="|;&")
            lexer.whitespace_split = True
            words = list(lexer)
        except ValueError:
            print(f"cannot parse copy command in {place}")
            continue
        words = words[:next((i for i, word in enumerate(words)
                             if word and all(c in "|;&" for c in word)), len(words))]
        if words[:5] == ["git", "-C", "$REPO", "archive", "$REVISION"]:
            copied.update(word for word in words[5:]
                          if re.fullmatch(r"Packages/[A-Za-z0-9_]+", word))
        elif words[:1] == ["rsync"]:
            copied.update(word.removeprefix("$REPO/") for word in words[1:]
                          if re.fullmatch(r"\$REPO/Packages/[A-Za-z0-9_]+", word))
    return copied
def linux_build(name):  # this file's Linux build: one rsync line listing Packages/<name> ...
    return lambda line: line.lstrip().startswith("Packages/") and line.rstrip().endswith("\\") \
        and f"Packages/{name} " in line
places = {
    "gateway/deploy/Dockerfile": copy_line,
    "gateway/deploy/share.Dockerfile": copy_line,
    "gateway/deploy/deploy.sh": None,
    "gateway/deploy/deploy-share.sh": None,
    "scripts/test.sh": linux_build,
}
for place, matcher in places.items():
    try:
        lines = open(os.path.join(root, place), encoding="utf-8").read().splitlines()
    except OSError:
        print(f"cannot read {place}")
        continue
    copied = deploy_packages(lines, place) if matcher is None else None
    for name in names:
        included = f"Packages/{name}" in copied if copied is not None else any(matcher(name)(line) for line in lines)
        if not included:
            print(f"{place} does not copy Packages/{name}")
PYEOF
}
gateway_pkg_hits="$(gateway_pkg_lint_hits 2>&1 || true)"
if [ -n "$gateway_pkg_hits" ]; then
  red "  lint: a gateway build or deploy leaves out a package gateway/Package.swift reaches:"
  printf '%s\n' "$gateway_pkg_hits" | sed 's/^/    /' >&2
  red "  SwiftPM resolves every declared path package, so the image build fails without it."
  lint_fail=1
fi
# Every phone UI test launches Baton with preference sync off, through the one constructor
# that sets it, `XCUIApplication.batonUnderTest()` (BatonUnderTest.swift). A test instance
# that syncs sends its reset state to the owner's shared settings as the newest word, which
# emptied them on 2026-10-14, and 30 suites had been written without the switch
# A bare `XCUIApplication()` is how a new suite would leave it out.
# `BATON_UITEST_LINT_SRC` lets `scripts/test-lints.sh` point this at a planted tree.
UITEST_LINT_SRC="${BATON_UITEST_LINT_SRC:-ios/Tests/BatonMobileUITests}"
bare_app_hits="$(grep -rnE 'XCUIApplication\(\)' "$UITEST_LINT_SRC" --include='*.swift' \
  | grep -v '/BatonUnderTest\.swift:' || true)"
if [ -n "$bare_app_hits" ]; then
  red "  lint: a phone UI test makes its app without preference sync off:"
  printf '%s\n' "$bare_app_hits" | sed 's/^/    /' >&2
  red "  Use XCUIApplication.batonUnderTest(), which sets BATON_DEBUG_PREFERENCE_SYNC=off."
  lint_fail=1
fi
# A test hosted in Baton.app writes the owner's real preferences. In BatonTests the
# host is the Debug Baton.app, whose bundle id is io.tonebox.baton, so `.standard` there IS
# the owner's ~/Library/Preferences/io.tonebox.baton.plist. On 2026-10-22 a CLEAN gate wrote
# and then cleared `baton.music.offlineMode` in it (StreamingPlaybackControllerTests), and
# other suites set a download folder, planted legacy tokens and removed the owner's keys.
# A test uses a ThrowawayDefaults suite through the type's seam instead. Reads of `.standard`
# stay allowed (a test may check that something did NOT write it). Flagged:
#   - `UserDefaults.standard` / `standardUserDefaults` used other than as a direct read,
#     which covers set/removeObject/removePersistentDomain and binding it to a variable;
#   - a `…defaults: .standard` argument, which hands the real domain to production code;
#   - `@AppStorage(` without `store:`; any `CFPreferencesSet…`; a suite named io.tonebox.baton;
#   - `defaults write|delete|import io.tonebox.baton` in a test.
# `BATON_PREFS_LINT_SRC` lets `scripts/test-lints.sh` point this at a planted tree.
PREFS_LINT_SRC="${BATON_PREFS_LINT_SRC:-app/Tests/BatonTests}"
prefs_lint_hits="$(python3 - "$PREFS_LINT_SRC" <<'PYEOF'
import os, re, sys
root = sys.argv[1]
if not os.path.isdir(root):
    print(f"{root}: not a directory, so nothing was checked")
    sys.exit(0)
std = re.compile(r'\b(?:UserDefaults\.standard|NSUserDefaults\.standardUserDefaults(?:\(\))?|\.standardUserDefaults(?:\(\))?)')
read = re.compile(r'\s*\.(?:bool|string|integer|double|float|object|array|dictionary|data|url|'
                  r'stringArray|dictionaryRepresentation|volatileDomain|persistentDomain)\s*\(')
others = [
    (re.compile(r'\b\w*[Dd]efaults\s*:\s*\.standard\b'), "passes the real domain as a defaults: argument"),
    (re.compile(r'\bCFPreferencesSet\w*\s*\('), "writes preferences through CFPreferences"),
    (re.compile(r'suiteName:\s*"io\.tonebox\.baton"'), "opens the app's own domain as a suite"),
    (re.compile(r'\bdefaults\s+(?:write|delete|import)\s+io\.tonebox\.baton\b(?!\.)'), "runs defaults against the app's domain"),
]
appstorage = re.compile(r'@AppStorage\s*\(')
for dirpath, _, files in os.walk(root):
    for name in sorted(files):
        if not name.endswith(".swift"):
            continue
        path = os.path.join(dirpath, name)
        try:
            lines = open(path, encoding="utf-8").read().splitlines()
        except OSError:
            print(f"{path}: unreadable")
            continue
        for n, line in enumerate(lines, 1):
            code = line.strip()
            if code.startswith("//") or code.startswith("*") or code.startswith("/*"):
                continue
            why = None
            for m in std.finditer(line):
                if not read.match(line, m.end()):
                    why = "writes or hands out UserDefaults.standard"
                    break
            if why is None:
                for pattern, reason in others:
                    if pattern.search(line):
                        why = reason
                        break
            if why is None and appstorage.search(line) and "store:" not in line \
                    and not re.search(r'"[^"]*@AppStorage\s*\(', line):
                why = "@AppStorage without store: writes .standard"
            if why:
                print(f"{path}:{n}: {why}: {code[:160]}")
PYEOF
)" || prefs_lint_hits="the W-24 lint itself failed to run"
if [ -n "$prefs_lint_hits" ]; then
  red "  lint: an app-hosted Mac test writes the standard defaults domain (the owner's real prefs):"
  printf '%s\n' "$prefs_lint_hits" | sed 's/^/    /' >&2
  red "  Give the type a defaults seam and pass ThrowawayDefaults.make(\"<label>\") instead."
  lint_fail=1
fi
# Compiled service hosts must keep their documented purpose and file scope. This same
# block is driven over planted roots by test-lints.sh, never a second copy of the lint.
if ! service_host_hits="$(python3 scripts/lint-service-hosts.py "${BATON_HOST_LINT_SRC:-.}" 2>&1)"; then
  red "  lint: an unapproved compiled service host was found, or the host lint could not run:"
  printf '%s\n' "$service_host_hits" | sed 's/^/    /' >&2
  lint_fail=1
fi
if [ -n "${LINT_ONLY:-}" ]; then exit "$lint_fail"; fi
# The public mirror's own secrets guard, run over what this branch changed since it left
# origin/main, so a LAN address or a house machine name is caught at merge rather than by
# publish-repo.sh after a release has shipped. The whole tree is checked by
# scripts/release-ready.sh; publish-repo.sh keeps its guard as the final barrier.
if [ ! -f scripts/publish-repo.sh ]; then
  :   # the public mirror itself has no publish-repo.sh, and nothing to guard against
elif PUBLIC_SAFE_BASE="$(git merge-base HEAD origin/main 2>/dev/null)"; then
  if ! scripts/lint-public-safe.sh --diff "$PUBLIC_SAFE_BASE" >&2; then
    red "  lint: this branch adds something the public mirror refuses (above)"
    lint_fail=1
  fi
else
  yellow "  public mirror guard skipped: no origin/main to compare this branch with"
fi
# The lock protocol is the release kit's lib/native-lock.sh: its pin, checked by
# release-kit/check below, refuses any local edit, and scripts/native-lock.sh only configures
# it. _method/tools/native-lock.sh is a byte copy of the same module for projects without the
# kit; a difference means one side is on another kit version, so it is named, not fatal (a
# primary _method checkout on an older branch must not stop every gate).
NATIVE_LOCK_CANONICAL="${BATON_NATIVE_LOCK_CANONICAL:-$HOME/Projects/_method/tools/native-lock.sh}"
if [ -f "$NATIVE_LOCK_CANONICAL" ] && ! cmp -s "$NATIVE_LOCK_CANONICAL" scripts/release-kit/lib/native-lock.sh; then
  yellow "  note: scripts/release-kit/lib/native-lock.sh differs from the shared copy at $NATIVE_LOCK_CANONICAL"
  yellow "  (sha256 $(shasum -a 256 scripts/release-kit/lib/native-lock.sh | cut -c1-12) here, $(shasum -a 256 "$NATIVE_LOCK_CANONICAL" | cut -c1-12) there); the kit is canonical."
fi
# The release design's browser page is generated from its Markdown; keep them in step.
if [ -f docs/release-design.md ] && ! python3 scripts/render-release-design.py --check >&2; then
  lint_fail=1
fi
[ "$lint_fail" -eq 0 ] && green "  lints clean" || { red "✗ LINT FAILED"; exit 1; }

# --- Release-script guards (fast, no Xcode) ---------------------------------
#
# Both of these were written to stop a specific defect coming back, and until now
# nothing ran either of them:
#
#   test-release-guard.sh   the tree cannot change under a running release, after
#                           a build uploaded as the wrong version
#   test-signing-patch.sh   the signing patch does not re-insert keys already in
#                           project.yml, after four releases did
#   test-app-store-metadata the App Store metadata tool reconciles the repo against
#                           App Store Connect correctly, driven against a mock so it
#                           needs no credentials and touches no live listing
#
# A guard nobody invokes is worse than one that cannot fail, because it still
# reads as coverage. `grep -n test-signing-patch scripts/test.sh` returned nothing
# on the day it was written, and the defect it guards is precisely the kind that
# hides — duplicate YAML keys holding identical values, which xcodegen resolves
# silently and no build ever complains about.
#
# They need no Xcode, no simulator and nothing from Apple, and finish in about a
# second each, so they run here rather than behind the iPhone build. They run even
# under SKIP_IOS: that flag means "the quick local loop", which is exactly when a
# release script gets edited without much thought.
#   test-crash-reporting-config
#                          protected Crashbox input can select only Crashbox or
#                          reporting-disabled, never a malformed/hosted fallback
#   test-lints             the two source lints above can actually fail — they were
#                          `grep … | grep -q .`, which under pipefail returns 141 on a
#                          match and reads as "nothing found", so a credential lint could
#                          pass while leaking
#   test-gate-diagnosis    THIS script's own failure report names the cause the log
#                          states, and never prints a header with nothing under it —
#                          it reported a codesign failure as "Compile errors:" and
#                          then listed none, twice in one afternoon
#   test-gate-counts       THIS script counts every test that ran, not just the ones the
#                          XCTest reporter rolls up — it reported a 157-test iPhone run as
#                          154 because swift-testing prints a different line, and would
#                          not have moved if all three had been deleted
#   test-testflight-exits  testflight.sh's exit code says the same thing as its last line —
#                          a metadata failure exited silently because `set -e` made the
#                          message dead code, and an unattached build exited 0.
#                          It also holds the phone's half of the dSYM retention: the
#                          archive's symbols are copied to their own per-build name before
#                          the next archive removes them, and every ending says whether
#                          they reached Crashbox
#   test-gate-lock         THIS script holds the Baton.app test host for its Mac step only,
#                          waits for it (or refuses at BATON_GATE_LOCK_WAIT=0) naming the
#                          holder, puts a waiting release first, keeps one run per simulator,
#                          and a record left by a killed gate does not wedge the next run —
#                          two gates used to app-host the same Baton.app and LaunchServices
#                          quit the first, reported as a runner death against an unrelated
#                          test
#   test-publish-guards    publish.sh's notarize wall clock is really armed, and a failed
#                          Gatekeeper assessment stops the release — the wall clock used to
#                          vanish silently without coreutils, and a rejected DMG published
#                          on a yellow line. Plus the Mac's dSYM retention: a
#                          release's symbols outlive the next release, and the DONE line
#                          says whether anyone uploaded them
#   test-crashbox-artifact-upload
#                          the generated mode-0600 credential is bounded and never
#                          reaches argv/output, and a response must match this exact
#                          project, release and archive before it becomes a receipt
#   test-untracked-credentials
#                          a credential-looking file that is untracked and not ignored is
#                          refused, on planted fakes including the exact .gitignore that let
#                          a live upload credential sit unprotected in ios/Config/
#   test-prefs-guard       the Mac step's preferences guard fails the gate on a cfprefsd that
#                          refuses writes, before and after the step, and on the xcodebuild
#                          log's own count; notes leaked test suites; never echoes a value and
#                          never touches the planted Preferences directory. cfprefsd refused
#                          writes machine-wide for eleven hours under a gate on 2026-10-22
#   test-probe-lock        the probe checks (scripts/probe-*.sh) run one at a time: a second
#                          run waits and names the holder, a killed run's lock is reclaimed,
#                          a live holder past the timeout gives status 3, and only the holder
#                          can release. Two agents' probes on one screen failed each other
#
#   release-kit/check      the vendored release kit is exactly its pinned version, and its
#                          tests pass on those bytes: the main guard, bounded
#                          notarization without pkill, tags, live checks
#   test-ship-main-guard   and every ship path is wired to it: publish.sh, testflight.sh,
#                          publish-site.sh, publish-repo.sh and the gateway deploy each
#                          refuse a planted unmerged commit before touching a stubbed tool.
#                          Production ran fixes main did not have in six projects (E19)
#   test-backup-repo       the private backup pushes branches the remote lacks, accepts a
#                          local branch that is only BEHIND the remote, still pushes tags,
#                          and refuses a diverged one. A bare `push --all` failed the daily
#                          repo-backup over a stale local main with nothing missing
#   test-offsite-backup    the home server's offsite backup and restore (gateway/deploy/backup/) refuse
#                          without a key or a version-2 immutable helper, record the four receipt
#                          states honestly, never put a key or transport value in a log, and
#                          restore an older generation under the newest one's tombstones and
#                          enforcement overlay. Stubs for the helper, docker and flock
#   test-backup-mac-native the Mac native offsite backup (scripts/backup-mac-native.sh, profile A)
#                          refuses without a key, a loose holder or rclone config, or an existing
#                          remote object, records the four receipt states honestly, checks in to
#                          the deadman exactly once and only after integrity, never puts a key or
#                          rclone token in a log, and its export round-trips through a real
#                          `defaults import`. Stubs for rclone, ssh, security, defaults
#   test-gate-receipt      a passing full gate's receipt is reused by both releases only for the
#                          same commit, gate script and Xcode on a clean tree, and every refusal
#                          says why
#   test-lint-public-safe  the merge-time copy of publish-repo.sh's own secrets guard still finds
#                          its blocks, refuses what the mirror refuses and scopes --diff
#   test-release-ready     the release-readiness report names every precondition, prints no
#                          secret and reads the gate lock without taking it
#   sound-machine/test-make-loops
#                          tools/sound-machine/make-loops.py makes seamless, gapless loops from
#                          synthetic 96 kHz sources and its check refuses a wrong rate, mono,
#                          a short or loud loop, an unlisted sound and a clicking or gapped
#                          seam. About 15 s; it skips without ffmpeg
#
# The guard itself then runs over THIS tree: a gate that goes green with a live
# credential lying where `git add -A` would take it has certified the wrong thing.
if ! scripts/check-untracked-credentials.sh "$PWD"; then
  red "✗ credential-looking file in the working tree (see above)"
  exit 1
fi
for guard in test-release-guard test-signing-patch test-app-store-metadata test-crash-reporting-config test-lints test-gate-diagnosis test-gate-counts test-testflight-exits test-gate-lock test-publish-guards test-mac-association-signing test-crashbox-artifact-upload test-untracked-credentials test-probe-lock release-kit/check test-ship-main-guard test-backup-repo test-offsite-backup test-backup-mac-native test-gate-receipt test-lint-public-safe test-release-ready test-prefs-guard sound-machine/test-make-loops; do
  # A guard named by path (release-kit/check) must not put its slash into the log name:
  # mktemp -t then targets a subdirectory of $TMPDIR that does not exist, and the gate died
  # here on every run from the release kit's adoption until 0.19.12.
  GUARD_LOG="$(mktemp -t "baton-${guard//\//-}.XXXXXX").log"
  if [ -x "scripts/$guard.sh" ]; then
    guard_cmd=("scripts/$guard.sh")
  elif [ -x "ios/scripts/$guard.sh" ]; then
    guard_cmd=("ios/scripts/$guard.sh")
  elif [ -x "tools/$guard.sh" ]; then
    guard_cmd=("tools/$guard.sh")
  else
    guard_cmd=(python3 "ios/scripts/$guard.py")
  fi
  if "${guard_cmd[@]}" >"$GUARD_LOG" 2>&1; then
    summary="$(grep -oE '[0-9]+ passed[,a-z0-9 ]*' "$GUARD_LOG" | tail -1)"
    green "  $guard: ${summary:-ok}"
    rm -f "$GUARD_LOG"
  else
    red "✗ $guard FAILED — $GUARD_LOG"
    sed 's/^/    /' "$GUARD_LOG" >&2
    exit 1
  fi
done
# The Sound Machine loops this tree would bundle (SoundMachineAssets/, private repo only): 48 kHz
# stereo, AAC or ALAC, 3 to 5 minutes, -23 LUFS within 1 LU, a seamless wrap, and each named
# in LICENSES.md (specs/sound-machine.md, Verification: Assets). Without the folder it skips.
# About a second per loop.
if SM_OUT="$(python3 tools/sound-machine/make-loops.py check 2>&1)"; then
  green "  sound machine loops: $(tail -1 <<<"$SM_OUT" | sed 's/^sound machine loops: //')"
else
  red "✗ Sound Machine loops FAILED"
  sed 's/^/    /' <<<"$SM_OUT" >&2
  exit 1
fi

# --- The Python a RELEASE gets is not the Python this gate gets --------------
#
# `testflight.sh` prepends /usr/bin to PATH so Apple's rsync wins the lookup during
# -exportArchive (Homebrew's rsync makes exportArchive die with a bare "Copy failed").
# That prepend also decides which `python3` the whole release sees: macOS's own 3.9,
# while a developer shell finds Homebrew's. The three release scripts run under the
# release's one.
#
# On 2026-09-07 that difference stopped the 1.1 release at the first stage. Python
# evaluates annotations at def time before 3.10, so `status: int | None` in asc.py
# raised TypeError on import — in asc.py, app-store-metadata.py and attach-build.py
# alike, since both import it. Under a release, and nowhere else: the guard loop
# above had just printed "test-app-store-metadata: 43 passed" for the same files.
# attach-build.py is the one that would have hurt, because it runs AFTER the upload,
# and the whole reason it exists is that a build nobody attaches is invisible to
# testers while looking perfectly fine in App Store Connect.
#
# Loading the module is the whole check: the failure is at def time, not at call time.
RELEASE_PYTHON="$(PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH" command -v python3)"
RELPY_ERR="$(mktemp -t baton-relpy.XXXXXX).err"
for script in asc app-store-metadata attach-build; do
  if ! "$RELEASE_PYTHON" -c "
import importlib.util, sys
spec = importlib.util.spec_from_file_location('m', 'ios/scripts/$script.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
" 2>"$RELPY_ERR"; then
    red "✗ ios/scripts/$script.py does not load under the release's Python"
    red "  $RELEASE_PYTHON ($("$RELEASE_PYTHON" --version 2>&1))"
    sed 's/^/    /' "$RELPY_ERR" >&2
    red "  A release runs these with /usr/bin first on PATH. Keep 3.10+ syntax out,"
    red "  or add 'from __future__ import annotations' as asc.py explains."
    exit 1
  fi
done
rm -f "$RELPY_ERR"
green "  release python: ios/scripts/*.py load under $("$RELEASE_PYTHON" --version 2>&1)"

# And the suite itself, under that same Python. The import check above proves the
# modules load; this proves they still behave, which is the half that would otherwise
# only ever be observed mid-release.
if [ "$RELEASE_PYTHON" != "$(command -v python3)" ]; then
  RELPY_LOG="$(mktemp -t baton-relpy.XXXXXX).log"
  if "$RELEASE_PYTHON" ios/scripts/test-app-store-metadata.py >"$RELPY_LOG" 2>&1; then
    green "  release python: test-app-store-metadata $(grep -oE '[0-9]+ passed[,a-z0-9 ]*' "$RELPY_LOG" | tail -1)"
    rm -f "$RELPY_LOG"
  else
    red "✗ test-app-store-metadata FAILS under the release's Python — $RELPY_LOG"
    sed 's/^/    /' "$RELPY_LOG" >&2
    exit 1
  fi
fi

# --- Is the repo's App Store listing still what is published? ----------------
#
# The guard above proves the tool works. This asks the question the tool exists for,
# against the real App Store Connect: has anyone edited the listing in the web form
# since the repo last looked? If so, `ios/metadata/en-US.json` is a lie and
# `AppStoreMetadataTests` has been guarding values nobody ships.
#
# NOT --strict here, and that is a deliberate asymmetry worth stating. Without ASC
# credentials or a network this prints SKIP and passes, because failing the whole
# suite on a laptop that has no App Store key would teach everyone to bypass the
# gate, and a bypassed gate checks nothing. `testflight.sh` runs the same command
# WITH --strict, so a release cannot skip it — that is where skipping would actually
# cost something.
#
# A pending change (the repo ahead of live, waiting on a release) is reported and
# does not fail. It is the normal state for weeks at a time, and a check that is red
# for a month is one people stop reading.
if [ -f ios/scripts/.testflight.env ]; then
  set -a; . ios/scripts/.testflight.env; set +a
fi
META_LOG="$(mktemp -t baton-metadata.XXXXXX).log"
if python3 ios/scripts/app-store-metadata.py check >"$META_LOG" 2>&1; then
  green "  app-store-metadata: $(grep -oE '(CLEAN|PENDING|SKIP).*' "$META_LOG" | head -1)"
  rm -f "$META_LOG"
else
  red "✗ App Store metadata has DRIFTED from the repo — $META_LOG"
  sed 's/^/    /' "$META_LOG" >&2
  exit 1
fi

# --- iPhone build (cross-platform breakage guard) ---------------------------
#
# This repo ships two apps over shared packages, and until now the gate only ever
# built one of them. Merging the AVAudioEngine work proved what that costs: the
# engine's per-app output routing is CoreAudio HAL, which does not exist on iOS,
# so the iPhone app stopped compiling — while this script reported 1228 tests
# passing and 0 failures over the very same tree. A green gate meant one app was
# healthy, and said nothing at all about the other.
#
# A build, not a test run: the phone's own suite runs on its own hardware and is
# not what leaked. What leaked was compilation of shared code against a second
# SDK, and that is exactly what this catches. Cheap insurance — it runs before
# the long Mac suite so cross-platform breakage fails in minutes, not after.
#
# SKIP_IOS=1 for a fast Mac-only loop while iterating; never for a merge.
if [ -z "${SKIP_IOS:-}" ]; then
  IOS_LOG="$(mktemp -t baton-ios-build.XXXXXX).log"
  # Sibling of the log, so the two are findable together, and a fresh mktemp name each run
  # means xcodebuild never refuses an existing bundle path. Same shape as the Mac stage's.
  IOS_RESULT_BUNDLE="${IOS_LOG%.log}.xcresult"
  # Before generating, not after: xcodegen enumerates ios/Resources/ as it builds the
  # project, and the two guides are gitignored, so on a clean checkout they are absent at
  # that moment and never reach the bundle. See ios/scripts/sync-help.sh.
  ./ios/scripts/sync-help.sh
  ( cd ios && xcodegen generate >/dev/null )

  # Prefer running the phone's unit tests on a simulator: that compiles the shared
  # packages against the iOS SDK *and* exercises the phone-only logic (the audio-session
  # rules for the engine, which have no macOS equivalent and which the Mac suite therefore
  # cannot cover). Falls back to a device build where no simulator is installed — still
  # enough to catch the cross-platform compile breakage this step exists for.
  #
  # The UI tests are deliberately NOT here: they drive a real app against Navidrome's
  # public demo server, so a merge would depend on a third party being up, and the whole
  # suite is about 40 minutes against this gate's 8-12.
  #
  # That exclusion is still right, and it used to mean nothing ran them at all — which is
  # how the only test that photographs the Music Friend composer sat broken for an unknown
  # period. They now run on the **release** path: `testflight.sh` runs a bounded
  # release set through `ios/scripts/ui-tests.sh`, blocking, with skips reported as skips.
  # Same split as the App Store metadata check below, for the same reason.
  #
  #   ./ios/scripts/ui-tests.sh                                   # everything, ~40 min
  #   ./ios/scripts/ui-tests.sh -only BatonMobileUITests/FullWalkUITests
  # Selected by UDID, not by name. A name is resolved by xcodebuild at launch time and
  # gives us nothing to wait on; a UDID is a device we can boot and then block until it is
  # actually ready. See the boot gate below for why that matters.
  #
  # BATON_IOS_SIM_UDID picks a device for this run. Each device has its own `sim-<UDID>` lock
  # for this step, so two runs never share one simulator, and two runs given different
  # devices (and different BATON_DERIVED_DATA) test in parallel.
  IOS_SIM_INFO="$(xcrun simctl list devices available -j 2>/dev/null \
    | BATON_IOS_SIM_UDID="${BATON_IOS_SIM_UDID:-}" python3 -c "
import os, sys, json
want = os.environ.get('BATON_IOS_SIM_UDID', '')
try:
    devices = json.load(sys.stdin)['devices']
except Exception:
    sys.exit()
for runtime, entries in devices.items():
    if 'iOS' in runtime:
        for entry in entries:
            if (entry['udid'] == want) if want else ('iPhone' in entry['name']):
                print(entry['udid'] + '\t' + entry['name'])
                sys.exit()
" 2>/dev/null)"
  if [ -n "${BATON_IOS_SIM_UDID:-}" ] && [ -z "$IOS_SIM_INFO" ]; then
    red "✗ BATON_IOS_SIM_UDID=$BATON_IOS_SIM_UDID is not an available iOS simulator"
    exit 1
  fi
  IOS_SIM_UDID="${IOS_SIM_INFO%%$'\t'*}"
  IOS_SIM="${IOS_SIM_INFO#*$'\t'}"
  IOS_DD_LOCK="$(native_lock_derived_name "${DERIVED}-ios")"

  if [ -n "$IOS_SIM_UDID" ]; then step_lock "sim-$IOS_SIM_UDID" "${DERIVED}-ios"; fi
  step_lock "$IOS_DD_LOCK" "${DERIVED}-ios"
  set +e
  if [ -n "$IOS_SIM_UDID" ]; then
    # --- Wait for a settled simulator, rather than racing one ------------------
    #
    # Observed 2026-08-12: this stage failed with
    #
    #   FBSOpenApplicationServiceErrorDomain Code=1 "Simulator device failed to launch
    #   io.tonebox.baton" … Busy ("Application failed preflight checks")
    #
    # No compile errors — the app built and SpringBoard refused to start it. In isolation
    # minutes later on the same tree: 110 tests, 0 failures. The trigger is running gates
    # back to back, so the previous run's simulator is still settling when the next one
    # launches. The cost is the whole gate (~15 min), and it lands *before* the Mac suite,
    # so nothing else gets run either.
    #
    # The fix is to WAIT, not to retry. Re-attempting a failed launch is how a gate stops
    # meaning anything — the same principle as the flaky-test rule in CLAUDE.md. So:
    # `bootstatus -b` boots the device if needed and blocks until it reports ready, which
    # is the state xcodebuild would otherwise have assumed. Its own help says it is safe to
    # call before booting has started.
    #
    # Not fatal on its own: if the wait fails, the launch may still work, and turning a
    # healthy run red over a boot probe would be its own version of this bug. The
    # classification below is what makes a genuine launch failure legible.
    bold "==> Waiting for simulator $IOS_SIM to settle ($IOS_SIM_UDID)"
    if xcrun simctl bootstatus "$IOS_SIM_UDID" -b >/dev/null 2>&1; then
      green "  simulator ready"
    else
      red "  simulator did not report ready — continuing, the launch may still succeed"
    fi

    bold "==> iPhone tests on $IOS_SIM (shared-package guard)"
    # Xcode 26.6 collected a simulator sysdiagnose after a green 240-test run,
    # then waited for simctl's full 600-second timeout. A fresh simulator boot
    # reproduced it; this option removed the wait in the same test command.
    # The result bundle and xcodebuild log still report test failures.
    xcodebuild test \
      -project ios/BatonMobile.xcodeproj \
      -scheme BatonMobile \
      -destination "id=$IOS_SIM_UDID" \
      -only-testing:BatonMobileTests \
      -collect-test-diagnostics never \
      -derivedDataPath "${DERIVED}-ios" \
      -resultBundlePath "$IOS_RESULT_BUNDLE" >"$IOS_LOG" 2>&1
    ios_status=$?
    ios_what="iPhone tests"
  else
    # Yellow, not bold: this is a check that could not run, and `yellow` exists for
    # exactly that distinction. In bold it read like an ordinary step, so a machine with
    # no simulator runtime produced a log where the iPhone stage looked done. It is not:
    # the app compiles and no phone test executes.
    yellow "==> Building iPhone app only (no simulator installed): BatonMobileTests will not run"
    GATE_SKIPS="${GATE_SKIPS:+$GATE_SKIPS,}iphone-tests"
    xcodebuild build \
      -project ios/BatonMobile.xcodeproj \
      -scheme BatonMobile \
      -destination 'generic/platform=iOS' \
      -derivedDataPath "${DERIVED}-ios" \
      CODE_SIGNING_ALLOWED=NO >"$IOS_LOG" 2>&1
    ios_status=$?
    ios_what="iPhone build"
  fi
  set -e
  step_unlock "$IOS_DD_LOCK"
  if [ -n "$IOS_SIM_UDID" ]; then step_unlock "sim-$IOS_SIM_UDID"; fi

  if [ "$ios_status" -eq 0 ]; then
    # The result bundle, not the log. This was `grep -hoE 'Executed [0-9]+ tests?' | tail -1`
    # — the XCTest rollup, which cannot see a swift-testing test and so reported 154 for a
    # run of 157. See `bundle_counts` above for the measurement and why it matters more
    # than three tests.
    ios_counts="$(bundle_counts "$IOS_RESULT_BUNDLE")"
    ios_failed_n=""
    if [ -n "$ios_counts" ]; then
      ios_n="$(printf '%s\n' "$ios_counts" | awk '{ print $1 }')"
      ios_failed_n="$(printf '%s\n' "$ios_counts" | awk '{ print $3 }')"
      ios_count="$(printf '%s\n' "$ios_counts" \
        | awk '{ printf "%s tests: %s passed, %s failed, %s skipped", $1, $2, $3, $4 }')"
    else
      # Degraded but still counting both reporters. Kept because a scraped count beats
      # none (an older xcresulttool, a run killed before the bundle was written), and
      # because the build-only branch above has no bundle at all and never will.
      ios_n="$(log_test_total "$IOS_LOG")"
      ios_count=""
      if [ -n "$ios_n" ]; then ios_count="$ios_n tests (scraped from the log — no result bundle)"; fi
    fi
    # Zero tests is not a pass — but only when this was a *test* run. The build-only
    # branch above (no simulator installed) legitimately executes none, and it is the one
    # case here where an empty run is expected rather than suspicious. The guard is
    # stronger now that it counts the whole population rather than the XCTest half of it.
    if [ "$ios_what" = "iPhone tests" ] && [ "${ios_n:-0}" -eq 0 ] && empty_run_is_failure; then
      red "✗ ${ios_what} executed NO tests — exit 0, and nothing was proved"
      red "  The build succeeded and the filter matched nothing: check -only-testing:BatonMobileTests"
      red "  still names a target that exists. ALLOW_NO_TESTS=1 to accept an empty run."
      red "  Full log: $IOS_LOG"
      exit 1
    fi
    # And a bundle recording failures overrides a zero exit, exactly as the Mac summary
    # below does: that is the direction that actually ships a broken build, because nobody
    # re-reads a log that says everything passed.
    if [ -n "$ios_failed_n" ] && [ "$ios_failed_n" -gt 0 ]; then
      red "✗ ${ios_what}: xcodebuild exited 0 but the result bundle records $ios_failed_n failure(s) — trusting the bundle"
      red "  Full log: $IOS_LOG"
      red "  Result bundle: $IOS_RESULT_BUNDLE"
      exit 1
    fi
    green "  ${ios_what} pass${ios_count:+ — $ios_count}"
  else
    # A launch failure and a test failure are not the same news, and until now they read
    # identically: "the other app is broken", which is a claim about the code. When
    # SpringBoard refuses to start the app there is no finding at all — nothing ran.
    # Saying so is the difference between "investigate the diff" and "the machine was
    # busy", at the moment that distinction is most expensive to work out by hand.
    #
    # Note this does NOT retry, and it still fails the gate. Whether an environmental
    # launch failure should ever be retried is a live question (it changes what a red gate
    # means), and prevention above is the half that does not need it answered.
    if grep -qE 'FBSOpenApplicationServiceErrorDomain|failed preflight checks|Simulator device failed to launch|Unable to boot device' "$IOS_LOG"; then
      red "✗ ${ios_what} could not LAUNCH — this is environmental, not a code finding"
      red "  The simulator refused to start the app, so no test result exists either way."
      grep -E 'FBSOpenApplicationServiceErrorDomain|failed preflight checks|Simulator device failed to launch|Unable to boot device' "$IOS_LOG" \
        | sed 's/^/    /' | head -5 >&2 || true
      red "  Simulator: $IOS_SIM ($IOS_SIM_UDID). Current state:"
      xcrun simctl list devices | grep -F "$IOS_SIM_UDID" | sed 's/^/    /' >&2 || true
      red "  The gate still fails. Re-run once the device has settled — do not paper over a"
      red "  repeat: a launch that keeps failing on a settled simulator is a real finding."
    else
      red "✗ ${ios_what} FAILED — the other app is broken"
      diagnose_build_failure "$IOS_LOG"
    fi
    red "  Full log: $IOS_LOG"
    # Only when the run got far enough to write one — the build-only branch never does,
    # and naming a path that does not exist is its own small lie.
    if [ -d "$IOS_RESULT_BUNDLE" ]; then
      red "  Result bundle: $IOS_RESULT_BUNDLE"
    fi
    exit "$ios_status"
  fi
  # --- Watch build -----------------------------------------------------------
  #
  # The third app, and the one nobody remembers. It is PARKED, not shipping — see
  # docs/watch-app-parked.md — and this build is precisely what makes parking it safe.
  #
  # It links the same packages and had been failing to compile since the offline-envelope
  # fallback landed: a call to a `#if !os(watchOS)` type that was not itself guarded, which
  # went unnoticed for exactly as long as nothing built it. The engine merge then broke it a
  # second, independent way.
  #
  # It is also what keeps `EngineDeckUnavailable.swift` honest: the watch stand-in for
  # `EngineDeckBridge` must keep pace with the real one, and this build is the only thing
  # that enforces that.
  WATCH_SIM="$(xcrun simctl list devices available -j 2>/dev/null | python3 -c "
import sys, json
try:
    devices = json.load(sys.stdin)['devices']
except Exception:
    sys.exit()
for runtime, entries in devices.items():
    if 'watchOS' in runtime and entries:
        print(entries[0]['udid'])
        sys.exit()
" 2>/dev/null)"

  if [ -n "$WATCH_SIM" ]; then
    bold "==> Building Watch app"
    # Generate the Watch project the same way the Mac and iPhone ones are generated
    # above. The .xcodeproj is gitignored, so on a fresh clone it does not exist and
    # this step failed with "watch/BatonWatch.xcodeproj does not exist" — invisible on
    # a machine where an earlier run had left one behind.
    ( cd watch && xcodegen generate >/dev/null )
    WATCH_LOG="$(mktemp -t baton-watch-build.XXXXXX).log"
    # A build for a simulator destination boots nothing, so only its DerivedData is locked.
    WATCH_DD_LOCK="$(native_lock_derived_name "${DERIVED}-watch")"
    step_lock "$WATCH_DD_LOCK" "${DERIVED}-watch"
    set +e
    xcodebuild build \
      -project watch/BatonWatch.xcodeproj \
      -scheme BatonWatch \
      -destination "id=$WATCH_SIM" \
      -derivedDataPath "${DERIVED}-watch" \
      CODE_SIGNING_ALLOWED=NO >"$WATCH_LOG" 2>&1
    watch_status=$?
    set -e
    step_unlock "$WATCH_DD_LOCK"
    if [ "$watch_status" -eq 0 ]; then
      green "  Watch builds"
    else
      red "✗ WATCH BUILD FAILED — shared-package change broke the third app"
      diagnose_build_failure "$WATCH_LOG"
      red "  Full log: $WATCH_LOG"
      exit "$watch_status"
    fi
  else
    # The Watch app is parked, and CLAUDE.md says the gate building it "is what makes
    # parking safe": it silently stopped compiling twice and nobody noticed, because
    # nothing built it. On a machine with no watchOS runtime that guard does not fire, and
    # printing the fact in bold made the log read as though it had.
    #
    # And a release is where a skip actually costs something, which is the split this repo
    # already makes for the App Store metadata check and for the phone's UI tests. CLEAN=1
    # is publish.sh's release-grade run, so under it this refuses rather than warns: the
    # machine cutting a release is the owner's, it has the runtime, and a release that
    # quietly stopped checking the Watch is how the Watch stopped compiling twice.
    if [ -n "${CLEAN:-}" ] && [ -z "${ALLOW_WATCH_SKIP:-}" ]; then
      red "✗ WATCH BUILD CANNOT RUN: no watchOS simulator runtime is installed"
      red "  This is a release-grade run (CLEAN=1), and the Watch build is what makes"
      red "  parking the Watch app safe. Install a watchOS runtime (Xcode > Settings >"
      red "  Components), or ALLOW_WATCH_SKIP=1 to publish with the Watch unverified."
      exit 1
    fi
    yellow "==> Watch build skipped (no watchOS simulator installed): the parked Watch app is unverified against this shared-package change"
    GATE_SKIPS="${GATE_SKIPS:+$GATE_SKIPS,}watch"
  fi
else
  bold "==> Skipping iPhone and Watch checks (SKIP_IOS set)"
fi

# --- The gateway ------------------------------------------------------------------
#
# The fourth thing this repo ships, and until now the only one nothing built. That is
# precisely the hole the Watch app fell through twice — it silently stopped compiling and
# nobody noticed, because no gate touched it — and the Watch is *parked*, while the gateway
# is load-bearing for phone sync. It also shares `Packages/`, so a change there can break it
# exactly the way the audio-engine merge broke the iPhone.
#
# Fast: a SwiftPM build and its unit tests, no simulator. Skipped with the iPhone and Watch
# under SKIP_IOS, since that flag means "the quick local loop".
if [ -z "${SKIP_IOS:-}" ]; then
  bold "==> Gateway build + tests"
  GATEWAY_LOG="$(mktemp -t baton-gateway.XXXXXX).log"
  set +e
  ( cd gateway && swift test ) >"$GATEWAY_LOG" 2>&1
  gateway_status=$?
  set -e
  if [ "$gateway_status" -eq 0 ]; then
    # Both reporters, summed. `swift test` writes no result bundle, so the log is all there
    # is — but the log carries two rollups and this line used to read only the XCTest one.
    # The gateway has no `@Test` tests today; the whole point is that the number will move
    # on the day it gets one, rather than silently staying put.
    gateway_n="$(log_test_total "$GATEWAY_LOG")"
    # Zero tests is not a pass, here as everywhere else. `swift test` exits 0 when the
    # target has no tests left in it, so a rename or a target dropped from Package.swift
    # would have printed a green "its tests pass" line over a run that proved nothing,
    # on the one component described two comments up as load-bearing for phone sync. The
    # iPhone stage and the Mac summary have routed through `empty_run_is_failure` for this
    # reason since an internal task; this stage was the one that did not.
    if [ "${gateway_n:-0}" -eq 0 ] && empty_run_is_failure; then
      red "✗ GATEWAY executed NO tests: exit 0, and nothing was proved"
      red "  swift test succeeded and ran nothing: check gateway/Package.swift still lists"
      red "  a test target, and that its tests were not renamed out of it."
      red "  ALLOW_NO_TESTS=1 to accept an empty run."
      red "  Full log: $GATEWAY_LOG"
      exit 1
    fi
    green "  gateway builds and its tests pass${gateway_n:+ — $gateway_n tests}"
  else
    red "✗ GATEWAY FAILED — the home gateway no longer builds or its tests fail"
    grep -E 'error:|failed' "$GATEWAY_LOG" | sed 's/^/    /' | head -20 >&2 || true
    red "  Full log: $GATEWAY_LOG"
    exit "$gateway_status"
  fi

  # The gateway is the one part of Baton meant to run on Linux, and until 2026-08-29 it could
  # not: BatonAgentKit pulled in the whole AVFoundation audio engine for three read-only
  # properties. Nothing noticed for a long time, because the only thing that ever built the
  # gateway was this script, on macOS, where the Apple branch of every `#if` compiles fine.
  #
  # So building it for Linux is the check. Docker itself is not on this Mac; the deploy host (WEB01) has it,
  # and its Docker is what `gateway/deploy/deploy.sh` already builds against for a real
  # deploy. This stage reuses that script's rsync + `docker build` shape (only the packages
  # the gateway's dependency graph reaches, not the whole repo) but against a throwaway tag,
  # `baton-gateway:gate`, in a directory of its own on the host, so it can never touch the
  # running container, its named volume, or `docker compose`.
  #
  # Then the gateway package's tests, on Linux, in the same pinned swift:6.0-jammy that
  # share.Dockerfile builds baton-share with (the pin is read from that file, so moving it
  # moves this). Until 2026-10-22 this stage was a build only, and 45 tests that failed on
  # Linux, two of them crashing the runner, went unseen until a deploy ran them by hand
  # The tests run in a throwaway container as the host
  # user, over the same directory, so no root-owned file is left behind. specs/share-crypto
  # goes too: the mixtape tests read the independent vectors from it. The test image adds
  # SQLite's headers and ffmpeg, which the gateway image ships for book chapters, so the four
  # book-export tests run rather than skip.
  #
  # Two things keep the test run from leaking into the next gate (review FBF4E672):
  #   * Its build products go to `.gate-tests-build` at the top of the gate directory, outside
  #     the copied `gateway/`, and a `.dockerignore` written there each run keeps that and any
  #     `.build` out of every `docker build` context. Without both, `COPY gateway gateway`
  #     took a ~1 GB `.build` into the image build, busting its cache and growing the host
  #     on every gate. The scratch path is still reused from one gate to the next.
  #   * The container is bounded inside itself (`--init`, `timeout -k 30`, well under the
  #     outer wall clock) and has a fixed name that is removed before each run and, on any
  #     failure, before the lock is released. The outer `timeout` only kills the local ssh;
  #     without these, a hung test kept running on the host after the lock was free.
  #     BATON_GATE_LINUX_TEST_TIMEOUT (seconds, default 1080) moves the inner bound.
  #
  # A lint above catches the one class of Linux break seen so far, a bare import of a
  # framework the shim exists to cover. It does not catch an API-level gap, which only a real
  # Linux compiler can: BatonAgentKit pulling in the whole playback engine for three
  # read-only properties was exactly that shape, and no lint would have caught it.
  #
  # Skipped, in yellow, when WEB01 is unset or the host does not answer within a few seconds, because an
  # unreachable builder is *not measurable* rather than broken, the same judgement the
  # conversation eval makes about an unreachable model host. Bounded by a wall clock so a
  # hung ssh (a sleeping host that still answers ARP, a stalled rsync) cannot stall the gate
  # the way `notarytool submit` has stalled a release.
  LINUX_GATEWAY_HOST="${WEB01:-}"
  if [ "${SKIP_LINUX_GATEWAY:-0}" != "1" ] \
     && ssh -o ConnectTimeout=5 -o BatchMode=yes "$LINUX_GATEWAY_HOST" 'command -v docker' >/dev/null 2>&1; then
    bold "==> Gateway builds and tests for Linux on $LINUX_GATEWAY_HOST (agent-layer platform guard)"

    # Same portable wall clock as `scripts/publish.sh`'s notarize step: `timeout` is not a
    # macOS builtin, Homebrew's coreutils supplies it as `timeout` or `gtimeout` depending on
    # how it was installed, and perl's alarm is the fallback that needs nothing installed. A
    # shim that silently drops the bound on a machine without coreutils is worse than none,
    # because it also removes the reason to look, so the last resort says so instead.
    if command -v timeout >/dev/null; then
      :
    elif command -v gtimeout >/dev/null; then
      timeout() { gtimeout "$@"; }
    elif command -v perl >/dev/null; then
      timeout() {
        local secs="$1"; shift
        perl -e 'my $s = shift @ARGV; alarm $s; exec @ARGV or die "exec: $!";' "$secs" "$@"
      }
    else
      yellow "  no wall clock available (timeout, gtimeout and perl are all absent);"
      yellow "  running the Linux build unbounded. Install coreutils to restore the bound."
      timeout() { shift; "$@"; }
    fi

    LINUX_REMOTE_DIR="${LINUX_GATEWAY_REMOTE_DIR:-baton-gateway-gate}"
    LINUX_TEST_BASE="$(sed -n 's/^FROM \(swift:6\.0-jammy@sha256:[0-9a-f]\{64\}\) AS build$/\1/p' gateway/deploy/share.Dockerfile)"
    if [ -z "$LINUX_TEST_BASE" ]; then
      red "✗ no pinned swift:6.0-jammy build stage in gateway/deploy/share.Dockerfile to run the Linux tests in"
      exit 1
    fi
    LINUX_TEST_TIMEOUT="${BATON_GATE_LINUX_TEST_TIMEOUT:-1080}"
    case "$LINUX_TEST_TIMEOUT" in ''|*[!0-9]*) red "✗ BATON_GATE_LINUX_TEST_TIMEOUT must be whole seconds"; exit 1 ;; esac
    LINUX_TEST_CONTAINER=baton-gateway-gate-tests
    LINUX_LOG="$(mktemp -t baton-gateway-linux.XXXXXX).log"
    LINUX_BUILD_SH="$(mktemp -t baton-gateway-linux-build.XXXXXX).sh"
    cat > "$LINUX_BUILD_SH" <<BUILDEOF
set -euo pipefail
ssh "$LINUX_GATEWAY_HOST" "mkdir -p ~/$LINUX_REMOTE_DIR/Packages ~/$LINUX_REMOTE_DIR/specs"
rsync -a --delete --exclude '.build' --exclude '.git' \\
  Packages/BatonAgentKit Packages/BatonSubsonicKit Packages/BatonSubsonicModels Packages/BatonMCPProtocol Packages/BatonDocuments Packages/BatonShareKit \\
  "$LINUX_GATEWAY_HOST:~/$LINUX_REMOTE_DIR/Packages/"
rsync -a --delete --exclude '.build' gateway/ "$LINUX_GATEWAY_HOST:~/$LINUX_REMOTE_DIR/gateway/"
rsync -a --delete specs/share-crypto "$LINUX_GATEWAY_HOST:~/$LINUX_REMOTE_DIR/specs/"
printf '**/.build\n.gate-tests-build\n' | ssh "$LINUX_GATEWAY_HOST" "cat > ~/$LINUX_REMOTE_DIR/.dockerignore"
ssh "$LINUX_GATEWAY_HOST" "cd ~/$LINUX_REMOTE_DIR && cp gateway/deploy/Dockerfile . && docker build -f Dockerfile -t baton-gateway:gate ."
echo "==> Linux gateway tests"
printf 'FROM %s\nRUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev ffmpeg && rm -rf /var/lib/apt/lists/*\n' "$LINUX_TEST_BASE" \\
  | ssh "$LINUX_GATEWAY_HOST" "docker build -q -t baton-gateway:gate-tests -"
ssh "$LINUX_GATEWAY_HOST" "docker rm -f $LINUX_TEST_CONTAINER >/dev/null 2>&1 || true"
ssh "$LINUX_GATEWAY_HOST" "cd ~/$LINUX_REMOTE_DIR && docker run --rm --init --name $LINUX_TEST_CONTAINER --user \\\$(id -u):\\\$(id -g) -e HOME=/tmp -v \\\$PWD:/src -w /src/gateway baton-gateway:gate-tests timeout -k 30 $LINUX_TEST_TIMEOUT swift test --scratch-path /src/.gate-tests-build"
BUILDEOF
    # Every gate uses the same directory and image tag on that host, so one at a time.
    step_lock gateway-linux-build "$LINUX_GATEWAY_HOST:~/$LINUX_REMOTE_DIR"
    set +e
    timeout 1500 bash "$LINUX_BUILD_SH" >"$LINUX_LOG" 2>&1
    linux_status=$?
    if [ "$linux_status" -ne 0 ]; then
      # Whatever stopped the run, its container must not outlive the lock.
      timeout 60 ssh -o BatchMode=yes "$LINUX_GATEWAY_HOST" "docker rm -f $LINUX_TEST_CONTAINER" >>"$LINUX_LOG" 2>&1
    fi
    set -e
    step_unlock gateway-linux-build
    rm -f "$LINUX_BUILD_SH"
    linux_n="$(log_test_total "$LINUX_LOG")"
    if [ "$linux_status" -eq 0 ] && [ "${linux_n:-0}" -eq 0 ] && empty_run_is_failure; then
      red "✗ LINUX GATEWAY executed NO tests: exit 0, and nothing was proved"
      red "  Full log: $LINUX_LOG"
      exit 1
    elif [ "$linux_status" -eq 0 ]; then
      green "  gateway builds for Linux on $LINUX_GATEWAY_HOST and its tests pass there${linux_n:+ — $linux_n tests}"
    elif grep -q '^==> Linux gateway tests' "$LINUX_LOG"; then
      red "✗ GATEWAY TESTS FAIL ON LINUX (swift:6.0-jammy on $LINUX_GATEWAY_HOST)"
      red "  The build passed; a test failed, crashed the runner, or the tests passed their"
      red "  ${LINUX_TEST_TIMEOUT}-second bound (exit 124) or the step its 25 minutes."
      grep -E "error: |Fatal error|Test Case .* failed|Executed [0-9]+ tests" "$LINUX_LOG" | cut -c1-300 | sed 's/^/    /' | head -20 >&2 || true
      red "  Full log: $LINUX_LOG"
      exit "$linux_status"
    else
      red "✗ GATEWAY NO LONGER BUILDS FOR LINUX"
      red "  Something in BatonAgentKit (or below it) now needs an Apple-only framework, or"
      red "  the build on $LINUX_GATEWAY_HOST timed out after 25 minutes."
      red "  The usual cause is a new import that reaches BatonPlaybackKit; see RemotePlayerContext."
      grep -E "error:|no such module" "$LINUX_LOG" | sed 's/^/    /' | head -15 >&2 || true
      red "  Full log: $LINUX_LOG"
      exit "$linux_status"
    fi
  else
    GATE_SKIPS="${GATE_SKIPS:+$GATE_SKIPS,}linux-gateway"
    yellow "  Linux gateway build skipped: $LINUX_GATEWAY_HOST did not answer with a usable"
    yellow "  docker within 5 seconds. The agent layer's platform boundary is unverified."
  fi
fi

bold "==> Running tests ($SCHEME)"
# Sibling of the log, so the two are findable together and a fresh mktemp name each run
# means xcodebuild never refuses an existing bundle path.
RESULT_BUNDLE="${LOG%.log}.xcresult"
# MLX's shaders: without Xcode's Metal Toolchain they cannot compile, so they are left
# out and the app's "Bundle MLX shaders" phase supplies MLX's published metallib instead.
MLX_METAL_SETTINGS=()
while IFS= read -r setting; do [ -n "$setting" ] && MLX_METAL_SETTINGS+=("$setting"); done \
  < <("$(dirname "$0")/mlx-metal-build-settings.sh")
# The test host runs under its own identity, never io.tonebox.baton: with the release identity
# its `.standard` is the owner's real preferences, and the host's own launch rewrote them on
# 2026-10-23 before any test ran. app/project.yml appends this suffix to the Baton target's
# bundle id only; refuse to launch a host at all if that wiring has gone. Limit, accepted for
# now: a plain `xcodebuild test` or an Xcode IDE run sets no suffix and still hosts as
# io.tonebox.baton, so only this script's hosted runs are kept off the owner's preferences.
TEST_HOST_BUNDLE_SUFFIX=".dev.testhost"
TEST_HOST_BUNDLE_ID="io.tonebox.baton$TEST_HOST_BUNDLE_SUFFIX"
if ! grep -qF 'PRODUCT_BUNDLE_IDENTIFIER: io.tonebox.baton$(BATON_TEST_HOST_BUNDLE_SUFFIX)' app/project.yml; then
  red "✗ app/project.yml no longer gives the test host its own bundle id"
  red "  (PRODUCT_BUNDLE_IDENTIFIER: io.tonebox.baton\$(BATON_TEST_HOST_BUNDLE_SUFFIX)). Without it the"
  red "  hosted tests run as io.tonebox.baton and write the owner's real preferences. Not running them."
  exit 1
fi
# A cfprefsd that refuses writes voids every test that saves a setting, and it did, machine-
# wide, for eleven hours from 2026-10-22 19:52 while a gate ran (scripts/prefs-guard.sh).
# Checked before the step so a broken store stops the run before the build, and after it.
PREFS_GUARD_BEGIN="$(scripts/prefs-guard.sh begin)" || exit 1
# The one step that hosts Baton.app, so the one step that holds `mac-app-host`. The
# CLEAN=1 wipe is inside it because this is the step that writes $DERIVED.
mac_step_lock "$@"
if [ -n "${CLEAN:-}" ]; then
  bold "==> Wiping derived data ($DERIVED)"
  rm -rf "$DERIVED"
fi
set +e
xcodebuild test \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED" \
  -resultBundlePath "$RESULT_BUNDLE" \
  ${MLX_METAL_SETTINGS[@]+"${MLX_METAL_SETTINGS[@]}"} \
  "BATON_TEST_HOST_BUNDLE_SUFFIX=$TEST_HOST_BUNDLE_SUFFIX" \
  "$@" >"$LOG" 2>&1
status=$?
set -e
mac_step_unlock
# And confirm the host that ran carried that identity, from the built bundle itself.
HOST_PLIST="$DERIVED/Build/Products/Debug/Baton.app/Contents/Info.plist"
if [ -f "$HOST_PLIST" ]; then
  built_host_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$HOST_PLIST" 2>/dev/null || true)"
  if [ "$built_host_id" != "$TEST_HOST_BUNDLE_ID" ]; then
    red "✗ THE TEST HOST RAN AS '${built_host_id:-unknown}', not $TEST_HOST_BUNDLE_ID"
    red "  Its preferences were the owner's real domain. Full log: $LOG"
    exit 1
  fi
fi
set +e
# shellcheck disable=SC2086  # "<date> <time> <count>", split on purpose
scripts/prefs-guard.sh end $PREFS_GUARD_BEGIN "$LOG"
prefs_guard_status=$?
set -e
if [ "$prefs_guard_status" -eq 1 ]; then
  red "✗ MAC TESTS VOID: preferences were refused during the step (above). Full log: $LOG"
  exit 1
elif [ "$prefs_guard_status" -ne 0 ]; then
  GATE_SKIPS="${GATE_SKIPS:+$GATE_SKIPS,}prefs-guard"
fi

# --- The summary, from the result bundle -----------------------------------
#
# The authority is `xcresulttool get test-results summary`, not the log. CLAUDE.md already
# says to read the bundle rather than the log when checking a run by hand; the gate has no
# business holding itself to a lower standard, and the log has now been wrong in both
# directions. On 2026-08-12 it announced "Executed 777 tests across 4 bundles, with 0
# failures" with an empty "Failing cases:" list for a run the bundle recorded as 1400
# passed / 1 failed / 5 skipped — the conversation eval took the runner down with it, so
# the per-bundle rollup lines the scrape below depends on were simply never printed.
# Anyone reading that log would have concluded the run was healthy and merely truncated.
#
# The bundle also decides the verdict, not just the wording: a run whose bundle records
# failures is a failed run even if xcodebuild exited 0.
bundle_summary=""
bundle_failures=""
bundle_failed_count=""
bundle_total=""
if [ -d "$RESULT_BUNDLE" ]; then
  bundle_json="$(xcrun xcresulttool get test-results summary --path "$RESULT_BUNDLE" --compact 2>/dev/null || true)"
  if [ -n "$bundle_json" ]; then
    bundle_summary="$(printf '%s' "$bundle_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
print("%d tests: %d passed, %d failed, %d skipped (%s)" % (
    d.get("totalTestCount", 0), d.get("passedTests", 0),
    d.get("failedTests", 0), d.get("skippedTests", 0), d.get("result", "?")))
' 2>/dev/null || true)"
    bundle_failed_count="$(printf '%s' "$bundle_json" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("failedTests", 0))
except Exception:
    sys.exit(1)
' 2>/dev/null || true)"
    bundle_total="$(printf '%s' "$bundle_json" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("totalTestCount", 0))
except Exception:
    sys.exit(1)
' 2>/dev/null || true)"
    bundle_failures="$(printf '%s' "$bundle_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
failures = d.get("testFailures") or []
if isinstance(failures, dict):        # the schema types this singular; runs emit a list
    failures = [failures]
for f in failures[:25]:
    text = (f.get("failureText") or "").strip().splitlines()
    print("%s/%s%s" % (f.get("targetName", "?"), f.get("testName", "?"),
                       " — " + text[0] if text else ""))
' 2>/dev/null || true)"
  fi
fi

# Fallback for when the bundle is missing or unreadable (an older xcresulttool, a run
# killed before it was written). Kept because a degraded summary beats none.
#
# The per-bundle summing lives in `xctest_log_counts` above, where the iPhone and gateway
# stages can reach it too — and where a fixture can be planted at it. Its own history is
# recorded there: `tail -2` reported a green 790-test run as "Executed 4 tests" when the
# last suite to print was a small one, and "take the largest count" then dropped two
# hundred tests once the scheme gained the package test bundles.
xctest_counts="$(xctest_log_counts "$LOG")"
xctest_summary=""
if [ -n "$xctest_counts" ]; then
  xctest_summary="$(printf '%s\n' "$xctest_counts" \
    | awk '{ printf "Executed %s tests across %s bundles, with %s failures", $1, $2, $3 }')"
fi
# `|| true` is load-bearing. Under `set -euo pipefail` a grep that matches nothing fails
# the pipeline, and the assignment takes that status — so on a run with no test lines at
# all (a compile error is the common one) the script died right here, exit 1, having
# printed not one word about why. That is worse than a wrong summary: a build failure
# produced no diagnostics whatsoever, and the caller saw a bare nonzero exit.
swift_testing_summary="$(grep -hoE 'Test run with [0-9]+ tests? in [0-9]+ suites? (passed|failed)' "$LOG" | tail -1 || true)"
scraped_summary="$(printf '%s %s' "$xctest_summary" "$swift_testing_summary")"

# A bundle recording zero tests needs saying in words: "0 tests: 0 passed, 0 failed" is
# true and useless, because it reads like an empty suite rather than like a run that never
# happened. There are two ways to get here and they are different news, so `status` — which
# is xcodebuild's own exit code, before any override below — decides which one to say. The
# old text claimed the build "did not get that far" in both cases, which was a guess that
# happened to be right only for the compile failure.
if [ -n "$bundle_summary" ] && [ "${bundle_total:-0}" != "0" ]; then
  summary="$bundle_summary"
elif [ -n "$bundle_summary" ] && [ "$status" -ne 0 ]; then
  # "the build did not get that far" was true and unhelpful: it says where the run
  # stopped, never why. The headline names the cause from the log itself.
  summary="no tests ran — $(diagnose_headline "$LOG")"
elif [ -n "$bundle_summary" ]; then
  summary="no tests ran — the build succeeded and nothing matched"
elif [ "$status" -ne 0 ] && [ -z "${scraped_summary//[[:space:]]/}" ]; then
  # No result bundle AND nothing to scrape — the run died early enough that the old text
  # was a bare " (scraped from the log — no result bundle)", which named neither a count
  # nor a cause.
  summary="no tests ran — $(diagnose_headline "$LOG")"
else
  summary="${scraped_summary} (scraped from the log — no result bundle)"
fi

# A bundle recording failures overrides a zero exit. This is the direction that actually
# ships a broken build: nobody re-reads a log that says everything passed.
if [ "$status" -eq 0 ] && [ -n "$bundle_failed_count" ] && [ "$bundle_failed_count" -gt 0 ]; then
  red "  xcodebuild exited 0 but the result bundle records $bundle_failed_count failure(s) — trusting the bundle"
  status=1
fi

# And a bundle recording *no tests at all* overrides a zero exit too — see
# `empty_run_is_failure`. Kept separate from the failure-count check above because the two
# say different things: that one is "the tests ran and some failed", this one is "the tests
# never ran". `empty_run` is remembered so the diagnosis below does not mistake it for a
# compile failure, which is the other way to reach a bundle with zero tests.
empty_run=""
if [ "$status" -eq 0 ] && [ -n "$bundle_summary" ] && [ "${bundle_total:-0}" = "0" ] && empty_run_is_failure; then
  red "  xcodebuild exited 0 but the result bundle records no tests at all — trusting the bundle"
  empty_run=1
  status=1
fi

# An externally-terminated run is not a test failure, and must not be reported as one.
#
# `RunnerExitDiagnostic` prints this marker when the host process leaves while a test is still
# running, with a backtrace naming the caller. Four times so far it has named a menu-bar click
# or an Apple Event quit — a person closing what looked like a spare copy of Baton. The run then
# failed pointing at whichever test was in flight, which passed in isolation every time, and the
# blame landed on innocent code. The host now hides itself from the Dock and menu bar during a
# run (see `RunnerExitDiagnosticBootstrap`), so this should be rare; when it still happens, say
# what happened rather than naming a test.
if [ "$status" -ne 0 ] && grep -q "BATON-DIAG: the test host is exiting while" "$LOG" 2>/dev/null; then
  red "✗ RUN INTERRUPTED — the test host was terminated from outside while a test was running."
  red "  This is not a test failure and the test named below is not implicated."
  grep -A2 "BATON-DIAG: the test host is exiting while" "$LOG" | sed 's/^/    /' >&2
  red "  Full log: $LOG"
  exit "$status"
fi

if [ "$status" -eq 0 ]; then
  green "✓ TESTS PASSED — ${summary:-see $LOG}"
  # Only when the tree is still the commit the run started on and nothing was edited.
  if [ -n "$GATE_RECEIPT_HEAD" ] && [ "$(git rev-parse HEAD 2>/dev/null)" = "$GATE_RECEIPT_HEAD" ]; then
    scripts/gate-receipt.sh write "$PWD" --clean "$([ -n "${CLEAN:-}" ] && echo 1 || echo 0)" \
      --mac "${summary:-}" --ios "${ios_count:-}" --gateway "${gateway_n:-}" --skips "$GATE_SKIPS" \
      || yellow "  no gate receipt written; releases will run the gate themselves"
  fi
else
  red "✗ TESTS FAILED (exit $status) — ${summary:-see $LOG}"
  if [ -n "$bundle_failures" ]; then
    red "  Failing cases:"
    printf '%s\n' "$bundle_failures" | sed 's/^/    /' >&2
  elif [ -n "$empty_run" ]; then
    # The build succeeded and nothing matched, so there are neither failing cases nor
    # compiler diagnostics to print. This branch must stand *before* the compile-error one
    # below: both are "the bundle holds zero tests", and printing an empty "Compile errors:"
    # for a build that compiled fine is the same species of misleading output as the green
    # tick this whole change is about.
    red "  Nothing ran, so nothing was proved. The build succeeded — this is a filter that"
    red "  matched no tests, or a scheme with no test targets."
    if [ "$#" -gt 0 ]; then
      red "  Arguments forwarded to xcodebuild: $*"
    else
      red "  No extra arguments were passed, so check the scheme's test targets."
    fi
    red "  ALLOW_NO_TESTS=1 to accept an empty run."
  else
    # Two ways to get here and one right answer for both. Either the bundle holds zero
    # tests (the build stopped before them) or there is no bundle at all (it stopped
    # earlier still) — and in both cases the useful output is whatever the build system
    # said, which is what `diagnose_build_failure` reads.
    #
    # These were two arms with two hard-coded headers: "Compile errors:" and "Failing
    # cases:". Each named a cause by position in an if-chain rather than by evidence, so
    # a codesign failure printed "Compile errors:" above nothing at all. The
    # routine classifies from the log and refuses to print a header it cannot fill.
    diagnose_build_failure "$LOG"
  fi
  # --- Keep the evidence -----------------------------------------------------
  #
  # `$LOG` and `$RESULT_BUNDLE` live in `$TMPDIR`, which macOS reaps by age. That is not a
  # theoretical loss: when the test runner died mid-suite on 2026-08-12 both were already
  # gone by the time anyone looked, and what one surviving log would have answered instead
  # cost four repro attempts, a diagnostic harness, and a day. A failing run is exactly when
  # the evidence has to outlive the temp directory.
  #
  # Failures only, on purpose: a green run's log is noise, and copying every result bundle
  # would quietly put gigabytes somewhere nobody empties.
  # BATON_GATE_FAILURE_LOG_ROOT lets a sandboxed lane keep its failure logs inside its own
  # writable tree; the default is unchanged. The logs go
  # in a gate-failures directory of their own below it, and the pruning below only ever
  # removes dated entries there, so pointing it at a directory that holds anything else
  # cannot delete that.
  if [ -n "${BATON_GATE_FAILURE_LOG_ROOT:-}" ]; then
    failure_root="$BATON_GATE_FAILURE_LOG_ROOT/gate-failures"
  else
    failure_root="$HOME/Library/Logs/Baton/gate-failures"
  fi
  keep_dir="$failure_root/$(date +%Y-%m-%d_%H-%M-%S)"
  if mkdir -p "$keep_dir" 2>/dev/null; then
    cp "$LOG" "$keep_dir/xcodebuild.log" 2>/dev/null || true
    [ -d "$RESULT_BUNDLE" ] && cp -R "$RESULT_BUNDLE" "$keep_dir/results.xcresult" 2>/dev/null || true
    # Bounded, so this can never become the thing that fills the disk. Ten is enough to
    # cover a bad afternoon and small enough to stay ignorable.
    ls -dt "$failure_root"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]-[0-9][0-9]-[0-9][0-9] 2>/dev/null | tail -n +11 | while read -r old; do
      rm -rf "$old"
    done
    red "  Kept: $keep_dir"
    red "  (the copies below are in \$TMPDIR and will be reaped — read the kept ones)"
  fi
  red "  Full log: $LOG"
  red "  Result bundle: $RESULT_BUNDLE"
fi
exit "$status"
