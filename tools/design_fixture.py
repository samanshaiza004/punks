#!/usr/bin/env python3
"""Writes the sample library that design captures run against.

Standard library only. The same code writes the same bytes on every run.

    python tools/design_fixture.py FOLDER
"""
import array
import math
import os
import random
import struct
import sys
import zlib

RATE = 22_050
TAU = 2 * math.pi


def wav(path, channels, rate=RATE, peak=0.8):
    """Writes 16-bit PCM from float channels, scaled so the loudest sample is `peak`."""
    top = max((abs(v) for c in channels for v in c), default=0) or 1
    gain = peak * 32767 / top
    data = array.array("h", bytes(2 * len(channels) * len(channels[0])))
    for i, channel in enumerate(channels):
        data[i::len(channels)] = array.array("h", [int(v * gain) for v in channel])
    if sys.byteorder == "big":
        data.byteswap()
    body = data.tobytes()
    head = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(body), b"WAVE", b"fmt ", 16, 1,
                       len(channels), rate, rate * 2 * len(channels), 2 * len(channels), 16,
                       b"data", len(body))
    with open(path, "wb") as f:
        f.write(head + body)


# Each voice takes a random generator, a length in seconds and a variant number,
# and returns one channel. The variant moves pitch and decay far enough apart
# that waveforms and similarity results differ.

def kick(r, seconds, v):
    f1, drop, decay = 42 + 6 * (v % 5), 90 + 25 * (v % 4), 3.2 / seconds + v % 3
    phase, out = 0.0, []
    for i in range(int(seconds * RATE)):
        t = i / RATE
        phase += TAU * (f1 + drop * math.exp(-t * 35)) / RATE
        out.append(math.sin(phase) * math.exp(-t * decay) + (r.random() - .5) * math.exp(-t * 300))
    return out


def snare(r, seconds, v):
    f, mix, decay = 170 + 22 * (v % 5), .45 + .12 * (v % 4), 4 / seconds
    return [(1 - mix) * math.sin(TAU * f * i / RATE) * math.exp(-i / RATE * decay * 2)
            + mix * (r.random() * 2 - 1) * math.exp(-i / RATE * decay) for i in range(int(seconds * RATE))]


def hat(r, seconds, v):
    decay, last, out = 4.5 / seconds, 0.0, []
    ring = 6200 + 500 * (v % 6)
    for i in range(int(seconds * RATE)):
        noise = r.random() * 2 - 1
        out.append((noise - last + .25 * math.sin(TAU * ring * i / RATE)) * math.exp(-i / RATE * decay))
        last = noise
    return out


def clap(r, seconds, v):
    gap = .009 + .002 * (v % 4)
    return [(r.random() * 2 - 1) * (math.exp(-(t % gap) * 500) if t < 3 * gap
            else math.exp(-(t - 3 * gap) * (4 / seconds))) for t in (i / RATE for i in range(int(seconds * RATE)))]


def tone(r, seconds, v, base=110.0, partials=((1, 1), (2, .5), (3, .3), (4, .15)), attack=.005):
    f = base * 2 ** ((v * 5 % 12) / 12)
    decay = (2 + v % 3) / seconds
    return [min(1, t / attack) * math.exp(-t * decay) * sum(a * math.sin(TAU * f * n * t) for n, a in partials)
            for t in (i / RATE for i in range(int(seconds * RATE)))]


def bass(r, seconds, v):
    return tone(r, seconds, v, 41.2, ((1, 1), (2, .35), (3, .2 + .05 * (v % 3))))


def bell(r, seconds, v):
    return tone(r, seconds, v, 440.0, ((1, 1), (2.76, .5), (5.4, .25), (8.9, .1)), .001)


def pluck(r, seconds, v):
    return tone(r, seconds, v, 164.8, ((1, 1), (2, .6), (3, .4), (5, .25)), .002)


def noise(r, seconds, v):
    n, level, out = int(seconds * RATE), 0.0, []
    for i in range(n):
        open_ = .05 + .9 * ((i / n) if v % 2 else (1 - i / n))
        level += open_ * (r.random() * 2 - 1 - level)
        out.append(level * math.sin(math.pi * (i + 1) / (n + 1)) ** (1 + v % 3))
    return out


def swell(r, seconds, v):
    out = tone(r, seconds, v, 220.0, ((1, 1), (1.5, .6), (2.01, .4)), .002)
    return [x + .15 * (r.random() - .5) * math.exp(-i / RATE * 3 / seconds) for i, x in enumerate(out)][::-1]


