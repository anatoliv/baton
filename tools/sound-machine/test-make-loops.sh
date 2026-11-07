#!/bin/bash
#
# The Sound Machine's loop tool makes loops that pass its own check, and the check refuses what
# must not ship. Synthetic 96 kHz 24-bit sources made with ffmpeg, about three
# minutes each, in a temporary folder; make writes to a temporary folder too, never to the
# repo's SoundMachineAssets/. About 45 seconds on an idle Mac. Skips with a message when ffmpeg is missing.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit
ROOT="$PWD"
TOOL=(python3 "$ROOT/tools/sound-machine/make-loops.py")

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '\033[32mok    %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '\033[31mFAIL  %s\033[0m\n' "$1"; }

if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
  printf 'skipped: ffmpeg and ffprobe are not on PATH, so no loop can be made or checked\n'
  printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ff() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
assets_before="$([ -e "$ROOT/SoundMachineAssets" ] && find "$ROOT/SoundMachineAssets" -type f -exec ls -lT {} + | sort)"

# Two sources: brown noise under a low hum, where a hard cut at the join is a loud click, and
# independent pink noise in each channel. 188 seconds, so a cut from 2 to 188 with a 3 second
# crossfade is a 183 second loop.
SRC="$WORK/sources"
mkdir -p "$SRC"
ff -filter_complex "anoisesrc=r=96000:color=brown:amplitude=0.5:seed=7:d=188[n];sine=f=97:r=96000:d=188,volume=0.3[s];[n][s]amix=inputs=2:normalize=0,aformat=channel_layouts=stereo" \
   -c:a pcm_s24le "$SRC/fake-hum-take-01.wav"
ff -filter_complex "anoisesrc=r=96000:color=pink:amplitude=0.4:seed=1:d=188[l];anoisesrc=r=96000:color=pink:amplitude=0.4:seed=2:d=188[r];[l][r]join=inputs=2:channel_layout=stereo" \
   -c:a pcm_s24le "$SRC/fake-wash-take-02.wav"

OUT="$WORK/out"
mkdir -p "$OUT"
printf '# Licences\n\n## rain\n\nShipped as rain.m4a.\n\n## ocean\n\nShipped as ocean.caf.\n' >"$OUT/LICENSES.md"
cat >"$WORK/sources.json" <<EOF
{
  "source_root": "$SRC",
  "loops": [
    {"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "gain_db": 0, "crossfade": 3},
    {"sound": "ocean", "source": "fake-wash-take-02.wav", "in": 2, "out": 188, "crossfade": 3, "codec": "alac", "container": "caf"}
  ]
}
EOF

out="$("${TOOL[@]}" make --sources "$WORK/sources.json" --out "$OUT" 2>&1)"; rc=$?
if [ "$rc" = 0 ] && [ -f "$OUT/rain.m4a" ] && [ -f "$OUT/ocean.caf" ] && grep -q "2 made, 0 failed" <<<"$out"; then
  ok "make cuts, joins, normalises and encodes both loops (AAC .m4a and ALAC .caf) and they pass its check"
else
  bad "make did not produce two good loops (rc $rc): $out"
fi
info="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,sample_rate,channels -of csv=p=0 "$OUT/rain.m4a" 2>&1)"
if [ "$info" = "aac,48000,2" ]; then ok "rain.m4a is AAC, 48 kHz, stereo"; else bad "rain.m4a is $info"; fi

if command -v afinfo >/dev/null 2>&1; then
  # The loop is 183 s at 48 kHz. CoreAudio's packet table must say exactly that, with the
  # encoder's priming recorded, or AVAudioFile plays the priming as a gap on every pass.
  table="$(afinfo "$OUT/rain.m4a" | grep -oE '[0-9]+ valid frames \+ [0-9]+ priming')"
  if [[ "$table" =~ ^8784000\ valid\ frames\ \+\ ([1-9][0-9]*)\ priming$ ]]; then
    ok "AAC gapless: CoreAudio reads 8784000 frames, exactly the loop, with ${BASH_REMATCH[1]} priming frames recorded"
  else
    bad "AAC gapless: CoreAudio's packet table is '$table', expected 8784000 valid frames with priming"
  fi
else
  ok "AAC gapless table not read (no afinfo here); make's own frame count check still ran"
fi

out="$("${TOOL[@]}" check --dir "$OUT" 2>&1)"; rc=$?
if [ "$rc" = 0 ] && grep -q "2 checked, 0 problem(s)" <<<"$out" && ! grep -q FAIL <<<"$out"; then
  ok "check passes the good loops: $(grep -oE 'rain.m4a: .*' <<<"$out")"
else
  bad "check refused the good loops (rc $rc): $out"
fi

# Each bad loop gets its own folder, listed in its own LICENSES.md unless the case is the
# listing, so the refusal it must produce is the one under test. The folders are built one by
# one and then checked side by side, since each check is a decode of its own.
NAMES=(); WANTS=(); DIRS=()
bad_case() {   # name, expected text, file name, make-the-file command...
  local name="$1" want="$2" file="$3"; shift 3
  local dir="$WORK/case-${#DIRS[@]}"
  mkdir -p "$dir"
  printf 'Shipped as %s.\n' "$file" >"$dir/LICENSES.md"
  [ "$#" -gt 0 ] && "$@" "$dir/$file"
  NAMES+=("$name"); WANTS+=("$want"); DIRS+=("$dir")
}
alac() { ff -i "$OUT/rain.m4a" "$@" -c:a alac -sample_fmt s32p; }
bad_case "a 44.1 kHz file" "rain.m4a: 44100 Hz, expected 48000 Hz" rain.m4a alac -ar 44100
bad_case "a mono file" "rain.m4a: 1 channel(s), expected 2" rain.m4a alac -ac 1
bad_case "a 1-minute file" "rain.m4a: 60.0 s long, expected 3 to 5 minutes" rain.m4a alac -t 60
bad_case "a too-loud file" "LUFS integrated, expected -23 within 1 LU" rain.m4a alac -af volume=6dB
bad_case "a file named for no known sound" "harp.m4a: not named for a known sound" harp.m4a alac
bad_case "silence at the join" "rain.m4a: seam gap" rain.m4a alac -af apad=pad_len=4800
bad_case "a sound that LICENSES.md does not list (a longer name that contains it does not count)" \
  "wind.m4a: not listed in LICENSES.md" wind.m4a cp "$OUT/rain.m4a"
printf 'Shipped as rain.m4a and wind.m4a.bak.\n' >"${DIRS[${#DIRS[@]}-1]}/LICENSES.md"
bad_case "a source WAV left in the folder" "take-01.wav: source audio does not belong here" rain.m4a cp "$OUT/rain.m4a"
ff -f lavfi -i "sine=d=1" "${DIRS[${#DIRS[@]}-1]}/take-01.wav"
bad_case "two loops for one sound" "rain.caf and rain.m4a: two loops for rain" rain.m4a cp "$OUT/rain.m4a"
cp "$OUT/ocean.caf" "${DIRS[${#DIRS[@]}-1]}/rain.caf"
# A hard cut, made by make itself with no crossfade: the hum makes it a click the seam test
# must hear.
bad_case "a loop with no crossfade (a hard cut)" "rain.m4a: seam click" rain.m4a
printf '{"source_root": "%s", "loops": [{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 185, "crossfade": 0}]}\n' "$SRC" >"$WORK/hardcut.json"
"${TOOL[@]}" make --sources "$WORK/hardcut.json" --out "${DIRS[${#DIRS[@]}-1]}" >/dev/null 2>&1

for dir in "${DIRS[@]}"; do
  ( "${TOOL[@]}" check --dir "$dir" >"$WORK/$(basename "$dir").out" 2>&1; echo $? >"$WORK/$(basename "$dir").rc" ) &
done
wait
i=0
while [ "$i" -lt "${#DIRS[@]}" ]; do
  base="$WORK/$(basename "${DIRS[$i]}")"
  got="$(cat "$base.out")"; rc="$(cat "$base.rc")"
  if [ "$rc" = 1 ] && grep -qF -- "${WANTS[$i]}" <<<"$got"; then
    ok "check refuses ${NAMES[$i]}: $(grep -F -- "${WANTS[$i]}" <<<"$got" | head -1 | sed 's/^FAIL  //')"
  else
    bad "check did not refuse ${NAMES[$i]} with '${WANTS[$i]}' (rc $rc): $got"
  fi
  i=$((i+1))
done

got="$("${TOOL[@]}" check --dir "$WORK/no-such-folder" 2>&1)"; rc=$?
if [ "$rc" = 0 ] && grep -q "skipped" <<<"$got"; then ok "check with no folder says it skipped and exits 0"
else bad "check without a folder did not skip (rc $rc): $got"; fi

# make refuses a bad list before it touches any audio.
make_refuses() {   # what, expected text, loop JSON
  printf '{"source_root": "%s", "loops": [%s]}\n' "$SRC" "$3" >"$WORK/bad.json"
  local got rc
  got="$("${TOOL[@]}" make --sources "$WORK/bad.json" --out "$WORK/refused" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && grep -qF -- "$2" <<<"$got" && [ ! -e "$WORK/refused" ]; then
    ok "make refuses $1"
  else
    bad "make did not refuse $1 (rc $rc): $got"
  fi
}
make_refuses "a loop shorter than 3 minutes" "a loop is 3 to 5 minutes" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 0, "out": 70}'
make_refuses "an unknown sound" "is not one of" '{"sound": "harp", "source": "fake-hum-take-01.wav", "in": 2, "out": 188}'
make_refuses "a trim past what the loudness check allows" "gain_db 3.0 is outside" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "gain_db": 3}'
make_refuses "AAC in a .caf" "container must be m4a, or caf for alac" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "container": "caf"}'
make_refuses "a peak-to-loudness setting the ceiling cannot hold" "peak_to_loudness_db must be 12 to 22 dB" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "peak_to_loudness_db": 30}'

