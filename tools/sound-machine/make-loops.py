#!/usr/bin/env python3
"""Turn licensed source recordings into Baton Sound Machine loops, and check the loops.

    make-loops.py make  [--sources FILE] [--out DIR] [--only SOUND ...]
    make-loops.py check [--dir DIR] [--licenses FILE]

`make` reads a list of loops (default SoundMachineAssets/sources.json) and, for each, cuts the
segment from its source (or joins several segments of it with short crossfades, to step round a
noise in the take), bakes an equal-power crossfade into the join so the file plays back
to back without a click or a gap, resamples to 48 kHz stereo, optionally brings slow swells
down ("swell_db") and limits its transients ("peak_to_loudness_db"), brings it to -23 LUFS integrated with one fixed gain, and
encodes it (AAC 256 kbps in .m4a by default, or ALAC). It writes SoundMachineAssets/<sound>.m4a
(or .caf) and then checks what it wrote.

`check` verifies every loop in the folder: 48 kHz, two channels, an allowed codec, 3 to 5
minutes, integrated loudness within 1 LU of -23, named for a known sound, listed in
LICENSES.md, and a seamless wrap (the last sample flows into the first no more sharply than
the body of the file moves from sample to sample, and no quiet gap sits at the join). It
prints one line per failure and exits 1 if there is any. With no folder it says it skipped.

Contract: specs/sound-machine.md, "Making a loop". Python standard library only; ffmpeg and
ffprobe come from PATH. Tests: tools/sound-machine/test-make-loops.sh.
"""

import argparse
import array
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from math import gcd
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ASSETS = REPO / "SoundMachineAssets"

# The recorded sounds the app reads: SoundMachineSound.recordable in
# BatonPlaybackKit/SoundMachine.swift, kept equal to it. A loop stands in for a generated sound
# (fan, rain and the rest) or is the only source of a recording-only one (thunder, forest,
# airplane and the rest). The engine loads <sound>.m4a, else <sound>.caf. scripts/publish-repo.sh
# refuses these names in the public mirror, so a new one goes in its list too.
SOUNDS = ("fan", "dryer", "rain", "tent", "thunder", "ocean", "lake", "cave", "underwater", "stream", "waterfall",
          "shower", "fireplace", "forest", "frogs", "crickets", "summernight", "wind", "snowstorm", "chimes", "clock",
          "purr", "train", "intercity", "airplane")

TARGET_LUFS = -23.0
LOUDNESS_TOLERANCE_LU = 1.0
OUTPUT_RATE = 48000
MIN_SECONDS, MAX_SECONDS = 180.0, 300.0
AAC_BITRATE = "256k"
AAC_MIN_BITRATE = 224000      # ffmpeg's aac is average-bitrate: 256k lands near 240k on quiet input
DEFAULT_CROSSFADE = 3.0
# A loop may be several stretches of one take joined end to end ("segments"), each pair joined
# by an equal-power crossfade of this length, so a bang or a car between them is left out. The
# stretches should sound alike (the same fan speed, the same rain); the join has no other test.
DEFAULT_JOIN_CROSSFADE = 1.5
MAX_TRIM_DB = 1.0             # a per-loop trim by ear must still land inside the loudness check
PEAK_CEILING_DB = -1.0
# Optional per-loop transient limiting. At -23 LUFS the -1 dBFS ceiling leaves 22 dB between a
# loop's loudness and its sample peak; crackle, close raindrops and grit on a wind take run 25
# to 50 dB. A loop that sets "peak_to_loudness_db" has its peaks held to that many dB over its
# integrated loudness by a lookahead limiter (1 ms lookahead, 30 ms release), applied around
# the loop's own ends so the limiter is in the same state on both sides of the seam.
MIN_PLR_DB, MAX_PLR_DB = 12.0, 22.0
LIMITER_ATTACK_MS, LIMITER_RELEASE_MS = 1, 30
# Optional slow compression of swells ("swell_db"): a thunder roll or a gust that rises 15 to 25
# dB over the bed for several seconds wakes a sleeper. The bed is the median one-second RMS of
# the loop (in a storm the rolls set the integrated loudness, so that is no yardstick for the
# rain under them). Above "swell_db" dB over the bed a 4:1 RMS compressor (200 ms attack, 1.5 s
# release, 6 dB knee) brings a swell down. ffmpeg's RMS detector reads steady noise 1 to 4 dB
# over its true RMS (fast attack, averaged channels), so the knee starts a little lower than
# nominal, and a swell lands about a dB under the setting (thunder: 15 for swell_db 14). The
# floor of 8 keeps the knee clear of an ordinary bed. It runs around the loop's own ends, like
# the limiter.
MIN_SWELL_DB, MAX_SWELL_DB = 8.0, 20.0
SWELL_RATIO, SWELL_ATTACK_MS, SWELL_RELEASE_MS, SWELL_KNEE_DB = 4, 200, 1500, 6
LOOP_EXTENSIONS = (".m4a", ".caf")
SOURCE_EXTENSIONS = (".wav", ".aif", ".aiff", ".flac", ".mp3", ".w64", ".bwf")

