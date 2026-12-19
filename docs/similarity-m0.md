# M0: choosing a similarity algorithm

Status: in progress. The harness has been [audited](similarity-benchmark-audit.md),
rebuilt and run on a real production library. One person has rated ten references.
That is enough to pick [provisional methods](#provisional-choice) for `punks-cli`, and
not enough to finish M0. The [research plan](https://github.com/Carnival-Science/Linda/blob/main/docs/research-plan.md) states
the decision rule.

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

`crates/punks-bench` is research code and not part of the product. It runs each
production task separately, because they turn out to have different winners:

| task | command |
|---|---|
| Find an edited or processed sample | `run` |
| Find a sample that has music around it | `run` |
| Match only the attack, or only the tail | `run` |
| Find a substitute when the original is missing | `rate` and `listen`, by ear. `run` adds a same-instrument proxy |
| Throughput, latency, size, shortlist loss | `scale` |

```powershell
# Every subfolder is a pack. This also reserves a quarter of the samples.
cargo run --release -p punks-bench -- corpus --library C:/path/to/samples
cargo run --release -p punks-bench -- run
cargo run --release -p punks-bench -- run --limit 4000 --systems all
cargo run --release -p punks-bench -- run --category transient
cargo run --release -p punks-bench -- scale --limit 25000
```

Output goes to `target/bench/`, which git ignores. The manifest there holds local
paths and `corpus.pcm` holds decoded audio, about 100 KB a sample. Printed reports
contain only totals.

- **Corpus.** Sounds up to 4 s, by the length of their sounding part. Under 50 ms
  they count as *transients* and are scored apart. Near copies are found by
  waveform and treated as one sound.
- **Split.** Whole packs are reserved. A corpus file is never overwritten, and
  `--split holdout` needs `--open-holdout REASON`, which is logged.
- **Queries.** 13 kinds of damage, each mild, moderate and severe with random
  amounts seeded by the sample, plus level and padding as sanity checks.
- **Intervals** come from resampling whole packs.

| system | idea |
|---|---|
| `punks-today` | RMS, peak, zero crossings, duration: what the library stores now |
| `mpeg7` | attack time, temporal centroid, spectral centroid |
| `mfcc-stats` | mean and deviation of 13 MFCCs and deltas |
| `image-floor50` | the 2008 paper's auditory image, ignoring levels 50 dB down |
| `image-lite` | the same with half the bands, a quarter of the frames and one byte a value |
| `grid-floor40` | onset-anchored mel image in 8 log-spaced time slices x 32 bands |
| `blend-2` | grid and MFCC distances added, equally weighted |
| `blend-3` | the same plus the image |
| `blend-lite` | the same three, with the compact image and a one-byte grid |
| `grid+image-lite` | the last without MFCCs; what `punks-cli` uses |
| `hybrid-50`, `hybrid-200` | `blend-3` over a cheap shortlist of that size |

`--systems all` adds studies of one parameter. To add a candidate, implement
`Method` in [`methods.rs`](../crates/punks-bench/src/methods.rs) and name a system
in [`engine.rs`](../crates/punks-bench/src/engine.rs).

## Results on a production library (2026-12-14)

Windows 10, Ryzen 5 7600X, samples on a hard disk. 91,000 audio files gave 61,794
distinct sounds: 44,088 for development in 68 packs, 16,967 reserved in 37 packs,
and 739 withheld from development because a reserved pack holds a near copy. The
holdout was opened [once](#holdout-check), after the methods were frozen.

Main run: 600 one-shot queries x 41 conditions against 12,407 development sounds,
at most 600 from any pack. One folder alone holds 22,377.

| system | edited or processed, hit@1 % | in music, hit@1 % | same instrument in top 5 % | query ms | bytes/sample |
|---|---|---|---|---|---|
| punks-today | 22.2 (20.9-23.5) | 9.4 (8.1-10.8) | 35 | 0.4 | 16 |
| mpeg7 | 22.7 (21.6-23.9) | 7.7 (6.8-8.8) | 36 | 0.4 | 12 |
| mfcc-stats | 74.0 (72.6-75.3) | 21.0 (18.4-23.8) | 41 | 0.9 | 312 |
| image-floor50 | 71.7 (70.1-73.2) | **69.3 (66.1-72.6)** | 47 | 335 | 22545 |
| image-lite | 69.4 (67.6-71.1) | 61.7 (58.4-65.2) | 47 | 16 | 720 |
| grid-floor40 | 72.3 (70.8-73.8) | 51.8 (49.4-54.2) | 51 | 1.5 | 1024 |
| blend-2 | 80.9 (79.5-82.3) | 45.4 (42.4-48.3) | 54 | 1.9 | 1336 |
| blend-3 | **81.4 (80.1-82.7)** | 59.1 (55.2-62.8) | 53 | 338 | 23881 |
| grid+image-lite | 74.4 (72.8-76.0) | 61.0 (58.0-64.0) | 50 | 17 | 976 |
| blend-lite | 80.8 (79.4-82.1) | 56.3 (52.5-60.0) | 54 | 18 | 1288 |
| hybrid-50 | 77.9 (76.6-79.2) | 55.4 (52.2-58.6) | 51 | 2 | 23881 |
| hybrid-200 | 81.3 (80.0-82.6) | 57.9 (54.1-61.5) | 53 | 5 | 23881 |

Chance is 0.008% for hit@1 and 10% for the same-instrument column. Query times are
single-threaded over the 12,407 sounds. Paired against `blend-3` on processed
sounds, `blend-lite` trails by 0.6 points (0.4-0.8) and `blend-2` by 0.5 (0.0-1.0).

Where they differ, hit@1 %, mild / moderate / severe:

| | mfcc-stats | image-floor50 | grid-floor40 | blend-lite |
|---|---|---|---|---|
| cut tail | 84 / 62 / 32 | 86 / 56 / 24 | 97 / 76 / 37 | 94 / 73 / 30 |
| pitch | 99 / 76 / 16 | 91 / 42 / 7 | 99 / 83 / 21 | 99 / 91 / 29 |
| compress | 99 / 98 / 88 | 94 / 57 / 26 | 97 / 76 / 39 | 100 / 96 / 68 |
| clip | 91 / 71 / 41 | 80 / 31 / 4 | 94 / 66 / 19 | 96 / 78 / 22 |
| reverb | 67 / 44 / 16 | 98 / 90 / 62 | 99 / 91 / 69 | 85 / 75 / 54 |
| layer | 59 / 49 / 38 | 87 / 75 / 48 | 74 / 51 / 22 | 86 / 71 / 44 |
| in music | 28 / 17 / 10 | 88 / 72 / 45 | 84 / 49 / 20 | 79 / 58 / 32 |
| in music, loose cut | 28 / 9 / 3 | 86 / 60 / 27 | 74 / 12 / 2 | 76 / 33 / 9 |
| separated | 58 / 29 / 8 | 99 / 92 / 55 | 99 / 93 / 33 | 96 / 84 / 41 |

### What this supports

- **There is no single winner.** Blends lead on edited and processed sounds. The
  auditory image alone leads by 10 points (8-12) once there is music around the
  sound, because MFCCs fail there and pull a blend down. Searching with a clean
  sample and with a clip from a song should use different comparisons.
- **The detailed image does not need 20 KB.** Inside a blend, 720 bytes do the same
  job to within a point. On its own, for music, the small version costs 8 points.
  Storing levels as bytes instead of floats costs nothing measurable.
- **The silence floor holds up.** It was chosen on the pilot's sounds, so this is an
  independent check on 4,000 sounds. Ignoring quiet content gains 5 points for the
  grid and 7 for the image on processed sounds, and 16 and 35 in music.
- **"This attack, any tail" works as a weighting.** With one sound's attack grafted
  onto another's body, the grid finds the attack's source in the top ten 11% of the
  time when comparing everything, and 75% when comparing only the attack slices.
  For the tail it is 19% and 68%. Nothing needs reindexing.
- **Separating first helps, if it works.** At moderate strength the grid goes from
  49% in music to 93% after simulated separation.
- **Transients need their own answer.** For sounds under 50 ms, `grid+image-lite`
  leads at 64.8% against 61.1% for `blend-lite`. MFCC statistics cover a whole clip,
  so a little reverb after a click defeats them completely.
- **What Punks stores today cannot support similarity search**, at any size.

### Corrections to the pilot

- **50 candidates chosen by the grid are too few.** That lost 0.2 points among 226
  sounds and loses 3.5 among 12,407. 200 candidates chosen by `blend-2` lose 0.1 on
  processed sounds.
- **The grid is no better than MFCCs on processed sounds.** The pilot had it 10
  points ahead. Here, with a wider range of damage, it is 2 behind. Its advantage is
  in music and reverb.

### Cost

From `scale`, on 25,000 development sounds:

| shortlist by | 50 | 200 | 1000 |
|---|---|---|---|
| mfcc-stats | 40 / 35 / 20 | 56 / 53 / 35 | 79 / 77 / 62 |
| grid-floor40 | 69 / 61 / 51 | 90 / 85 / 79 | 98 / 98 / 97 |
| image-lite | 56 / 53 / 44 | 82 / 75 / 68 | 96 / 94 / 89 |
| blend-2 | 94 / 91 / 87 | 100 / 98 / 97 | 100 / 100 / 100 |

*Share of `blend-3`'s top ten that the shortlist keeps, %: clean / processed / in
music.*

- **Exact search is enough.** A flat scan of 256 numbers takes 2.3 ms for 100,000
  sounds and 6.6 ms for 250,000, on one thread. No vector database is needed.
- **`blend-lite` may not need a shortlist.** It takes 18 ms for 12,407 sounds, which
  scales to about 150 ms for 100,000, on one thread with no tuning.
- **Store the detail, do not recompute it.** Decoding 200 shortlisted files took 1.7
  to 4.1 s from the hard disk the first time and 0.2 s once cached.
- **Decoding dominates indexing.** From a hard disk, 68 files/s were decoded on all
  cores. Computing all the features runs at about 1,500 samples/s.

### What this does not support

- **Any claim that results sound similar.** That needs [listening](#first-listening-session).
- **Other people's libraries.** This is one producer's. The labels come from names.
- **Real separators.** Separation was simulated.

## First listening session

2026-12-14. One producer rated 188 sounds against ten references, one per instrument,
without knowing which system chose what. They stopped before the first repeat, so how
consistent the ratings are is unknown.

| system | a viable substitute in the top 5 % | mean rating (0-4) |
|---|---|---|
| image-floor50 | 90 (70-100) | 2.76 |
| grid-floor40 | 80 (50-100) | 2.72 |
| blend-lite | 80 (50-100) | 2.46 |
| *two random sounds of the same instrument* | - | 1.85 |
| mfcc-stats | 60 (30-90) | 1.60 |

Ten references cannot rank systems this way. Every rating can be used, though, by
asking how often a system puts two rated sounds in the listener's order (`agree`).
This also judges systems that were not in the test:

| system | same order as the listener % | against the best |
|---|---|---|
| image-floor50 | 73 (64 to 82) | 0 (-8 to 8) |
| image-lite | 73 (64 to 81) | -1 (-8 to 6) |
| **grid+image-lite** | 72 (64 to 79) | -2 (-6 to 2) |
| grid-floor40 | 71 (63 to 79) | -2 (-5 to 1) |
| mpeg7 | 64 (58 to 71) | -9 (-16 to -2) |
| blend-3 | 63 (55 to 70) | -10 (-21 to -1) |
| blend-lite | 62 (54 to 70) | -11 (-21 to -3) |
| blend-2 | 56 (49 to 62) | -18 (-28 to -8) |
| mfcc-stats | 31 (22 to 39) | -43 (-58 to -27) |

- **MFCC statistics hurt.** They are the best single method against EQ and
  compression, and the worst match for this listener. `blend-lite`
  and `blend-2` are 10 and 15 points behind the same blends without them. This is the case the research plan warned
  of: robustness is not similarity.
- **31% overstates it.** Below 50% is partly an effect of the test. A sound that only
  MFCC chose tends to be a bad one, so in this pool a small MFCC distance goes with a
  low rating. The comparisons between the other systems suffer less, because they
  chose many of the same sounds.
- **The image and grid families cannot be told apart** on this evidence.
- **Vocals failed.** Nothing any method returned for the vocal reference was usable.
  Vocal similarity needs [its own research](https://github.com/Carnival-Science/Linda/blob/main/docs/research-plan.md#profiles).
- Results vary a lot by instrument, with one reference each. That says nothing yet.

### Provisional choice

| `punks-cli` method | system | why |
|---|---|---|
| `compact` (default) | `grid+image-lite` | As close to the listener as anything measured, about 1 KB, and the only family that can match an attack or tail alone |
| `auditory` | `image-floor50`, one byte a value | Best with music around the sound |

This replaces `blend-lite`, which looked best before anyone listened. It costs 7 points
on edited and processed sounds (74% against 81%) and gains 5 in music (61% against
56%). Both are experimental profiles in [Linda](https://github.com/Carnival-Science/Linda/blob/main/docs/README.md), and either can
be replaced without touching the rest of Punks.

On the whole 91,000-file library, `punks-cli index` took 20 minutes the first time and
1 to 3 seconds after that. 62,562 distinct sounds can be searched, 26,740 files were
left out as longer than 4 s, and 85 could not be decoded, down from 539 before AIFF
and ADPCM support. The search file is 502 MB: 61 of compact data, 353 of auditory images at an
average 5.6 KB each, and 88 of file identities and partly filled database pages. Only
the compact data is needed unless `--method auditory` is used. One search, including starting the program and reading the index, takes about
0.4 s with `compact` and 0.8 s with `auditory`.

### Holdout check

2026-12-14. The two methods `punks-cli` uses were frozen at `cfa4d95` and then run once
on the reserved packs: 600 queries against 7,951 sounds from 37 packs that nothing was
tuned on. Three comparison systems ran alongside.

| system | processed, hit@1 % | development | in music, hit@1 % | development |
|---|---|---|---|---|
| **grid+image-lite** (`compact`) | 77.3 (75.7-78.9) | 74.4 | 62.6 (59.9-65.4) | 61.0 |
| **image-u8** (`auditory`) | 74.4 (72.7-76.1) | 71.7 | 71.4 (67.8-74.8) | 69.3 |
| grid-u8 | 75.2 (73.7-76.7) | 72.3 | 54.4 (52.4-56.5) | 51.8 |
| blend-lite | 83.0 (81.4-84.5) | 80.8 | 59.4 (55.9-63.2) | 56.3 |
| mfcc-stats | 75.6 (74.0-77.2) | 74.0 | 23.1 (19.6-27.1) | 21.0 |

- **The results hold on unseen packs**, in the same order for both tasks. The slightly
  higher numbers probably come from a smaller library to confuse the query with, not
  from better methods.
- **`auditory` is confirmed for sounds in music**, 8.8 points (7.3-10.3) ahead of
  `compact`.
- **`compact` is not safe yet under the decision rule.** It trails `blend-lite` by 5.7
  points (5.1-6.2) on processed sounds, and the rule allows 5. That only counts if the
  two tie in listening. So far they do not: `blend-lite` ordered sounds like the
  listener 62% of the time against 72%, from ten references. More listening decides.
- **This says nothing about similarity**, like every `run`.

The holdout has now been seen. Looking again after tuning would be a weaker test, so
the next look should wait for the final choice.

## The listening tests

`rate` is the one that decides. It plays a reference and what each system would
return without it, and asks whether each sound could be used instead, from 0
(unrelated) to 4 (extremely close). Two random sounds of the same instrument are
mixed in as a floor. Systems are never named. `listen` asks which of two sounds is
closer, where the systems disagree.

```powershell
cargo run --release -p punks-bench -- rate --references 60
cargo run --release -p punks-bench -- score --key target/bench/rate/key.json --ratings ratings.json
cargo run --release -p punks-bench -- agree --key target/bench/rate/key.json --ratings ratings.json
```

`rate` writes `target/bench/rate/rate.html`, a page that works offline. Progress is
saved, the first ten references cover ten instruments, and stopping early still
gives usable ratings. Both pages contain audio from the library, so do not publish
them. Rebuilding a test makes earlier ratings invalid.

## Next

1. **Use it.** Search with `punks-cli` during real work and keep the good and bad
   results as cases.
2. **Continue the `rate` test**: 60 references, two or more people, with
   `grid+image-lite` among the systems.
3. **Tune on the development split** after that: the balance of grid and image, and a
   compact image that keeps more of the full one's strength in music.
4. **Measure CLAP** as a baseline. It needs a Python environment and a model
   download.
5. **Open the holdout again** only for the final choice.
