import SwiftUI
// @preconcurrency: this file hands CIImages to detached tasks in several places. CIImage is
// Sendable on the macOS 27 SDK and not on the one CI builds against, so those crossings are
// clean here and data-race errors there. See KelvinCore/Render/ImageWriter for the full note.
@preconcurrency import CoreImage
import CryptoKit
import UniformTypeIdentifiers
import Metal
import KelvinCore
import os

// MARK: - Batch export
//
// Every photograph in the shoot that carries a saved edit, rendered with its own recipe. Moved out
// of AppState.swift unchanged; the stored state it uses (`exportTask`, `isExporting`) stays with
// the class, because an extension cannot hold stored properties.

extension AppState {

    /// Start a batch export and remember it, so `cancelExport` has something to cancel.
    func startExport(to directory: URL) {
        // One at a time, genuinely: cancelling the old task and starting a new one left the old
        // one's `defer { isExporting = false }` to run seconds later, under the new export, and
        // the footer flipped back to "Export" while files were still being written.
        guard !isExporting else { return }
        exportTask = Task { await exportEdited(to: directory) }
    }

    /// Stop after the frame being written. A four-hundred-frame export is an hour, and until
    /// this there was no way out of one short of quitting — which, with files being written, is
    /// how half an image ends up under a real name. Files already written stay; the status line
    /// says how many.
    func cancelExport() {
        exportTask?.cancel()
    }

