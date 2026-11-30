# Punks styling consumer comparison

Date: 2026-11-30

## Decision summary

The Punks experiment demonstrates that its appearance can be substantially reshaped with Alicorn's existing typed styling and visual-part APIs while retaining the existing interaction owner. A private effects pass adds a useful radial highlight, tonal panel gradient, and soft independent shadow without adding retained nodes. The visual improvement is real but local; this comparison does not justify a general effects framework or a stable public effect-stack API.

Recommendations:

- **#244 — typed styling properties: GO.** Typed core and extension roles, color and length tokens, and provenance are sufficient for the redesign. Preserve the typed model; improve the practical cookbook around declaring and overriding a complete theme.
- **#246 — styleable component anatomy: GO.** The selection rail is independent decoration attached to the existing selectable row owner. The redesigned row preserves the original behavior owner and adds one retained node in this workload.
- **#257 — effects adoption: GO for a narrow typed API pilot; NO-GO for a general or stable effect-stack API today.** Punks demonstrates visual value, but only across two surfaces in one application. Keep the proposal to reusable gradient definitions, per-surface linear/radial fields, and optional independent shadows. Require accessibility-appearance validation and a second consumer before stabilizing it.
- **Scrollbar geometry: separate follow-up.** Cosmetic width/radius is not independently configurable today. Keep logical reservation and hit bounds intact while adding an inset paint shape in a focused runtime change.

## Variants and provenance

| Variant | Punks revision | Description |
| --- | --- | --- |
| A — baseline | `0296473` | Current upstream Punks appearance at the start of the comparison. |
| B — public APIs | `5c2a034` | Graphite/mint redesign, typed tokens and roles, revised control recipes, and an independent selection rail using public visual parts. |
| C — private effects | `c9d93ac` | Variant B plus a three-stop radial play-face highlight, three-stop deck gradient, and one outer shadow through private #248 research hooks. |

Current `main` also preserves the later deck highlight from `fc3ce81` and its
width correction in `5303921`. Those changes were not present in the A/B/C
capture or timing samples above; the merged `main` tree combines them with C's
private effects experiment.

The three native app bundles were built under ignored `target/debug` directories
in the experiment worktrees. Neither the bundles nor the screenshots are
committed. The visual observations below are from the local Metal review; this
repository contains the source revisions and measurements, not image artifacts.

The A→B authoring diff touches four Odin files (+165/−37 lines, including comments and scaffolding). B→C adds 27 lines and removes 3 in the deck/play-face description. C is therefore a small visual treatment layered on the public-API redesign; it does not replace or reorganize the application.

