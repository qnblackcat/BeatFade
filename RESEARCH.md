# Backporting Apple Music AutoMix ("Smart Transitions") to iOS 17.1.1 — Feasibility Research

Status: working engine on iOS 16 (local files): Beat This! analysis, planner, pre-rendered seams played in place of Music (section 14). Runtime findings on iOS 17 are in section 12.
Primary target: iOS 17.1.1, roothide jailbreak (Music.app, `com.apple.Music`).
Secondary: iOS 16.3.1, rootless (out of scope for now — focus is iOS 17).
Reference build analysed: iOS 26.1 (23B85, iPhone16,1). Older caches compared: 16.3, 17.1.1 (21B91), 18.6.2 (22G100).

Evidence labels used below:
- **[V]** verified directly in binaries / extracted resources / disassembly
- **[I]** inferred from strings, class names or log messages (not yet confirmed at runtime)
- **[?]** unknown, needs an experiment

---

## 1. TL;DR

1. Apple's AutoMix is **not a monolith**. On iOS 26 it is split into (a) server-supplied per-song analysis, (b) an on-device **TransitionPlanner** (Swift, `_SonicKit_MusicKit_Packages`), and (c) a **tiny DSP graph** rendered inside the system audio pipeline through a new AVFoundation API, `AVAudioMixProcessingEffect` (added in iOS 18).
2. **None of (a)-(c) exists in iOS 17.1.1.** There is nothing to "just enable"; a backport means re-implementing the planner and a renderer on top of what iOS 17 does have.
3. Good news: the iOS 26 effect set is small (**gain, time-stretch, high/low-pass, reverb, delay; 14 styles**). Most of it maps onto things iOS 17 can already do.
4. The two hard problems are **where the per-song analysis comes from** (beats, downbeats, sections, vocal activity) and **per-track time-stretching** while two songs overlap. DRM (FairPlay) matters less than first feared, because Apple's own iOS 17 code already taps decrypted audio for the Vocal Attenuation (Sing) feature.
5. Verdict: **feasible as a partial port** ("filtered, bar-aligned crossfade", optionally beat-matched). **Not feasible as a faithful port** of the full iOS 26 behaviour without further work on the open questions in section 8.

---

## 1b. Project goals and current scope (decided with the owner)

**Goal: mix every song, not just the lucky ones.** Apple's AutoMix is hit-or-miss in practice (roughly 5 of 10 transitions get a real mix). Known reasons, all confirmed in the iOS 26 code [V]:
- Subscription-only: non-subscription items (local files, purchased/imported music) are downgraded to `.fallback` crossfade; per-song `supportsSmartTransitions` flag comes from the server.
- Genre gating: the planner has `GenreFilter`, `allowedGenreIDs` / `deniedGenreIDs` / `ancestorGenreIDs` / `descendantGenreIDs` and a genre tree, so incompatible genre pairs are refused.
- Data/format gating: missing server analysis, missing edit list on spatial assets (downgrade to `.crossFadeWithEffects`), tempo/time-signature incompatibility, `maximumTransitionComplexity`, placement criteria not satisfied, `transitionPlannerFailedToProduceTransition`.

Design consequence: our backport must **not** copy Apple's refusal rules. It needs a graceful ladder so *every* pair gets the best mix we can justify:
1. beat-matched filtered crossfade (compatible tempo/time signature)
2. bar/phrase-aligned filtered crossfade without tempo change (tempo-incompatible or unreliable beats)
3. energy/vocal-aware crossfade (no usable grid)
4. plain constant-power crossfade (last resort, always available)
Genre becomes a soft scoring hint, never a hard veto. Local files get full on-device analysis (no server dependency).