    func exportEdited(to directory: URL) async {
        isExporting = true
        defer { isExporting = false }
        // The batch's first perceive must not queue behind a background read-ahead generation —
        // the loop only yields BETWEEN frames, so without this the person watching the export
        // waits up to a whole generation before frame one starts. Same preemption `loadPhoto`
        // does; the cancelled frame goes back to the head of the queue for later.
        backgroundReadTask?.cancel()
        // `exportScope`, not `exportTargets`: a selection is the scope, the same rule Apply already
        // follows. The button's label is computed from the same call, so what it says and what this
        // writes cannot drift apart.
        let targets = exportScope()
        guard !targets.isEmpty else {
            statusMessage = exportKeepersOnly
                ? "Nothing to export is flagged Keep — press P on the ones you want, or untick Kept only"
                : "Nothing to export yet — edit a photo, or apply a look to the shoot"
            return
        }

        // Refuses to write into the folder the originals live in. `prepare` compares filesystem
        // identity rather than path strings, so a symlink or a /tmp-vs-/private/tmp spelling cannot
        // sneak past it — the same guard batch uses, for the same reason.
        let destination = BatchApply.Destination(directory: directory, onCollision: .uniqueSuffix,
                                                 format: exportFormat, metadata: exportMetadata)
        do { try destination.prepare(sources: targets) }
        catch {
            statusMessage = "Can't export there — \(error)"
            return
        }

        isProcessing = true
        var written = 0, failed = 0, unreadable = 0
        // Counted on the way OUT, not when the recipe is built: a frame that adapted fine and then
        // failed to write is a failure, and counting it here would make the two halves of the
        // summary add up to more than the number of files on disk.
        var adaptedWritten = 0
        var needsReopening: [String] = []
        let size = exportSize, space = exportColorSpace, scheme = exportNaming
        // Read once, before the loop: these name THIS export, and a text field edited mid-run must
        // not split a folder's files across two naming conventions.
        let label = exportLabel
        let prefix = exportPrefix, suffix = exportSuffix

        // PHASE ONE — decide what each frame gets, and where it goes. Sequential, on the actor.
        //
        // Name allocation CANNOT be parallelised. `uniqueURL` resolves a collision by asking the
        // filesystem what already exists, and nothing has been written yet at planning time — so two
        // frames with the same stem would both be told the name is free and the second would clobber
        // the first. Allocated names are therefore tracked in a set and fed back into the same
        // existence check, which is what that parameter is for.
        var jobs: [RenderJob] = []
        var allocated = Set<URL>()
        for (index, url) in targets.enumerated() {
            if Task.isCancelled { break }
            let saved = EditStore.load(for: url)
            // WHICH RECIPE THIS FRAME GETS, and the order is the whole contract:
            //
            // 1. The hand-made edit, rendered from the recipe stored with it. Exact, instant, and
            //    it outranks the shoot's look — see `ShootLook`.
            // 2. Otherwise the shoot's look, ADAPTED to this frame: decoded, perceived, measured
            //    and run through the engine so the style resolves against its own histogram.
            let recipe: Recipe?
            let lookName: String?
            var wasAdapted = false
            if let saved {
                // A sidecar written before recipes were stored cannot be reproduced without
                // re-running perception. Say which ones, rather than exporting something that is
                // not what they saw. NOT quietly downgraded to the shoot look: they edited this
                // frame by hand, and handing back a generated version of it is the wrong answer.
                guard let stored = saved.recipe else {
                    needsReopening.append(url.lastPathComponent); continue
                }
                recipe = stored
                lookName = Self.exportLookName(lookId: saved.lookId, style: saved.styleId)
            } else if editedURLs.contains(url) {
                // Counted, not `continue`d silently: a sidecar that exists but won't decode used to
                // vanish from the arithmetic entirely, and "Exported 0" with no reason attached
                // reads as a broken button — which is exactly how its own developer read it.
                unreadable += 1; continue
            } else if let styleId = effectiveStyle(for: url),
                      let style = CandidateStyle.all.first(where: { $0.id == styleId }) {
                statusMessage = "Reading photo \(index + 1) of \(targets.count)…"
                // The creative look rides on the style (D29) and is composed AFTER the resolve —
                // `ShootLook.finished` says why the cache key stays photograph + style.
                let carriedLookId = effectiveLook(for: url)?.id
                let adapted: Recipe
                do {
                    let resolved = try await adaptedRecipe(for: url, style: style)
                    // The hero's carried finish, solved on this frame through the creative look,
                    // BEFORE the look is composed — exactly as the canvas does it (D30).
                    let matched = try await matchedRecipe(for: url, resolved: resolved, style: style,
                                                          look: carriedLookId,
                                                          intent: effectiveIntent(for: url))
                    adapted = ShootLook.finished(matched, look: carriedLookId)
                } catch {
                    failed += 1; continue
                }
                recipe = adapted
                wasAdapted = true
                // The recipe's OWN label, not the requested style's. They differ exactly when the
                // curator dropped the shoot's style for this frame and it fell back — and a file
                // named for a look it was not given is a lie that outlives the export. A carried
                // creative look names the file instead, by the rule the canvas's export uses.
                lookName = Self.exportLookName(lookId: carriedLookId, style: adapted.label ?? style.label)
            } else {
                continue
            }
            guard let recipe else { failed += 1; continue }

            // THE FRAME'S OWN READ, for the "Describe the photo" scheme. This passed nil, so
            // the panel promised `_DSC0458_interior_overcast_person_soft.jpg` and the batch wrote
            // `_DSC0458_soft.jpg` — the preview and the files disagreed. The read is on disk by
            // now for every adapted frame (`adaptedRecipe` saves it) and for every frame that was
            // ever opened; a frame without one falls back to stem + look, which is the rule:
            // describe only what was actually judged.
            let namingModel = perceptionProvider.activeModelID
            let named = await Offload.run(.io) { PerceptionStore.load(for: url, modelId: namingModel) }
            let out = ExportNaming.uniqueURL(
                in: directory,
                stem: ExportNaming.stem(for: url, perception: named, look: lookName,
                                        scheme: scheme, label: label,
                                        prefix: prefix, suffix: suffix),
                ext: exportFormat.fileExtension,
                exists: { allocated.contains($0) || FileManager.default.fileExists(atPath: $0.path) })
            allocated.insert(out)
            jobs.append(RenderJob(recipe: recipe, source: url, out: out, wasAdapted: wasAdapted,
                                  instanceReferences: Self.instanceReferences(in: saved?.userMasks ?? [])))
        }

        // Leftovers of a write cut off before its rename — a quit through `_exit` mid-frame, a
        // crash — are swept before anything new is written. Ours only, and old only; see the
        // function. A directory listing, so once per export, not per frame.
        await Offload.run(.io, qos: .utility) { ImageWriter.removeStalePartials(in: directory) }

        // PHASE TWO — decode, render and write. Concurrent, and this is where the time is.
        //
        // Measured on 60 MP RAWs with the perception cache warm: 10.3s a frame, of which the pixel
        // work is essentially all of it — 7.2s in the write alone (the render is lazy and is forced
        // there), 1.9s in full-resolution mask measurement, 0.9s in the proxy. Those stages are
        // independent per frame and were running strictly one after another, so a 400-frame export
        // took 68 minutes of a machine doing one thing at a time.
        //
        // ONE AT A TIME, AND THAT IS A MEASUREMENT, NOT AN OVERSIGHT.
        //
        // This ran three frames concurrently on the theory that the stages are independent per
        // frame. Measured on 8 real 60 MP RAWs with the cache warm: 81.6s sequential, 80.2s with
        // three lanes. A 1.7% difference — nothing — because the work is Core Image on a single
        // GPU, and lanes do not multiply a GPU. They queue on the same device and arrive at the
        // same time, having held three decoded 60 MP frames in memory to do it.
        //
        // So the lane count is 1 and the cost is paid honestly. The plan-then-execute split above
        // stays, because it fixed a real filename race that the old inline loop had: name
        // allocation now happens once, sequentially, against a set of what has already been
        // claimed. Raising this number is not a speed-up available to anyone; making the RENDER
        // cheaper is where the time is (`masks (full-res)` is 1.8s of a warm frame and `write`
        // forces the whole graph).
        let format = exportFormat, metadata = exportMetadata
        let hdr = exportHDR && exportFormatId == "heic"
        let lanes = 1
        var completed = 0
        // A shorter window than the scan's: frames here are ten seconds each, not tens of
        // milliseconds, so eight completions is already a minute and a half of evidence — and a
        // long window would keep quoting the cold first frames deep into a warm run.
        var eta = ProgressETA(window: 8)
        var missingSubjects = 0
        await withTaskGroup(of: (result: BatchFrameResult, adapted: Bool).self) { group in
            var next = 0
            func addJob() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask {
                    let result = await Self.renderAndWrite(job, format: format, metadata: metadata,
                                                           size: size, colorSpace: space, hdr: hdr)
                    return (result, job.wasAdapted)
                }
            }
            for _ in 0..<lanes { addJob() }
            // One in, one out: the group never holds more than `lanes` decoded frames at once.
            while let result = await group.next() {
                completed += 1
                eta.recordCompletion()
                switch result.result {
                case .written, .writtenMissingSubjects:
                    written += 1
                    if result.adapted { adaptedWritten += 1 }
                    if result.result == .writtenMissingSubjects { missingSubjects += 1 }
                case .failed:
                    failed += 1
                }
                // Stopped: the frame that was being written has finished (its file is whole —
                // ImageWriter renames into place), and no further one starts.
                if Task.isCancelled { group.cancelAll(); break }
                statusMessage = "Exporting \(completed) of \(jobs.count)…"
                    + (eta.phrase(itemsLeft: jobs.count - completed).map { " \($0)" } ?? "")
                addJob()
            }
        }

