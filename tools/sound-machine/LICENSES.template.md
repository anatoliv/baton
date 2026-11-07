# Sound Machine loop licences (template)

Copy this to `SoundMachineAssets/LICENSES.md` (private repository only) and fill in one entry
per shipped loop. Read the current licence of each bundle before any of its files is used,
and record what it says here, in your own words, with the version and the date you read it.
`tools/sound-machine/make-loops.py check` refuses a loop whose shipped file name does not
appear in this file.

## Bundles

One section per source bundle, written once and referred to by its loops.

### Example Field Recordings Bundle 2031

- **Where it came from:** the publisher's page for the bundle, and the date it was downloaded.
- **Licence:** its name and version, the date it was read, and where a copy is kept.
- **What it allows:** use inside a commercial or free app; whether modifying, cutting and
  looping are allowed; whether the sounds may be shipped inside the app bundle.
- **What it forbids:** for example redistributing the sounds as files on their own, in a
  sound library, or in the public source mirror.
- **Attribution:** whether credit is required, and if so the exact wording and where it is
  shown in the app.
- **Approval:** the owner's yes for the download, with file names and sizes, and the date.

## Loops

One section per file in `SoundMachineAssets/`.

### rain.m4a

- **Sound:** rain
- **Shipped file:** `rain.m4a`
- **Bundle:** Example Field Recordings Bundle 2031 (see above)
- **Source files:** the bundle's own file names for every recording used in this loop.
- **Cut:** in and out points and crossfade, as in `sources.json`, and the date it was made.
- **Changes made:** cut, crossfaded, resampled to 48 kHz, normalised to -23 LUFS, encoded
  as AAC 256 kbps (or ALAC).
- **Checked by ear:** the date the seam was heard on headphones, and on which device.
