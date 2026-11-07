# Sound Machine loops

The Sound Machine's recorded sounds (fan, rain, ocean, stream, thunder, waterfall, crickets and
the rest named under "The sources list") are loops cut from licensed field recordings.
`make-loops.py` turns a recording into a loop the app can play back
to back for hours without a click or a gap, and checks the loops before they ship. The
contract is the "Making a loop" section of `specs/sound-machine.md`.

The finished loops, the list of sources and the licence record live in `SoundMachineAssets/`
at the repo root, in the private repository only. The public mirror excludes that folder and
refuses any loop it finds elsewhere, because the licence allows the sounds inside the app and
not as loose files. This tool is public; nothing in it names a licensed file. A build without
the folder still works: the recorded tiles are hidden and the generated noises play.

## What `make` does to each loop

1. Cuts the segment between the in and out points, at the source's own sample rate. A loop
   that lists `segments` instead is several stretches of the take joined in that order, each
   join an equal-power crossfade of `join_crossfade` seconds, so a bang or a car between them
   is left out; the joined stretches are then the segment. The stretches should sound alike
   (the same fan speed, the same rain): nothing tests the joins beyond the loop's own check.
2. Bakes the join. The loop's opening seconds are an equal-power crossfade with the seconds
   that follow its end in the recording, so the last sample leads straight into the first.
3. Resamples to 48 kHz stereo. The loop is extended around its own ends first, so the
   resampling filter does not smear the seam.
4. Optional, before the limiter: brings slow swells down. A thunder roll or a gust can stand
   15 to 25 dB over the bed for several seconds, which wakes a sleeper. With `swell_db` set,
   a 4:1 RMS compressor (ffmpeg `acompressor`, 200 ms attack, 1.5 s release, 6 dB knee) acts
   on whatever rises more than that many dB over the bed, the median one-second RMS of the
   loop. ffmpeg's detector reads steady noise 1 to 4 dB high, so a swell lands about a dB under
   the setting; the floor of 8 keeps the knee clear of the bed. The bed is the yardstick because in a storm the rolls
   set the integrated loudness. It runs around the loop's own ends, like the limiter. Off by
   default.
5. Measures integrated loudness and applies one fixed gain to reach -23 LUFS (plus the
   optional trim). A riding normaliser would put a level step at the seam; a constant gain
   cannot.
   At -23 LUFS the -1 dBFS peak ceiling leaves 22 dB between loudness and sample peak. Crackle,
   raindrops close to the mic and grit on a wind take run 25 to 50 dB, and `make` refuses them,
   unless the loop sets `peak_to_loudness_db`. Then, before this step, a lookahead limiter
   (ffmpeg `alimiter`, 1 ms lookahead, 30 ms release) holds the peaks to that many dB over the
   loudness. It runs over the loop extended around its own ends and is trimmed back, like the
   resampler, so it treats the seam like any other moment. Transients get softer; the bed
   between them is left alone. Off by default.
6. Encodes AAC 256 kbps in `.m4a`, or ALAC in `.m4a` or `.caf`, and checks the result.

AAC adds priming at the start of a stream and padding at the end. ffmpeg's own `aac` encoder
records both in the file's edit list, and CoreAudio (and so `AVAudioFile`) honours it: the
file plays exactly the loop's frames. `check` proves that per file on macOS with `afinfo` and
`afconvert`. ffmpeg's `aac_at` encoder does not get this right and is never used. If a seam is
still heard on headphones, set `"codec": "alac"` for that loop; ALAC has no priming.

A loop that fails its check is still written, so it can be heard; git has the previous one.

## The sources list

`SoundMachineAssets/sources.json`, private because it names the licensed files. Relative
`source` paths resolve against `source_root`, which defaults to the list's own folder. Source
recordings stay outside the repo.

```json
{
  "source_root": "~/Audio/field-recordings",
  "loops": [
    {
      "sound": "rain",
      "source": "Example Pack/EXAMPLE_Rain_Roof_Light_Take3.wav",
      "in": 12.5,
      "out": 210.0,
      "gain_db": 0,
      "crossfade": 3,
      "codec": "aac",
      "note": "skips the car at 214 s"
    }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `sound` | one of `fan`, `dryer`, `rain`, `tent`, `thunder`, `ocean`, `lake`, `cave`, `underwater`, `stream`, `waterfall`, `shower`, `fireplace`, `forest`, `frogs`, `crickets`, `summernight`, `wind`, `snowstorm`, `chimes`, `clock`, `purr`, `train`, `intercity`, `airplane` (the app's `SoundMachineSound.recordable`, which reads no other name); names the output file |
| `source` | the recording, ideally 24-bit 96 kHz |
| `in`, `out` | the segment, in seconds; `out - in - crossfade` must be 3 to 5 minutes |
| `segments` | instead of `in` and `out`: two or more `[in, out]` pairs, joined in that order; their lengths less the joins less `crossfade` must be 3 to 5 minutes |
| `join_crossfade` | optional with `segments`, seconds over 0 and at most 5, default 1.5; each stretch must be at least two joins long |
| `gain_db` | optional trim after normalising, at most 1 dB either way, set by ear in a mix |
| `crossfade` | optional, seconds, default 3; 0 makes a hard cut that the check will refuse |
| `codec` | optional, `aac` (default) or `alac` |
| `peak_to_loudness_db` | optional, 12 to 22: limit transients to this many dB over the loudness (see step 5); off when absent |
| `swell_db` | optional, 8 to 20: bring slow swells over this many dB above the bed down 4:1 (see step 4); off when absent |
| `container` | optional, `m4a` (default) or `caf` (ALAC only) |
| `note` | optional, free text |

## Running it

```sh
python3 tools/sound-machine/make-loops.py make                 # every loop in the list
python3 tools/sound-machine/make-loops.py make --only rain wind
python3 tools/sound-machine/make-loops.py check                # what scripts/test.sh runs
tools/sound-machine/test-make-loops.sh                         # self-test on synthetic audio
```

`make` takes `--sources FILE` and `--out DIR`; `check` takes `--dir DIR`; both take
`--licenses FILE`. ffmpeg and ffprobe come from PATH (`brew install ffmpeg`).

`check` looks at every `.m4a` and `.caf` in the folder and refuses, one line per problem: a
rate other than 48 kHz, anything but two channels, a codec other than AAC or ALAC, a length
outside 3 to 5 minutes, integrated loudness more than 1 LU from -23, a name that is not a
known sound, a loop `LICENSES.md` does not name, two loops for one sound, a source recording
left in the folder, and a bad seam. The seam test decodes the file the way the app will
(CoreAudio on macOS), then compares the step from the last sample to the first with the
99.9th percentile of the sample to sample steps in the body, and looks for a near-silent
stretch at the wrap. With no `SoundMachineAssets/` folder, or no ffmpeg, it says it skipped.

## The licence record

`SoundMachineAssets/LICENSES.md` records, for every loop, where it came from and what the
licence allows; `LICENSES.template.md` here describes what each entry holds. `check` requires
each shipped file name (for example `rain.m4a`) to appear in it.