        isProcessing = false
        if Task.isCancelled {
            statusMessage = "Export stopped — \(written) of \(jobs.count) written to \(directory.lastPathComponent)"
                + (written == 0 ? "" : " (those files are complete)")
            return
        }
        // When nothing was written, the REASON is the message — "Exported 0" with the explanation
        // trailing after a folder name is how a working feature gets reported as a broken one.
        if written == 0 {
            if !needsReopening.isEmpty {
                statusMessage = "Nothing exported — \(needsReopening.count) of these edits were saved "
                    + "before looks were stored inside them. Open each photo once (it re-saves in "
                    + "the current form), then export again"
            } else if unreadable > 0 {
                statusMessage = "Nothing exported — \(unreadable) saved edit\(unreadable == 1 ? "" : "s") "
                    + "could not be read back. Open those photos once to re-save them"
            } else {
                statusMessage = "Nothing exported — \(failed) failed to render or write"
            }
            return
        }
        var message = "Exported \(written) photo\(written == 1 ? "" : "s") to \(directory.lastPathComponent)"
        // The adapted count is stated separately because the two halves were made differently and
        // someone checking the folder should know which is which: one set is what they edited by
        // hand, the other is the shoot's look resolved per frame.
        if adaptedWritten > 0 {
            message += " · \(adaptedWritten) adapted from the shoot's look, "
                + "\(written - adaptedWritten) from your edits"
        }
        if failed > 0 { message += " · \(failed) failed" }
        if missingSubjects > 0 {
            message += " · \(missingSubjects) without a subject edit — the person or object it was "
                + "drawn on could not be found again at full size"
        }
        if unreadable > 0 { message += " · \(unreadable) unreadable — open those photos once to re-save" }
        if !needsReopening.isEmpty {
            message += " · \(needsReopening.count) saved before this version — open each once to include it"
        }
        statusMessage = message
    }

    /// `resolved` with the shoot's carried finish solved in (D30), or `resolved` itself when the
    /// frame carries none. Cached like the resolve, under a key that names the intent and the look
    /// — a change to either is a different answer, and serving the old one would export the
    /// previous hero's adjustments.
    func matchedRecipe(for url: URL, resolved: Recipe, style: CandidateStyle,
                       look lookId: String?, intent: ResultMatch.Intent?) async throws -> Recipe {
        guard let intent, !intent.isNeutral, ResultMatch.enabled else { return resolved }
        let modelId = perceptionProvider.activeModelID
        let key = "\(style.id)|look:\(lookId ?? "-")|match:\(ResultMatch.signature(of: intent))"
        if let cached = ResolvedRecipeStore.load(for: url, styleId: key, modelId: modelId) {
            return cached
        }
        try await Offload.run(.fetch, qos: .utility) { try CloudFile.materialise(url) }
        // The same proxy route `adaptedRecipe` measures on, so the solve sees the pixels the style
        // was resolved against; the masks are measured on it because the cache hit above skipped
        // the composition that had them.
        let proxy = try await Offload.run(.decode) { () -> DecodedProxy in
            DecodedProxy(image: Self.proxies(for: url, decoded: try ImageDecoder.decode(url: url)).measure)
        }
        let finish = lookId.flatMap(LookPreset.named)
        let matched = await Offload.run(.vision) { () -> Recipe in
            let masks = LocalMasks.measure(in: proxy.image, mattes: CameraMattes.read(from: url)).bitmaps
            return ResultMatch.apply(intent, to: resolved, proxy: proxy.image, maskBitmaps: masks,
                                     finishing: { finish?.applied(to: $0) ?? $0 })
        }
        ResolvedRecipeStore.save(matched, for: url, styleId: key, modelId: modelId)
        return matched
    }
    private struct DecodedProxy: @unchecked Sendable { let image: CIImage }

    /// Resolve the shoot's style against ONE photograph: decode it, read it, measure it, and let the
    /// engine derive this frame's own corrective baseline underneath the style.
    ///
    /// This is the per-frame adaptation that the whole feature rests on, and it is why applying a
    /// look does not copy sliders. Frame 12 was shot into the sun and frame 13 was not; both are
    /// "Natural", and this is where Natural comes out different for each of them.
    ///
    /// **It resolves the style the way the canvas does, curator and all.** This used to build the
    /// requested `CandidateStyle` unconditionally while `loadPhoto` only selected it if it survived
    /// `CandidateCurator` — so on a frame the curator had dropped the style for, the preview showed
    /// one recipe and the export wrote another, with nothing on screen to say so. Both paths now go
    /// through `CandidateCurator.resolve`, and the returned recipe carries its own label so the
    /// filename names the look that was actually written.
    ///
    /// **AND IT MEASURES THE SAME IMAGE THE CANVAS DOES — the same size, built the same way.**
    /// `loadPhoto` used to measure on the 1200 px edit proxy while this measured on the 768 px
    /// perception proxy, so the two applied one curation rule to two sets of numbers. Measured over
    /// 15 real 60 MP frames with `kelvin-perceive compare-measure-edge`: 1 frame in 15 resolved to
    /// a different candidate, at ΔE 4.54 — `subjectLuma` differing by 0.007 moved that frame's
    /// Dramatic score from 0.572 to 0.523 across a `qualityFloor` of 0.55. Neither number was more
    /// correct than the other; there simply must be one of them.
    ///
    /// So the proxy is built by the same helper `loadPhoto` uses (`proxies(for:decoded:)`), not
    /// merely to the same size: until 24 Sep 2026 this comment said so while the code built the
    /// 768 px image straight from the file and the canvas derived it from its 1200 px proxy.
    ///
    /// Expensive on purpose — a decode, a perception pass and two Vision passes per photograph — so
    /// it runs at export, once, and never while someone is browsing.
    func adaptedRecipe(for url: URL, style: CandidateStyle) async throws -> Recipe {
        // PHOTO + STYLE → RECIPE IS DETERMINISTIC, so the answer is worth keeping. On a hit the
        // whole of this function is skipped, decode included — the caller decodes separately for
        // the render, so nothing below is needed to produce the file.
        //
        // Measured on 6 real 60 MP ARWs with `bench-export`: proxy 1.15s + statistics 0.01s +
        // proxy masks 0.21s + engine 0.00s + curate 0.50s, so 1.87s of a 20.03s frame. `curate` is
        // the expensive half, because resolving a style means rendering and scoring the whole
        // candidate set rather than the one asked for.
        //
        // Everything that changes the answer is in the KEY, not merely checked after loading —
        // including `RecipeEngine.tuningSignature`, so that sweeping `KELVIN_SKY_EV` cannot be
        // served the previous arm's recipes. See `ResolvedRecipeStore`.
        let modelIdForCache = perceptionProvider.activeModelID
        if let cached = ResolvedRecipeStore.load(for: url, styleId: style.id, modelId: modelIdForCache) {
            return cached
        }
        // An evicted original comes down on its own lane before it takes a decode slot, so a batch
        // over an iCloud folder does not hold the photograph being edited behind each download.
        try await Offload.run(.fetch, qos: .utility) { try CloudFile.materialise(url) }
        // Decode and proxy off the main actor. `AppState` is `@MainActor`, and doing this here
        // would block the thread drawing the window for every frame in the shoot.
        let decoded = try await Offload.run(.decode) { () -> DecodedForExport in
            let image = try ImageDecoder.decode(url: url)
            // Materialised, not lazy. A lazy proxy is a filter graph over the FULL frame, so every
            // measurement below would silently re-render all 60 megapixels again — the trap
            // `loadPhoto` documents and avoids.
            //
            // The canvas's own route (`proxies(for:decoded:)`), so the curator here scores the
            // pixels the canvas scored.
            return DecodedForExport(image: image, proxy: Self.proxies(for: url, decoded: image).measure)
        }
        // THE CACHE IS THE WHOLE PERFORMANCE STORY OF THIS FUNCTION. Measured over 25 frames at
        // 24 MP, perception was 6.43s of a 6.72s frame — 96% — and every other stage together was
        // under 0.3s. Served from cache, a frame costs roughly what the pixels cost, and a
        // 400-frame export goes from about 45 minutes to a couple.
        let modelId = perceptionProvider.activeModelID
        let perception: Perception
        if let cached = await Offload.run(.io, { PerceptionStore.load(for: url, modelId: modelId) }) {
            perception = cached
        } else {
            // Perception is its own actor hop and stays here.
            perception = try await perceptionProvider.perceive(decoded.proxy)
            PerceptionStore.save(perception, for: url, modelId: modelId)
        }
        let work = DecodedForExport(image: decoded.image, proxy: decoded.proxy)
        let resolved = try await Offload.run(.vision) { () throws -> Recipe in
            // THE HARNESS'S OWN COMPOSITION, not a copy of it. This closure used to spell out
            // `ShippedCandidates.compose` by hand — statistics, masks, candidates, one face pass,
            // scores, curation — and it was one of four copies that had already drifted (the face
            // cap reached only the harness's). Calling `compose` makes what a batch exports, by
            // construction, what the corpus measures. The whole set is still built and scored:
            // curation is not a per-candidate verdict, so resolving the requested style needs the
            // rest of the pool in hand.
            let iso = ExifReader.iso(url: url)
            let composed = try ShippedCandidates.compose(for: work.proxy, perception: perception,
                                                         iso: iso, requestedStyleID: style.id,
                                                         mattes: CameraMattes.read(from: url))
            if let chosen = composed.chosen { return chosen.recipe }
            // Nothing scored at all — a frame the evaluator could not read. Fall back to building
            // the requested style directly rather than failing the export: the photographer asked
            // for this look, and the curator having nothing to say is not a reason to skip a file.
            return RecipeEngine.candidate(perception: perception, statistics: composed.statistics,
                                          style: style, masks: composed.masks.summary, iso: iso,
                                          focus: FocusMeasure.engineReading(for: composed.measuredOn))
        }
        ResolvedRecipeStore.save(resolved, for: url, styleId: style.id, modelId: modelIdForCache)
        return resolved
    }

    /// A decoded photograph and its proxy, boxed to cross the actor boundary. `CIImage` is safe to
    /// read from another thread here — the box exists to say so explicitly rather than to launder
    /// a race.
    private struct DecodedForExport: @unchecked Sendable {
        let image: CIImage
        let proxy: CIImage
    }

    /// One photograph's render-and-write, boxed for the same reason.
    private struct RenderJob: @unchecked Sendable {
        let recipe: Recipe
        let source: URL
        let out: URL
        /// Whether this frame's recipe came from the shoot's look rather than a hand edit, so the
        /// summary can say which half of the count was adapted. Carried on the job because the
        /// answer is decided at planning time and read after the work finishes on another thread.
        var wasAdapted = false
        /// The subjects this frame's hand-drawn masks are bound to, as saved. Vision's instance ids
        /// do not survive a second detection pass, so a full-resolution export has to find each
        /// subject again by where it was — the single-photo export always did; the batch did not,
        /// and wrote every per-subject edit as nothing under an "Exported N" that said all was well.
        var instanceReferences: [SubjectInstances.Reference] = []
    }

    /// One frame: decode, measure, render, write.
    ///
    /// `nonisolated` and `async`, so it runs on the concurrent executor rather than hopping back to
    /// the main actor — which is the entire point of the task group above. Nothing here touches
    /// `AppState`; every value it needs is passed in.
    nonisolated private static func renderAndWrite(_ job: RenderJob,
                                           format: ImageWriter.Format,
                                           metadata: ImageWriter.MetadataPolicy,
                                           size: ImageWriter.Size,
                                           colorSpace: ImageWriter.ColorSpace,
                                           hdr: Bool = false) async -> BatchFrameResult {
        // Three lanes in sequence — decode, Vision, write — each awaited. The task-group slot this
        // runs in bounds how many frames are in flight; the lanes are what keep the work off the
        // cooperative pool. See `Offload`. An evicted original is downloaded first, on the fetch
        // lane, for the same reason as in `adaptedRecipe`.
        guard (try? await Offload.run(.fetch, qos: .utility, { try CloudFile.materialise(job.source) })) != nil,
              let decoded = try? await Offload.run(.decode, { () throws -> ImageBox in
            ImageBox(image: try ImageDecoder.decode(url: job.source))
        }) else { return .failed }
        let needsMasks = job.recipe.masks?.isEmpty == false
        let references = job.instanceReferences
        // The same measurement `renderCurrentPhoto` makes: the frame's own subject/sky, then each
        // bound subject found again at this resolution. See `RenderJob.instanceReferences`.
        let measured = needsMasks
            ? await Offload.run(.vision) { () -> ExportMasks in
                let delivery = LocalMasks.measureForDelivery(in: decoded.image, reidentifying: references,
                                                             segmenting: job.recipe.masks ?? [],
                                                             mattes: CameraMattes.read(from: job.source))
                return ExportMasks(bitmaps: delivery.bitmaps, lost: delivery.unmatched)
            }
            : ExportMasks(bitmaps: [:], lost: [])
        do {
            try await Offload.run(.export) {
                let rendered = Renderer.render(decoded.image, with: job.recipe, maskBitmaps: measured.bitmaps)
                try ImageWriter.write(rendered, to: job.out, format: format, metadata: metadata,
                                      size: size, colorSpace: colorSpace,
                                      hdr: hdr ? HDRDelivery.companion(forEdit: rendered, from: job.source) : nil)
            }
            return measured.lost.isEmpty ? .written : .writtenMissingSubjects
        } catch { return .failed }
    }

    /// How one batch frame went. "Written" alone is not enough: a frame whose per-subject mask
    /// could not be found again at full resolution is a file, and not the file that was edited.
    enum BatchFrameResult: Sendable { case written, writtenMissingSubjects, failed }

    /// Who each bound mask was bound to, in the form `SubjectInstances.reidentify` matches against.
    /// One definition, shared by reopening and by both exports, for the reason `boundInstanceId`
    /// gives: a copy of this that tested the kind instead is how a mask gets left out.
    nonisolated static func instanceReferences(in masks: [UserMaskVM]) -> [SubjectInstances.Reference] {
        masks.compactMap { mask in
            guard mask.boundInstanceId != nil, let id = mask.instanceId,
                  let box = mask.instanceBox else { return nil }
            return SubjectInstances.Reference(id: id, kind: mask.instanceKind ?? .object,
                                              boundingBox: box)
        }
    }
}

