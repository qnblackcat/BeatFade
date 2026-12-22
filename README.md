# BeatFade

Beat-aligned crossfades for the Music app on iOS 16 and 17. Instead of a plain crossfade, the next song comes in on the beat: the bass changes hands on a bar line, the playing song recedes and stops a bar later, and the place is chosen so two voices don't sing over each other.

Requires BeatFade Model (`com.qn.beatfade.model`)

Not supported (yet?): mixing two local files into each other (Local → Local). Music's own crossfade plays instead.

## How it works

<details>
<summary>Expland</summary>

Songs are mixed by `Live/`; `Engine/` finds the beats of local files.

### Apple Music songs (FairPlay): `Live/`

Nothing is decoded: the audio stays protected and Music plays both songs itself.

1. **Analysis.** Apple's own analysis of each catalog song (beats, bars, loudness, vocal activity) is fetched from the Apple Music API with Music's own request as the template (`Live/BFCatalog`, `Hooks/HookCatalog.x`) and kept as one record per song. Nothing from the request headers is logged or stored.
2. **Plan.** When Music decides to crossfade two songs (`Hooks/HookCrossfade.x`), the pair is planned in C (`core/bf_plan.c`): a ring-out transition on A's bar grid, then Apple's TransitionPlanner rules (4/4 on both sides, not inside a fade-out, steady beats, seam length limits), then the vocal rule, then the tempo settings.
3. **Play.** Music's advance time for overlapped playback is set to the plan, so AVQueuePlayer starts B where B's first beat lands on A's beat. Volume curves follow the plan:
   - A holds, recedes to 0.35 by the bass swap, and is silent one bar later.
   - B rises from silence evenly in dB to 0.7 at the swap and is whole two beats later; its bass opens after the swap.
   - `.m4p` downloads and streams get an `AVAudioMix` (volume ramps and the bass filter).
   - `.movpkg` downloads (offline HLS) ignore audio mixes, so their curve is followed through the item's own gain every 100 ms. The bass filter is not available on them.
4. **Cancel.** A seek, a skip or a queue change drops the pair and gives Music's 4 s crossfade back; the pair is planned again when Music asks again.

### Local files: `Engine/`

A local file is mixed only when the other song is an Apple Music song. `Engine/BFAnalyzer` decodes the file (22050 Hz mono), computes a log-mel spectrogram and runs Beat This! through Core ML for beats and downbeats, used when Apple has no analysis for it. The pair is then planned and played by `Live/` as above.

Local → Local is not supported: Music's own crossfade plays. The code that rendered and played those transitions (`Engine/BFSeam`, `Engine/BFTransition`) is still in the tree but switched off.

</details>

## Layout

<details>
<summary>Layout</summary>

| Path | What it is |
|---|---|
| `Hooks/` | Logos hooks, one `%group` per file, all started from `Tweak.x`: player and queue, Music's crossfade decision, catalog requests, research probes. |
| `Live/` | Apple Music songs: `BFCatalog` (Apple's analysis), `BFLive` (planning, volume curves, gain on HLS items, cancel handling). |
| `Engine/` | Local files: decoding and Beat This! analysis. Also the Local → Local seam rendering and playback, switched off. |
| `core/` | Portable C: beat tracking helpers, the planner (`bf_plan.c`), seam rendering (`bf_seam.c`), song records (`bf_song.c`). Shared with the Mac tests. |
| `Common/` | Settings (`BFPrefs`, shared with the Settings bundle), the debug log (`BFLog`) and the toast (`BFToast`). |
| `BeatFadePrefs/` | The Settings → BeatFade page. |
| `Experiments/` | Research switches (E1, X1–X3, audio taps), off unless set in the config file. |
| `Legacy/` | Earlier engine kept for reference (`BFL` / `bfl_` prefix, with `core/bfl_*` and `tests/bfl_cli.c`); not built. |
| `tests/` | Mac command-line tools and Python scripts for the analysis and the planner. |
| `RESEARCH.md` | Findings about Music, AVQueuePlayer and Apple's AutoMix (the iOS 26 feature), with the measurements behind the parameters. |

</details>

## Building

<details>
<summary>Build instructions</summary>

Build with Theos (roothide fork).

```sh
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```

With Debug on, the tweak writes a log under the jailbreak root:

```
/var/mobile/Library/Caches/BeatFade/BeatFade.log
```

- `live: armed "A" -> "B": tempo …, B starts at A …, bass swap at A …, A gone at …` for each planned pair.
- `live: gain on …` for the gain curve on `.movpkg` items.
- `live: dropped …` / `cancelled …` when a pair is given back to Music.
- `toast: …` for every toast shown, held or skipped as a repeat.

</details>

## Known limits

- Apple Music songs are never time-stretched: the beats line up at B's first beat and drift apart by the tempo difference.
- On `.movpkg` downloads only the volume is shaped; there is no bass filter.

## License

**BeatFade** is licensed under the MIT License. See [LICENSE](LICENSE).

© 2026 Qn (Đạt Nguyễn)