make_refuses "both in and out and segments" "give in and out, or segments, not both" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "segments": [[2, 90], [92, 188]]}'
make_refuses "segments with only one stretch" "segments must list at least two" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 188]]}'
make_refuses "a stretch shorter than its two joins" "segment 2 is 2 s, shorter than its two joins (3 s)" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 90], [92, 94], [95, 188]]}'
make_refuses "overlapping stretches (the same audio twice)" "overlap; each stretch must be its own audio" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 100], [90, 188]]}'
make_refuses "join_crossfade without segments" "join_crossfade needs segments" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "join_crossfade": 1}'
make_refuses "a join_crossfade of 0" "join_crossfade must be over 0 and at most 5 seconds" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 90], [92, 188]], "join_crossfade": 0}'
make_refuses "a segment that is not an [in, out] pair" "each segment is an [in, out] pair" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 90], [92]]}'
make_refuses "a swell_db outside 8 to 20" "swell_db must be 8 to 20 dB" '{"sound": "rain", "source": "fake-hum-take-01.wav", "in": 2, "out": 188, "swell_db": 30}'
make_refuses "joined segments shorter than 3 minutes" "the joined segments minus crossfade is" '{"sound": "rain", "source": "fake-hum-take-01.wav", "segments": [[2, 90], [92, 180]]}'