# Encoder priming. AAC starts every stream with priming samples and pads the last packet,
# which would put a short gap at the seam on every pass. The fix is metadata the player
# honours: the MP4 edit list (or iTunSMPB) records the priming and the remainder, CoreAudio
# turns it into the packet table, and AVAudioFile then reads exactly the loop's frames.
# Measured on this Mac (ffmpeg 9.0.1, macOS 26, afinfo and afconvert):
#   ffmpeg's own `aac` encoder: 480000 valid frames + 1024 priming + 256 remainder, and
#     CoreAudio decodes exactly 480000 frames. Gapless.
#   ffmpeg's `aac_at` (AudioToolbox through ffmpeg): 480256 valid frames + 2112 priming, so
#     CoreAudio plays 256 frames of padding as audio. Not gapless; never used here.
# So `make` encodes with `aac`, and `check` proves it per file on macOS: the frame count
# CoreAudio reports (afinfo) and decodes (afconvert) must equal ffmpeg's, priming must be
# recorded, and the seam test runs on CoreAudio's own decode, the samples the app will play.
# ALAC has no priming and stays the fallback the spec allows if a seam is still heard.
AAC_ENCODER = "aac"


class Refusal(Exception):
    pass


# --- tools -------------------------------------------------------------------------------

def tool(name):
    return shutil.which(name)


def run(cmd, capture=True):
    proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=capture, text=True)
    if proc.returncode != 0:
        tail = (proc.stderr or "").strip().splitlines()[-3:]
        raise Refusal(f"{Path(cmd[0]).name} failed: {' / '.join(tail) or 'exit ' + str(proc.returncode)}")
    return proc


def ffmpeg(*args, loglevel="error"):
    return run(["ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-loglevel", loglevel, "-y", *args])


def probe(path):
    out = run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
               "stream=codec_name,sample_rate,channels,bit_rate,bits_per_raw_sample,"
               "bits_per_sample,sample_fmt,duration_ts,duration:format=duration,bit_rate",
               "-of", "json", str(path)]).stdout
    data = json.loads(out)
    if not data.get("streams"):
        raise Refusal("no audio stream")
    stream = data["streams"][0]
    fmt = data.get("format", {})
    return {
        "codec": stream.get("codec_name"),
        "rate": int(stream.get("sample_rate") or 0),
        "channels": int(stream.get("channels") or 0),
        "bit_rate": int(stream.get("bit_rate") or fmt.get("bit_rate") or 0),
        "bits": int(stream.get("bits_per_raw_sample") or stream.get("bits_per_sample") or 0),
        "duration": float(stream.get("duration") or fmt.get("duration") or 0),
    }


def loudness(path, decoded_raw=None):
    """Integrated loudness (LUFS) and sample peak (dBFS) by ffmpeg's EBU R128 scanner. With
    decoded_raw, the same decode also writes float samples there, so a check decodes once."""
    args = ["-i", str(path), "-af", "ebur128=framelog=quiet:peak=sample"]
    args += ["-f", "f32le", str(decoded_raw)] if decoded_raw else ["-f", "null", "-"]
    err = ffmpeg(*args, loglevel="info").stderr
    summary = err[err.rfind("Summary:"):] if "Summary:" in err else err
    i = re.search(r"I:\s+(-?[\d.]+|-inf)\s+LUFS", summary)
    p = re.search(r"Peak:\s+(-?[\d.]+|-inf)\s+dBFS", summary)
    if not i:
        raise Refusal("no loudness reading from ffmpeg")
    lufs = float(i.group(1)) if i.group(1) != "-inf" else -math.inf
    peak = float(p.group(1)) if p and p.group(1) != "-inf" else -math.inf
    return lufs, peak


# --- reading decoded samples ---------------------------------------------------------------

class Samples:
    """Interleaved float32 frames in a file, read by slice so a 5-minute loop never sits in
    memory whole."""

    def __init__(self, path, channels, offset=0, frames=None):
        self.path, self.channels, self.offset = path, channels, offset
        size = os.path.getsize(path) - offset
        self.frames = frames if frames is not None else size // (4 * channels)

    def read(self, start, count):
        a = array.array("f")
        with open(self.path, "rb") as f:
            f.seek(self.offset + start * 4 * self.channels)
            a.frombytes(f.read(count * 4 * self.channels))
        if sys.byteorder != "little":
            a.byteswap()
        return a


