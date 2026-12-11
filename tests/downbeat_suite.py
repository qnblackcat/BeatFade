#!/usr/bin/env python3
"""Downbeat detection on synthetic songs with exact ground truth, including cases the old kick-only method cannot solve.

  <venv with librosa>/bin/python tests/downbeat_suite.py

Each case builds a 4/4 song from drums, bass and chord pads with a known first bar (a random pickup of 0-3 beats), runs
build/bfl_cli and checks which beats the analysis calls bar starts. "new" is downbeat_phase, "accent-only" is the low-band-accent cue alone.
"""
import json
import os
import subprocess
import sys
import tempfile

import numpy as np

SR = 22050
HERE = os.path.dirname(os.path.abspath(__file__))
CLI = os.path.join(HERE, "..", "build", "bfl_cli")
rng = np.random.default_rng(7)

CHORDS = [  # (bass root Hz, triad Hz)
    (110.0, (220.0, 261.6, 329.6)),   # Am
    (87.3, (174.6, 220.0, 261.6)),    # F
    (130.8, (261.6, 329.6, 392.0)),   # C
    (98.0, (196.0, 246.9, 293.7)),    # G
]


def add(x, start, sig):
    s = int(start * SR)
    e = min(len(x), s + len(sig))
    if s < len(x) and e > s:
        x[s:e] += sig[: e - s]


def kick(amp=0.8):
    t = np.arange(int(0.18 * SR)) / SR
    return amp * np.sin(2 * np.pi * 52 * t * (1 + 2.5 * np.exp(-t * 35))) * np.exp(-t * 20)


def snare(amp=0.5):
    t = np.arange(int(0.16 * SR)) / SR
    return amp * (0.6 * rng.normal(0, 1, len(t)) + 0.4 * np.sin(2 * np.pi * 190 * t)) * np.exp(-t * 28)


def hat(amp=0.12):
    t = np.arange(int(0.05 * SR)) / SR
    return amp * rng.normal(0, 1, len(t)) * np.exp(-t * 90)


def crash(amp=0.35):
    t = np.arange(int(1.2 * SR)) / SR
    return amp * rng.normal(0, 1, len(t)) * np.exp(-t * 3.5)


def bass(freq, dur, amp=0.35):
    t = np.arange(int(dur * SR)) / SR
    return amp * np.sin(2 * np.pi * freq * t) * np.minimum(1, t * 80) * np.exp(-t * 1.2)


def pad(freqs, dur, amp=0.10):
    t = np.arange(int(dur * SR)) / SR
    env = np.minimum(1, t * 30) * np.minimum(1, (dur - t) * 30)
    return amp * sum(np.sin(2 * np.pi * f * t) + 0.4 * np.sin(2 * np.pi * 2 * f * t) for f in freqs) * env


def song(bpm, bars, pickup, kicks="four", backbeat=True, chord_every=1, crash_every=0, accent_bar1=False, bass_every=None,
         drums_from_bar=0, melody_only=False, bass_pulse=False):
    beat = 60.0 / bpm
    total = (bars * 4 + pickup) * beat + 1.0
    x = rng.normal(0, 0.004, int(total * SR)).astype(np.float32)
    bass_every = bass_every or chord_every
    truth = []
    for b in range(bars):
        t0 = (pickup + b * 4) * beat
        truth.append(t0)
        chord = CHORDS[(b // chord_every) % 4]
        if b % chord_every == 0:
            add(x, t0, pad(chord[1], chord_every * 4 * beat))
        if not melody_only and b % bass_every == 0:
            add(x, t0, bass(CHORDS[(b // bass_every) % 4][0], 4 * beat * bass_every))
        if crash_every and b % crash_every == 0 and b > 0:
            add(x, t0, crash())
        if bass_pulse:
            for q in range(4):
                add(x, t0 + q * beat, bass(CHORDS[(b // bass_every) % 4][0] * (1.0 if q else 1.0), beat * 0.9, 0.5 if q == 0 else 0.3))
        if b < drums_from_bar or melody_only:
            continue
        for q in range(4):
            tt = t0 + q * beat
            if kicks == "four":
                add(x, tt, kick(0.9 if (accent_bar1 and q == 0) else 0.7))
            elif kicks == "one_three":
                if q in (0, 2):
                    add(x, tt, kick(0.8))
            if backbeat and q in (1, 3):
                add(x, tt, snare())
            add(x, tt + beat / 2, hat())
    # pre-roll pickup: a little pad so the start is not silent
    return x, np.array(truth), beat


CASES = [
    ("accented kick on bar 1 (easy)", dict(bpm=124, bars=24, pickup=2, kicks="four", accent_bar1=True)),
    ("four-on-floor, chord change every bar", dict(bpm=126, bars=24, pickup=1, kicks="four")),
    ("four-on-floor, chord change every 2 bars + crash every 4", dict(bpm=122, bars=32, pickup=3, kicks="four", chord_every=2, crash_every=4)),
    ("kick on 1+3, backbeat, chords every bar", dict(bpm=100, bars=24, pickup=0, kicks="one_three")),
    ("kick on 1+3, backbeat, chords every 2 bars + crash/4", dict(bpm=96, bars=32, pickup=2, kicks="one_three", chord_every=2, crash_every=4)),
    ("no drums: pulsing bass (louder on 1) + pads + hats, chords every bar", dict(bpm=110, bars=24, pickup=1, kicks="none", backbeat=False, bass_pulse=True)),
    ("pad intro 8 bars then drums, chords every bar", dict(bpm=128, bars=32, pickup=3, kicks="four", drums_from_bar=8)),
    ("four-on-floor, 4-bar chords + crash every 4", dict(bpm=132, bars=32, pickup=2, kicks="four", chord_every=4, crash_every=4)),
]


def run(x):
    with tempfile.NamedTemporaryFile(suffix=".f32", delete=False) as f:
        x.astype("<f4").tofile(f)
        path = f.name
    try:
        return json.loads(subprocess.run([CLI, path], capture_output=True, text=True, check=True).stdout)
    finally:
        os.unlink(path)


def phase_hit(beats, phase, truth):
    ours = beats[phase::4]
    if len(ours) == 0:
        return 0.0
    return float(np.mean([np.min(np.abs(truth - t)) < 0.06 for t in ours]))


def main():
    new_ok = old_ok = 0
    for name, kw in CASES:
        x, truth, beat = song(**kw)
        r = run(x)
        beats = np.array(r["beats_ms"]) / 1000.0
        if len(beats) < 16:
            print(f"  {name:<58} no beat grid (bpm {r['bpm']:.1f}, conf {r['bpm_conf']:.2f})")
            continue
        new = phase_hit(beats, r["downbeat_phase"], truth)
        old = phase_hit(beats, r["legacy_phase"], truth)
        cues = [phase_hit(beats, p, truth) for p in r["cue_phase"]]
        good = new >= 0.9
        new_ok += good
        old_ok += old >= 0.9
        print(f"  {name:<58} bpm {r['bpm']:6.1f} | new {new*100:3.0f}% conf {r['downbeat_conf']:.2f} cons {r['consistency']:.2f} | "
              f"accent-only {old*100:3.0f}% | cues backbeat/chord/texture/accent {'/'.join(f'{c*100:.0f}' for c in cues)}  {'PASS' if good else 'FAIL'}")
    print(f"downbeat suite: new {new_ok}/{len(CASES)} correct, accent-only {old_ok}/{len(CASES)}")
    return new_ok == len(CASES)


if __name__ == "__main__":
    if not os.path.exists(CLI):
        sys.exit("build/bfl_cli missing")
    sys.exit(0 if main() else 1)
