#!/usr/bin/env python3
"""Host tests for core/bfl_analysis.c.

Run with the venv that has numpy + librosa:
  <venv with librosa>/bin/python tests/run_tests.py [track.mp3 ...]

1. Synthetic click tracks with known beat times: tempo error, beat-time error, downbeat phase.
2. Real tracks (given on the command line, else a few from ~/Music): decoded with ffmpeg to 22.05 kHz mono and compared with
   librosa (tempo, and how well our beats line up with librosa's beats).
"""
import json
import os
import subprocess
import sys
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
CLI = os.path.join(HERE, "..", "build", "bfl_cli")
SR = 22050


def run_cli(pcm: np.ndarray):
    with tempfile.NamedTemporaryFile(suffix=".f32", delete=False) as f:
        pcm.astype("<f4").tofile(f)
        path = f.name
    try:
        out = subprocess.run([CLI, path], capture_output=True, text=True, check=True).stdout
    finally:
        os.unlink(path)
    return json.loads(out)


def clicks(bpm, seconds, offset=0.0, accent_every=4, seed=0):
    """Kick-like thumps on every beat, louder with a lower pitch on the first beat of each bar, plus a little noise."""
    rng = np.random.default_rng(seed)
    n = int(seconds * SR)
    x = rng.normal(0, 0.01, n).astype(np.float32)
    period = 60.0 / bpm
    beats = []
    t = offset
    k = 0
    while t < seconds - 0.2:
        start = int(t * SR)
        length = int(0.12 * SR)
        tt = np.arange(length) / SR
        down = (k % accent_every == 0)
        freq = 55.0 if down else 90.0
        amp = 0.9 if down else 0.5
        env = np.exp(-tt * 30.0)
        thump = amp * np.sin(2 * np.pi * freq * tt * (1 + 2.0 * np.exp(-tt * 40))) * env
        hat = 0.15 * rng.normal(0, 1, length) * np.exp(-tt * 120.0)
        end = min(n, start + length)
        x[start:end] += (thump + hat)[: end - start]
        beats.append(t)
        t += period
        k += 1
    return x, np.array(beats)


def circ_mean_abs(offsets, period):
    d = (np.asarray(offsets) + period / 2) % period - period / 2
    return float(np.median(d)), float(np.mean(np.abs(d)))


def hires_onsets(pcm):
    """Onset peak times (s) from a fine-grained (2.9 ms) spectral flux, independent of the C implementation."""
    import librosa
    env = librosa.onset.onset_strength(y=pcm, sr=SR, n_fft=512, hop_length=64, n_mels=40, center=False)
    peaks = librosa.util.peak_pick(env, pre_max=8, post_max=8, pre_avg=24, post_avg=24, delta=0.6 * float(np.std(env)), wait=16)
    return (np.asarray(peaks) * 64 + 256) / SR   # window centre of the frame where the flux peaks


def onset_support(pcm, beats_s, onsets=None):
    """(median signed offset ms of beat from the nearest onset peak within 70 ms, share of beats within 25 ms of one)."""
    onsets = hires_onsets(pcm) if onsets is None else onsets
    offs = []
    for b in beats_s:
        i = int(np.argmin(np.abs(onsets - b)))
        d = onsets[i] - b
        if abs(d) <= 0.07:
            offs.append(d)
    if not offs:
        return float("nan"), 0.0
    offs = np.array(offs)
    return float(np.median(offs) * 1000), float(np.sum(np.abs(offs) <= 0.025) / len(beats_s))


def synthetic():
    print("== synthetic click tracks ==")
    ok = True
    for bpm, off in ((120, 0.0), (90, 0.3), (140, 0.1), (100, 1.7), (75, 0.05)):
        pcm, truth = clicks(bpm, 60, off)
        r = run_cli(pcm)
        ours = np.array(r["beats_ms"]) / 1000.0
        period = 60.0 / bpm
        # match each of our beats to the nearest true beat
        diffs = [ours[i] - truth[np.argmin(np.abs(truth - ours[i]))] for i in range(len(ours))]
        med, mae = circ_mean_abs(diffs, period)
        # true downbeats are truth[::4]; are ours?
        phase = r["downbeat_phase"]
        ours_down = ours[phase::4]
        down_ok = np.mean([np.min(np.abs(truth[::4] - t)) < 0.06 for t in ours_down]) if len(ours_down) else 0
        tempo_err = abs(r["bpm"] - bpm) / bpm * 100
        o_med, o_share = onset_support(pcm, ours)
        t_med, t_share = onset_support(pcm, truth)
        good = tempo_err < 1.5 and mae < 0.03 and down_ok > 0.9
        ok &= good
        print(f"  {bpm:>3} BPM off={off:.2f}s: bpm={r['bpm']:.2f} (err {tempo_err:.2f}%), conf={r['bpm_conf']:.2f}, "
              f"beats={r['n_beats']}, beat offset median={med*1000:+.1f} ms, mean|err|={mae*1000:.1f} ms, "
              f"downbeats ok={down_ok*100:.0f}% (conf {r['downbeat_conf']:.2f}) | onset-offset ours {o_med:+.1f} ms vs truth beats {t_med:+.1f} ms  {'PASS' if good else 'FAIL'}")
    return ok