def loop(r, seconds, v):
    """A two-bar break: kicks, snares and hats on a grid."""
    out = [0.0] * int(seconds * RATE)
    step = len(out) / 16
    hits = [(kick, .25, (0, 6, 8, 11)), (snare, .2, (4, 12)), (hat, .06, range(0, 16, 1 + v % 2))]
    for voice, length, at in hits:
        sound = voice(r, length, v)
        for s in at:
            start = int(s * step)
            for i, x in enumerate(sound[:len(out) - start]):
                out[start + i] += x * (.35 if voice is hat else 1)
    return out


def rain(r, seconds, v):
    """A long quiet recording with slow swells and sparse drops."""
    level, drop, out = 0.0, 0.0, []
    for i in range(int(seconds * RATE)):
        t = i / RATE
        x = r.random()
        level += .18 * (x * 2 - 1 - level)
        if x > .9996:
            drop = 1.0
        drop *= .995
        out.append(level * (.5 + .3 * math.sin(t / 3.7) + .15 * math.sin(t / 1.3)) + drop * math.sin(TAU * 1900 * t))
    return out


def sound(path, key, voice, seconds, v=0, stereo=False):
    # Seeded by the path inside the library, so adding a file changes no other.
    seed = zlib.crc32(key.encode())
    left = voice(random.Random(seed), seconds, v)
    channels = [left]
    if stereo:
        lag = 240
        right = voice(random.Random(seed + 1), seconds, v + 1)
        channels.append([.6 * a + .4 * b for a, b in zip([0.0] * lag + left[:-lag], right)])
    wav(path, channels, peak=.55 + .35 * (seed % 7) / 6)