# Sparse loud clicks over a steady bed, like crackle or close raindrops: peaks about 30 dB over
# the loudness. Without a limit, -23 LUFS would put them over the -1 dBFS ceiling, so make
# refuses; with "peak_to_loudness_db" the limiter holds them, and the loop still passes its
# check, seam included (a click sits in the crossfade, 0.3 s before the end of the cut). The
# two makes run side by side.
ff -filter_complex "anoisesrc=r=48000:color=pink:amplitude=0.1:seed=5:d=186,aformat=channel_layouts=stereo[n];aevalsrc=exprs='0.9*sin(2*PI*2500*t)*lt(mod(t+3.5,3.7),0.001)':s=48000:d=186,aformat=channel_layouts=stereo[c];[n][c]amix=inputs=2:normalize=0" \
   -c:a pcm_s24le "$SRC/fake-crackle-take-03.wav"
CRACKLE='"sound": "fireplace", "source": "fake-crackle-take-03.wav", "in": 1, "out": 185.5, "crossfade": 1.5'
printf 'Shipped as fireplace.m4a.\n' >"$WORK/LICENSES-crackle.md"
printf '{"source_root": "%s", "loops": [{%s}]}\n' "$SRC" "$CRACKLE" >"$WORK/crackle-plain.json"
printf '{"source_root": "%s", "loops": [{%s, "peak_to_loudness_db": 20}]}\n' "$SRC" "$CRACKLE" >"$WORK/crackle.json"
for c in crackle-plain crackle; do
  ( "${TOOL[@]}" make --sources "$WORK/$c.json" --out "$WORK/$c" --licenses "$WORK/LICENSES-crackle.md" >"$WORK/$c.out" 2>&1; echo $? >"$WORK/$c.rc" ) &
done
wait
got="$(cat "$WORK/crackle-plain.out")"; rc="$(cat "$WORK/crackle-plain.rc")"
if [ "$rc" = 1 ] && grep -q "the peak would be" <<<"$got" && [ ! -e "$WORK/crackle-plain/fireplace.m4a" ]; then
  ok "make refuses sparse loud clicks that -23 LUFS would push over the ceiling"
