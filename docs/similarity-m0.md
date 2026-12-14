# M0: choosing a similarity algorithm

Status: in progress. The harness, a small pilot and a blind listening test are
built. No algorithm has been chosen: the pilot corpus is too small, and nobody
has taken the listening test yet.

Punks is becoming a headless search engine for local samples, with the browser
on top ([roadmap](roadmap.md)). M0 answers one question before any index or CLI is built: which
representation finds sounds a producer would call similar?

## What prior work establishes

**Pampalk, Herrera & Goto 2008** ([PDF](https://staff.aist.go.jp/m.goto/PAPER/IEEETASLP200802pampalk.pdf))
is the closest published match to this problem: similarity *within* one drum
class, checked against 144 listeners.

- Comparing time-aligned auditory images (a Bark-scaled dB spectrogram)
  correlated 0.93 with listeners on average. The MPEG-7 timbre descriptors
  (attack time, temporal centroid, spectral centroid) managed 0.61 with the
  standard's weights and 0.76 with tuned ones.
- Simplifications were nearly free: Bark, mel and plain log frequency performed
  alike, and spectral masking made results worse.
- Bass drums were the exception. They did better using only the first 250 ms,
  which the authors read as the long quiet tail being over-counted.
- Ranking parameter settings by instrument-class agreement tracked ranking them
  by listening test, provided same-class samples from the same CD were hidden.
  The authors caution that class labels cannot judge similarity *within* a class.
- Limits: dry acoustic drums, 311 samples, 66 rated pairs. No electronic or
  processed drums.

**Mehrabi et al. 2018** ([arXiv 1802.05178](https://arxiv.org/abs/1802.05178))
tested the same model on vocal imitations of drums. It fitted listener ratings
better than MFCC statistics, and a convolutional auto-encoder trained on about
39k sounds beat both. They conclude that temporal detail matters more than
spectral resolution. Learned features can win, but this one was trained for the
task.

**CLAP-style embeddings.** A [2026 preprint](https://arxiv.org/html/2601.19109v1)
reports good human agreement for CLAP on drums, but using 5-second excerpts of
MIDI-rendered tracks. No evaluation on one-shots turned up in this search, so
CLAP stays a candidate to measure rather than a default.

**Retrieval from a mix.** Kim & Nam
([AES 2020](https://www.aes.org/e-lib/browse.cfm?elib=20927)) train a shared
embedding for mixed and isolated drums. Only the abstract was available here.
Relevant to M3.

## The harness

`crates/punks-bench` is research code and not part of the product. Candidates are
private to it; only the winner gets promoted. It runs two tasks:

1. **Known item.** Degrade a library sample 14 ways (gain, padding, bandwidth,
   trimming, pitch, EQ, compression, clipping, reverb, layering, a synthetic
   musical bed) and check whether the original ranks first. Ties count against
   the method.
2. **Class agreement.** Precision@5 on instrument labels with Pampalk's pack
   filter, shown next to the chance level.

It also reports extraction time, single-threaded query time and index size. A
corpus is a manifest built from folders named on the command line. Sounds shorter
than 50 ms or longer than 4 s are left out by default. `--holdout` reserves whole
packs, so near-identical siblings cannot leak between tuning and final
evaluation.

```sh
# Each --root is one pack. --library treats every subfolder as a pack.
cargo run --release -p punks-bench -- corpus --library ~/Samples --holdout 0.3
cargo run --release -p punks-bench -- run
```

Output goes to `target/bench/`, which git ignores because manifests hold local
paths.

| candidate | idea |
|---|---|
| `punks-today` | RMS, peak, zero crossings, duration: what the library stores now |
| `mpeg7` | attack time, temporal centroid, spectral centroid |
| `mfcc-stats` | mean and deviation of 13 MFCCs and deltas |
| `pampalk-image` | the 2008 paper's best-on-average model; `-floor50` raises its silence floor |
| `grid-256` | onset-anchored mel image in 8 log-spaced time slices x 32 bands; `-floor40` and `-centered` are ablations |
| `blend-2` | `grid-floor40` and `mfcc-stats` distances added, equally weighted |
| `blend-3` | the same plus `pampalk-floor50` |
| `hybrid` | `grid-floor40` shortlist of 50, re-ranked by `pampalk-floor50` |
| `hybrid-blend` | the same shortlist, re-ranked by `blend-3` |

To add a candidate, implement `Method` in
[`methods.rs`](../crates/punks-bench/src/methods.rs) and list it in `all()`. To
add a kind of degraded query, append to `ALL` in
[`transforms.rs`](../crates/punks-bench/src/transforms.rs). Results are only
comparable between runs that used the same corpus and the same transforms.

### The listening test

`listen` writes a self-contained page. Each trial plays a reference and two
library sounds, level-matched, and asks which is closer. Trials are drawn where
the leading methods choose different nearest neighbours, so every answer favours
one over another. The page holds no file names or methods; those are in
`key.json`. One trial in ten returns with its options swapped, to measure how
consistent the listener is.

```sh
cargo run --release -p punks-bench -- listen --triplets 40
open target/bench/listen/listen.html
cargo run --release -p punks-bench -- score \
  --key target/bench/listen/key.json --ratings ratings.json
```

`score` accepts several `--ratings` files and reports how often each method
agrees with the listeners. Rebuilding the test overwrites `key.json`, and old
ratings are then rejected.

## Pilot results (2026-12-13, Apple M1)

226 sounds from five local sources: 25 kicks, 36 other labelled sounds, and 165
unlabelled ones acting as distractors. Chance is 0.4% for hit@1 and 17% for class
P@5.

A first run used 302 sounds, 93 of them "kicks". 63 of those turned out to be
1-46 ms factory clicks meant for layering, so clips under 50 ms are now excluded
and the run was repeated. The ranking of methods barely moved; scores rose for
all of them.

| method | hit@1 % (95% CI) | hit@10 % | class P@5 % | extract ms | query ms | bytes/sample |
|---|---|---|---|---|---|---|
| punks-today | 34.2 (32.0-36.3) | 61.9 | 40 | 0.07 | 0.001 | 16 |
| mpeg7 | 40.6 (38.9-42.4) | 73.2 | 37 | 1.05 | 0.001 | 12 |
| mfcc-stats | 72.3 (70.7-73.9) | 81.4 | 22 | 0.53 | 0.008 | 312 |
| pampalk-image | 64.6 (63.2-65.9) | 80.9 | 35 | 0.72 | 9.3 | 19116 |
| pampalk-floor50 | 79.0 (77.7-80.2) | 90.5 | 32 | 0.75 | 9.2 | 19116 |
| grid-256 | 72.3 (70.9-73.7) | 87.8 | 50 | 2.05 | 0.032 | 1024 |
| grid-floor40 | 82.5 (80.9-84.0) | 95.1 | 47 | 2.04 | 0.033 | 1024 |
| grid-centered | 74.9 (73.5-76.3) | 88.7 | 40 | 2.03 | 0.032 | 1024 |
| blend-2 | 82.3 (80.8-83.9) | 92.9 | 32 | 2.56 | 0.073 | 1336 |
| blend-3 | 86.4 (84.7-88.0) | 95.7 | 35 | 3.41 | 9.3 | 20452 |
| hybrid | 79.1 (77.9-80.4) | 91.4 | 38 | 2.79 | 1.43 | 20140 |
| hybrid-blend | 86.2 (84.6-87.8) | 95.4 | 38 | 5.36 | 1.48 | 21476 |

Where the leaders differ, hit@1 %:

| | mfcc-stats | pampalk-floor50 | grid-floor40 | blend-3 |
|---|---|---|---|---|
| lofi-16k | 76 | 96 | 69 | 93 |
| half-tail | 89 | 49 | 87 | 85 |
| pitch+2 | 99 | 64 | 99 | 97 |
| pitch-5 | 38 | 39 | 71 | 69 |
| eq-tilt | 100 | 96 | 91 | 100 |
| compress | 99 | 72 | 93 | 96 |
| clip+18dB | 72 | 24 | 70 | 77 |
| reverb | 49 | 98 | 99 | 81 |
| layer-9dB | 64 | 83 | 69 | 81 |
| bed+6dB | 24 | 100 | 69 | 79 |
| bed+0dB | 8 | 92 | 43 | 54 |

### What this supports

- **The silence floor is the biggest single lever found.** Ignoring content more
  than 40-50 dB down gained 10 points for the grid and 14 for the Pampalk image.
  The paper does not state its floor. It fits their finding that quiet bass-drum
  tails are over-counted.
- **Today's stored metrics cannot support similarity search.**
- **The methods are complementary.** The fine-grained image holds up when
  something else is playing. The grid holds up when the sample itself was edited.
  MFCCs ignore EQ and compression but fail under noise. An untuned, equal blend
  of all three beats each of them on average, though not the image alone under a
  loud bed.
- **A cheap shortlist loses almost nothing.** Re-ranking 50 grid candidates with
  the blend scored 86.2 against 86.4 for blending the whole library. With only
  226 sounds, 50 is a large share, so this needs rechecking at scale.
- **Exact search is enough for the first stage.** Scanning 100,000 x 256 floats
  took 14-22 ms with a plain loop and 2-4 ms with a vectorizable one, in about
  98 MiB. The Pampalk image costs about 40 us per comparison, or roughly 4 s for
  100,000, so it is only viable as a re-ranker. At 19 KB per sample it would also
  need about 1.9 GB for that library, so it must be shrunk or recomputed from the
  file for the shortlist.

### What this does not support

- **Picking a winner.** The average depends on an arbitrary mix of transforms, and
  both floors were chosen on largely the same sounds they were scored on. The
  blend weights were not tuned.
- **Any claim about musical similarity.** Known-item retrieval measures
  robustness. No one has listened to the results.
- **The class P@5 column.** Only kick, bass and snare qualified, with 25, 7 and 7
  samples.
- **Queries from real songs.** The bed is synthetic and the query is cut exactly.

## Next

1. **A real corpus**: several thousand one-shots from many packs, with a holdout
   frozen before tuning. Public candidates on Zenodo:

   | dataset | size | useful for | caveats |
   |---|---|---|---|
   | [Drum and Percussion Kits](https://zenodo.org/records/3994999) `sample_swap_kits.tar` | 774 MB | many kits, so real pack labels | CC BY 4.0 per Zenodo; collected from another site |
   | [Freesound One-Shot Percussive Sounds](https://zenodo.org/records/4687854) | 113 MB + 60 MB metadata | 10,254 sounds | resampled to 16 kHz and cut or padded to 1 s, so no top octave or long tails; licences vary per sound |
   | [29k Samples Drums](https://zenodo.org/records/4958592) | 942 MB | near-duplicate stress test | one drum kit through eight microphones; CC BY 4.0 |

   A producer's own library is better than any of these, if one is available.
2. **Tune on the development split**: floor, blend weights, time weighting,
   shortlist size, and a smaller version of the fine image.
3. **Add CLAP** as a measured candidate, including its model size and CPU cost.
4. **Blind listening** with several raters, on the larger corpus. 40 triplets
   separate methods only coarsely (roughly +/-15 points); aim for 150 or more in
   total. This decides M0.

M0 is done when one method beats `mfcc-stats` on the holdout, wins or ties the
blind triplets, and needs no more than a few ms of CPU per sample.

## Consequences for M1

- Punks cannot decode AIFF: all 20 `.aif` files in the pilot folders failed. One
  WAV also failed, on a float-format header check. A search engine silently
  missing part of a library is worse than a browser doing so.
- `audio_analysis` already has a `blob_value` column and pipeline versioning, so
  storing a 1 KB vector per asset needs no new migration mechanism.
- The filename parser misses plurals ("kicks"), which matters for `--type`.
- The grid's dimensions keep their meaning (time slice x band), so "match the
  attack, ignore the tail" can be a weight vector at query time without
  reindexing.
- [Earlier Punks planning](research/linda/README.md) put analysis in a
  separate library, Linda, with similarity as its last phase. This pivot makes
  similarity the core, so that split needs revisiting. The candidates here take only PCM, which keeps either
  option open.
