# Decisions

Append-only. If you disagree with one, raise it — do not silently reverse it.

Status values: **Decided** · **Proposed** (needs owner sign-off) · **Deferred** ·
**Rejected**

---

## D1 — Start fresh rather than fork · Decided

Considered forking or merging RapidRAW, darktable, and RawTherapee.

Rejected because:

- **Licensing.** RapidRAW is AGPL-3.0, chosen specifically to prevent absorption into
  closed-source software. darktable and RawTherapee are GPL-3.0. Combining is legally
  possible but the result is copyleft permanently, and AGPL's network clause reaches
  hosted use. That forecloses every future option.
- **There is no merge to perform.** RapidRAW is Rust + Tauri + WGSL, darktable is C,
  RawTherapee is C++. The value in those projects is in architectural coupling, not in
  extractable modules.

What *is* reusable is libraries and algorithms, not application code: RAW decoders,
lens-correction databases, model checkpoints. Those are already designed as
dependencies.

Read those codebases. Do not fork them.

## D2 — Perception and parameterization are separate stages · Decided

The VLM emits categorical judgments; deterministic code computes numbers.

A 4B-class model asked for a specific exposure value will produce a confident,
unfalsifiable number. Splitting the stages makes the numeric half unit-testable and the
categorical half the only thing that needs a model at all.

This is the central architectural claim of the project. See `RECIPE-SCHEMA.md`.

## D3 — Swift + Core Image + Metal + MLX · Decided

**Confirmed by owner 2026-07-23** (was Proposed). Cross-platform Rust path explicitly
declined in favour of native Mac polish. This unblocks milestone 1.

Core Image's RAW support supplies Apple's decoder and per-camera color profiles at zero
cost — the largest single saving available. MLX Swift keeps Python out of the bundle.

Accepted cost: Metal shaders do not port. Mac-only unless rewritten.

Alternative considered: Rust + wgpu + Tauri, which is the path RapidRAW proved works and
which is cross-platform. Rejected for v1 because it re-treads solved ground and costs
native polish, which is the thing this app is competing on.

## D4 — Recipes, not pixels · Decided

The unit of work is a small numeric struct, not an image buffer.

Consequences that fall out of this and are load-bearing:

- Candidate previews cost four shader passes, not four renders
- Edits are non-destructive by construction
- Recipes are diffable, so preference learning is possible at all
- Sidecars are small enough to version-control

> **Amended 9 August 2026.** The third bullet's justification is dead — D18 dropped preference
> learning. Diffability itself is untouched and still load-bearing; what it now buys is candidate
> comparison and `ablate`, which ranks a recipe's levers by the damage each does. The bullet is
> left as written because this file is a record of what was believed and when, not a description
> of the current build. Read the fourth bullet's "sidecars" the same way: edits now live in
> Kelvin's Application Support folder keyed to the photograph, and no `.kelvin` file is written
> beside anyone's originals — see `CLAUDE.md` non-negotiable #3.

## D5 — Novelty budget goes to the recipe IR and preference loop · Decided

Everything else uses the most proven approach available.

Novel architecture plus novel product is two unsolved problems running simultaneously.
When output looks wrong you need to know whether it was the model, the mapping, or the
renderer — and that is only possible if two of the three are boring and well-tested.

> **Amended 9 August 2026.** Read the heading as "the recipe IR and the **candidate-and-choice**
> loop", which is where `CLAUDE.md` non-negotiable #5 now stands. The decision itself is unchanged
> and has aged well: the novelty budget still goes to those two things, and D19 is that principle
> paying out — the engine got *less* clever about perception, not more.

## D6 — Evaluation harness precedes model work · Decided

No perception or engine work begins until there is a way to answer "is recipe A better
than recipe B" without human judgment.

Without it, tuning happens by vibes, indefinitely. See `EVALUATION.md`.

## D7 — Repository private until the recipes are good · **Superseded**

The differentiator is recipe quality. Until that works, there is no story, and launching
a half-working editor into a space where RapidRAW has 8.6k stars means launching from
behind.

> **Superseded 26 July 2026 — the repository is public.** The gate this entry set was a
> measurable one: an eval harness that can answer "is recipe A better than recipe B"
> without human judgment. That harness exists, runs in CI, and the corrective path
> validated against real photographs, so staying private had stopped buying anything.

## D8 — Licence choice · **Superseded**

Left open at the time. Settled on 25 July 2026 as AGPL-3.0-only plus a contributor licence
agreement — the full reasoning is in the second D8 entry, near the end of this file.

The one line here worth keeping: the choice is effectively one-way once contributors exist. That
is why a CLA came with it.

## D9 — Naming · ~~Deferred~~ **RESOLVED 25 July 2026 — Kelvin, with the collision risk accepted**

> **This entry is history and one of its claims was WRONG.** "Kalo" is recorded below as
> "clear as far as checked"; it is not — plain `Kalo` is already an App Store app name, and
> Apple's names are unique store-wide. The naming collision below is also understated. The owner
> read the fuller research and chose to keep Kelvin anyway. See D11 for the domain that followed,
> and `Branding.swift` for the rename insurance that decision made necessary.

Current folder name is a placeholder.

Analysis so far:

- **Descriptive names are anti-household.** Kodak was coined to be meaningless on
  purpose. Gamut can never mean more than gamut.
- **"Open-" prefix rejected.** Describes the license, not the product; unownable as a
  trademark; and "Open Photo AI" already exists in this exact category.
- **Verifiably taken:** Safelight (open-source RAW editor, announced June 2026),
  Emulsion (proprietary Mac editor), Revela (Pearla Revela, announced July 2026),
  Halide, Aperture, Ansel.
- **Kelvin** — owner's current lean. Another product in this category uses the name; weighed
  and accepted. Also an SI unit, so search dominance is unachievable. Does not verb well.
- **Kalo** — from *calotype*, Greek *kalos*, "beautiful". Clear as far as checked. Verbs
  cleanly. Better origin story.

Rename deadline is **before the first external user**, not before the first commit. The
expensive parts are the bundle identifier, the sidecar file extension, and the
Application Support directory — not the repo name.

Keep the rename to a one-line change. One display-name constant, one bundle ID
constant, one file-extension constant.

## D10 — Generative editing is out of scope for v1 · Decided

Inpainting and object removal are a later layer on top of a finished recipe.

Open image-editing models that repaint pixels are the wrong tool for base retouching,
where the entire point is parametric, reversible, separately-stored adjustment.

---

## Open questions for the owner

1. ~~Confirm or reject D3 (Swift vs Rust). Blocks everything.~~ **Resolved 2026-07-23 — Swift.**
2. ~~Which reference corpus for D6? MIT-Adobe FiveK is the obvious candidate — thousands
   of RAW files each retouched by five different experts, which is structurally
   identical to the candidate-previews feature. Confirm licensing suits the intended use.~~
   **Resolved 2026-07 — rejected.** The licensing was confirmed and the answer was no:
   FiveK and PPR10K are non-commercial-research only, and the restriction extends to
   derived data. The corpus is built from owned photographs instead — see the
   degradation corpus in `EVALUATION.md` and the stance recorded in `CONTRIBUTING.md`.
3. Target user for v1: working photographer with a shoot to process, or casual user with
   one photo? The answer changes the first UI substantially.
4. ~~Naming (D9) and license (D8), before external release.~~ **Both resolved 25 July 2026** — Kelvin (risk accepted), AGPL-3.0-only + CLA.

---

## D-model-2 — Which additional models are worth adding, and which are blocked on licence

**Date:** 2026-07-24 · **Status:** analysis; nothing integrated yet

Two capabilities are currently *heuristic* because no model was wired in, and both were
identified as real limits rather than guesses:

1. **Hair / clothing / body-part masks.** Vision gives a whole-person segmentation and nothing
   finer, so "select just the hair" or "just the jacket" is impossible today.
2. **"Does this look good?"** `AestheticEvaluator` measures craft floors — clipping, tonal range,
   skin plausibility, subject modelling. Those are objective and they work, but none of them is
   trained on what people actually *prefer*. It can tell you a frame is defective; it cannot tell
   you a frame is beautiful.

### Candidates surveyed

| Need | Model | Licence | Notes |
|---|---|---|---|
| Human parsing (18 classes incl. hair, face, top, pants, hat) | **FASHN Human Parser** (SegFormer-B4, released Jan 2026) | **verify before use** | Closest fit by far; SegFormer-B4 is small enough for on-device. |
| Face + hair only | **face-parsing.PyTorch** | MIT | ~51 MB, much narrower scope, but licence is unambiguous. |
| Aesthetic / quality scoring | **Q-Align** (ICML 2024, Q-Future) | **verify** — built on mPLUG-Owl2, whose terms may not be Apache | State of the art on IQA + IAA; a full LMM, so heavy next to a 2.9 GB VLM already resident. |
| Aesthetic scoring, cheap | **MLP head on CLIP/SigLIP embeddings** (the LAION-Aesthetics approach) | MIT for the common heads | A few MB. Interesting because the head can be trained on *this user's* picks rather than a generic notion of beauty. |
| Newer perception VLM | **Qwen3.5-4B** (mlx-community, 4-bit) | Apache-2.0 | Drop-in: same family as the then-default Qwen2.5-VL-3B, newer weights. (This row originally claimed "same licence" — WRONG: the then-default was `qwen-research`, non-commercial. D-model-3 caught it.) |

### Decisions

- **Perception model is now swappable at runtime** via `KELVIN_MODEL=<hf-repo-id>`, so a newer
  VLM can be compared against the default on real photos without a rebuild. The seam is the
  prompt and the parser, not the weights.
- **Nothing else is integrated yet, deliberately.** Two blockers, both real:
  - *Licence.* This project has a commercial-clean stance (open question 2 above, and the
    corpus paragraph in `CONTRIBUTING.md`). Several of the strongest
    options have terms that are unclear or inherited from a base model with restrictions. A
    weights licence must be read before integration, not after.
  - *Toolchain.* These ship as PyTorch. Getting them on-device means CoreML conversion or an MLX
    port, which needs torch + coremltools installed and hundreds of MB to GB of weights
    downloaded. That is a deliberate setup step for the owner to opt into, not something to
    install unilaterally.

### If one is added, this is the order

1. **Human parsing** — unblocks a concrete, already-requested feature (hair/clothing masks) and
   the output plugs straight into the existing mask pipeline as another supplied bitmap. Highest
   value per unit of risk.
2. **A preference head trained on the owner's own picks** — more interesting than a generic
   aesthetic model, because it serves the project's actual differentiator (the preference loop)
   rather than importing someone else's taste. Also the smallest model of the lot. Blocked on
   having enough logged picks to train against, which is a data problem, not a modelling one.
3. **A generic aesthetic model (Q-Align)** — last. Heaviest, licence least certain, and it would
   impose an averaged notion of "good" that the owner has already shown differs from his own
   (he preferred Natural where the scorer preferred the flattest option).

## D-tone-1 — Display-referred tone controls, and the flat-recovery gap

**Decision:** the tone stage (endpoints, contrast, dehaze, curves) is applied in sRGB, not in
Core Image's default scene-linear working space. Clarity, texture and vibrance stay linear.

**Why.** Every one of those controls is written in the numbers a photographer reads — "the quarter
tone", "mid grey", a contrast slider pivoting at 50%. Applied in linear light those numbers land
somewhere else: linear 0.5 is display 0.73, so the contrast pivot sat up in the highlights and the
control was, in practice, a shadow-crusher. Measured on a display ramp in the working space the
app actually used:

| display in | contrast +3 | contrast +24 |
|---|---|---|
| 0.05 | 0.00 | 0.00 |
| 0.10 | 0.02 | 0.00 |
| 0.20 | 0.17 | 0.00 |

A contrast of +3 — nominally imperceptible — wiped out everything below display 0.10. On a foggy
headland the *faithful* "Natural" render put 21% of the frame into unreadable black against 1% in
the original; ablation pinned contrast as the cause. After the fix that is 5.7%, and the heavy
looks went from 46–49% to 12–22%.

Scoped deliberately to the tone controls. Sweeping clarity/texture/vibrance in too changed their
effective strength and cost ~5 ΔE on the benchmark's flat case — they were not part of the bug.

**Consequence — a real gap, recorded not tuned away.** With the tone controls behaving truthfully,
the engine is now measurably *worse than doing nothing* at recovering a genuinely flat frame
(11.8 ΔE vs 8.9 on the synthetic benchmark; 12.3 vs 9.6 on a real photograph). It still beats
naive-auto comfortably (23.3).

The cause is structural: `whites`/`blacks` bend the QUARTER tones of a curve pinned at 0 and 1.
Nothing in the recipe can map a compressed 0.235…0.764 range back out to 0…1, so a flat frame gets
its midtones redistributed instead of its range restored. It needs a levels-style range stretch.
An attempt to express that by moving the luma curve's outer control points off 0/255 made it far
worse (29.9 ΔE) — `CIToneCurve` does not behave that way — and was reverted rather than shipped.

This was invisible before because the degradation constant that produced a "flat" test frame under
the broken renderer produced a barely-flattened one (dynamic range 0.74, where the evaluator's own
flat threshold is 0.45). The corpus now uses a degradation that is actually flat, and
`EngineBenchmarkTests` asserts the naive-auto floor for that case with this gap cited.

**Not decided here:** whether the range stretch lands as a new recipe field or a reinterpretation
of the existing endpoints. That changes the schema, so it is the owner's call (CLAUDE.md).

---

## D-model-3 — Perception model: measured alternatives, July 2026

**Decided: `mlx-community/Qwen3.5-2B-MLX-4bit`, Apache-2.0.**

The default during early development was `Qwen/Qwen2.5-VL-3B-Instruct`, which is licensed
`qwen-research` — research and evaluation only, with a separate licence required to use it
commercially. It is the only model in its family carrying that licence: the 7B, the 32B and every
Qwen2-VL including the 2B are Apache-2.0. It had been chosen for size and capability before the
licences were compared, and it was replaced once they were — before any release, and without its
weights ever being committed here (nothing in this repository has ever contained model weights).

That satisfies D-model-2's requirement that everything shipped be commercially clean.

