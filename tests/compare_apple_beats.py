#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# X1 (RESEARCH.md section 15): how close are Apple's server beats and bars to Beat This! on the same songs?
# Usage: python3 -I tests/compare_apple_beats.py E1_DIR MUSIC_DIR BF_CLI MODEL [OUT_DIR]
#   E1_DIR     the e1_<id>.json responses copied from the phone
#   MUSIC_DIR  where the same songs are as local files (searched recursively, matched by title)
#   BF_CLI    the Mac test driver (tests/build_cli.sh), MODEL the compiled Beat This! .mlmodelc
# Beat This! runs on the whole song ("whole"). Scores: F-measure with a +-70 ms window (the usual beat-tracking measure),
# the median offset Apple - Beat This! of matched beats, and the same for downbeats (Apple "bars").
import json, os, re, subprocess, sys, unicodedata
from statistics import median

WINDOW = 0.07


def norm(s):
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode().lower()
    return re.sub(r"[^a-z0-9]+", " ", s).strip()


def score(ref, est):
    """F-measure of est against ref within WINDOW (one-to-one, greedy in time order), and matched offsets est - ref."""
    if not ref or not est:
        return 0.0, []
    i = j = hits = 0
    offsets = []
    while i < len(ref) and j < len(est):
        d = est[j] - ref[i]
        if abs(d) <= WINDOW:
            hits += 1; offsets.append(d); i += 1; j += 1
        elif d < 0:
            j += 1
        else:
            i += 1
    p, r = hits / len(est), hits / len(ref)
    return (2 * p * r / (p + r) if hits else 0.0), offsets


def tempo(beats):
    d = [b - a for a, b in zip(beats, beats[1:])]
    return 60 / median(d) if d else 0


def main():
    e1_dir, music_dir, cli, model = sys.argv[1:5]
    out_dir = sys.argv[5] if len(sys.argv) > 5 else e1_dir
    files = {}
    for root, _, names in os.walk(music_dir):
        for n in names:
            if n.lower().endswith((".mp3", ".m4a", ".wav", ".aiff", ".flac")):
                files.setdefault(norm(re.sub(r"^\d+\s+", "", os.path.splitext(n)[0])), os.path.join(root, n))
    rows = []
    for name in sorted(os.listdir(e1_dir)):
        if not (name.startswith("e1_") and name.endswith(".json")):
            continue
        song = json.load(open(os.path.join(e1_dir, name)))["data"][0]
        attrs = song["attributes"]
        rel = song.get("relationships", {}).get("audio-analysis", {}).get("data") or []
        if not rel:
            print(f"{attrs['name']}: no audio-analysis"); continue
        a = rel[0]["attributes"]
        apple_beats = [ms / 1000 for ms in a["beats"]["beatsInMilliseconds"]]
        apple_bars = [ms / 1000 for ms in a["beats"]["barsInMilliseconds"]]
        local = files.get(norm(attrs["name"]))
        if not local:
            print(f"{attrs['artistName']} - {attrs['name']}: no local file"); continue
        out = os.path.join(out_dir, "bt_" + name[3:])
        if not os.path.exists(out):
            subprocess.run([cli, "analyze", model, local, out, "whole"], check=True, stdout=subprocess.DEVNULL)
        bt = json.load(open(out))
        fb, ob = score(bt["beats"], apple_beats)
        fd, od = score(bt["downbeats"], apple_bars)
        # the same grid at another metrical level (Apple at half or double tempo) would score low: show the tempos
        rows.append((f"{attrs['artistName']} - {attrs['name']}", attrs["durationInMillis"] / 1000, bt["dur"], a["bpm"]["main"],
                     tempo(bt["beats"]), len(apple_beats), len(bt["beats"]), fb, median(ob) * 1000 if ob else float("nan"),
                     len(apple_bars), len(bt["downbeats"]), fd, median(od) * 1000 if od else float("nan")))
    print(f"{'song':44} {'dur Apple/local':>16} {'BPM A/BT':>11} {'beats A/BT':>11} {'beat F':>6} {'off ms':>7} "
          f"{'bars A/BT':>10} {'down F':>6} {'off ms':>7}")
    for r in rows:
        print(f"{r[0][:44]:44} {r[1]:7.1f}/{r[2]:7.1f}  {r[3]:5.0f}/{r[4]:5.1f} {r[5]:5d}/{r[6]:5d} {r[7]:6.2f} {r[8]:+7.1f} "
              f"{r[9]:4d}/{r[10]:5d} {r[11]:6.2f} {r[12]:+7.1f}")


if __name__ == "__main__":
    main()
