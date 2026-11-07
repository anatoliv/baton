#!/usr/bin/env python3
"""Makes "Grandma's Clock.m4a", the file SoundMachineUITests and scripts/probe-sound-machine.sh
add as a sound of your own. Synthesised here, a tick and a tock every half second, so the
public tree carries no recording of anyone's: 26.5 s, mono, 44.1 kHz, AAC.

    python3 tools/sound-machine/make-test-clock.py
"""
import math
import os
import struct
import subprocess
import tempfile
import wave

RATE = 44100
SECONDS = 26.5
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "ios", "Tests", "BatonMobileUITests", "Fixtures", "Grandma's Clock.m4a")


def samples():
    total = int(RATE * SECONDS)
    beat = RATE // 2
    for n in range(total):
        since = n % beat
        pitch = 1800.0 if (n // beat) % 2 == 0 else 1400.0  # tick, then tock
        envelope = math.exp(-since / (RATE * 0.012))
        yield 0.5 * envelope * math.sin(2 * math.pi * pitch * since / RATE)


def main():
    with tempfile.TemporaryDirectory() as work:
        raw = os.path.join(work, "clock.wav")
        with wave.open(raw, "wb") as out:
            out.setnchannels(1)
            out.setsampwidth(2)
            out.setframerate(RATE)
            out.writeframes(b"".join(struct.pack("<h", int(s * 32767)) for s in samples()))
        subprocess.run(["/usr/bin/afconvert", "-f", "m4af", "-d", "aac@44100", "-b", "32000", raw, OUT], check=True)
    print(OUT)


if __name__ == "__main__":
    main()