**Current scope (focus only on this for now):**
- Target: iOS 17.1.1 only (roothide). iOS 16.3.1 and 18+ are out of scope.
- Track 1 — **local / non-DRM music first**: on-device analysis (light C/ObjC port of the Python engine's ideas: beat/bar grid, energy, key, silence; no Demucs) + own renderer with free PCM access. Works regardless of server data.
- Track 2 — **Apple Music streams second**: gated on experiment E1 (does MediaAPI return analysis to an iOS 17 client?) and E2–E5 in section 8; fall back to preview/tap analysis if not.
- Not in scope now: iOS 26 style parity for reverb/delay on DRM content, other apps.

---

## 2. What the iOS 26 implementation looks like

### 2.1 Frameworks involved  [V]

| Framework (iOS 26.1) | Role |
|---|---|
| `_SonicKit_MusicKit_Packages` | Swift: `TransitionPlanner`, candidate generation, styling strategies, schedulers, `TransitionStyles.json`, `DSPGraph.dspg` |
| `_SonicKit_MusicKit` | Glue: `SmartTransitionRenderer`, `SmartTransitionsDSPGraphDataProvider`, MediaAPI fetch (`MusicKitTransitionInfoElement`), SQLite cache, HLS/FairPlay asset recipe (`MusicKitAssetElement`, `MusicDRMSession`) |
| `SonicKit`, `SonicFoundation` | Lower-level engine/utility layers |
| `MediaPlaybackCore` | The Music player. Contains `[ALC]` log lines, `BeatMatchedTransitionHasRendered`, `deviceSupportsSmartTransitions`, `SupportsSmartTransitionsOverride`, `reportSongTransitionInfo:`, `clearPlannedContentItemTransitionInfo` |
| `AVFCore` (AVFoundation core) | New in iOS 18: `AVAudioMixProcessingEffect` (+ `...Parameter`, `...ScheduledParameterEvent`) |
| `MediaToolbox` | System-side execution of the effects (Fig layer, `_kFigAudioProcessingUnitPropertyKey_DSPGraphText`) |

The feature name inside the code is **"Smart Transitions"** (`com.apple.smarttransitions`); "AutoMix" is the marketing name.

### 2.2 Data flow  [V unless marked]

```
Apple Music server (MediaAPI)
   └─ per song: transition_attributes, audio_analysis, flexml_analysis, genres,
      supportsSmartTransitions, durationInMillis, leading/trailing silence,
      loudness curve, edit list info
          │   request hint: extend[audio-analysis]=fades,loudnessCurve ; extendedAssetUrls.enhancedHls
          ▼
   cached in SQLite (table mapi_transition_info) under Library/Caches/Music
          ▼
TransitionPlanner (on device, Swift)
   inputs : outgoing + incoming song structure (beats, downbeats, section/segment boundaries),
            BeatStabilityMap, VocalActivityMap, TempoRelationship (binary ratio),
            TimeSignatureCompatibility, genre filters, loudness
   output : a Transition = style id + time ranges in both songs + time-stretch plan
          ▼
SmartTransitionRenderer
   builds AVAudioMixProcessingEffect(DSPGraphText, properties, parameterSchedule)
   attached to each AVPlayerItem's AVAudioMix → executed in the system audio pipeline
```

Observations:
- All analysis is **server-side**; the device does not run beat tracking or vocal detection (no ML models found in the frameworks). [V for no on-device analyzer strings; I for "no ML"]
- Planner failures degrade gracefully: `transitionPlannerFailedToProduceTransition`, `songDoesNotSupportSmartTransitions`, "Transition complexity downgraded to .fallback due to both items not being subscription items", ".crossFadeWithEffects due to spatialized asset with missing edit list".
- Offline (downloaded) songs are supported through a download-time MusicKit request ("Offline song transition data not found").

### 2.3 Planner strategies and complexity levels  [V]

Four candidate-generation + styling strategies, in decreasing sophistication:
1. `BeatMatchedFilteredCrossFade` ("Beat-Matched Filtered Cross-Fade")
2. `SmartCrossFade` → `timeStretchedCrossFadeWithEffects`
3. `DeadAirRemoval`
4. `FallbackCrossFade`

Related strings: `maximumTransitionComplexity`, `alignmentDurationLimitInMilliseconds`, `maximumBarCount`, `averagePlaybackRateAsDominantTrack`, `playbackRateRamp`, `stretchedSongTime`, `midpointTransitionTime`, `TransitionPlacement` criteria (min/max outgoing start, max incoming end), `TransitionSchedulingPolicy` (step duration), genre allow/deny trees.

### 2.4 The DSP graph (`DSPGraph.dspg`, 3 KB)  [V]

A single fixed graph, parameters driven by schedules:

```
Input → Gain1 → AUFilter(filt) → AUHipass1 → AULowpass1 ─┬→ Gain3 ───────────────┐
                                                          └→ Gain2 → AUDelay → AUReverb2 → AUHipass2 → AULowpass2 → Gain4 ─┴→ Mixer → Output
```
All units are stock Apple AUs (`aufx filt/hpas/lpas/dely/rvb2 appl`). Parameters: gains, EQ band (freq/gain/bandwidth), HP/LP cutoff + resonance, delay (dry/wet, time, feedback, LP cutoff), reverb (dry/wet, gain, min/max delay, LF/HF decay, randomize reflections), global bypass.

### 2.5 The 14 styles (`TransitionStyles.json`, 56 KB)  [V]

Each style = a list of per-side (outgoing/incoming) instructions with automation curves (`ease-in-0.5`, `ease-out-0.5`, linear), placed relative to the transition window.

| id | Name | Effects used |
|---|---|---|
| 0 | Gapless | GAIN |
| 1 | constant-power cross-fade | GAIN |
| 2 | constant-power long fade-out short fade-in | GAIN |
| 3 | overlap | none |
| 33 | overlap + Reverb | AUReverb2 |
| 4 | Ease-in Ring-out | GAIN |
| 44 | Ease-in Ring-out + Reverb | AUReverb2, GAIN |
| 6 | Beat-matched long fade-out short fade-in – same bar num | GAIN, TimeStretching |
| 7 | Beat-matched long fade-out dynamic fade-in | GAIN, TimeStretching |
| 8 | BM – Filter high to low | HP, LP, GAIN, TimeStretching |
| 9 | BM – Filter expansion | HP, LP, GAIN, TimeStretching |
| 10 | BM – Filter long out short in + delay | Delay, HP, LP, GAIN, TimeStretching |
| 11 | BM – Filter long out short in + Reverb | HP, LP, Reverb, GAIN, TimeStretching |
| 12 | BM – Long filter high to low | HP, LP, GAIN, TimeStretching |

Automated parameter ids seen: `out_gain`, `ts_rate`, `lp_cutoff_freq`, `hp_cutoff_freq`, `send_mixer_gain`, `fx_reverb_*`, `fx_mixer_wet`, `fx_delay_*`.

Takeaway: **the "magic" is mostly in the planner's choice of where to place the transition and how to stretch tempo**, not in exotic DSP. Compare with Mochy's Crossmix (27 styles, heavier FX) which is richer in effects but pure heuristic.

### 2.6 Inside the TransitionPlanner (iOS 26.1 `_SonicKit_MusicKit_Packages`, decompiled 2026-12-11)

[V] = read from the decompiled code and its log strings; [I] = inferred. Only rules and numbers are recorded here, no Apple code.

**Flow.** The catalog tries the strategies in the order of §2.3. For each one it first runs the "Not applicable" checks, then generates candidates (region pairs: an outgoing region near the end of A and an incoming region near the start of B), scores them per style, and keeps the best. When no strategy produces a result it logs "All algorithms: Styling result not identified" and Music falls back to a plain cross-fade. [V]

**Gates before a strategy is used** [V unless marked]
- Both songs need structure (beats, downbeats, sections) and a loudness map; otherwise "Not applicable".
- Timing accuracy: songs flagged with timing issues are limited to lower complexities. Spatial (Atmos) songs whose stereo↔spatial time map is unreliable are limited to beat-matched/fallback, or to fallback only.
- Duration confidence: |expected − actual duration| < 2 s gives high confidence; ≥ 2 s gives none. Songs that are not downloaded count as high.
- Genre: allow/deny lists matched over the genre tree (main, ancestor, descendant, significant genres). `BeatMatchedFilteredCrossFade` holds its own genre filters.
- Musicality (beat-matched): incompatible if either song's acousticness is significant or its danceability is insignificant. The cut-offs in the code are a [0.85, 1] window and a [0.3, 1] window. [I: 0.85 is the acousticness cut-off and 0.3 the danceability one]
- Time signature: must be identical. Compatible when it is unknown.
- Tempo: take the start tempo at A's start downbeat and B's start downbeat. Choose the binary ratio (1:2, 1:1, 2:1) that brings them closest, then compare beat periods in log space: `|ln(60/bpmA) − ln(60/bpmB·ratio)| < tol`. tol = **0.16** (about ±17 %) by default, **0.287** (about ±33 %) when a flag is set; the flag is the "Expanded tempo range" path used for style 12. A missing tempo or downbeat makes the pair incompatible. "Multiple outgoing tempos" or a missing first tempo is treated as compatible at this stage.
- Tonality: if the keys are incompatible, the pair still passes when melodicness is insignificant (< 0.25).
- Placement: `.lateToEarly` only for beat-matched. Required outgoing start / incoming end ranges come from `Criteria`.

**Seam length limits** [V]
- Each side: at most `min(song duration, 60 s)` from the song boundary.
- Combined: songs shorter than 60 s may use at most 2 s. Otherwise the limit is `max(0, duration − 30 s) × 0.5`, so at least 30 s of the song must stay outside both transitions.
- Truncated styling regions shorter than 2 s are rejected. The fallback cross-fade has its own fixed duration, and songs shorter than it get no candidate.

**Outgoing region choice** [V]
- Candidate end downbeats are taken at phrase/section boundaries. A first section boundary that is too few bars from the start is discarded.
- A candidate is dropped if its average loudness is ≤ −30 (dB/LUFS [I]) ("insignificant"), or if its fade rate magnitude is ≥ 1 ("fade rate is significant"), so Apple avoids mixing from inside a fade-out.
- If the loudness map duration differs from the song duration by ≥ 2 s, the outgoing analysis is distrusted.
- Beat stability: a bar range is "stable" only if no inter-beat interval differs from the reference by more than **0.031 s**. Only stable bar ranges at the end of A are used.

**Incoming region choice** [V]
- Starts at the first downbeat of the first section/non-silent part of B. A leading vocal of significant strength counts against the candidate (see score).

**Bar count matching** (beat-matched styles) [V]
- The incoming bar count may be scaled ×2 or ÷2 to match the outgoing bar count ("doubled", "halved" candidates); the scaling follows the tempo ratio. The pair must then match exactly.
- At least **8 matching bars** are required: ≤ 7 is incompatible.

**Score** [V for structure, I for meaning of each term]
- Each style gives a candidate result `{style ID, region pair, score}`. The score is a **product** of factors in [0, 1]:
  - tempo compatible (1/0);
  - a second gate (1/0);
  - leading vocal in B (1.0 if not significant, **0.75** if significant);
  - a trailing-loudness ratio of B's region;
  - an incoming bar-count factor.
- Bar-count and region constants 10 and 15 appear in the same function. [I: preferred bar/beat spans]
- Style 12 ("Long filter high to low") tries a shifted region pair with the expanded tempo range. Styles 8 and 9 have their own region handling.
- The highest score wins across styles; then the next strategy is tried only if none qualified. [I for the exact tie rule]

**What this means for BeatFade** [I]
- Our ring-out planner's fixed 35 s cap is close to Apple's "≤ 60 s per side, keep ≥ 30 s of the song" rule. We could adopt the length formula directly.
- Things worth copying:
  - The tempo gate (log-period distance, 1:2/1:1/2:1 folding, 0.16 tolerance).
  - The ≥ 8 matching bars rule.
  - The beat-stability check (0.031 s).
  - The "no mixing from a fade-out / too quiet region" rule.
  - The 0.75 penalty for a vocal at B's start.
- They need only beats, downbeats, sections and loudness, which Apple's `audio-analysis` already gives for DRM songs (§15.1).

---

## 3. What iOS 17.1.1 actually has

### 3.1 Missing  [V]
| Item | 16.3 | 17.1.1 | 18.6.2 | 26.1 |
|---|---|---|---|---|
| `SonicKit`, `_SonicKit_MusicKit(_Packages)` | no | **no** | yes | yes |
| `AVAudioMixProcessingEffect` (DSPGraph text effects) | no | **no** | yes | yes |
| `smarttransitions` / `beatMatchedFilteredCrossFade` | no | **no** | no | yes |
| `deviceSupportsSmartTransitions`, transitionInfo in MediaPlaybackCore | no | **no** | n/a | yes |

So both the planner and the system-side effect renderer are absent. SonicKit appeared in iOS 18, Smart Transitions in iOS 26.

### 3.2 Present and useful  [V]

1. **Native overlapped playback on `AVQueuePlayer`**: `-[AVQueuePlayer canOverlapPlaybackFromPlayerItem:toPlayerItem:]`, `supportsAdvanceTimeForOverlappedPlayback`, `-[AVPlayerItem setAdvanceTimeForOverlappedPlayback:]`, `maximumTimePlayedToDuringOverlappedPlayback`. Music's existing Crossfade uses it (`CrossFadePlayerItemTransition`, `OverlappedPlayback`, `MFCrossFadeParameters`/`MPCCrossFadeParameters`, "Asset too short for cross-fade", "Jump position passes overlap start, cancelling crossfade").
2. **Volume curves** via `AVMutableAudioMixInputParameters` (`setVolumeRampFromStartVolume:toEndVolume:timeRange:`) — public API, DRM-safe, runs in the system pipeline.
3. **Private sweep filter** `AVAudioMixSweepFilterEffectParameters` (min/max cutoff, bypass threshold, `sweepValue`) via `AVAudioMixInputParameters.effectParameters` and `-[AVPlayerItem _setAudioEffectParameters:forTrackID:]`. Executed in `MediaToolbox` (`EnableSweepFilter`, `SweepFilterSweepValue`, `SweepFilterConfigChanged`, `AUSpecialPurposeSweepFilter`). It is a combined LP/HP sweep, i.e. it can approximate styles 8, 9, 12. It takes a **static** `sweepValue` per audio mix, so animating it means re-applying the audio mix on a timer. [I that this is workable; ? for update latency/glitches]
4. **Per-player rate** (`AVPlayer.rate`, `audioTimePitchAlgorithm`) — time-stretch exists, but per player, not per item. There is **no per-item rate** API; in an overlapped `AVQueuePlayer` both items share the queue player's timeline rate. [V for API absence, I for consequence]
5. **`MTAudioProcessingTap` on FairPlay content — used by Apple itself.** `MPCSingleTrackAudioProcessor` attaches an `MTAudioProcessingTap` (via the item's audio mix) for **Vocal Attenuation / Sing**. Log strings: "Attaching tap to …", "Not attaching tap [hls playback]", "[download playback]", "[VA not supported]". When VA is active, `-[MPCAudioAssetTypeSelector preferredAudioAssetTypeForSongWithTrait:isStartItem:supportsVocalAttenuation:]` **overrides the asset choice with `MPCAudioAssetTypeSelection` type 1** ("Vocal attenuation is active and item supports it") — disassembly confirmed. [V for the override; I that type 1 is a non-HLS asset flavour on which taps work]
6. **`MPCProcessAudioTap`**: an `AudioQueue`-based processing tap keyed by PID (`initWithPID:refreshRate:…`) delivering mono samples (`processAudioTapDidReceiveAudioSamples:numberOfSamples:`), configured by `audioAnalysisRefreshRate`/`disableAudioAnalysis`. Indicates post-decrypt audio of the app's output is observable. [V for class; I for usefulness]

---

## 4. Feature mapping: iOS 26 style → iOS 17.1.1

| Need | iOS 26 mechanism | iOS 17.1.1 option | Verdict |
|---|---|---|---|
| Gain curves (styles 0–4, 6, 7) | DSP graph gain | `AVAudioMix` volume ramps | OK (public API) |
| Overlap two songs | SonicKit renderer | `AVQueuePlayer` overlapped playback, or 2 `AVPlayer`s | OK |
| HP/LP sweep (8, 9, 12) | AUHipass/AULowpass automation | Private `SweepFilterEffectParameters`, re-applied over time | Partial (coarse, one combined sweep) |
| Beat-matched time-stretch (6–12) | `ts_rate` ramp per track | 2 separate `AVPlayer`s with own `rate`; or tap + own stretcher | Hard; needs 2-player design |
| Reverb / delay tails (33, 44, 10, 11) | AUReverb2 / AUDelay | none without PCM | Skip, or PCM route (tap, type-1 asset) |
| Placement on bars/sections | planner using server analysis | needs analysis data | **Blocked on data source** |
| Vocal-aware timing | `VocalActivityMap` (server) | needs analysis data (or time-synced lyrics as proxy, as Mochy does) | Partial |

---

## 5. Where could per-song analysis come from on iOS 17?

| Option | Notes | Risk |
|---|---|---|
| **A. Apple MediaAPI `transitionInfo` / `audio-analysis`** | Same data iOS 26 uses. Hint: `extend[audio-analysis]=fades,loudnessCurve`, attributes `audio-analysis`, `flexml-analysis`, `supportsSmartTransitions`, `genres`. A tweak inside Music.app could reuse the app's own auth context (MPC/`ICMusicKitRequestContext`, base `https://amp-api.music.apple.com/v1/catalog/`). | **Unknown if the server returns it to a 17.x client / is gated by build or entitlement** [?]. Highest payoff, cheapest to test. Schema must be reverse-engineered from live JSON. |
| B. 30-second preview analysis | Previews are not DRM-protected. Beat/tempo/key/energy could be estimated with our Python engine ported to C/ObjC (Accelerate). | Preview is an arbitrary excerpt: no absolute beat offset for the real transition region; poor for downbeat alignment. |
| C. Analyse the currently playing song through a tap | `MTAudioProcessingTap` (type-1 asset) or `MPCProcessAudioTap`. Works for the *outgoing* song in real time. | No look-ahead for the incoming song; steals CPU/RAM in Music.app. |
| D. Local files / non-DRM sources | Full offline analysis with our engine (Demucs not needed). | Doesn't cover Apple Music streams. |

Recommended order: **A first (cheap experiment), then B+C as fallback.**

---

## 6. Relationship to the existing automix-engine (Python) and Mochy Crossmix

- The Python engine (CUE-DETR + Demucs + Rubber Band, offline) is the wrong shape for an on-device tweak (RAM, jetsam, GPL Rubber Band). It remains valuable as a **quality reference** to compare any lightweight port against.
- Mochy Crossmix (Android, Kotlin, ~3.6k lines, no ML) shows that a pure-DSP pipeline (STFT onset/beat tracking → bar grid → style scoring → two players with per-side FX) produces acceptable transitions. Its structure (analyse next song ahead, deterministic planner, two renderers locked to one beat clock, abort cleanly if not ready) is a good template. Licence of Mochy not checked — use for ideas only.
- Apple's own design is simpler than Mochy's on the DSP side (14 styles, 6 operations) and relies on server data for the rest. A backport should copy **Apple's style table and graph topology**, not Mochy's 27-style FX zoo.

---

## 7. Proposed architecture (iOS 17.1.1, roothide tweak injected into Music.app)

1. **Hook layer** (Logos): observe `MediaPlaybackCore` queue/engine objects (`MPCPlaybackEngine`, player items, `CrossFadePlayerItemTransition` / `MFCrossFadeParameters`) to learn the current/next item and its timing; reuse Apple's existing Crossfade path as the transport so queue semantics keep working.
2. **Analysis provider** (pluggable): MediaAPI (A) → preview (B) → tap (C).
3. **Planner (C/ObjC, small)**: port the *decision structure* of Apple's four strategies using the JSON style table; start with a single style family: "bar-aligned filtered crossfade, no tempo change".
4. **Renderer**:
   - Phase 1: gain ramps via `AVAudioMix` + overlapped playback (no PCM).
   - Phase 2: sweep filter via private effect parameters.
   - Phase 3 (optional): beat-matching via a second `AVPlayer` with its own `rate`.
   - Phase 4 (optional): PCM route via tap on type-1 asset for reverb/delay/stretch.
5. Safety: if analysis or the next item isn't ready in time, do nothing special (Mochy's rule: "happens properly or not at all").

---

## 8. Open questions / experiments (ordered by value per effort)

| # | Experiment | Answers |
|---|---|---|
| E1 | On iOS 17.1.1, log Music.app's own MediaAPI traffic and replay a song request with `extend[audio-analysis]` / transition attributes using the app's request context | Is analysis data available to iOS 17 clients? Real JSON schema. |
| E2 (done, section 12.1) | Tiny tweak: log AVQueuePlayer overlap setup + `MFCrossFadeParameters` when Crossfade is on; confirm items share one queue player | Exact hook points; whether we can drive overlap/volume ramps ourselves |
| E3 (done: duration override 12.2, animated sweep filter audible with real trackID 12.3) | Apply `AVAudioMixSweepFilterEffectParameters` to a playing Apple Music item and animate `sweepValue` | Does the private filter work on FairPlay streams? update smoothness? |
| E4 | Disassemble `-[MPCSingleTrackAudioProcessor shouldAttachAudioTapToItem:]` and the asset-type enum (type 1) | Which asset flavour allows taps; can we force it without VA |
| E5 | Second `AVPlayer` in Music.app sharing the same `AVURLAsset` (resource loader/key delegate) with independent `rate` | Feasibility of per-track time-stretch / beat match |
| E6 | Check `deviceSupportsSmartTransitions` on iOS 26 (chip/memory/subscription gates) | Whether server/device gating would also block us |

Known unknowns: server-side gating, update granularity of the private sweep filter, behaviour of the two-player design with FairPlay key delegates, battery/thermal cost.

---

## 9. Risks and constraints

- **Private API / version fragility**: everything beyond volume ramps uses private classes; offsets/selectors only verified on 17.1.1 (21B91 cache). Re-verify on other devices: a different board can have a different cache than the iPhone16,1 one used here.
- **DRM**: tapping decrypted audio is circumvention-adjacent. Keep any PCM route for personal use only; do not redistribute captured audio or Apple's resources.
- **Apple resources** (`TransitionStyles.json`, `DSPGraph.dspg`, binaries, headers) are Apple's property. They are kept locally only and git-ignored here; this document records facts and parameter shapes, not the files.
- **Licensing**: the project is planned as GPLv3 open source, so GPL code (Mochy-Music, Rubber Band) can be used with attribution; LGPL parts of the Python engine are compatible. Apple's files must never be redistributed with it. Mochy's `mochy-8.4.0` is GPL-3.0; check the licence of any other tag you port from.
- **Performance**: Music.app jetsam limits; avoid Demucs-class models on device.

---

## 10. Conclusion and recommended next step

A faithful port of iOS 26 AutoMix to 17.1.1 is **not realistic** (missing planner, missing system renderer, no server contract known). A **useful partial port** is realistic: Apple-style bar/section-aware placement, constant-power and filtered crossfades, optionally beat matching, built on iOS 17's native overlapped playback + audio mix volume ramps + private sweep filter.

Everything hinges on E1 (analysis data). Recommended immediate step: **E1 + E2** (small observation tweak on iOS 17; no audio processing yet). If MediaAPI analysis is available, Phase 1–2 are straightforward; if not, fall back to preview analysis (B) and accept a less precise planner.

---

## 11. Hook map for iOS 17.1.1 and the E2 observer (implemented)

### 11.1 What Music's own Crossfade is made of  [V from class dumps]
- Policy objects (ObjC): `MPAVItem` category `MediaPlaybackCore` exposes `crossFadeParameters` (an `MPCCrossFadeParameters` with only a `duration`), `shouldPerformCrossFadeTransitionWith:` and `shouldPerformGaplessTransitionWith:` (protocol `MFTransitionInformationProviding`). This is where Music decides *whether and how long* to crossfade.
- Execution (Swift, not hookable by selector): `CrossFadePlayerItemTransition` / `PlayerItemTransitionTask` (`_TtC17MediaPlaybackCore29CrossFadePlayerItemTransition`) with `fadeOutParameters` / `fadeInParameters`.
- Transport (ObjC, public + private AVFoundation): `AVQueuePlayer` `insertItem:afterItem:`, `advanceToNextItem`, private `canOverlapPlaybackFromPlayerItem:toPlayerItem:`, `mpc_setSupportsAdvanceTimeForOverlappedPlayback:`; `AVPlayerItem` `setAdvanceTimeForOverlappedPlayback:` and `setAudioMix:` (volume ramps).
- Because the executor is Swift, the plan is to hook the **policy** (return our own `MFCrossFadeParameters`/overlap decision, later) and observe/drive the **transport** (`advanceTimeForOverlappedPlayback`, `audioMix`) rather than the Swift class.

### 11.2 The E2 tweak (this repo)
Files: `Tweak.x`, `BFLog.h/.m`, `Makefile`, `control`, `BeatFade.plist`. Bundle id `com.qn.beatfade`, filter `com.apple.Music`, `firmware >= 17.0, << 18.0`. It only logs, and **logging is on by default in every build** (research phase). Log file is capped at 1 MB and rotates to `.1`.

Logged: every `AVPlayer`/`AVQueuePlayer` `play`, `pause`, `setRate:`, `setVolume:`, `replaceCurrentItem`; queue `insertItem`/`removeItem`/`removeAllItems`/`advanceToNextItem`; overlap capability checks and results; `advanceTimeForOverlappedPlayback`; every `AVAudioMix` assigned to an item (volume ramp start/end/range, pitch algorithm, tap attached or not, sweep-filter parameters); `setAudioTimePitchAlgorithm:`, private `_setAudioEffectParameters:`, seeks; `MPCCrossFadeParameters` creation (duration); Music's crossfade/gapless decisions per item pair; the asset type Music selects and whether it would attach an audio tap (E4); AVPlayerItem notifications (end, failure, stall, time jump, error log, media selection). A **1 Hz tick** per running player logs rate, volume, time remaining, item ids and the next queued item, i.e. the clock a transition must be placed on. At load it reports process, iOS version and which key classes exist.

How to run (the owner compiles and installs):
1. Build and install the package (logging is on by default).
2. In Music, enable Settings → Music → Crossfade (and test once with it off), play an album and let two tracks change naturally, then also skip.
3. Read the log at `/var/mobile/Library/Caches/BeatFade/BeatFade.log` under the jailbreak root (if Music's sandbox refused it, the fallback is Music's tmp folder).

Questions the log should answer:
- Is `AVQueuePlayer` overlap used (and with which `advanceTimeForOverlappedPlayback`) when Crossfade is on? Is it a single queue player or two players?
- Do the volume ramps live in the items' `AVAudioMix`, with what shape and duration?
- Does `shouldPerformCrossFadeTransitionWith:` get called per pair, and with what `duration`? (This is the cleanest place to inject our own planner decision.)
- Are taps or sweep filters ever attached in normal playback? (expected: no)
- Which key classes are present/missing in the Music process?

### 11.3 Status
- E2 observer built, installed and run on iOS 17.1.1; results in section 12.
- Only the E3 experiment switches remain in the code as a research aid (config-file driven, off when the file is absent).

---

## 12. Runtime findings (iOS 17.1.1, Music with downloaded Apple Music songs)  [V = observed in the live log]

### 12.1 What Music's Crossfade really does  [V]
One `AVQueuePlayer` for the whole queue. With Crossfade on (default 4 s):
1. When song N becomes the current item (within ~0.1 s), Music inserts song N+1 into the queue, calls `MPAVItem crossFadeParameters` (returns an `MPCCrossFadeParameters`, created with `initWithDuration:4.00`) and `shouldPerformCrossFadeTransitionWith:` (returns 1), then `canOverlapPlaybackFromPlayerItem:toPlayerItem:` (returns 1), and sets on song N: `advanceTimeForOverlappedPlayback = duration − fade` (e.g. 168.647 − 4 → 164.649 s).
2. About 4.5 s into song N (not at insert time) Music sets the audio mixes: song N gets a volume ramp 1.0 → 0.0 over `[advanceTime, +fade]`; song N+1 gets a ramp 0.0 → 1.0 over `[0 s, +fade]`. Both are plain `AVAudioMix` volume ramps: no tap, no effect, no pitch override.
3. At `advanceTime` the queue's `currentItem` flips to song N+1 while song N keeps playing until its end (`DidPlayToEnd` ~4 s later = the overlap). Music then clears the old mixes (`setAudioMix:nil`) and starts planning the next pair.
4. If the user seeks past the overlap start, Music cancels that crossfade (mixes and advance time reset to nil); the songs then play back to back.
5. The next item's `duration` is not numeric until its asset has loaded, so a planner that needs the incoming song's length must wait for it.

Without Crossfade: `crossFadeParameters` is nil, `shouldPerformCrossFadeTransitionWith:` and `shouldPerformGaplessTransitionWith:` return 0, no overlap, no mixes.

### 12.2 E3a: the policy hook controls the transition  [V]
With `crossfadeSeconds = 10` read from a plist, replacing the duration inside `-[MPCCrossFadeParameters initWithDuration:]` made Music itself dispatch: `advanceTimeForOverlappedPlayback = 198.147 − 10 = 188.146 s`, outgoing ramp `[188.146 s +10 s]`, incoming ramp `[0 s +10 s]`. So the overlap start and ramp length can be changed without touching the Swift executor or building our own mixes. The planner can therefore be injected by:
- returning a custom duration per pair from `MPCCrossFadeParameters` (needs the pair identity, available from `shouldPerformCrossFadeTransitionWith:` / the items), and/or
- replacing `setAdvanceTimeForOverlappedPlayback:` and the `AVAudioMix` in the `setAudioMix:` hook (already intercepted) with our own bar-aligned values.

### 12.3 E3b: sweep filter on a FairPlay item  [V by listening, owner]
- `AVAudioMixSweepFilterEffectParameters` accepts `sweepValue` only in `0...1`; the factory throws `NSInvalidArgumentException` outside it (a `-1.0` test aborted Music; the tweak now guards the call with `@try`).
- **Track id matters.** Music's own mixes use `trackID = 0` (all tracks). With the sweep filter attached to a mix input of `trackID 0` the owner heard **no change at all**, both with fixed values (1.0, 0.0) and animated; readback of the effect was correct, nothing crashed, so attaching succeeds silently while doing nothing. Setting the input's `trackID` to the item's real audio track id (`item.tracks` shows one track, `soun#1`) made the filter **audible**.
- **Animation works.** Re-applying the mix to the *playing* item every 100 ms with `sweepValue` moving 0 → 1 → 0 (3 s per leg) changes the sound over time. The owner confirmed an audible, changing effect and judged it **smooth** (no audible stepping, dropouts or clicks at 10 updates per second).
- Music's own volume ramps are kept: the code copies the existing mix and only adds the effect and the real `trackID` to each input.
- Still unknown: which end of `0...1` is the dark/low-pass side (listening test with a fixed value on the real trackID), whether `bypassThreshold` (0.05) switches the filter off near one end, the sweep's frequency law between 200 Hz and 20 kHz, and the CPU cost of 10 mix updates per second.

### 12.4 E4/E2 side facts  [V]
- `MPCAudioAssetTypeSelector preferredAudioAssetTypeForItem:` is called once per item (logged, returns an `MPCAudioAssetTypeSelection`); `MPCSingleTrackAudioProcessor shouldAttachAudioTapToItem:` was never called in normal playback (Vocal Attenuation off), so no tap is attached by default. Tap behaviour on FairPlay items is still unverified.
- All key classes are present in the Music process: `MPCCrossFadeParameters`, `MPAVItem`, `MPCPlaybackEngine`, `MPCAudioAssetTypeSelector`, `MPCSingleTrackAudioProcessor`, `MPCProcessAudioTap`, `AVAudioMixSweepFilterEffectParameters`, and the Swift `CrossFadePlayerItemTransition`.
- `AVPlayerItemTimeJumpedNotification` fires in bursts of five or more per seek; the log now keeps the first of each burst.
- Library test songs were all "Downloaded" Apple Music tracks (FairPlay offline), so the findings hold for offline subscription content, not only for local files. Streaming content and truly local files were not tested.

### 12.5 Effect on the plan
- The transport and policy hooks needed for Track 1 and Track 2 are confirmed and cheap: **no second player and no PCM are required for bar-aligned, variable-length, filtered crossfades.**
- Remaining unknowns, in order: (a) analysis data source for Apple Music tracks (E1), (b) beat-matched time-stretch, which still needs a second player or PCM (E5/E4), (c) direction/frequency law of the sweep filter (small follow-up to E3b; smoothness is confirmed).
- Verified building blocks for a first real planner on Apple Music items: variable-length overlap at a chosen time (12.2) and an animated high/low-pass sweep during the overlap (12.3). Next: Track 1 analysis library (bars/downbeats/energy), then a planner that sets `advanceTimeForOverlappedPlayback`, ramps and the sweep curve from detected bars.

---

## 13. Track 1: analysis library and planner (implemented, host-tested, not yet in the tweak)

> **Superseded (2026-12-10):** the owner judged this hand-written engine too weak; it was replaced by Beat This! and a new planner (section 14). `bfl_analysis`, `bfl_bars` and `bfl_planner` are kept only for reference and are not built into the tweak. This section is history.

### 13.1 What exists
- `core/bfl_analysis.c/.h`: pure C99 (libm only). Input: mono float PCM at 22 050 Hz. Output: BPM + confidence, beat grid (ms), bars (assumes 4/4, downbeat phase + confidence), per-second energy and bass curves (0..1 on a 24 dB scale), leading and trailing silence, and `bfl_local_grid` (least-squares grid around a time, as Mochy does). Pipeline: STFT (1024/256) → 40-band mel dB → positive spectral flux → global autocorrelation with a log-normal prior at 120 BPM → Ellis dynamic-programming beat tracker → 4/4 downbeat phase from low-band accent.
- `core/bfl_bars.c/.h`: bar/section finder ported from Mochy-Music (GPL-3.0-only), see 13.7.
- `core/bfl_planner.c/.h`: `bfl_plan_transition(outgoing, incoming, settings, plan)` never refuses a pair and returns `advance_ms` (value for `advanceTimeForOverlappedPlayback`), `fade_ms`, `incoming_start_ms`, filter intensity curves and a `rung`: 1 beat-lockable (reported, not executed), 2 bar/beat-aligned overlap without tempo change, 3 energy/silence-aware length, 4 Music's default. Genre is not an input.
- `tests/`: `bfl_cli`/`plan_cli` (host binaries), `run_tests.py` (synthetic click tracks, real tracks from `~/Music`, planner invariants). Reference: a Python venv with librosa. Build: `clang -O2 -std=c99 -o build/bfl_cli tests/bfl_cli.c core/bfl_analysis.c core/bfl_bars.c -lm` (and `plan_cli` with `core/bfl_planner.c` added).

### 13.2 Measured quality  [V on the Mac]
- Synthetic click tracks (75–140 BPM, offsets 0–1.7 s): tempo error 0.05–0.14 %, beat time error median −1.5 ms / mean 3–4 ms, downbeat phase 100 % correct.
- Eight real tracks (Vietnamese/English pop, EDM, game OST): tempo within 0–2 % of librosa; **86–92 % of our beats lie within ±25 ms of a real waveform onset** (measured with an independent 2.9 ms onset detector). librosa's own beats only reach 12–32 % on the same measure because they sit ~30 ms late, so librosa is not used as the timing reference.
- Planner: 30 ordered pairs, 0 violations of "inside the item, inside the last 30 s, fade 3–16 s, rung 1 needs a downbeat". Typical output: hand-over 6.6–7.5 s (4 bars) before the end of the music, on a bar start when the downbeat is trusted.
- A calibration constant (`ONSET_LAG_SAMPLES = -132`, ≈ 6 ms) was fitted on the click tracks and confirmed on real tracks.

### 13.3 Known weaknesses
- **Downbeat detection** is much better than the first version (section 13.6) but still unverified against hand-annotated real music; the evidence on real tracks is agreement between independent cues, not ground truth. The planner still falls back to plain beats when the confidence is below 0.25.
- 4/4 only (3/4 and other meters get a wrong bar grid).
- Without time-stretch the two grids drift apart during the overlap unless the tempos differ by under ~0.3 %; the planner therefore only reports `needs_stretch` and uses short fades (2–4 bars) instead of claiming a beat match.
- `incoming_start_ms` (entering the next song on its own bar) cannot be used by Music's overlap without seeking the incoming item; not wired yet.
- Section/phrase detection and vocal-activity are not implemented (the planner uses only bar counts and energy).

### 13.6 Downbeat improvement (second iteration)
Problems found and fixed, in order:
1. **Beat grid sat half a beat late** on songs with busy hi-hats (the tracker preferred broadband hat flux over the kick). Fix: the tempo/beat envelope is now broadband flux **plus** low-band (kick/bass) flux (`LOW_BAND_SHARE`), and an explicit on-beat/off-beat check compares the low-band accent at the beats with the accent halfway between them and shifts the grid by half a beat when the middle is clearly stronger.
2. **Kick-only downbeat voting** failed whenever the kick has no accent (four-on-the-floor) or the accent falls on beats 1 and 3. Fix: four beat-synchronous cues, each z-scored over the song: chord change (chroma distance to the previous beat), kick accent, bass-level rise, and a broadband accent (kept as a diagnostic only, weight 0, because a backbeat snare on 2 and 4 points at the wrong beats). Votes are taken per 8-bar window; the final phase is the best total and `downbeat_consistency` is the share of windows agreeing with it. Confidence combines consistency and margin.
3. **Beat-level ambiguity** (a 72 BPM grid vs the same song at 144 BPM): the grid is tracked at the autocorrelation tempo and at half and double of it, and the level with the clearest bar structure wins (the autocorrelation's own choice keeps priority unless another level is better by a clear margin).
4. Re-calibrated `ONSET_LAG_SAMPLES` (-200) after the envelope change.

Results:
- New synthetic suite `tests/downbeat_suite.py` with exact ground truth (8 songs: accented kick, four-on-the-floor with chords every 1/2/4 bars, kick on 1+3 with backbeat, bass-driven without drums, pad intro then drums, random pickups of 0-3 beats): **new method 8/8 correct, old kick-only method 5/8**.
- Click tracks: beat error median −0.1…−0.8 ms, mean 3–4 ms, downbeat phase 100 %.
- Eight real tracks: in six the independent cues agree on the bar phase (three or all four of them point at the same beat; confidence ≥ 0.9, 79–89 % of 8-bar windows agree); in two (Bonus Level, a short game-OST excerpt) they disagree and the confidence is correspondingly low (0.48–0.49), so the planner treats them with caution. Tempo changed on two tracks (72.5 → 144.5 and 110 → 147): the first now has all four cues in agreement at the higher level; the second remains uncertain.
- Planner over 30 ordered pairs: 0 invariant violations; 8 pairs now reach rung 1 (downbeats trusted on both songs and tempos within 6 %), 22 rung 2.

Remaining limits: real-music ground truth is still missing (an annotated set of ~20 tracks would let us put a number on it); 4/4 only; a 4-bar anacrusis/pickup is not distinguished from a full bar start; very short clips (< 30 s) give few windows to vote over.

### 13.7 Bar finder ported from Mochy-Music (third iteration)
The owner plans to release the project as open source under **GPLv3**, which is compatible with Mochy-Music's GPL-3.0, so its bar finder was ported to C instead of re-inventing it: `core/bfl_bars.c/.h` (SPDX `GPL-3.0-only`, header credits realidkroo and the Mochy contributors, tag `mochy-8.4.0`, `CrossmixBars.kt`; the changes made here are listed in the header). The frame-level features it needs (kick and snare/hat band flux with log compression, RMS, bass share, centroid, chroma from 300 Hz up) are computed by `bfl_analysis.c` the same way Mochy's analyser does it (same STFT geometry, 22 050 Hz, 1024/256).
What it adds over the hand-made voting of 13.6:
- **Viterbi over the position in the bar** (four states, jump cost 8) instead of a single global phase: the bar count can re-synchronise after an odd bar, a break or a tempo change, `bar_beat` is exact, and `downbeat_phase` is now only the most common offset.
- **Chord change over two beats before vs two after**, much steadier than comparing a beat with the previous one.
- **Backbeat cue** with kick and snare/hat measured separately (kick on 1 and 3 against snare on 2 and 4), the cue that the broadband accent could not provide.
- **Sections**: bars where the sound clearly changes between the four bars before and after (`n_sections`, `section_bar`); the planner gives a bonus to hand-overs that start on a section bar.
Results: synthetic suite 8/8 (confidence 0.78–1.00; it is now lower and more informative on the hard cases), click tracks unchanged, planner invariants 30/30. On the eight real tracks the Viterbi count stays steady (share of beats on the dominant phase = 1.00 on five, 0.62–0.85 on the others), 4–10 section starts per track, and the phase agrees with the hand-made voting of 13.6 on five of the six tracks where both use the same beat level (the exceptions have the lowest confidence, 0.28–0.54). One track moved back to the 72 BPM beat level (Viet Nam) because the new score prefers it; both levels are defensible.
Licence consequences: the repository must be released under GPL-3.0 (a `LICENSE` file still has to be added), keep the Mochy credit in the headers and any user-facing notices, and not include Apple's resources (`TransitionStyles.json`, `DSPGraph.dspg`, binaries or header dumps), which stay local.

### 13.4 Constraint on where it can run
The library needs decoded PCM. That is available for local, DRM-free files (AVAssetReader with 22.05 kHz mono float output settings). For Apple Music items (FairPlay) Music's own player is the only decoder, so those pairs need either server analysis (E1), preview-clip analysis, or a tap (E4); until one of them works they stay on rung 4 with the verified transport tricks (variable overlap length via `MPCCrossFadeParameters`, animated sweep filter) but no beat information.

### 13.5 Next steps
1. Integrate into the tweak: decode local items on a background queue as soon as they enter the queue, run `bfl_analyze`, cache by item id, and call `bfl_plan_transition` when the next item is inserted; apply `fade_ms` through `MPCCrossFadeParameters`, `advance_ms` through `setAdvanceTimeForOverlappedPlayback:` and the filter curves through the real-trackID sweep (section 12.3).
2. Test on iOS 17 with local files (needs a few DRM-free songs imported into Music).
3. Hand-annotate about 20 real tracks to put a number on downbeat accuracy; detect 3/4 and half-bar pickups.

---

## 14. Engine v2: Beat This!, planner and seam playback (implemented, running on iOS 16)

Tested on iOS 16.3.1 (rootless) with a library of local DRM-free files. The tweak supports iOS 16 and 17 (`MPCSingleTrackAudioProcessor` exists on 16.3.1 although the iOS 16 headers lack it, so hooks are gated on class and selector at runtime). Apple Music (FairPlay) items are not handled yet.

### 14.1 Pieces
| Part | Files | What it does |
|---|---|---|
| Model | `automix-model/` package (`com.qn.beatfade.model`), `BFModel.m` | Beat This! final0 (CPJKU, MIT) as a compiled Core ML fp16 mlprogram, ~39 MB, installed under the jailbreak root in `/Library/Application Support/AutoMixBackport/` with a `version` file that is part of the cache key. Kept out of the tweak deb because it rarely changes. |
| Analysis | `BFAnalyzer.m`, `core/bf_mel.c`, `core/bf_beats.c`, `core/bf_song.c` | Decode to 22 050 Hz mono, log-mel exactly as Beat This! computes it (vDSP), 30 s chunks through the model, "minimal" postprocessing to beats and downbeats, plus a 20 ms level envelope. Cached per song. |
| Planner | `core/bf_plan.c` (port of `prototype/planner.py`) | Picks the style from the tempo ratio and computes all parameters from beats, downbeats and levels (14.3). |
| Seam | `BFSeam.m`, `core/bf_seam.c` | Renders only the stretch where the output differs from the two songs as written, 44.1 kHz stereo float, to a WAV file (14.4). |
| Playback | `BFTransition.m`, `BFEngine.m` | Plays the seam on a second AVPlayer in place of Music and hands back to Music's incoming item (14.5). |

On the 29-track local test set Beat This! reaches downbeat F 0.86 against 0.60 for the old `bfl_cli`.

### 14.2 Analysis on the device  [V on iOS 16]
- One 30 s chunk: CPU 10.3 s at utility QoS, 3.5 s at user-initiated; CPU + Neural Engine is the same as CPU (the ANE rejects the model); **GPU 0.48 s**.
- Only the first and last ~89 s of a song are analysed (`BF_WINDOW_CHUNKS`): a transition only uses the start of the incoming song and the end of the outgoing one.
- When Music opens, the whole local library is scanned: GPU while Music is in the foreground, CPU only for songs Music needs while in the background. Result: 23 songs in 84 s (~3.5 s per song), then 5 more in 19 s.
- The cache file starts with a 4-byte magic; the scan checks it, so files from the old format are analysed again.
- `jbroot()` must not be called from the constructor: at that point it deadlocks against dyld and the watchdog kills Music at launch. The model version is now read lazily.

### 14.3 Planner rules (approved by the owner in listening tests)
- Tempos folded to 86–172 BPM; incoming stretch factor f = tempoA / tempoB.
- **Beat-match** when the incoming is sped up ≤ 10 % or slowed down ≤ 7 % (slowing down is less tolerated; Ishizaki ISMIR 2009, Kim ISMIR 2020): the incoming intro is stretched to the outgoing tempo with AVFoundation spectral time-pitch, eases back to its own tempo over the last bars of the intro, the drop plays at its native tempo, bass swap at the drop.
- Otherwise **ring-out + reverb**, no tempo change: the incoming enters on an outgoing bar line with its bass cut, bass swap on the outgoing's last bar, the outgoing's last two bars go into a tempo-synced echo and a reverb.
- Overlap up to 30 s plus about 5 s of ring-out tail (35 s at most). No loudness matching between the songs.
- **The outgoing song recedes over the overlap** (2026-12-11): both bands of song A ramp to 0.45 (−7 dB, `OUT_RECEDE`) from the incoming's entry to A's last downbeat (ring-out) or to the end of A's music (beat-match); the echo send follows the same ramp. Before this, only A's highs dropped by 3 dB and the owner heard A as never fading. Measured against the old envelope on the Mac: the mix is up to 5 dB quieter around A's last downbeat (ring-out, ZIER → RRBC) and up to 4 dB before A stops (beat-match, XGDP → AJGX); identical before the overlap and after A has gone. Lowered to 0.35 (−9 dB) the same day, live and engine alike: the owner wanted A to recede a little faster through the overlap (−0.31 dB/s over a 16-bar overlap at 132 BPM, against −0.24 dB/s at 0.45).

### 14.4 Decoding  [V]
- **AVAssetReader decodes inside mediaserverd** ("RemakerServer", offline audio queues). Those queues briefly attach to the output device ("AQME Default-Output … running count now 1 → 0" in the mediaserverd log). In the log this happened exactly when Music moved from song A to song B, which is when the engine renders the next seam, and the owner heard a short stutter at that moment. It is the most likely cause; the replacement below has not been heard on the device yet.
- Replacement (2026-12-11): **ExtAudioFile in the Music process** (`BFDecode` in `BFAudio.m`). ExtAudioFileSeek is exact only without sample-rate conversion; with conversion (48 kHz file → 44.1 kHz client) it was off by 766–1491 frames. So a part of a file at another rate is read at the file's own rate with a margin of up to 0.1 s on each side and resampled with AudioConverter (max quality), then the margins are cut.
- Checked against the old decoder on the Mac (mp3 at 44.1 and 48 kHz, m4a): alignment lag 0 frames; 44.1 kHz files identical (−143 to −200 dB difference); 48 kHz files −20 to −31 dB difference, the different resampling filter; stereo → mono uses 0.7071·(L+R), the same as AVAssetReader. Beat This! on the new input: at most one beat moved by one 20 ms frame per song, downbeats the same or within 10 ms. The model is that sensitive even to a −143 dB change, so this is noise, not a decoder error.

### 14.5 Playing the seam in place of Music  [V on iOS 16]
- **Armed:** a second AVPlayer holds the seam file, prerolled. Music's outgoing item gets an audio mix that fades it out over 10 ms at seam.start; the incoming item gets a silent mix.
- **Start:** the seam player starts at the host time when Music's outgoing item reaches seam.start, computed from both timebases, so the two are sample-aligned. Music keeps playing underneath, muted.
- **Handoff:** in the last ≥ 6 s of the seam only the incoming song plays, at its own speed, so the player can hand back anywhere in that window. Music's incoming item is sought once; a second seek lands within about ±20 ms of its aim, but with a fixed lead of 0.30 s the first one landed 80–130 ms late every time. Only a miss over 150 ms is sought again (at most three times). The rest is absorbed by playing the seam up to 3 % faster or slower (up to 6 % when the seam has too little left) until the offset is under 10 ms, then a 150 ms crossfade to Music's item. The seek lead now starts at 0.19 s (0.30 s left it ~110 ms late) and is learned from every handoff.
- `setRate:time:atHostTime:` must get an explicit item time computed from the item's timebase. With `kCMTimeInvalid` it takes "now" and pins it to the future host time, a jump back: the first rate change made the offset worse (+108 → +199 ms). With explicit times: +0.0 and +0.1 ms after one change.
- The owner confirmed the handoff no longer stutters. One handoff crossed 129 ms off because 3 % did not fit in the time left; the 6 % limit is for that case.
- A seam that arrives while another transition is still playing waits and is armed when that one finishes, instead of being dropped.
- Music ends items at `forwardPlaybackEndTime`, 2–4 s before the end of the file; the planner treats that as the end of song A.

### 14.6 Open points
1. Listen on the device to the ExtAudioFile build: does the stutter when Music moves to song B go away (no "Remaker" lines in the mediaserverd log)? Read the offsets of the learned seek lead.
2. Listen to the receding outgoing on several pairs; `OUT_RECEDE` may need tuning.
3. When the outgoing stops dead, the incoming's pre-drop ease bars can leave a quiet gap of ~6 s.
4. ~~Apple Music (FairPlay) items~~ (see section 15). On iOS 17.1.1 the engine itself has not run yet, and whether Music's sandbox can load the model from the jailbreak root there is untested.

## 15. DRM (Apple Music) feasibility (iOS 17.1.1, 2026-12-10 and 2026-12-11)  [V = observed in the live log]

Question: can AutoMix work for FairPlay songs, whose PCM the tweak cannot read? Rule kept throughout: decrypted audio is only looked at in memory (levels); nothing is written to disk and no seam is pre-rendered.

### 15.1 Analysis from Apple's server (E1, X1)
- V Music's own catalog request, replayed with `include=audio-analysis,flexml-analysis&extend[audio-analysis]=fades,loudnessCurve`, returns HTTP 200 to iOS 17.1.1 (`AMBE1.m`; the request is copied from Music's `NSURLSession` traffic on `amp-api.music.apple.com/v1/catalog/<storefront>/`, headers never logged).
- `audio-analysis` holds `beats.beatsInMilliseconds`, `beats.barsInMilliseconds` (downbeats), `bpm` {beginning, main, ending, percentDeviation}, `loudnessCurve` (0.5 s steps), `fades` {fadeIn, fadeOut}, `vocalActivity` spans with strength, `key`, `energy`, `danceability`, `valence`, `acousticness`, `melodicness`, `loudness` {beginning, main, ending}. `flexml-analysis` holds `entryPoints` (tag "intro"), `exitPoints` (with `fadeToBlack`), visual tempo, arousal.
- V Coverage, config `e1Songs` (100 ids per request) over 204 Apple Music songs in a test library: 201 returned (2 ids gone from the catalog), all with `audio-analysis`, **183 (91 %) with beats and bars**. The 18 without beats are mostly small-label electronic (ENV, EnV Paladin/Juggernaut, DJ Striden, Ampyx, DM Galaxy…) plus 4 Vietnamese pop songs; they still have fades, loudness curve and vocal activity.
- Bars are regular: median 2.3 % of bars are not 4 beats long; 19 songs above 10 %, none above 30 %. 2 songs with beats have no `bpm` value.
- V Accuracy against Beat This! on the same master (Thịnh Suy – Một Đêm Say (X), 233.7 s on both sides; `tests/compare_apple_beats.py`): beats 429/416, **F 0.978** (±70 ms), Apple 18 ms earlier (median); downbeats 108/107, **F 0.986**, 16 ms earlier. One song only: the other test songs either have no beats on the server or the search found a different song. Searching by text is unreliable; look up by catalog id.
- Consequence: about 9 songs in 10 need no audio analysis on the device. The rest fall back to a beat-free seam driven by fades, loudness curve and Apple's exit points.

### 15.2 PCM from downloaded HLS (E4)
- V A tap on a `.movpkg` (HLS) download never runs: no prepare callback. The engine's own decode fails ("no audio track").
- Disassembly: `-[MPCSingleTrackAudioProcessor shouldAttachAudioTapToItem:]` always returns 1; the real gate is `-[MPCWhiskyController shouldAttachAudioTapToItem:]` (vocal attenuation), which logs "Not attaching tap [hls playback]" for HLS. `preferredAudioAssetTypeForSongWithTrait:isStartItem:supportsVocalAttenuation:` picks type 1 ("Vocal attenuation is active and item supports it") when Music wants a tap.

### 15.3 A second player on the same FairPlay asset (X2)
- V An `AVPlayer` built from Music's own `AVURLAsset` (`file .m4p`, protected 1) is ready in ~0.1 s, has no error, and its time advances at the set rate: it decrypts and plays. Heard on the device.
- At rate 0.94 with the Spectral algorithm the sound was distorted; at 1.0 it was clean. The time-stretch, not the decoding, caused it. Config `x2Algorithm` (Spectral, TimeDomain, Varispeed) is there to compare.
- At first the second player was a little louder than Music. Copying Music's item gain made them equal: `soundCheckVolumeNormalization` was 0 and `volumeAdjustment` 1.0 (Sound Check off), so the change was `loudnessInfo` ("media kind" = Music). Not isolated further.
- The hard handover (Music muted, second player started from a 10 Hz timer) stutters at both ends: the second player needs ~0.3 s after the seek, so it is 0.3 s behind at the end. A real seam must start the second player with `setRate:time:atHostTime:` and crossfade, as the PCM engine does.
- The first X2 build ignored Music's pause and skip, which made Music look broken; the second player now stops when Music pauses or changes song.
- Consequence: beat-matching DRM songs is feasible with a second player on Music's asset.

### 15.4 A tap on FairPlay items (X3)
- V Probe tap (levels only, in memory) attached with the real audio trackID, no asset type forced:

| Item | Tap runs | Level |
|---|---|---|
| stream, `https .m4p` | yes, 44.1 kHz, 2 ch, float32 | peak −1.5 dBFS, RMS −15 dBFS |
| download, `file .m4p` | yes | peak −11 to −17 dBFS |
| download, `file .movpkg` (HLS) | no prepare | — |

- The tap gets the decrypted audio, so echo, reverb and EQ are possible on `.m4p` items. No asset-type override is needed for them. In the test library most downloads are `.m4p`; `.movpkg` items keep fades, filter and the second player only.
- V Attaching the tap ~2.7 s into a playing item rebuilds the audio chain: one audible stutter. A real build must put the tap into Music's own mix before playback (the `setAudioMix:` path the local-file build uses).

### 15.5 What a DRM AutoMix can use

| Need | Source | Status |
|---|---|---|
| beats, downbeats | Apple `audio-analysis` | 91 % of songs, F ≈ 0.98 |
| fades, loudness, vocals, exit points | Apple `audio-analysis` / `flexml-analysis` | all songs |
| overlap length, volume ramps, sweep filter | Music's crossfade + `AVAudioMix` | verified (section 12) |
| tempo match | second `AVPlayer` on Music's asset | works; stretch quality and sync to do |
| echo, reverb | `MTAudioProcessingTap` | `.m4p` only |

### 15.6 Open points
1. Compare pitch algorithms at 0.94–1.06 for the second player.
2. Start the second player in sync (`setRate:time:atHostTime:`) and crossfade instead of a hard cut.
3. Check Apple's beats against Beat This! on more songs that exist on both sides (the 18 ms offset is from one song).
4. Look up the analysis by catalog id at play time (the store id is in `MediaLibrary.sqlitedb` and on the item) and cache it.

### 15.7 Apple's planner rules in the live planner (2026-12-11)  [V on the Mac, not yet heard on the device]

`bf_plan_apple_rules` (`core/bf_plan.c`) runs after `bf_plan_make` for live (catalog) pairs only; the local-file engine keeps the rules of 14.3. From §2.6, in order:
- Both songs must have 4 beats per bar (median over the bars around the overlap). Otherwise the pair gets Music's crossfade.
- Seam length (B's entry to A's stop) ≤ min(60 s, (song − 30 s) / 2) for both songs; a song under 60 s gets 2 s, so it gets Music's crossfade. The overlap loses bars to fit; fewer than 4 left gets Music's crossfade.
- A must not fade out (least-squares slope of the per-bar levels steeper than −1 dB/s) and its beats must be steady (no interval more than 31 ms from the median) over the whole overlap. Otherwise the overlap slides back bar by bar (at most 16 bars) to the latest place where both hold. Failing that, it takes the latest place with at least 4 steady bars and cuts the overlap to them. When nothing fits, the pair gets Music's crossfade.
- Each change or refusal is logged as `live: … Apple's rules: …`.

Measured on 113 cached catalog records (339 pairs, 3 per outgoing song): none refused; 207 unchanged; 132 moved earlier.
- 111 of the moves were for unsteady beats, 18 for a fade-out, 3 for both.
- Moves were 1–16 bars, most 1–8.
- The unsteady beats are in the songs' outros: ritardandos, loose endings, intervals 50–170 ms off.
- In the steady parts, Apple's beats stay within a few ms.

Not taken over:
- The 8-matching-bars rule: it is for beat-matched bar matching. In our ring-out the overlap length comes from B's intro, so B's drop lands on the bass swap.
- The 0.75 vocal penalty and the genre/musicality gates: there is no data for them, and there is only one candidate to rank.
- The tempo tolerance: Apple's 0.16 in log is about 17 %, between the Settings choices 15 % and 20 %.

---

### 15.8 Vocal clashes (2026-12-11)  [V on the Mac over saved catalog data, not yet heard on the device]
- Data: `vocalActivity` is a list of `{strength, startInMilliseconds, endInMilliseconds}`; strength is one of very-low, low, medium, high, very-high (5507 spans over 98 songs: 57 % very-low). 5 of 98 songs had no `vocalActivity`.
- Records now keep the spans of medium or stronger as `vocals` (joined when < 0.3 s apart), record version `v` = 2. Update fetches again the library songs whose record is older.
- `bf_plan_vocals` (our rule, after Apple's, switch "Avoid Vocal Clashes", on by default): the clash is the time where both songs sing over the overlap, each moment weighted by the quieter song's level in the live mix. It tries moving the whole overlap back 0–8 bars in A (still passing the fade-out and steady-beat rules) and making it 0–8 bars shorter (at least 4 bars), at a cost of 0.03 per second given up, and keeps the change only when the weighted clash drops by ≥ 0.5.
- Shorter overlap means B comes in later; when B had a quiet intro, its drop then comes a few bars after the bass swap instead of on it.
- Test over 161 consecutive pairs of the saved X1 data (beats, loudness and vocals from Apple): 34 pairs sang together, 25 were changed: 13 to under 1 s of shared singing, the rest cut by half or more (e.g. 22.6 s -> 6.0 s). Of the 9 left, 5 shared under 2 s under the fades; the other 4 (2.3–5.4 s) found no place clearly better.
- Apple's own planner only lowers a candidate's score (× 0.75) when B starts with a strong vocal (§2.6); it does not look at A's vocals.

## Appendix A — Where the evidence lives (local, not in git)

| What | Path |
|---|---|
| iOS 26.1 DSC (23B85, iPhone16,1) | `<resources>/ios26.1-dsc/23B85__iPhone16,1/` |
| Extracted iOS 26.1 dylibs (SonicKit*, MediaPlaybackCore, MusicKitPlaybackSupport, AVFCore) | `<resources>/ios26.1-extracted/` |
| iOS 26.1 rootfs resources (`DSPGraph.dspg`, `TransitionStyles.json`, …) | `<resources>/ios26.1-fs/23B85__iPhone16,1/System/Library/PrivateFrameworks/_SonicKit_MusicKit_Packages.framework/` |
| iOS 17.1.1 extracted MediaPlaybackCore / MediaFoundation | `<resources>/ios17.1.1-extracted/` |
| Class-dumps (AVFCore 16.3/17.1.1/18.6.2/26, MediaPlaybackCore 17.1.1) and string dumps | `notes/headers/`, `notes/dumps/` in this repo folder (git-ignored) |

## Appendix B — Reproduce key findings

```bash
cd <resources>/ios26.1-dsc/23B85__iPhone16,1
ipsw dyld str dyld_shared_cache_arm64e "beatMatchedFilteredCrossFade"      # finds _SonicKit_MusicKit(_Packages)
ipsw dyld info dyld_shared_cache_arm64e --dylibs | grep -i sonic
ipsw dyld extract dyld_shared_cache_arm64e _SonicKit_MusicKit_Packages -o OUT --objc --slide
ipsw class-dump dyld_shared_cache_arm64e AVFCore --headers -o OUT          # AVAudioMixProcessingEffect*

# resources from the rootfs DMG (remote partial extract)
ipsw extract --remote --files --pattern '.*SonicKit.*' --device iPhone16,1 -o OUT <iPhone16,1_26.1_23B85_Restore.ipsw URL>

# iOS 17.1.1: tap / crossfade / asset-type override
cd <resources>/ios17.1.1-dsc/21B91__iPhone16,1
ipsw dyld disass dyld_shared_cache_arm64e --symbol "-[MPCAudioAssetTypeSelector preferredAudioAssetTypeForSongWithTrait:isStartItem:supportsVocalAttenuation:]"
```

## Appendix C — Key symbols and strings

- iOS 26: `TransitionPlannerDSPGraphFactory`, `SmartTransitionRenderer`, `SmartTransitionsDSPGraphDataProvider`, `MusicKitTransitionInfoElement`, `BeatStabilityMap`, `VocalActivityMap`, `TempoRelationship`, `TimeSignatureCompatibility`, `SongStructure{Beat,Downbeat,SectionBoundary,SegmentBoundary}Event`, `[ALC] - Transition Generation Complete`, `OverrideSupportsSmartTransitions`, `+[AVAudioMixProcessingEffect processingEffectWithDSPGraphText:properties:parameterSchedule:identifier:]`.
- iOS 17.1.1: `-[AVQueuePlayer canOverlapPlaybackFromPlayerItem:toPlayerItem:]`, `-[AVPlayerItem setAdvanceTimeForOverlappedPlayback:]`, `AVAudioMixSweepFilterEffectParameters`, `MPCSingleTrackAudioProcessor`, `MPCProcessAudioTap`, `MPCAudioAssetTypeSelector`, `CrossFadePlayerItemTransition`, `MFCrossFadeParameters`.