else
  bad "make did not refuse the clicks (rc $rc): $got"
fi
got="$(cat "$WORK/crackle.out")"; rc="$(cat "$WORK/crackle.rc")"
peak="$(ffmpeg -nostdin -hide_banner -i "$WORK/crackle/fireplace.m4a" -af ebur128=peak=sample -f null - 2>&1 | sed -n '/Summary:/,$p' | grep -oE 'Peak: +-?[0-9.]+' | grep -oE -- '-?[0-9.]+$')"
if [ "$rc" = 0 ] && grep -q "1 made, 0 failed" <<<"$got" && grep -q "limited: peaks" <<<"$got" \
   && awk -v p="$peak" 'BEGIN { exit !(p != "" && p <= -1.0) }'; then
  ok "with peak_to_loudness_db the clicks are limited, the loop passes its check and peaks at $peak dBFS: $(grep -o 'limited: .*' <<<"$got")"
else
  bad "the limited clicks did not make a good loop (rc $rc, peak '$peak'): $got"
fi

# A loop of several stretches of one take, joined so a bang between them is left out. The take
# is quiet pink noise with a 0.2 s tone burst 26 dB over it at 95 s and another at 150 s. One
# stretch from 1 to 199 holds both bangs, and -23 LUFS would push them over the ceiling, so make
# refuses it; three stretches round them make a loop of exactly 1 to 94, 96 to 149 and 151 to
# 199 joined with 1.5 s crossfades less the 3 s loop crossfade (188 s, 9024000 frames at 48 kHz)
# that peaks well under where a bang would sit. The two makes run side by side.
ff -filter_complex "anoisesrc=r=96000:color=pink:amplitude=0.05:seed=9:d=200,aformat=channel_layouts=stereo[n];aevalsrc=exprs='0.9*sin(2*PI*700*t)*(between(t,95,95.2)+between(t,150,150.2))':s=96000:d=200,aformat=channel_layouts=stereo[b];[n][b]amix=inputs=2:normalize=0" \
   -c:a pcm_s24le "$SRC/fake-bangs-take-04.wav"
printf 'Shipped as fan.m4a.\n' >"$WORK/LICENSES-bangs.md"
printf '{"source_root": "%s", "loops": [{"sound": "fan", "source": "fake-bangs-take-04.wav", "in": 1, "out": 199}]}\n' "$SRC" >"$WORK/bangs-whole.json"
printf '{"source_root": "%s", "loops": [{"sound": "fan", "source": "fake-bangs-take-04.wav", "segments": [[1, 94], [96, 149], [151, 199]], "join_crossfade": 1.5}]}\n' "$SRC" >"$WORK/bangs-joined.json"
for c in bangs-whole bangs-joined; do
  ( "${TOOL[@]}" make --sources "$WORK/$c.json" --out "$WORK/$c" --licenses "$WORK/LICENSES-bangs.md" >"$WORK/$c.out" 2>&1; echo $? >"$WORK/$c.rc" ) &
done
wait
got="$(cat "$WORK/bangs-whole.out")"; rc="$(cat "$WORK/bangs-whole.rc")"
if [ "$rc" = 1 ] && grep -q "the peak would be" <<<"$got"; then
  ok "make refuses one stretch that holds the bangs"
else
  bad "make did not refuse the stretch with the bangs (rc $rc): $got"
fi
got="$(cat "$WORK/bangs-joined.out")"; rc="$(cat "$WORK/bangs-joined.rc")"
peak="$(ffmpeg -nostdin -hide_banner -i "$WORK/bangs-joined/fan.m4a" -af ebur128=peak=sample -f null - 2>&1 | sed -n '/Summary:/,$p' | grep -oE 'Peak: +-?[0-9.]+' | grep -oE -- '-?[0-9.]+$')"
if [ "$rc" = 0 ] && grep -q "1 made, 0 failed" <<<"$got" && grep -q "(9024000 frames" <<<"$got" \
   && awk -v p="$peak" 'BEGIN { exit !(p != "" && p <= -6.0) }'; then
  ok "three stretches joined round the bangs make a 9024000-frame loop that passes its check and peaks at $peak dBFS"
else
  bad "the joined stretches did not make the expected loop (rc $rc, peak '$peak'): $got"
