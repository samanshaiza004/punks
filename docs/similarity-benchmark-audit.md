# Audit of the M0 similarity benchmark

Date: 2026-12-13. Subject: `crates/punks-bench` as first committed in `5dafc2d`,
and the MacBook pilot it produced. The fixes are in the current harness, described
in [`similarity-m0.md`](similarity-m0.md).

The pilot's code did what it said. Its problems were in what it measured and how
certain it claimed to be.

## Findings

| # | Finding | Effect on the pilot | Now |
|---|---|---|---|
| 1 | **Near copies could cross the split.** Packs were kept whole, but packs share recordings with each other, renamed, trimmed or re-encoded. Only byte-identical PCM was caught | A holdout would have leaked. None had been used yet | Near copies are found by waveform and grouped. A development sound that copies a reserved one is withheld |
| 2 | **Near copies were wrong answers.** Returning a re-export of the right sample counted as a miss | Scores too low, unevenly between methods | Any member of the group is a right answer |
| 3 | **Intervals were too narrow.** They resampled queries as if sounds from one pack were independent | "86.4 (84.7-88.0)" from five sources claims far too much | Whole packs are resampled, and the number of packs is printed |
| 4 | **Methods were compared by overlapping intervals**, though they answered the same queries | Real differences could look like noise | Paired differences against the best system |
| 5 | **Each transform had one fixed strength**, and all were averaged into one number | The winner depended on an arbitrary mix | Random strengths in mild, moderate and severe ranges, reported apart |
| 6 | **The musical background was synthetic** and the query was cut exactly | Said little about sounds lifted from songs | Real music from other packs, loose cuts, and simulated separation |
| 7 | **Robustness stood in for similarity.** Nothing tested the case where the original is missing | The central product promise was untested | A blind rating test without the original, plus a same-instrument proxy |
| 8 | **Clicks under 50 ms were dropped** | A useful category vanished | Indexed always, and scored apart |
| 9 | **Random draws depended on list position**, so adding one sample changed every query | Runs on different corpora were not comparable | Draws are seeded by the sample's content |
| 10 | **Nothing protected the holdout** from being redrawn or read repeatedly | - | A corpus file is never overwritten, and opening the holdout needs a reason, which is logged |
| 11 | **Skipped files were only counted in passing** | AIFF failures were easy to miss | A table by format and by decoder error |
| 12 | **Everything was held in memory**, and the listening test compared all pairs | Could not run on a real library | Audio streams from a disk cache. Features are stored once per representation |
| 13 | **Shortlist ties favoured the target**, while full scans counted them against it | Slightly flattered the hybrids | One rule everywhere |

## What the pilot still supports

Its qualitative findings can be checked against the larger corpus, and the
[results](similarity-m0.md) do so. Its percentages should not be quoted.

## Limits that remain

- **Near copies with changed pitch or heavy processing are not grouped.** The test
  compares waveforms, so a resampled copy looks like a new sound.
- **Some different sounds are grouped.** Two 808s on the same note can be nearly the
  same waveform. Listeners would hardly separate them either, so the error is in
  the safe direction.
- **Labels come from file and folder names.** They say nothing about similarity
  within an instrument, and some are wrong.
- **The separation artefacts are simulated**, not the output of a real separator.
- **It is one producer's library.** Results describe that library's styles.
- **Rating is subjective.** Until somebody takes the listening test, no claim about
  perceived similarity is supported.