The prompt work succeeded, so the 7B's ~1.8x cost was not needed. Qwen3.5-2B initially answered
"golden-hour" on an overcast frame; the cause was a prompt bug rather than the model — nothing
stopped it inferring the LIGHT from the COLOUR of the image, and `wbStrength` halves for
golden/blue hour, so a warm cast was suppressing the correction for warm casts. With the rule
fenced to `lighting.condition` it reads correctly (see the commit "Stop the model reading a colour
cast as golden hour" for the three placements tried and why two failed).

Result: **4.5–4.7 s against the old default's 5.2–5.7 s**, correct reads on every frame tried, and
Apache 2.0. The licence-clean option turned out to be the faster one, which is not how these
usually go.

Sample size is three photographs. Worth a broader run against the eval corpus before treating the
quality comparison as settled; the *licence* conclusion does not depend on sample size.

Perception costs **~6 s per photo** and is now the dominant cost of opening one — the rest of the
load path is about 1.3 s. So the model is the biggest remaining performance lever, which is why
this was worth measuring rather than assuming. Every figure below was taken on the owner's machine
against real photographs, with weights cached, via `KELVIN_MODEL=<repo-id>`.

| model | licence | inference | result |
|---|---|---|---|
| **Qwen2.5-VL-3B-4bit** (then-default, since replaced) | **`qwen-research` — NON-COMMERCIAL** | **5.9–6.3 s** | the most accurate of everything tried |
| Qwen2.5-VL-7B-4bit | **Apache 2.0** | 10.4–11.2 s | works; better scene read, weaker lighting read |
| Qwen3.5-2B-4bit | **Apache 2.0** | **4.5 s** | "golden-hour" on an overcast frame; "blue-hour / landscape" elsewhere, with an invented note about fisheye distortion |
| Qwen3.5-4B-4bit | **Apache 2.0** | — | prose, no JSON at all — though its *reasoning* was right ("fits best under 'other'", matching the incumbent) |
| Qwen2-VL-2B-4bit | **Apache 2.0** | — | no parseable JSON on either frame |
| SmolVLM2-500M | Apache 2.0 | 2.5 s | "golden-hour" on an overcast frame; on another, *all twelve* problems at once |
| SmolVLM2-2.2B | Apache 2.0 | slower than current | emitted malformed JSON (`subject` as a string) — hard parse failure |
| Gemma 3 4B | Gemma Terms (commercial permitted, custom) | 11.0 s | good — arguably a better scene read ("portrait" where Qwen said "other") |
| Gemma 4 | **Apache 2.0** | — | **will not load**: `config.json` has no `vision_config` the Swift VLM decoder can use |
| Apple FastVLM, Ferret | Apple research licence | — | **commercially prohibited** — "non-commercial scientific research and academic purposes" only |
| Apple `FoundationModels` | free, built into macOS | — | **text-only** to third-party apps; cannot read an image |

**There is no free-to-use Apple vision model for this.** Apple's open VLMs are research-licensed,
and the system on-device model exposed to apps does not take image input.

**Smaller did not mean faster-and-fine.** The architecture's whole premise (non-negotiable #1) is
that the model only emits categories, so a small model *should* suffice — and it may yet, with a
tighter prompt. But the categories are the input to every number the engine computes, so a wrong
one does not degrade the edit gracefully, it produces a confidently wrong recipe. SmolVLM2-500M is
2.4× faster and its output is unusable; that is not a trade worth making. Both SmolVLM tests used
the Qwen-tuned prompt, which is a real confound — a constrained or few-shot prompt deserves a try
before the family is written off.

**Gemma 4 is the one to watch.** Apache 2.0 with no custom terms, multimodal across 1B/4B/12B/27B.
The blocker is tooling, not licence, and tooling moves.

**The uncomfortable shape of this result:** the most accurate model tested is the one we may not
ship. Every Apache-2.0 alternative is either slower (7B, Gemma 3), or faster but measurably worse at
the categorical read that the entire engine is driven by (Qwen3.5-2B), or cannot produce parseable
JSON at all (Qwen3.5-4B, Qwen2-VL-2B, SmolVLM2-2.2B).

Two of those failures are *format*, not perception — Qwen3.5-4B reasoned correctly and then wrote
prose. Qwen3.5 is a reasoning-mode family and the prompt was written for Qwen2.5. So the cheapest
path to a legal AND faster perception layer is prompt work on Qwen3.5-2B, not a bigger model. That
is worth trying before accepting the 1.8x cost of the 7B.

**Verification note:** on IMG_5411 (EXIF: 10:22 AM, overcast) the incumbent 3B answered "overcast"
while the 7B, Qwen3.5-2B and SmolVLM all answered "golden-hour" or "blue-hour". 10:22 is not golden
hour, so the incumbent is right and the agreement among the others is not evidence against it. A
wrong `condition` is not cosmetic: `wbStrength` halves for golden/blue hour, so it directly changes
the white balance the engine applies.

**Also found:** `kelvin-perceive` printed "Loading Qwen2.5-VL-3B-Instruct-4bit" regardless of
`KELVIN_MODEL`, so throughout an A/B it named the model that was not running. Fixed — but it means
any earlier comparison recorded elsewhere should be distrusted.

---

## D-browse-1 — One "Group by" control, not two grouping menus

**Decided with the owner, July 2026. Built — see "As built" at the end of this entry.**

Two independent passes now produce groupings of a shoot, and they are complementary rather than
competing:

- `PhotoOrder.grouped(_:by:index:)` partitions by **when and where** — day, burst (3 s gap), place
  (250 m anchor clustering), all from one EXIF header read.
- `PhotoTriage.groups(_:)` partitions by **what the picture looks like** — a 64-bit difference hash
  plus a time signal, for near-duplicates.

**Surfacing both as separate menus would be worse than either.** "How is the strip organised" is one
question, and a photographer who has picked "by day" and then meets a second, orthogonal grouping
control has to hold two partitions in their head at once to predict what they will see.

So: **one control, one axis** — None / Burst / Day / Place / Similar. Near-duplicate grouping takes
its place as a peer of the metadata groupings rather than as a second dimension.

Rejected: day-or-place as an outer partition with similarity nested inside. It is strictly more
expressive and it is a worse control, because the nesting is invisible until you have already chosen
both halves, and the common case — "show me the near-duplicates so I can pick one" — does not want
an outer partition at all.

Constraints for whoever builds it:
- Groups and their members arrive in final order from Core. Do not re-sort them.
- The Place lens must be hidden or disabled when `CaptureIndex.hasAnyLocation` is false, which is
  most folders.
- Residue groups (`isResidue`) are always last and need their own heading — "No date", "No location".
- Headings are the app's to format; Core does no localisation on purpose.
- Grouping assumes the shoot arrives in capture order.

### As built

One menu in the filmstrip header, beside the sort menu, labelled with the current lens. Five
positions, exactly as decided. The four decisions the build had to make on top of the above:

- **A run is a column, not an interleaved row.** Heading above its own thumbnails, a rule between
  runs. Headings inline in one long row leave nothing marking where a group ends.
- **A lone frame gets no heading under Burst or Similar.** A shoot of 437 frames produces a few
  hundred runs of one, and labelling each of them buries the runs that are actually a burst. Day and
  Place always carry a heading: a day with one frame in it is still that day.
- **Place is headed with coordinates** ("50.4°N, 4.1°W"), not a place name. Reverse geocoding is a
  network call and this app makes none. One decimal is ~11 km — enough to tell two venues apart
  without pretending to precision the heading is not for. *(Overtaken by D14, 28 July 2026: the
  owner reversed the no-lookup stance, so Place now carries a name when the switch is on. The
  coordinate heading survives as the fallback when it is off or the lookup has not answered.)*
- **Similar holds unmeasured frames back** in a trailing "Not measured yet" run rather than
  scattering them as singletons, because "no fingerprint yet" is not the claim "this frame is
  unique". Choosing the lens starts the triage scan that produces the fingerprints, since asking for
  the lens is asking for the measurement.

Place also falls back to "None" if the EXIF read lands and the folder turns out to have no positions
at all — the lens was chosen for a different folder, and leaving it on would partition the shoot into
one run called "No location", which reads as a broken control rather than as files without GPS.

**Found while building it:** `AppState.triage` was declared, `@Published`, and never written to. The
folder scan called a focus-only helper, so every verdict Core had been taught to produce — the
concerns *and* the near-duplicate fingerprints — was discarded before it reached the window, and
nothing read the dictionary either. The Similar lens had nothing to group on. The scan now stores the
verdict and publishes the focus reading out of it, which is what "triage rides the focus scan" was
supposed to mean.

---

## D-export-1 — What travels out inside an exported file

**Decided with the owner, 25 July 2026. Built.**

Exports re-embedded the source photograph's **GPS fix and the camera body's serial number**, and so
did every frame of a batch. Not by design — `CIImage(contentsOf:)` fills `properties` from the file,
that dictionary survives the whole filter chain, and `writeJPEGRepresentation` encodes it again. The
PNG path does the same through an `eXIf` chunk. Nothing in the UI mentioned it.

This contradicted the app's own reasoning elsewhere: it refuses to draw an inline map because
"MapKit renders by fetching tiles from Apple… a location is the most sensitive single field in the
file". An export that silently republished that field made the refusal decorative.

**Decided: a toggle in the export panel, defaulting to OFF — metadata travels unless you say
otherwise.** That is what every other editor does, and a photographer exporting for a client usually
wants the camera, lens, date and exposure to survive. What was missing was any way to say no, not the
default itself. The toggle is persisted, because stripping location is a property of how someone
works rather than of one file.

`ImageWriter.MetadataPolicy` is the seam, and `.withoutLocation` removes the GPS dictionary plus
`BodySerialNumber`, `CameraOwnerName` and `LensSerialNumber` — the fields that identify a *body* and
an *owner* rather than describe a photograph. Make and Model stay: "shot on an A7" is a photographic
fact, and a serial that appears in every frame you have ever exported is a tracking key.

Done on `properties` rather than by rewriting the written file, so the encode still happens exactly
once — a metadata edit must not cost a second generation of JPEG loss. `ExportMetadataTests` reads
every assertion back off the file through ImageIO, including that the default still carries GPS: a
privacy claim nobody measured is not a claim, and pinning the default means changing it later is a
deliberate act with a failing test attached.

---

## D-model-4 — Ship the weights in the bundle, do not fetch them

> **Superseded by D27 (22 September 2026).** No model ships and none is fetched: scenes are read by
> Apple's Vision framework. Kept for the licence verification and the reasoning about downloads,
> both of which still apply to anything that is ever bundled again.

**Decided with the owner, 25 July 2026. Loading path built; bundle assembly still to do.**

The perception layer downloaded ~**1.6 GB** (measured, not the ~2–3 GB the code comments claimed)
from huggingface.co on first use: unannounced, and failing *silently* to "Model unavailable —
conservative read" when the network was not there. So a photographer on a plane got quietly worse
edits, from an app whose first promise is "no cloud, no account, no upload".

**Decided: bundle the weights inside the app and update them with the app.** This removes the request
rather than making it politer, and it makes the promise literally true instead of nearly true.

- **Licence.** Apache-2.0 §4 permits redistribution in object form, commercially, inside a closed
  application — provided the licence text travels with the weights, notices are retained, and
  modification (here: 4-bit quantisation, already stated by mlx-community) is declared.
- **Updates: Sparkle with binary deltas.** The weights do not change between most releases, so a
  delta ships the code only — a few MB against 1.7 GB. A full download happens when the model itself
  changes, which is when it is honest to pay for one.
- **Loading.** `ModelConfiguration(directory:)` resolves straight to a path; `loadModelContainer`
  only reaches for a `Downloader` in the `.id` case, so a bundled model means *zero* network calls,
  not cached ones. Order is: `KELVIN_MODEL_PATH` (a local directory, for testing), then the bundled
  directory, then a repo id — so `KELVIN_MODEL` still downloads for an A/B, which is what it is for.
- **Not in git.** 1.6 GB does not belong in every clone. `scripts/stage-model.sh` assembles
  `Vendor/PerceptionModel` (gitignored) from the Hugging Face cache at package time.

### Licence verified against the source, 25 July 2026

The gap is closed. What was checked, so nobody has to take the card's word for it again:

- `mlx-community/Qwen3.5-2B-MLX-4bit` **ships no `LICENSE` file** — the fetch 404s. Its card
  frontmatter and the HF API both declare `license: apache-2.0`, with `base_model: Qwen/Qwen3.5-2B`.
- `Qwen/Qwen3.5-2B` (upstream) **does** publish a `LICENSE`: 11,544 bytes of the genuine "Apache
  License, Version 2.0, January 2004" text, with **zero** occurrences of non-commercial, research-only
  or comparable restriction. That file is now staged beside the weights.
- **No upstream `NOTICE`** exists (probed; not published), so Apache §4(d) has nothing to require.
- The model card is staged too, as the record of the modification Apache §4(b) asks to be stated —
  it documents the 4-bit `mlx_vlm convert` quantisation.

For contrast, and as the reason this is written down: `Qwen/Qwen2.5-VL-3B-Instruct`, the previous
default, declares `license_name: qwen-research` and its `LICENSE` opens "Qwen RESEARCH LICENSE
AGREEMENT". Those weights have been **deleted from the local cache** (2.9 GB) rather than left
sitting where a `KELVIN_MODEL=` experiment could reach for them.

Verified end to end: with `HF_HOME` pointed at an empty directory and `HF_HUB_OFFLINE=1`, a full
`kelvin-perceive` run completed in 26 s against the staged directory — so the bundled path genuinely
loads from disk and cannot be silently falling back to a cache or a download.

---

## D8 — Licence: AGPL-3.0 plus a contributor agreement · **Decided 25 July 2026**

Supersedes the deferral above. The owner's requirement, in their words: *"I don't want a closed
product on my work unless I decided to do so myself in the future."* That sentence has two halves and
they need two different mechanisms.

**AGPL-3.0 handles the first half.** Nobody can take this work, close it, and ship it. AGPL rather
than GPL because the loophole GPL leaves open is exactly the shape of this project's value: a
competitor cannot ship a closed *app*, but under GPL they could take the recipe engine and the
perception pipeline, run them server-side as an "AI photo editing API", and release nothing. AGPL §13
closes that. It is also the licence RapidRAW chose, for the reason D1 already records approvingly —
to prevent absorption into closed software.

**A contributor licence agreement handles the second half**, and this is the part that is easy to get
wrong. Copyleft does not preserve the owner's own option; sole copyright ownership does. The moment a
third-party contribution is merged, relicensing requires that contributor's permission, and after a
dozen PRs the commercial option is gone in practice whether or not anyone intended it. `CLA.md`
therefore takes a licence grant plus an explicit right to relicense, rather than a copyright
assignment: same outcome, reads far less aggressively, and assignment demonstrably deters contributors
on principle.

**Verified before choosing:** every dependency in the graph is MIT or Apache-2.0 — mlx-swift,
mlx-swift-lm, yyjson and EventSource are MIT; the swift-* and huggingface packages are Apache-2.0.
Both are one-way compatible *into* GPLv3/AGPLv3. Note that Apache-2.0 is **incompatible with GPLv2**,
so v3 was the only copyleft available; picking v2 would have been a licence conflict with the
perception backend.

**Two consequences recorded so they are not rediscovered later:**

- **The direction of travel is one-way.** The rights holder can always loosen a licence. Nothing can
  tighten one retroactively — anything published under permissive terms stays available under them
  forever. Starting copyleft preserves every option; starting permissive burns them irreversibly.
- **AGPL conflicts with the Mac App Store.** The FSF's position is that App Store terms are
  incompatible with the GPL family (this is why VLC was removed). App Store distribution therefore
  requires shipping under different terms, which is possible only while all rights are held — i.e. it
  depends on the CLA, not on the licence.

**Chosen identifier: `AGPL-3.0-only`**, not `-or-later`. A future FSF version cannot be read in
advance, and the point of this pairing is that the owner controls the terms.

**Not legal advice, and `CLA.md` says so at the top.** It is a working draft modelled on the Apache
ICLA with a relicensing clause added. Before any commercial edition is actually offered it needs a
solicitor's review, or a formal equivalent generated at harmonyagreements.org.

---

## D11 — Domain: `usekelvin.app` · **Decided 25 July 2026, registered**

Bought before the first binary release, deliberately: a Sparkle appcast URL is compiled into every
copy shipped and checked by every installed copy forever, so choosing it afterwards would mean
abandoning those users' ability to update.

`kelvin.app`, `kelvin.com` and `kelvin.dev` are registered to other parties, so a variant was always
the answer. Chosen over `kelvineditor.com` — cheaper, and the only TLD with a capped renewal increase
— because the cap protects against an annoyance, while the `.com` costs something every time the
project is mentioned aloud: it has to be spelled out and does not contain the product name.

`.app` is HSTS-preloaded, so a certificate failure would take the site and the update feed dark with
no HTTP fallback. A real objection for a hand-managed server; not for one served by Vercel, which
renews certificates automatically.

Ruled out despite being the exact brand match: `kelvin.photography`. It maximises confusion with the
other product using this name, which is the risk D9 accepted and not one worth amplifying.

**This domain is infrastructure now, not marketing.** Keep auto-renew on. If it lapses after a
Sparkle build ships, every installed copy loses the ability to update, and whoever registers it next
can serve their own appcast to this project's users.

---

## D-model-5 — The weights ship inside the app · **Decided 25 July 2026**

Closes the open question in D-model-4 about how alpha users get the model: they do not get it, they
already have it. One artifact, no first-run download, no third party.

The argument that decided it is reproducibility, not privacy. `ModelConfiguration(id:)` resolves
revision `main`, so a shipped build would fetch whatever that repository points at on the day someone
runs it. Every threshold in this project was calibrated against one snapshot. Weights that travel
with the binary cannot drift out from under a release.

Everything else is a bonus: no rate limits, no repository rename breaking installs, no first-run
wait, and "no cloud" becomes literally true rather than true-with-an-asterisk. Hosting costs nothing.

**Enforced, not just intended.** `scripts/package-app.sh` refuses to produce a signed build without
staged weights — otherwise forgetting `make stage-model` would ship an app that reaches for Hugging
Face on a stranger's machine. Source builds still fetch, at a pinned revision.

### Two consequences

- **GitHub caps a release asset at 2 GB.** The bundle is ~1.7 GB, so there is ~300 MB of headroom. A
  larger model would not fit and would force a split-asset design. The packaging script warns.
- **Sparkle binary deltas are now required, not optional.** With weights inside, every update is
  1.7 GB without them. Set this up before the second release.

---

## D12 — An AI upscaler: yes eventually, at export only, and not in v1

**Raised 25 July 2026 (Upscayl mentioned as the reference). Deferred — the architecture is decided,
the timing is not now.**

**Where it goes is not in question, because the existing rules already answer it.** Non-negotiable #3
says generative pixel editing "is a *separate, later* feature that operates on top of a recipe. It is
never part of the base edit path", and D10 puts generative work out of scope for v1. An upscaler is
generative — it invents detail that was never recorded — so it belongs at **export**, applied to the
finished render, and it must never enter the recipe. That is architecturally clean: the recipe stays
a small struct of numbers describing reversible adjustments, and the upscale is a post-process on the
pixels that struct produced. It also composes correctly with the export options added today, since
resize and upscale are the same stage of the pipeline pointing in opposite directions.

**What to build it from, when the time comes.** Not Upscayl itself: that is an Electron application
(AGPL-3.0), and what is wanted is the model underneath it. Real-ESRGAN is the usual answer — BSD-3
for the code, small weights (tens of MB against the perception model's 1.6 GB), and convertible to
Core ML or runnable through MLX, which is already a dependency. **The weights need the D-model-3
treatment before shipping any bytes**: read the actual licence file rather than the repo card, because
some ESRGAN variants were trained on datasets with terms of their own, and this project has already
been bitten once by a model whose licence was written down wrongly.

**Why not now, beyond the rules:**

- **It is the wrong tool for most of this app's input.** A 60 MP RAW does not need upscaling. The real
  uses are a hard crop, a scan, or an old small file — worth having, not worth delaying an alpha for.
- **It sits awkwardly beside the project's central claim.** "The model never emits numbers" is a
  promise about not inventing what cannot be verified. Inventing pixels is defensible when it is
  labelled, optional and off by default; it is corrosive when it is quiet. If it ships, the UI must
  say plainly that detail is being generated rather than recovered.
- **There is no evaluation for it.** `docs/EVALUATION.md` scores recipes against references. Nothing
  in the harness can currently say whether an upscale improved a photograph or fabricated a plausible
  lie over it, and by D6's rule the measurement comes before the feature.

**Shape when built:** an export option, off by default, offering 2× and 4×; applied after the render
and after any long-edge resize; disabled outright when the source is already large, because upscaling
a 60 MP frame is a slower way to make a worse file.

---

## D13 — Applying a look to a shoot writes one record, not four hundred edits · **Decided 28 July 2026**

**Batch apply used to be an export.** It asked for an output folder, re-perceived every frame, and
wrote N edited JPEGs. That worked, and it was the wrong shape for three reasons:

- **One click made four hundred files.** Undo became a deletion sweep, and changing your mind about
  the look became an operation on the whole folder rather than a one-line change.
- **You could not see it.** The look was applied to files on disk that the app then had no opinion
  about — the strip and the canvas still showed whatever they had shown before.
- **It carried the reference photo's sliders.** The old path propagated `manualTweaks()` — the
  offsets you had dialled on one frame — onto every other frame. That is the copying this project
  exists not to do, dressed up as adaptation.

**Now: apply sets, export writes.** Applying a look writes a single small JSON record — the style,
plus a map of the frames given something else — and nothing is rendered. Every photograph resolves
that style against its own histogram, its own scene reading and its own mask stack when it is opened
or exported. Export edited is the one thing that makes files, and it now covers frames the shoot's
look claims as well as frames edited by hand.

**A look here is a style, not a copy of anybody's sliders.** Frame 12 was shot into the sun and frame
13 was not; both are "Natural", and Natural comes out different for each of them. This is the
non-negotiable that the old path quietly violated, and it is why the record stores a style id and
nothing else.

> **Amended 24 September 2026 by D29.** The record now stores a style id **and a look preset id**
> (Portrait film, Mono…), because a preset is a fixed creative choice rather than one frame's
> sliders, and leaving it out silently halved what the photographer chose. Sliders still never
> travel; the precedence rule below is unchanged.

### The precedence rule, which is the part worth remembering

1. A **hand-made edit** wins, always. It is the one thing in the app that is not a guess.
2. Otherwise the frame's **override**, if it was singled out in the strip.
3. Otherwise the **shoot's style**.
4. Otherwise the engine's own ranking, exactly as before shoot looks existed.

A shoot with no look is byte-for-byte the old behaviour, which is what makes this safe to add to
folders people have already worked in.

### Known costs, accepted

- **The folder→folder batch is gone.** There is no longer a way to process a folder without opening
  it. Opening the shoot, applying a look and exporting is the same work with a preview in the middle,
  and it is one less path that can write files into a place nobody looked at.
- **Export is slower for look-carried frames**, because the adaptation happens there instead: a
  decode, a perception pass and two Vision passes per photograph. The export button's tooltip and
  the progress line both say so rather than letting it read as a hang.
- **The record is keyed by folder path**, so moving a shoot orphans its look — the same known limit
  `EditStore` has, recorded here for the same reason.

---

## D14 — Place names: one network call, on by default · **Decided 28 July 2026**

`GeoPoint.swift` said "No reverse geocoding, ever — `CLGeocoder` is a call to Apple's servers, and
this app does not make calls." The owner reversed that deliberately.

**The reasoning, which is narrower than "we allow network now".** The promise this app makes is that
*your photographs are processed on your machine rather than uploaded to be processed*. A rounded
coordinate exchanged for a town name is not that. Nothing about the photograph is sent — not the
pixels, not the filename, not an identifier — and the thing that comes back is the name of a place.

**On by default, with an opt-out** in Settings ▸ Scene reading ▸ Network. Off means `PlaceNames`
never constructs a `CLGeocoder` at all; it is inert, not merely quiet.

### What that bought

The filmstrip's Place grouping showed degrees, which is a heading nobody reads. It now says
"Sunriver, Oregon". The same names pre-fill the export label, which is the token a photographer
actually wants in a filename — see the label added the same day.

### The guards

- **Coordinates are rounded to three decimal places (~110 m) before they are sent.** Finer than a
  place name resolves anyway, coarser than a doorstep, and it collapses a 400-frame shoot in one
  valley to a single request rather than four hundred — which is also the difference between a
  feature and a rate-limit error.
- **One lookup per place, cached to disk.** Turning the switch off offers to forget the cache,
  because keeping a list of everywhere someone has been after they said stop is the wrong kind of
  quiet.
- **Core stays clean.** The lookup lives in `PlaceNames` in the app. `KelvinCore` imports no
  CoreLocation and makes no network call, so the CLI and the evaluation harness remain provably
  offline.
- **Degrees remain the fallback, permanently.** The lookup is asynchronous and can fail; a heading
  that blanks while waiting on a network would be worse than one that reads in degrees.

### What was considered and not chosen

A **bundled offline dataset** (GeoNames-style, a few MB against a 1.6 GB model) would have given
city-level names with no network and no toggle, keeping the Privacy line literally true. It was
rejected for granularity: "Sunriver Resort" is what the place is called, and a nearest-town lookup
would say "Bend" from twenty miles away. If the network claim ever becomes contentious, this is the
fallback that already has a design.

### Consequence

`README.md` said "no upload... because there's no server to talk to" and that the "no cloud" claim
"has no asterisk on it". Both were true and are no longer. The README now lists exactly two network
calls — the update check and this — and says what each sends. **A privacy claim in a public README
is a promise; it gets edited in the same commit that makes it untrue, or not at all.**

### Two things found after the fact

**`CLGeocoder` is deprecated as of macOS 26.0**, in favour of MapKit's newer reverse-geocoding
request. It still works and nothing here changes, but the API this decision rests on has a shelf
life and the replacement is worth taking before the next release rather than after.

**The names are coarser than hoped, and that is the API's limit rather than a bug.** Probed against a
real shoot at Sunriver, Oregon, every field came back: `locality` "Bend", `subLocality` nil,
`areasOfInterest` "Deschutes National Forest", `name` a street address. **"Sunriver" is in none of
them** — its post is addressed to Bend — and full precision returns the same, so rounding is not the
cause. `locality` is the best of that set: a town is what a photographer calls a shoot, where a
national forest is the largest feature containing the point dressed up as the most specific.

The consequence is that a place name is a SUGGESTION and must stay one. It pre-fills the export
label; it never becomes a filename on its own. That the label is editable is what makes a wrong
guess cost a second.

---

## D15 — Photos stay where they are; the slowness was a cache and a blocked main thread · **Decided 29 July 2026**

Reported as "if I want to edit a photo on my NAS it's slow or non-responsive", with the open question
being whether Kelvin needs an import step, a library, or file management of some kind.

**It does not, and that was already decided.** `docs/LANDSCAPE.md` says "Lightroom / Capture One —
the incumbents. Not the competition for v1. Do not try to replace a catalogue system," and CLAUDE.md
spends the entire novelty budget on the recipe IR and the preference loop. Kelvin points at files
where they live and never writes beside them. Building an asset manager to fix read latency would be
a very expensive way to buy a disk cache.

So the NAS problem was diagnosed as what it actually is — **a caching problem and a threading bug** —
and fixed as those.

### What was actually wrong

**Blocking file I/O on the main actor.** `AppState` is `@MainActor`, and `open` did its `stat` and its
directory listing there, `loadPhoto` did the sibling listing and the EXIF read there, and
`signature(for:)` decoded a measurement proxy there — twice per photograph, once to look for a
reusable scene read and once to remember the new one. On an internal SSD all of that is free. On a
share that has gone to sleep or lost its route, a single `stat` blocks in the kernel for the mount's
timeout, and because it is the main thread the window cannot paint and there is no way to cancel.
**That is the beachball, and it happened before Kelvin had read a byte of the photograph.**

**Nothing was cached between launches.** Thumbnails and capture info were read from the originals
every time. Opening a 437-frame shoot was 437 thumbnail reads and 437 EXIF header reads, and the same
874 reads again the next morning.

**The content hash held up the picture.** `loadPhoto` read and SHA-256'd every byte of the file inside
the decode, so a 60 MP RAW was a 60 MB transfer standing in front of a proxy that needs a fraction of
it — to produce a provenance string that nothing on the way to showing a photograph reads. It is now
computed in the background; `recordCurrentPick` waits for it, because a pick recorded against a blank
id is a pick that can never be joined back to a photograph.

### The cache: `~/Library/Caches`, keyed name + size + mtime

`MediaCache` holds thumbnails, capture info and content hashes. Two decisions in it are load-bearing:

**In Caches, not Application Support.** `EditStore` and `PerceptionStore` hold work that cannot be
recomputed, or that costs fifteen seconds a frame to recompute, so they live where macOS will not
touch them. Everything in `MediaCache` rebuilds from the original in milliseconds. Deleting it is
always safe, and the system is allowed to reclaim it under disk pressure. Settings ▸ Cache says so and
offers the button.

**Keyed the way `PerceptionStore` is** — name + size + mtime, not the path — for the reason recorded
there: path keying was measured orphaning 19 of 23 stored reads after an afternoon of tidying, and
reorganising a library is a thing photographers do. It inherits that scheme's collision trade too.

**Thumbnails are PNG, not JPEG,** and that is a correctness decision rather than a size one. Nothing
measures a thumbnail today, so a lossy round trip would be invisible — which is exactly what makes it
a trap. This codebase has already had one photograph resolve to two different candidate sets because
two proxy sizes straddled a threshold; a cache that perturbs pixels is the same bug with a worse
reproduction rate. What lossless does *not* buy: ImageIO returns a JPEG thumbnail as `noneSkipFirst`
and the same image from PNG as `noneSkipLast`, so 76,623 of 76,800 bytes differ while not one pixel
does. Anything comparing two of these must normalise first.

### Measured

126-frame, 7.8 GB shoot of 60 MP Sony ARWs, **local SSD with the files already in the page cache** —
so this is the conservative floor, not the NAS case, where there is no local page cache at all:

| | cold | warm |
|---|---|---|
| EXIF header pass, 126 frames | 820 ms | 13 ms |
| Thumbnails, 26 frames | 637 ms | 7 ms |

The cache for that shoot is **0.5 MB against 7.8 GB of originals**. Budget is 512 MB, trimmed
oldest-first at launch and never on the path that reads an entry.

### Volume awareness

`StorageVolume.isNetwork` is one `statfs`, cached per volume. It does not change what Kelvin computes;
it earns the status line the right to say "on a network volume, so the first read of each frame is
slower". Identical messages for a local disk and a share meant the only available reading of a slow
open was that the app was broken.

**Known gap:** iCloud Drive and other file providers report *local*. A dataless file materialises on
first read and behaves like a very slow local disk, so treating it as a network volume would be the
more useful lie — but `volumeIsLocalKey` is not how you detect it, and guessing from
`~/Library/Mobile Documents` breaks on the next OS. Left as a gap rather than papered over.

### What was deliberately not built

**An opt-in "work on this shoot locally"** — copy the originals to a local staging folder, edit there,
export back. This is the honest version of "import": a performance affordance the user chooses, not a
library that owns their files. Held because the three fixes above may make it unnecessary, and because
it is the one part of this that touches the promise in CLAUDE.md §3 — edits are keyed to a
photograph, and staging changes where the photograph is. That mapping needs deciding before any code
gets written, and it is the owner's call, not an implementation detail.

---

## D16 — Dust detection is deleted; healing becomes a tool you point · **Decided 31 July 2026**

**Status:** done. `DustDetector` is gone, `SpotHeal` replaces it, the app has a heal tool.

### What was wrong

The owner's standing complaint was that dust detection "has never worked". It was measured, and it
had not: on `2026-04-26 Cannon Beach`, four frames shot at f/11 on one body minutes apart returned
**0, 0, 1 and 40 spots**. Sensor dust sits at a fixed position on the sensor stack, so real dust
would have produced nearly the same list four times. That spread is proof the detector was reporting
scene content — and the 40 was the `maxSpots` cap, hit on a portrait of a man on a beach.

The UI on top of it made this worse rather than visible. One switch, "Remove dust spots", patched
whatever the detector had found, all or nothing. At fit zoom a dust spot is a handful of pixels, so
the user could not check the result; and the "Circle the spots on the photo" toggle that was
supposed to let them **drew nothing at all** — `repairSpotOverlay` was written but never attached to
the view tree. So the one control that could have exposed the detector's errors was itself dead.
This is the failure `RegionGrow.minimumCoverage` already names: a control that appears to work and
does nothing.

### The decision

Delete the detection. Keep the repair.

The half of the detector that was always sound is choosing **where to clone from** — search outward
in several directions, score each candidate on how well its colour matches the ring around the spot
and how smooth it is. That survives as `SpotHeal.sourceOffset`. Finding the blemish, the part the
machine was bad at, goes back to the photographer, who could already see it.

**One deliberate change on the way across: smoothness became a cost, not a gate.** The detector
could refuse a candidate it was unsure about — one less automatic fix, no harm done. A manual click
cannot: the user pointed at something and asked for it to go. So the worst available patch still
beats no patch, and the user judges the result.

### What this does not change

`HealSpot` is untouched, and so is the render path. Heals were always **references, not pixels**
(RECIPE-SCHEMA #6) — a normalised centre, radius and source offset — so this is not a schema change
and not generative editing (D10 stands). One click still survives a re-render at export resolution
and still propagates across a shoot. That is what sensor dust needed all along; it just needed to be
driven by someone's eye.

### Measured / verified

- Removing the per-load scan takes a Laplacian-and-integral-image pass off **every** proxy render.
  It was part of what `bench-load` recorded as the second-biggest block.
- `ExifReader.fNumber` went with it: its only caller was the `dust-map` diagnostic, and
  `CaptureInfo.read` already reads the same EXIF key for everything else.
- 562 core + 221 app tests green. Verified on the window, not just in tests: a planted blemish on
  `_DSC6390` is removed in one click, the ring marks it, ⌥-click puts it back, and the heal survives
  a relaunch from disk.

### Left undone, deliberately

No re-editing of a placed spot — no moving it, resizing it, or re-picking its source. Undo and
delete only. This is a touch-up tool; if it turns out people want to nudge a patch, that is a
selection model and canvas handles, and it should be asked for rather than assumed.

## D17 — The app is not sandboxed, and says so · **Recorded 31 July 2026**

**Status:** this records a choice every shipped build has already made, discovered by an audit
rather than by an argument. There is no `.entitlements` file in the repository and `codesign` runs
without one; releases have the hardened runtime and a secure timestamp (both notarisation
prerequisites) and no App Sandbox.

### Why recording it matters

Several comments — `Branding.swift`, `CLAUDE.md`, `package-app.sh` — reason about "the sandbox
container" that macOS keys off the bundle identifier. That reasoning is right as future-proofing
(the identifier must stay frozen precisely so that *if* a container ever exists, it is not
orphaned), but a reader could take it as a claim that the app is sandboxed today. It is not, and a
project whose README leads with a privacy promise should not leave that to inference. The promise
"reads your photographs, writes only its own folders" is enforced by code discipline and tests —
`BatchDestination` refusing the source folder, stores keyed by digest under Application Support —
not by the OS.

### Why unsandboxed is the right call for now

- **Distribution is Developer ID, not the App Store**, so the sandbox is optional. Notarisation and
  the hardened runtime are the bar a direct-download Mac app must clear, and releases clear it.
- **The filmstrip's whole job is walking a photography library across launches.** Sandboxed, every
  folder a user ever opened becomes a security-scoped bookmark to mint, persist, resolve and
  re-authorise when it goes stale — a real tax on exactly the browse-a-shoot loop D15 just made
  fast, paid to defend against an app whose only network traffic is already enumerated in
  SECURITY.md.
- **MLX compiles Metal kernels at runtime.** The hardened runtime already constrains this (the
  comment in `package-app.sh` flags it); the sandbox adds a second layer of the same kind of
  restriction to debug, for a process that touches no network.
- **Sparkle under the sandbox needs its XPC installer service arrangement** — more moving parts in
  the update path, which is the one part of the app that must never break silently.

### What would reopen it

App Store distribution (which requires the sandbox outright), or any feature that starts executing
material it downloads. Neither is planned. If it reopens, the bundle identifier this project froze
in D11 is the name the container will be keyed under — which is why the comments above stay.

## D18 — Preference learning is dropped, and the dead learner with it · **Decided 2 August 2026**

**Status:** decided by the owner. `CLAUDE.md`'s build order lists preference learning as step 9,
the last unbuilt step, and calls the preference loop half of the one-sentence differentiator.
`HANDOFF.local.md` says cross-image learning was removed for corrupting results and is not wanted.
Both could not be true. They are now resolved the second way: **Kelvin does not learn from your
picks, and for the foreseeable future it will not.**

### What is deleted

`Sources/KelvinCore/Engine/PreferenceLearning.swift` in full — `PreferenceProfile`,
`PreferenceLearner.learn`, `RecipeEngine.candidates(…, profile:)` and `applyFieldBias` — with its
two test files. Nothing in the app or the CLI ever called any of it; the only callers were tests,
so this removes a documented public API that had never once run in front of a user.

Leaving it in place was the worse option, and not by a small margin. Its doc comment claimed to
close "the loop that is the whole product", which is exactly the kind of sentence a future reader
trusts. And it carried a latent defect that proves the point: the `profile:` overload called the
base generator without `subjectLuma`, `skyLuma`, `subjectOrigin` or `iso`, so anything built
through it would have been mask-blind and ISO-blind — the same class of error as the eval harness
measuring a path the app does not ship, which once hid months of drift.

### Why, on the numbers

`applyFieldBias` added a damped learned offset to thirteen global fields. That is the model
emitting numbers with extra steps: an unverifiable parameter arriving from the user instead of from
the VLM, which non-negotiable #1 exists to prevent. D13 had already deleted the one other mechanism
that carried a reference frame's slider values around.

And the style half was measured and found worthless. Fed the real pick log (12 picks, soft 7 /
natural 5) the learner yields a soft weight of 0.583 and reorders soft first; on the 77 real pairs,
always-soft against always-natural is 7.5650 / 7.5948 — a global style prior is worth nothing or a
small loss. The log itself could not have trained anything better: `perception_hash` is null on 12
of 12 rows, `subsequent_manual_edits` — which `docs/RECIPE-SCHEMA.md` calls the most valuable field
in the system — is present on 1 of 12, and the normal workflow of applying a look to a shoot and
exporting records **no rows at all**.

### What is kept, and why

`PreferenceStore` and `PreferencePick` stay. Recording which candidate was exported costs nothing,
the store's history-truncating bug was just fixed, and the record is honest. But it is now
explicitly a **log with no reader**, and the release notes say so. If a reader is ever built, the
Settings pane disclosing the log is a prerequisite of that work and not of this decision.

### What replaces it

The thing the loop was for — a photograph opening in the look that suits it — turns out not to need
learning at all. `pick-probe` (`docs/EVALUATION.md`) measured that **shadow structure predicts which
look wins**: frames with more, deeper shadow are the ones where the photographer pulled contrast
down, replicated across both corpora. That is a property of the frame, not of the user, so it
belongs in the engine where every parameter is computed from measurements — which is where this
project already keeps its decisions.

The owner's accompanying call: a photograph **may** open in something other than Natural, but only
above a margin calibrated on the harness, and only if the app says on screen that it chose. Below
that margin the ordering of the other candidates may change and the opening frame may not.

### What would reopen it

Evidence that a per-user signal beats the measured per-frame rule — which is a comparison that can
now actually be run, because `engine-ranked` and the shadow rule give it something to be compared
against. Not before.

---

## D19 — The engine stops reading the model's defect claims · **Decided 7 August 2026**

**Status:** decided, shipped in 0.8.0. `problems[]` had nineteen readers in `RecipeEngine` and
now has none. The field, the parser and the prompt are untouched, so stored reads keep decoding and
nothing in the schema changed. It survives in the scene-summary line the app shows the user, on
the same display-only terms as `notes` — but no engine decision branches on a claim any more.

This does not weaken non-negotiable #1; it is that rule applied one level further out. The rule
exists because a small model cannot estimate a magnitude. What 0.8.0 measured is that on this
corpus it cannot reliably estimate a *defect* either, and a categorical claim about clipping is
still an unverifiable number wearing a word.

### Why, on the numbers

77 real capture/edit pairs, same binary, same pixels, only the perception JSON varying:

| arm | engine-default | engine-best | frames >1 ΔE worse than doing nothing |
|---|---|---|---|
| the shipped model's real reads | 7.670 | 7.027 | **13** |
| the readers deleted — what shipped | 7.466 | 6.74 | **3** |
| doing nothing | 7.887 | — | — |

⚠️ `docs/EVALUATION.md` reports 7.502 / 6.757 for what looks like the same thing. It is not
quite: that arm **empties the field in the input JSON** and leaves the engine's branches
standing, so measured terms that were ORed with a flag still behave slightly differently. This
row is the shipped change — the readers themselves deleted. Both land in the same place and on
the same ruined-frame count; quote whichever you mean and say which it is.

The mean is the wrong instrument and reporting it alone would have hidden this: the read is a
high-variance, zero-mean perturbation (paired difference −0.143, t = −0.93, bootstrap 95% CI
[−0.443, +0.151], sign test 38 better / 39 worse). What the deletion changes is how many
photographs come out **ruined** — 13 to 3 — which no corpus mean will ever show you.

The claims and the measurements were not describing the same photographs. `crushed-shadows`:
claimed on 12 frames, measured on 1, overlap 0. `haze`: 22 / 3 / 0. `blown-highlights`: 0 / 3 / 0.
`ImageStatistics` measures every one of these properties exactly.

Checked leave-one-shoot-out, which is why this lands where the per-frame chooser did not: it
improves on both shoots independently (Wedding 7.6362 → 7.3791, Cannon Beach 7.7438 → 7.6576), so
the gain is not one event's worth of frames.

### What a better model would not fix

A **correct** read is also worth nothing here. A hand-written read of 12 frames, grounded on
measured clipping, lands on top of the constant arm (8.991 vs 8.971) rather than above it. And
replacing scene, lighting, contrast range, direction, intent, count, placement and notes with
fixed constants costs 0.05 ΔE. `subject.present` and `subject.type` are what the perception read
is actually worth — which is the part that steers masks, and the part worth spending on.

### Two consequences worth stating plainly

- The exposure leave-alone guard is now unconditional. It was `!flagged && median >= 0.30 &&
  median <= 0.60`, so an `underexposed-subject` claim — made on 42% of a real corpus — pulled
  ordinary frames back into the rule, and on 17 of 77 the net effect was to **darken** the
  picture. The deletion fixes that by accident.
  **Stale since, and corrected 24 Sep 2026 (engine 0.7.5):** a measured dark subject was later
  allowed to re-open the guard, and when that subject was metered SKIN it re-opened it for a
  correctly exposed darker-skinned person and not a lighter-skinned one — D20's mechanism on the
  whole frame. Skin no longer re-opens it, and a re-open can only lift. See EVALUATION.md, "Five
  engine bugs from the render audit".
- `soft-focus` clarity damping is the one capability lost. `FocusMeasure` could restore it as a
  measurement; nobody has priced the per-frame cost.

### What would reopen it, and what was already tried

Deriving these flags from statistics instead was built and measured (7.353) and is **not**
shipped: its held-out evidence was uncontrolled against base rate, the synthetic benchmark
disagreed about where the flags fire, and most of its margin came from the one flag that works by
disabling the guard above. Do not rebuild it against two shoots. A corpus spanning more events is
the prerequisite, not a better prompt.

---

## D20 — A metered face lift is capped, and the cap costs ΔE on purpose · **Decided 7 August 2026**

**Status:** owner decision, shipped in 0.8.1. When `subjectLuma` came from a metered face, the
subject-mask lift caps at 0.25 EV (`faceLiftCapEV`).

### The mechanism, which nobody intended

`LocalMasks` prefers metered **skin** for `subjectLuma` when a face is present, and `subjectMask`
then sizes the lift as half the gap from that value to the **frame median**. So the rule measures
how far a person's skin sits from the average brightness of their own photograph — and a
darker-skinned subject measures further from it *while correctly exposed*. The prescribed lift is
therefore larger for them, and the visible result is skin lightened toward a lighter norm.

Reported from real use on a frame of a person in front of Haystack Rock: skin luma 0.160, frame
median 0.41, giving subject-mask `exposure_ev` +0.56 and shadows +35. `bg-probe` measured this
photographer's own median subject lift at +0.40 EV, so the engine was lifting a face harder than
the photographer does by hand.

Metering rather than classifying was the right instinct — the engine never branches on skin tone
and still does not. But metering only avoids *naming* the tone; it does not stop a frame-relative
target from acting on it.

### Why a cap rather than a better rule

No single photograph can separate "in shadow" from "darker skin". So the engine stops trying to,
and stops short instead: where it knows least, it commits least. 0.25 EV is deliberately under the
photographer's measured median, so the cap can only ever leave a face closer to how it was
captured than to a target.

### The cost, not buried

On the 77 real pairs the cap touches 37 frames — 10 better, **27 worse** — and engine-default goes
7.43 → 7.48. That is expected and accepted: the reference is one photographer's own edits and they
lift subjects harder than the cap allows. The corpus is one photographer and two events, so it
**cannot price the thing being bought**. Ruined frames unchanged at 4, no-op fidelity 77/77.

This is the one place in the project where a measured ΔE regression was shipped deliberately. It
is here so that a future reader tuning for corpus ΔE does not quietly undo it.

### Not fixed, and named so it is not mistaken for done

The `crushed` branch still lifts toward an absolute 0.24 floor, which is the same conflation with
a harder edge. Validating any of this properly needs a face corpus spanning complexions, which
does not exist. `KELVIN_FACE_LIFT_CAP` sweeps the cap and it is in `tuningSignature`.

## D21 — Blocking work never runs on Swift's cooperative pool · **Decided 21 August 2026**

**Status:** decided, in `Integrations/KelvinPerceptionMLX/Sources/KelvinApp/Offload.swift`. Every
Core Image render, RAW decode, Vision request, export write and file-system pass the app makes goes
through a width-limited GCD lane and is *awaited*; nothing in the app blocks a cooperative thread
any more. The one known exception is the model's token loop, which mlx-swift-lm runs on an
unstructured `Task` of its own that inherits no executor preference (tried, measured: the executor
never ran a job); it is bounded to one at a time by the provider actor and `PoolWatchdog` logs a
fault if the pool ever starves again.

### Why

The installed 0.8.1 was found on the owner's Mac with no windows, sitting in the Dock for three and
a half hours, unable to quit and unable to show a window on a Dock click. The main thread was idle.
All ten cooperative-pool threads (one per core) were parked in `-[CIContext lock]` — nine candidate
renders and a foreground decode, all `Task.detached`, behind a read-ahead RAW decode that was itself
`dispatch_sync`-ing into Apple's RawCamera queue. Swift's pool does not grow; once it is full of
blocked threads no `Task {}` in the process runs again, including the ones SwiftUI needs to finish
quitting or build a new window. A `sample` during ordinary fast browsing on a dev build showed 4–7
of the 10 threads blocked inside Core Image in every one-second window — the deadlock was the
unlucky end of a state the app was in constantly.

After the change, the same 60-key arrow burst over 60 MP RAWs: **0** cooperative threads blocked in
Core Image in any sample, and the app reached the last frame. Lanes: decode 1 (Apple's RawCamera
provider queue is serial, and two RAW renders in flight through one context was the deadlock's
shape), render 2 (a context serialises its own renders; more is threads waiting), vision 1 (Vision
crashes when requests race — already documented at the candidate build), export 1, io 4 for the quick
metadata reads an open waits on, thumbnails 4 and the scan (with hashing) bounded as before — the
thumbnails and the hashing were split off after a soak run found them queueing in front of the EXIF
read `loadPhoto` awaits. The decode lane has its own `CIContext` so a decode can never hold a lock the
preview is waiting on. Stale work is declined at the lane door (`latestRequest`): a burst of arrow
presses used to queue a second of decode per frame you had already left.

### The quit path, which was three bugs

1. Pool exhausted → SwiftUI's termination never completes (above).
2. ⌘Q while the model is generating → `exit()` runs MLX's C++ static destructors under a thread
   still inside MLX → `EXC_BAD_ACCESS` in `CustomKernel::eval_gpu` under `__cxa_finalize_ranges`.
   The process died, as a crash report, on every quit that happened during a read.
3. Nothing cancelled the read-ahead or the in-flight read on quit.

`applicationShouldTerminate` now cancels everything, returns `.terminateLater`, waits up to two
seconds for a *generation* to notice (a model load is not waited for — it cannot be interrupted),
and replies; if the model is still inside MLX after that, or if the reply never comes, the process
leaves through `_exit(0)`, which skips the destructors. Measured: ⌘Q mid-load 0.4 s, mid-sweep
1.4 s, and no crash report in any of the three scenarios.

**Do not reintroduce `Task.detached { blocking call }` "just this once".** The pattern was used in
thirty places and every one of them was reasonable on its own.

## D22 — Closing the window quits, and updates ask · **Decided 21 August 2026**

**Status:** decided, shipped with D21. `applicationShouldTerminateAfterLastWindowClosed` is true.
Kelvin is one window; the owner's report "when I click to quit the app it doesn't always quit, or
it's showing that it's running even though it's not really running" described exactly the ghost
this removes — and, that day, literally the deadlock in D21. With the window gone there is nothing
to keep the process for.

Updates: checks stay automatic and become **hourly** (`SUScheduledCheckInterval` 3600, the shortest
Sparkle allows); installing now **asks** (`SUAutomaticallyUpdate` false — the standard "a new
version is available" sheet). The 27 July stance (silent install) meant nobody ever saw an update
happen, and the install waited on a quit the app could not perform. Owner's words: *it needs to
prompt for updates, so it needs to be looking for updates more often.* Both switches remain in
Settings ▸ General; RELEASING.md and the packaging script say the same thing.

## D23 — Views observe properties, not the object; the root never reads a slider · **Decided 21 August 2026**

**Status:** decided, shipped with D21 on the same branch. `AppState` and `PreviewState` are
`@Observable` (the Observation framework, macOS 14 floor — which the app already had) rather than
`ObservableObject`; every stored property that was *not* `@Published` is `@ObservationIgnored`, so
the set of things that can invalidate a view is exactly what it was. The slider sections and the
footer's temperature readout are their own views; the preview is drawn into a `Canvas`.

### Why, on the numbers

The release notes had admitted for three versions that "the edit panel can stutter while a render or
scene read is in flight". Profiled with `make trace` (an automated 200–400 step drag) plus `sample`
of the main thread, the stutter was never the render: it was SwiftUI rebuilding the **whole window**
on every tick of every slider, because `ContentView.body` — which composes the sidebar, the footer
and the filmstrip inline — read `appState.edit`, and under `ObservableObject` every `@Published`
change invalidates every observer anyway.

| step | median stall per tick | what the profile said next |
|---|---|---|
| start | 261 ms | 68% histogram render on the main thread (D21 moved it) |
| histogram off | 187 ms | 23% root body, 22% `applyButtonLabel` → `ShootLook.covers` standardising 874 URLs |
| `@Observable` | 162 ms | 11% `cachedReading` doing a disk read per filmstrip cell |
| + covers fast path, reading memo | 124 ms | root body still per tick — the sliders were inline |
| + slider sections / temperature readout as views | 116 → 60 ms | root body 11× per 200 steps; 37% `sizeThatFits` from the Image swap |
| + Canvas preview | **~57 ms, worst 0.2 s** (was 2.8 s) | Core Animation commit and the dragged slider itself |

### The rule this leaves behind

A view that reads a property that changes per tick must be *small*, and it must not be the root. When
adding a readout of live edit state, give it its own `struct`; the cost of the alternative is the
window. The drag harness prints "root body evaluations during the run" — compare it to the step
count; if they match, something inline is reading the edit.

**Tried and not kept:** a `CALayer` with the render's `CGImage` as `contents` instead of the `Canvas`
— same numbers, more code. `EquatableView` around the slider row — declined by SwiftUI for views
holding dynamic properties (the comment on `ToneSlider` already recorded this).

## D24 — The per-frame opener is built, margin-gated, and ships inert until calibrated · **Calibrated 28 August 2026 — stays off**

**This implements the ruling D18 already recorded**, not a new decision: a photograph may open in
something other than Natural, but only above a margin calibrated on the harness, and only if the
app says on screen that it chose. What was missing was the machinery and the instrument; both now
exist. What is still missing is the calibration, which needs the owner's corpus — so the rule
ships **disabled**, and every photograph opens exactly where it opened yesterday until
`KELVIN_OPENER` is set.

### Why this is the thing to have built

The harness's own numbers, all previously recorded in `docs/EVALUATION.md`: picking the right
candidate is worth **0.61 ΔE** (`engine-best` 7.027 vs `engine-default` 7.670) against 0.10 for
any roster change, and the opener was structural — `engine-default` *was* `engine-natural` on
100% of frames. `pick-probe` found exactly one measurable thing that separates Soft-wins from
Natural-wins and replicates on both corpora: shadow structure (`shadowRegion` AUC 0.714/0.657,
`shadowMass` 0.669/0.680). That is a property of the frame, not the user, so it belongs in the
engine — which is D18's "what replaces it" paragraph, built.

### The shape

- **`OpeningRule`** (Engine): may suggest one style (`KELVIN_OPENER`, e.g. `soft`) when the
  frame's source statistics clear BOTH floors — `KELVIN_OPENER_REGION` (default 0.30) and
  `KELVIN_OPENER_MASS` (default 0.06). The two-floor AND is the margin; the defaults sit above
  the measured Soft-group means (0.255 / 0.050), so an enabled-but-untuned rule commits least
  where the evidence is thinnest — the same posture as D20's cap. They are starting points for
  calibration, not calibrated values.
- **Precedence unchanged** (D13): a hand edit, a per-frame override and the shoot's look all
  outrank it. The rule refines only step 4, the engine's own ranking, and it is routed through
  `CandidateCurator.resolve` as a request — so a suggestion the curator culls for a frame falls
  back to Natural exactly as before the rule existed. It chooses among the curated set; it never
  changes the set.
- **The app says it chose.** `ShippedCandidates.Composition.openedByMeasurement` carries the
  fact; the app shows a line under the candidates ("Opened in Soft — Kelvin chose it from this
  frame's measured shadow structure") and says the same in the status line. No disclosure, no
  off-Natural open — that was the condition, and it is wired as one flag so it cannot drift.
- **Sweepable without a rebuild**, in `RecipeEngine.tuningSignature` (constant `off` while
  disabled, so floor sweeps with the rule off cannot thrash the resolved-recipe cache).
- **`kelvin-cli opener-probe`** prices any floor grid against an existing eval report without a
  re-render: resulting `engine-default` mean, fire count, helped/hurt, worst single frame. Read
  the worst frame before the mean — D19's lesson is that a zero-mean perturbation can still ruin
  photographs.

### What flipping it on requires, deliberately left to the owner

1. `opener-probe` over the paired corpus to choose candidate floors, held out per
   `docs/EVALUATION.md` "Calibrating a constant".
2. A `KELVIN_OPENER=soft … kelvin-cli eval` confirmation on both corpora — a change that improves
   one at the other's expense is a taste call, not a defect fix.
3. Honestly: a corpus spanning more than two shoots. The signal replicated across both existing
   corpora, but 63 usable frames from one photographer is the same evidence base this project has
   declined to calibrate on twice before (D19's statistics-derived flags, the halo discriminator).
4. Then defaults changed in code, with the evidence cited — not an env var left set on one
   machine.

### What would kill it

The floors failing to replicate on a third shoot, or the confirmation run showing the curator's
veto is doing all the work (fires mostly on frames where Soft was culled anyway). Either outcome
gets recorded here and the rule stays off; the machinery costs nothing while disabled.

### Calibrated 28 August 2026 — and it stays off

Both corpora rebuilt (77 pairs, 54 degradations from nine edits the paired corpus excluded),
`opener-probe` fixed first so it prices the rule that ships (curation's veto honoured; shadow
statistics read off the same 768 px proxy the app reads), then every floor pair priced and the
defaults confirmed end to end through `eval`.

| corpus | engine-default today | with `KELVIN_OPENER=soft` at 0.30 / 0.06 | fired | helped / hurt | worst frame |
|---|---|---|---|---|---|
| paired (77 real edits) | 7.48 | **7.44** | 6 | 4 / 2 | +1.60 (`_DSC6714`) |
| degradation hold-out (54) | 8.09 | **8.18** | 7 | 2 / 5 | +3.01 (`_DSC6550-3__dull`) |

On the photographer's own edits the swap helps at **every** floor pair in the grid (net −1.9 to
−20 ΔE across the corpus; loosest floors help most). On the hold-out it hurts at every floor
pair but one (0.30 / 0.02, −1.9), and the worst single frame is +3 ΔE — D19's failure shape, a
mean that hides a ruined photograph. That is the first kill condition above, met on the first
attempt: the signal is real on one photographer's shoots and does not survive a corpus built
differently. The owner's direction was to decide rather than leave it open, so the decision is
**the rule ships inert, as built**: `KELVIN_OPENER` stays unset, the machinery and the instrument
stay, and the next evidence that could reopen this is a paired corpus from a third shoot —
not another sweep of these two.

## D25 — Soft-focus clarity damping returns as a measurement, switched off until priced · **Built 28 August 2026**

D19 named this the one capability genuinely lost when the model's `problems[]` readers were
deleted, and said `FocusMeasure` could restore it at a per-frame cost nobody had priced. It is
restored exactly that way: `localContrast` damps clarity by the old 0.6 when a
`FocusMeasure.Reading` says the frame is soft — texture and every other lever untouched, and an
*unmeasurable* frame is not damped, because unmeasurable is not blurred (`FocusMeasure`'s own
rule, honoured rather than re-derived).

**`KELVIN_CLARITY_FOCUS=1` turns it on; the default is off**, because the cost question D19 left
open is still open — the reading renders the proxy to a 384-grid and walks it, and that price
belongs to a measurement on the owner's machine (`kelvin-perceive bench-load` already times
`FocusMeasure.read` on the proxy, so the instrument exists). The switch is in `tuningSignature`.

The one rule the wiring enforces, because it is the one that can rot silently: **every path that
generates candidates measures the reading the same way** — `FocusMeasure.engineReading(for:)`, on
the same proxy the frame's statistics were computed on. All eight production call sites (compose,
the app's open and export paths, the CLI's, kelvin-perceive's) go through it, so the canvas, the
export and the harness cannot disagree about whether a frame was damped. A ninth call site that
passes nil while the switch is on would reintroduce exactly the canvas/export divergence
`ShippedCandidates` exists to prevent; go through the helper.

Flipping the default on needs: the bench price, and a corpus check that the damping helps —
which needs soft frames in a corpus, i.e. a blur degradation arm, which does not exist yet.

**Priced 28 August 2026:** `kelvin-cli bench-load` on a 60 MP ARW (`_DSC6516`, idle machine)
puts `FocusMeasure.read` at **41.7 ms** on the 768 px proxy — against 347 ms for the subject and
sky masks and 790 ms to build the proxy itself, inside a load path that already costs ~1.6 s.
Cost is not the gate; it is a rounding error. What still gates the default is the second half of
the sentence above: nothing in either corpus is soft, so "does the damping help" cannot be
measured until a blur degradation exists. The switch stays off for that reason alone.

**Measured 22 September 2026, and it stays off.** The blur arm now exists
(`kelvin-cli corpus-degrade --arms soft`: `soft-focus` at 0.25% and `missed-focus` at 0.6% of the
short edge, 9 photographs × 2 = 18 entries, Vision-read). With `KELVIN_CLARITY_FOCUS=1` the damping
fired on 14 of 18 and made **every style slightly worse** — +0.007 (Soft) to +0.015 (Airy) ΔE,
never better on more than 4 frames of any style, worst +0.039. The opener (Natural) cannot move:
it is corrective and carries no clarity to damp. Both sharp corpora are untouched, as they should be.

The caveat, stated so nobody over-reads it: the reference is the SHARP original, so an instrument
scoring distance to it rewards adding local contrast back to a blurred frame. It measures "does
damping bring the frame closer to what was in focus" (no), and cannot measure what D19 lost the
flag for, "does clarity make a soft frame look crunchy". That is a look question — pictures, not a
table — and it has not been asked. Until it is, off; the code costs nothing while off.

## D26 — A levels-style range stretch for flat frames · **Decided 28 August 2026** (schema addition; the owner approved the day's decisions in bulk)

**The gap this closes is already measured and recorded** (D-tone-1, "a real gap, recorded not
tuned away"): with the tone controls behaving truthfully, the engine is measurably *worse than
doing nothing* at recovering a genuinely flat frame — 11.8 ΔE vs 8.9 on the synthetic benchmark,
12.3 vs 9.6 on a real photograph — and `EngineBenchmarkTests` asserts that floor with the gap
cited. The cause is structural, not a constant: `whites`/`blacks` bend the QUARTER tones of a
curve pinned at 0 and 1, so nothing in the recipe can map a compressed 0.235…0.764 range back out
to 0…1. A flat frame gets its midtones redistributed instead of its range restored.

This is a schema change, which CLAUDE.md says never happens without a conversation. This entry is
that conversation's written half.

### Proposal: a new optional field, not a reinterpretation

Two optional numbers on `GlobalAdjustments` — working names `rangeLow` / `rangeHigh`, normalised
input black/white points, absent meaning 0 and 1 — rendered as a linear remap
`(x − low) / (high − low)`, clamped, in the display-referred tone stage **before** contrast, so
the contrast pivot sees the restored range rather than the compressed one.

- **Absent = no-op, by construction.** Old recipes decode unchanged and render byte-identically;
  the all-neutral no-op invariant gains one more case in `NeutralNoOpTests` rather than an
  exception. No stored edit changes meaning, which is what rules out the alternative below.
- **The renderer is trivial and testable** — an affine per-channel remap (`CIColorPolynomial`
  suffices), unlike the `CIToneCurve` endpoint attempt D-tone-1 records: moving the luma curve's
  outer control points made the gap far *worse* (29.9 ΔE) because the spline does not behave as a
  levels stretch, and it was reverted. That dead end is why this needs a first-class field.
- **The engine fires it from measurement only**: when `dynamicRange` is below a flat threshold,
  stretch toward the measured `blackPoint`/`whitePoint` with a recovery fraction and caps, all
  env-sweepable and in `tuningSignature`. It must damp `pointPlacement` the way `curveDamping`
  stops the S-curve double-counting the endpoints — two mechanisms both restoring range is how a
  flat frame becomes a crunched one.

### Rejected alternative: reinterpreting the existing endpoints

No new field, `whites`/`blacks` become a true range stretch. Rejected because it silently
re-renders every stored edit — the same recipes produce different pixels under the new engine,
which breaks the promise that a recipe on disk is a description of a look. A schema *addition*
with a neutral default is the version of this change that leaves existing work alone.

### Built and measured, 28 August 2026

Shipped as proposed: `range_low` / `range_high` on `GlobalAdjustments` (absent = 0 and 1, so every
older recipe decodes unchanged; `NeutralNoOpTests` and `RangeStretchTests` pin the no-op),
rendered as `CIColorPolynomial` + clamp first in the display-referred stage, fired from
`RecipeEngine.RangeStretch.placement` in the shared corrective baseline every candidate goes
through — and in `RecipeEngine.recipe` — with the endpoint levers yielding by the stretch's load.

Two things the first measurement taught, both in the code now. The stretch has to live in
`CandidateGeneration`'s baseline, not only in `RecipeEngine.recipe`, because the app never calls
the latter — the first eval moved **zero** frames. And it has to be sized on the range the exposure
lever *leaves*, not the range the source had: sized on the source, an underexposed frame had its
white point restored twice (`_DSC6550-3__underexposed` 1.6 → 5.7 ΔE; now 1.6 → 1.9).

The constants are property-chosen, not swept: at full recovery the measured black point lands on
0.02 and the white point on `whitePointTarget` — the two targets the endpoint levers already aim
at — fading in below `dynamicRange` 0.65 (`KELVIN_STRETCH`, `KELVIN_STRETCH_DR`, both in
`tuningSignature`). Then measured once, on both corpora, against reports taken before the change
on the same binary:

| corpus | engine-default before | after | frames moved | helped / hurt | worst hurt |
|---|---|---|---|---|---|
| paired (77 real edits) | 7.48 | **7.35** | 6 | 6 / 0 | — |
| degradation (54) | 8.09 | **7.04** | 23 | 18 / 5 | +1.55 (`_DSC6892__overexposed`) |
| ↳ `flat` rows | 8.14 | **3.60** | | | |
| ↳ `underexposed` rows | 9.28 | **7.51** | | | |

The benchmark's flat case, asserted as a gap since D-tone-1, flips: engine 4.35 ΔE against 8.86
for doing nothing (it was 11.8). The assertion now pins the fix. The five hurt frames on the
degradation corpus are all under 1.6 ΔE and none is a `flat` row; the paired corpus, which
penalises under-editing, moved only in the right direction. `ablate` gains a `range` lever, and
`kelvin-cli engine` prints the statistics it read, so "why didn't it fire" is one command.

### What decided it worked (as written before the build)

The benchmark's flat case dropping below the naive-auto floor it currently cites (the assertion
flips from documenting the gap to pinning the fix), no regression on the paired corpus (a stretch
helps against untouched originals by construction, so the degradation corpus alone cannot
validate it — D-tone-1's own lesson), and `ablate` showing the new lever earning rather than
costing on real pairs. Not proposed: touching clarity/texture/vibrance spaces, which D-tone-1
already scoped out at ~5 ΔE of measured cost.

---

## D27 — The scene is read by Apple's Vision framework; the bundled model is retired · **Decided 22 September 2026**

Owner direction the same day: *"I want to move towards iPhone support"*, and on the model, to use
the Apple tools and pipelines available rather than carry the 1.72 GB of weights. The decision was
delegated ("you can make the good decisions") and taken on the measurement below.

**What changes.** `VisionPerceptionProvider` (KelvinCore) is the perception provider on every
platform. It answers the two fields the engine's output depends on — `subject.present` and
`subject.type` — from Vision's face, body and animal detectors and its image classifier (for
natural features: cliff, rocks, waterfall, arch, island, …), and leaves every other field at the
constant read `conservativeRead` already shipped. The scene-summary line is written from the
classifier's labels. The MLX model, its weights and `KelvinPerceptionMLX`'s provider leave the
shipping path; D-model-4's bundling is superseded.

**Why.** EVALUATION.md had already shown ("What the perception read is worth") that eight of the
model's ten fields are worth 0.05 ΔE as constants and that its `problems[]` did harm (D19). This
decision is the other half: whether the two fields that DO matter can come from detectors. Measured
on the rebuilt corpora (engine 0.7.0, `kelvin-cli vision-label`, same binary, only the perception
folder differing):

| read | paired (77) engine-default | frames better / worse than the model | degradation (54) engine-default | better / worse |
|---|---|---|---|---|
| the model (Qwen3.5-2B, 4-bit) | 7.355 | — | 7.044 | — |
| constant | 7.426 | 34 / 43 | 6.406 | 37 / 17 |
| **Vision, subject only** | **7.272** | **51 / 26** | 6.678 | 37 / 17 |
| Vision + classifier scene | 7.372 | 30 / 47 | 6.561 | 38 / 16 |

Mean difference against the model, paired bootstrap 95% CI: Vision **−0.083 [−0.139, −0.023]** on
the pairs and **−0.365 [−0.720, −0.092]** on the degradations. **Vision is the only read that beats
the model on both corpora with an interval excluding zero.** The constant read wins the degradation
corpus — which rewards doing less, its known bias — and loses the pairs, which is exactly where the
subject lift earns its keep. Ruined frames (engine-default more than 1 ΔE worse than doing
nothing): model 2 / 7, Vision 3 / 5.

The classifier's scene mapping (`sceneFromClassifier`) is measured worse on the pairs and ships
off: a confident scene can switch the sky lever off on an outdoor frame, where `.other` leaves it on.

**What it buys.** A read in ~0.1 s instead of 4.5–6 s (77 frames labelled in 7 s, decode
included); no ~15 s warm-up and no 1.6 GB resident model; a Mac download that drops from ~1.5 GB to
tens of megabytes; and an iPhone app that fits every iOS 17 device rather than 8 GB ones — the
memory risk the iPhone feasibility audit ranked first. Deterministic, like the engine: the same
pixels give the same read on every run, with no model revision to pin.

**What it costs.** The scene sentence is plainer (classifier labels, not a model's sentence), and
the pitch loses "a vision-language model reads your photo" — which the measurements say was never
where the value was. Non-negotiable #1 holds more strictly than before: the classifier's
confidences decide a category inside the provider and never reach the engine.

**What would reopen it.** A perception field the engine starts to read that detectors cannot
answer, measured on both corpora. Apple's Foundation Models framework is the candidate for any
display-only prose, never for an engine input: it changes with the OS, so an engine that read it
would stop being reproducible.

---

## D28 — HDR export from the RAW's own headroom · **Decided 23 September 2026** (on the owner's look at samples on an HDR screen)

**What.** An optional HDR export: one HEIC whose base image is the SDR edit every viewer shows, plus a
gain map an HDR display applies (`HDRDelivery`, `kelvin-cli hdr-probe`). Nothing in the app calls it.

**How it is built, and why this way.** The renderer is display-referred — its tone curves end at white
— and every recipe and every corpus number is about that SDR photograph. Re-deriving the pipeline in
extended range would change every edit. Instead the HDR rendition is the SDR EDIT given back the RAW's
own highlight headroom: Apple's decoder releases what the sensor held above white
(`CIRAWFilter.extendedDynamicRangeAmount`, 0–2), and the per-pixel ratio EDR/SDR, released only where
the SDR frame is already bright (0 below 50% luminance, full by 90%), capped at 4× and softly blurred,
multiplies the edit. Everything the edit decided below white stays as it decided.

**Two traps found building it** (both measured, both in the code's comments): `CIDivideBlendMode`
divides the input by the background — the other way from how it reads — and, like the blend modes,
clamps its result to 1, so the quotient is taken of an eighth of the EDR value and scaled back. And the
EDR decode tone-maps differently all the way down, so the unweighted ratio put an 8× gain on shadows.

**Measured so far.** An overcast Cannon Beach frame has no headroom to give (decode peak 0.654 → 0.676
at maximum EDR) and correctly gets no gain map. A sunlit Sunriver frame (`_DSC3965`) decodes to 3.57×
white and gets highlights up to 4×. ~5 s per 60 MP frame.

**Decided.** The owner looked at `_DSC3965` in Natural and Vivid on an HDR screen: "Images are
good." It ships as an export option — the Mac's export panel ("HDR highlights from RAW files",
on by default, enabled for HEIC), and the iPhone's Save and Apply to More (always HEIC). A non-RAW
source, or a RAW with no headroom, writes an ordinary SDR file; every viewer without HDR sees the
edit exactly as chosen. Written by `ImageWriter.write(hdr:)`, so the export's metadata, size and
colour-space rules and its atomic write all apply unchanged.

**What decides it.** Whether the result looks like the photograph on an HDR screen — the owner's eye,
on samples sent 23 September — not a ΔE, since the references are SDR. Open questions for that look:
the 4× cap, the 50–90% release ramp, and whether it should be the default for RAW exports or a toggle.
If it passes, it ships as an export option on Mac and iPhone (iOS 18+/macOS 15+ write gain maps).

---

## D29 — A shoot's look carries its creative look, not its sliders · **Decided 24 September 2026** (amends D13; built under the owner's instruction to build the feature — "build it all")

**What was wrong.** "Apply to shoot" carried only the style. A photographer who chose Soft + Portrait
film on the hero frame got Soft on every other frame, with the film look silently dropped — the
status line said "This shoot is in Soft", which was true and was not what anyone had chosen. D13's
record stored "a style id and nothing else", and the creative looks (`LookPreset`: Portrait film,
Mono, Selenium, Teal & orange…) were simply not in it.

**The record now stores the style id and the look preset id.** `ShootLook` gains `lookId` for the
shoot and `overrideLooks` beside `overrides`; both are optional on the wire and read with
`decodeIfPresent`, so every record already on disk decodes unchanged and means exactly what it
meant (a style, no look). `version` stays 1 — the change is additive, an older build reads the
style and ignores the look, and nothing branches on the number. An **override is a whole choice**:
a frame singled out with no look gets no look, rather than inheriting the shoot's.

**Why D13's objection does not apply.** D13 forbade carrying one frame's *sliders* — `manualTweaks()`,
the offsets dialled on the hero — because that is copying, not adapting. A look preset is not that.
It is a fixed, named creative choice, the same kind of decision as the style, and it is composed
onto each frame's *own* resolved development by the one rule there is for it
(`LookPreset.applied(to:)`; the canvas applies the same limbs piecewise through the same
`curve(composedOnto:)`). Its deltas season frame 12's Soft and frame 13's Soft, which are
different recipes; nothing measured on the hero frame travels. The hero's exposure, per-band
colour and masks still stay where they were made.

**How it lands.**

- *Canvas:* on a claimed frame with no hand edit, the carried look goes up with the candidate
  (`selectCandidate` → `composeLook`, the body a click on the look runs), including when the curator
  dropped the shoot's style and the frame fell back — a preset is chosen on its own terms, and a
  frame that could not be Soft is still in Portrait film. "Untouched" now means *candidate + carried
  look*, so opening a frame does not turn it into a hand edit (which would outrank the shoot forever
  after); taking the look off or moving a slider over it is an edit, and Reset puts the shoot's look
  back.
- *Export:* `ShootLook.finished` composes the look **after** `ResolvedRecipeStore`'s photograph +
  style resolve, so the cache key is unchanged and switching a shoot's look re-exports from cache.
  Files are named for the look when one is carried, by the same rule the single-photo export uses.
- *Clearing* removes both, and takes a carried look off the open frame and out of cached sessions.

**Precedence unchanged** (D13): a hand-made edit, then the frame's override (now style + look), then
the shoot's style + look, then the engine's ranking. A shoot with no look is still byte-for-byte the
old behaviour.

**Not changed.** The iPhone has no creative look presets — its "looks" are the candidate styles, and
its apply already carries the style plus `LookAdjustments` offsets. That carry is untouched here; it
is being reworked separately ("result matching").

---

## D30 — A hero's hand finish travels as what it did, solved on each frame · **Decided 24 September 2026** (owner: "build it all"; in-project decisions delegated 22 Sep)

**The gap.** D13 made a shoot look carry a style and nothing else, and D29 added the creative look. What
the photographer did BY HAND on the hero — a touch brighter, warmer, the people lifted — still stayed on
the one frame on the Mac, while the iPhone carried it the way D13 forbids: `LookAdjustments` offsets,
"+0.3 EV" added to every frame whatever it needed.

**Now: measure the finish, solve per frame.** `ResultMatch` renders the hero twice — as the app put it
up (style + carried look) and as finished — and measures the difference in a handful of outcome numbers:
L* lightness, tonal spread, warmth and tint on the near-neutral pixels, colourfulness, and the subject's
and sky's lightness *relative to the background*. That `Intent` is what the shoot record carries
(`ShootLook.intent`). On each frame, the style's own levers — exposure, the subject and sky masks,
temperature, tint, contrast, vibrance — are bisected until THIS frame's change measures the same, seen
through the carried look, under a clipping allowance of what the hero edit itself added. A hero nobody
touched has a neutral intent and changes nothing, byte for byte.

**Why this and not the sliders, on the numbers** (`kelvin-cli match-probe`, paired corpus, 76 frames,
mean ΔE to the photographer's own finished edit, lower is closer):

| carry | Wedding (53) | Cannon Beach (23) | all |
|---|---|---|---|
| style only (Mac until now) | 7.38 | 7.05 | 7.28 |
| shoot-wide intent, **solved per frame** | **6.57** | 7.45 | **6.84** |
| same intent, hero's **slider change copied** (iPhone until now) | 7.19 | 8.33 | 7.53 |
| each frame's OWN intent (ceiling of these levers) | 5.29 | 4.91 | 5.17 |

Solving beats copying on 36/53 and 20/23 frames. The mechanism is sound; D13 was right, and now has a
number.

**The caveat the corpus insisted on.** Carrying ONE finished frame's whole Lightroom edit to the rest made
them worse (7.28 → 8.77): a photographer's per-frame edit is mostly per-frame correction — lightness
varies ±5–7 L* frame to frame — and only part of it (Wedding's lower contrast, lifted people) is the
shoot's intent. On Cannon Beach no part of it was consistent, and carrying anything hurt. In the app the
thing carried is different in kind — a deliberate adjustment ON TOP of Kelvin's own per-frame
development, not a whole edit — but whether it is meant for the shoot is the photographer's call, so:

- **Visible and switchable.** "With my adjustments" sits beside Apply whenever the open frame has been
  adjusted; the status line names the hero; `carryAdjustments` turns it off without forgetting it.
- **Checked before export.** The shoot check (D31) previews the carried result on the frames least like
  the hero — where a carry that should not have happened shows.

**Precedence unchanged**: hand edit, override (style + look + its own intent, or none), shoot, engine.
An override never inherits the shoot's intent, a new apply is a new choice (the previous hero's intent is
dropped), and an intent that no longer decodes costs the carry, never the shoot's look.

**What does not travel**: the hero's exposure value, its masks' geometry, its per-band colour, its crop.
Only outcome differences, and every number that reaches a frame is solved on that frame.

---

## D31 — A look is seen on the shoot's hardest frames before it is applied to them · **Decided 24 September 2026** (owner: "build it all")

The sentence ends "and the chosen one carries across the shoot", and the choice was made on one frame.
A look chosen on a well-lit hero reached the night end of the same shoot unseen; the first sight of it
was a folder of exports. With D29 and D30 carrying more of the choice, that got more expensive.

**Now Apply shows the shoot check first** on a shoot of more than eight frames: up to four frames, large,
in the look about to be applied — style, carried creative look and matched hand finish — each with the
reason it was picked ("Much darker", "Warmer light") and, where the curator will drop the style for that
frame, the style it will open in instead. Apply from the sheet commits; Cancel changes nothing.
"Check before applying" turns it off.

**Chosen by measurement** (`ShootCheck.pick`): each frame placed by the strip's cached thumbnail in a
space of brightness (stops from mid grey), shadow mass, highlight clip, and the light's colour on the
engine's own cast estimator; greedy farthest-point sampling from the hero, stopping early rather than
padding with near-duplicates, so a uniform shoot honestly says there is nothing to check. Frames evicted
to iCloud are left out — previewing one is a download. A 400-frame shoot is sampled evenly to 160.

**What each tile shows is the export's own path** (`adaptedRecipe` → `matchedRecipe` →
`ShootLook.finished`), so the check cannot preview something export will not write, and the resolve it
pays for is the cache the export then hits.

**Not built:** a count of fallbacks across the whole shoot. Knowing it means resolving every frame, which
is the export's work; the check reports fallbacks on the frames it shows.

---

## D32 — Tap-to-segment masks store taps, regenerated from the file · **Decided 24 September 2026** (schema addition; the owner's instruction: "let's implement")

**The gap.** The wand (`Mask.region`, `RegionGrow`) selects by colour, so it leaks wherever the thing
clicked touches its own colour: on `_DSC6390` a tap on the left sea stack runs along the surf into
Haystack Rock. `SubjectInstances` is object-aware but offers only what Vision finds salient, and skips
both smaller stacks. macOS 27 / iOS 27 ship Apple's iterative segmentation
(`GenerateIterativeSegmentationRequest`): tap a thing and get the thing, then tap to add a part
and ⌥-tap to take one away.

**The schema: `Mask.segment: SegmentSeed?`**, holding `include` and `exclude` lists of normalised
top-left taps. The mask's `type` is `object` and its `source` is `tap-segment`. The field is
optional, decoded with `decodeIfPresent`, clamped, and capped at 32 taps a list. It is **the taps,
never a bitmap** (RECIPE-SCHEMA #6). Two things made that safe to decide:

- *It regenerates.* The same taps give byte-identical masks run to run. At different sizes they
  agree closely: 768 against 2400 px on `_DSC6390` (seed, one exclusion, one addition) disagree on
  0.04% of pixels. The canvas's 1200 against the export's 2048 disagree on 0.02% (a person,
  `IMG_2278`), 0.06% (a dog, `IMG_1746`) and 0.03% (`_DSC6390`), with identical coverage.
- *Order does not matter.* Adding the taps together after the seed, rather than one perform per
  tap, differs by 0.04%, so two unordered lists are enough.

**How it renders.** The renderer cannot make this source itself, because the request is async and
`Renderer.render` is not. So the caller supplies the bitmap by mask id, and **with no bitmap the mask
is skipped**. It never falls back to a bitmap filed under the type or to another source.

- *Canvas:* segmented on the edit proxy as decoded (the wand's rule: the photograph that was
  clicked), on the Vision lane, cached per mask by taps.
- *Export:* `LocalMasks.measureForDelivery(…, segmenting:)` segments the same taps again on the
  2048 px delivery image, for both the single export and the batch. A mask whose taps come back
  empty is reported with the lost subjects, not written as nothing.
- *CLI:* `kelvin-cli render` does the same.

**D21, and the one exception it now carries.** The request is async-only, and it parks the
cooperative thread it runs on. Measured with the pool held to one thread
(`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`), a ticker task went silent for the whole of each
perform. Pinning the task to a dispatch-backed `TaskExecutor` did not help: Vision hops back onto
the pool. It cannot be kept off the pool, so it is kept to **one at a time**.
`ObjectSegmentation`'s functions block their caller on a semaphore, and the app calls them only
from the serial Vision lane. That is the MLX token loop's bargain again. The cost is one pool
thread for 0.12–0.6 s a segmentation, or ~10 s while the model loads.

**Measured against the wand** at the same tap, on the same 1200 px proxies, wand at tolerance 0.10
(`kelvin-cli segment` / `grow`):

| frame, tap | wand | object |
|---|---|---|
| `_DSC6390` left sea stack | leaks along the surf into Haystack Rock | the stack alone |
| `_DSC6390` Haystack Rock | a mottled patch of the green cap | the rock, **plus** the stack beside it (one ⌥-tap removes it) |
| `IMG_1746` dog | scattered patches of fur | the whole dog, with the leash carved out |
| `IMG_2278` a man's dark shirt | the shirt, then out into the tree line | the man, head to shoes, not his neighbour |
| `IMG_2278` Capitol dome | the dome's cap | dome and building |
| `_DSC0140` a cormorant on a buoy | a miss (below minimum coverage) | the bird; one more tap adds the buoy |

The object result was better in every case. It can over-include, as on Haystack, and the answer
is an ⌥-tap, not a tolerance to guess.

**Availability.** Every reference to the request sits inside `#if compiler(>=6.4)` (Xcode 27) and
`#available(macOS 27, iOS 27, *)`. CI's Xcode 16 compiles the feature out. `isSupported` is then
false and the Mac shows the Object button disabled with "Object needs macOS 27", not a button that
does nothing. The first use on a Mac downloads Apple's model (~6 s, measured here), and each launch
pays a model load (~10 s). Picking the tool starts both while the photographer aims, and the status
line says so.

**What it does not change.** `version` stays 1: the change is additive. An older *renderer* ignores
`segment` and has no bitmap for the mask, so it renders nothing there. An older *app* cannot decode
a saved edit containing the new `object` mask kind, which is closed, like `.wand` when it arrived.
It opens that photograph unedited. Taps are coordinates on one frame, so an object mask is not a
capturable preset and does not travel with a shoot's look (D30: masks' geometry stays put).

**iPhone.** `ObjectSegmentation` is in KelvinCore and compiles for iOS, so the core is ready. The
phone app has no masks at all yet: no mask state, no local adjustments, and a `PhoneEdit` that
stores a style and offsets. Tapping to select would be its first mask feature, not a port of this
one, so it is not built here.

## D33 — The on-device Foundation Model reads two things well, and the scene read carries them · **Decided 24 September 2026** (in-project decisions delegated 22 Sep; measured before integrating)

macOS 27 / iOS 27 let apps hand Apple's on-device Foundation Model an image. D-model-3 recorded it as
text-only and D27 reserved it for display prose, "never for an engine input: it changes with the OS".
Two engine bugs made it worth measuring anyway, both caused by D27's constant read: **the sky lever runs
indoors** (the scene is always `.other`, which counts as outdoor, so `SkyMask` found a "sky" in the
Thanksgiving living room and Dramatic/Rich darkened part of the room), and **`warmthIsThePoint` is
dead** (the light is always `indoor-daylight`, so the Fix button offers to correct firelight and
sunsets).

**The read.** `FoundationSceneReader`: guided generation into two booleans and one word from a closed
list — `indoors`, `skyVisible`, `light` (daylight, overcast, golden hour, blue hour, firelight, tungsten,
mixed, flash, night) — on the same 768 px proxy Vision reads, greedy sampling, a fresh session per
photograph, `SystemLanguageModel.default` only (never Private Cloud Compute). No numbers and no free
text: non-negotiable #1 holds.

### Measured first (`kelvin-cli fm-probe`)

115 frames across 21 shoots (beaches, wedding ceremony and reception, a firelit patio, interiors,
sunsets, tulips, aurora, overcast coast), labelled by eye before the model was run; 113 read on the
first pass (two transient `ModelManagerError`s under a load average of 300+, both read fine on the
second).

| field | result | verdict |
|---|---|---|
| indoors | **113/113** — 27/27 interiors, 86/86 exteriors (incl. a car interior, covered porches, firelit patios) | carried |
| sky visible | 101/113 (89.4%); 98/104 excluding ten frames where the sky is a sliver or through a window | measured well — **not carried, see below** |
| light, exact | 58/113 (51%); daylight/overcast is a coin the model always calls "daylight" | not used |
| light, indoors | "tungsten" for **every** room — daylit, flash-lit, lamp-lit alike (9 of 25 right) | never written |
| light, warm outdoors | golden hour 5/5, firelight 7/7, night 2/2 of what it called; nothing outdoors called warm that was not (3 dusk frames missed) | carried |

**Against `SkyMask.detect`** on the same proxies: SkyMask fired on 8 frames with no sky (5 rooms,
including the Thanksgiving frame, and 3 outdoor frames — water, sand, surf) and missed 15 real skies.
Gating it on the model's `skyVisible` would take the false positives **8 → 1 and lose no real sky**.
Gating it on `indoors` takes them 8 → 3 and drops two window skies in rooms, where a sky lever has no
business anyway.

**Determinism:** the same 113 frames read twice gave identical answers, 113/113. **Latency** (this Mac,
load average 300–700 from other work throughout): first read 8.6 s cold, then median 3.0 s, p90 7.8 s;
on a quiet machine 1.2 s steady. Vision is 0.1 s.

### What is carried, and how

`FoundationEnrichment.apply` writes into fields the vocabulary already has — no new category:

- **indoors → `scene: .interior`**, only over the constant `.other`. The sky lever's existing outdoor
  gate (`RecipeEngine.skyMask`, unedited) then does the rest; so do the engine's other interior rules
  (exposure target 0.44, clarity 6, no foliage memory colour, no global dehaze), which were written for
  a model that emitted `interior` before D27.
- **warm outdoor light → `lighting.condition`**: golden hour → `golden-hour`, firelight or night →
  `night-ambient`. That feeds `CraftFix.Reading.warmthIsThePoint`, which the app already calls with the
  read's condition, and it halves `wbStrength` under golden hour as the engine always intended.

`EnrichedPerceptionProvider` is the app's reader (`SceneReader`): the Vision read, then the Foundation
read where available. Where it is not — Apple Intelligence off, an OS before 27, a CI SDK — it is the
Vision provider under the Vision identifier, so stored reads keep being served. A failed Foundation read
returns the Vision read; a cancelled one throws, so it is never stored under the enriched identifier.
Kill switches: `KELVIN_FM=0` (no Foundation read), `KELVIN_FM_INTERIOR=0`, `KELVIN_FM_LIGHT=0`. All are in
the provider identifier (so `PerceptionStore` never mixes arms, and every existing Vision read re-reads
once when the model appears) and in `RecipeEngine.tuningSignature`.

**Read-ahead stays on.** At 1–3 s a read the Foundation read is faster than the retired model the
neighbourhood and Apply sweeps were built for (5–6 s), the loop yields to the photograph on screen, and
`PerceptionStore` means each photograph pays it once, ever.

**The iPhone app stays on Vision alone.** It has no read cache: `Pipeline.resolve` re-reads every frame
of a batch, so it would pay 1–3 s per frame per apply, and the hero's look could be composed on one read
and resolved on another. Wire it when it has a store.

### Paired corpus (77 frames, only the perception folder differing)

The model judged 11 frames indoors (the reception: cake table, dining room — all correct by eye) and
none warm outdoors, so on this corpus only the interior fill moves anything; the light fill is unpriced
here and is a display-and-white-balance change on golden-hour and fire frames only.

| look | Vision | + Foundation | Δ | the 11 interiors: Vision → FM |
|---|---|---|---|---|
| engine-default (natural) | 7.2434 | 7.2416 | −0.002 | 8.528 → 8.516 (3 better / 1 worse) |
| soft | 7.0143 | 7.0109 | −0.003 | 7.670 → 7.646 |
| vivid | 8.8395 | 8.8348 | −0.005 | 11.113 → 11.080 |
| dramatic | 9.5499 | 9.5456 | −0.004 | 11.133 → 11.103 |
| airy | 8.2158 | 8.2089 | −0.007 | 9.081 → 9.033 |
| rich | 8.4995 | 8.4959 | −0.004 | 10.396 → 10.370 |
| warm | 8.6515 | 8.6462 | −0.005 | 9.809 → 9.771 |
| cool | 7.7062 | 7.7024 | −0.004 | 9.722 → 9.694 |
| engine-best (oracle) | 6.5629 | 6.5599 | −0.003 | 7.654 → 7.633 |

Every look improves slightly; no frame outside the 11 moves; ruined frames (engine-default more than
1 ΔE worse than doing nothing) 3 → 3. This is the size D19 would predict for a correct scene read —
the value is not in the mean but in not darkening a room, which a 96 px ΔE barely sees.

### Not carried: sky visibility — an owner decision

The sky judgment measured best of the three as a gate (8 → 1 false skies, none lost) but has no field
to live in; carrying it means a new perception field, which CLAUDE.md reserves for the owner. The
proposal, if wanted: `Perception.sky: SkyJudgment?` with values `visible` / `none`, optional and absent
by default (absent = today's behaviour, so every stored read and hand label decodes unchanged), written
only by the Foundation read, and read in exactly one place — a layer that drops `skyLuma` (and so the
sky mask and the sky-suppressed dehaze) before `localMasks` when it says `none`, behind its own
`KELVIN_*` switch. It would catch the three outdoor false skies `indoors` cannot (water, sand, surf).

### What would reopen it

A frame the interior fill gets wrong in a way a photographer sees; an OS update that moves the answers
(re-run `fm-probe --passes 2` on a hand-labelled list before trusting a new model; the D33 list is
the owner's own photographs and is deliberately not in this public repository); or the iPhone gaining a read store.

---

## D34 — The scene read carries a sky judgment, and a sky the model does not see is not a sky · **Decided 24 September 2026** (revising the CLAUDE.md "ask before adding perception categories" rule, on the owner's standing instruction to revise decisions when the results justify it)

D33 measured the on-device Foundation Model's `skyVisible` as the best of its three judgments and left it
out only because carrying it needed a new perception field, which CLAUDE.md reserved for the owner. On
24 September the owner lifted that ("we can revise decisions even if the decision was reserved for me"),
so it is carried:

- `Perception.sky: SkyJudgment?` — `visible` or `notVisible` (stored as `"none"`), **absent unless the
  Foundation Model judged it**. Every stored read and hand label decodes unchanged, as unjudged. Not
  `case none`: on an optional that is Swift's own absence, and the first version silently wrote "not
  judged" — caught by `SkyJudgmentTests` before it shipped.
- Read in exactly two places, both the sky lever: `RecipeEngine.skyMask` emits nothing when the read says
  `notVisible`, and `ShippedCandidates.compose` does not run `SkyGuard` there (it would otherwise create
  the sky mask the lever just declined). `KELVIN_FM_SKY=0` turns the fill off; it is in the provider
  identifier and the tuning signature through `FoundationEnrichment.signature`.

**Measured** on D33's 115 hand-labelled frames: `SkyMask` put a sky on 9 frames with none (a living room
three times, surf, sand, a lawn, a bird on a field); the judgment removes 7 of them, and of the 54 real
skies `SkyMask` found it loses **none**. End to end through `candidates`: `IMG_1746` and `_DSC3295` carry a
sky mask on 8 of 8 looks with the Vision read, 0 of 8 with the enriched one. The two false skies it keeps
are frames where the model also saw sky at the edge — the ambiguous cases in D33's list.

---

## D35 — The MLX provider and `kelvin-perceive` are deleted · **Decided 4 December 2026** (decision delegated by the owner)

D27 took the model out of the shipping path and kept it as "a research instrument the corpus can
still be labelled with". Ten weeks on, that is the only thing it was: nothing shipped reached it,
and everyone who built the repository paid for it anyway.

**What goes.** `Sources/KelvinPerceptionMLX` (`MLXPerceptionProvider`), `Sources/kelvin-perceive`,
their two products and two targets, the mlx-swift-lm, swift-transformers and swift-huggingface
dependencies, `PerceptionModelSelectionTests` (seven tests of which model id the deleted provider
would load), `scripts/stage-model.sh`, and the `stage-model` and `app-staged` Makefile targets. The
"Metal toolchain" steps leave `ci.yml` and `codeql.yml`. `Package.resolved` drops from seventeen
pins to one: Sparkle, at the same 2.8.1 revision.

**Why.**

- **Nothing shipped reaches it.** `KelvinApp` has depended on KelvinCore and Sparkle alone since
  D27, and no file under `Sources/KelvinApp` imports MLX. The provider's only callers were
  `kelvin-perceive` and a test suite that pinned its default model id.
- **Every build compiled it regardless.** `swift build` and `swift test` in the app package build
  every target, so each contributor build and each CI run resolved and compiled sixteen packages
  and needed the Metal toolchain — an 840 MB download CONTRIBUTING.md had to warn about in its
  first paragraph — for code the app never calls. CodeQL extracted the same sixteen under tracing,
  and the Hugging Face client among them is where eleven of its first twelve alerts came from.
- **`app-staged` tested nothing.** It set `KELVIN_MODEL_PATH` and ran `kelvin-app`, and the app has
  not read that variable since D27. It launched the ordinary app after staging 1.6 GB for it.
- **The documentation had forked.** EVALUATION.md and two `kelvin-cli` hints still told the reader
  to label a corpus with `kelvin-perceive label`, which produces the retired model's read rather
  than the one the app ships. The instruction is now `kelvin-cli vision-label`, the read D27 was
  measured with and the one a user gets.

**What is lost.** Re-running D27's model-against-Vision comparison, or any of the `kelvin-perceive`
benches (`bench-export`, `bench-load`, `compare-measure-edge`), now means checking out the commit
before this one, **`e7670dd`**, where the tool builds as it always did. Source comments and earlier
entries in this file that cite those commands as how a number was produced are left as written: they
record what was run, and rewriting them would make the measurements look reproducible from a tree
that can no longer reproduce them. The comments this change could reach carry a note saying where
the tool went; two it left alone, in `PerceptionStore.swift` and `ContentView.swift`, do not.

**What is deliberately kept, and why.**

- **`PerceptionPrompt`.** No model is handed it any more, but `PerceptionStore.promptSignature`
  hashes it into the key of every stored scene read. Deleting or editing it changes that key and
  re-reads every user's library for nothing.
- **`PerceptionParser`.** Said plainly: the deleted provider was its only caller, so it now has
  tests (`PerceptionSeamTests`) and no production call site. It stays because it is sixty-eight
  lines of dependency-free KelvinCore that compile in no time, and it is the half of the seam any
  future text-emitting reader would need on day one. Deleting it is a smaller, separate decision,
  and this one is about what the build pays for.
- **`PreferenceStore`.** Unrelated to the model: it is D18's pick log, kept there as a log with no
  reader, and this decision does not reopen that one.
- **The `PerceptionModel` guard in `scripts/package-app.sh`.** It refuses a bundle that contains
  weights. With the provider gone it should be unreachable, and an unreachable guard on a release
  script costs one `[ -d ]`; a 1.6 GB directory that reappears in a notarised build costs a release.
- **The directory name `Integrations/KelvinPerceptionMLX`, and the SwiftPM package name.** Both are
  now simply wrong, and are documented as historical where a reader meets them. Renaming touches
  about twenty functional path references (the Makefile, six scripts, both workflows, the CodeQL
  config, the pull-request template) and would collide with the open iPad pull request. A wrong
  name is a cosmetic cost; that rename is not a cosmetic change.
- **The job name `App + perception (MLX)` in `ci.yml`.** Branch protection requires checks by name,
  so renaming the job would silently un-require it. A comment beside it says so.
- **The weight patterns in `.gitignore`.** A checkout from before this decision can still hold
  `Vendor/PerceptionModel`, and those patterns are what stops `git add -A` committing it.

**What would reopen it.** The same thing D27 names: a perception field the engine starts to read
that detectors cannot answer, measured on both corpora. That would be a new provider behind the
`PerceptionProvider` seam, which is untouched, and it would not need this one back.