All measured builds used the same local Alicorn checkout at `3da0591` (the merged #256 renderer), SDL 3.4.20, and the same Caliber checkout. The variants ran natively on an Apple M1 MacBook Air using SDL_GPU Metal. Each smoke run opened the same one-file `tone.wav` fixture with audio output disabled, selected it, searched for its name, and reached the harness's settled-idle completion condition.

Five complete fresh-process runs were collected for each variant. One initial A run did not reach the smoke completion condition and was discarded; five completed A runs were then collected. B and C completed all five runs. Temporary diagnostics were removed from source after collection.

## Visual comparison

Native screenshots were captured and reviewed locally for A, B, and C, but were
not archived with the experiment. The observations below are therefore recorded
results rather than independently viewable screenshot evidence.

- **A** retains Punks' existing dark control surfaces and warm status accents.
- **B** gives the library and audition deck a more coherent graphite/mint hierarchy. The selected row has a narrow mint rail while the original row remains the selection and input owner.
- **C** adds a compact mint radial highlight to the play face and more tonal depth to the deck. The effects make those surfaces read more deliberately, but the change is an incremental polish pass rather than a redesign of the whole application.

The visual treatment is meaningful enough to justify a small effects API investigation. It does not demonstrate that every control needs an effect or that authors benefit from a general stack abstraction.

## Retained work and allocation measurements

These are cumulative Alicorn runtime counters sampled after the initial data-backed view was described. Byte counts are runtime-requested persistent allocations, not process RSS or GPU memory.

| Metric | A — baseline | B — public APIs | C — private effects |
| --- | ---: | ---: | ---: |
| Retained nodes | 86 | 87 | 87 |
| Descriptions emitted | 232 | 233 | 233 |
| Reconcile visits | 232 | 233 | 233 |
| Layout visits | 247 | 249 | 249 |
| Paint visits | 103 | 104 | 104 |
| Composition visits | 225 | 225 | 228 |
| Runtime persistent bytes live | 9,437,550 | 9,443,827 | 9,459,651 |
| Persistent allocation calls | 1,752 | 1,799 | 1,805 |

B adds one node, two layout visits, and one paint visit relative to A. C adds no nodes and no layout or paint visits relative to B; it adds three composition visits. C uses 15,824 more runtime-requested persistent bytes than B at this sample point. The host's end-of-run persistent-byte diagnostic was 10,549,264 B for A, 10,547,679 B for B, and 10,563,503 B for C. The small differences are consistent with the same conclusion: effects remain sparse and do not create a layout subtree.

Median process peak RSS was 117 MB, 113 MB, and 122 MB respectively. This whole-process number includes the host, renderer, fonts, and GPU driver and varied between runs; it is not evidence of an effect-specific memory regression. The host's declared static GPU resource estimate was 16,646,144 B for each variant; the diagnostic explicitly does not measure actual GPU residency.

## Native timing observations

The host exposes CPU build, renderer encode, and GPU submission-call timings, but no GPU timestamp-query duration. The measurements below are the median of five process-level observations on the M1 Metal path. They are not GPU execution time.

| Metric | A | B | C |
| --- | ---: | ---: | ---: |
| Application build p50, median of runs | 0.729 ms | 0.720 ms | 0.662 ms |
| Application build p95, median of runs | 2.691 ms | 2.296 ms | 1.947 ms |
| Renderer encode p50, median of runs | 1.480 ms | 2.419 ms | 1.020 ms |
| Renderer encode p95, median of runs | 9.355 ms | 9.893 ms | 10.485 ms |
| GPU submit call, median of runs | 0.523 ms | 0.618 ms | 0.496 ms |

The sample distributions overlap and contain scheduling outliers. The app-build p50s are effectively flat. Renderer encoding and submit-call data are too noisy to claim a speedup or a material regression, and these runs cannot answer the physical GPU execution-cost question. A dedicated GPU timestamp benchmark is still needed before making GPU-performance claims.

## Authoring friction ledger

| Classification | Finding | Follow-up |
| --- | --- | --- |
| Missing capability | Scrollbar recipes expose track/thumb/corner colors, but not independent painted thickness or radius. `SCROLLBAR_THICKNESS` is 12 logical units and currently informs viewport reservation, paint geometry, and track hit testing. | Separate the paint inset/shape from reserved layout width and the 12-unit logical hit target. Add geometry and interaction assertions before exposing it to themes. |
| Documentation | A complete typed theme requires core color assignments plus token bindings and provenance; extension roles add another declaration layer. | Add a compact Punks-like typed theme recipe showing defaults, role registration, token naming, and selective overrides. |
| Application-specific complexity | Mapping an established audio palette to semantic roles takes deliberate design work, but that is domain mapping rather than a missing styling language. | Keep this as application code; don't add a generic registry or style-expression system. |
| Production validation | The Punks captures did not verify high-contrast/reduced-transparency behavior, screen-reader acceptance, or a physical DPI transition. | Cover those in #257 consumer acceptance before a stable public effects API. |

## Public effects API boundary

If the #257 pilot proceeds, test only a compact typed surface declaration:

- immutable, shareable gradient stop definitions;
- owner-relative linear or radial field parameters;
- optional typed inner/outer shadow parameters;
- sparse runtime storage and existing accessibility appearance policy;
- declaration through the public surface authoring path, not a persistent raw-runtime setter.

Do not add an effect graph, a stylesheet, arbitrary shader authoring, or a general stack language. The Punks code currently uses private runtime hooks, so it is evidence for a consumer pilot, not proof of a stable public contract.

## Related acceptance status

- The scrollbar boundary was confirmed by source inspection: paint and track hit testing use the same retained track rectangles, while layout reserves `SCROLLBAR_THICKNESS = 12` logical units.
- Browser #258 failures remain a separate renderer-validation follow-up. The reviewed baseline and effects branch both show the same existing ANGLE composition discrepancy and Vulkan device-loss behavior; shadow-specific parity passed.
- Control Gallery physical acceptance covered theme reload, typed style candidate adoption, retained motion, focus, keyboard input, and scrolling on M1/Metal. Physical DPI transitions and a clean fresh build remain unverified.

## Reproduction notes

Measured source variants are preserved in repository history:

- A: baseline `0296473`.
- B: public styling redesign `5c2a034`.
- C: private effects variant `c9d93ac`.

The raw five-run samples are included in `punks-styling-consumer-samples.csv`.
One incomplete A attempt was excluded from those samples. Temporary smoke logs
and diagnostic instrumentation were not committed.