def decode(path, seconds=None):
    cmd = ["ffmpeg", "-v", "error", "-i", path, "-ac", "1", "-ar", str(SR), "-f", "f32le"]
    if seconds:
        cmd += ["-t", str(seconds)]
    cmd += ["-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype="<f4")


def real(paths):
    import librosa

    print("== real tracks vs librosa ==")
    for p in paths:
        try:
            pcm = decode(p)
        except Exception as e:  # noqa: BLE001
            print(f"  skip {os.path.basename(p)}: {e}")
            continue
        r = run_cli(pcm)
        y = pcm
        tempo, lb = librosa.beat.beat_track(y=y, sr=SR, units="time")
        tempo = float(np.atleast_1d(tempo)[0])
        ours = np.array(r["beats_ms"]) / 1000.0
        period = 60.0 / r["bpm"] if r["bpm"] else 0.5
        if len(ours) and len(lb):
            diffs = [ours[i] - lb[np.argmin(np.abs(lb - ours[i]))] for i in range(len(ours))]
            med, mae = circ_mean_abs(diffs, period)
        else:
            med = mae = float("nan")
        ratio = r["bpm"] / tempo if tempo else float("nan")
        on = hires_onsets(pcm)
        o_med, o_share = onset_support(pcm, ours, on)
        l_med, l_share = onset_support(pcm, lb, on)
        print(f"  {os.path.basename(p)[:44]:<44} {r['duration_ms']/1000:5.0f}s | ours {r['bpm']:6.1f} BPM conf {r['bpm_conf']:.2f} "
              f"beats {r['n_beats']:>3} sect {r['n_sections']:>2} down-conf {r['downbeat_conf']:.2f} cons {r['consistency']:.2f} cues {''.join(str(c) for c in r['cue_phase'])} old={r['legacy_phase']} new={r['downbeat_phase']} | librosa {tempo:6.1f} "
              f"(x{ratio:.2f}) | "
              f"| onset-offset ours {o_med:+5.1f} ms ({o_share*100:3.0f}% within 25ms) librosa {l_med:+5.1f} ms ({l_share*100:3.0f}%) | "
              f"lead {r['lead_silence_ms']:.0f} trail {r['trail_silence_ms']:.0f} ms")


def planner(paths):
    """Invariants of the plan over every ordered pair: inside the item, inside the allowed window, fade within limits."""
    print("== planner invariants over all ordered pairs ==")
    plan_cli = os.path.join(HERE, "..", "build", "plan_cli")
    files = []
    tmp = tempfile.mkdtemp()
    for i, p in enumerate(paths[:6]):
        pcm = decode(p)
        fp = os.path.join(tmp, f"{i}.f32")
        pcm.astype("<f4").tofile(fp)
        files.append((p, fp))
    bad = 0
    n = 0
    rungs = {}
    for a in files:
        for b in files:
            if a is b:
                continue
            r = json.loads(subprocess.run([plan_cli, a[1], b[1]], capture_output=True, text=True, check=True).stdout)
            n += 1
            rungs[r["rung"]] = rungs.get(r["rung"], 0) + 1
            dur = r["out_duration_ms"]
            problems = []
            if r["advance_ms"] < 0:
                problems.append("advance < 0")
            if r["advance_ms"] + r["fade_ms"] > dur + 1:
                problems.append("overlap runs past the item")
            if r["advance_ms"] < dur - 40000 - 1:
                problems.append("starts more than 40 s before the end")
            if not (8000 - 1 <= r["fade_ms"] <= 32000 + 1) and r["rung"] != 4:
                problems.append("fade outside 8-32 s")
            if r["incoming_start_ms"] > 30000 + 3000:
                problems.append("incoming entered more than ~30 s in")
            if r["rung"] == 1 and not r["on_downbeat"]:
                problems.append("rung 1 without a downbeat")
            if problems:
                bad += 1
                print("  FAIL", os.path.basename(a[0])[:30], "->", os.path.basename(b[0])[:30], problems, r)
    print(f"  {n} pairs, {bad} violations, rungs used: {rungs}")
    return bad == 0


if __name__ == "__main__":
    if not os.path.exists(CLI):
        sys.exit("build/bfl_cli missing: clang -O2 -std=c99 -o build/bfl_cli tests/bfl_cli.c core/bfl_analysis.c core/bfl_bars.c -lm")
    ok = synthetic()
    paths = sys.argv[1:]
    if not paths:
        base = os.path.expanduser("~/Music/Music/Media.localized/Music")
        for root, _, files in os.walk(base):
            for fn in sorted(files):
                if fn.lower().endswith((".mp3", ".m4a")):
                    paths.append(os.path.join(root, fn))
        paths = paths[:: max(1, len(paths) // 8)][:8]
    if paths:
        real(paths)
        ok &= planner(paths)
    sys.exit(0 if ok else 1)