def generate(root):
    def folder(*parts):
        path = os.path.join(root, *parts)
        os.makedirs(path, exist_ok=True)
        return path

    def put(where, name, voice, seconds, v=0, stereo=False):
        path = os.path.join(where, name)
        sound(path, os.path.relpath(path, root).replace(os.sep, "/"), voice, seconds, v, stereo)

    top = folder()
    put(top, "Bass 01 - Deep Sub.wav", bass, 2.0, 0)
    put(top, "Break Loop 90 BPM.wav", loop, 5.9, 0, True)
    put(top, "Ambience - Rain Window.wav", rain, 60.0)
    put(top, "Hat 01 - Closed.wav", hat, .12, 1)
    put(top, "Kick 01 - Tight.wav", kick, .35, 1)
    put(top, "Kick 02 - Boomy.wav", kick, 1.4, 2)
    put(top, "Pluck - Warm C.wav", pluck, 1.2, 0)
    put(top, "Reverse Swell - Air.wav", swell, 2.6, 2, True)
    put(top, "Snare 01 - Crack.wav", snare, .4, 1)
    wav(os.path.join(top, "Silence.wav"), [[0.0] * RATE])
    with open(os.path.join(top, "Corrupt Download.wav"), "wb") as f:
        f.write(b"RIFF\x24\x00\x00\x00WAVEfmt " + bytes(range(64)))
    with open(os.path.join(top, "Project notes.txt"), "w", newline="\n") as f:
        f.write("Not audio.\n")

    # The library that the search-by-sound scenes index: small enough to be quick.
    kits = folder("Drum kits")
    families = [
        (kick, "Kick", ["Tight", "Boomy", "Dusty", "Punchy", "Soft", "Clicky", "Sub", "Round"], .3, .14),
        (snare, "Snare", ["Crack", "Fat", "Rim", "Brush", "Snappy", "Lofi"], .25, .08),
        (hat, "Hat", ["Closed", "Open", "Sizzle", "Tick", "Pedal"], .08, .09),
        (clap, "Clap", ["Wide", "Dry", "Stack"], .3, .1),
        (pluck, "Tom", ["Low", "Mid", "High"], .5, .15),
    ]
    for voice, family, moods, length, more in families:
        for v, mood in enumerate(moods):
            put(kits, f"{family} {v + 1:02d} - {mood}.wav", voice, length + more * (v % 4), v)
    # Sorts first, so scenes can reach it in any window size. Long enough to still be
    # playing when a capture looks.
    put(kits, "808 Kick - Long.wav", kick, 1.4, 2)
    for sub, shift in (("Acoustic", 3), ("Machine 808", 7)):
        where = folder("Drum kits", "Variations", sub)
        for voice, family, moods, length, more in families[:3]:
            for v, mood in enumerate(moods[:2]):
                # The same names as the folder above, different sounds.
                put(where, f"{family} {v + 1:02d} - {mood}.wav", voice, length + more * (v % 3), v + shift)

    # A flat folder for scenes that select and play; the first names are the targets.
    picks = folder("Session picks")
    put(picks, "808 Kick - Long.wav", kick, 1.4, 2)
    put(picks, "90 BPM Break Loop.wav", loop, 5.9, 0, True)
    for v, (name, voice, seconds) in enumerate([
        ("Bass - Round", bass, 1.2), ("Clap - Dry", clap, .4), ("Hat - Closed", hat, .1),
        ("Hat - Open", hat, .6), ("Keys - Tine", bell, 1.8), ("Perc - Wood", pluck, .3),
        ("Riser - Short", noise, 2.0), ("Rim - Tight", snare, .15), ("Snare - Fat", snare, .5),
        ("Sub - Drop", bass, 1.6), ("Swell - Reverse", swell, 2.4), ("Tom - Floor", pluck, .8),
    ]):
        put(picks, f"{name}.wav", voice, seconds, v, v % 3 == 2)

    loops = folder("Loops")
    for v, name in enumerate(["Break Loop 90 BPM", "Break Loop 96 BPM", "Dusty Shuffle 84 BPM", "Halftime 140 BPM"]):
        put(loops, f"{name}.wav", loop, 4.2 + .6 * v, v, v % 2 == 0)

    for family, voice, names, length in (
        ("Basses", bass, ["Round", "Growl", "Short", "Glide", "Muted"], .9),
        ("Tonal", bell, ["Glass Bell", "Soft Chime", "Tine", "Struck Bowl"], 1.6),
        ("Noise", noise, ["Riser", "Faller", "Vinyl Breath", "Wind Gust"], 1.5),
        ("Textures", swell, ["Reverse Choir", "Reverse Cymbal", "Long Bloom"], 3.0),
    ):
        where = folder("One-shots", family)
        for v, name in enumerate(names):
            put(where, f"{name} {v + 1:02d}.wav", voice, length + .25 * v, v, v % 2 == 1)

    many = folder("One-shots", "Percussion hits")
    for n in range(400):
        voice = (hat, snare, kick, clap)[n % 4]
        put(many, f"Perc {n + 1:03d}.wav", voice, .05 + .004 * (n % 23), n % 29)

    long_names = folder("Reference", "Long names")
    for v, name in enumerate([
        "Texture - Granular Shimmer Drone With An Extremely Long Descriptive Producer Filename v07 FINAL (bounced).wav",
        "Kick - Layered 909 Plus Acoustic Room Mic Parallel Compressed Saturated Resampled Twice.wav",
        "Short.wav",
        "VOCAL_CHOP_female_ah_Cmin_128bpm_dry_take03_comped_tuned_deessed_PRINT_STEM.wav",
    ]):
        put(long_names, name, (swell, kick, hat, pluck)[v], 1.2, v)

    unicode_names = folder("Reference", "Unicode names")
    for v, name in enumerate(["Voix - Été brûlant.wav", "Tambor – Niño pequeño.wav", "Grosse Caisse Étouffée.wav",
                              "和太鼓 - 大きい 01.wav", "ハイハット 閉じ.wav", "Bassdrum Ø Überlang.wav"]):
        put(unicode_names, name, (pluck, kick, kick, kick, hat, bass)[v], 1.1, v)

    # Sounds with silence behind and before them, and quiet ends that are not silence.
    silent = folder("Reference", "Silences")
    def rests(voice, before, after):
        return lambda r, seconds, v: [0.0] * int(before * RATE) + voice(r, seconds, v) + [0.0] * int(after * RATE)
    put(silent, "Kick - Silent tail.wav", rests(kick, 0, 1.6), .4, 1)
    put(silent, "Snare - Late.wav", rests(snare, .9, .7), .4, 1)
    put(silent, "Swell - Whole.wav", swell, 1.6, 1)

    # So alike that they share one place on the map.
    twins = folder("Reference", "Near twins")
    def take(r, seconds, v):
        return [x + .001 * (r.random() - .5) for x in pluck(r, seconds, 0)]
    for n in range(12):
        put(twins, f"Pluck take {n + 1:02d}.wav", take, 1.2 + .02 * (n // 4))

    nested = folder("Reference", "Sessions", "2024", "Spring")
    put(nested, "Rough bounce.wav", loop, 3.0, 2, True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    generate(sys.argv[1])