fi
# Equal-power joins keep the level of uncorrelated noise steady: the half second at the middle
# of each join (92.25 s and 143.75 s in the loop) sits within 1.5 dB of the body. A linear
# crossfade would dip about 3 dB there.
rms_at() { ffmpeg -nostdin -hide_banner -ss "$2" -t "$3" -i "$1" -af astats=measure_overall=RMS_level:measure_perchannel=none -f null - 2>&1 | grep -oE 'RMS level dB: -?[0-9.]+' | grep -oE -- '-?[0-9.]+$'; }
body="$(rms_at "$WORK/bangs-joined/fan.m4a" 20 60)"
joins=""
for mid in 92.25 143.75; do joins="$joins $(rms_at "$WORK/bangs-joined/fan.m4a" "$(awk -v m="$mid" 'BEGIN { print m - 0.25 }')" 0.5)"; done
if awk -v b="$body" -v j="$joins" 'BEGIN { n = split(j, a, " "); if (b == "" || n != 2) exit 1; for (i = 1; i <= n; i++) if (a[i] - b > 1.5 || b - a[i] > 1.5) exit 1 }'; then
  ok "the joins hold the level: body $body dB, mid-join$joins dB"
else
  bad "a join changes the level: body '$body' dB, mid-join '$joins' dB"
fi

# A slow swell, like a thunder roll: steady pink noise that rises smoothly to 20 dB over itself
# around 95 s and falls back over a few seconds. Made plain, the two seconds at its top stand
# about 20 dB over the bed; with swell_db 8 the 4:1 compressor above 8 dB over the bed brings
# them to about 8 (ffmpeg's detector reads noise a little high), and the loop still passes its check. Both limit peaks at 20 dB, since the
# plain swell's peaks would pass the ceiling. The two makes run side by side.
ff -filter_complex "anoisesrc=r=48000:color=pink:amplitude=0.05:seed=11:d=190,aformat=channel_layouts=stereo,volume='1+9*exp(-pow((t-95)/2.5\\,2))':eval=frame" \
   -c:a pcm_s24le "$SRC/fake-swell-take-05.wav"
printf 'Shipped as thunder.m4a.\n' >"$WORK/LICENSES-swell.md"
SWELL='"sound": "thunder", "source": "fake-swell-take-05.wav", "in": 2, "out": 188, "crossfade": 3, "peak_to_loudness_db": 20'
printf '{"source_root": "%s", "loops": [{%s}]}\n' "$SRC" "$SWELL" >"$WORK/swell-plain.json"
printf '{"source_root": "%s", "loops": [{%s, "swell_db": 8}]}\n' "$SRC" "$SWELL" >"$WORK/swell-held.json"
for c in swell-plain swell-held; do
  ( "${TOOL[@]}" make --sources "$WORK/$c.json" --out "$WORK/$c" --licenses "$WORK/LICENSES-swell.md" >"$WORK/$c.out" 2>&1; echo $? >"$WORK/$c.rc" ) &
done
wait
# The swell's top sits at 93 s of the loop (95 s in the take, less the 2 s cut).
rise() { awk -v t="$(rms_at "$1" 92 2)" -v b="$(rms_at "$1" 20 50)" 'BEGIN { if (t == "" || b == "") print "none"; else printf "%.1f", t - b }'; }
plain="$(rise "$WORK/swell-plain/thunder.m4a")"; held="$(rise "$WORK/swell-held/thunder.m4a")"
if [ "$(cat "$WORK/swell-plain.rc")" = 0 ] && [ "$(cat "$WORK/swell-held.rc")" = 0 ] && grep -q "compressed swells over 8 dB above the bed" "$WORK/swell-held.out" \
   && awk -v p="$plain" -v h="$held" 'BEGIN { exit !(p >= 15 && h <= 13 && h >= 5) }'; then
  ok "swell_db 8 holds a 20 dB swell to $held dB over the bed (made plain it stands $plain), and the loop passes its check"
else
  bad "swell_db did not hold the swell (plain '$plain', held '$held'): $(cat "$WORK/swell-plain.out" "$WORK/swell-held.out")"
fi

assets_after="$([ -e "$ROOT/SoundMachineAssets" ] && find "$ROOT/SoundMachineAssets" -type f -exec ls -lT {} + | sort)"
if [ "$assets_before" = "$assets_after" ]; then ok "the repo's SoundMachineAssets/ was not touched"
else bad "the self-test changed the repo's SoundMachineAssets/"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