def wav_float(path):
    """The data chunk of a 32-bit float WAV, as afconvert writes it (with FLLR padding)."""
    with open(path, "rb") as f:
        head = f.read(12)
        if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
            raise Refusal("afconvert did not write a WAV")
        channels = None
        while True:
            hdr = f.read(8)
            if len(hdr) < 8:
                raise Refusal("no data chunk in afconvert's WAV")
            cid, size = hdr[:4], struct.unpack("<I", hdr[4:])[0]
            if cid == b"fmt ":
                fmt = f.read(size)
                tag, channels = struct.unpack("<HH", fmt[:4])
                bits = struct.unpack("<H", fmt[14:16])[0]
                if tag == 0xFFFE and size >= 26:
                    tag = struct.unpack("<H", fmt[24:26])[0]
                if tag != 3 or bits != 32:
                    raise Refusal("afconvert's WAV is not 32-bit float")
                if size % 2:
                    f.read(1)
            elif cid == b"data":
                return Samples(path, channels, f.tell(), size // (4 * channels))
            else:
                f.seek(size + (size % 2), 1)


def coreaudio_frames(path):
    """CoreAudio's packet table for the file: (valid, priming, remainder), or None."""
    out = run(["afinfo", str(path)]).stdout
    m = re.search(r"(\d+) valid frames \+ (\d+) priming \+ (\d+) remainder", out)
    return tuple(int(x) for x in m.groups()) if m else None


def percentile(sorted_values, q):
    return sorted_values[min(len(sorted_values) - 1, int(q * len(sorted_values)))]


def seam(samples):
    """Compare the wrap (last frame into first) with the body of the file. Returns
    (jump, body_p999, wrap_min_rms, body_p01_rms)."""
    ch, n = samples.channels, samples.frames
    w, sub = 512, 64
    if n < 8 * 4096:
        raise Refusal("too short to measure the seam")
    tail, head = samples.read(n - w, w), samples.read(0, w)
    jump = max(abs(head[c] - tail[(w - 1) * ch + c]) for c in range(ch))

    def rms_blocks(buf, frames):
        out = []
        for b in range(0, frames - sub + 1, sub):
            seg = buf[b * ch:(b + sub) * ch]
            out.append(math.sqrt(sum(v * v for v in seg) / len(seg)))
        return out

    wrap = tail + head
    wrap_rms = min(rms_blocks(wrap, 2 * w))
    # The body is sampled well away from both ends, so padding or silence at the ends cannot
    # lower the yardstick the ends are measured against.
    diffs, body_rms = [], []
    windows, length, margin = 64, 2048, n // 20
    for k in range(windows):
        start = margin + (n - 2 * margin - length) * k // (windows - 1)
        buf = samples.read(start, length)
        for c in range(ch):
            prev = buf[c]
            for i in range(1, length):
                v = buf[i * ch + c]
                diffs.append(abs(v - prev))
                prev = v
        body_rms.extend(rms_blocks(buf, length))
    diffs.sort()
    body_rms.sort()
    return jump, percentile(diffs, 0.999), wrap_rms, percentile(body_rms, 0.01)


# --- check ---------------------------------------------------------------------------------

def check_file(path, licenses_text, tmp):
    """Problems with one loop (a list of strings) and a short description of it."""
    problems = []
    stem, ext = path.stem, path.suffix.lower()
    if stem not in SOUNDS:
        problems.append(f"not named for a known sound ({', '.join(SOUNDS)})")
    elif licenses_text is None:
        problems.append("not listed in LICENSES.md (there is no LICENSES.md)")
    elif not re.search(rf"(?<![\w.-]){re.escape(path.name)}(?![\w-]|\.\w)", licenses_text):
        problems.append(f"not listed in LICENSES.md (no entry names {path.name})")
    try:
        info = probe(path)
    except Refusal as e:
        return problems + [f"unreadable: {e}"], "", 0
    codec = info["codec"]
    allowed = {".m4a": ("aac", "alac"), ".caf": ("alac",)}[ext]
    if codec not in allowed:
        problems.append(f"codec {codec}, expected {' or '.join(allowed)} in {ext}")
    if codec == "aac" and info["bit_rate"] and info["bit_rate"] < AAC_MIN_BITRATE:
        problems.append(f"AAC at {info['bit_rate'] // 1000} kbps, expected 256 kbps")
    if info["rate"] != OUTPUT_RATE:
        problems.append(f"{info['rate']} Hz, expected {OUTPUT_RATE} Hz")
    if info["channels"] != 2:
        problems.append(f"{info['channels']} channel(s), expected 2 (stereo)")

    raw = tmp / f"{stem}{ext}.f32"
    try:
        lufs, peak = loudness(path, raw)
    except Refusal as e:
        return problems + [f"could not be decoded: {e}"], "", 0
    channels = max(1, info["channels"])
    decoded = Samples(raw, channels)
    if abs(lufs - TARGET_LUFS) > LOUDNESS_TOLERANCE_LU:
        problems.append(f"{lufs:.1f} LUFS integrated, expected {TARGET_LUFS:.0f} within {LOUDNESS_TOLERANCE_LU:.0f} LU")
    if peak > -0.1:
        problems.append(f"sample peak {peak:.1f} dBFS: clipped")

    # The seam is judged on what the app will play. On macOS that is CoreAudio's decode, which
    # applies the gapless trim (see AAC_ENCODER above); elsewhere ffmpeg's, which applies the
    # same edit list.
    judged = decoded
    ca = None
    if tool("afinfo") and tool("afconvert"):
        try:
            table = coreaudio_frames(path)
            wav = tmp / f"{stem}{ext}.coreaudio.wav"
            run(["afconvert", "-f", "WAVE", "-d", "LEF32", str(path), str(wav)])
            ca = wav_float(wav)
        except Refusal as e:
            problems.append(f"CoreAudio cannot read it, so the app cannot play it: {e}")
    if ca is not None:
        if codec == "aac" and (table is None or table[1] == 0):
            problems.append("AAC without recorded priming: AVAudioFile would play the encoder delay as a gap")
        if table and table[0] != ca.frames:
            problems.append(f"CoreAudio's packet table says {table[0]} frames but it decodes {ca.frames}")
        # Both read an MP4's edit list, so they must agree on an .m4a. ffmpeg's CAF reader
        # comes up to one packet short of CoreAudio on ALAC, so a .caf is judged by CoreAudio.
        if ext == ".m4a" and ca.frames != decoded.frames:
            problems.append(f"CoreAudio decodes {ca.frames} frames, ffmpeg {decoded.frames}: the gapless trim is not what the player will see")
        judged = ca
    seconds = judged.frames / info["rate"] if info["rate"] else 0
    if not MIN_SECONDS <= seconds <= MAX_SECONDS:
        problems.append(f"{seconds:.1f} s long, expected 3 to 5 minutes")
    try:
        jump, body, wrap_rms, body_rms = seam(judged)
        ratio = jump / body if body > 0 else (0.0 if jump == 0 else math.inf)
        if ratio > 1.0:
            problems.append(f"seam click: the wrap jumps {jump:.4f}, {ratio:.1f} times the body's 99.9th percentile step ({body:.4f})")
        if body_rms > 0 and wrap_rms < 0.25 * body_rms:
            problems.append(f"seam gap: a near-silent stretch at the wrap (RMS {wrap_rms:.5f} against the body's quietest {body_rms:.5f})")
        seam_note = f"seam {ratio:.2f}x body step"
    except Refusal as e:
        seam_note = f"seam not measured ({e})"
    for f in tmp.glob(f"{stem}{ext}.*"):
        f.unlink()
    rate = f"{codec} {info['bit_rate'] // 1000} kbps" if codec == "aac" else codec
    return problems, f"{rate}, {info['rate']} Hz, {info['channels']} ch, {seconds:.1f} s, {lufs:.1f} LUFS, {seam_note}", judged.frames


def cmd_check(args):
    folder = Path(args.dir)
    if not folder.is_dir():
        print(f"sound machine loops: skipped, no {folder}")
        return 0
    if not (tool("ffmpeg") and tool("ffprobe")):
        print("sound machine loops: skipped, ffmpeg or ffprobe not on PATH, nothing was checked")
        return 0
    licenses = Path(args.licenses) if args.licenses else folder / "LICENSES.md"
    licenses_text = licenses.read_text(encoding="utf-8") if licenses.is_file() else None
    entries = sorted(p for p in folder.iterdir() if p.is_file() and not p.name.startswith("."))
    loops = [p for p in entries if p.suffix.lower() in LOOP_EXTENSIONS]
    failures = []
    for p in entries:
        if p.suffix.lower() in SOURCE_EXTENSIONS:
            failures.append(f"{p.name}: source audio does not belong here; only finished .m4a or .caf loops ship")
    stems = {}
    for p in loops:
        stems.setdefault(p.stem, []).append(p.name)
    for stem, names in stems.items():
        if len(names) > 1:
            failures.append(f"{' and '.join(names)}: two loops for {stem}; the engine plays only the .m4a")
    with tempfile.TemporaryDirectory(prefix="baton-loops-") as tmp:
        for p in loops:
            problems, desc, _ = check_file(p, licenses_text, Path(tmp))
            failures += [f"{p.name}: {x}" for x in problems]
            if not problems:
                print(f"ok    {p.name}: {desc}")
    for line in failures:
        print(f"FAIL  {line}")
    print(f"sound machine loops: {len(loops)} checked, {len(failures)} problem(s)")
    return 1 if failures else 0


# --- make ----------------------------------------------------------------------------------

def load_sources(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise Refusal(f"no sources list at {path}")
    except json.JSONDecodeError as e:
        raise Refusal(f"{path} is not valid JSON: {e}")
    if not isinstance(data, dict) or not isinstance(data.get("loops"), list):
        raise Refusal(f"{path} must be an object with a \"loops\" list")
    root = data.get("source_root")
    root = Path(os.path.expanduser(root)) if root else Path(path).resolve().parent
    if not root.is_absolute():
        root = Path(path).resolve().parent / root
    loops = []
    for n, raw in enumerate(data["loops"], 1):
        where = f"loop {n}"
        if not isinstance(raw, dict):
            raise Refusal(f"{where} is not an object")
        unknown = set(raw) - {"sound", "source", "in", "out", "segments", "join_crossfade", "gain_db",
                              "crossfade", "codec", "container", "peak_to_loudness_db", "swell_db", "note"}
        if unknown:
            raise Refusal(f"{where}: unknown field(s) {', '.join(sorted(unknown))}")
        sound = raw.get("sound")
        if sound not in SOUNDS:
            raise Refusal(f"{where}: sound {sound!r} is not one of {', '.join(SOUNDS)}")
        where = f"{sound}"
        try:
            gain = float(raw.get("gain_db", 0.0))
            fade = float(raw.get("crossfade", DEFAULT_CROSSFADE))
        except (TypeError, ValueError):
            raise Refusal(f"{where}: gain_db and crossfade must be numbers")
        segments, join = load_segments(raw, where)
        codec = raw.get("codec", "aac")
        container = raw.get("container", "m4a")
        if codec not in ("aac", "alac"):
            raise Refusal(f"{where}: codec must be aac or alac")
        if container not in ("m4a", "caf") or (codec == "aac" and container == "caf"):
            raise Refusal(f"{where}: container must be m4a, or caf for alac")
        if abs(gain) > MAX_TRIM_DB:
            raise Refusal(f"{where}: gain_db {gain} is outside the +/-{MAX_TRIM_DB:.0f} dB the loudness check allows")
        plr = raw.get("peak_to_loudness_db")
        if plr is not None:
            try:
                plr = float(plr)
            except (TypeError, ValueError):
                raise Refusal(f"{where}: peak_to_loudness_db must be a number")
            if not MIN_PLR_DB <= plr <= MAX_PLR_DB:
                raise Refusal(f"{where}: peak_to_loudness_db must be {MIN_PLR_DB:.0f} to {MAX_PLR_DB:.0f} dB")
        span = sum(b - a for a, b in segments) - join * (len(segments) - 1)
        swell = raw.get("swell_db")
        if swell is not None:
            try:
                swell = float(swell)
            except (TypeError, ValueError):
                raise Refusal(f"{where}: swell_db must be a number")
            if not MIN_SWELL_DB <= swell <= MAX_SWELL_DB:
                raise Refusal(f"{where}: swell_db must be {MIN_SWELL_DB:.0f} to {MAX_SWELL_DB:.0f} dB")
        if fade < 0 or fade * 2 > span:
            raise Refusal(f"{where}: crossfade must be at least 0 and under half the segment")
        length = span - fade
        if not MIN_SECONDS <= length <= MAX_SECONDS:
            what = "out minus in" if len(segments) == 1 else "the joined segments"
            raise Refusal(f"{where}: {what} minus crossfade is {length:.1f} s; a loop is 3 to 5 minutes")
        source = Path(os.path.expanduser(str(raw.get("source", ""))))
        if not raw.get("source"):
            raise Refusal(f"{where}: source is required")
        if not source.is_absolute():
            source = root / source
        loops.append({"sound": sound, "source": source, "segments": segments, "join": join, "gain": gain,
                      "fade": fade, "codec": codec, "container": container, "plr": plr, "swell": swell})
    sounds = [l["sound"] for l in loops]
    for s in set(sounds):
        if sounds.count(s) > 1:
            raise Refusal(f"{s} is listed twice")
    return loops


def load_segments(raw, where):
    """The stretches of the source a loop is made of, as [(in, out), ...], and the join
    crossfade: "in" and "out" for one stretch, or "segments" for two or more in playing order."""
    if "segments" not in raw:
        if "join_crossfade" in raw:
            raise Refusal(f"{where}: join_crossfade needs segments")
        try:
            t_in, t_out = float(raw["in"]), float(raw["out"])
        except (KeyError, TypeError, ValueError):
            raise Refusal(f"{where}: in and out (seconds) are required and must be numbers")
        if not 0 <= t_in < t_out:
            raise Refusal(f"{where}: in must be before out")
        return [(t_in, t_out)], 0.0
    if "in" in raw or "out" in raw:
        raise Refusal(f"{where}: give in and out, or segments, not both")
    raw_segments = raw["segments"]
    if not isinstance(raw_segments, list) or len(raw_segments) < 2:
        raise Refusal(f"{where}: segments must list at least two [in, out] pairs (one stretch is in and out)")
    try:
        join = float(raw.get("join_crossfade", DEFAULT_JOIN_CROSSFADE))
        segments = [(float(a), float(b)) for a, b in raw_segments]
    except (TypeError, ValueError):
        raise Refusal(f"{where}: each segment is an [in, out] pair of seconds, and join_crossfade a number")
    if not 0 < join <= 5:
        raise Refusal(f"{where}: join_crossfade must be over 0 and at most 5 seconds")
    for n, (a, b) in enumerate(segments, 1):
        if not 0 <= a < b:
            raise Refusal(f"{where}: segment {n}: in must be before out")
        if b - a < 2 * join:
            raise Refusal(f"{where}: segment {n} is {b - a:g} s, shorter than its two joins ({2 * join:g} s)")
    # Stretches may play in any order, but never share audio: a repeat inside the loop would
    # get round the 3-minute minimum that keeps the listener from hearing it come round.
    ordered = sorted(segments)
    for (a1, b1), (a2, b2) in zip(ordered, ordered[1:]):
        if a2 < b1:
            raise Refusal(f"{where}: segments {a1:g}-{b1:g} and {a2:g}-{b2:g} overlap; each stretch must be its own audio")
    return segments, join


def join_segments(src, segments, join, rate, tmp):
    """Write the segments of `src` end to end, each pair joined by an equal-power crossfade of
    `join` seconds, as float WAV at the source rate. Returns the file and its frame count."""
    bounds = [(round(a * rate), round(b * rate)) for a, b in segments]
    ns = round(join * rate)
    n = len(bounds)
    parts = [f"[0:a]aformat=sample_fmts=flt:channel_layouts=stereo,asplit={n}" + "".join(f"[r{i}]" for i in range(n))]
    parts += [f"[r{i}]atrim=start_sample={a}:end_sample={b},asetpts=N/SR/TB[s{i}]" for i, (a, b) in enumerate(bounds)]
    prev = "s0"
    for i in range(1, n):
        parts.append(f"[{prev}][s{i}]acrossfade=ns={ns}:c1=qsin:c2=qsin:o=1[j{i}]")
        prev = f"j{i}"
    joined = tmp / "joined.wav"
    ffmpeg("-i", str(src), "-filter_complex", ";".join(parts), "-map", f"[{prev}]", "-c:a", "pcm_f32le", str(joined))
    frames = sum(b - a for a, b in bounds) - ns * (n - 1)
    got = probe(joined)["duration"] * rate
    if abs(got - frames) > 1:
        raise Refusal(f"joining the segments made {got:.0f} frames, expected {frames}")
    return joined, frames


def compress_swells(loop48, frames, swell_db, tmp):
    """Bring slow swells over `swell_db` dB above the loop's bed (its median one-second RMS)
    down 4:1 (see MIN_SWELL_DB above). Like the limiter, it runs over the loop extended circularly, here by 5 s
    each side so the release sees the same audio across the seam, at the target loudness, and the
    gain is taken off again."""
    raw = tmp / "bed.f32"
    lufs, _ = loudness(loop48, raw)
    if lufs == -math.inf:
        raise Refusal("the segment is silent")
    samples = Samples(raw, 2)
    seconds = []
    for start in range(0, samples.frames - OUTPUT_RATE + 1, OUTPUT_RATE):
        buf = samples.read(start, OUTPUT_RATE)
        seconds.append(sum(v * v for v in buf) / len(buf))
    raw.unlink()
    seconds.sort()
    bed = 10 * math.log10(seconds[len(seconds) // 2] or 1e-12)
    pad = min(5 * OUTPUT_RATE, frames // 4)
    pre = TARGET_LUFS - lufs
    threshold = bed + pre + swell_db
    if threshold > -0.5:
        raise Refusal(f"swell_db {swell_db:g} puts the compressor's threshold at {threshold:.1f} dBFS, over full "
                      f"scale: the bed is {bed + pre:.1f} dBFS at {TARGET_LUFS:.0f} LUFS; use a lower swell_db")
    out = tmp / "compressed.wav"
    graph = (f"[0:a]atrim=start_sample={frames - pad},asetpts=N/SR/TB[pre];"
             f"[2:a]atrim=end_sample={pad},asetpts=N/SR/TB[post];"
             f"[pre][1:a][post]concat=n=3:v=0:a=1,volume={pre:.4f}dB,"
             f"acompressor=threshold={10 ** (threshold / 20):.6f}:ratio={SWELL_RATIO}:"
             f"attack={SWELL_ATTACK_MS}:release={SWELL_RELEASE_MS}:knee={10 ** (SWELL_KNEE_DB / 20):.4f}:"
             f"detection=rms:makeup=1,volume={-pre:.4f}dB,"
             f"atrim=start_sample={pad}:end_sample={pad + frames},asetpts=N/SR/TB[out]")
    ffmpeg("-i", str(loop48), "-i", str(loop48), "-i", str(loop48), "-filter_complex", graph,
           "-map", "[out]", "-c:a", "pcm_f32le", str(out))
    new_lufs, _ = loudness(out)
    print(f"      compressed swells over {swell_db:g} dB above the bed 4:1, which moved the loudness {new_lufs - lufs:+.2f} dB")
    return out


def limit_peaks(loop48, frames, plr, tmp):
    """Hold the loop's sample peaks to `plr` dB over its integrated loudness. The limiter runs
    over the loop extended circularly by a second each side and is trimmed back, so the
    lookahead and release see the same audio across the seam as anywhere else. The work is
    done at the target loudness (the limiter's threshold has a floor of -24 dBFS) and the gain
    is taken off again, so step 3 still makes the one gain that matters."""
    lufs, peak = loudness(loop48)
    if lufs == -math.inf:
        raise Refusal("the segment is silent")
    if peak - lufs <= plr:
        print(f"      peaks already {peak - lufs:.1f} dB over the loudness; nothing limited")
        return loop48
    pad = min(OUTPUT_RATE, frames // 4)
    pre = TARGET_LUFS - lufs
    ceiling = TARGET_LUFS + plr
    out = tmp / "limited.wav"
    for _ in range(4):
        graph = (f"[0:a]atrim=start_sample={frames - pad},asetpts=N/SR/TB[pre];"
                 f"[2:a]atrim=end_sample={pad},asetpts=N/SR/TB[post];"
                 f"[pre][1:a][post]concat=n=3:v=0:a=1,volume={pre:.4f}dB,"
                 f"alimiter=limit={10 ** (ceiling / 20):.6f}:attack={LIMITER_ATTACK_MS}:"
                 f"release={LIMITER_RELEASE_MS}:level=0:latency=1,volume={-pre:.4f}dB,"
                 f"atrim=start_sample={pad}:end_sample={pad + frames},asetpts=N/SR/TB[out]")
        ffmpeg("-i", str(loop48), "-i", str(loop48), "-i", str(loop48), "-filter_complex", graph,
               "-map", "[out]", "-c:a", "pcm_f32le", str(out))
        new_lufs, new_peak = loudness(out)
        # Limiting lowers the loudness a little, so the peaks stand a little taller against it;
        # lower the threshold by the difference and go again.
        over = (new_peak - new_lufs) - plr
        if over <= 0.2:
            break
        ceiling -= over + 0.1
    else:
        raise Refusal(f"the limiter could not bring the peaks to {plr:g} dB over the loudness")
    print(f"      limited: peaks {peak - lufs:.1f} -> {new_peak - new_lufs:.1f} dB over the loudness, "
          f"which moved {new_lufs - lufs:+.2f} dB")
    return out


def make_loop(loop, out_dir, tmp):
    src = loop["source"]
    if not src.is_file():
        raise Refusal(f"source not found: {src.name}")
    info = probe(src)
    rate = info["rate"]
    if rate < 44100:
        raise Refusal(f"source is {rate} Hz; use a 96 kHz (at least 44.1 kHz) recording")
    if rate < 96000 or (info["bits"] and info["bits"] < 24):
        print(f"      note: source is {rate} Hz / {info['bits'] or '?'}-bit; the spec chooses 24-bit/96 kHz")
    last_out = max(b for _, b in loop["segments"])
    if last_out > info["duration"] + 0.01:
        raise Refusal(f"out ({last_out} s) is past the end of the source ({info['duration']:.1f} s)")
    # Work in source samples so the cut and the join are exact, and pick a loop length that
    # resamples to a whole number of 48 kHz frames.
    if len(loop["segments"]) > 1:
        # 0. Several stretches: join them first, and make the loop from the whole of the result.
        src, total = join_segments(src, loop["segments"], loop["join"], rate, tmp)
        start = 0
    else:
        t_in, t_out = loop["segments"][0]
        start = round(t_in * rate)
        total = round((t_out - t_in) * rate)
    step = rate // gcd(rate, OUTPUT_RATE)
    length = total - round(loop["fade"] * rate)
    length -= length % step
    fade = total - length
    out_frames = length * OUTPUT_RATE // rate

    # 1. Cut, and bake the join. The loop is the segment's first `length` samples, with its
    # opening `fade` samples crossfaded (equal power, quarter-sine both ways) against the
    # `fade` samples that follow `length`. So the loop's last sample is followed, in the
    # source, by the first sample of what it fades into, and its own first sample is
    # (almost entirely) that sample: played back to back, the end runs straight into the start.
    cut = tmp / "cut.wav"
    pre = f"[0:a]aformat=sample_fmts=flt:channel_layouts=stereo,atrim=start_sample={start}:end_sample={start + total},asetpts=N/SR/TB"
    if fade > 0:
        graph = (f"{pre},asplit=2[a][b];[a]atrim=start_sample={length},asetpts=N/SR/TB[tail];"
                 f"[b]atrim=end_sample={length},asetpts=N/SR/TB[body];"
                 f"[tail][body]acrossfade=ns={fade}:c1=qsin:c2=qsin:o=1[out]")
    else:
        print("      note: no crossfade; this join is a hard cut and will likely fail the seam check")
        graph = f"{pre},atrim=end_sample={length}[out]"
    ffmpeg("-i", str(src), "-filter_complex", graph, "-map", "[out]", "-c:a", "pcm_f32le", str(cut))

    # 2. Resample to 48 kHz. A resampling filter rings at the ends of a finite signal, which
    # would undo the seam, so the loop is extended circularly by 0.1 s each side (exact, since
    # the loop is periodic), resampled, and trimmed back.
    loop48 = cut
    if rate != OUTPUT_RATE:
        pad, pad48 = rate // 10, OUTPUT_RATE // 10
        loop48 = tmp / "loop48.wav"
        graph = (f"[0:a]atrim=start_sample={length - pad},asetpts=N/SR/TB[pre];"
                 f"[2:a]atrim=end_sample={pad},asetpts=N/SR/TB[post];"
                 f"[pre][1:a][post]concat=n=3:v=0:a=1,"
                 f"aresample={OUTPUT_RATE}:filter_size=64:cutoff=0.97,"
                 f"atrim=start_sample={pad48}:end_sample={pad48 + out_frames},asetpts=N/SR/TB[out]")
        ffmpeg("-i", str(cut), "-i", str(cut), "-i", str(cut), "-filter_complex", graph,
               "-map", "[out]", "-c:a", "pcm_f32le", str(loop48))

    # 2a. Optional: bring slow swells down (see MIN_SWELL_DB above).
    if loop.get("swell") is not None:
        loop48 = compress_swells(loop48, out_frames, loop["swell"], tmp)

    # 2b. Optional: hold transients to a set height over the loudness (see MIN_PLR_DB above).
    if loop.get("plr") is not None:
        loop48 = limit_peaks(loop48, out_frames, loop["plr"], tmp)

    # 3. Loudness: measure, then one fixed gain. A loudness normaliser that rides the gain
    # would put a level step at the seam; a constant gain cannot.
    lufs, peak = loudness(loop48)
    if lufs == -math.inf:
        raise Refusal("the segment is silent")
    gain = TARGET_LUFS - lufs + loop["gain"]
    if peak + gain > PEAK_CEILING_DB:
        raise Refusal(f"at {TARGET_LUFS:.0f} LUFS the peak would be {peak + gain:.1f} dBFS (ceiling {PEAK_CEILING_DB:.0f}); choose a stretch without that transient")

    # 4. Encode, to a hidden name first so a failed run leaves the old loop in place.
    ext = "." + loop["container"]
    final = out_dir / f"{loop['sound']}{ext}"
    staged = out_dir / f".{loop['sound']}.making{ext}"
    codec = (["-c:a", AAC_ENCODER, "-b:a", AAC_BITRATE] if loop["codec"] == "aac"
             else ["-c:a", "alac", "-sample_fmt", "s32p"])
    ffmpeg("-i", str(loop48), "-af", f"volume={gain:.4f}dB", "-ar", str(OUTPUT_RATE), "-ac", "2",
           *codec, "-map_metadata", "-1", str(staged))
    os.replace(staged, final)
    other = final.with_suffix(".caf" if ext == ".m4a" else ".m4a")
    if other.exists():
        print(f"      note: {other.name} is also here; the engine plays the .m4a, so remove the one you do not want")
    return final, out_frames


def cmd_make(args):
    if not (tool("ffmpeg") and tool("ffprobe")):
        print("make-loops: ffmpeg and ffprobe are needed (brew install ffmpeg)", file=sys.stderr)
        return 2
    try:
        loops = load_sources(args.sources)
    except Refusal as e:
        print(f"make-loops: {e}", file=sys.stderr)
        return 2
    if args.only:
        loops = [l for l in loops if l["sound"] in args.only]
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    licenses = Path(args.licenses) if args.licenses else out_dir / "LICENSES.md"
    licenses_text = licenses.read_text(encoding="utf-8") if licenses.is_file() else None
    failed = 0
    with tempfile.TemporaryDirectory(prefix="baton-make-loops-") as tmp:
        tmp = Path(tmp)
        for loop in loops:
            began = time.monotonic()
            stretches = ", ".join(f"{a:g}-{b:g}" for a, b in loop["segments"])
            print(f"==> {loop['sound']}: {loop['source'].name} {stretches} s, {loop['codec']}")
            try:
                final, frames = make_loop(loop, out_dir, tmp)
            except Refusal as e:
                print(f"FAIL  {loop['sound']}: {e}")
                failed += 1
                continue
            finally:
                for f in tmp.iterdir():
                    f.unlink()
            problems, desc, got = check_file(final, licenses_text, tmp)
            if got and got != frames:
                problems.append(f"the file plays {got} frames, the loop is {frames}: the encode added or lost samples at the seam")
            took = time.monotonic() - began
            if problems:
                failed += 1
                for p in problems:
                    print(f"FAIL  {final.name}: {p}")
            else:
                print(f"ok    {final.name}: {desc} ({frames} frames, {took:.1f} s to make)")
    print(f"make-loops: {len(loops) - failed} made, {failed} failed")
    return 1 if failed else 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    m = sub.add_parser("make", help="cut, join, normalise and encode the loops in a sources list")
    m.add_argument("--sources", default=str(ASSETS / "sources.json"))
    m.add_argument("--out", default=str(ASSETS))
    m.add_argument("--licenses", help="LICENSES.md to check against (default: OUT/LICENSES.md)")
    m.add_argument("--only", nargs="+", metavar="SOUND", help="make just these sounds")
    c = sub.add_parser("check", help="verify the loops in a folder")
    c.add_argument("--dir", default=str(ASSETS))
    c.add_argument("--licenses", help="default: DIR/LICENSES.md")
    args = parser.parse_args(argv)
    return cmd_make(args) if args.command == "make" else cmd_check(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
